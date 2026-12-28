package server

// The control protocol: one JSON object per line, over TCP, both ways.
//
// A client's first line is a hello with the protocol it speaks:
//
//     {"cmd":"hello","protocol":1}
//
// Any other first line, or a protocol the server doesn't speak, gets an
// error and the connection is closed. A web page can make a browser send an
// HTTP request to a server on this machine, with commands as its body, and
// this keeps those out. Then come commands, each with a "cmd":
//
//     {"cmd":"play","index":0,"position":12.5,"paused":false,"items":[
//         {"id":1001,"title":"…","artist":"…","album":"…","cover":"…","seconds":215,"album_id":7,"track_num":1}, …]}
//     {"cmd":"pause"}  {"cmd":"resume"}  {"cmd":"toggle"}  {"cmd":"next"}  {"cmd":"previous"}  {"cmd":"stop"}
//     {"cmd":"seek","position":30}
//     {"cmd":"volume","value":0.8}
//     {"cmd":"shuffle","on":true}
//     {"cmd":"repeat","mode":"off" | "all" | "one"}
//
// play replaces the queue with items, the whole list as the client has it,
// and plays from index. index, position and paused may be left out for 0, 0
// and false, and so may any field of an item but its id. An id of 0 is an
// item that can't be played, and index can't name one. Positions and lengths
// are in seconds, up to 7 days. The server sends a hello as soon as a client
// connects,
//
//     {"type":"hello","protocol":1,"name":"Living room"}
//
// and a status once the client has said hello, and then whenever it changes.
// A client that's slow to read gets only the latest:
//
//     {"type":"status","state":"playing","advancing":true,"index":3,"count":120,
//      "position":81.204,"duration":215,"volume":0.8,"shuffle":false,"repeat":"off",
//      "track":{"id":1004,"title":"…","artist":"…","album":"…","cover":"…"},"message":""}
//
// state is "stopped", "playing", "paused" or "ended". position is where the
// track was when the status was sent. While advancing is true it moves on
// in real time, so a client works it out from when the status arrived
// instead of asking; no status goes out only because time passed. track is
// null when stopped. message says why the last track didn't play, or is "".
//
// A line that isn't a command, or has a field missing, of the wrong type or
// out of range, changes nothing, and the client that sent it gets an error
// saying what was wrong:
//
//     {"type":"error","message":"volume needs a value from 0 to 1."}
//
// Unknown fields are ignored, so later versions can add some.

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import vmem "core:mem/virtual"
import "core:strings"

import "../audio"
import "../playback"

PROTOCOL :: 1

HELLO_FIRST :: "The first line has to be a hello: {\"cmd\":\"hello\",\"protocol\":1}"

// MAX_ID is the highest whole number up to which a float, as JSON's numbers
// are read, holds every one.
MAX_ID :: 1 << 53

// parse_command reads one line from a client. problem says what's wrong with
// it, in fixed text, or is "". A Play's items go in an arena of their own,
// which the command carries.
parse_command :: proc(line: string) -> (cmd: Command, problem: string) {
	// Numbers come as floats: the parser cuts a whole number too big for an
	// i64 down to some other one.
	v, err := json.parse(line, .JSON, parse_integers = false, allocator = context.temp_allocator)
	obj, is_obj := v.(json.Object)
	if err != nil || !is_obj {
		return {}, "That line isn't a command. Each command is one JSON object on one line."
	}
	name, _ := text(obj, "cmd")
	switch name {
	case "hello":
		cmd.kind = .Hello
		if p, ok := whole(obj, "protocol", MAX_ID); !ok || p != PROTOCOL {
			return {}, "This server speaks protocol 1."
		}
	case "play":
		return parse_play(obj)
	case "pause":
		cmd.kind = .Pause
	case "resume":
		cmd.kind = .Resume
	case "toggle":
		cmd.kind = .Toggle
	case "next":
		cmd.kind = .Next
	case "previous":
		cmd.kind = .Previous
	case "stop":
		cmd.kind = .Stop
	case "seek":
		cmd.kind = .Seek
		ok: bool
		cmd.position, ok = number(obj, "position", playback.MAX_POSITION)
		if !ok || "position" not_in obj {
			return {}, "seek needs a position in seconds, up to 7 days."
		}
	case "volume":
		cmd.kind = .Volume
		value, ok := number(obj, "value", 1)
		if !ok || "value" not_in obj {
			return {}, "volume needs a value from 0 to 1."
		}
		cmd.volume = f32(value)
	case "shuffle":
		cmd.kind = .Shuffle
		ok: bool
		cmd.on, ok = flag(obj, "on")
		if !ok || "on" not_in obj {
			return {}, "shuffle needs on to be true or false."
		}
	case "repeat":
		cmd.kind = .Repeat
		mode, _ := text(obj, "mode")
		switch mode {
		case "off":
			cmd.repeat = .Off
		case "all":
			cmd.repeat = .All
		case "one":
			cmd.repeat = .One
		case:
			return {}, "repeat needs a mode: off, all or one."
		}
	case:
		return {}, "The server doesn't know that command."
	}
	return cmd, ""
}

