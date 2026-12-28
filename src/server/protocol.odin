package server

// The control protocol: one JSON object per line, over TCP, both ways.
//
// A client sends commands, each with a "cmd":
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
// and plays from index. The server answers a connection with a hello,
//
//     {"type":"hello","protocol":1,"name":"Living room"}
//
// and then sends a status to that client, and to every client whenever it
// changes:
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
// A line the server can't read changes nothing, and the client that sent
// it gets an error:
//
//     {"type":"error","message":"That line isn't a command the server knows. …"}
//
// Unknown fields are ignored, so later versions can add some.

import "core:encoding/json"
import "core:fmt"
import "core:math"
import vmem "core:mem/virtual"
import "core:strings"

import "../audio"
import "../playback"

PROTOCOL :: 1

// parse_command reads one line from a client. A Play's items go in an arena
// of their own, which the command carries.
parse_command :: proc(line: string) -> (cmd: Command, ok: bool) {
	v, err := json.parse(line, .JSON, parse_integers = true, allocator = context.temp_allocator)
	obj, is_obj := v.(json.Object)
	if err != nil || !is_obj {
		return {}, false
	}
	switch str(obj, "cmd") {
	case "play":
		items, is_array := obj["items"].(json.Array)
		if !is_array {
			return {}, false
		}
		cmd.kind = .Play
		cmd.index = int(num(obj, "index"))
		cmd.position = num(obj, "position")
		cmd.paused = flag(obj, "paused")
		cmd.arena = arena_new()
		if cmd.arena == nil {
			return {}, false
		}
		a := vmem.arena_allocator(cmd.arena)
		cmd.items = make([]Item, len(items), a)
		for value, i in items {
			it, _ := value.(json.Object)
			cmd.items[i] = {
				id        = i64(num(it, "id")),
				title     = strings.clone(str(it, "title"), a),
				artist    = strings.clone(str(it, "artist"), a),
				album     = strings.clone(str(it, "album"), a),
				cover     = strings.clone(str(it, "cover"), a),
				seconds   = int(num(it, "seconds")),
				album_id  = i64(num(it, "album_id")),
				track_num = int(num(it, "track_num")),
			}
		}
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
		cmd.position = num(obj, "position")
	case "volume":
		cmd.kind = .Volume
		cmd.volume = f32(num(obj, "value"))
	case "shuffle":
		cmd.kind = .Shuffle
		cmd.on = flag(obj, "on")
	case "repeat":
		cmd.kind = .Repeat
		switch str(obj, "mode") {
		case "off":
			cmd.repeat = .Off
		case "all":
			cmd.repeat = .All
		case "one":
			cmd.repeat = .One
		case:
			return {}, false
		}
	case:
		return {}, false
	}
	return cmd, true
}

@(private = "file")
str :: proc(obj: json.Object, key: string) -> string {
	s, _ := obj[key].(json.String)
	return s
}

// num is a number field, 0 when missing or not a finite number.
@(private = "file")
num :: proc(obj: json.Object, key: string) -> f64 {
	#partial switch n in obj[key] {
	case json.Integer:
		return f64(n)
	case json.Float:
		return n if !math.is_nan(n) && !math.is_inf(n) else 0
	}
	return 0
}

@(private = "file")
flag :: proc(obj: json.Object, key: string) -> bool {
	b, _ := obj[key].(json.Boolean)
	return b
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
