// Package channel is the encrypted connection between TIDALfast and a
// tidalfast-server: a Noise XX handshake over TCP, and then the protocol's
// lines in Noise transport frames. core:crypto/noise does the handshake and
// the frames' ciphers. tests/channel_test.odin checks it against the
// published test vectors for PROTOCOL_NAME.
//
// On the wire, the client sends PRELUDE and the server answers with its own.
// Then come frames, each a length of two bytes, high byte first, and a Noise
// message of that length: three for the handshake, and after it any number
// both ways. PRELUDE is also the handshake's prologue. No web page can make a
// browser send it first.
//
// Each side has a static key pair, which is its identity. XX sends both, the
// client's only once the server has proved it has the key the client pinned.
// Whether to trust a key that isn't pinned is for the caller, with pairing
// (pairing.odin).
package channel

import "base:runtime"
import "core:crypto"
import "core:crypto/ecdh"
import "core:crypto/hash"
import "core:crypto/noise"
import "core:encoding/endian"
import "core:encoding/hex"
import "core:net"
import "core:strings"

PROTOCOL_NAME :: "Noise_XX_25519_ChaChaPoly_BLAKE2s"

// PRELUDE names the control protocol's version, which src/server checks
// against its own.
PRELUDE_START :: "TIDALfast "
PRELUDE :: PRELUDE_START + "2\n"

// Key is an X25519 key, private or public.
Key :: distinct [32]u8

// MAX_FRAME is the longest Noise message, and MAX_PLAIN what fits in one.
@(private)
MAX_FRAME :: noise.MAX_PACKET_SIZE
@(private)
MAX_PLAIN :: MAX_FRAME - noise.TAG_SIZE
// MAX_HANDSHAKE bounds a handshake message. Ours have no payload.
@(private)
MAX_HANDSHAKE :: 128

key_generate :: proc() -> (private: Key) {
	crypto.rand_bytes(private[:])
	return
}

key_public :: proc(private: ^Key) -> (public: Key) {
	k: ecdh.Private_Key
	defer ecdh.private_key_clear(&k)
	if ecdh.private_key_set_bytes(&k, .X25519, private[:]) {
		ecdh.private_key_public_bytes(&k, public[:])
	}
	return
}

key_equal :: proc(a, b: Key) -> bool {
	a, b := a, b
	return crypto.compare_constant_time(a[:], b[:]) == 1
}

key_wipe :: proc(k: ^Key) {
	crypto.zero_explicit(k, size_of(Key))
}

key_hex :: proc(k: Key, allocator := context.allocator) -> string {
	k := k
	return string(hex.encode(k[:], allocator) or_else nil)
}

key_from_hex :: proc(s: string) -> (k: Key, ok: bool) {
	bytes, err := hex.decode(transmute([]u8)s, context.temp_allocator)
	defer crypto.zero_explicit(raw_data(bytes), len(bytes))
	if err != nil || len(bytes) != len(k) {
		return {}, false
	}
	copy(k[:], bytes)
	return k, true
}

ID_LEN :: 16

// key_id is a short name for a public key, 16 hex digits. A server announces
// its own, so clients know it under a new name or address. It proves nothing:
// only the handshake does.
key_id :: proc(public: Key, allocator := context.allocator) -> string {
	public := public
	digest: [32]u8
	digest_of(&digest, "TIDALfast id", public[:])
	return string(hex.encode(digest[:ID_LEN / 2], allocator) or_else nil)
}

@(private)
digest_of :: proc(out: ^[32]u8, label: string, parts: ..[]u8) {
	ctx: hash.Context
	hash.init(&ctx, .BLAKE2S)
	hash.update(&ctx, transmute([]u8)label)
	for p in parts {
		hash.update(&ctx, p)
	}
	hash.final(&ctx, out[:])
}

// Channel is a connection after its handshake. One thread may read while
// another writes, since each way has a cipher of its own.
Channel :: struct {
	socket: net.TCP_Socket,
	peer:   Key, // the other side's static public key
	hash:   [32]u8, // the handshake's, the same on both sides only without anyone in between
	states: noise.Cipher_States,
	// The reader's: a frame, decrypted in place, with what read hasn't
	// returned yet in plain.
	frame:  []u8, // heap
	plain:  []u8,
	// The writer's.
	out:    []u8, // heap
}

Error :: enum u8 {
	None,
	Closed, // the connection ended, or took too long
	Plain, // the other side sent something that isn't PRELUDE, see connect
	Other_Version, // of the prelude
	Wrong_Key, // the server isn't the one pinned
	Failed, // the handshake doesn't add up
}

