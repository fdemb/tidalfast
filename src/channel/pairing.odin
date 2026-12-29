package channel

// The code two people compare, or one person on two screens, when a client
// and a server meet for the first time. Each side then knows the other has
// the key the handshake gave, and pins it.
//
// The handshake's hash alone isn't enough for a code of six digits. Someone
// in between has a handshake with each side, and can try different last
// messages to the server until both codes match, a million hashes or so. So
// the code also takes a random number from each side, and the server commits
// to its own before it sees the client's:
//
//     server: commitment(hash, server_nonce)
//     client: client_nonce
//     server: server_nonce, which the client checks against the commitment
//     both:   code(hash, client_nonce, server_nonce)
//
// Whoever is in between has to settle its number on one side before it
// learns the other side's, so it gets one guess in a million per pairing.

import "core:crypto"
import "core:encoding/endian"
import "core:encoding/hex"
import "core:fmt"

Nonce :: distinct [32]u8

CODE_LEN :: 6
Code :: [CODE_LEN]u8 // digits

nonce_new :: proc() -> (n: Nonce) {
	crypto.rand_bytes(n[:])
	return
}

commitment :: proc(hash: ^[32]u8, server: ^Nonce) -> (c: Nonce) {
	digest_of((^[32]u8)(&c), "TIDALfast pairing commitment", hash[:], server[:])
	return
}

committed :: proc(hash: ^[32]u8, server: ^Nonce, c: ^Nonce) -> bool {
	want := commitment(hash, server)
	return crypto.compare_constant_time(want[:], c[:]) == 1
}

code :: proc(hash: ^[32]u8, client, server: ^Nonce) -> (out: Code) {
	digest: [32]u8
	digest_of(&digest, "TIDALfast pairing code", hash[:], client[:], server[:])
	n := endian.unchecked_get_u64be(digest[:]) % 1_000_000
	fmt.bprintf(out[:], "%06d", n)
	return
}

nonce_hex :: proc(n: ^Nonce, allocator := context.allocator) -> string {
	return string(hex.encode(n[:], allocator) or_else nil)
}

nonce_from_hex :: proc(s: string) -> (n: Nonce, ok: bool) {
	k := key_from_hex(s) or_return
	return Nonce(k), true
}
