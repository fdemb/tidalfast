package tidal_tests

import "core:encoding/json"
import "core:fmt"
import "core:net"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"
import "core:time"

import "../src/channel"
import "../src/playback"
import "../src/remote"
import "../src/server"
import "../src/tidal"

// Who a tidalfast-server lets in, and what they may do there: pairing,
// pinned keys, and giving the server a TIDAL login.

// STRANGER_KEY is a client the test servers don't know.
STRANGER_KEY :: channel.Key{0 ..= 31 = 0x77}

// Noise_Conn is an encrypted connection the test drives line by line.
Noise_Conn :: struct {
	link:   channel.Channel,
	buf:    [dynamic]u8,
	closed: bool,
}

noise_dial :: proc(r: ^Running, private: channel.Key) -> (c: Noise_Conn, ok: bool) {
	socket, err := net.dial_tcp(net.Endpoint{net.IP4_Loopback, r.srv.port})
	if err != nil {
		return
	}
	net.set_option(socket, .Receive_Timeout, 5 * time.Second)
	private := private
	if why, _ := channel.connect(&c.link, socket, &private, r.srv.public); why != .None {
		net.close(socket)
		return
	}
	c.buf = make([dynamic]u8)
	return c, true
}

noise_hang_up :: proc(c: ^Noise_Conn) {
	net.close(c.link.socket)
	channel.destroy(&c.link)
	delete(c.buf)
}

noise_say :: proc(c: ^Noise_Conn, line: string) {
	channel.write(&c.link, transmute([]u8)fmt.tprintf("%s\n", line))
}

// noise_next is the server's next line of a type. nil when the connection
// ends first.
noise_next :: proc(c: ^Noise_Conn, type: string) -> json.Object {
	for {
		if nl, found := slice.linear_search(c.buf[:], '\n'); found {
			v, _ := json.parse(c.buf[:nl], .JSON, true, context.temp_allocator)
			remove_range(&c.buf, 0, nl + 1)
			obj, _ := v.(json.Object)
			if text_of(obj, "type") == type {
				return obj
			}
			continue
		}
		chunk: [4 << 10]u8
		n := channel.read(&c.link, chunk[:])
		if n == 0 {
			c.closed = true
			return nil
		}
		append(&c.buf, ..chunk[:n])
	}
}

text_of :: proc(obj: json.Object, key: string) -> string {
	s, _ := obj[key].(json.String)
	return s
}

pairing_server :: proc(t: ^testing.T, opts: server.Options) -> (r: Running, owner: Noise_Conn, ok: bool) {
	opts := opts
	opts.name, opts.fake, opts.volume = "Kitchen", true, 0.5
	r, ok = server_start(opts)
	if !testing.expect(t, ok) {
		return
	}
	owner, ok = noise_dial(&r, SERVER_KEY)
	if !testing.expect(t, ok) {
		server_end(&r)
	}
	return
}

pair_answer :: proc(owner: ^Noise_Conn, yes: bool) {
	noise_say(owner, fmt.tprintf(`{{"cmd":"pair_answer","ok":%v}}`, yes))
}

