package discovery

// Windows' own mDNS, through dnsapi.dll, from Windows 10. It calls back on
// threads of its own.

import "base:runtime"
import "core:log"
import "core:os"
import "core:strings"
import "core:sync"
import win "core:sys/windows"
import "core:time"

import "../playback"

foreign import dnsapi "system:Dnsapi.lib"

@(private = "file")
DNS_REQUEST_PENDING :: 9506
@(private = "file")
ERROR_CANCELLED :: 1223
@(private = "file")
REQUEST_VERSION :: 1
@(private = "file")
FREE_RECORD_LIST :: 1

@(private = "file")
Instance_W :: struct {
	name:           win.LPWSTR,
	host:           win.LPWSTR,
	ip4:            ^[4]u8, // in network order
	ip6:            ^[16]u8,
	port:           win.WORD,
	priority:       win.WORD,
	weight:         win.WORD,
	property_count: win.DWORD,
	keys:           [^]win.LPWSTR,
	values:         [^]win.LPWSTR,
	interface:      win.DWORD,
}

// Record_W is a DNS_RECORDW, with the data of a PTR.
@(private = "file")
Record_W :: struct {
	next:     ^Record_W,
	name:     win.LPWSTR,
	type:     win.WORD,
	size:     win.WORD,
	flags:    win.DWORD,
	ttl:      win.DWORD,
	reserved: win.DWORD,
	ptr:      win.LPWSTR,
}

@(private)
Cancel :: struct {
	reserved: rawptr,
}

@(private)
Browse_Request :: struct {
	version:   win.ULONG,
	interface: win.ULONG,
	name:      win.LPCWSTR,
	callback:  proc "system" (status: win.DWORD, user: rawptr, records: rawptr),
	user:      rawptr,
}

@(private)
Resolve_Request :: struct {
	version:   win.ULONG,
	interface: win.ULONG,
	name:      win.LPCWSTR,
	callback:  proc "system" (status: win.DWORD, user: rawptr, instance: rawptr),
	user:      rawptr,
}

@(private)
Register_Request :: struct {
	version:     win.ULONG,
	interface:   win.ULONG,
	instance:    rawptr,
	callback:    proc "system" (status: win.DWORD, user: rawptr, instance: rawptr),
	user:        rawptr,
	credentials: win.HANDLE,
	unicast:     win.BOOL,
}

@(default_calling_convention = "system", private = "file")
foreign dnsapi {
	DnsServiceBrowse :: proc(request: ^Browse_Request, cancel: ^Cancel) -> win.DWORD ---
	DnsServiceBrowseCancel :: proc(cancel: ^Cancel) -> win.DWORD ---
	DnsServiceResolve :: proc(request: ^Resolve_Request, cancel: ^Cancel) -> win.DWORD ---
	DnsServiceResolveCancel :: proc(cancel: ^Cancel) -> win.DWORD ---
	DnsServiceRegister :: proc(request: ^Register_Request, cancel: ^Cancel) -> win.DWORD ---
	DnsServiceDeRegister :: proc(request: ^Register_Request, cancel: ^Cancel) -> win.DWORD ---
	DnsServiceConstructInstance :: proc(name, host: win.LPCWSTR, ip4, ip6: rawptr, port, priority, weight: win.WORD, count: win.DWORD, keys, values: [^]win.LPCWSTR) -> ^Instance_W ---
	DnsServiceFreeInstance :: proc(instance: ^Instance_W) ---
	DnsFree :: proc(data: rawptr, type: i32) ---
}

Os_Browser :: struct {
	name:    [64]u16,
	request: Browse_Request,
	cancel:  Cancel,
	servers: [MAX_FOUND]Win_Server, // guarded by the browser's mutex
}

// Win_Server is a server the browse found. A resolve under way holds a
// reference to the browser, and the slot is its own until it's done, even
// if the server goes meanwhile.
@(private)
Win_Server :: struct {
	browser:   ^Browser,
	used:      bool,
	resolving: bool,
	known:     bool, // found is filled in
	label:     Small,
	found:     Found,
	name:      [256]u16,
	request:   Resolve_Request,
	cancel:    Cancel,
}

