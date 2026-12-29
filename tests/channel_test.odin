package tidal_tests

import "core:crypto"
import "core:mem"
import "core:net"
import "core:testing"
import "core:thread"
import "core:time"

import "../src/channel"

// src/channel over real sockets, with someone in between when a test wants
// one.

// Ends is a channel's two ends, connected over loopback TCP. What the client
// sends goes through a relay, which can change it.
@(private = "file")
Ends :: struct {
	client, server:             channel.Channel,
	client_key, server_key:     channel.Key, // private
	client_err, server_err:     channel.Error,
	said:                       string,
	sockets:                    [4]net.TCP_Socket, // client's, relay's to it, relay's to the server, server's
	pin:                        Maybe(channel.Key),
}

@(private = "file")
pair_of_sockets :: proc() -> (a, b: net.TCP_Socket) {
	listener, err := net.listen_tcp({net.IP4_Loopback, 0})
	assert(err == nil)
	defer net.close(listener)
	ep, _ := net.bound_endpoint(listener)
	a = net.dial_tcp(ep) or_else panic("dial")
	b, _, err = net.accept_tcp(listener)
	assert(err == nil)
	for s in ([]net.TCP_Socket{a, b}) {
		net.set_option(s, .Receive_Timeout, 3 * time.Second)
	}
	return
}

// ends_open makes the handshake through a relay that changes byte flip of
// what the client sends in it, if flip isn't negative.
@(private = "file")
ends_open :: proc(e: ^Ends, flip := -1) {
	e.client_key, e.server_key = channel.key_generate(), channel.key_generate()
	if e.pin == nil {
		e.pin = channel.key_public(&e.server_key)
	}
	e.sockets[0], e.sockets[1] = pair_of_sockets()
	e.sockets[2], e.sockets[3] = pair_of_sockets()
	server := thread.create_and_start_with_poly_data(e, proc(e: ^Ends) {
		_, e.server_err = channel.greeting(e.sockets[3])
		if e.server_err == nil {
			e.server_err = channel.accept(&e.server, e.sockets[3], &e.server_key)
		}
		if e.server_err != nil {
			net.shutdown(e.sockets[3], .Both)
		}
	})
	back := thread.create_and_start_with_poly_data(e, proc(e: ^Ends) {
		buf: [512]u8
		for {
			n, err := net.recv_tcp(e.sockets[2], buf[:])
			if err != nil || n == 0 {
				net.shutdown(e.sockets[1], .Send)
				return
			}
			net.send_tcp(e.sockets[1], buf[:n])
			// The server's only answer in a handshake that goes well.
			if n > 100 {
				return
			}
		}
	})
	client := thread.create_and_start_with_poly_data(e, proc(e: ^Ends) {
		e.client_err, e.said = channel.connect(&e.client, e.sockets[0], &e.client_key, e.pin)
		if e.client_err != nil {
			net.shutdown(e.sockets[0], .Both)
		}
	})
	// PRELUDE and the first message, 34 bytes, and the last one, 66.
	total := len(channel.PRELUDE) + 34 + 66
	for at := 0; at < total; {
		buf: [512]u8
		n, err := net.recv_tcp(e.sockets[1], buf[:total - at])
		if err != nil || n == 0 {
			net.shutdown(e.sockets[2], .Send)
			break
		}
		if flip >= at && flip < at + n {
			buf[flip - at] ~= 1
		}
		net.send_tcp(e.sockets[2], buf[:n])
		at += n
	}
	for th in ([]^thread.Thread{server, back, client}) {
		thread.join(th)
		thread.destroy(th)
	}
}

@(private = "file")
ends_close :: proc(e: ^Ends) {
	channel.destroy(&e.client)
	channel.destroy(&e.server)
	for s in e.sockets {
		net.close(s)
	}
}

// taken is the next frame the client sent, off the relay's socket.
@(private = "file")
taken :: proc(e: ^Ends, buf: []u8) -> []u8 {
	at, want := 0, 2
	for at < want {
		n, err := net.recv_tcp(e.sockets[1], buf[at:want])
		assert(err == nil && n > 0)
		at += n
		if at == 2 {
			want = 2 + int(buf[0]) << 8 + int(buf[1])
		}
	}
	return buf[:want]
}

@(private = "file")
server_reads :: proc(e: ^Ends) -> string {
	buf := make([]u8, 256, context.temp_allocator)
	return string(buf[:channel.read(&e.server, buf)])
}

@(test)
channel_carries_data_both_ways :: proc(t: ^testing.T) {
	e: Ends
	defer ends_close(&e)
	ends_open(&e)
	testing.expect_value(t, e.client_err, channel.Error.None)
	testing.expect_value(t, e.server_err, channel.Error.None)
	testing.expect(t, e.client.peer == channel.key_public(&e.server_key), "the client knows the server's key")
	testing.expect(t, e.server.peer == channel.key_public(&e.client_key), "the server knows the client's key")
	testing.expect(t, e.client.hash == e.server.hash && e.client.hash != {}, "both have the same hash")
	if e.client_err != nil || e.server_err != nil {
		return
	}
	// More than a frame holds, sent by both at once.
	N :: 200_000
	big := make([]u8, N)
	defer delete(big)
	crypto.rand_bytes(big)
	// Past the relay.
	e.client.socket, e.server.socket = pair_of_sockets()
	defer {
		net.close(e.client.socket)
		net.close(e.server.socket)
	}
	Way :: struct {
		from: ^channel.Channel,
		data: []u8,
	}
	for ch in ([][2]^channel.Channel{{&e.client, &e.server}, {&e.server, &e.client}}) {
		way := Way{ch[0], big}
		th := thread.create_and_start_with_poly_data(&way, proc(w: ^Way) {
			channel.write(w.from, w.data)
		})
		got := make([dynamic]u8)
		defer delete(got)
		chunk: [1000]u8
		for len(got) < N {
			n := channel.read(ch[1], chunk[:])
			if n == 0 {
				break
			}
			append(&got, ..chunk[:n])
		}
		thread.join(th)
		thread.destroy(th)
		testing.expect(t, mem.compare(got[:], big) == 0, "it all came")
	}
}

