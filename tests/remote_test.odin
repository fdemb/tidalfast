package tidal_tests

import "core:fmt"
import "core:net"
import "core:strings"
import "core:testing"
import "core:thread"
import "core:time"

import "../src/channel"
import "../src/playback"
import "../src/remote"
import "../src/server"

// The client of src/remote against a tidalfast-server in this process.

no_wake :: proc "c" () {}

// Remote_Peer is a client and everything it has heard.
Remote_Peer :: struct {
	c:       ^remote.Client,
	online:  int,
	offline: int,
	hello:   remote.Online,
	reason:  remote.Small,
	why:     remote.Why,
	final:   bool,
	waiting: bool,
	code:    Maybe(channel.Code),
	paired:  Maybe(channel.Key),
	login:   Maybe(remote.Login),
	url:     string, // temporary allocator
	answers: [dynamic]remote.Answer,
	status:  ^remote.Status,
	queue:   ^remote.Queue,
}

peer_open :: proc(address: string, opts: remote.Options = {}) -> (p: Remote_Peer) {
	opts := opts
	opts.wake = no_wake
	if opts.key == {} {
		opts.key = CLIENT_KEY
	}
	if opts.pin == nil && !opts.pair {
		opts.pin = key_public(SERVER_KEY)
	}
	if opts.retry_first == 0 {
		opts.retry_first = 20 * time.Millisecond
	}
	p.c = remote.open(address, opts)
	p.answers = make([dynamic]remote.Answer)
	return
}

peer_close :: proc(p: ^Remote_Peer) {
	remote.close(p.c, wait = true)
	remote.status_free(p.status)
	remote.queue_free(p.queue)
	delete(p.answers)
}

peer_at :: proc(r: ^Running, opts: remote.Options = {}) -> Remote_Peer {
	return peer_open(fmt.tprintf("127.0.0.1:%d", r.srv.port), opts)
}

peer_take :: proc(p: ^Remote_Peer) {
	events, st := remote.take(p.c)
	for e in events {
		switch v in e {
		case remote.Online:
			p.online += 1
			p.hello = v
		case remote.Offline:
			p.offline += 1
			p.reason, p.why, p.final = v.reason, v.why, v.final
		case remote.Answer:
			append(&p.answers, v)
		case ^remote.Queue:
			remote.queue_free(p.queue)
			p.queue = v
		case remote.Pair_Waiting:
			p.waiting = true
		case remote.Pair_Code:
			p.code = v.code
		case remote.Paired:
			p.paired = v.key
		case remote.Login:
			p.login = v
		case remote.Login_Url:
			p.url = strings.clone(v.url, context.temp_allocator)
			remote.event_free(e)
		}
	}
	if st != nil {
		remote.status_free(p.status)
		p.status = st
	}
}

// peer_until takes what comes until done says yes, for up to 5 s.
peer_until :: proc(p: ^Remote_Peer, done: proc(p: ^Remote_Peer) -> bool) -> bool {
	start := time.tick_now()
	for time.tick_since(start) < 5 * time.Second {
		peer_take(p)
		if done(p) {
			return true
		}
		time.sleep(2 * time.Millisecond)
	}
	return false
}

peer_answer :: proc(p: ^Remote_Peer, id: i64) -> (a: remote.Answer, ok: bool) {
	start := time.tick_now()
	for time.tick_since(start) < 5 * time.Second {
		peer_take(p)
		for one in p.answers {
			if one.id == id {
				return one, true
			}
		}
		time.sleep(2 * time.Millisecond)
	}
	return {}, false
}

has_status :: proc(p: ^Remote_Peer) -> bool {
	return p.status != nil
}

advancing :: proc(p: ^Remote_Peer) -> bool {
	return p.status != nil && p.status.advancing
}

@(private = "file")
queue_of :: proc(ids: ..i64) -> ^remote.Queue {
	q := remote.queue_new(len(ids))
	for id, i in ids {
		remote.queue_set(q, i, {id = id, title = fmt.tprintf("Track %d", id), artist = "One, Two", album = "An \"album\"", cover = "ab-cd", seconds = 5, album_id = 7, track_num = i + 1, artists = []remote.Artist{{31, "One"}, {32, "Two"}}})
	}
	return q
}

