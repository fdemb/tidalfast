package discovery

// DNS packets as mDNS uses them (RFC 6762 and 6763), and what a querier
// and a responder make of them. No sockets here, so the tests run it on
// every OS. The packets come from anyone on the network: every read checks
// the bounds, one thing wrong drops the whole packet, and what's kept of
// them has a fixed size.

import "base:runtime"
import "core:strings"
import "core:time"
import "core:unicode/utf8"

import "../playback"

MAX_PACKET :: 9000 // mDNS's limit

TYPE_A :: 1
TYPE_PTR :: 12
TYPE_TXT :: 16
TYPE_SRV :: 33
TYPE_ANY :: 255
CLASS_IN :: 1
// The top bit of a class: in a question, that it wants a unicast answer, and
// in a record, that it replaces the ones a cache has.
CLASS_TOP :: 0x8000

SERVICE_NAME :: SERVICE + ".local"
SERVICES_NAME :: "_services._dns-sd._udp.local"

TTL_HOST :: 120 // seconds, for SRV and A
TTL_OTHER :: 4500

// Question and Record names are in text, with a dot between labels and a
// backslash before a dot or a backslash in one.
Question :: struct {
	name:  string,
	type:  u16,
	class: u16,
}

Srv :: struct {
	port:   int,
	target: string,
}

Record :: struct {
	name: string,
	type: u16,
	class: u16,
	ttl:  u32,
	data: union {
		string, // PTR
		Srv,
		[]string, // TXT
		[4]u8, // A
	}, // nil for another type
}

Packet :: struct {
	id:          u16,
	response:    bool,
	questions:   []Question,
	records:     []Record, // the answers and the additional ones
	authorities: []Record,
}

@(private = "file")
Reader :: struct {
	data: []u8,
	at:   int,
}

@(private = "file")
read_u16 :: proc(r: ^Reader) -> (v: u16, ok: bool) {
	if r.at + 2 > len(r.data) {
		return 0, false
	}
	v = u16(r.data[r.at]) << 8 | u16(r.data[r.at + 1])
	r.at += 2
	return v, true
}

@(private = "file")
read_u32 :: proc(r: ^Reader) -> (v: u32, ok: bool) {
	hi := read_u16(r) or_return
	lo := read_u16(r) or_return
	return u32(hi) << 16 | u32(lo), true
}

// read_name reads a name, following its pointers. Each one has to point
// before the last, so they end.
@(private = "file")
read_name :: proc(r: ^Reader, a: runtime.Allocator) -> (name: string, ok: bool) {
	b := strings.builder_make(a)
	at, before := r.at, r.at
	jumped := false
	total := 0
	for {
		if at >= len(r.data) {
			return "", false
		}
		n := int(r.data[at])
		switch {
		case n == 0:
			if !jumped {
				r.at = at + 1
			}
			return strings.to_string(b), true
		case n & 0xc0 == 0xc0:
			if at + 1 >= len(r.data) {
				return "", false
			}
			to := (n & 0x3f) << 8 | int(r.data[at + 1])
			if to >= before {
				return "", false
			}
			if !jumped {
				r.at = at + 2
				jumped = true
			}
			at, before = to, to
		case n > MAX_LABEL:
			return "", false
		case:
			total += n + 1
			if at + 1 + n > len(r.data) || total > 254 {
				return "", false
			}
			if strings.builder_len(b) > 0 {
				strings.write_byte(&b, '.')
			}
			write_escaped(&b, string(r.data[at + 1:][:n]))
			at += 1 + n
		}
	}
}

@(private)
write_escaped :: proc(b: ^strings.Builder, label: string) {
	for c in transmute([]u8)label {
		if c == '.' || c == '\\' {
			strings.write_byte(b, '\\')
		}
		strings.write_byte(b, c)
	}
}