@(private)
os_browse :: proc(b: ^Browser) -> bool {
	_ = win.utf8_to_utf16_buf(b.name[:len(b.name) - 1], SERVICE_NAME)
	b.request = {
		version  = REQUEST_VERSION,
		name     = cstring16(raw_data(b.name[:])),
		callback = on_browse,
		user     = b,
	}
	// Let go of by the last callback, which the cancel brings.
	sync.atomic_add(&b.refs, 1)
	return DnsServiceBrowse(&b.request, &b.cancel) == DNS_REQUEST_PENDING
}

@(private)
os_browse_stop :: proc(b: ^Browser) {
	pending: [MAX_FOUND]bool
	{
		sync.guard(&b.mutex)
		for &sv, i in b.servers {
			pending[i] = sv.resolving
		}
	}
	// Without the mutex, since a cancel may call back before it returns.
	for &sv, i in b.servers {
		if pending[i] {
			DnsServiceResolveCancel(&sv.cancel)
		}
	}
	DnsServiceBrowseCancel(&b.cancel)
}

@(private = "file")
on_browse :: proc "system" (status: win.DWORD, user: rawptr, records: rawptr) {
	context = runtime.default_context()
	defer runtime.default_temp_allocator_destroy(auto_cast context.temp_allocator.data)
	b := (^Browser)(user)
	defer if records != nil {
		DnsFree(records, FREE_RECORD_LIST)
	}
	if status == ERROR_CANCELLED {
		browser_release(b)
		return
	}
	if status != 0 {
		return
	}
	for r := (^Record_W)(records); r != nil; r = r.next {
		if r.type != TYPE_PTR || r.ptr == nil {
			continue
		}
		name := text_of(r.ptr)
		if label, ok := windows_label(name); ok {
			take_pointer(b, label, r.ptr, r.ttl != 0)
		}
	}
	publish(b)
}

@(private = "file")
text_of :: proc(s: win.LPWSTR) -> string {
	if s == nil {
		return ""
	}
	text, _ := win.wstring_to_utf8(cstring16(s), -1, context.temp_allocator)
	return text
}

// windows_label is the server's name in a full one, where Windows leaves
// dots as they are.
@(private = "file")
windows_label :: proc(name: string) -> (label: Small, ok: bool) {
	SUFFIX :: "." + SERVICE_NAME
	if len(name) <= len(SUFFIX) || !same_name(name[len(name) - len(SUFFIX):], SUFFIX) {
		return {}, false
	}
	s := name[:len(name) - len(SUFFIX)]
	for c in transmute([]u8)s {
		if c < 0x20 || c == 0x7f {
			return {}, false
		}
	}
	return playback.small(s), len(s) <= MAX_LABEL
}

@(private = "file")
take_pointer :: proc(b: ^Browser, label: Small, name: win.LPWSTR, there: bool) {
	slot: ^Win_Server
	{
		sync.guard(&b.mutex)
		if b.stopped {
			return
		}
		for &sv in b.servers {
			if sv.used && sv.label == label {
				if !there {
					sv.used, sv.known = false, false
				}
				if !there || sv.resolving || sv.known {
					return
				}
				slot = &sv
				break
			}
			if !sv.used && !sv.resolving && slot == nil {
				slot = &sv
			}
		}
		if !there || slot == nil {
			return
		}
		slot^ = {browser = b, used = true, resolving = true, label = label}
		n := 0
		for full := ([^]u16)(name); full[n] != 0; n += 1 {
			if n == len(slot.name) - 1 {
				slot^ = {}
				return
			}
			slot.name[n] = full[n]
		}
		slot.request = {
			version  = REQUEST_VERSION,
			name     = cstring16(raw_data(slot.name[:])),
			callback = on_resolve,
			user     = slot,
		}
		sync.atomic_add(&b.refs, 1)
	}
	if DnsServiceResolve(&slot.request, &slot.cancel) != DNS_REQUEST_PENDING {
		sync.lock(&b.mutex)
		slot^ = {}
		sync.unlock(&b.mutex)
		browser_release(b)
	}
}