@(private = "file")
ids_of :: proc(q: ^remote.Queue) -> []i64 {
	out := make([]i64, len(q.items), context.temp_allocator)
	for it, i in q.items {
		out[i] = it.id
	}
	return out
}

// A client connects, plays, controls and edits, and gets the queue back as
// it sent it, artists and all.
@(test)
remote_plays_and_controls :: proc(t: ^testing.T) {
	r, ok := server_start({name = "Kitchen", fake = true, volume = 0.5})
	testing.expect(t, ok)
	if !ok {
		return
	}
	defer server_end(&r)
	p := peer_at(&r)
	defer peer_close(&p)
	testing.expect(t, peer_until(&p, has_status), "it connects")
	testing.expect_value(t, playback.small_str(&p.hello.name), "Kitchen")
	testing.expect_value(t, playback.small_str(&p.hello.id), channel.key_id(key_public(SERVER_KEY), context.temp_allocator))
	if p.status == nil {
		return
	}
	testing.expect_value(t, p.status.state, remote.Play_State.Stopped)
	testing.expect_value(t, p.status.volume, 0.5)

	a, _ := peer_answer(&p, remote.play(p.c, queue_of(11, 12, 13), 1, 2, false))
	testing.expect(t, !a.failed && a.generation > 0, "it plays")
	testing.expect(t, peer_until(&p, advancing))
	testing.expect_value(t, p.status.index, 1)
	testing.expect_value(t, p.status.generation, a.generation)
	testing.expect_value(t, p.status.track.id, 12)
	testing.expect_value(t, p.status.track.album_id, 7)
	testing.expect_value(t, len(p.status.track.artists), 2)
	if len(p.status.track.artists) == 2 {
		testing.expect_value(t, p.status.track.artists[1], remote.Artist{32, "Two"})
	}
	testing.expectf(t, p.status.position >= 2 && p.status.position < 4, "at %v", p.status.position)

	remote.command(p.c, "pause")
	testing.expect(t, peer_until(&p, proc(p: ^Remote_Peer) -> bool {return p.status.state == .Paused}), "it pauses")
	remote.seek(p.c, 4)
	testing.expect(t, peer_until(&p, proc(p: ^Remote_Peer) -> bool {return p.status.position == 4}), "it seeks")
	remote.set_volume(p.c, 0.25)
	remote.set_repeat(p.c, .One)
	remote.set_shuffle(p.c, true)
	remote.command(p.c, "next")
	testing.expect(t, peer_until(&p, proc(p: ^Remote_Peer) -> bool {
		st := p.status
		return st.volume == 0.25 && st.repeat == .One && st.shuffle && st.track.id != 12
	}), "every command shows in the status")
	remote.set_shuffle(p.c, false)

	remote.fetch_queue(p.c)
	testing.expect(t, peer_until(&p, proc(p: ^Remote_Peer) -> bool {return p.queue != nil}), "the queue comes")
	if p.queue == nil {
		return
	}
	testing.expect_value(t, len(p.queue.items), 3)
	testing.expect_value(t, p.queue.items[0].album, "An \"album\"")
	testing.expect_value(t, p.queue.items[2].id, 13)
	testing.expect_value(t, p.queue.items[2].artists[0], remote.Artist{31, "One"})
}

// A status from before a command doesn't undo what the app shows for it: the
// client keeps it back until the answer, and one always follows the answer.
@(test)
remote_holds_statuses_a_command_outdates :: proc(t: ^testing.T) {
	r, ok := server_start({name = "Test", fake = true, volume = 1})
	testing.expect(t, ok)
	if !ok {
		return
	}
	defer server_end(&r)
	p := peer_at(&r)
	defer peer_close(&p)
	testing.expect(t, peer_until(&p, has_status))
	peer_answer(&p, remote.play(p.c, queue_of(11, 12), 0, 0, false))
	testing.expect(t, peer_until(&p, advancing))
	for i in 0 ..< 40 {
		pause := i % 2 == 0
		id := remote.command(p.c, "pause" if pause else "resume")
		for {
			before := len(p.answers)
			old := p.status
			peer_take(&p)
			if p.status != old && p.status != nil {
				testing.expectf(t, (p.status.state == .Paused) == pause, "status %d is from after the command", i)
				break
			}
			if len(p.answers) == before {
				time.sleep(time.Millisecond)
			}
		}
		testing.expect_value(t, p.answers[len(p.answers) - 1].id, id)
	}
	// Nothing changes, and a status comes all the same.
	remote.status_free(p.status)
	p.status = nil
	remote.command(p.c, "resume")
	testing.expect(t, peer_until(&p, has_status))
}