decode :: proc(data: []u8, a := context.temp_allocator) -> (p: Packet, ok: bool) {
	if len(data) > MAX_PACKET {
		return {}, false
	}
	r := Reader{data = data}
	p.id = read_u16(&r) or_return
	flags := read_u16(&r) or_return
	p.response = flags & 0x8000 != 0
	if flags & 0x7800 != 0 {
		return {}, false // not a query or its answer
	}
	counts: [4]int
	for &n in counts {
		v := read_u16(&r) or_return
		n = int(v)
	}
	questions := make([dynamic]Question, a)
	for _ in 0 ..< counts[0] {
		q: Question
		q.name = read_name(&r, a) or_return
		q.type = read_u16(&r) or_return
		q.class = read_u16(&r) or_return
		append(&questions, q)
	}
	records, authorities := make([dynamic]Record, a), make([dynamic]Record, a)
	for n, section in counts[1:] {
		for _ in 0 ..< n {
			rec := read_record(&r, a) or_return
			append(&authorities if section == 1 else &records, rec)
		}
	}
	p.questions, p.records, p.authorities = questions[:], records[:], authorities[:]
	return p, true
}

@(private = "file")
read_record :: proc(r: ^Reader, a: runtime.Allocator) -> (rec: Record, ok: bool) {
	rec.name = read_name(r, a) or_return
	rec.type = read_u16(r) or_return
	rec.class = read_u16(r) or_return
	rec.ttl = read_u32(r) or_return
	size := read_u16(r) or_return
	end := r.at + int(size)
	if end > len(r.data) {
		return {}, false
	}
	// A name in the data can point back into the packet, but not run past
	// the data's end.
	inner := Reader{r.data[:end], r.at}
	switch rec.type {
	case TYPE_PTR:
		rec.data = read_name(&inner, a) or_return
	case TYPE_SRV:
		inner.at += 4 // priority and weight
		srv: Srv
		port := read_u16(&inner) or_return
		srv.port = int(port)
		srv.target = read_name(&inner, a) or_return
		rec.data = srv
	case TYPE_TXT:
		entries := make([dynamic]string, a)
		for inner.at < end {
			n := int(r.data[inner.at])
			if inner.at + 1 + n > end {
				return {}, false
			}
			append(&entries, strings.clone(string(r.data[inner.at + 1:][:n]), a))
			inner.at += 1 + n
		}
		rec.data = entries[:]
	case TYPE_A:
		if size != 4 {
			return {}, false
		}
		ip: [4]u8
		copy(ip[:], r.data[r.at:end])
		rec.data = ip
		inner.at = end
	case:
		inner.at = end
	}
	if inner.at != end {
		return {}, false
	}
	r.at = end
	return rec, true
}

@(private = "file")
write_u16 :: proc(b: ^[dynamic]u8, v: u16) {
	append(b, u8(v >> 8), u8(v))
}

// write_name writes a name in text without shortening it by pointers.
@(private = "file")
write_name :: proc(b: ^[dynamic]u8, name: string) {
	start := len(b)
	append(b, 0)
	for i := 0; i < len(name); i += 1 {
		c := name[i]
		if c == '.' {
			b[start] = u8(len(b) - start - 1)
			start = len(b)
			append(b, 0)
			continue
		}
		if c == '\\' && i + 1 < len(name) {
			i += 1
			c = name[i]
		}
		append(b, c)
	}
	b[start] = u8(len(b) - start - 1)
	if b[start] != 0 {
		append(b, 0)
	}
}

// encode is p as a packet. Its names' labels and TXT entries have to fit
// their limits.
encode :: proc(p: Packet, a := context.temp_allocator) -> []u8 {
	b := make([dynamic]u8, a)
	write_u16(&b, p.id)
	write_u16(&b, 0x8400 if p.response else 0)
	write_u16(&b, u16(len(p.questions)))
	write_u16(&b, u16(len(p.records)))
	write_u16(&b, u16(len(p.authorities)))
	write_u16(&b, 0)
	for q in p.questions {
		write_name(&b, q.name)
		write_u16(&b, q.type)
		write_u16(&b, q.class)
	}
	for list in ([2][]Record{p.records, p.authorities}) {
		for rec in list {
			write_name(&b, rec.name)
			write_u16(&b, rec.type)
			write_u16(&b, rec.class)
			write_u16(&b, u16(rec.ttl >> 16))
			write_u16(&b, u16(rec.ttl))
			size := len(b)
			write_u16(&b, 0)
			switch d in rec.data {
			case string:
				write_name(&b, d)
			case Srv:
				append(&b, 0, 0, 0, 0)
				write_u16(&b, u16(d.port))
				write_name(&b, d.target)
			case []string:
				for e in d {
					append(&b, u8(len(e)))
					append(&b, e)
				}
				if len(d) == 0 {
					append(&b, 0)
				}
			case [4]u8:
				append(&b, d[0], d[1], d[2], d[3])
			}
			n := len(b) - size - 2
			b[size], b[size + 1] = u8(n >> 8), u8(n)
		}
	}
	return b[:]
}

