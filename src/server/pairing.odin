package server

// Pairing: how a client gets into the list of those the server lets in.
//
// Nothing happens until someone who can read the state folder runs
// `tidalfast-server pair`, which connects as the owner and opens a window.
// Clients that ask before that wait for it. While it's open, each waiting
// client in turn trades nonces with the server (channel/pairing.odin), and
// both screens show the code. The client is let in once both the owner and
// the client's user have said the codes match, and that closes the window.
// So a stranger on the network can neither make the server show a code nor
// be let in without the owner's yes.
//
// All of it is the main loop's.

import "core:fmt"
import "core:log"
import "core:net"
import "core:strings"
import "core:time"

import "../channel"
import "../playback"

// PAIR_WINDOW is how long the owner's window stays open, PAIR_WAIT how long
// a client may wait for one, PAIR_NONCE how long it may take to send its
// nonce, and PAIR_COMPARE how long the two people have for the code.
PAIR_WINDOW :: 10 * time.Minute
PAIR_WAIT :: 10 * time.Minute
PAIR_NONCE :: 10 * time.Second
PAIR_COMPARE :: 2 * time.Minute
// PAIR_TRIES codes at most are shown in any PAIR_SPAN, whoever asks, unless
// one of them led to a pairing. Each is one guess in a million for someone in
// between, and one more question the owner may answer without looking.
PAIR_TRIES :: 5
PAIR_SPAN :: 5 * time.Minute
// MAX_PAIRING clients may wait. The rest of MAX_CLIENTS stays free.
MAX_PAIRING :: 4

NOT_PAIRED :: "This client isn't paired with the server."
PAIR_FULL :: "Too many clients are waiting to pair."
PAIR_LATE :: "Pairing took too long."
PAIR_REFUSED :: "The codes didn't match, says the server's side."
PAIR_CLOSED :: "Pairing was stopped on the server."
PAIR_UNSAVED :: "The server couldn't save the pairing."
PAIR_LIMIT :: "Too many pairing attempts. Try again in a few minutes."
PAIR_NO_CODE :: "There's no code to confirm."
PAIR_BUSY :: "Another pairing window is open."

Pair_Step :: enum u8 {
	None,
	Nonce, // the client has the commitment and owes its nonce
	Compare, // both have the code
}

Pairing :: struct {
	owner:     ^Client, // the one with the window open, nil for none
	opened:    time.Tick,
	client:    ^Client, // whose turn it is
	step:      Pair_Step,
	since:     time.Tick, // step
	nonce:     channel.Nonce,
	client_ok: bool,
	owner_ok:  bool,
	tries:     [PAIR_TRIES]time.Tick, // the last ones, oldest first
	count:     int,
	asked:     u64, // goes up with every client that asks, for the order
}

// pairing_run starts with the next waiting client if there's a window and
// nobody's turn.
@(private)
pairing_run :: proc(srv: ^Server) {
	p := &srv.pairing
	if p.owner == nil || p.client != nil {
		return
	}
	next: ^Client
	for c in srv.clients {
		if c.pair_turn != 0 && !c.leaving && (next == nil || c.pair_turn < next.pair_turn) {
			next = c
		}
	}
	if next == nil {
		return
	}
	now := time.tick_now()
	for p.count > 0 && time.tick_diff(p.tries[0], now) >= srv.opts.pair_span {
		copy(p.tries[:], p.tries[1:p.count])
		p.count -= 1
	}
	if p.count == PAIR_TRIES {
		log.warn("server: too many pairing attempts, closing the window")
		send(p.owner, error_line(PAIR_LIMIT, allocator = context.temp_allocator))
		p.owner = nil
		return
	}
	p.tries[p.count] = now
	p.count += 1
	p.client = next
	p.step, p.since = .Nonce, now
	p.nonce = channel.nonce_new()
	p.client_ok, p.owner_ok = false, false
	c := channel.commitment(&next.channel.hash, &p.nonce)
	send(next, fmt.tprintf(`{{"type":"pair","step":"commitment","value":"%s"}}` + "\n", channel.nonce_hex(&c, context.temp_allocator)))
}

