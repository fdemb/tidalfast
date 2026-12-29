package discovery

// mDNS over UDP 224.0.0.251:5353, IPv4 only. The socket shares the port
// with avahi or any other responder, since every one bound to the group
// gets every packet. Both threads sleep in poll until a packet, a change of
// this machine's addresses, the next thing to send or the stop.

import "base:runtime"
import "core:fmt"
import "core:log"
import "core:math/rand"
import "core:net"
import "core:strings"
import "core:sync"
import "core:sys/linux"
import "core:sys/posix"
import "core:thread"
import "core:time"

GROUP :: [4]u8{224, 0, 0, 251}
PORT :: 5353

@(private = "file")
MAX_ADDRESSES :: 16

// Link is the socket and the addresses it sends from, one for each network.
@(private = "file")
Link :: struct {
	sock:    linux.Fd,
	stop:    linux.Fd, // an eventfd
	changes: linux.Fd, // a netlink socket that says when an address comes or goes, 0 for none
	port:    int,
	only:    Maybe([4]u8), // send from no other address
	ips:     [MAX_ADDRESSES][4]u8,
	count:   int,
}

@(private = "file")
IP_MULTICAST_IF :: 32
@(private = "file")
IP_MULTICAST_TTL :: 33
@(private = "file")
IP_ADD_MEMBERSHIP :: 35
@(private = "file")
IP_MULTICAST_ALL :: 49

@(private = "file")
link_open :: proc(opts: Options, only: Maybe([4]u8)) -> (l: Link, ok: bool) {
	l.port = PORT
	l.only = only
	if opts.loopback != 0 {
		l.port = opts.loopback
		l.only = [4]u8{127, 0, 0, 1}
	}
	err: linux.Errno
	l.stop, err = linux.eventfd(0, {.CLOEXEC, .NONBLOCK})
	if err != .NONE {
		return {}, false
	}
	l.sock, err = linux.socket(.INET, .DGRAM, {.CLOEXEC, .NONBLOCK}, .UDP)
	if err != .NONE {
		linux.close(l.stop)
		return {}, false
	}
	on: i32 = 1
	_ = linux.setsockopt(l.sock, linux.SOL_SOCKET, linux.Socket_Option.REUSEADDR, &on)
	_ = linux.setsockopt(l.sock, linux.SOL_SOCKET, linux.Socket_Option.REUSEPORT, &on)
	// Bound to the group and not to every address, it gets no packet sent
	// to this machine alone, which could come from outside the network.
	addr := linux.Sock_Addr_In{sin_family = .INET, sin_port = u16be(l.port), sin_addr = GROUP}
	if linux.bind(l.sock, &addr) != .NONE {
		linux.close(l.sock)
		linux.close(l.stop)
		return {}, false
	}
	ttl: i32 = 255
	off: i32 = 0
	_ = linux.setsockopt_base(l.sock, 0, IP_MULTICAST_TTL, &ttl)
	_ = linux.setsockopt_base(l.sock, 0, IP_MULTICAST_ALL, &off)
	if opts.loopback == 0 {
		l.changes = changes_open()
	}
	link_scan(&l)
	return l, true
}

@(private = "file")
changes_open :: proc() -> linux.Fd {
	fd, err := linux.socket(.NETLINK, .RAW, {.CLOEXEC, .NONBLOCK}, linux.Protocol(linux.Netlink_Protocol.ROUTE))
	if err != .NONE {
		return 0
	}
	Address :: struct {
		family: u16,
		_:      u16,
		pid:    u32,
		groups: u32,
	}
	RTMGRP_IPV4_IFADDR :: 0x10
	addr := Address{family = u16(linux.Address_Family.NETLINK), groups = RTMGRP_IPV4_IFADDR}
	if posix.bind(posix.FD(fd), (^posix.sockaddr)(&addr), size_of(addr)) != .OK {
		linux.close(fd)
		return 0
	}
	return fd
}

@(private = "file")
link_close :: proc(l: ^Link) {
	linux.close(l.sock)
	linux.close(l.stop)
	if l.changes != 0 {
		linux.close(l.changes)
	}
}