@(private)
same_name :: proc(a, b: string) -> bool {
	return strings.equal_fold(a, b)
}

// instance_name is label's full name.
instance_name :: proc(label: string, a := context.temp_allocator) -> string {
	b := strings.builder_make(a)
	write_escaped(&b, label)
	strings.write_string(&b, "." + SERVICE_NAME)
	return strings.to_string(b)
}

// instance_label is the label of a full name of our service, unescaped.
// ok is false for any other name and for a label not fit to show.
@(private)
instance_label :: proc(name: string) -> (label: Small, ok: bool) {
	SUFFIX :: "." + SERVICE_NAME
	if len(name) <= len(SUFFIX) || !same_name(name[len(name) - len(SUFFIX):], SUFFIX) {
		return {}, false
	}
	s := name[:len(name) - len(SUFFIX)]
	buf: [MAX_LABEL]u8
	n := 0
	for i := 0; i < len(s); i += 1 {
		c := s[i]
		if c == '.' {
			return {}, false // more than one label
		}
		if c == '\\' && i + 1 < len(s) {
			i += 1
			c = s[i]
		}
		if n == len(buf) || c < 0x20 || c == 0x7f {
			return {}, false
		}
		buf[n] = c
		n += 1
	}
	if n == 0 || !utf8.valid_string(string(buf[:n])) {
		return {}, false
	}
	return playback.small(string(buf[:n])), true
}

// Cache is what a querier has heard, up to MAX_FOUND servers.
Cache :: struct {
	instances: [MAX_FOUND]Instance,
	count:     int,
}

@(private)
Instance :: struct {
	label:    Small,
	expires:  time.Tick, // the PTR's
	has_srv:  bool,
	srv_ends: time.Tick,
	port:     int,
	target:   Small,
	has_txt:  bool,
	speaks:   bool,
	id:       Small,
	has_ip:   bool, // target's address
	ip_ends:  time.Tick,
	ip:       [4]u8,
}

@(private = "file")
find_instance :: proc(c: ^Cache, label: ^Small) -> int {
	for &in_, i in c.instances[:c.count] {
		if same_name(playback.small_str(&in_.label), playback.small_str(label)) {
			return i
		}
	}
	return -1
}

@(private = "file")
drop_instance :: proc(c: ^Cache, i: int) {
	copy(c.instances[i:c.count], c.instances[i + 1:c.count])
	c.count -= 1
}

@(private = "file")
ttl_end :: proc(now: time.Tick, ttl: u32) -> time.Tick {
	// A day is long for a machine that may be switched off.
	return time.tick_add(now, time.Duration(min(ttl, 24 * 60 * 60)) * time.Second)
}

