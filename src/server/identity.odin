package server

// Who the server is and whom it lets in: its static key, and the clients
// it's paired with. Both are files in the state folder that only the user
// can read.

import "core:encoding/json"
import "core:log"
import "core:os"
import "core:strings"
import "core:time"

import "../channel"
import "../playback"
import "../tidal"

// key_load reads the server's private key at path, or makes one if there's
// no file. A file it can't read is an error, and never replaced: with
// another key, every paired client would take this for another server.
key_load :: proc(path: string) -> (key: channel.Key, ok: bool) {
	data, err := os.read_entire_file(path, context.temp_allocator)
	if err == nil {
		return channel.key_from_hex(strings.trim_space(string(data)))
	}
	if err != .Not_Exist {
		return {}, false
	}
	key = channel.key_generate()
	text := strings.concatenate({channel.key_hex(key, context.temp_allocator), "\n"}, context.temp_allocator)
	if tidal.write_private_file(path, transmute([]u8)text) != nil {
		channel.key_wipe(&key)
		return {}, false
	}
	return key, true
}

// MAX_PAIRED bounds the paired clients.
MAX_PAIRED :: 64

// Paired_Client is a client the server lets in.
Paired_Client :: struct {
	key:    channel.Key, // public
	name:   playback.Small, // what it called itself
	paired: i64, // when, unix seconds
}

Paired_Clients :: struct {
	path:  string, // "" keeps them in memory only
	list:  [MAX_PAIRED]Paired_Client,
	count: int,
}

@(private = "file")
Paired_File :: struct {
	clients: []Paired_Entry,
}

@(private = "file")
Paired_Entry :: struct {
	key:    string,
	name:   string,
	paired: i64,
}

// paired_load reads the file at path. A missing one has no clients. ok is
// false for one that isn't a list of them.
paired_load :: proc(path: string) -> (p: Paired_Clients, ok: bool) {
	p.path = path
	if path == "" {
		return p, true
	}
	data, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil {
		return p, err == .Not_Exist
	}
	f: Paired_File
	if json.unmarshal(data, &f, allocator = context.temp_allocator) != nil {
		return p, false
	}
	for c in f.clients {
		key := channel.key_from_hex(c.key) or_continue
		if p.count < MAX_PAIRED {
			p.list[p.count] = {key, playback.small(c.name), c.paired}
			p.count += 1
		}
	}
	return p, true
}

@(private = "file")
paired_save :: proc(p: ^Paired_Clients) -> bool {
	if p.path == "" {
		return true
	}
	f := Paired_File {
		clients = make([]Paired_Entry, p.count, context.temp_allocator),
	}
	for &c, i in p.list[:p.count] {
		f.clients[i] = {channel.key_hex(c.key, context.temp_allocator), playback.small_str(&c.name), c.paired}
	}
	data, err := json.marshal(f, {pretty = true}, context.temp_allocator)
	if err != nil {
		return false
	}
	if werr := tidal.write_private_file(p.path, data); werr != nil {
		log.errorf("server: couldn't save the paired clients: %s", tidal.error_summary(werr, context.temp_allocator))
		return false
	}
	return true
}

// paired_find is where key is in p, or -1.
paired_find :: proc(p: ^Paired_Clients, key: channel.Key) -> int {
	at := -1
	for c, i in p.list[:p.count] {
		if channel.key_equal(c.key, key) {
			at = i
		}
	}
	return at
}

// paired_find_id is where the client of that channel.key_id is, or -1.
paired_find_id :: proc(p: ^Paired_Clients, id: string) -> int {
	for c, i in p.list[:p.count] {
		if channel.key_id(c.key, context.temp_allocator) == id {
			return i
		}
	}
	return -1
}

// paired_add lets a client in, under a new name if it was already. p stays
// as it was if it can't be saved, or is full.
paired_add :: proc(p: ^Paired_Clients, key: channel.Key, name: playback.Small) -> bool {
	before := p^
	at := paired_find(p, key)
	if at < 0 {
		if p.count == MAX_PAIRED {
			return false
		}
		at = p.count
		p.count += 1
	}
	p.list[at] = {key, name, time.time_to_unix(time.now())}
	if !paired_save(p) {
		p^ = before
		return false
	}
	return true
}

// paired_remove takes client i out.
paired_remove :: proc(p: ^Paired_Clients, i: int) -> bool {
	before := p^
	copy(p.list[i:], p.list[i + 1:p.count])
	p.count -= 1
	p.list[p.count] = {}
	if !paired_save(p) {
		p^ = before
		return false
	}
	return true
}