// What pairing is for: a client that isn't known shows the code the server
// shows, both sides say yes, and from then on it gets in with the key it
// pinned, after the server has restarted too.
@(test)
pairing_lets_a_client_in :: proc(t: ^testing.T) {
	dir := temp_dir(t)
	defer os.remove_all(dir)
	path := fmt.tprintf("%s/clients.json", dir)
	r, owner, ok := pairing_server(t, {paired = {path = path}})
	if !ok {
		return
	}
	defer noise_hang_up(&owner)
	p := peer_at(&r, {key = STRANGER_KEY, pair = true, name = "Laptop\x1b[31m"})
	testing.expect(t, peer_until(&p, proc(p: ^Remote_Peer) -> bool {return p.waiting}), "it waits for the owner")
	testing.expect_value(t, p.code, nil)

	noise_say(&owner, `{"cmd":"pair_open"}`)
	shown := noise_next(&owner, "pairing")
	testing.expect_value(t, text_of(shown, "name"), "Laptop[31m")
	testing.expect_value(t, text_of(shown, "address"), "127.0.0.1")
	testing.expect(t, peer_until(&p, proc(p: ^Remote_Peer) -> bool {return p.code != nil}))
	code := p.code.? or_else {}
	testing.expect_value(t, string(code[:]), text_of(shown, "code"))

	// One side alone isn't enough.
	pair_answer(&owner, true)
	time.sleep(50 * time.Millisecond)
	peer_take(&p)
	testing.expect_value(t, p.paired, nil)
	testing.expect_value(t, p.online, 0)
	remote.pair_confirm(p.c)
	testing.expect(t, peer_until(&p, has_status), "it's let in")
	testing.expect_value(t, p.paired, key_public(SERVER_KEY))
	done := noise_next(&owner, "pair_done")
	testing.expect(t, done["ok"].(json.Boolean) or_else false)
	port := r.srv.port
	peer_close(&p)
	server_end(&r)

	saved, read := server.paired_load(path)
	testing.expect(t, read)
	testing.expect_value(t, saved.count, 1)
	when ODIN_OS != .Windows {
		info, _ := os.stat(path, context.temp_allocator)
		testing.expect_value(t, info.mode, os.Permissions{.Read_User, .Write_User})
	}
	r, ok = server_start({name = "Kitchen", fake = true, paired = saved, listen = {port = port}})
	testing.expect(t, ok)
	if !ok {
		return
	}
	defer server_end(&r)
	again := peer_at(&r, {key = STRANGER_KEY})
	defer peer_close(&again)
	testing.expect(t, peer_until(&again, has_status), "no pairing the second time")
}

@(test)
pairing_ends_with_a_no :: proc(t: ^testing.T) {
	r, owner, ok := pairing_server(t, {})
	if !ok {
		return
	}
	defer server_end(&r)
	defer noise_hang_up(&owner)
	noise_say(&owner, `{"cmd":"pair_open"}`)
	p := peer_at(&r, {key = STRANGER_KEY, pair = true, name = "Laptop"})
	defer peer_close(&p)
	noise_next(&owner, "pairing")
	testing.expect(t, peer_until(&p, proc(p: ^Remote_Peer) -> bool {return p.code != nil}))
	remote.pair_confirm(p.c)
	pair_answer(&owner, false)
	testing.expect(t, peer_until(&p, proc(p: ^Remote_Peer) -> bool {return p.offline > 0}))
	testing.expect_value(t, p.why, remote.Why.Pair_Failed)
	testing.expect_value(t, playback.small_str(&p.reason), server.PAIR_REFUSED)
	testing.expect(t, p.final && p.paired == nil && p.online == 0)
	time.sleep(100 * time.Millisecond)
	peer_take(&p)
	testing.expect_value(t, p.offline, 1)

	// The owner hanging up ends one under way.
	noise_next(&owner, "pair_done")
	remote.retry_now(p.c)
	noise_next(&owner, "pairing")
	net.shutdown(owner.link.socket, .Both)
	testing.expect(t, peer_until(&p, proc(p: ^Remote_Peer) -> bool {return p.offline > 1}))
	testing.expect_value(t, playback.small_str(&p.reason), server.PAIR_CLOSED)
}