// connect makes the client's side of the handshake on socket. With pin set,
// a server with another key gets nothing that says who the client is. On
// .Plain, said is the line that came in place of a prelude, in the temporary
// allocator.
connect :: proc(ch: ^Channel, socket: net.TCP_Socket, private: ^Key, pin: Maybe(Key)) -> (err: Error, said: string) {
	hs: noise.Handshake_State
	defer noise.handshake_reset(&hs)
	if !handshake_begin(&hs, true, private) {
		return .Failed, ""
	}
	first: [len(PRELUDE) + 2 + MAX_HANDSHAKE]u8
	copy(first[:], PRELUDE)
	n, ok := frame_write_step(&hs, first[len(PRELUDE):])
	if !ok {
		return .Failed, ""
	}
	if !send_all(socket, first[:len(PRELUDE) + n]) {
		return .Closed, ""
	}
	said, err = prelude_read(socket, whole_line = true)
	if err != nil {
		return err, said
	}
	if err = frame_read_step(socket, &hs); err != nil {
		return err, ""
	}
	theirs := peer_key(&hs)
	if want, pinned := pin.?; pinned && !key_equal(want, theirs) {
		return .Wrong_Key, ""
	}
	last: [2 + MAX_HANDSHAKE]u8
	n, ok = frame_write_step(&hs, last[:])
	if !ok {
		return .Failed, ""
	}
	if !send_all(socket, last[:n]) {
		return .Closed, ""
	}
	return handshake_end(ch, &hs, socket), ""
}

// greeting reads how a client starts. .None is PRELUDE. With .Plain, said is
// what was read of something else, for the caller to go on from. It's in the
// temporary allocator.
greeting :: proc(socket: net.TCP_Socket) -> (said: string, err: Error) {
	return prelude_read(socket, whole_line = false)
}

// accept makes the server's side of the handshake, after greeting.
accept :: proc(ch: ^Channel, socket: net.TCP_Socket, private: ^Key) -> Error {
	hs: noise.Handshake_State
	defer noise.handshake_reset(&hs)
	if !handshake_begin(&hs, false, private) {
		return .Failed
	}
	frame_read_step(socket, &hs) or_return
	reply: [len(PRELUDE) + 2 + MAX_HANDSHAKE]u8
	copy(reply[:], PRELUDE)
	n, ok := frame_write_step(&hs, reply[len(PRELUDE):])
	if !ok {
		return .Failed
	}
	if !send_all(socket, reply[:len(PRELUDE) + n]) {
		return .Closed
	}
	frame_read_step(socket, &hs) or_return
	return handshake_end(ch, &hs, socket)
}

// destroy wipes and frees what ch has. The socket stays open. Nobody may be
// reading or writing.
destroy :: proc(ch: ^Channel) {
	noise.cipherstates_reset(&ch.states)
	heap := runtime.heap_allocator()
	for b in ([][]u8{ch.frame, ch.out}) {
		crypto.zero_explicit(raw_data(b), len(b))
		delete(b, heap)
	}
	crypto.zero_explicit(ch, size_of(Channel))
}

// read returns at least a byte of what the other side wrote, or 0 once the
// connection has ended or a frame isn't the next one the other side sent:
// changed, repeated, left out or out of order.
read :: proc(ch: ^Channel, buf: []u8) -> int {
	for len(ch.plain) == 0 {
		head := ch.frame[:2]
		if !receive_all(ch.socket, head) {
			return 0
		}
		n := int(endian.unchecked_get_u16be(head))
		if n < noise.TAG_SIZE || !receive_all(ch.socket, ch.frame[:n]) {
			return 0
		}
		plain, status := noise.open_message(&ch.states, nil, ch.frame[:n], ch.frame[:n - noise.TAG_SIZE])
		if status != .Ok {
			return 0
		}
		ch.plain = plain
	}
	n := copy(buf, ch.plain)
	ch.plain = ch.plain[n:]
	return n
}

// write sends data, in as many frames as it takes.
write :: proc(ch: ^Channel, data: []u8) -> bool {
	data := data
	for len(data) > 0 {
		part := data[:min(len(data), MAX_PLAIN)]
		data = data[len(part):]
		n := len(part) + noise.TAG_SIZE
		endian.unchecked_put_u16be(ch.out, u16(n))
		if _, status := noise.seal_message(&ch.states, nil, part, ch.out[2:2 + n]); status != .Ok {
			return false
		}
		if !send_all(ch.socket, ch.out[:2 + n]) {
			return false
		}
	}
	return true
}

