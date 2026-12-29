package discovery

// macOS's own mDNS, through dns_sd.h in libSystem, whose daemon does the
// work. The app's Info.plist names the service (NSBonjourServices), without
// which macOS 15 lets nothing through.

import "base:runtime"
import "core:c"
import "core:log"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:thread"

import "../playback"

foreign import libsystem "system:System"

@(private = "file")
Ref :: distinct rawptr

@(private = "file")
SHARE_CONNECTION :: 0x4000
@(private = "file")
ADD :: 0x2
@(private = "file")
PROTOCOL_IPV4 :: 0x01

@(private = "file")
Browse_Reply :: proc "c" (ref: Ref, flags, interface: u32, err: i32, name, type, domain: cstring, user: rawptr)
@(private = "file")
Resolve_Reply :: proc "c" (ref: Ref, flags, interface: u32, err: i32, full, host: cstring, port: u16be, txt_len: u16, txt: [^]u8, user: rawptr)
@(private = "file")
Address_Reply :: proc "c" (ref: Ref, flags, interface: u32, err: i32, host: cstring, address: ^posix.sockaddr, ttl: u32, user: rawptr)

@(default_calling_convention = "c", private = "file")
foreign libsystem {
	DNSServiceRegister :: proc(ref: ^Ref, flags, interface: u32, name, type, domain, host: cstring, port: u16be, txt_len: u16, txt: rawptr, reply: rawptr, user: rawptr) -> i32 ---
	DNSServiceCreateConnection :: proc(ref: ^Ref) -> i32 ---
	DNSServiceBrowse :: proc(ref: ^Ref, flags, interface: u32, type, domain: cstring, reply: Browse_Reply, user: rawptr) -> i32 ---
	DNSServiceResolve :: proc(ref: ^Ref, flags, interface: u32, name, type, domain: cstring, reply: Resolve_Reply, user: rawptr) -> i32 ---
	DNSServiceGetAddrInfo :: proc(ref: ^Ref, flags, interface, protocol: u32, host: cstring, reply: Address_Reply, user: rawptr) -> i32 ---
	DNSServiceRefSockFD :: proc(ref: Ref) -> c.int ---
	DNSServiceProcessResult :: proc(ref: Ref) -> i32 ---
	DNSServiceRefDeallocate :: proc(ref: Ref) ---
}

// Os_Browser's requests all share one connection to the daemon, which only
// the browser's thread touches.
Os_Browser :: struct {
	stop:      [2]posix.FD, // a pipe
	shared:    Ref,
	instances: [MAX_FOUND]Mac_Instance,
}

// Mac_Instance is a server the browse found, and the requests for the rest
// about it. They go on for as long as it's there, so a new address comes.
@(private)
Mac_Instance :: struct {
	browser:   ^Browser,
	used:      bool,
	interface: u32,
	name:      Small,
	resolve:   Ref,
	address:   Ref,
	port:      int,
	speaks:    bool,
	id:        Small,
	has_ip:    bool,
	ip:        [4]u8,
}

@(private)
os_browse :: proc(b: ^Browser) -> bool {
	if posix.pipe(&b.stop) != .OK {
		return false
	}
	sync.atomic_add(&b.refs, 1)
	context.allocator = runtime.heap_allocator()
	if thread.create_and_start_with_poly_data(b, browse_main, self_cleanup = true) == nil {
		posix.close(b.stop[0])
		posix.close(b.stop[1])
		return false
	}
	return true
}

@(private)
os_browse_stop :: proc(b: ^Browser) {
	posix.close(b.stop[1])
}

@(private = "file")
browse_main :: proc(b: ^Browser) {
	defer browser_release(b)
	defer posix.close(b.stop[0])
	ref: Ref
	if DNSServiceCreateConnection(&b.shared) == 0 {
		ref = b.shared
		if DNSServiceBrowse(&ref, SHARE_CONNECTION, 0, SERVICE, nil, on_browse, b) != 0 {
			DNSServiceRefDeallocate(b.shared)
			b.shared = nil
		}
	}
	// Its end frees every request that shares it.
	defer if b.shared != nil {
		DNSServiceRefDeallocate(b.shared)
	}
	fds := [2]posix.pollfd{{fd = b.stop[0], events = {.IN}}, {events = {.IN}}}
	if b.shared != nil {
		fds[1].fd = posix.FD(DNSServiceRefSockFD(b.shared))
	}
	for {
		posix.poll(raw_data(fds[:]), 2 if b.shared != nil else 1, -1)
		if fds[0].revents != {} {
			return
		}
		if b.shared != nil && fds[1].revents != {} {
			if DNSServiceProcessResult(b.shared) != 0 {
				// The daemon went away. Opening the menu again starts over.
				DNSServiceRefDeallocate(b.shared)
				b.shared = nil
				continue
			}
			publish(b)
		}
		free_all(context.temp_allocator)
	}
}

