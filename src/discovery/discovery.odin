// Package discovery finds tidalfast-servers on the local network and
// announces one, over mDNS as the service _tidalfast._tcp. macOS and Windows
// have it in the system (discovery_darwin.odin, discovery_windows.odin). On
// Linux a machine may have no daemon for it, so discovery_linux.odin speaks
// the protocol itself, with the packets in dns.odin.
//
// A server's TXT record has protocol, the control protocol's version, and
// id, which stays the same when its name or address changes.
package discovery

import "base:runtime"
import "core:net"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"

import "../playback"

SERVICE :: "_tidalfast._tcp"

// PROTOCOL is server.PROTOCOL, which src/server checks.
PROTOCOL :: 1

Small :: playback.Small

// Options are for tests. With loopback set, everything stays on this
// machine: packets go over the loopback interface to and from that UDP
// port, and nothing reaches the network. Only Linux has it.
Options :: struct {
	loopback: int,
}

// options_from_env reads TIDALFAST_MDNS_LOOPBACK, a port for
// Options.loopback.
options_from_env :: proc() -> Options {
	port, ok := strconv.parse_int(os.get_env("TIDALFAST_MDNS_LOOPBACK", context.temp_allocator))
	return {loopback = port if ok && port > 0 && port < 65536 else 0}
}

// Found is a server that announced itself.
Found :: struct {
	name:    Small,
	id:      Small, // "" if it didn't say
	address: Small, // an IPv4 address and a port, as net.dial_tcp takes it
}

MAX_FOUND :: 32

// Browser looks for servers until browse_stop. Its thread, or the system's,
// keeps the list and calls wake when it changes.
Browser :: struct {
	wake:    proc "c" (),
	opts:    Options,
	refs:    int, // its owner's and the threads', atomic; the last one frees it
	mutex:   sync.Mutex, // guards the rest
	stopped: bool,
	found:   [MAX_FOUND]Found,
	count:   int,
	changes: u32, // goes up with the list
	using os_part: Os_Browser,
}

browse_start :: proc(wake: proc "c" (), opts: Options = {}) -> ^Browser {
	b := new(Browser, runtime.heap_allocator())
	b.wake = wake
	b.opts = opts
	b.refs = 1
	if !os_browse(b) {
		free(b, runtime.heap_allocator())
		return nil
	}
	return b
}

// browse_stop stops looking. wake isn't called after it returns.
browse_stop :: proc(b: ^Browser) {
	if b == nil {
		return
	}
	sync.lock(&b.mutex)
	b.stopped = true
	sync.unlock(&b.mutex)
	os_browse_stop(b)
	browser_release(b)
}

@(private)
browser_release :: proc(b: ^Browser) {
	if sync.atomic_sub(&b.refs, 1) == 1 {
		free(b, runtime.heap_allocator())
	}
}

// browse_found copies the servers there now into out and returns how many.
browse_found :: proc(b: ^Browser, out: []Found) -> int {
	sync.guard(&b.mutex)
	return copy(out, b.found[:b.count])
}

// found_set makes list the servers there, and wakes the app if that's news.
@(private)
found_set :: proc(b: ^Browser, list: []Found) {
	n := min(len(list), MAX_FOUND)
	sync.guard(&b.mutex)
	if b.stopped {
		return
	}
	same := n == b.count
	for i in 0 ..< n {
		same &&= list[i] == b.found[i]
	}
	if same {
		return
	}
	copy(b.found[:], list[:n])
	b.count = n
	b.changes += 1
	b.wake()
}

Service :: struct {
	name: string, // the instance's, what clients show
	id:   string,
	port: int,
	// The address the server listens on, or nil when it takes connections
	// on all of them.
	address: Maybe(net.IP4_Address),
}

// announce makes sv known until announce_stop, which says goodbye. nil if it
// couldn't. sv's strings have to live as long.
announce :: proc(sv: Service, opts: Options = {}) -> ^Announcer {
	return os_announce(sv, opts)
}

announce_stop :: proc(a: ^Announcer) {
	if a != nil {
		os_announce_stop(a)
	}
}

// announced_at says whether a server listening on address can be reached
// from the network, and the one address to announce, or nil for all of
// this machine's.
announced_at :: proc(address: net.Address) -> (one: Maybe(net.IP4_Address), ok: bool) {
	switch a in address {
	case net.IP4_Address:
		if a == net.IP4_Any {
			return nil, true
		}
		return a, a[0] != 127
	case net.IP6_Address:
		// One listening on every IPv6 address takes IPv4 too where the
		// system maps them.
		return nil, a == net.IP6_Any
	}
	return nil, false
}

// MAX_LABEL is the most a DNS label holds, and so an instance's name.
MAX_LABEL :: 63

// label_cut is s cut at a whole character to at most n bytes.
@(private)
label_cut :: proc(s: string, n: int) -> string {
	if len(s) <= n {
		return s
	}
	end := n
	for end > 0 && s[end] & 0xc0 == 0x80 {
		end -= 1
	}
	return s[:end]
}

// txt_value is the value of key among a TXT record's strings, or "".
@(private)
txt_value :: proc(entries: []string, key: string) -> string {
	for e in entries {
		k, eq, v := strings.partition(e, "=")
		if eq != "" && strings.equal_fold(k, key) {
			return v
		}
	}
	return ""
}

// speaks says whether a TXT record is from a server this app can use.
@(private)
speaks :: proc(entries: []string) -> bool {
	v, ok := strconv.parse_int(txt_value(entries, "protocol"))
	return ok && v == PROTOCOL
}