// cache_take takes a response in. The records of one server come in any
// order, so it goes through them by type. Those that say nothing about a
// server known by its PTR are left out, so nobody can fill the cache.
cache_take :: proc(c: ^Cache, p: ^Packet, now: time.Tick) {
	if !p.response {
		return
	}
	for &rec in p.records {
		to, is_ptr := rec.data.(string)
		if !is_ptr || rec.type != TYPE_PTR || !same_name(rec.name, SERVICE_NAME) {
			continue
		}
		label, ok := instance_label(to)
		if !ok {
			continue
		}
		i := find_instance(c, &label)
		if rec.ttl == 0 {
			if i >= 0 {
				drop_instance(c, i)
			}
			continue
		}
		if i < 0 {
			if c.count == len(c.instances) {
				continue
			}
			i = c.count
			c.count += 1
			c.instances[i] = {label = label}
		}
		c.instances[i].expires = ttl_end(now, rec.ttl)
	}
	for &rec in p.records {
		label, ok := instance_label(rec.name)
		if !ok {
			continue
		}
		i := find_instance(c, &label)
		if i < 0 {
			continue
		}
		in_ := &c.instances[i]
		#partial switch d in rec.data {
		case Srv:
			if rec.ttl == 0 || d.port == 0 || len(d.target) > len(in_.target.buf) {
				in_.has_srv = false
				continue
			}
			target := playback.small(d.target)
			if target != in_.target {
				in_.has_ip = false
			}
			in_.has_srv, in_.srv_ends = true, ttl_end(now, rec.ttl)
			in_.port, in_.target = d.port, target
		case []string:
			in_.has_txt = true
			in_.speaks = speaks(d)
			in_.id = {}
			if id := txt_value(d, "id"); utf8.valid_string(id) {
				in_.id = playback.small(id)
			}
		}
	}
	for &rec in p.records {
		ip, is_a := rec.data.([4]u8)
		if !is_a || rec.ttl == 0 {
			continue
		}
		for &in_ in c.instances[:c.count] {
			if in_.has_srv && same_name(playback.small_str(&in_.target), rec.name) {
				in_.has_ip, in_.ip, in_.ip_ends = true, ip, ttl_end(now, rec.ttl)
			}
		}
	}
}

// cache_expire drops what's too old, and returns when the next thing is, or
// false with nothing kept.
cache_expire :: proc(c: ^Cache, now: time.Tick) -> (next: time.Tick, any: bool) {
	past :: proc(t, now: time.Tick) -> bool {
		return time.tick_diff(now, t) <= 0
	}
	sooner :: proc(next: ^time.Tick, any: ^bool, t: time.Tick) {
		if !any^ || t._nsec < next._nsec {
			next^, any^ = t, true
		}
	}
	for i := 0; i < c.count; {
		in_ := &c.instances[i]
		if past(in_.expires, now) {
			drop_instance(c, i)
			continue
		}
		in_.has_srv &&= !past(in_.srv_ends, now)
		in_.has_ip &&= !past(in_.ip_ends, now)
		sooner(&next, &any, in_.expires)
		if in_.has_srv {
			sooner(&next, &any, in_.srv_ends)
		}
		if in_.has_ip {
			sooner(&next, &any, in_.ip_ends)
		}
		i += 1
	}
	return
}

// cache_list is the servers there's enough about to connect to.
cache_list :: proc(c: ^Cache, out: []Found) -> (n: int) {
	each: for &in_ in c.instances[:c.count] {
		if n == len(out) {
			return
		}
		if !in_.has_srv || !in_.has_ip || !in_.has_txt || !in_.speaks {
			continue
		}
		for &f in out[:n] {
			// Under two names for a moment, as after it changed its name.
			if in_.id.len > 0 && f.id == in_.id {
				continue each
			}
		}
		out[n] = {name = in_.label, id = in_.id, address = playback.small(ip_port(in_.ip, in_.port))}
		n += 1
	}
	return
}

@(private)
ip_port :: proc(ip: [4]u8, port: int) -> string {
	b := strings.builder_make(context.temp_allocator)
	for v, i in ip {
		if i > 0 {
			strings.write_byte(&b, '.')
		}
		strings.write_int(&b, int(v))
	}
	strings.write_byte(&b, ':')
	strings.write_int(&b, port)
	return strings.to_string(b)
}

// cache_questions is what to ask: who's there, and what's missing about
// those known. missing says whether there's any of the latter.
cache_questions :: proc(c: ^Cache, a := context.temp_allocator) -> (questions: []Question, missing: bool) {
	out := make([dynamic]Question, a)
	append(&out, Question{SERVICE_NAME, TYPE_PTR, CLASS_IN})
	for &in_ in c.instances[:c.count] {
		if !in_.has_srv || !in_.has_txt {
			append(&out, Question{instance_name(playback.small_str(&in_.label), a), TYPE_ANY, CLASS_IN})
		} else if in_.speaks && !in_.has_ip {
			append(&out, Question{strings.clone(playback.small_str(&in_.target), a), TYPE_A, CLASS_IN})
		}
	}
	return out[:], len(out) > 1
}

// Announced is a server's records. All its strings live as long as it.
Announced :: struct {
	label: string, // the instance's, which may have a number for not being the only one
	host:  string, // the name its address is under, ours alone
	port:  int,
	txt:   []string,
}

