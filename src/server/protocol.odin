package server

// The control protocol: one JSON object per line, over TCP, both ways.
//
// Protocol 2 is encrypted. A client starts with a Noise handshake
// (src/channel), and the lines then go in its frames. Each side learns the
// other's static key from it, and the client hangs up if the server's isn't
// the one it pinned when they paired. The server says hello:
//
//     {"type":"hello","protocol":2,"name":"Living room","id":"5f0c…","paired":true}
//
// id is made from the server's key (channel.key_id), so it stays the same
// when the server restarts or gets another address or name, and mDNS gives
// the same one. If paired is false the client can only pair, as below. If
// it's true the client answers with a hello of its own, and then sends
// commands:
//
//     {"cmd":"hello","protocol":2}
//
// Protocol 1 is the same lines without encryption, for scripts on the
// server's own machine. Only a loopback address can speak it, and only for
// playback. There the client's hello comes first, with "protocol":1, and the
// server's hello has no paired. Another machine that tries gets a hello
// with protocol 2 and an error, and is hung up on. A web page can make a
// browser send an HTTP request to a server on its machine, with commands as
// its body, and having to say hello first keeps those out.
//
// A client that isn't let in or hasn't said hello after 10 s, or sends a line
// past 4 KB before that, gets an error and the connection is closed. The
// server takes 32 connections and answers any more with an error, unencrypted.
//
// Pairing, over Noise, with what pairing.odin says about when:
//
//     client  {"cmd":"pair","name":"Filip's laptop"}
//     server  {"type":"pair","step":"wait"}
//     server  {"type":"pair","step":"commitment","value":"…"}
//     client  {"cmd":"pair_nonce","value":"…"}
//     server  {"type":"pair","step":"nonce","value":"…"}
//     client  {"cmd":"pair_confirm"}
//     server  {"type":"paired"}
//
// The values are 64 hex digits, and both sides make the code from them
// (channel/pairing.odin). The client sends pair_confirm when its user has
// said the codes match. paired comes once the server's side has too, and the
// client pins the server's key then and says hello. Any other end is an error
// and a closed connection. A client that's paired already can pair again, for
// when it has forgotten the server. pings come while it waits.
//
// A paired client can also give the server a TIDAL login of its own, see
// login.odin:
//
//     {"cmd":"login_begin"}   gets {"type":"login_url","url":"https://login.tidal.com/authorize?…"}
//     {"cmd":"login_finish","redirect":"https://tidal.com/android/login/auth?code=…"}
//     {"cmd":"logout"}
//
// and is told which login there is after its hello and whenever that changes.
// state is "none", "checking", "in" or "fake", name whose it is, and message
// why there's none:
//
//     {"type":"login","state":"in","name":"Filip","message":""}
//
// `tidalfast-server` itself connects with the server's own key, and is the
// owner. It needs no hello, gets no statuses, and can also send
//
//     {"cmd":"pair_open"}     opens the pairing window until it hangs up. For each code there's
//                             {"type":"pairing","code":"123456","address":"…","name":"…"}
//     {"cmd":"pair_answer","ok":true}   and then {"type":"pair_done","ok":true,"message":"","name":"…"}
//     {"cmd":"clients"}       gets {"type":"clients","clients":[{"client":"…","paired":1790000000,"connected":true,"name":"…"}]}
//     {"cmd":"forget","client":"…"}
//
// Commands each have a "cmd":
//
//     {"cmd":"play","index":0,"position":12.5,"paused":false,"items":[
//         {"id":1001,"title":"…","artist":"…","album":"…","cover":"…","seconds":215,"album_id":7,"track_num":1,
//          "artists":[{"id":31,"name":"…"}]}, …]}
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
// are in seconds, up to 7 days. A queue holds up to 100,000 items. artist is
// the line to show, and artists, up to 32, are the ones it names, for a
// client to link to.
//
// With shuffle on the server shuffles the items after the current one. A
// client moving a queue that's already shuffled can add "order", every index
// of items once, in play order. With shuffle off it's ignored.
//
// These use the queue the server has:
//
//     {"cmd":"queue","from":0,"count":500}
//     {"cmd":"play_index","generation":7,"index":3}
//     {"cmd":"insert","generation":7,"at":4,"items":[…]}
//     {"cmd":"insert","generation":7,"next":true,"items":[…]}
//     {"cmd":"remove","generation":7,"indexes":[3,9]}
//
// generation is the queue's, from the last status, ok or queue page. It goes
// up whenever the items or their play order change, so a command made for a
// queue that has changed since gets an error with "stale":true and does
// nothing. A track ending doesn't change it, nor does stop or a restart of
// the server make an old one good again. An index counts in list order, the
// order play sent the items in.
//
// play_index plays an item from its start, and leaves the play order as it
// is. insert puts its items at index at, or at the end if that's left out.
// With shuffle on they play at random places among the items still to come.
// With next they go right after the current item and play next, shuffle or
// not. Items put after the last one of a queue that has ended play at once.
// remove takes out the items at indexes, all counted before any goes. If the
// current one is among them, the one after it takes over, paused if the
// queue was. With nothing after it, the queue goes back to its first track,
// paused. A queue left with nothing to play is cleared, as by stop.
//
// queue gets a page of the queue in play order:
//
//     {"type":"queue","generation":7,"count":120,"from":0,"items":[
//         {"index":37,"id":1038,"title":"…","artist":"…","album":"…","cover":"…","seconds":215,"album_id":7,"track_num":1,
//          "artists":[{"id":31,"name":"…"}]}, …]}
//
// from is a place in the play order, 0 by default. The current item's is the
// status's place, so a client can ask for only what's next. count is at most
// 500, the default, and a page also ends early once it's past 128 KB, so the
// next one starts at from plus the items that came. Every page has at least
// one item until from is past the end. Pages that add up to count, all with
// one generation, are the whole queue: index gives the list order. Ask for a
// page once the one before has come. A client that leaves more than 256 KB
// of answers unread is closed.
//
// Any command can have an "id", a whole number from 0 to 2^53. It gets one
// answer with the same id: an error, the page for queue, the pong for ping,
// and for any other
//
//     {"type":"ok","id":12,"generation":8}
//
// with the queue's generation after it. A status always follows the ok, even
// when the command changed nothing, so a client that shows a command's
// result at once can ignore the statuses that come before the ok. Without an
// id only an error, a page or a pong is sent.
//
// The server sends a status once the client has said hello, and then
// whenever it changes. A client that's slow to read gets only the latest:
//
//     {"type":"status","state":"playing","advancing":true,"waiting":"","generation":7,"index":37,"place":0,"count":120,
//      "position":81.204,"duration":215,"volume":0.8,"shuffle":true,"repeat":"off",
//      "track":{"id":1038,"title":"…","artist":"…","album":"…","cover":"…","seconds":215,"album_id":7,"track_num":1,
//               "artists":[{"id":31,"name":"…"}]},"message":""}
//
// state is "stopped", "playing", "paused" or "ended". position is where the
// track was when the status was sent. While advancing is true it moves on
// in real time, so a client works it out from when the status arrived
// instead of asking; no status goes out only because time passed. When a
// track is playing and doesn't advance, waiting says why, in one of the
// texts below, and otherwise it's "". Every track starts with a short wait,
// so a client should show the text only once it has stood for a second or
// so. After the audio has run dry, advancing stays false until it has played
// for a second without a gap. index is the current item's in list order and
// place its place in the play order, both -1 when stopped. track is null
// when stopped. message says why the last track didn't play, or is "".
//
// Every 30 s the server sends each client
//
//     {"type":"ping"}
//
// and the client answers {"cmd":"pong"}. The server closes one it has heard
// nothing at all from for 75 s, and a client can take a server silent for
// as long to be gone. A client that can't wait, such as one on a laptop that
// just woke, sends {"cmd":"ping"} and gets {"type":"pong"}.
//
// A line that isn't a command, or has a field missing, of the wrong type or
// out of range, changes nothing, and the client that sent it gets an error
// saying what was wrong:
//
//     {"type":"error","id":12,"message":"volume needs a value from 0 to 1."}
//     {"type":"error","id":13,"stale":true,"message":"The queue has changed since that generation."}
//
// Unknown fields are ignored, so later versions can add some.

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import vmem "core:mem/virtual"
import "core:slice"
import "core:strings"
import "core:sync"