// A queue that's already shuffled plays in the client's order, and comes
// back in it, over many pages.
@(test)
remote_moves_a_shuffled_queue :: proc(t: ^testing.T) {
	N :: 1300
	r, ok := server_start({name = "Test", fake = true, volume = 1})
	testing.expect(t, ok)
	if !ok {
		return
	}
	defer server_end(&r)
	p := peer_at(&r)
	defer peer_close(&p)
	testing.expect(t, peer_until(&p, has_status))
	q := remote.queue_new(N, ordered = true)
	for i in 0 ..< N {
		remote.queue_set(q, i, {id = i64(1000 + i), title = "A track", seconds = 5})
		q.order[i] = (i * 7) % N // 7 and 1300 share no factor
	}
	remote.set_shuffle(p.c, true)
	a, _ := peer_answer(&p, remote.play(p.c, q, 7, 0, true))
	testing.expect(t, !a.failed, playback.small_str(&a.message))
	remote.command(p.c, "next")
	testing.expect(t, peer_until(&p, proc(p: ^Remote_Peer) -> bool {return p.status.track.id == 1014}), "next is the client's next")
	remote.fetch_queue(p.c)
	testing.expect(t, peer_until(&p, proc(p: ^Remote_Peer) -> bool {return p.queue != nil}))
	if p.queue == nil {
		return
	}
	testing.expect_value(t, len(p.queue.items), N)
	wrong := 0
	for i in 0 ..< N {
		wrong += int(p.queue.order[i] != (i * 7) % N || p.queue.items[i].id != i64(1000 + i))
	}
	testing.expect_value(t, wrong, 0)
}

// Edits name the queue they're for. One for an old queue changes nothing.
@(test)
remote_edits_the_queue :: proc(t: ^testing.T) {
	r, ok := server_start({name = "Test", fake = true, volume = 1})
	testing.expect(t, ok)
	if !ok {
		return
	}
	defer server_end(&r)
	p := peer_at(&r)
	defer peer_close(&p)
	testing.expect(t, peer_until(&p, has_status))
	first, _ := peer_answer(&p, remote.play(p.c, queue_of(1, 2, 3), 0, 0, false))
	next, _ := peer_answer(&p, remote.insert(p.c, queue_of(9), first.generation, nil))
	testing.expect(t, !next.failed)
	last, _ := peer_answer(&p, remote.insert(p.c, queue_of(8), next.generation, 4))
	testing.expect(t, !last.failed)
	stale, _ := peer_answer(&p, remote.remove(p.c, first.generation, 0))
	testing.expect(t, stale.failed && stale.stale, "an old generation is stale")
	gone, _ := peer_answer(&p, remote.remove(p.c, last.generation, 2))
	testing.expect(t, !gone.failed)
	remote.fetch_queue(p.c)
	testing.expect(t, peer_until(&p, proc(p: ^Remote_Peer) -> bool {return p.queue != nil}))
	if p.queue != nil {
		testing.expect_value(t, fmt.tprint(ids_of(p.queue)), "[1, 9, 3, 8]")
		testing.expect_value(t, p.queue.generation, gone.generation)
	}
}

// A server that goes away and comes back is connected to again, with no
// call from the app, and a command in between isn't kept.
@(test)
remote_connects_again :: proc(t: ^testing.T) {
	r, ok := server_start({name = "Test", fake = true, volume = 1})
	testing.expect(t, ok)
	if !ok {
		return
	}
	port := r.srv.port
	p := peer_at(&r)
	defer peer_close(&p)
	testing.expect(t, peer_until(&p, has_status))
	server_end(&r)
	testing.expect(t, peer_until(&p, proc(p: ^Remote_Peer) -> bool {return p.offline > 1}), "it tries again")
	testing.expect_value(t, playback.small_str(&p.reason), remote.UNREACHABLE)
	testing.expect_value(t, remote.command(p.c, "pause"), 0)
	testing.expect(t, !remote.fetch_queue(p.c))

	r, ok = server_start({name = "Test", fake = true, volume = 1, listen = {port = port}})
	testing.expect(t, ok, "the port is free again")
	if !ok {
		return
	}
	defer server_end(&r)
	testing.expect(t, peer_until(&p, proc(p: ^Remote_Peer) -> bool {return p.online == 2}), "it's back")
}

