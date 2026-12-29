package tidal_tests

import "core:encoding/base64"
import "core:encoding/json"
import "core:fmt"
import "core:net"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

import "../src/channel"
import "../src/playback"
import "../src/server"
import "../src/tidal"

// tidalfast-server in the test's process: it listens on a free loopback
// port, and the test talks to it over TCP as TIDALfast on another device
// would.

Running :: struct {
	srv:    ^server.Server,
	thread: ^thread.Thread,
}

// SERVER_KEY is the test servers' private key, and CLIENT_KEY the one of a
// client they're paired with from the start.
SERVER_KEY :: channel.Key{0 ..= 31 = 0x51}
CLIENT_KEY :: channel.Key{0 ..= 31 = 0xc1}

key_public :: proc(private: channel.Key) -> channel.Key {
	private := private
	return channel.key_public(&private)
}

server_start :: proc(opts: server.Options) -> (r: Running, ok: bool) {
	opts := opts
	if opts.key == {} {
		opts.key = SERVER_KEY
	}
	if opts.paired.path == "" && opts.paired.count == 0 {
		opts.paired.list[0] = {key = key_public(CLIENT_KEY), name = playback.small("Test")}
		opts.paired.count = 1
	}
	if opts.listen.address == nil {
		opts.listen.address = net.IP4_Loopback
	}
	opts.null_output = true
	// The server logs a track it can't play as an error, which the test
	// runner would count as the test failing. The statuses say it here.
	context.logger.lowest_level = .Fatal
	srv, err := server.create(opts)
	if err != nil {
		return {}, false
	}
	r.srv = srv
	r.thread = thread.create_and_start_with_poly_data(srv, server.run)
	return r, true
}

server_end :: proc(r: ^Running) {
	server.stop(r.srv)
	thread.join(r.thread)
	thread.destroy(r.thread)
	server.destroy(r.srv)
}

@(private = "file")
Conn :: struct {
	socket:  net.TCP_Socket,
	buf:     [dynamic]u8,
	scanned: int, // no line ends in buf before this
	closed:  bool, // the server closed it
}

@(private = "file")
connect :: proc(r: ^Running) -> (c: Conn, ok: bool) {
	sock, err := net.dial_tcp(net.Endpoint{address = net.IP4_Loopback, port = r.srv.port})
	if err != nil {
		return {}, false
	}
	net.set_option(sock, .Receive_Timeout, 100 * time.Millisecond)
	return {socket = sock, buf = make([dynamic]u8)}, true
}

// dial connects and says hello, which every client has to first.
@(private = "file")
dial :: proc(r: ^Running) -> (c: Conn, ok: bool) {
	c = connect(r) or_return
	say(&c, HELLO)
	return c, true
}

HELLO :: `{"cmd":"hello","protocol":1}`

@(private = "file")
hang_up :: proc(c: ^Conn) {
	net.close(c.socket)
	delete(c.buf)
}

@(private = "file")
say :: proc(c: ^Conn, line: string) {
	net.send_tcp(c.socket, transmute([]u8)fmt.tprintf("%s\n", line))
}

// next_line is the next line the server sent, parsed, waiting up to 3 s.
@(private = "file")
next_line :: proc(c: ^Conn) -> (obj: json.Object, ok: bool) {
	start := time.tick_now()
	for time.tick_since(start) < 3 * time.Second {
		for i in c.scanned ..< len(c.buf) {
			if c.buf[i] != '\n' {
				continue
			}
			v, err := json.parse(c.buf[:i], .JSON, true, context.temp_allocator)
			remove_range(&c.buf, 0, i + 1)
			c.scanned = 0
			o, is_obj := v.(json.Object)
			return o, err == nil && is_obj
		}
		c.scanned = len(c.buf)
		chunk: [64 << 10]u8
		n, err := net.recv_tcp(c.socket, chunk[:])
		if (err == nil && n == 0) || err == .Connection_Closed {
			c.closed = true
			return nil, false
		}
		append(&c.buf, ..chunk[:n])
	}
	return nil, false
}

// status_until reads statuses until done says yes to one, for up to 3 s.
@(private = "file")
status_until :: proc(c: ^Conn, done: proc(st: json.Object) -> bool) -> (st: json.Object, ok: bool) {
	start := time.tick_now()
	for time.tick_since(start) < 3 * time.Second {
		obj := next_line(c) or_break
		if field(obj, "type") == "status" && done(obj) {
			return obj, true
		}
	}
	return nil, false
}

// error_next is the message of the next error, "" if none comes.
@(private = "file")
error_next :: proc(c: ^Conn) -> string {
	start := time.tick_now()
	for time.tick_since(start) < 3 * time.Second {
		obj := next_line(c) or_break
		if field(obj, "type") == "error" {
			return field(obj, "message")
		}
	}
	return ""
}

@(private = "file")
field :: proc(obj: json.Object, key: string) -> string {
	s, _ := obj[key].(json.String)
	return s
}

@(private = "file")
is_true :: proc(obj: json.Object, key: string) -> bool {
	b, _ := obj[key].(json.Boolean)
	return b
}

@(private = "file")
index_of :: proc(obj: json.Object) -> i64 {
	i, _ := obj["index"].(json.Integer)
	return i
}

@(private = "file")
track_title :: proc(obj: json.Object) -> string {
	t, _ := obj["track"].(json.Object)
	return field(t, "title")
}

play_line :: proc(n, index: int, position: f64 = 0) -> string {
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, `{{"cmd":"play","index":%d,"position":%v,"items":[`, index, position)
	for i in 0 ..< n {
		fmt.sbprintf(&b, `%s{{"id":%d,"title":"Track %d","artist":"A \"quoted\" one","seconds":5}}`, "," if i > 0 else "", 1000 + i, i + 1)
	}
	strings.write_string(&b, "]}")
	return strings.to_string(b)
}