// link_scan finds this machine's addresses and joins the group on their
// networks. It returns whether they changed.
@(private = "file")
link_scan :: proc(l: ^Link) -> (changed: bool) {
	before, count := l.ips, l.count
	l.ips, l.count = {}, 0
	loopback := l.only != nil && l.only.?[0] == 127
	if loopback {
		l.ips[0], l.count = l.only.?, 1
	} else {
		list, err := net.enumerate_interfaces(context.temp_allocator)
		if err != nil {
			l.ips, l.count = before, count
			return false
		}
		for iface in list {
			if .Up not_in iface.link.state {
				continue
			}
			for lease in iface.unicast {
				ip, is_ip4 := lease.address.(net.IP4_Address)
				one := ([4]u8)(ip)
				if !is_ip4 || ip[0] == 127 || (l.only != nil && l.only.? != one) || l.count == MAX_ADDRESSES {
					continue
				}
				l.ips[l.count] = one
				l.count += 1
			}
		}
	}
	for ip in l.ips[:l.count] {
		Request :: struct {
			group, local: [4]u8,
		}
		join := Request{GROUP, ip}
		// It's refused where it was joined before.
		_ = linux.setsockopt_base(l.sock, 0, IP_ADD_MEMBERSHIP, &join)
	}
	return l.ips != before || l.count != count
}

// link_send sends a packet out to the network ip is on.
@(private = "file")
link_send :: proc(l: ^Link, ip: [4]u8, data: []u8) {
	ip := ip
	if linux.setsockopt_base(l.sock, 0, IP_MULTICAST_IF, &ip) != .NONE {
		return
	}
	to := linux.Sock_Addr_In{sin_family = .INET, sin_port = u16be(l.port), sin_addr = GROUP}
	_, _ = linux.sendto(l.sock, data, {.NOSIGNAL}, &to)
}

@(private = "file")
Woke :: enum u8 {
	Stop,
	Packet,
	Addresses, // they may have changed
}

// link_wait sleeps until there's something to do, at most until deadline.
@(private = "file")
link_wait :: proc(l: ^Link, deadline: Maybe(time.Tick)) -> (woke: bit_set[Woke]) {
	timeout: i32 = -1
	if t, ok := deadline.?; ok {
		left := time.tick_diff(time.tick_now(), t)
		// Rounded up, so it doesn't wake just before.
		timeout = i32(clamp(i64(left / time.Millisecond) + 1, 0, 1 << 30)) if left > 0 else 0
	}
	fds := [3]linux.Poll_Fd{{fd = l.stop, events = {.IN}}, {fd = l.sock, events = {.IN}}, {fd = l.changes, events = {.IN}}}
	_, _ = linux.poll(fds[:3 if l.changes != 0 else 2], timeout)
	if fds[0].revents != {} {
		woke += {.Stop}
	}
	if fds[1].revents != {} {
		woke += {.Packet}
	}
	if l.changes != 0 && fds[2].revents != {} {
		buf: [4096]u8
		for {
			n, err := linux.recv(l.changes, buf[:], {})
			if err != .NONE || n <= 0 {
				// More than fits its buffer came: those are changes too.
				if err != .ENOBUFS {
					break
				}
			}
		}
		woke += {.Addresses}
	}
	return
}

// link_receive reads the next packet there is.
@(private = "file")
link_receive :: proc(l: ^Link, buf: []u8) -> (data: []u8, from: linux.Sock_Addr_In, ok: bool) {
	n, err := linux.recv(l.sock, buf, {}, &from)
	if err != .NONE || n <= 0 {
		return
	}
	return buf[:n], from, true
}

@(private = "file")
link_stop :: proc(l: ^Link) {
	one: u64 = 1
	_, _ = linux.write(l.stop, ([^]u8)(&one)[:8])
}

// The querier.

Os_Browser :: struct {
	link: Link,
}

// ASK_MOST is the longest between two questions while the browser is on.
@(private = "file")
ASK_MOST :: 60 * time.Second

@(private)
os_browse :: proc(b: ^Browser) -> bool {
	b.link = link_open(b.opts, nil) or_return
	sync.atomic_add(&b.refs, 1)
	context.allocator = runtime.heap_allocator()
	if thread.create_and_start_with_poly_data(b, browse_main, self_cleanup = true) == nil {
		link_close(&b.link)
		return false
	}
	return true
}

@(private)
os_browse_stop :: proc(b: ^Browser) {
	link_stop(&b.link)
}