// Whatever else a client that isn't paired sends gets an error and the end
// of the connection, and does nothing.
@(test)
unpaired_clients_can_only_pair :: proc(t: ^testing.T) {
	r, owner, ok := pairing_server(t, {})
	if !ok {
		return
	}
	defer server_end(&r)
	defer noise_hang_up(&owner)
	for line in ([]string {
			`{"cmd":"hello","protocol":2}`,
			`{"cmd":"volume","value":0.1}`,
			play_line(1, 0),
			`{"cmd":"queue"}`,
			`{"cmd":"ping"}`,
			`{"cmd":"login_begin"}`,
			`{"cmd":"login_finish","redirect":"https://tidal.com/android/login/auth?code=x"}`,
			`{"cmd":"logout"}`,
			`{"cmd":"clients"}`,
			`{"cmd":"pair_open"}`,
			`{"cmd":"pair_answer","ok":true}`,
			`{"cmd":"forget","client":"0123456789abcdef"}`,
		}) {
		c, dialed := noise_dial(&r, STRANGER_KEY)
		if !testing.expect(t, dialed) {
			return
		}
		defer noise_hang_up(&c)
		hello := noise_next(&c, "hello")
		testing.expect(t, "paired" in hello && !(hello["paired"].(json.Boolean) or_else true))
		noise_say(&c, line)
		noise_say(&c, `{"cmd":"volume","value":0.1}`)
		testing.expectf(t, text_of(noise_next(&c, "error"), "message") == server.NOT_PAIRED, "%q gets an error", line)
		noise_next(&c, "nothing")
		testing.expectf(t, c.closed, "%q closes the connection", line)
	}
	// Confirming what nobody asked about pairs nobody.
	c, _ := noise_dial(&r, STRANGER_KEY)
	defer noise_hang_up(&c)
	noise_say(&c, `{"cmd":"pair_confirm"}`)
	testing.expect_value(t, text_of(noise_next(&c, "error"), "message"), server.PAIR_NO_CODE)

	friend, _ := noise_dial(&r, CLIENT_KEY)
	defer noise_hang_up(&friend)
	noise_say(&friend, `{"cmd":"hello","protocol":2}`)
	status := noise_next(&friend, "status")
	testing.expect_value(t, status["volume"].(json.Float) or_else 0, 0.5)
	testing.expect_value(t, text_of(status, "state"), "stopped")
	noise_say(&friend, `{"cmd":"clients"}`)
	testing.expect_value(t, text_of(noise_next(&friend, "error"), "message"), server.OWNER_ONLY)
	noise_say(&owner, `{"cmd":"clients"}`)
	list, _ := noise_next(&owner, "clients")["clients"].(json.Array)
	testing.expect_value(t, len(list), 1)
}

// After PAIR_TRIES codes nobody gets another until PAIR_SPAN has passed.
@(test)
pairing_is_rate_limited :: proc(t: ^testing.T) {
	r, owner, ok := pairing_server(t, {pair_span = 3 * time.Second})
	if !ok {
		return
	}
	defer server_end(&r)
	defer noise_hang_up(&owner)
	ask :: proc(r: ^Running) -> Noise_Conn {
		c, _ := noise_dial(r, STRANGER_KEY)
		noise_say(&c, `{"cmd":"pair","name":"Stranger"}`)
		return c
	}
	noise_say(&owner, `{"cmd":"pair_open"}`)
	for _ in 0 ..< server.PAIR_TRIES {
		c := ask(&r)
		defer noise_hang_up(&c)
		testing.expect_value(t, len(text_of(pair_step(&c, "commitment"), "value")), 64)
		nonce := channel.nonce_new()
		noise_say(&c, fmt.tprintf(`{{"cmd":"pair_nonce","value":"%s"}}`, channel.nonce_hex(&nonce, context.temp_allocator)))
		testing.expect_value(t, len(text_of(noise_next(&owner, "pairing"), "code")), 6)
		pair_answer(&owner, false)
		noise_next(&owner, "pair_done")
	}
	c := ask(&r)
	defer noise_hang_up(&c)
	testing.expect_value(t, text_of(noise_next(&owner, "error"), "message"), server.PAIR_LIMIT)
	// The tries were all before now.
	time.sleep(3 * time.Second)
	noise_say(&owner, `{"cmd":"pair_open"}`)
	testing.expect(t, pair_step(&c, "commitment") != nil, "it has its turn after the wait")

	// Only so many wait at once.
	more: [server.MAX_PAIRING]Noise_Conn
	for &m in more {
		m = ask(&r)
	}
	defer for &m in more {
		noise_hang_up(&m)
	}
	testing.expect_value(t, text_of(noise_next(&more[server.MAX_PAIRING - 1], "error"), "message"), server.PAIR_FULL)
}