import "../audio"
import "../channel"
import "../discovery"
import "../playback"
import "../tidal"

PROTOCOL :: 2
#assert(PROTOCOL == discovery.PROTOCOL)
#assert(channel.PRELUDE == "TIDALfast 2\n")
// PROTOCOL_PLAIN is the version without encryption, for programs on the
// server's own machine.
PROTOCOL_PLAIN :: 1

HELLO_FIRST :: "The first line has to be a hello: {\"cmd\":\"hello\",\"protocol\":1}"
HELLO_NEEDED :: "The client has to say hello first: {\"cmd\":\"hello\",\"protocol\":2}"
PLAIN_REFUSED :: "From another machine this server only speaks protocol 2, which is encrypted. Update TIDALfast."
PLAIN_LIMITED :: "That command needs the encrypted protocol."
OWNER_ONLY :: "Only tidalfast-server on the server's own machine can do that."
HELLO_LATE :: "The hello took too long."
TOO_MANY_CLIENTS :: "The server has too many connections."
STALE :: "The queue has changed since that generation."
QUEUE_FULL :: "The queue holds up to 100000 items."
NO_MEMORY :: "The server is out of memory."
#assert(MAX_ITEMS == 100_000)

PING_LINE :: `{"type":"ping"}` + "\n"

// A queue page ends at whichever comes first. PAGE_BYTES is less than
// MAX_UNSENT, so asking for a page never closes a client that reads.
PAGE_ITEMS :: 500
PAGE_BYTES :: 128 << 10

