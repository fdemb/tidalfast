package tidal_tests

import "core:encoding/base64"
import "core:encoding/json"
import "core:fmt"
import "core:net"
import "core:strings"
import "core:testing"
import "core:thread"
import "core:time"

import "../src/playback"
import "../src/server"
import "../src/tidal"

// tidalfast-server in the test's process: it listens on a free loopback
// port, and the test talks to it over TCP as TIDALfast on another device
// would.

@(private = "file")
Running :: struct {
	srv:    ^server.Server,
	thread: ^thread.Thread,
}

@(private = "file")
server_start :: proc(opts: server.Options) -> (r: Running, ok: bool) {
	opts := opts
	opts.listen = {address = net.IP4_Loopback, port = 0}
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

@(private = "file")
server_end :: proc(r: ^Running) {
	server.stop(r.srv)
	thread.join(r.thread)
	thread.destroy(r.thread)
	server.destroy(r.srv)
}

@(private = "file")
Conn :: struct {
	socket: net.TCP_Socket,
	buf:    [dynamic]u8,
}

@(private = "file")
dial :: proc(r: ^Running) -> (c: Conn, ok: bool) {
	sock, err := net.dial_tcp(net.Endpoint{address = net.IP4_Loopback, port = r.srv.port})
	if err != nil {
		return {}, false
	}
	net.set_option(sock, .Receive_Timeout, 100 * time.Millisecond)
	return {socket = sock, buf = make([dynamic]u8)}, true
}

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
		for i in 0 ..< len(c.buf) {
			if c.buf[i] != '\n' {
				continue
			}
			v, err := json.parse(c.buf[:i], .JSON, true, context.temp_allocator)
			remove_range(&c.buf, 0, i + 1)
			o, is_obj := v.(json.Object)
			return o, err == nil && is_obj
		}
		chunk: [4096]u8
		n, err := net.recv_tcp(c.socket, chunk[:])
		if err == nil && n == 0 {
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

@(private = "file")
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
	told := false
	for !told {
		obj := next_line(&c) or_break
		told = field(obj, "type") == "error"
		if told {
			testing.expect(t, strings.has_prefix(field(obj, "message"), "That line isn't a command"), field(obj, "message"))
		}
	}
	testing.expect(t, told, "the server says the line wasn't a command")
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

// The real path: the server resolves each track with its own session, here
// against the test's mock, and plays the FLAC it points at. A track TIDAL
// won't play is skipped with a message naming it.
@(test)
server_resolves_streams_with_its_login :: proc(t: ^testing.T) {
	m: Mock
	mock_start(&m)
	defer mock_stop(&m)
	file, _ := test_flac(200, 0)
	m.files["/a.flac"] = file
	manifest := fmt.tprintf(`{{"mimeType":"audio/flac","codecs":"flac","encryptionType":"NONE","urls":["%sa.flac"]}}`, m.base_url)
	encoded, _ := base64.encode(transmute([]u8)manifest, allocator = context.temp_allocator)
	m.playback["LOSSLESS"] = {200, fmt.tprintf(`{{"trackId":1000,"audioQuality":"LOSSLESS","manifestMimeType":"application/vnd.tidal.bts","manifest":"%s","bitDepth":16,"sampleRate":44100}}`, encoded)}
	// Track 1000 isn't ready at TIDAL.
	m.answers["/tracks/1000/playbackinfopostpaywall"] = {401, `{"status":401,"subStatus":4005,"userMessage":"Asset is not ready for playback"}`}

	s := tidal.session_create()
	defer tidal.session_destroy(s)
	tidal.session_point_at(s, m.base_url)
	tidal.session_restore(s, TEST_LOGIN)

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
	// TIDAL said 5 s. Once the player has read the file, a status says its
	// real length.
	st, _ = status_until(&c, proc(st: json.Object) -> bool {
		d, _ := st["duration"].(json.Float)
		return d != 5
	})
	d, _ := st["duration"].(json.Float)
	testing.expectf(t, d > 5.2 && d < 5.25, "the duration is the file's, not %v", d)
}

// A command line is read whole or not at all.
@(test)
server_reads_commands :: proc(t: ^testing.T) {
	cmd, ok := server.parse_command(`{"cmd":"play","index":1,"position":2.5,"paused":true,"items":[{"id":5,"title":"T","seconds":7},{"id":6}],"extra":1}`)
	testing.expect(t, ok)
	testing.expect_value(t, cmd.kind, server.Command_Kind.Play)
	testing.expect_value(t, len(cmd.items), 2)
	testing.expect_value(t, cmd.items[0].title, "T")
	testing.expect_value(t, cmd.items[0].seconds, 7)
	testing.expect_value(t, cmd.items[1].id, i64(6))
	testing.expect_value(t, cmd.position, 2.5)
	testing.expect(t, cmd.paused)
	server.arena_free(cmd.arena)

	for line in ([]string{``, `[]`, `{"cmd":"dance"}`, `{"cmd":"play"}`, `{"cmd":"repeat","mode":"twice"}`, `{"cmd":"seek"`}) {
		_, read := server.parse_command(line)
		testing.expectf(t, !read, "%q isn't a command", line)
	}
	r, _ := server.parse_command(`{"cmd":"repeat","mode":"one"}`)
	testing.expect_value(t, r.repeat, .One)

	b := strings.builder_make(context.temp_allocator)
	server.write_json_string(&b, "a\"b\\c\nd\x01é")
	testing.expect_value(t, strings.to_string(b), `"a\"b\\c\nd\u0001é"`)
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