// pair_step is the server's next pair line of a step.
pair_step :: proc(c: ^Noise_Conn, step: string) -> json.Object {
	for {
		obj := noise_next(c, "pair")
		if obj == nil || text_of(obj, "step") == step {
			return obj
		}
	}
}

// A server with another key than the pinned one is an error that stays. It
// never becomes a connection without the pin.
@(test)
another_key_is_never_accepted :: proc(t: ^testing.T) {
	r, ok := server_start({name = "Impostor", fake = true, key = channel.Key{0 ..= 31 = 0x66}})
	if !testing.expect(t, ok) {
		return
	}
	defer server_end(&r)
	p := peer_at(&r)
	defer peer_close(&p)
	testing.expect(t, peer_until(&p, proc(p: ^Remote_Peer) -> bool {return p.offline > 0}))
	testing.expect_value(t, p.why, remote.Why.Identity_Changed)
	testing.expect_value(t, playback.small_str(&p.reason), remote.IDENTITY_CHANGED)
	time.sleep(150 * time.Millisecond)
	peer_take(&p)
	testing.expect(t, p.final && p.offline == 1 && p.online == 0, "and it doesn't try again by itself")
}

@(test)
forgotten_clients_are_hung_up_on :: proc(t: ^testing.T) {
	r, owner, ok := pairing_server(t, {})
	if !ok {
		return
	}
	defer server_end(&r)
	defer noise_hang_up(&owner)
	p := peer_at(&r)
	defer peer_close(&p)
	testing.expect(t, peer_until(&p, has_status))
	noise_say(&owner, `{"cmd":"clients"}`)
	list, _ := noise_next(&owner, "clients")["clients"].(json.Array)
	if !testing.expect_value(t, len(list), 1) {
		return
	}
	one, _ := list[0].(json.Object)
	testing.expect(t, one["connected"].(json.Boolean) or_else false)
	noise_say(&owner, fmt.tprintf(`{{"cmd":"forget","client":"%s","id":1}}`, text_of(one, "client")))
	testing.expect(t, noise_next(&owner, "ok") != nil)
	testing.expect(t, peer_until(&p, proc(p: ^Remote_Peer) -> bool {return p.offline > 0}))
	testing.expect_value(t, p.why, remote.Why.Not_Paired)
	remote.retry_now(p.c)
	testing.expect(t, peer_until(&p, proc(p: ^Remote_Peer) -> bool {return p.offline > 1}))
	testing.expect_value(t, p.why, remote.Why.Not_Paired)
}