// Reply is which of a server's records a packet asks for.
Reply :: enum u8 {
	Services, // the PTR from the list of all services
	Pointer, // the PTR to the instance
	Srv,
	Txt,
	Address,
}

// replies_to is what sv has to answer p with, additional records included.
replies_to :: proc(sv: ^Announced, p: ^Packet) -> (out: bit_set[Reply]) {
	if p.response {
		return
	}
	full := instance_name(sv.label)
	for q in p.questions {
		if q.class &~ CLASS_TOP != CLASS_IN && q.class &~ CLASS_TOP != TYPE_ANY {
			continue
		}
		wants :: proc(q: Question, type: u16) -> bool {
			return q.type == type || q.type == TYPE_ANY
		}
		switch {
		case same_name(q.name, SERVICES_NAME) && wants(q, TYPE_PTR):
			out += {.Services}
		case same_name(q.name, SERVICE_NAME) && wants(q, TYPE_PTR):
			out += {.Pointer, .Srv, .Txt, .Address}
		case same_name(q.name, full):
			if wants(q, TYPE_SRV) {
				out += {.Srv, .Address}
			}
			if wants(q, TYPE_TXT) {
				out += {.Txt}
			}
		case same_name(q.name, sv.host) && wants(q, TYPE_A):
			out += {.Address}
		}
	}
	return
}

// records_of are the records which names, with ip the address on the
// network they go out to. goodbye gives them a TTL of 0, and most is a cap
// on it.
records_of :: proc(sv: ^Announced, which: bit_set[Reply], ip: [4]u8, goodbye := false, most: u32 = max(u32), a := context.temp_allocator) -> []Record {
	out := make([dynamic]Record, a)
	host_ttl: u32 = 0 if goodbye else min(TTL_HOST, most)
	ttl: u32 = 0 if goodbye else min(TTL_OTHER, most)
	full := instance_name(sv.label, a)
	// A plain DNS client's cache would take the top bit for another class.
	own: u16 = CLASS_IN if most < TTL_HOST else CLASS_IN | CLASS_TOP
	if .Services in which {
		append(&out, Record{SERVICES_NAME, TYPE_PTR, CLASS_IN, ttl, SERVICE_NAME})
	}
	if .Pointer in which {
		append(&out, Record{SERVICE_NAME, TYPE_PTR, CLASS_IN, ttl, full})
	}
	if .Srv in which {
		append(&out, Record{full, TYPE_SRV, own, host_ttl, Srv{sv.port, sv.host}})
	}
	if .Txt in which {
		append(&out, Record{full, TYPE_TXT, own, ttl, sv.txt})
	}
	if .Address in which {
		append(&out, Record{sv.host, TYPE_A, own, host_ttl, ip})
	}
	return out[:]
}

// Rival is what a packet says about the instance's name.
Rival :: enum u8 {
	None,
	Taken, // another machine has it
	Probing, // another is asking for it too, and goes first
}

rival_in :: proc(sv: ^Announced, p: ^Packet) -> Rival {
	full := instance_name(sv.label)
	for rec in (p.records if p.response else p.authorities) {
		srv, ok := rec.data.(Srv)
		if !ok || !same_name(rec.name, full) || (same_name(srv.target, sv.host) && srv.port == sv.port) {
			continue
		}
		if p.response {
			if rec.ttl > 0 {
				return .Taken
			}
		} else if srv.port > sv.port || (srv.port == sv.port && strings.to_lower(srv.target, context.temp_allocator) > strings.to_lower(sv.host, context.temp_allocator)) {
			// The RFC compares the data's bytes, and this is their order for
			// two of our servers.
			return .Probing
		}
	}
	return .None
}

// next_label is the name to try after the nth is taken: base, base (2) and
// so on.
next_label :: proc(base: string, n: int, a: runtime.Allocator) -> string {
	b := strings.builder_make(a)
	strings.write_string(&b, label_cut(base, MAX_LABEL - 8))
	strings.write_string(&b, " (")
	strings.write_int(&b, n)
	strings.write_byte(&b, ')')
	return strings.to_string(b)
}