// A client gets a hello and the status, plays a fake queue, and every
// command shows in the statuses that follow. A line that isn't a command
// is dropped and the connection carries on.
@(test)
server_plays_what_a_client_sends :: proc(t: ^testing.T) {
	r, ok := server_start({name = "Living \"room\"", fake = true, volume = 1})
	testing.expect(t, ok, "the server listens")
	if !ok {
		return
	}
	defer server_end(&r)
	c, dialed := dial(&r)
	testing.expect(t, dialed)
	if !dialed {
		return
	}
	defer hang_up(&c)

	hello, _ := next_line(&c)
	testing.expect_value(t, field(hello, "type"), "hello")
	testing.expect_value(t, field(hello, "name"), `Living "room"`)
	st, _ := next_line(&c)
	testing.expect_value(t, field(st, "state"), "stopped")

	say(&c, play_line(3, 1, position = 2))
	st, ok = status_until(&c, proc(st: json.Object) -> bool {return is_true(st, "advancing")})
	testing.expect(t, ok, "the track plays")
	testing.expect_value(t, index_of(st), 1)
	testing.expect_value(t, track_title(st), "Track 2")
	testing.expect_value(t, field(st, "state"), "playing")
	at, _ := st["position"].(json.Float)
	testing.expectf(t, at >= 2 && at < 3, "it starts where the client was, not at %v", at)

	// A line cut short, as a paste can be: the client hears why nothing
	// happened.
	say(&c, `{"cmd":"play","index":0,"items":[{"id":1,"title":"First"}`)
	message := error_next(&c)
	testing.expect(t, strings.has_prefix(message, "That line isn't a command"), message)
	say(&c, `{"cmd":"next"}`)
	st, ok = status_until(&c, proc(st: json.Object) -> bool {return index_of(st) == 2})
	testing.expect(t, ok, "next moves on")
	testing.expect_value(t, track_title(st), "Track 3")

	say(&c, `{"cmd":"pause"}`)
	st, ok = status_until(&c, proc(st: json.Object) -> bool {return field(st, "state") == "paused"})
	testing.expect(t, ok, "pause pauses")
	testing.expect(t, !is_true(st, "advancing"))

	say(&c, `{"cmd":"volume","value":0.25}`)
	st, ok = status_until(&c, proc(st: json.Object) -> bool {
		v, _ := st["volume"].(json.Float)
		return v == 0.25
	})
	testing.expect(t, ok, "the volume changes")

	// A second client sees the same.
	c2, dialed2 := dial(&r)
	testing.expect(t, dialed2)
	if dialed2 {
		defer hang_up(&c2)
		next_line(&c2)
		st2, _ := next_line(&c2)
		testing.expect_value(t, track_title(st2), "Track 3")
		testing.expect_value(t, field(st2, "state"), "paused")
	}

	say(&c, `{"cmd":"stop"}`)
	st, ok = status_until(&c, proc(st: json.Object) -> bool {return field(st, "state") == "stopped"})
	testing.expect(t, ok, "stop stops")
	_, no_track := st["track"].(json.Null)
	testing.expect(t, no_track, "no track when stopped")
}

// mock_flac makes m answer every track's stream with the same FLAC.
mock_flac :: proc(m: ^Mock) {
	file, _ := test_flac(200, 0)
	m.files["/a.flac"] = file
	manifest := fmt.tprintf(`{{"mimeType":"audio/flac","codecs":"flac","encryptionType":"NONE","urls":["%sa.flac"]}}`, m.base_url)
	encoded, _ := base64.encode(transmute([]u8)manifest, allocator = context.temp_allocator)
	m.playback["LOSSLESS"] = {200, fmt.tprintf(`{{"trackId":1000,"audioQuality":"LOSSLESS","manifestMimeType":"application/vnd.tidal.bts","manifest":"%s","bitDepth":16,"sampleRate":44100}}`, encoded)}
}

@(private = "file")
session_at :: proc(base: string) -> ^tidal.Session {
	s := tidal.session_create()
	tidal.session_point_at(s, base)
	tidal.session_restore(s, TEST_LOGIN)
	return s
}

// The real path: the server resolves each track with its own session, here
// against the test's mock, and plays the FLAC it points at. A track TIDAL
// won't play is skipped with a message naming it.
@(test)
server_resolves_streams_with_its_login :: proc(t: ^testing.T) {
	m: Mock
	mock_start(&m)
	defer mock_stop(&m)
	mock_flac(&m)
	// Track 1000 isn't ready at TIDAL.
	m.answers["/tracks/1000/playbackinfopostpaywall"] = {401, `{"status":401,"subStatus":4005,"userMessage":"Asset is not ready for playback"}`}

	s := session_at(m.base_url)
	defer tidal.session_destroy(s)

	r, ok := server_start({name = "Test", session = s, volume = 1})
	testing.expect(t, ok)
	if !ok {
		return
	}
	defer server_end(&r)
	c, dialed := dial(&r)
	testing.expect(t, dialed)
	if !dialed {
		return
	}
	defer hang_up(&c)
	next_line(&c)
	next_line(&c)

	say(&c, play_line(2, 0))
	st, played := status_until(&c, proc(st: json.Object) -> bool {return is_true(st, "advancing")})
	testing.expect(t, played, "the second track plays")
	testing.expect_value(t, index_of(st), 1)
	testing.expect(t, strings.has_prefix(field(st, "message"), "Couldn't play Track 1"), field(st, "message"))
	// TIDAL said 5 s. The player has read the file by the time it plays, so
	// the status says its real length.
	d, _ := st["duration"].(json.Float)
	testing.expectf(t, d > 5.2 && d < 5.25, "the duration is the file's, not %v", d)
}