// pairing_drop ends the turn of the client whose turn it is, and tells the
// owner why. With told, the client hears it too and is hung up on.
@(private)
pairing_drop :: proc(srv: ^Server, why: string, told := true) {
	p := &srv.pairing
	c := p.client
	if c == nil {
		return
	}
	p.client, p.step, p.nonce = nil, .None, {}
	c.pair_turn = 0
	if p.owner != nil {
		send(p.owner, pair_done_line(false, why, &c.pair_name))
	}
	if told {
		dismiss(c, why)
	}
}

// pairing_gone forgets a connection that ended.
@(private)
pairing_gone :: proc(srv: ^Server, c: ^Client) {
	p := &srv.pairing
	if p.client == c {
		pairing_drop(srv, "It hung up.", told = false)
	}
	if p.owner == c {
		p.owner = nil
		pairing_drop(srv, PAIR_CLOSED)
	}
}

// pairing_check ends what took too long, and says how long until it has to
// look again.
@(private)
pairing_check :: proc(srv: ^Server, now: time.Tick) -> (left: time.Duration) {
	p := &srv.pairing
	left = PAIR_WINDOW
	if p.owner != nil {
		left = PAIR_WINDOW - time.tick_diff(p.opened, now)
		if left <= 0 {
			send(p.owner, error_line(PAIR_LATE, allocator = context.temp_allocator))
			p.owner = nil
			pairing_drop(srv, PAIR_CLOSED)
			return PAIR_WINDOW
		}
	}
	if p.client != nil {
		turn := (PAIR_NONCE if p.step == .Nonce else PAIR_COMPARE) - time.tick_diff(p.since, now)
		if turn <= 0 {
			pairing_drop(srv, PAIR_LATE)
			wake() // for the next one's turn
			return left
		}
		left = min(left, turn)
	}
	return left
}

// pair_ask is a client that wants to be let in.
@(private)
pair_ask :: proc(srv: ^Server, cmd: ^Command) -> (problem: string) {
	c := cmd.client
	if c.pair_turn != 0 {
		return "The client asked to pair already."
	}
	waiting := 0
	for other in srv.clients {
		waiting += int(other.pair_turn != 0)
	}
	if waiting >= MAX_PAIRING {
		return PAIR_FULL
	}
	srv.pairing.asked += 1
	c.pair_turn = srv.pairing.asked
	c.pair_since = time.tick_now()
	c.pair_name = printable(cmd.text)
	log.infof("server: a client at %s asks to pair", net.address_to_string(c.peer.address, context.temp_allocator))
	send(c, `{"type":"pair","step":"wait"}` + "\n")
	return ""
}

@(private)
pair_nonce :: proc(srv: ^Server, cmd: ^Command) -> (problem: string) {
	p := &srv.pairing
	c := cmd.client
	if p.client != c || p.step != .Nonce {
		return "It isn't the client's turn to pair."
	}
	p.step, p.since = .Compare, time.tick_now()
	code := channel.code(&c.channel.hash, &cmd.nonce, &p.nonce)
	send(c, fmt.tprintf(`{{"type":"pair","step":"nonce","value":"%s"}}` + "\n", channel.nonce_hex(&p.nonce, context.temp_allocator)))
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, `{{"type":"pairing","code":"%s","address":"%s","name":`, string(code[:]), net.address_to_string(c.peer.address, context.temp_allocator))
	write_json_string(&b, playback.small_str(&c.pair_name))
	strings.write_string(&b, "}\n")
	send(p.owner, strings.to_string(b))
	return ""
}

// pair_agree is the client's user saying that the codes match, and
// pair_answer is the owner's say.
@(private)
pair_agree :: proc(srv: ^Server, cmd: ^Command) -> (problem: string) {
	p := &srv.pairing
	if p.client != cmd.client || p.step != .Compare {
		return PAIR_NO_CODE
	}
	p.client_ok = true
	pair_finish(srv)
	return ""
}