@(private = "file")
on_resolve :: proc "system" (status: win.DWORD, user: rawptr, instance: rawptr) {
	context = runtime.default_context()
	defer runtime.default_temp_allocator_destroy(auto_cast context.temp_allocator.data)
	sv := (^Win_Server)(user)
	b := sv.browser
	in_ := (^Instance_W)(instance)
	defer if in_ != nil {
		DnsServiceFreeInstance(in_)
	}
	defer browser_release(b)
	{
		sync.guard(&b.mutex)
		sv.resolving = false
		if status != 0 || in_ == nil || in_.ip4 == nil || in_.port == 0 || !sv.used {
			// Its next PTR asks again.
			sv.used, sv.known = false, false
			return
		}
		entries := make([]string, in_.property_count, context.temp_allocator)
		for &e, i in entries {
			key := text_of(in_.keys[i])
			e = strings.concatenate({key, "=", text_of(in_.values[i])}, context.temp_allocator)
		}
		if !speaks(entries) {
			return
		}
		sv.known = true
		sv.found = {sv.label, playback.small(txt_value(entries, "id")), playback.small(ip_port(in_.ip4^, int(in_.port)))}
	}
	publish(b)
}

@(private = "file")
publish :: proc(b: ^Browser) {
	list: [MAX_FOUND]Found
	n := 0
	{
		sync.guard(&b.mutex)
		for &sv in b.servers {
			if sv.used && sv.known {
				list[n] = sv.found
				n += 1
			}
		}
	}
	found_set(b, list[:n])
}

Announcer :: struct {
	request:  Register_Request,
	instance: ^Instance_W,
	done:     sync.Sema, // a register or deregister has called back
	status:   win.DWORD,
}

@(private)
os_announce :: proc(sv: Service, opts: Options) -> ^Announcer {
	wide :: proc(s: string) -> win.LPCWSTR {
		return win.utf8_to_wstring(s, context.temp_allocator)
	}
	computer := os.get_env("COMPUTERNAME", context.temp_allocator)
	if computer == "" {
		return nil
	}
	keys := [2]win.LPCWSTR{wide("protocol"), wide("id")}
	#assert(PROTOCOL == 2)
	values := [2]win.LPCWSTR{wide("2"), wide(label_cut(sv.id, 100))}
	name := strings.concatenate({label_cut(sv.name, MAX_LABEL), ".", SERVICE_NAME}, context.temp_allocator)
	ip4: rawptr
	one, only := sv.address.?
	if only {
		ip4 = &one
	}
	// Without an address Windows gives its own.
	instance := DnsServiceConstructInstance(wide(name), wide(strings.concatenate({computer, ".local"}, context.temp_allocator)), ip4, nil, win.WORD(sv.port), 0, 0, 2, raw_data(keys[:]), raw_data(values[:]))
	if instance == nil {
		return nil
	}
	a := new(Announcer, runtime.heap_allocator())
	a.instance = instance
	a.request = {
		version  = REQUEST_VERSION,
		instance = instance,
		callback = on_register,
		user     = a,
	}
	if err := DnsServiceRegister(&a.request, nil); err != DNS_REQUEST_PENDING {
		log.warnf("server: couldn't announce it on the network (error %d)", err)
		DnsServiceFreeInstance(instance)
		free(a, runtime.heap_allocator())
		return nil
	}
	log.infof("server: announcing \"%s\" on the network", sv.name)
	return a
}

@(private = "file")
on_register :: proc "system" (status: win.DWORD, user: rawptr, instance: rawptr) {
	context = runtime.default_context()
	a := (^Announcer)(user)
	if instance != nil && instance != rawptr(a.instance) {
		DnsServiceFreeInstance((^Instance_W)(instance))
	}
	a.status = status
	sync.sema_post(&a.done)
}

@(private)
os_announce_stop :: proc(a: ^Announcer) {
	WAIT :: 3 * time.Second
	// Windows says goodbye, once it's done registering. Without an answer in
	// time the process ends anyway, and that takes the service away. a stays
	// then, since a callback may still come.
	if !sync.sema_wait_with_timeout(&a.done, WAIT) {
		return
	}
	if a.status == 0 && DnsServiceDeRegister(&a.request, nil) == DNS_REQUEST_PENDING && !sync.sema_wait_with_timeout(&a.done, WAIT) {
		return
	}
	DnsServiceFreeInstance(a.instance)
	free(a, runtime.heap_allocator())
}