// A command line is read whole or not at all.
@(test)
server_reads_commands :: proc(t: ^testing.T) {
	cmd, problem := server.parse_command(`{"cmd":"play","index":1,"position":2.5,"paused":true,"items":[{"id":5,"title":"T","seconds":7},{"id":6}],"extra":1}`)
	testing.expect_value(t, problem, "")
	testing.expect_value(t, cmd.kind, server.Command_Kind.Play)
	testing.expect_value(t, len(cmd.items), 2)
	testing.expect_value(t, cmd.items[0].title, "T")
	testing.expect_value(t, cmd.items[0].seconds, 7)
	testing.expect_value(t, cmd.items[1].id, i64(6))
	testing.expect_value(t, cmd.position, 2.5)
	testing.expect(t, cmd.paused)
	server.arena_free(cmd.arena)

	// Each of these is refused with words of the server's own.
	for line in ([]string {
			``,
			`[]`,
			`{"cmd":"SECRET"}`,
			`{"cmd":7}`,
			`{"cmd":"hello"}`,
			`{"cmd":"hello","protocol":2}`,
			`{"cmd":"hello","protocol":"1"}`,
			`{"cmd":"repeat"}`,
			`{"cmd":"repeat","mode":"SECRET"}`,
			`{"cmd":"seek"`,
			`{"cmd":"seek"}`,
			`{"cmd":"seek","position":"SECRET"}`,
			`{"cmd":"seek","position":-1}`,
			`{"cmd":"seek","position":1e300}`,
			`{"cmd":"seek","position":1e999}`,
			`{"cmd":"volume"}`,
			`{"cmd":"volume","value":null}`,
			`{"cmd":"volume","value":1.5}`,
			`{"cmd":"volume","value":-0.1}`,
			`{"cmd":"shuffle"}`,
			`{"cmd":"shuffle","on":1}`,
			`{"cmd":"play"}`,
			`{"cmd":"play","items":{}}`,
			`{"cmd":"play","items":[]}`,
			`{"cmd":"play","items":[null]}`,
			`{"cmd":"play","items":["SECRET"]}`,
			`{"cmd":"play","items":[{"title":"SECRET"}]}`,
			`{"cmd":"play","items":[{"id":"SECRET"}]}`,
			`{"cmd":"play","items":[{"id":-5}]}`,
			`{"cmd":"play","items":[{"id":1.5}]}`,
			`{"cmd":"play","items":[{"id":18446744073709551621}]}`,
			`{"cmd":"play","items":[{"id":0}]}`,
			`{"cmd":"play","items":[{"id":5},{"id":0}],"index":1}`,
			`{"cmd":"play","items":[{"id":5}],"index":1}`,
			`{"cmd":"play","items":[{"id":5}],"index":-1}`,
			`{"cmd":"play","items":[{"id":5}],"index":0.5}`,
			`{"cmd":"play","items":[{"id":5}],"index":1e300}`,
			`{"cmd":"play","items":[{"id":5}],"index":4294967296}`,
			`{"cmd":"play","items":[{"id":5}],"position":1e300}`,
			`{"cmd":"play","items":[{"id":5}],"position":-1}`,
			`{"cmd":"play","items":[{"id":5}],"paused":"SECRET"}`,
			`{"cmd":"play","items":[{"id":5,"seconds":1e300}]}`,
			`{"cmd":"play","items":[{"id":5,"seconds":-1}]}`,
			`{"cmd":"play","items":[{"id":5,"track_num":1e12}]}`,
			`{"cmd":"play","items":[{"id":5,"title":7}]}`,
			`{"cmd":"pause","id":"SECRET"}`,
			`{"cmd":"pause","id":-1}`,
			`{"cmd":"pause","id":null}`,
			`{"cmd":"queue","from":-1}`,
			`{"cmd":"queue","count":0}`,
			`{"cmd":"queue","count":501}`,
			`{"cmd":"play_index","index":1}`,
			`{"cmd":"play_index","generation":1}`,
			`{"cmd":"play_index","generation":1.5,"index":1}`,
			`{"cmd":"insert","items":[{"id":5}]}`,
			`{"cmd":"insert","generation":1}`,
			`{"cmd":"insert","generation":1,"items":[]}`,
			`{"cmd":"insert","generation":1,"at":-1,"items":[{"id":5}]}`,
			`{"cmd":"insert","generation":1,"at":1,"next":true,"items":[{"id":5}]}`,
			`{"cmd":"insert","generation":1,"next":"SECRET","items":[{"id":5}]}`,
			`{"cmd":"insert","generation":1,"items":[{"id":5},{"id":"SECRET"}]}`,
			`{"cmd":"remove","indexes":[1]}`,
			`{"cmd":"remove","generation":1}`,
			`{"cmd":"remove","generation":1,"indexes":[]}`,
			`{"cmd":"remove","generation":1,"indexes":[0,"SECRET"]}`,
			`{"cmd":"remove","generation":1,"indexes":[0.5]}`,
		}) {
		bad, why := server.parse_command(line)
		testing.expectf(t, why != "", "%q is refused", line)
		testing.expectf(t, !strings.contains(why, "SECRET"), "%q isn't repeated: %s", line, why)
		testing.expect_value(t, bad.arena, nil)
	}
	// An item that can't be played may be in the queue, away from index.
	gap, gap_problem := server.parse_command(`{"cmd":"play","items":[{"id":0},{"id":5}],"index":1}`)
	testing.expect_value(t, gap_problem, "")
	server.arena_free(gap.arena)
	// The id comes back even with a problem, for the error.
	named, named_problem := server.parse_command(`{"cmd":"seek","id":12}`)
	testing.expect(t, named_problem != "")
	testing.expect_value(t, named.id, 12)
	r, _ := server.parse_command(`{"cmd":"repeat","mode":"one"}`)
	testing.expect_value(t, r.repeat, .One)

	b := strings.builder_make(context.temp_allocator)
	server.write_json_string(&b, "a\"b\\c\nd\x01é")
	testing.expect_value(t, strings.to_string(b), `"a\"b\\c\nd\u0001é"`)
}

// Bad input leaves the queue, the volume and the position alone, and the
// connection open.
@(test)
server_refuses_bad_input :: proc(t: ^testing.T) {
	r, ok := server_start({name = "Test", fake = true, volume = 0.5})
	testing.expect(t, ok)
	if !ok {
		return
	}
	defer server_end(&r)
	c, dialed := dial(&r)
	testing.expect(t, dialed)
	if !dialed {
		return
	}
	defer hang_up(&c)
	say(&c, play_line(3, 1, position = 10))
	_, ok = status_until(&c, proc(st: json.Object) -> bool {return is_true(st, "advancing")})
	testing.expect(t, ok, "the track plays")
	for line in ([]string{`{"cmd":"volume"}`, `{"cmd":"play","items":[null]}`, `{"cmd":"play","items":[{"id":1}],"index":4}`, `{"cmd":"play","items":[{"id":1}],"position":1e300}`, `{"cmd":"seek","position":1e300}`}) {
		say(&c, line)
		testing.expectf(t, error_next(&c) != "", "%s gets an error", line)
	}
	say(&c, `{"cmd":"pause"}`)
	st, paused := status_until(&c, proc(st: json.Object) -> bool {return field(st, "state") == "paused"})
	testing.expect(t, paused)
	testing.expect_value(t, index_of(st), 1)
	testing.expect_value(t, st["count"].(json.Integer) or_else 0, 3)
	testing.expect_value(t, st["volume"].(json.Float) or_else 0, 0.5)
	at, _ := st["position"].(json.Float)
	testing.expectf(t, at >= 10 && at < 20, "the position stayed, not %v", at)
}

// Clients that hang up as soon as they connect, with a reset or without,
// leave a server that still works.
@(test)
server_outlives_clients_that_hang_up :: proc(t: ^testing.T) {
	r, ok := server_start({name = "Test", fake = true, volume = 1})
	testing.expect(t, ok)
	if !ok {
		return
	}
	defer server_end(&r)
	for i in 0 ..< 600 {
		c, connected := connect(&r)
		testing.expect(t, connected)
		if !connected {
			return
		}
		if i % 2 == 0 {
			net.set_option(c.socket, .Linger, time.Duration(0))
		}
		if i % 3 == 0 {
			say(&c, HELLO)
		}
		hang_up(&c)
	}
	// It may still count some of those, and refuse a few more connections.
	c: Conn
	hello: json.Object
	start := time.tick_now()
	for field(hello, "type") != "hello" && time.tick_since(start) < 3 * time.Second {
		if c.buf != nil {
			hang_up(&c)
		}
		dialed: bool
		c, dialed = dial(&r)
		testing.expect(t, dialed)
		if !dialed {
			return
		}
		hello, _ = next_line(&c)
	}
	defer hang_up(&c)
	testing.expect_value(t, field(hello, "type"), "hello")
	say(&c, play_line(1, 0))
	_, ok = status_until(&c, proc(st: json.Object) -> bool {return is_true(st, "advancing")})
	testing.expect(t, ok, "it still plays")
}

// The server stops whatever address it listens on.
@(test)
server_stops_on_any_address :: proc(t: ^testing.T) {
	for address in ([]net.Address{net.IP4_Address{127, 0, 0, 2}, net.IP6_Loopback, net.IP4_Any, net.IP6_Any}) {
		r, ok := server_start({name = "Test", fake = true, volume = 1, listen = {address = address}})
		if !ok {
			continue // not every system has every one
		}
		ender := thread.create_and_start_with_poly_data(&r, server_end, init_context = context)
		start := time.tick_now()
		for !thread.is_done(ender) && time.tick_since(start) < 5 * time.Second {
			time.sleep(5 * time.Millisecond)
		}
		if !thread.is_done(ender) {
			testing.expectf(t, false, "a server on %v stops", address)
			// A connection to where it listens lets it end, so the test can.
			if sock, err := net.dial_tcp(net.Endpoint{address, r.srv.port}); err == nil {
				net.close(sock)
			}
		}
		thread.destroy(ender)
	}
}