// Nothing the client says is on the wire in the clear, and a frame that was
// changed ends the connection.
@(test)
channel_refuses_a_changed_frame :: proc(t: ^testing.T) {
	SECRET :: "the redirect's code"
	for at in ([]int{0, 2, 10, -1}) {
		e: Ends
		defer ends_close(&e)
		ends_open(&e)
		if !testing.expect(t, e.client_err == nil && e.server_err == nil) {
			return
		}
		buf: [256]u8
		channel.write(&e.client, transmute([]u8)string(SECRET))
		frame := taken(&e, buf[:])
		testing.expect_value(t, len(frame), 2 + len(SECRET) + 16)
		for i in 0 ..< len(frame) - 4 {
			testing.expect(t, string(frame[i:i + 4]) != SECRET[:4])
		}
		if at == 0 {
			frame[1] -= 1 // a shorter length
		} else {
			frame[at if at > 0 else len(frame) - 1] ~= 1
		}
		net.send_tcp(e.sockets[2], frame)
		testing.expect_value(t, server_reads(&e), "")
	}
}

@(test)
channel_refuses_repeated_and_reordered_frames :: proc(t: ^testing.T) {
	Order :: struct {
		frames: []int,
		came:   string,
	}
	for o in ([]Order{{{0, 1, 2}, "abc"}, {{0, 0}, "a"}, {{1, 0}, ""}, {{0, 2}, "a"}}) {
		e: Ends
		defer ends_close(&e)
		ends_open(&e)
		if !testing.expect(t, e.client_err == nil && e.server_err == nil) {
			return
		}
		frames: [3][64]u8
		sizes: [3]int
		for text, i in ([3]string{"a", "b", "c"}) {
			channel.write(&e.client, transmute([]u8)text)
			sizes[i] = len(taken(&e, frames[i][:]))
		}
		for i in o.frames {
			net.send_tcp(e.sockets[2], frames[i][:sizes[i]])
		}
		net.shutdown(e.sockets[2], .Send)
		got: [8]u8
		n := 0
		for {
			m := channel.read(&e.server, got[n:])
			if m == 0 {
				break
			}
			n += m
		}
		testing.expect_value(t, string(got[:n]), o.came)
	}
}

// A handshake with any byte of it changed doesn't complete.
@(test)
channel_refuses_a_changed_handshake :: proc(t: ^testing.T) {
	prelude := len(channel.PRELUDE)
	for flip in ([]int{0, prelude - 2, prelude + 2, prelude + 33, prelude + 36, prelude + 99}) {
		e: Ends
		defer ends_close(&e)
		ends_open(&e, flip)
		testing.expectf(t, e.server_err != nil, "byte %d", flip)
	}
}

// A server with another key than the one pinned is told apart before the
// client sends its own.
@(test)
channel_refuses_another_key :: proc(t: ^testing.T) {
	e: Ends
	defer ends_close(&e)
	other := channel.key_generate()
	e.pin = channel.key_public(&other)
	ends_open(&e)
	testing.expect_value(t, e.client_err, channel.Error.Wrong_Key)
	testing.expect_value(t, e.server_err, channel.Error.Closed)
	testing.expect(t, e.server.peer == {}, "the server never learns who called")
}

// The code depends on all it's made of, both sides get the same, and a nonce
// other than the one committed to shows.
@(test)
pairing_codes :: proc(t: ^testing.T) {
	hash, other: [32]u8
	crypto.rand_bytes(hash[:])
	crypto.rand_bytes(other[:])
	client, server := channel.nonce_new(), channel.nonce_new()
	c := channel.commitment(&hash, &server)
	testing.expect(t, channel.committed(&hash, &server, &c))
	testing.expect(t, !channel.committed(&hash, &client, &c), "another nonce")
	testing.expect(t, !channel.committed(&other, &server, &c), "another handshake")
	code := channel.code(&hash, &client, &server)
	for d in code {
		testing.expect(t, d >= '0' && d <= '9')
	}
	testing.expect(t, code == channel.code(&hash, &client, &server))
	// All three being equal by chance is one in 10^18.
	testing.expect(t, code != channel.code(&other, &client, &server) || code != channel.code(&hash, &server, &server) || code != channel.code(&hash, &client, &client))

	key := channel.key_generate()
	back, ok := channel.key_from_hex(channel.key_hex(key, context.temp_allocator))
	testing.expect(t, ok && back == key)
	for bad in ([]string{"", "zz", "00", channel.key_hex(key, context.temp_allocator)[1:]}) {
		_, ok = channel.key_from_hex(bad)
		testing.expect(t, !ok, bad)
	}
	testing.expect_value(t, len(channel.key_id(key, context.temp_allocator)), channel.ID_LEN)
}