@(private = "file")
browse_main :: proc(b: ^Browser) {
	defer browser_release(b)
	defer link_close(&b.link)
	l := &b.link
	cache := new(Cache)
	defer free(cache)
	buf := make([]u8, MAX_PACKET)
	defer delete(buf)
	every := time.Second
	ask := time.tick_now()
	for {
		now := time.tick_now()
		if time.tick_diff(now, ask) <= 0 {
			questions, missing := cache_questions(cache)
			data := encode({questions = questions})
			for ip in l.ips[:l.count] {
				link_send(l, ip, data)
			}
			ask = time.tick_add(now, time.Second if missing else every)
			every = min(every * 3, ASK_MOST)
		}
		deadline := ask
		if next, any := cache_expire(cache, now); any && next._nsec < deadline._nsec {
			deadline = next
		}
		list: [MAX_FOUND]Found
		found_set(b, list[:cache_list(cache, list[:])])
		free_all(context.temp_allocator)

		woke := link_wait(l, deadline)
		if .Stop in woke {
			return
		}
		if .Addresses in woke && link_scan(l) {
			ask, every = time.tick_now(), time.Second
		}
		for _ in 0 ..< 64 {
			data, from := link_receive(l, buf) or_break
			// An answer comes from the port itself (RFC 6762, 6).
			if from.sin_port == u16be(l.port) {
				if p, ok := decode(data); ok {
					cache_take(cache, &p, time.tick_now())
				}
			}
			free_all(context.temp_allocator)
		}
	}
}

// The responder.

Announcer :: struct {
	link:   Link,
	thread: ^thread.Thread,
	logger: runtime.Logger,
	base:   string, // the name asked for
	sv:     Announced,
	label:  [MAX_LABEL + 8]u8, // sv.label's bytes
	txt:    [2]string,
}

@(private = "file")
Phase :: enum u8 {
	Probing, // asking whether the name is taken, three times
	Announcing, // saying it's here, twice
	Settled,
}

@(private)
os_announce :: proc(sv: Service, opts: Options) -> ^Announcer {
	context.allocator = runtime.heap_allocator()
	only: Maybe([4]u8)
	if one, ok := sv.address.?; ok {
		only = ([4]u8)(one)
	}
	l, ok := link_open(opts, only)
	if !ok {
		return nil
	}
	a := new(Announcer)
	a.link = l
	a.logger = context.logger
	a.base = strings.clone(label_cut(sv.name, MAX_LABEL))
	a.txt = {fmt.aprintf("protocol=%d", PROTOCOL), fmt.aprintf("id=%s", label_cut(sv.id, 100))}
	id := sv.id
	if id == "" {
		id = fmt.tprintf("%x", rand.uint64())
	}
	a.sv = {
		label = a.base,
		// Not the machine's own name, which avahi may answer for.
		host  = fmt.aprintf("tidalfast-%s.local", label_cut(id, 40)),
		port  = sv.port,
		txt   = a.txt[:],
	}
	a.thread = thread.create_and_start_with_poly_data(a, announce_main)
	if a.thread == nil {
		announcer_free(a)
		return nil
	}
	return a
}

@(private)
os_announce_stop :: proc(a: ^Announcer) {
	link_stop(&a.link)
	thread.join(a.thread)
	context.allocator = runtime.heap_allocator()
	thread.destroy(a.thread)
	announcer_free(a)
}

@(private = "file")
announcer_free :: proc(a: ^Announcer) {
	heap := runtime.heap_allocator()
	link_close(&a.link)
	delete(a.base, heap)
	delete(a.sv.host, heap)
	for s in a.txt {
		delete(s, heap)
	}
	free(a, heap)
}

@(private = "file")
EVERYTHING :: bit_set[Reply]{.Pointer, .Srv, .Txt, .Address}

@(private = "file")
send_records :: proc(a: ^Announcer, which: bit_set[Reply], goodbye := false) {
	for ip in a.link.ips[:a.link.count] {
		link_send(&a.link, ip, encode({response = true, records = records_of(&a.sv, which, ip, goodbye)}))
	}
}