// Skipping faster than TIDAL answers ends with the last track playing, and
// without asking for the ones in between.
@(test)
server_plays_the_last_of_many_skips :: proc(t: ^testing.T) {
	m: Mock
	mock_start(&m)
	defer mock_stop(&m)
	mock_flac(&m)
	m.playback_delay = 300 * time.Millisecond
	s := session_at(m.base_url)
	defer tidal.session_destroy(s)
	r, ok := server_start({name = "Test", session = s, volume = 1})
	testing.expect(t, ok)
	if !ok {
		return
	}
	defer server_end(&r)
	c, dialed := dial(&r)
	testing.expect(t, dialed)
	if !dialed {
		return
	}
	defer hang_up(&c)
	say(&c, play_line(20, 0))
	for _ in 0 ..< 14 {
		say(&c, `{"cmd":"next"}`)
	}
	st, played := status_until(&c, proc(st: json.Object) -> bool {return is_true(st, "advancing")})
	testing.expect(t, played, "the last track plays")
	testing.expect_value(t, index_of(st), 14)
	n := mock_count(&m, "GET /tracks/")
	testing.expectf(t, n <= 4, "only wanted tracks are asked for, not %d", n)
}

// Without a network the queue waits on its track, for the user to skip or
// for the network to come back.
@(test)
server_waits_for_the_network :: proc(t: ^testing.T) {
	m: Mock
	mock_start(&m)
	defer mock_stop(&m)
	mock_flac(&m)
	m.playback_drops = 2
	s := session_at(m.base_url)
	defer tidal.session_destroy(s)
	r, ok := server_start({name = "Test", session = s, volume = 1})
	testing.expect(t, ok)
	if !ok {
		return
	}
	defer server_end(&r)
	c, dialed := dial(&r)
	testing.expect(t, dialed)
	if !dialed {
		return
	}
	defer hang_up(&c)
	say(&c, play_line(3, 0))
	st, played := status_until(&c, proc(st: json.Object) -> bool {return is_true(st, "advancing")})
	if !played {
		// 1 s and 2 s between the tries are about all one wait takes.
		st, played = status_until(&c, proc(st: json.Object) -> bool {return is_true(st, "advancing")})
	}
	testing.expect(t, played, "the track plays once TIDAL answers")
	testing.expect_value(t, index_of(st), 0)
	testing.expect_value(t, field(st, "message"), "")
}

// A skip during the wait for the network is asked for at once, and the
// server stops without waiting for it to end.
@(test)
server_skips_while_waiting_for_the_network :: proc(t: ^testing.T) {
	m: Mock
	mock_start(&m)
	defer mock_stop(&m)
	mock_flac(&m)
	m.playback_drops = 1000
	s := session_at(m.base_url)
	defer tidal.session_destroy(s)
	r, ok := server_start({name = "Test", session = s, volume = 1})
	testing.expect(t, ok)
	if !ok {
		return
	}
	ended := false
	defer if !ended {
		server_end(&r)
	}
	c, dialed := dial(&r)
	testing.expect(t, dialed)
	if !dialed {
		return
	}
	defer hang_up(&c)
	say(&c, play_line(3, 0))
	// Tries at 0, 1 and 3 s, and then not until 7 s.
	time.sleep(3500 * time.Millisecond)
	testing.expect_value(t, mock_count(&m, "GET /tracks/"), 0)
	sync.atomic_store(&m.playback_drops, 0)
	start := time.tick_now()
	say(&c, `{"cmd":"next"}`)
	st, played := status_until(&c, proc(st: json.Object) -> bool {return is_true(st, "advancing")})
	testing.expect(t, played, "the next track plays")
	testing.expect_value(t, index_of(st), 1)
	testing.expectf(t, time.tick_since(start) < 2 * time.Second, "it took %v", time.tick_since(start))

	sync.atomic_store(&m.playback_drops, 1000)
	say(&c, `{"cmd":"next"}`)
	time.sleep(1500 * time.Millisecond)
	start = time.tick_now()
	server_end(&r)
	ended = true
	testing.expectf(t, time.tick_since(start) < time.Second, "stopping took %v", time.tick_since(start))
}

// What a browser sends for a web page isn't a hello, so nothing in it runs.
@(test)
server_wants_a_hello_first :: proc(t: ^testing.T) {
	r, ok := server_start({name = "Test", fake = true, volume = 0.5})
	testing.expect(t, ok)
	if !ok {
		return
	}
	defer server_end(&r)
	watcher, dialed := dial(&r)
	testing.expect(t, dialed)
	if !dialed {
		return
	}
	defer hang_up(&watcher)
	for first in ([]string {
			"POST / HTTP/1.1\r\nHost: 127.0.0.1\r\nOrigin: http://example.com\r\nContent-Type: text/plain\r\n\r",
			`{"cmd":"hello","protocol":2}`,
			`{"cmd":"hello"}`,
			`{"cmd":"pause"}`,
			``,
		}) {
		c, connected := connect(&r)
		testing.expect(t, connected)
		if !connected {
			return
		}
		defer hang_up(&c)
		say(&c, fmt.tprintf("%s\n%s\n%s", first, HELLO, `{"cmd":"volume","value":0.1}`))
		testing.expectf(t, error_next(&c) != "", "%q gets an error", first)
		_, more := next_line(&c)
		testing.expectf(t, !more && c.closed, "%q closes the connection", first)
	}
	say(&watcher, play_line(1, 0))
	st, _ := status_until(&watcher, proc(st: json.Object) -> bool {return index_of(st) == 0})
	testing.expect_value(t, st["volume"].(json.Float) or_else 0, 0.5)
}

// A client that never reads doesn't slow down the others' commands.
@(test)
server_goes_on_past_a_stalled_client :: proc(t: ^testing.T) {
	r, ok := server_start({name = "Test", fake = true, volume = 1})
	testing.expect(t, ok)
	if !ok {
		return
	}
	defer server_end(&r)
	stalled, dialed := dial(&r)
	testing.expect(t, dialed)
	if !dialed {
		return
	}
	defer hang_up(&stalled)
	c, dialed2 := dial(&r)
	testing.expect(t, dialed2)
	if !dialed2 {
		return
	}
	defer hang_up(&c)
	// The status has the track's title, so this one soon fills the stalled
	// client's socket.
	title := strings.repeat("x", 512 << 10, context.temp_allocator)
	say(&c, fmt.tprintf(`{{"cmd":"play","items":[{{"id":1,"title":"%s"}}]}}`, title))
	_, ok = status_until(&c, proc(st: json.Object) -> bool {return is_true(st, "advancing")})
	testing.expect(t, ok, "the track plays")
	worst: time.Duration
	for i in 0 ..< 30 {
		start := time.tick_now()
		say(&c, `{"cmd":"pause"}` if i % 2 == 0 else `{"cmd":"resume"}`)
		if i % 2 == 0 {
			_, ok = status_until(&c, proc(st: json.Object) -> bool {return field(st, "state") == "paused"})
		} else {
			_, ok = status_until(&c, proc(st: json.Object) -> bool {return field(st, "state") == "playing"})
		}
		testing.expect(t, ok, "the command is answered")
		worst = max(worst, time.tick_since(start))
	}
	testing.expectf(t, worst < time.Second, "the slowest answer took %v", worst)
}