@(private = "file")
parse_play :: proc(obj: json.Object) -> (cmd: Command, problem: string) {
	items, is_array := obj["items"].(json.Array)
	if !is_array || len(items) == 0 {
		return {}, "play needs a list of items with at least one in it."
	}
	cmd.kind = .Play
	index, index_ok := whole(obj, "index", i64(len(items) - 1))
	if !index_ok {
		return {}, "play's index has to be one of its items."
	}
	cmd.index = int(index)
	ok: bool
	if cmd.position, ok = number(obj, "position", playback.MAX_POSITION); !ok {
		return {}, "play's position has to be in seconds, up to 7 days."
	}
	if cmd.paused, ok = flag(obj, "paused"); !ok {
		return {}, "play's paused has to be true or false."
	}
	cmd.arena = arena_new()
	if cmd.arena == nil {
		return {}, "The server is out of memory."
	}
	a := vmem.arena_allocator(cmd.arena)
	cmd.items = make([]Item, len(items), a)
	for value, i in items {
		if problem = parse_item(value, &cmd.items[i], a); problem != "" {
			break
		}
	}
	if problem == "" && cmd.items[cmd.index].id == 0 {
		problem = "The item at play's index can't be played, since its id is 0."
	}
	if problem != "" {
		arena_free(cmd.arena)
		return {}, problem
	}
	return cmd, ""
}

@(private = "file")
parse_item :: proc(value: json.Value, it: ^Item, a: runtime.Allocator) -> (problem: string) {
	obj, is_obj := value.(json.Object)
	if !is_obj {
		return "Each of play's items has to be an object."
	}
	ok: bool
	if it.id, ok = whole(obj, "id", MAX_ID); !ok || "id" not_in obj {
		return "Each of play's items needs an id, a whole number from 0."
	}
	seconds, seconds_ok := whole(obj, "seconds", playback.MAX_POSITION)
	album_id, album_ok := whole(obj, "album_id", MAX_ID)
	track_num, num_ok := whole(obj, "track_num", i64(max(i32)))
	if !seconds_ok || !album_ok || !num_ok {
		return "An item's seconds, album_id and track_num have to be whole numbers from 0, and seconds up to 7 days."
	}
	it.seconds, it.album_id, it.track_num = int(seconds), album_id, int(track_num)
	fields := [?]struct {
		key: string,
		to:  ^string,
	}{{"title", &it.title}, {"artist", &it.artist}, {"album", &it.album}, {"cover", &it.cover}}
	for f in fields {
		s, text_ok := text(obj, f.key)
		if !text_ok {
			return "An item's title, artist, album and cover have to be text."
		}
		f.to^ = strings.clone(s, a)
	}
	return ""
}

// text, number, whole and flag read a field. One that's missing is "", 0 or
// false. ok is false for one of the wrong type or outside 0 to most.

@(private = "file")
text :: proc(obj: json.Object, key: string) -> (s: string, ok: bool) {
	v := obj[key] or_else json.String("")
	return v.(json.String)
}

@(private = "file")
number :: proc(obj: json.Object, key: string, most: f64) -> (n: f64, ok: bool) {
	v := obj[key] or_else json.Float(0)
	n = v.(json.Float) or_return
	// NaN is neither.
	if n >= 0 && n <= most {
		return n, true
	}
	return 0, false
}

@(private = "file")
whole :: proc(obj: json.Object, key: string, most: i64) -> (n: i64, ok: bool) {
	f := number(obj, key, f64(most)) or_return
	n = i64(f)
	return n, f64(n) == f
}