// The status's waiting texts.
WAITING_STREAM :: "Asking TIDAL for the track."
WAITING_AUDIO :: "Waiting for the track's audio."
WAITING_NETWORK :: "TIDAL can't be reached. Trying again."
WAITING_LIMIT :: "TIDAL asked the server to slow down. Trying again later."
WAITING_LOGIN :: "The TIDAL login couldn't be renewed. Trying again."
WAITING_FAULT :: "TIDAL has a fault. Trying again."

WAITING_SIGNED_OUT :: "The server isn't logged in to TIDAL."
WAITING_CHECKING :: "The server is logging in to TIDAL."

// The login's messages.
LOGIN_LOST :: "TIDAL ended the login. Log in again."
LOGIN_FAILED :: "TIDAL couldn't complete the login."
LOGIN_ADDRESS :: "That isn't the address of TIDAL's \"Oops\" page. Copy the whole address and try again."
LOGIN_REFUSED :: "TIDAL didn't accept that address. Log in again for a new one."
LOGIN_NETWORK :: "The server couldn't reach TIDAL."
LOGIN_LIMIT :: "TIDAL asked the server to slow down. Try again later."
LOGIN_KEPT :: "The server couldn't remove the file with its login."
LOGIN_THERE :: "The server has a login. Log it out first."
LOGIN_NOT_TAKEN :: "This server doesn't take a login."

// held_text is the waiting text for a request that failed with e and will be
// tried again.
@(private)
held_text :: proc(e: ^tidal.Api_Error) -> string {
	#partial switch e.kind {
	case .Too_Many_Requests, .Backing_Off, .Abuse_Detected:
		return WAITING_LIMIT
	case .Refresh_Failed:
		return WAITING_LOGIN
	case .Http:
		return WAITING_FAULT
	}
	return WAITING_NETWORK
}

// MAX_ARTISTS bounds an item's artists.
MAX_ARTISTS :: 32

// MAX_ID is the highest whole number up to which a float, as JSON's numbers
// are read, holds every one.
MAX_ID :: 1 << 53

// parse_command reads one line from a client. problem says what's wrong with
// it, in fixed text, or is "", and cmd then has only the id. Items and
// indexes go in an arena of their own, which the command carries.
// protocol is the one the client may say hello with.
parse_command :: proc(line: string, protocol := PROTOCOL_PLAIN) -> (cmd: Command, problem: string) {
	if nested_deep(line) {
		return {}, "That line isn't a command. It's nested too deep."
	}
	// Numbers come as floats: the parser cuts a whole number too big for an
	// i64 down to some other one.
	v, err := json.parse(line, .JSON, parse_integers = false, allocator = context.temp_allocator)
	obj, is_obj := v.(json.Object)
	if err != nil || !is_obj {
		return {}, "That line isn't a command. Each command is one JSON object on one line."
	}
	id: Maybe(i64)
	if "id" in obj {
		n, ok := whole(obj, "id", MAX_ID)
		if !ok {
			return {}, "A command's id has to be a whole number from 0."
		}
		id = n
	}
	cmd, problem = parse_kind(obj, protocol)
	cmd.id = id
	return
}