// A line up to the limit is read in good time, and one past it closes the
// connection.
@(test)
server_reads_long_lines :: proc(t: ^testing.T) {
	r, ok := server_start({name = "Test", fake = true, volume = 1})
	testing.expect(t, ok)
	if !ok {
		return
	}
	defer server_end(&r)
	c, dialed := dial(&r)
	testing.expect(t, dialed)
	if !dialed {
		return
	}
	defer hang_up(&c)
	line := fmt.tprintf(`{{"cmd":"volume","value":0.25,"extra":"%s"}}`, strings.repeat("x", 10 << 20, context.temp_allocator))
	start := time.tick_now()
	say(&c, line)
	_, ok = status_until(&c, proc(st: json.Object) -> bool {return (st["volume"].(json.Float) or_else 0) == 0.25})
	testing.expectf(t, ok, "a 10 MB line is read, in %v", time.tick_since(start))
	testing.expectf(t, time.tick_since(start) < 2 * time.Second, "it took %v", time.tick_since(start))

	// With its newline in the last few bytes, so the line alone is too long
	// and not what's left in the buffer.
	pad := strings.repeat(" ", server.MAX_LINE, context.temp_allocator)
	say(&c, fmt.tprintf(`{{"cmd":"volume","value":0.75}}%s`, pad))
	for !c.closed {
		st := next_line(&c) or_break
		testing.expect(t, (st["volume"].(json.Float) or_else 0) != 0.75, "the long line isn't run")
	}
	testing.expect(t, c.closed, "the connection is closed")
}

expired_login :: proc(path: string) -> bool {
	return os.write_entire_file(path, `{"token_type": {"data": "Bearer"}, "session_id": {"data": null}, "access_token": {"data": "old"}, "refresh_token": {"data": "refresh-0"}, "is_pkce": {"data": true}, "expiry_time": {"data": "2020-01-01T00:00:00"}}`) == nil
}

// Loading a login whose access token has expired refreshes it. The refresh
// token that comes back is in the file, though TIDAL answers nothing else.
@(test)
server_login_keeps_rotated_tokens :: proc(t: ^testing.T) {
	context.logger.lowest_level = .Fatal
	m: Mock
	mock_start(&m)
	defer mock_stop(&m)
	m.answers["/users/123/subscription"] = {429, `{}`}
	dir := temp_dir(t)
	defer os.remove_all(dir)
	l := server.Login {
		session = tidal.session_create(),
		path    = fmt.tprintf("%s/session.json", dir),
	}
	defer tidal.session_destroy(l.session)
	tidal.session_point_at(l.session, m.base_url)
	l.session.config.api_oauth2_token = fmt.tprintf("%stoken", m.base_url)
	testing.expect(t, expired_login(l.path))

	result, _ := server.login_load(&l)
	testing.expect_value(t, result, server.Login_Result.Ok)
	data, _ := os.read_entire_file(l.path, context.temp_allocator)
	testing.expect(t, strings.contains(string(data), `"refresh_token": {"data": "refresh-1"}`), "the file has the new refresh token")
	testing.expect_value(t, mock_count(&m, "GET /users/123/subscription"), 0)
}

// With no network the login is tried again until login_stop, and a fault at
// TIDAL is waited out. Only a missing login or a refused one is "not
// logged in".
@(test)
server_login_waits_for_the_network :: proc(t: ^testing.T) {
	context.logger.lowest_level = .Fatal
	dir := temp_dir(t)
	defer os.remove_all(dir)
	l := server.Login {
		session = tidal.session_create(),
		path    = fmt.tprintf("%s/session.json", dir),
	}
	defer tidal.session_destroy(l.session)
	tidal.session_point_at(l.session, "http://127.0.0.1:1/")
	result, _ := server.login_load(&l)
	testing.expect_value(t, result, server.Login_Result.Not_Logged_In)

	testing.expect(t, expired_login(l.path))
	waiter := thread.create_and_start_with_poly_data(&l, proc(l: ^server.Login) {
		context.logger = {}
		res, _ := server.login_load(l)
		assert(res == .Stopped)
	})
	time.sleep(1500 * time.Millisecond)
	testing.expect(t, !thread.is_done(waiter), "it keeps trying")
	start := time.tick_now()
	server.login_stop(&l)
	thread.join(waiter)
	thread.destroy(waiter)
	testing.expectf(t, time.tick_since(start) < time.Second, "stopping took %v", time.tick_since(start))

	m: Mock
	mock_start(&m)
	defer mock_stop(&m)
	m.sessions_fail = 1
	l2 := server.Login {
		session = tidal.session_create(),
		path    = l.path,
	}
	defer tidal.session_destroy(l2.session)
	tidal.session_point_at(l2.session, m.base_url)
	l2.session.config.api_oauth2_token = fmt.tprintf("%stoken", m.base_url)
	result, _ = server.login_load(&l2)
	testing.expect_value(t, result, server.Login_Result.Ok)
	testing.expect_value(t, m.refreshes, 1)
}

// Why a login failed is said in words that hold nothing from the paste or
// from TIDAL.
@(test)
server_login_errors_are_fixed_text :: proc(t: ^testing.T) {
	_, err := tidal.pkce_redirect_code("https://example.com/?code=SECRET", "https://tidal.com/android/login/auth")
	testing.expect(t, strings.contains(tidal.error_string(err, context.temp_allocator), "SECRET"))
	said := server.login_error_text(err, context.temp_allocator)
	testing.expect(t, said != "" && !strings.contains(said, "SECRET"), said)
}

// reset keeps fake, so a fake queue played after a stop is still fake
// and never asks the host for a stream.
@(test)
engine_reset_keeps_fake :: proc(t: ^testing.T) {
	e: playback.Engine
	e.fake = true
	e.index = -1
	playback.reset(&e)
	testing.expect(t, e.fake)
	testing.expect_value(t, e.index, -1)
}

@(private = "file")
number_of :: proc(obj: json.Object, key: string) -> i64 {
	n, _ := obj[key].(json.Integer)
	return n
}

// answer_to is the next line with id, which has to come before 200 others.
@(private = "file")
answer_to :: proc(c: ^Conn, id: i64) -> json.Object {
	for _ in 0 ..< 200 {
		obj := next_line(c) or_break
		if n, has := obj["id"].(json.Integer); has && n == id {
			return obj
		}
	}
	return nil
}