@(private = "file")
announce_main :: proc(a: ^Announcer) {
	context.logger = a.logger
	l := &a.link
	buf := make([]u8, MAX_PACKET)
	defer delete(buf)
	phase := Phase.Probing
	step, tried := 0, 1
	next: Maybe(time.Tick) = time.tick_now()
	owed: bit_set[Reply] // to answer at owed_at
	owed_at, sent_at: time.Tick
	for {
		now := time.tick_now()
		if t, ok := next.?; ok && time.tick_diff(now, t) <= 0 {
			switch phase {
			case .Probing:
				if step == 3 {
					phase, step = .Announcing, 0
					log.infof("server: announcing \"%s\" on the network", a.sv.label)
					continue
				}
				q := []Question{{instance_name(a.sv.label), TYPE_ANY, CLASS_IN}}
				for ip in l.ips[:l.count] {
					link_send(l, ip, encode({questions = q, authorities = records_of(&a.sv, {.Srv}, ip)}))
				}
				step += 1
				next = time.tick_add(now, 250 * time.Millisecond)
			case .Announcing:
				send_records(a, EVERYTHING)
				sent_at = now
				step += 1
				next = time.tick_add(now, time.Second)
				if step == 2 {
					phase, next = .Settled, nil
				}
			case .Settled:
				next = nil
			}
		}
		if owed != {} && time.tick_diff(now, owed_at) <= 0 {
			send_records(a, owed)
			owed, sent_at = {}, now
		}
		free_all(context.temp_allocator)

		deadline := next
		if owed != {} && (deadline == nil || owed_at._nsec < deadline.?._nsec) {
			deadline = owed_at
		}
		woke := link_wait(l, deadline)
		if .Stop in woke {
			if phase != .Probing {
				send_records(a, EVERYTHING, goodbye = true)
			}
			return
		}
		if .Addresses in woke && link_scan(l) {
			// On another network the name may be taken.
			phase, step, next = .Probing, 0, time.tick_now()
			owed = {}
		}
		for _ in 0 ..< 64 {
			data, from := link_receive(l, buf) or_break
			defer free_all(context.temp_allocator)
			p, ok := decode(data)
			if !ok || (p.response && from.sin_port != u16be(l.port)) {
				continue
			}
			switch rival_in(&a.sv, &p) {
			case .Taken:
				tried += 1
				label := next_label(a.base, tried, context.temp_allocator)
				log.warnf("server: another device is called \"%s\", announcing \"%s\"", a.sv.label, label)
				a.sv.label = string(a.label[:copy(a.label[:], label)])
				phase, step, next = .Probing, 0, time.tick_now()
				if tried > 10 {
					next = time.tick_add(next.?, 5 * time.Second)
				}
				owed = {}
				continue
			case .Probing:
				if phase == .Probing {
					// It goes first. If it's still there after, the name's taken.
					step = 0
					next = time.tick_add(time.tick_now(), time.Second)
				}
			case .None:
			}
			if phase == .Probing {
				continue
			}
			which := replies_to(&a.sv, &p)
			if which == {} {
				continue
			}
			if from.sin_port != u16be(l.port) {
				answer_plain(a, &p, which, from)
				continue
			}
			// Others may answer the same question, so not all at once, and
			// not more than once a second.
			at := time.tick_add(time.tick_now(), time.Duration(rand.int_max(100) + 20) * time.Millisecond)
			if again := time.tick_add(sent_at, time.Second); again._nsec > at._nsec && len(p.authorities) == 0 {
				at = again
			}
			if owed == {} || at._nsec < owed_at._nsec {
				owed_at = at
			}
			owed += which
		}
	}
}

// answer_plain answers a plain DNS client, which asks from a port of its
// own, with a packet to it alone (RFC 6762, 6.7).
@(private = "file")
answer_plain :: proc(a: ^Announcer, p: ^Packet, which: bit_set[Reply], from: linux.Sock_Addr_In) {
	from := from
	l := &a.link
	if l.count == 0 {
		return
	}
	ip := l.ips[0]
	for one in l.ips[:l.count] {
		// Most likely the network it's on.
		if one[0] == from.sin_addr[0] && one[1] == from.sin_addr[1] && one[2] == from.sin_addr[2] {
			ip = one
		}
	}
	data := encode({id = p.id, response = true, questions = p.questions, records = records_of(&a.sv, which, ip, most = 10)})
	_, _ = linux.sendto(l.sock, data, {.NOSIGNAL}, &from)
}