// nested_deep says whether line has more than 16 objects and lists around
// something. The JSON parser calls itself for each, and would run out of
// stack.
@(private = "file")
nested_deep :: proc(line: string) -> bool {
	depth := 0
	quoted, escaped := false, false
	for c in transmute([]u8)line {
		switch {
		case escaped:
			escaped = false
		case quoted:
			escaped = c == '\\'
			quoted = c != '"'
		case c == '"':
			quoted = true
		case c == '{' || c == '[':
			depth += 1
			if depth > 16 {
				return true
			}
		case c == '}' || c == ']':
			depth -= 1
		}
	}
	return false
}

// parse_text is a command with one text field of at most `most` bytes, in an
// arena of the command's.
@(private = "file")
parse_text :: proc(obj: json.Object, kind: Command_Kind, key: string, most: int, needs: string) -> (cmd: Command, problem: string) {
	s, ok := text(obj, key)
	if !ok || s == "" || len(s) > most {
		return {}, needs
	}
	cmd.arena = arena_new()
	if cmd.arena == nil {
		return {}, NO_MEMORY
	}
	cmd.kind = kind
	cmd.text = strings.clone(s, vmem.arena_allocator(cmd.arena))
	return cmd, ""
}

@(private = "file")
parse_kind :: proc(obj: json.Object, protocol: int) -> (cmd: Command, problem: string) {
	name, _ := text(obj, "cmd")
	switch name {
	case "hello":
		cmd.kind = .Hello
		if p, ok := whole(obj, "protocol", MAX_ID); !ok || p != i64(protocol) {
			return {}, "This server speaks protocol 1." if protocol == PROTOCOL_PLAIN else "This server speaks protocol 2."
		}
	case "pair":
		return parse_text(obj, .Pair, "name", 256, "pair needs the client's name, up to 256 bytes.")
	case "pair_nonce":
		cmd.kind = .Pair_Nonce
		value, _ := text(obj, "value")
		ok: bool
		if cmd.nonce, ok = channel.nonce_from_hex(value); !ok {
			return {}, "pair_nonce needs a value of 64 hex digits."
		}
	case "pair_confirm":
		cmd.kind = .Pair_Confirm
	case "pair_open":
		cmd.kind = .Pair_Open
	case "pair_answer":
		cmd.kind = .Pair_Answer
		ok: bool
		cmd.on, ok = flag(obj, "ok")
		if !ok || "ok" not_in obj {
			return {}, "pair_answer needs ok to be true or false."
		}
	case "clients":
		cmd.kind = .Clients
	case "forget":
		return parse_text(obj, .Forget, "client", channel.ID_LEN, "forget needs the client's id.")
	case "login_begin":
		cmd.kind = .Login_Begin
	case "login_finish":
		return parse_text(obj, .Login_Finish, "redirect", 2048, LOGIN_ADDRESS)
	case "logout":
		cmd.kind = .Logout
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
	case "ping":
		cmd.kind = .Ping
	case "pong":
		cmd.kind = .Pong
	case "queue":
		cmd.kind = .Queue
		from, from_ok := whole(obj, "from", MAX_ITEMS)
		count, count_ok := whole(obj, "count", PAGE_ITEMS)
		if !from_ok || !count_ok || (count == 0 && "count" in obj) {
			return {}, "queue's from has to be a place in the play order, and its count from 1 to 500."
		}
		cmd.from, cmd.count = int(from), int(count) if count > 0 else PAGE_ITEMS
	case "play_index":
		cmd.kind = .Play_Index
		index, ok := whole(obj, "index", MAX_ITEMS)
		if !ok || "index" not_in obj {
			return {}, "play_index needs the index of an item in the queue."
		}
		cmd.index = int(index)
		cmd.generation, problem = parse_generation(obj)
		if problem != "" {
			return {}, problem
		}
	case "insert":
		return parse_insert(obj)
	case "remove":
		return parse_remove(obj)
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
	position, position_ok := number(obj, "position", playback.MAX_POSITION)
	if !position_ok {
		return {}, "play's position has to be in seconds, up to 7 days."
	}
	paused, paused_ok := flag(obj, "paused")
	if !paused_ok {
		return {}, "play's paused has to be true or false."
	}
	if cmd, problem = parse_items(obj); problem != "" {
		return {}, problem
	}
	cmd.kind = .Play
	cmd.position, cmd.paused = position, paused
	index, index_ok := whole(obj, "index", i64(len(cmd.items) - 1))
	if !index_ok {
		arena_free(cmd.arena)
		return {}, "play's index has to be one of its items."
	}
	cmd.index = int(index)
	if cmd.items[cmd.index].id == 0 {
		arena_free(cmd.arena)
		return {}, "The item at play's index can't be played, since its id is 0."
	}
	if "order" in obj {
		if cmd.order = parse_order(obj, len(cmd.items), vmem.arena_allocator(cmd.arena)); cmd.order == nil {
			arena_free(cmd.arena)
			return {}, "play's order has to have every index of its items once."
		}
	}
	return cmd, ""
}

// parse_order reads obj's order, or nil if it isn't every index below n once.
@(private = "file")
parse_order :: proc(obj: json.Object, n: int, a: runtime.Allocator) -> []int {
	list, is_array := obj["order"].(json.Array)
	if !is_array || len(list) != n {
		return nil
	}
	order := make([]int, n, a)
	seen := make([]bool, n, context.temp_allocator)
	for v, i in list {
		index, ok := whole_value(v, i64(n - 1))
		if !ok || seen[index] {
			return nil
		}
		seen[index] = true
		order[i] = int(index)
	}
	return order
}

@(private = "file")
parse_insert :: proc(obj: json.Object) -> (cmd: Command, problem: string) {
	generation: u64
	if generation, problem = parse_generation(obj); problem != "" {
		return {}, problem
	}
	at, at_ok := whole(obj, "at", MAX_ITEMS)
	play_next, next_ok := flag(obj, "next")
	if !at_ok || !next_ok || (play_next && "at" in obj) {
		return {}, "insert takes an at, an index in the queue, or next as true, not both."
	}
	if cmd, problem = parse_items(obj); problem != "" {
		return {}, problem
	}
	cmd.kind = .Insert
	cmd.generation = generation
	cmd.play_next = play_next
	if "at" in obj {
		cmd.at = int(at)
	}
	return cmd, ""
}

@(private = "file")
parse_remove :: proc(obj: json.Object) -> (cmd: Command, problem: string) {
	NEEDS :: "remove needs indexes, a list of at least one index in the queue."
	cmd.kind = .Remove
	if cmd.generation, problem = parse_generation(obj); problem != "" {
		return {}, problem
	}
	list, is_array := obj["indexes"].(json.Array)
	if !is_array || len(list) == 0 || len(list) > MAX_ITEMS {
		return {}, NEEDS
	}
	cmd.arena = arena_new()
	if cmd.arena == nil {
		return {}, NO_MEMORY
	}
	cmd.indexes = make([]int, len(list), vmem.arena_allocator(cmd.arena))
	for v, i in list {
		index, ok := whole_value(v, MAX_ITEMS)
		if !ok {
			arena_free(cmd.arena)
			return {}, NEEDS
		}
		cmd.indexes[i] = int(index)
	}
	return cmd, ""
}

@(private = "file")
parse_generation :: proc(obj: json.Object) -> (generation: u64, problem: string) {
	n, ok := whole(obj, "generation", MAX_ID)
	if !ok || "generation" not_in obj {
		return 0, "That command needs the queue's generation, from the last status."
	}
	return u64(n), ""
}

// parse_items reads obj's items into a command with an arena for them.
@(private = "file")
parse_items :: proc(obj: json.Object) -> (cmd: Command, problem: string) {
	items, is_array := obj["items"].(json.Array)
	if !is_array || len(items) == 0 {
		return {}, "play and insert need a list of items with at least one in it."
	}
	if len(items) > MAX_ITEMS {
		return {}, QUEUE_FULL
	}
	cmd.arena = arena_new()
	if cmd.arena == nil {
		return {}, NO_MEMORY
	}
	a := vmem.arena_allocator(cmd.arena)
	cmd.items = make([]Item, len(items), a)
	for value, i in items {
		if problem = parse_item(value, &cmd.items[i], a); problem != "" {
			arena_free(cmd.arena)
			return {}, problem
		}
	}
	return cmd, ""
}

@(private = "file")
parse_item :: proc(value: json.Value, it: ^Item, a: runtime.Allocator) -> (problem: string) {
	obj, is_obj := value.(json.Object)
	if !is_obj {
		return "Each item has to be an object."
	}
	ok: bool
	if it.id, ok = whole(obj, "id", MAX_ID); !ok || "id" not_in obj {
		return "Each item needs an id, a whole number from 0."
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
	return parse_artists(obj, it, a)
}

@(private = "file")
parse_artists :: proc(obj: json.Object, it: ^Item, a: runtime.Allocator) -> (problem: string) {
	WRONG :: "An item's artists have to be a list of up to 32 objects, each with an id and a name."
	if "artists" not_in obj {
		return ""
	}
	list, is_array := obj["artists"].(json.Array)
	if !is_array || len(list) > MAX_ARTISTS {
		return WRONG
	}
	it.artists = make([]Artist, len(list), a)
	for v, i in list {
		artist, is_obj := v.(json.Object)
		if !is_obj {
			return WRONG
		}
		id, id_ok := whole(artist, "id", MAX_ID)
		name, name_ok := text(artist, "name")
		if !id_ok || !name_ok {
			return WRONG
		}
		it.artists[i] = {id, strings.clone(name, a)}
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
	return number_value(obj[key] or_else json.Float(0), most)
}

@(private = "file")
number_value :: proc(v: json.Value, most: f64) -> (n: f64, ok: bool) {
	n = v.(json.Float) or_return
	// NaN is neither.
	if n >= 0 && n <= most {
		return n, true
	}
	return 0, false
}

@(private = "file")
whole :: proc(obj: json.Object, key: string, most: i64) -> (n: i64, ok: bool) {
	return whole_value(obj[key] or_else json.Float(0), most)
}

@(private = "file")
whole_value :: proc(v: json.Value, most: i64) -> (n: i64, ok: bool) {
	f := number_value(v, f64(most)) or_return
	n = i64(f)
	return n, f64(n) == f
}

@(private = "file")
flag :: proc(obj: json.Object, key: string) -> (b: bool, ok: bool) {
	v := obj[key] or_else json.Boolean(false)
	return v.(json.Boolean)
}

// hello_line greets c, whose access says which protocol it speaks.
hello_line :: proc(srv: ^Server, c: ^Client, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	access := sync.atomic_load(&c.access)
	fmt.sbprintf(&b, `{{"type":"hello","protocol":%d,"name":`, PROTOCOL_PLAIN if access == .Local else PROTOCOL)
	write_json_string(&b, srv.opts.name)
	strings.write_string(&b, `,"id":`)
	write_json_string(&b, srv.id)
	if access != .Local {
		fmt.sbprintf(&b, `,"paired":%v`, access != .Unpaired)
	}
	strings.write_string(&b, "}\n")
	return strings.to_string(b)
}

// login_line says which login the server plays with.
login_line :: proc(srv: ^Server, allocator := context.allocator) -> string {
	state := "none"
	name: playback.Small
	message: string
	if srv.opts.fake {
		state = "fake"
	} else if l := srv.opts.login; l != nil {
		sync.guard(&l.mutex)
		state = "in" if l.state == .In else "checking" if l.state == .Checking else "none"
		name, message = l.name, l.message
	} else if srv.opts.session != nil {
		state = "in"
	}
	b := strings.builder_make(allocator)
	fmt.sbprintf(&b, `{{"type":"login","state":"%s","name":`, state)
	write_json_string(&b, playback.small_str(&name))
	strings.write_string(&b, `,"message":`)
	write_json_string(&b, message)
	strings.write_string(&b, "}\n")
	return strings.to_string(b)
}

error_line :: proc(message: string, id: Maybe(i64) = nil, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	strings.write_string(&b, `{"type":"error"`)
	write_id(&b, id)
	if message == STALE {
		strings.write_string(&b, `,"stale":true`)
	}
	strings.write_string(&b, `,"message":`)
	write_json_string(&b, message)
	strings.write_string(&b, "}\n")
	return strings.to_string(b)
}

ok_line :: proc(id: i64, generation: u64, allocator := context.allocator) -> string {
	return fmt.aprintf(`{{"type":"ok","id":%d,"generation":%d}}` + "\n", id, generation, allocator = allocator)
}

pong_line :: proc(id: Maybe(i64), allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	strings.write_string(&b, `{"type":"pong"`)
	write_id(&b, id)
	strings.write_string(&b, "}\n")
	return strings.to_string(b)
}

@(private)
write_id :: proc(b: ^strings.Builder, id: Maybe(i64)) {
	if n, ok := id.?; ok {
		fmt.sbprintf(b, `,"id":%d`, n)
	}
}

// queue_line is the page a Queue command asks for.
queue_line :: proc(srv: ^Server, cmd: ^Command, allocator := context.allocator) -> string {
	order := srv.engine.order
	b := strings.builder_make(allocator)
	strings.write_string(&b, `{"type":"queue"`)
	write_id(&b, cmd.id)
	fmt.sbprintf(&b, `,"generation":%d,"count":%d,"from":%d,"items":[`, srv.generation, len(srv.items), cmd.from)
	for place in cmd.from ..< min(cmd.from + cmd.count, len(order)) {
		if place > cmd.from {
			if strings.builder_len(b) > PAGE_BYTES {
				break
			}
			strings.write_byte(&b, ',')
		}
		it := &srv.items[order[place]]
		fmt.sbprintf(&b, `{{"index":%d,`, order[place])
		write_item(&b, it)
		strings.write_byte(&b, '}')
	}
	strings.write_string(&b, "]}\n")
	return strings.to_string(b)
}

// write_item writes an item's fields, without the braces around them. The
// client writes the items it sends with it too.
write_item :: proc(b: ^strings.Builder, it: ^Item) {
	strings.write_string(b, `"id":`)
	strings.write_i64(b, it.id)
	strings.write_string(b, `,"title":`)
	write_json_string(b, it.title)
	strings.write_string(b, `,"artist":`)
	write_json_string(b, it.artist)
	strings.write_string(b, `,"album":`)
	write_json_string(b, it.album)
	strings.write_string(b, `,"cover":`)
	write_json_string(b, it.cover)
	strings.write_string(b, `,"seconds":`)
	strings.write_int(b, it.seconds)
	strings.write_string(b, `,"album_id":`)
	strings.write_i64(b, it.album_id)
	strings.write_string(b, `,"track_num":`)
	strings.write_int(b, it.track_num)
	if len(it.artists) > 0 {
		strings.write_string(b, `,"artists":[`)
		for a, i in it.artists {
			strings.write_string(b, `{"id":` if i == 0 else `,{"id":`)
			strings.write_i64(b, a.id)
			strings.write_string(b, `,"name":`)
			write_json_string(b, a.name)
			strings.write_byte(b, '}')
		}
		strings.write_byte(b, ']')
	}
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

// waiting_text says why the current track is playing and doesn't advance.
waiting_text :: proc(srv: ^Server) -> string {
	e := &srv.engine
	if !playback.playing(e) || srv.advancing {
		return ""
	}
	if e.cur.resolved {
		return WAITING_AUDIO
	}
	sync.guard(&srv.mutex)
	return srv.held.why if srv.held.serial == e.cur.serial else WAITING_STREAM
}

// status_key changes whenever the status would say something new, apart
// from a position that moved on in real time.
status_key :: proc(srv: ^Server) -> u64 {
	e := &srv.engine
	message := playback.small_str(&e.message)
	values := []u64 {
		e.cur.serial,
		u64(e.index),
		srv.generation,
		u64(e.paused),
		u64(playback.ended(e)),
		u64(srv.advancing),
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
	for s in ([]string{message, waiting_text(srv)}) {
		for c in transmute([]u8)s {
			key = (key ~ u64(c)) * 1099511628211
		}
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
	place, _ := slice.linear_search(e.order, e.index)
	fmt.sbprintf(&b, `{{"type":"status","state":"%s","advancing":%v,"waiting":`, state_name(e), srv.advancing)
	write_json_string(&b, waiting_text(srv))
	fmt.sbprintf(&b, `,"generation":%d,"index":%d,"place":%d,"count":%d,"position":%.3f,"duration":%.3f,"volume":%.3f,"shuffle":%v,"repeat":"%s","track":`, srv.generation, e.index, place, len(srv.items), playback.position(e), playback.duration(e), srv.volume, e.shuffle, repeat[e.repeat])
	if e.index >= 0 && e.index < len(srv.items) {
		strings.write_byte(&b, '{')
		write_item(&b, &srv.items[e.index])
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