// fetch_queue reads the whole queue page by page: the ids in play order and
// each one's index.
@(private = "file")
fetch_queue :: proc(t: ^testing.T, c: ^Conn, count := 500) -> (ids, indexes: []i64, generation: i64) {
	id_list, index_list := make([dynamic]i64, context.temp_allocator), make([dynamic]i64, context.temp_allocator)
	for {
		say(c, fmt.tprintf(`{{"cmd":"queue","id":900,"from":%d,"count":%d}}`, len(id_list), count))
		page := answer_to(c, 900)
		testing.expect_value(t, field(page, "type"), "queue")
		testing.expect_value(t, number_of(page, "from"), i64(len(id_list)))
		testing.expect(t, generation == 0 || generation == number_of(page, "generation"))
		generation = number_of(page, "generation")
		items, _ := page["items"].(json.Array)
		for v in items {
			it, _ := v.(json.Object)
			append(&id_list, number_of(it, "id"))
			append(&index_list, number_of(it, "index"))
		}
		if len(items) == 0 || i64(len(id_list)) >= number_of(page, "count") {
			return id_list[:], index_list[:], generation
		}
	}
}

// A client gets the whole queue in pages, in play order with each item's
// place in the list, and only what's next from the status's place on.
@(test)
server_sends_its_queue :: proc(t: ^testing.T) {
	r, ok := server_start({name = "Test", fake = true, volume = 1})
	testing.expect(t, ok)
	if !ok {
		return
	}
	defer server_end(&r)
	c, dialed := dial(&r)
	testing.expect(t, dialed)
	if !dialed {
		return
	}
	defer hang_up(&c)
	ids, _, _ := fetch_queue(t, &c)
	testing.expect_value(t, len(ids), 0)

	say(&c, play_line(1234, 700))
	say(&c, `{"cmd":"shuffle","on":true}`)
	st, _ := status_until(&c, proc(st: json.Object) -> bool {return is_true(st, "shuffle") && index_of(st) == 700})
	testing.expect_value(t, number_of(st, "place"), 0)
	generation: i64
	indexes: []i64
	ids, indexes, generation = fetch_queue(t, &c)
	testing.expect_value(t, len(ids), 1234)
	testing.expect_value(t, generation, number_of(st, "generation"))
	testing.expect_value(t, ids[0], 1700)
	seen: [1234]bool
	in_order := 0
	for i, place in indexes {
		testing.expect_value(t, ids[place], 1000 + i)
		testing.expect(t, !seen[i])
		seen[i] = true
		in_order += 1 if i == i64(place) else 0
	}
	testing.expect(t, in_order < 100, "the order is shuffled")

	// next plays what the order says, and leaves the generation.
	say(&c, `{"cmd":"next"}`)
	st, _ = status_until(&c, proc(st: json.Object) -> bool {return number_of(st, "place") == 1})
	testing.expect_value(t, index_of(st), indexes[1])
	testing.expect_value(t, number_of(st, "generation"), generation)
	// Items come with all the fields play had, enough to take the queue back.
	say(&c, `{"cmd":"queue","from":1,"count":1,"id":5}`)
	page := answer_to(&c, 5)
	items, _ := page["items"].(json.Array)
	testing.expect_value(t, len(items), 1)
	it, _ := items[0].(json.Object)
	testing.expect_value(t, number_of(it, "seconds"), 5)
	testing.expect_value(t, field(it, "artist"), `A "quoted" one`)

	// Turned off, it's list order again, which is another generation.
	say(&c, `{"cmd":"shuffle","on":false}`)
	st, _ = status_until(&c, proc(st: json.Object) -> bool {return !is_true(st, "shuffle")})
	testing.expect(t, number_of(st, "generation") > generation)
	testing.expect_value(t, number_of(st, "place"), index_of(st))
}