// A server that stops answering, as one behind a network that's gone, is
// given up on once a command has waited.
@(test)
remote_gives_up_on_a_silent_server :: proc(t: ^testing.T) {
	silent_server(t, "", proc(t: ^testing.T, address: string) {
		p := peer_open(address, {answer_wait = 150 * time.Millisecond, retry_first = time.Minute})
		defer peer_close(&p)
		testing.expect(t, peer_until(&p, proc(p: ^Remote_Peer) -> bool {return p.online == 1}))
		testing.expect(t, remote.command(p.c, "pause") != 0)
		testing.expect(t, peer_until(&p, proc(p: ^Remote_Peer) -> bool {return p.offline == 1}))
		testing.expect_value(t, playback.small_str(&p.reason), remote.LOST)
	})
}

@(test)
remote_says_what_is_wrong_with_a_server :: proc(t: ^testing.T) {
	@(static) reason: string
	for c in ([][2]string{
		{"HTTP/1.1 400 Bad Request\r\n\r\n", remote.NOT_A_SERVER},
		{`{"type":"hello","protocol":1,"name":"Earlier","id":""}` + "\n", remote.OTHER_PROTOCOL},
		{"TIDALfast 3\n", remote.OTHER_PROTOCOL},
		{`{"type":"error","message":"` + server.TOO_MANY_CLIENTS + `"}` + "\n", server.TOO_MANY_CLIENTS},
		{`[1,2]` + "\n", remote.NOT_A_SERVER},
	}) {
		reason = c[1]
		silent_server(t, c[0], proc(t: ^testing.T, address: string) {
			p := peer_open(address, {retry_first = time.Minute})
			defer peer_close(&p)
			testing.expect(t, peer_until(&p, proc(p: ^Remote_Peer) -> bool {return p.offline == 1}), reason)
			testing.expect_value(t, playback.small_str(&p.reason), reason)
		})
	}
}

// silent_server takes one connection, sends it text, and nothing more. With
// "" it makes the handshake and says hello instead.
@(private = "file")
silent_server :: proc(t: ^testing.T, text: string, body: proc(t: ^testing.T, address: string)) {
	Silent :: struct {
		listener: net.TCP_Socket,
		text:     string,
	}
	listener, err := net.listen_tcp({net.IP4_Loopback, 0})
	testing.expect(t, err == nil)
	ep, _ := net.bound_endpoint(listener)
	s := Silent{listener, text}
	th := thread.create_and_start_with_poly_data(&s, proc(s: ^Silent) {
		sock, _, e := net.accept_tcp(s.listener)
		if e != nil {
			return
		}
		defer net.close(sock)
		if s.text == "" {
			key := SERVER_KEY
			ch: channel.Channel
			if _, bad := channel.greeting(sock); bad != .None || channel.accept(&ch, sock, &key) != .None {
				return
			}
			defer channel.destroy(&ch)
			hello := `{"type":"hello","protocol":2,"name":"Silent","id":"","paired":true}` + "\n"
			channel.write(&ch, transmute([]u8)hello)
		}
		net.send_tcp(sock, transmute([]u8)s.text)
		if strings.has_prefix(s.text, "HTTP") {
			return
		}
		buf: [1024]u8
		for {
			n, re := net.recv_tcp(sock, buf[:])
			if n == 0 || re != nil {
				return
			}
		}
	})
	body(t, fmt.tprintf("127.0.0.1:%d", ep.port))
	thread.join(th)
	thread.destroy(th)
	net.close(listener)
}

@(test)
remote_position_moves_while_advancing :: proc(t: ^testing.T) {
	now := time.tick_now()
	came := time.tick_add(now, -3 * time.Second)
	testing.expect_value(t, remote.position(10, came, true, 100, now), 13)
	testing.expect_value(t, remote.position(10, came, false, 100, now), 10)
	testing.expect_value(t, remote.position(99, came, true, 100, now), 100)
	testing.expect_value(t, remote.position(10, came, true, 0, now), 13)
}