// From another machine, commands without encryption get a hello that tells
// an older TIDALfast which version this is, and an error. This machine's own
// address on the network counts as another machine.
@(test)
plain_commands_are_for_this_machine :: proc(t: ^testing.T) {
	testing.expect(t, server.is_loopback(net.IP4_Address{127, 3, 2, 1}))
	testing.expect(t, server.is_loopback(net.IP6_Loopback))
	testing.expect(t, server.is_loopback(net.IP6_Address{5 = 0xffff, 6 = 0x7f00, 7 = 1}))
	testing.expect(t, !server.is_loopback(net.IP4_Address{192, 168, 1, 2}))
	testing.expect(t, !server.is_loopback(net.IP6_Address{5 = 0xffff, 6 = 0xc0a8, 7 = 1}))
	testing.expect(t, !server.is_loopback(net.IP6_Address{0 = 0xfe80, 7 = 1}))
	testing.expect(t, !server.is_loopback(net.IP6_Address{0 = 0x20, 5 = 0xffff, 6 = 0x7f00, 7 = 1}))

	mine: net.IP4_Address
	interfaces, _ := net.enumerate_interfaces(context.temp_allocator)
	for i in interfaces {
		for lease in i.unicast {
			if a, is4 := lease.address.(net.IP4_Address); is4 && a[0] != 127 && a[0] != 169 {
				mine = a
			}
		}
	}
	if mine == {} {
		return // no network here
	}
	r, ok := server_start({name = "Test", fake = true, volume = 0.5, listen = {address = net.IP4_Any}})
	if !testing.expect(t, ok) {
		return
	}
	defer server_end(&r)
	socket, err := net.dial_tcp(net.Endpoint{mine, r.srv.port})
	if err != nil {
		return
	}
	defer net.close(socket)
	net.set_option(socket, .Receive_Timeout, 3 * time.Second)
	net.send_tcp(socket, transmute([]u8)string(HELLO + "\n" + `{"cmd":"volume","value":0.1}` + "\n"))
	said := strings.builder_make(context.temp_allocator)
	for {
		chunk: [1024]u8
		n, rerr := net.recv_tcp(socket, chunk[:])
		if rerr != nil || n == 0 {
			break
		}
		strings.write_bytes(&said, chunk[:n])
	}
	lines := strings.split_lines(strings.to_string(said), context.temp_allocator)
	testing.expect(t, strings.has_prefix(lines[0], `{"type":"hello","protocol":2,`))
	testing.expect(t, len(lines) > 1 && strings.contains(lines[1], server.PLAIN_REFUSED))
	testing.expect(t, !strings.contains(strings.to_string(said), "status"))
	p := peer_open(net.endpoint_to_string({mine, r.srv.port}, context.temp_allocator))
	defer peer_close(&p)
	testing.expect(t, peer_until(&p, has_status), "a paired one gets in there")
	testing.expect_value(t, p.status.volume, 0.5)
}

// The JSON parser calls itself for each level, and anyone on the network
// can send a first line.
@(test)
deep_json_is_refused :: proc(t: ^testing.T) {
	for open in ([]string{"[", `{"a":`}) {
		_, problem := server.parse_command(strings.repeat(open, 700, context.temp_allocator))
		testing.expect(t, strings.contains(problem, "too deep"), problem)
	}
	cmd, problem := server.parse_command(`{"cmd":"pause","x":"[[[[[[[[[[[[[[[[[[[[[[[[\"[[[[[[[[["}`)
	testing.expect_value(t, problem, "")
	testing.expect_value(t, cmd.kind, server.Command_Kind.Pause)
}

// A broken file is an error. Replacing the key would tell every client
// that this is another server.
@(test)
server_key_is_kept :: proc(t: ^testing.T) {
	dir := temp_dir(t)
	defer os.remove_all(dir)
	path := fmt.tprintf("%s/identity", dir)
	first, ok := server.key_load(path)
	testing.expect(t, ok && first != {})
	second, ok2 := server.key_load(path)
	testing.expect(t, ok2 && first == second)
	when ODIN_OS != .Windows {
		info, _ := os.stat(path, context.temp_allocator)
		testing.expect_value(t, info.mode, os.Permissions{.Read_User, .Write_User})
	}
	testing.expect(t, os.write_entire_file(path, "not a key") == nil)
	_, ok = server.key_load(path)
	testing.expect(t, !ok)
	data, _ := os.read_entire_file(path, context.temp_allocator)
	testing.expect_value(t, string(data), "not a key")
}