@(private)
handshake_begin :: proc(hs: ^noise.Handshake_State, initiator: bool, private: ^Key) -> bool {
	s: ecdh.Private_Key
	defer ecdh.private_key_clear(&s)
	if !ecdh.private_key_set_bytes(&s, .X25519, private[:]) {
		return false
	}
	prologue := PRELUDE
	return noise.handshake_init(hs, initiator, transmute([]u8)prologue, &s, nil, PROTOCOL_NAME) == .Ok
}

@(private)
handshake_end :: proc(ch: ^Channel, hs: ^noise.Handshake_State, socket: net.TCP_Socket) -> Error {
	h, status := noise.handshake_hash(hs)
	if status != .Ok {
		return .Failed
	}
	copy(ch.hash[:], h)
	ch.peer = peer_key(hs)
	if noise.handshake_split(hs, &ch.states) != .Ok {
		return .Failed
	}
	ch.socket = socket
	ch.frame = make([]u8, MAX_FRAME, runtime.heap_allocator())
	ch.out = make([]u8, 2 + MAX_FRAME, runtime.heap_allocator())
	return .None
}

// peer_key is the other side's static key, once a message has brought it.
// noise.handshake_peer_identity only gives it after the whole handshake.
@(private)
peer_key :: proc(hs: ^noise.Handshake_State) -> (k: Key) {
	ecdh.public_key_bytes(&hs.rs, k[:])
	return
}

// frame_write_step puts the handshake's next message in out as a frame.
@(private)
frame_write_step :: proc(hs: ^noise.Handshake_State, out: []u8) -> (n: int, ok: bool) {
	msg, status := noise.handshake_write_message(hs, nil, out[2:])
	if status != .Handshake_Pending && status != .Handshake_Complete {
		return 0, false
	}
	endian.unchecked_put_u16be(out, u16(len(msg)))
	return 2 + len(msg), true
}

@(private)
frame_read_step :: proc(socket: net.TCP_Socket, hs: ^noise.Handshake_State) -> Error {
	buf, payload: [MAX_HANDSHAKE]u8
	if !receive_all(socket, buf[:2]) {
		return .Closed
	}
	n := int(endian.unchecked_get_u16be(buf[:2]))
	if n > MAX_HANDSHAKE {
		return .Failed
	}
	if !receive_all(socket, buf[:n]) {
		return .Closed
	}
	_, status := noise.handshake_read_message(hs, buf[:n], payload[:])
	return .None if status == .Handshake_Pending || status == .Handshake_Complete else .Failed
}

// prelude_read reads a byte at a time, so nothing after the prelude is lost.
// Something else than one is .Plain, with what was read of it, or its whole
// first line.
@(private)
prelude_read :: proc(socket: net.TCP_Socket, whole_line: bool) -> (said: string, err: Error) {
	MAX_SAID :: 4 << 10
	b := strings.builder_make(context.temp_allocator)
	for strings.builder_len(b) < MAX_SAID {
		c: [1]u8
		if !receive_all(socket, c[:]) {
			return strings.to_string(b), .Closed if strings.builder_len(b) == 0 || is_prelude(strings.to_string(b)) else .Plain
		}
		strings.write_byte(&b, c[0])
		s := strings.to_string(b)
		if is_prelude(s) {
			if c[0] == '\n' {
				return "", .None if s == PRELUDE else .Other_Version
			}
		} else if !whole_line || c[0] == '\n' {
			return s, .Plain
		}
	}
	return strings.to_string(b), .Plain
}

// is_prelude says whether s may be the start of a prelude, of any version.
@(private)
is_prelude :: proc(s: string) -> bool {
	start := PRELUDE_START
	n := min(len(s), len(start))
	if s[:n] != start[:n] {
		return false
	}
	version := strings.trim_suffix(s[n:], "\n")
	return len(version) <= 8 && strings.trim_left(version, "0123456789") == ""
}

@(private)
receive_all :: proc(socket: net.TCP_Socket, buf: []u8) -> bool {
	for at := 0; at < len(buf); {
		n, err := net.recv_tcp(socket, buf[at:])
		if err != nil || n == 0 {
			return false
		}
		at += n
	}
	return true
}

@(private)
send_all :: proc(socket: net.TCP_Socket, data: []u8) -> bool {
	_, err := net.send_tcp(socket, data)
	return err == nil
}