@(private)
pair_answer :: proc(srv: ^Server, cmd: ^Command) -> (problem: string) {
	p := &srv.pairing
	if p.owner != cmd.client || p.client == nil || p.step != .Compare {
		return PAIR_NO_CODE
	}
	if !cmd.on {
		pairing_drop(srv, PAIR_REFUSED)
		return ""
	}
	p.owner_ok = true
	pair_finish(srv)
	return ""
}

@(private = "file")
pair_finish :: proc(srv: ^Server) {
	p := &srv.pairing
	if !p.client_ok || !p.owner_ok {
		return
	}
	c := p.client
	if !paired_add(&srv.paired, c.channel.peer, c.pair_name) {
		pairing_drop(srv, PAIR_UNSAVED)
		return
	}
	log.info("server: paired with a client")
	client_access(c, .Paired)
	c.pair_turn = 0
	c.joined = time.tick_now() // it still has to say hello
	send(c, `{"type":"paired"}` + "\n")
	send(p.owner, pair_done_line(true, "", &c.pair_name))
	tries := p.asked
	p^ = {asked = tries}
}

@(private = "file")
pair_done_line :: proc(ok: bool, message: string, name: ^playback.Small) -> string {
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, `{{"type":"pair_done","ok":%v,"message":`, ok)
	write_json_string(&b, message)
	strings.write_string(&b, `,"name":`)
	write_json_string(&b, playback.small_str(name))
	strings.write_string(&b, "}\n")
	return strings.to_string(b)
}

// printable is s without control characters. A client that isn't paired yet
// chose it, and the owner's terminal shows it.
@(private = "file")
printable :: proc(s: string) -> playback.Small {
	b := strings.builder_make(context.temp_allocator)
	for r in s {
		// Below space, DEL and C1, the marks that turn text around, and what
		// takes no room.
		switch r {
		case 0 ..< 0x20, 0x7f ..= 0x9f, 0x200b ..= 0x200f, 0x2028 ..= 0x202e, 0x2060 ..= 0x206f, 0xfeff, 0xfffd:
		case:
			strings.write_rune(&b, r)
		}
	}
	name := strings.trim_space(strings.to_string(b))
	return playback.small(name if name != "" else "Unnamed")
}

// clients_line lists the paired clients for the owner.
@(private)
clients_line :: proc(srv: ^Server, id: Maybe(i64)) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"type":"clients"`)
	write_id(&b, id)
	strings.write_string(&b, `,"clients":[`)
	for &c, i in srv.paired.list[:srv.paired.count] {
		online := false
		for other in srv.clients {
			online ||= other.access == .Paired && !other.leaving && channel.key_equal(other.channel.peer, c.key)
		}
		fmt.sbprintf(&b, `%s{{"client":"%s","paired":%d,"connected":%v,"name":`, "," if i > 0 else "", channel.key_id(c.key, context.temp_allocator), c.paired, online)
		write_json_string(&b, playback.small_str(&c.name))
		strings.write_byte(&b, '}')
	}
	strings.write_string(&b, "]}\n")
	return strings.to_string(b)
}

// client_forget takes a client off the list and hangs up on it.
@(private)
client_forget :: proc(srv: ^Server, id: string) -> (problem: string) {
	at := paired_find_id(&srv.paired, id)
	if at < 0 {
		return "No paired client has that id."
	}
	key := srv.paired.list[at].key
	if !paired_remove(&srv.paired, at) {
		return "The list of paired clients couldn't be saved."
	}
	for c in srv.clients {
		if c.access == .Paired && channel.key_equal(c.channel.peer, key) {
			client_access(c, .Unpaired)
			dismiss(c, NOT_PAIRED)
		}
	}
	log.info("server: forgot a paired client")
	return ""
}