@(private = "file")
flag :: proc(obj: json.Object, key: string) -> (b: bool, ok: bool) {
	v := obj[key] or_else json.Boolean(false)
	return v.(json.Boolean)
}

hello_line :: proc(srv: ^Server, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	fmt.sbprintf(&b, `{{"type":"hello","protocol":%d,"name":`, PROTOCOL)
	write_json_string(&b, srv.opts.name)
	strings.write_string(&b, "}\n")
	return strings.to_string(b)
}

error_line :: proc(message: string, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	strings.write_string(&b, `{"type":"error","message":`)
	write_json_string(&b, message)
	strings.write_string(&b, "}\n")
	return strings.to_string(b)
}

// state_name is the status's state.
state_name :: proc(e: ^playback.Engine) -> string {
	switch {
	case e.index < 0:
		return "stopped"
	case playback.ended(e):
		return "ended"
	case e.paused:
		return "paused"
	}
	return "playing"
}

// advancing says whether the position moves on by itself: the track's
// audio is playing. While its stream resolves the player plays silence in
// its place, which holds the position.
advancing :: proc(e: ^playback.Engine) -> bool {
	return playback.playing(e) && e.cur.resolved && e.status.serial == e.cur.serial && e.status.state == .Playing
}

// status_key changes whenever the status would say something new, apart
// from a position that moved on in real time.
status_key :: proc(srv: ^Server) -> u64 {
	e := &srv.engine
	message := playback.small_str(&e.message)
	values := []u64 {
		e.cur.serial,
		u64(e.index),
		u64(len(srv.items)),
		u64(e.queue_gen),
		u64(e.paused),
		u64(playback.ended(e)),
		u64(advancing(e)),
		u64(e.cur.resolved),
		u64(e.seek_id),
		u64(e.status.seek_id),
		u64(playback.duration(e) * 10),
		u64(transmute(u32)srv.volume),
		u64(e.shuffle),
		u64(e.repeat),
		u64(len(message)),
	}
	key: u64 = 14695981039346656037
	for v in values {
		key = (key ~ v) * 1099511628211
	}
	for c in transmute([]u8)message {
		key = (key ~ u64(c)) * 1099511628211
	}
	return key
}

status_line :: proc(srv: ^Server, allocator := context.allocator) -> string {
	e := &srv.engine
	b := strings.builder_make(allocator)
	repeat := [audio.Repeat]string {
		.Off = "off",
		.All = "all",
		.One = "one",
	}
	fmt.sbprintf(&b, `{{"type":"status","state":"%s","advancing":%v,"index":%d,"count":%d,"position":%.3f,"duration":%.3f,"volume":%.3f,"shuffle":%v,"repeat":"%s","track":`, state_name(e), advancing(e), e.index, len(srv.items), playback.position(e), playback.duration(e), srv.volume, e.shuffle, repeat[e.repeat])
	if e.index >= 0 && e.index < len(srv.items) {
		it := &srv.items[e.index]
		fmt.sbprintf(&b, `{{"id":%d,"title":`, it.id)
		write_json_string(&b, it.title)
		strings.write_string(&b, `,"artist":`)
		write_json_string(&b, it.artist)
		strings.write_string(&b, `,"album":`)
		write_json_string(&b, it.album)
		strings.write_string(&b, `,"cover":`)
		write_json_string(&b, it.cover)
		strings.write_byte(&b, '}')
	} else {
		strings.write_string(&b, "null")
	}
	strings.write_string(&b, `,"message":`)
	write_json_string(&b, playback.small_str(&e.message))
	strings.write_string(&b, "}\n")
	return strings.to_string(b)
}

write_json_string :: proc(b: ^strings.Builder, s: string) {
	strings.write_byte(b, '"')
	for c in transmute([]u8)s {
		switch c {
		case '"':
			strings.write_string(b, `\"`)
		case '\\':
			strings.write_string(b, `\\`)
		case '\n':
			strings.write_string(b, `\n`)
		case '\r':
			strings.write_string(b, `\r`)
		case '\t':
			strings.write_string(b, `\t`)
		case 0 ..< 0x20, 0x7f:
			fmt.sbprintf(b, `\u%04x`, c)
		case:
			strings.write_byte(b, c)
		}
	}
	strings.write_byte(b, '"')
}