// Pages with long titles end early, and every one has at least an item.
@(test)
server_bounds_queue_pages :: proc(t: ^testing.T) {
	r, ok := server_start({name = "Test", fake = true, volume = 1})
	testing.expect(t, ok)
	if !ok {
		return
	}
	defer server_end(&r)
	c, dialed := dial(&r)
	testing.expect(t, dialed)
	if !dialed {
		return
	}
	defer hang_up(&c)
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"cmd":"play","items":[{"id":1000}`)
	for i in 1 ..< 9 {
		fmt.sbprintf(&b, `,{{"id":%d,"title":"%s"}}`, 1000 + i, strings.repeat("x", 300 << 10 if i == 4 else 50 << 10, context.temp_allocator))
	}
	strings.write_string(&b, "]}")
	say(&c, strings.to_string(b))
	status_until(&c, proc(st: json.Object) -> bool {return number_of(st, "count") == 9})
	ids, _, _ := fetch_queue(t, &c)
	testing.expect_value(t, len(ids), 9)
	for id, i in ids {
		testing.expect_value(t, id, i64(1000 + i))
	}
	say(&c, `{"cmd":"queue","id":1}`)
	items, _ := answer_to(&c, 1)["items"].(json.Array)
	testing.expect(t, len(items) > 0 && len(items) < 6, "a page stays small")
}

// Commands on the queue a client has seen: played by index, inserted into
// and removed from, each answered with its id and refused when the queue has
// changed since.
@(test)
server_edits_its_queue :: proc(t: ^testing.T) {
	r, ok := server_start({name = "Test", fake = true, volume = 1})
	testing.expect(t, ok)
	if !ok {
		return
	}
	defer server_end(&r)
	c, dialed := dial(&r)
	testing.expect(t, dialed)
	if !dialed {
		return
	}
	defer hang_up(&c)
	st, _ := status_until(&c, proc(st: json.Object) -> bool {return true})
	empty := number_of(st, "generation")
	say(&c, fmt.tprintf(`{{"cmd":"insert","id":1,"generation":%d,"items":[{{"id":5}}]}}`, empty))
	testing.expect_value(t, field(answer_to(&c, 1), "type"), "error")

	say(&c, play_line(4, 1))
	st, _ = status_until(&c, proc(st: json.Object) -> bool {return is_true(st, "advancing")})
	first := number_of(st, "generation")
	testing.expect(t, first > empty)

	say(&c, fmt.tprintf(`{{"cmd":"play_index","id":2,"generation":%d,"index":2}}`, first))
	ack := answer_to(&c, 2)
	testing.expect_value(t, field(ack, "type"), "ok")
	testing.expect_value(t, number_of(ack, "generation"), first)
	st, _ = status_until(&c, proc(st: json.Object) -> bool {return index_of(st) == 2 && is_true(st, "advancing")})
	testing.expect_value(t, track_title(st), "Track 3")

	// 1000 1001 [1002] 1003, with one put before and one to play next.
	say(&c, fmt.tprintf(`{{"cmd":"insert","id":3,"generation":%d,"at":0,"items":[{{"id":50}}]}}`, first))
	second := number_of(answer_to(&c, 3), "generation")
	testing.expect(t, second > first)
	say(&c, fmt.tprintf(`{{"cmd":"insert","id":4,"generation":%d,"next":true,"items":[{{"id":60}}]}}`, second))
	third := number_of(answer_to(&c, 4), "generation")
	st, _ = status_until(&c, proc(st: json.Object) -> bool {return number_of(st, "count") == 6})
	testing.expect_value(t, index_of(st), 3)
	testing.expect_value(t, track_title(st), "Track 3")
	testing.expect(t, is_true(st, "advancing"), "the track plays on")
	ids, _, generation := fetch_queue(t, &c)
	testing.expect(t, slice.equal(ids, []i64{50, 1000, 1001, 1002, 60, 1003}))
	testing.expect_value(t, generation, third)

	// Everything made for an older queue is refused.
	for line, i in ([]string{`"play_index","index":0`, `"insert","items":[{"id":5}]`, `"remove","indexes":[0]`}) {
		say(&c, fmt.tprintf(`{{"cmd":%s,"id":%d,"generation":%d}}`, line, 10 + i, first))
		refused := answer_to(&c, i64(10 + i))
		testing.expect_value(t, field(refused, "type"), "error")
		testing.expect(t, is_true(refused, "stale"))
	}
	// So is an index past the end, which isn't stale.
	for line, i in ([]string{`"play_index","index":6`, `"insert","at":7,"items":[{"id":5}]`, `"remove","indexes":[0,6]`}) {
		say(&c, fmt.tprintf(`{{"cmd":%s,"id":%d,"generation":%d}}`, line, 20 + i, third))
		refused := answer_to(&c, i64(20 + i))
		testing.expect_value(t, field(refused, "type"), "error")
		testing.expect(t, !is_true(refused, "stale"))
	}
	ids, _, generation = fetch_queue(t, &c)
	testing.expect_value(t, len(ids), 6)
	testing.expect_value(t, generation, third)

	// The current track goes, with one before it and one listed twice.
	say(&c, fmt.tprintf(`{{"cmd":"remove","id":30,"generation":%d,"indexes":[0,3,0]}}`, third))
	fourth := number_of(answer_to(&c, 30), "generation")
	st, _ = status_until(&c, proc(st: json.Object) -> bool {return number_of(st, "count") == 4 && is_true(st, "advancing")})
	testing.expect_value(t, index_of(st), 2)
	track, _ := st["track"].(json.Object)
	testing.expect_value(t, number_of(track, "id"), 60)

	// The rest goes too, which stops the queue.
	say(&c, fmt.tprintf(`{{"cmd":"remove","id":31,"generation":%d,"indexes":[0,1,2,3]}}`, fourth))
	testing.expect_value(t, field(answer_to(&c, 31), "type"), "ok")
	st, ok = status_until(&c, proc(st: json.Object) -> bool {return field(st, "state") == "stopped"})
	testing.expect(t, ok)
	testing.expect_value(t, number_of(st, "count"), 0)
	testing.expect(t, number_of(st, "generation") > fourth)

	// An error carries its command's id, and a ping's pong too.
	say(&c, `{"cmd":"volume","id":40}`)
	testing.expect_value(t, field(answer_to(&c, 40), "type"), "error")
	say(&c, `{"cmd":"ping","id":41}`)
	testing.expect_value(t, field(answer_to(&c, 41), "type"), "pong")
}

// Every client is pinged. One that answers stays, and one that says nothing
// is closed.
@(test)
server_closes_silent_clients :: proc(t: ^testing.T) {
	r, ok := server_start({name = "Test", fake = true, volume = 1, ping_every = 200 * time.Millisecond})
	testing.expect(t, ok)
	if !ok {
		return
	}
	defer server_end(&r)
	silent, dialed := dial(&r)
	c, dialed2 := dial(&r)
	testing.expect(t, dialed && dialed2)
	if !dialed || !dialed2 {
		return
	}
	defer hang_up(&silent)
	defer hang_up(&c)
	start := time.tick_now()
	pings := 0
	for time.tick_since(start) < 1500 * time.Millisecond {
		obj := next_line(&c) or_break
		if field(obj, "type") == "ping" {
			pings += 1
			say(&c, `{"cmd":"pong"}`)
		}
	}
	testing.expect(t, !c.closed, "a client that answers stays")
	testing.expectf(t, pings >= 4 && pings <= 8, "%d pings", pings)
	pinged := false
	for !silent.closed {
		obj := next_line(&silent) or_break
		pinged ||= field(obj, "type") == "ping"
	}
	testing.expect(t, pinged)
	testing.expect(t, silent.closed, "a silent one is closed")
}

// A connection that says no hello is closed with an error, even while it
// sends the hello a byte at a time or one without an end.
@(test)
server_waits_only_so_long_for_a_hello :: proc(t: ^testing.T) {
	r, ok := server_start({name = "Test", fake = true, volume = 1, hello_wait = 400 * time.Millisecond})
	testing.expect(t, ok)
	if !ok {
		return
	}
	defer server_end(&r)
	stays, _ := dial(&r)
	defer hang_up(&stays)
	quiet, connected := connect(&r)
	testing.expect(t, connected)
	defer hang_up(&quiet)
	slow, connected2 := connect(&r)
	testing.expect(t, connected2)
	defer hang_up(&slow)
	start := time.tick_now()
	for time.tick_since(start) < 300 * time.Millisecond {
		net.send_tcp(slow.socket, {' '})
		time.sleep(50 * time.Millisecond)
	}
	for c in ([]^Conn{&quiet, &slow}) {
		testing.expect_value(t, error_next(c), server.HELLO_LATE)
		next_line(c)
		testing.expect(t, c.closed)
	}
	testing.expect(t, time.tick_since(start) < 2 * time.Second)

	long, connected3 := connect(&r)
	testing.expect(t, connected3)
	defer hang_up(&long)
	net.send_tcp(long.socket, transmute([]u8)strings.repeat("x", server.MAX_HELLO + 1, context.temp_allocator))
	testing.expect_value(t, error_next(&long), "That line is too long.")

	say(&stays, `{"cmd":"ping","id":1}`)
	testing.expect_value(t, field(answer_to(&stays, 1), "type"), "pong")
}

// Past MAX_CLIENTS a connection gets an error, until another one ends.
@(test)
server_limits_connections :: proc(t: ^testing.T) {
	r, ok := server_start({name = "Test", fake = true, volume = 1})
	testing.expect(t, ok)
	if !ok {
		return
	}
	defer server_end(&r)
	conns: [server.MAX_CLIENTS]Conn
	defer for &c in conns {
		hang_up(&c)
	}
	for &c in conns {
		connected: bool
		c, connected = dial(&r)
		testing.expect(t, connected)
		hello, _ := next_line(&c)
		testing.expect_value(t, field(hello, "type"), "hello")
	}
	extra, _ := connect(&r)
	defer hang_up(&extra)
	testing.expect_value(t, error_next(&extra), server.TOO_MANY_CLIENTS)
	next_line(&extra)
	testing.expect(t, extra.closed)

	net.close(conns[0].socket)
	start := time.tick_now()
	again := false
	for !again && time.tick_since(start) < 3 * time.Second {
		c, _ := dial(&r)
		defer hang_up(&c)
		line, _ := next_line(&c)
		again = field(line, "type") == "hello"
	}
	testing.expect(t, again, "there's room again")
	conns[0].socket = net.dial_tcp(net.Endpoint{net.IP4_Loopback, r.srv.port}) or_else 0
}

// real_server is a server that plays m's FLAC with a login.
@(private = "file")
real_server :: proc(t: ^testing.T, s: ^tidal.Session) -> (r: Running, c: Conn, ok: bool) {
	r, ok = server_start({name = "Test", session = s, volume = 1})
	testing.expect(t, ok)
	if !ok {
		return
	}
	c, ok = dial(&r)
	testing.expect(t, ok)
	if !ok {
		server_end(&r)
	}
	return
}

// A fault at TIDAL doesn't run through the queue: the track is asked for
// again, and the status says why nothing plays, in the server's words.
@(test)
server_waits_out_a_fault_at_tidal :: proc(t: ^testing.T) {
	m: Mock
	mock_start(&m)
	defer mock_stop(&m)
	mock_flac(&m)
	m.playback_faults = 2 // one for the first try, one for the second
	s := session_at(m.base_url)
	defer tidal.session_destroy(s)
	r, c, ok := real_server(t, s)
	if !ok {
		return
	}
	defer server_end(&r)
	defer hang_up(&c)
	say(&c, play_line(3, 0))
	st, waited := status_until(&c, proc(st: json.Object) -> bool {return field(st, "waiting") == server.WAITING_FAULT})
	testing.expect(t, waited, "the status says TIDAL has a fault")
	testing.expect_value(t, field(st, "state"), "playing")
	testing.expect(t, !is_true(st, "advancing"))
	for _ in 0 ..< 2 {
		if st, ok = status_until(&c, proc(st: json.Object) -> bool {return is_true(st, "advancing")}); ok {
			break
		}
	}
	testing.expect(t, ok, "the track plays")
	testing.expect_value(t, index_of(st), 0)
	testing.expect_value(t, field(st, "message"), "")
	testing.expect_value(t, field(st, "waiting"), "")
}

// The other reasons a track may have to wait each have their text.
@(test)
server_says_what_it_waits_for :: proc(t: ^testing.T) {
	m: Mock
	mock_start(&m)
	defer mock_stop(&m)
	mock_flac(&m)
	flac := m.playback["LOSSLESS"]
	s := session_at(m.base_url)
	defer tidal.session_destroy(s)
	r, c, ok := real_server(t, s)
	if !ok {
		return
	}
	defer server_end(&r)
	defer hang_up(&c)
	sync.atomic_store(&m.playback_drops, 1)
	say(&c, play_line(3, 0))
	_, ok = status_until(&c, proc(st: json.Object) -> bool {return field(st, "waiting") == server.WAITING_STREAM})
	testing.expect(t, ok, "the first try")
	_, ok = status_until(&c, proc(st: json.Object) -> bool {return field(st, "waiting") == server.WAITING_NETWORK})
	testing.expect(t, ok, "the network")
	say(&c, `{"cmd":"pause"}`)
	st, _ := status_until(&c, proc(st: json.Object) -> bool {return field(st, "state") == "paused"})
	testing.expect_value(t, field(st, "waiting"), "")
	{
		sync.guard(&m.mutex)
		m.playback["LOSSLESS"] = {429, `{"userMessage":"SECRET"}`}
	}
	say(&c, `{"cmd":"next"}`)
	_, ok = status_until(&c, proc(st: json.Object) -> bool {return field(st, "waiting") == server.WAITING_LIMIT})
	testing.expect(t, ok, "a rate limit")
	{
		sync.guard(&m.mutex)
		m.playback["LOSSLESS"] = flac
	}
	_, ok = status_until(&c, proc(st: json.Object) -> bool {return is_true(st, "advancing")})
	testing.expect(t, ok, "it plays in the end")
}

// While the player waits for bytes the status says so once, with where the
// track stands. Bytes that then come slower than they play don't bring a
// status for each gap.
@(test)
server_says_when_the_audio_runs_dry :: proc(t: ^testing.T) {
	m: Mock
	mock_start(&m)
	defer mock_stop(&m)
	mock_flac(&m)
	size := len(m.files["/a.flac"])
	m.file_burst = size * 3 / 10 // about 1.5 s
	m.file_chunk = size / 65 // 80 ms, every 100 ms
	m.file_held = true
	s := session_at(m.base_url)
	defer tidal.session_destroy(s)
	r, c, ok := real_server(t, s)
	if !ok {
		return
	}
	defer server_end(&r)
	defer hang_up(&c)
	say(&c, play_line(1, 0))
	st: json.Object
	st, ok = status_until(&c, proc(st: json.Object) -> bool {return is_true(st, "advancing")})
	testing.expect(t, ok, "the track plays")
	st, ok = status_until(&c, proc(st: json.Object) -> bool {return !is_true(st, "advancing")})
	testing.expect(t, ok, "it runs dry")
	testing.expect_value(t, field(st, "state"), "playing")
	testing.expect_value(t, field(st, "waiting"), server.WAITING_AUDIO)
	at, _ := st["position"].(json.Float)
	testing.expectf(t, at > 1 && at < 2, "the position is where it stopped, not %v", at)

	sync.atomic_store(&m.file_held, false)
	start := time.tick_now()
	statuses := 0
	for time.tick_since(start) < 2500 * time.Millisecond {
		before := len(c.buf)
		chunk: [16 << 10]u8
		n, _ := net.recv_tcp(c.socket, chunk[:])
		append(&c.buf, ..chunk[:n])
		statuses += strings.count(string(c.buf[before:]), "\n")
	}
	testing.expectf(t, statuses <= 6, "%d statuses in 2.5 s of gaps", statuses)

	// All of it comes at once now: it plays on without a gap.
	m.file_burst = 0
	say(&c, `{"cmd":"seek","position":1}`)
	st, ok = status_until(&c, proc(st: json.Object) -> bool {return is_true(st, "advancing")})
	testing.expect(t, ok, "it plays on")
}

// Stopping the server while TIDAL answers a token refresh waits for the
// answer, so the file has the new refresh token.
@(test)
server_keeps_a_token_rotated_while_it_stops :: proc(t: ^testing.T) {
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
	testing.expect(t, expired_login(l.path))
	result, _ := server.login_load(&l)
	testing.expect_value(t, result, server.Login_Result.Ok)
	auth := tidal.session_auth(l.session, context.temp_allocator)
	testing.expect_value(t, auth.refresh_token, "refresh-1")
	auth.expiry_time = time.time_add(time.now(), -time.Hour)
	tidal.session_restore(l.session, auth)

	m.token_delay = 1500 * time.Millisecond
	r, c, ok := real_server(t, l.session)
	if !ok {
		return
	}
	defer hang_up(&c)
	say(&c, play_line(1, 0))
	start := time.tick_now()
	for mock_count(&m, "POST /token") < 2 && time.tick_since(start) < 3 * time.Second {
		time.sleep(5 * time.Millisecond)
	}
	testing.expect_value(t, mock_count(&m, "POST /token"), 2)
	server_end(&r)
	data, _ := os.read_entire_file(l.path, context.temp_allocator)
	testing.expect(t, strings.contains(string(data), `"refresh_token": {"data": "refresh-2"}`), "the file has the new refresh token")
}