// A paired client gives a server without a login one of its own. A track
// asked for before that waits and then plays. Logging out deletes the file.
@(test)
server_takes_a_login_from_a_client :: proc(t: ^testing.T) {
	context.logger.lowest_level = .Fatal
	m: Mock
	mock_start(&m)
	defer mock_stop(&m)
	mock_flac(&m)
	dir := temp_dir(t)
	defer os.remove_all(dir)
	l := server.Login {
		session = tidal.session_create(),
		path    = fmt.tprintf("%s/session.json", dir),
	}
	defer tidal.session_destroy(l.session)
	tidal.session_point_at(l.session, m.base_url)
	l.session.config.api_oauth2_token = fmt.tprintf("%stoken", m.base_url)
	r, ok := server_start({name = "Kitchen", login = &l, volume = 1})
	if !testing.expect(t, ok) {
		return
	}
	defer server_end(&r)
	p := peer_at(&r)
	defer peer_close(&p)
	signed_out :: proc(p: ^Remote_Peer) -> bool {
		login, ok := p.login.?
		return ok && login.state == .None
	}
	testing.expect(t, peer_until(&p, signed_out), "it starts without a login")

	q := remote.queue_new(1)
	remote.queue_set(q, 0, {id = 1001, title = "First"})
	remote.play(p.c, q, 0, 0, false)
	testing.expect(t, peer_until(&p, proc(p: ^Remote_Peer) -> bool {
		return p.status != nil && playback.small_str(&p.status.waiting) == server.WAITING_SIGNED_OUT
	}), "the track waits")

	id := remote.login_finish(p.c, fmt.tprintf("%sandroid/login/auth?code=abc", m.base_url))
	answer, _ := peer_answer(&p, id)
	testing.expect(t, answer.failed, "it wants an address of its own first")
	remote.login_begin(p.c)
	testing.expect(t, peer_until(&p, proc(p: ^Remote_Peer) -> bool {return p.url != ""}))
	testing.expect(t, strings.has_prefix(p.url, fmt.tprintf("%sauthorize?", m.base_url)))
	verifier := l.session.config.code_verifier
	testing.expect(t, verifier != "" && !strings.contains(p.url, verifier), "the verifier stays on the server")
	remote.login_finish(p.c, fmt.tprintf("%sandroid/login/auth?code=abc", m.base_url))
	testing.expect(t, peer_until(&p, proc(p: ^Remote_Peer) -> bool {
		login, _ := p.login.?
		return login.state == .In
	}), "it's logged in")
	testing.expect(t, peer_until(&p, advancing), "and plays")
	testing.expect_value(t, m.token_form["code"], "abc")
	testing.expect_value(t, m.token_form["code_verifier"], verifier)
	data, _ := os.read_entire_file(l.path, context.temp_allocator)
	testing.expect(t, strings.contains(string(data), `"refresh-1"`))

	id = remote.login_begin(p.c)
	answer, _ = peer_answer(&p, id)
	testing.expect_value(t, playback.small_str(&answer.message), server.LOGIN_THERE)
	p.login = nil
	remote.logout(p.c)
	testing.expect(t, peer_until(&p, signed_out))
	for start := time.tick_now(); os.exists(l.path) && time.tick_since(start) < 3 * time.Second; {
		time.sleep(5 * time.Millisecond)
	}
	testing.expect(t, !os.exists(l.path), "the file is gone")
	testing.expect_value(t, tidal.session_auth(l.session, context.temp_allocator).refresh_token, "")
}

// Logging out works while the server still tries to reach TIDAL with the
// login it had.
@(test)
server_logs_out_while_it_logs_in :: proc(t: ^testing.T) {
	context.logger.lowest_level = .Fatal
	dir := temp_dir(t)
	defer os.remove_all(dir)
	l := server.Login {
		session = tidal.session_create(),
		path    = fmt.tprintf("%s/session.json", dir),
	}
	defer tidal.session_destroy(l.session)
	tidal.session_point_at(l.session, "http://127.0.0.1:1/")
	testing.expect(t, expired_login(l.path))
	r, ok := server_start({name = "Kitchen", login = &l, volume = 1})
	if !testing.expect(t, ok) {
		return
	}
	defer server_end(&r)
	p := peer_at(&r)
	defer peer_close(&p)
	testing.expect(t, peer_until(&p, proc(p: ^Remote_Peer) -> bool {
		login, _ := p.login.?
		return login.state == .Checking
	}))
	remote.logout(p.c)
	testing.expect(t, peer_until(&p, proc(p: ^Remote_Peer) -> bool {
		login, came := p.login.?
		return came && login.state == .None
	}))
	for start := time.tick_now(); os.exists(l.path) && time.tick_since(start) < 3 * time.Second; {
		time.sleep(5 * time.Millisecond)
	}
	testing.expect(t, !os.exists(l.path))
}