@(private = "file")
publish :: proc(b: ^Browser) {
	list: [MAX_FOUND]Found
	n := 0
	each: for &m in b.instances {
		if !m.used || !m.speaks || !m.has_ip || m.port == 0 {
			continue
		}
		f := Found{m.name, m.id, playback.small(ip_port(m.ip, m.port))}
		for &had in list[:n] {
			// The same one on another interface.
			if had.name == f.name || (f.id.len > 0 && had.id == f.id) {
				continue each
			}
		}
		list[n] = f
		n += 1
	}
	found_set(b, list[:n])
}

@(private = "file")
drop :: proc(m: ^Mac_Instance) {
	if m.resolve != nil {
		DNSServiceRefDeallocate(m.resolve)
	}
	if m.address != nil {
		DNSServiceRefDeallocate(m.address)
	}
	m^ = {}
}

@(private = "file")
on_browse :: proc "c" (ref: Ref, flags, interface: u32, err: i32, name, type, domain: cstring, user: rawptr) {
	context = runtime.default_context()
	b := (^Browser)(user)
	if err != 0 {
		return
	}
	label := playback.small(string(name))
	free: ^Mac_Instance
	for &m in b.instances {
		if m.used && m.name == label && m.interface == interface {
			if flags & ADD == 0 {
				drop(&m)
			}
			return
		}
		if !m.used && free == nil {
			free = &m
		}
	}
	if flags & ADD == 0 || free == nil {
		return
	}
	free^ = {browser = b, used = true, interface = interface, name = label}
	free.resolve = b.shared
	if DNSServiceResolve(&free.resolve, SHARE_CONNECTION, interface, name, type, domain, on_resolve, free) != 0 {
		free^ = {}
	}
}

@(private = "file")
on_resolve :: proc "c" (ref: Ref, flags, interface: u32, err: i32, full, host: cstring, port: u16be, txt_len: u16, txt: [^]u8, user: rawptr) {
	context = runtime.default_context()
	m := (^Mac_Instance)(user)
	if err != 0 {
		return
	}
	entries := make([dynamic]string, context.temp_allocator)
	for i := 0; i < int(txt_len); {
		n := int(txt[i])
		if i + 1 + n > int(txt_len) {
			break
		}
		append(&entries, string(txt[i + 1:][:n]))
		i += 1 + n
	}
	m.port = int(port)
	m.speaks = speaks(entries[:])
	m.id = playback.small(txt_value(entries[:], "id"))
	if m.address != nil {
		DNSServiceRefDeallocate(m.address)
	}
	m.has_ip = false
	m.address = m.browser.shared
	if DNSServiceGetAddrInfo(&m.address, SHARE_CONNECTION, interface, PROTOCOL_IPV4, host, on_address, m) != 0 {
		m.address = nil
	}
}

@(private = "file")
on_address :: proc "c" (ref: Ref, flags, interface: u32, err: i32, host: cstring, address: ^posix.sockaddr, ttl: u32, user: rawptr) {
	m := (^Mac_Instance)(user)
	if err != 0 || address == nil || address.sa_family != .INET {
		return
	}
	ip := transmute([4]u8)(^posix.sockaddr_in)(address).sin_addr
	if flags & ADD != 0 {
		m.has_ip, m.ip = true, ip
	} else if m.ip == ip {
		m.has_ip = false
	}
}

// Announcer is a registration, which lives in the daemon.
Announcer :: struct {
	ref: Ref,
}

@(private)
os_announce :: proc(sv: Service, opts: Options) -> ^Announcer {
	if sv.address != nil {
		log.info("server: announcing it on every network, though it listens on one address")
	}
	txt := strings.builder_make(context.temp_allocator)
	for e in ([]string{"protocol=1", strings.concatenate({"id=", label_cut(sv.id, 100)}, context.temp_allocator)}) {
		strings.write_byte(&txt, u8(len(e)))
		strings.write_string(&txt, e)
	}
	#assert(PROTOCOL == 1)
	name := strings.clone_to_cstring(label_cut(sv.name, MAX_LABEL), context.temp_allocator)
	ref: Ref
	// The daemon picks another name if this one is taken, and without a
	// callback nobody has to read its answers.
	if err := DNSServiceRegister(&ref, 0, 0, name, SERVICE, nil, nil, u16be(sv.port), u16(strings.builder_len(txt)), raw_data(txt.buf), nil, nil); err != 0 {
		log.warnf("server: couldn't announce it on the network (error %d)", err)
		return nil
	}
	log.infof("server: announcing \"%s\" on the network", sv.name)
	a := new(Announcer, runtime.heap_allocator())
	a.ref = ref
	return a
}

@(private)
os_announce_stop :: proc(a: ^Announcer) {
	// The daemon says goodbye.
	DNSServiceRefDeallocate(a.ref)
	free(a, runtime.heap_allocator())
}
