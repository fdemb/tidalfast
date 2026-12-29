package remote

import "base:runtime"
import "core:bytes"
import "core:encoding/json"
import "core:net"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:time"

import "../playback"
import "../server"

// MAX_LINE bounds a line from the server. A page of the queue ends soon
// after 128 KB, so only something else sends one this long.
@(private)
MAX_LINE :: 4 << 20

@(private)
HELLO :: `{"cmd":"hello","protocol":1}` + "\n"
#assert(server.PROTOCOL == 1)

NOT_A_SERVER :: "It isn't a TIDALfast server."
OTHER_PROTOCOL :: "It runs another version of TIDALfast."
UNREACHABLE :: "It can't be reached."
LOST :: "The connection was lost."

// link_read and link_write are all that touches a connection's bytes, for
// an encrypted channel to go in later. link_read returns 0 at its end.
@(private)
link_read :: proc(socket: net.TCP_Socket, buf: []u8) -> int {
	n, err := net.recv_tcp(socket, buf)
	return n if err == nil else 0
}

@(private)
link_write :: proc(socket: net.TCP_Socket, data: []u8) -> bool {
	_, err := net.send_tcp(socket, data)
	return err == nil
}

@(private)
decimal :: proc(buf: []u8, f: f64) -> string {
	return strings.trim_prefix(strconv.write_float(buf, f, 'f', 3, 64), "+")
}

@(private)
whole :: proc(buf: []u8, n: i64) -> string {
	return strconv.write_int(buf, n, 10)
}

// post queues a command made of parts, its fields, for the writer. It takes
// over q, whose items go at the line's end. 0 without a connection.
@(private)
post :: proc(c: ^Client, parts: []string, q: ^Queue = nil) -> i64 {
	sync.guard(&c.mutex)
	if !c.greeted || c.closing {
		queue_free(q)
		return 0
	}
	if c.unanswered == 0 && c.fetch_id == 0 {
		c.waiting = time.tick_now()
	}
	c.unanswered += 1
	// It's from before this command.
	if c.fresh != nil {
		status_free(c.held)
		c.held, c.fresh = c.fresh, nil
	}
	return enqueue(c, parts, q)
}

// enqueue is post with the mutex held, for any command.
@(private)
enqueue :: proc(c: ^Client, parts: []string, q: ^Queue = nil) -> i64 {
	c.last_id += 1
	b := strings.builder_make(runtime.heap_allocator())
	strings.write_byte(&b, '{')
	for p in parts {
		strings.write_string(&b, p)
	}
	strings.write_string(&b, `,"id":`)
	strings.write_i64(&b, c.last_id)
	if q == nil {
		strings.write_string(&b, "}\n")
	}
	append(&c.out, Message{strings.to_string(b), q})
	sync.cond_signal(&c.work)
	return c.last_id
}

// ask_page asks for the queue from a place in the play order on, with the
// mutex held.
@(private)
ask_page :: proc(c: ^Client, from: int) {
	if c.unanswered == 0 {
		c.waiting = time.tick_now()
	}
	buf: [64]u8
	c.fetch_id = enqueue(c, {`"cmd":"queue","from":`, whole(buf[:], i64(from))})
}

// encode is a message as the line it's sent as.
@(private)
encode :: proc(m: Message, out: ^strings.Builder) {
	strings.write_string(out, m.text)
	if m.queue == nil {
		return
	}
	if m.queue.order != nil {
		strings.write_string(out, `,"order":[`)
		for i, k in m.queue.order {
			if k > 0 {
				strings.write_byte(out, ',')
			}
			strings.write_int(out, i)
		}
		strings.write_byte(out, ']')
	}
	strings.write_string(out, `,"items":[`)
	for &it, k in m.queue.items {
		strings.write_string(out, `{` if k == 0 else `,{`)
		server.write_item(out, &it)
		strings.write_byte(out, '}')
	}
	strings.write_string(out, "]}\n")
}

// write_main is the writer. It also hangs up when an answer takes too long,
// and at close, once everything is sent.
@(private)
write_main :: proc(c: ^Client) {
	defer release(c)
	b := strings.builder_make(runtime.heap_allocator())
	defer strings.builder_destroy(&b)
	for {
		messages: []Message
		socket: net.TCP_Socket
		{
			sync.guard(&c.mutex)
			for !c.greeted || len(c.out) == 0 {
				if c.closing {
					if c.connected {
						net.shutdown(c.socket, .Send)
					}
					return
				}
				if c.greeted && (c.unanswered > 0 || c.fetch_id != 0) {
					left := c.opts.answer_wait - time.tick_since(c.waiting)
					if left > 0 {
						sync.cond_wait_with_timeout(&c.work, &c.mutex, left)
						continue
					}
					net.shutdown(c.socket, .Both)
					c.greeted = false
				}
				sync.cond_wait(&c.work, &c.mutex)
			}
			messages = make([]Message, len(c.out), runtime.heap_allocator())
			copy(messages, c.out[:])
			clear(&c.out)
			socket = c.socket
			c.sending = true
		}
		strings.builder_reset(&b)
		for m in messages {
			encode(m, &b)
			message_free(m)
		}
		delete(messages, runtime.heap_allocator())
		ok := link_write(socket, b.buf[:])
		sync.guard(&c.mutex)
		c.sending = false
		sync.cond_signal(&c.sent)
		// A long queue on a slow network takes a while to go out.
		c.waiting = time.tick_now()
		if !ok && c.connected {
			net.shutdown(c.socket, .Both)
		}
		if cap(b.buf) > 64 << 10 {
			strings.builder_destroy(&b)
			b = strings.builder_make(runtime.heap_allocator())
		}
	}
}

// read_main is the reader: it connects, reads until the connection ends,
// and starts over after a wait.
@(private)
read_main :: proc(c: ^Client) {
	defer release(c)
	wait := c.opts.retry_first
	for {
		reason, worked := connection(c)
		if worked {
			wait = c.opts.retry_first
		}
		free_all(context.temp_allocator)
		sync.guard(&c.mutex)
		if c.closing {
			return
		}
		append(&c.events, Offline{playback.small(reason)})
		c.opts.wake()
		deadline := time.tick_add(time.tick_now(), wait)
		for !c.closing && !c.hurry {
			left := time.tick_diff(time.tick_now(), deadline)
			if left <= 0 {
				break
			}
			sync.cond_wait_with_timeout(&c.retry, &c.mutex, left)
		}
		if c.closing {
			return
		}
		wait = min(wait * 2, RETRY_MOST)
		if c.hurry {
			c.hurry = false
			wait = c.opts.retry_first
		}
	}
}

// connection makes one connection and reads it to its end. It returns why
// it ended, and whether the server ever sent a status.
@(private)
connection :: proc(c: ^Client) -> (reason: string, worked: bool) {
	socket, ok := dial(c.address)
	if !ok {
		return UNREACHABLE, false
	}
	net.set_option(socket, .Receive_Timeout, c.opts.silence)
	net.set_option(socket, .Send_Timeout, c.opts.answer_wait)
	{
		sync.guard(&c.mutex)
		c.socket, c.connected = socket, true
		if c.closing {
			net.shutdown(socket, .Both)
		}
	}
	defer {
		sync.guard(&c.mutex)
		// The shutdown ends a send under way, and the close waits for it, so
		// the writer never writes to whatever gets the socket's number next.
		net.shutdown(socket, .Both)
		for c.sending {
			sync.cond_wait(&c.sent, &c.mutex)
		}
		net.close(socket)
		c.connected, c.greeted = false, false
		c.unanswered, c.fetch_id = 0, 0
		drop_messages(c)
		status_free(c.fresh)
		status_free(c.held)
		c.fresh, c.held = nil, nil
		queue_free(c.fetched)
		c.fetched = nil
		sync.cond_signal(&c.work)
	}
	if !link_write(socket, transmute([]u8)string(HELLO)) {
		return LOST, false
	}

	buf := make([dynamic]u8, runtime.heap_allocator())
	defer delete(buf)
	chunk: [16 << 10]u8
	scanned := 0
	greeted := false
	for {
		n := link_read(socket, chunk[:])
		if n == 0 {
			return LOST if greeted else NOT_A_SERVER, worked
		}
		append(&buf, ..chunk[:n])
		start := 0
		for {
			nl := bytes.index_byte(buf[scanned:], '\n')
			if nl < 0 {
				break
			}
			line := string(buf[start:scanned + nl])
			scanned += nl + 1
			start = scanned
			v, err := json.parse(line, .JSON, parse_integers = false, allocator = context.temp_allocator)
			obj, is_obj := v.(json.Object)
			if err != nil || !is_obj {
				return NOT_A_SERVER, worked
			}
			if !greeted {
				if reason = greet(c, obj); reason != "" {
					return reason, false
				}
				greeted = true
			} else if handle(c, obj) {
				worked = true
			}
			free_all(context.temp_allocator)
		}
		remove_range(&buf, 0, start)
		scanned = len(buf)
		if len(buf) > MAX_LINE {
			return NOT_A_SERVER, worked
		}
	}
}

// greet reads the server's first line, its hello, or an error from a server
// with no room.
@(private)
greet :: proc(c: ^Client, obj: json.Object) -> (reason: string) {
	switch text(obj, "type") {
	case "hello":
	case "error":
		if text(obj, "message") == server.TOO_MANY_CLIENTS {
			return server.TOO_MANY_CLIENTS
		}
		return NOT_A_SERVER
	case:
		return NOT_A_SERVER
	}
	if number(obj, "protocol", 0, server.MAX_ID) != server.PROTOCOL {
		return OTHER_PROTOCOL
	}
	sync.guard(&c.mutex)
	if c.closing {
		return LOST
	}
	c.greeted = true
	append(&c.events, Online{playback.small(text(obj, "name")), playback.small(text(obj, "id"))})
	c.opts.wake()
	sync.cond_signal(&c.work)
	return ""
}

// handle takes one line after the hello. It says whether it was a status.
@(private)
handle :: proc(c: ^Client, obj: json.Object) -> (status: bool) {
	sync.guard(&c.mutex)
	if c.closing {
		return
	}
	id := i64(number(obj, "id", 0, server.MAX_ID))
	switch text(obj, "type") {
	case "ping":
		append(&c.out, Message{strings.clone(`{"cmd":"pong"}` + "\n", runtime.heap_allocator()), nil})
		sync.cond_signal(&c.work)
	case "status":
		st := status_read(obj)
		if c.unanswered > 0 {
			status_free(c.held)
			c.held = st
		} else {
			status_free(c.fresh)
			c.fresh = st
			c.opts.wake()
		}
		return true
	case "ok":
		if id == 0 {
			return
		}
		answered(c)
		// A newer one follows the ok.
		status_free(c.held)
		c.held = nil
		append(&c.events, Answer{id = id, generation = u64(number(obj, "generation", 0, server.MAX_ID))})
		c.opts.wake()
	case "error":
		if id == 0 {
			return
		}
		if id == c.fetch_id {
			fetch_failed(c, text(obj, "message"))
			return
		}
		answered(c)
		if c.unanswered == 0 && c.held != nil {
			status_free(c.fresh)
			c.fresh, c.held = c.held, nil
		}
		append(&c.events, Answer{id = id, failed = true, stale = flag(obj, "stale"), message = playback.small(text(obj, "message"))})
		c.opts.wake()
	case "queue":
		if id == c.fetch_id && id != 0 {
			page(c, obj)
		}
	}
	return
}

@(private)
answered :: proc(c: ^Client) {
	c.unanswered = max(c.unanswered - 1, 0)
	c.waiting = time.tick_now()
	sync.cond_signal(&c.work)
}

@(private)
fetch_failed :: proc(c: ^Client, message: string) {
	queue_free(c.fetched)
	c.fetched = nil
	c.fetch_id = 0
	append(&c.events, Answer{failed = true, message = playback.small(message)})
	c.opts.wake()
}

// page takes a page of the queue and asks for the next. When the queue
// changed since the first page, it starts again.
@(private)
page :: proc(c: ^Client, obj: json.Object) {
	c.waiting = time.tick_now()
	BAD :: "The server sent a queue that makes no sense."
	generation := u64(number(obj, "generation", 0, server.MAX_ID))
	count := int(number(obj, "count", 0, server.MAX_ITEMS))
	items, is_array := obj["items"].(json.Array)
	if !is_array {
		fetch_failed(c, BAD)
		return
	}
	if c.fetched != nil && c.fetched.generation != generation {
		queue_free(c.fetched)
		c.fetched = nil
		ask_page(c, 0)
		return
	}
	if c.fetched == nil {
		c.fetched = queue_new(count, ordered = true)
		if c.fetched == nil {
			fetch_failed(c, "There isn't enough memory for the queue.")
			return
		}
		c.fetched.generation = generation
		c.placed = 0
		for &place in c.fetched.order {
			place = -1
		}
	}
	q := c.fetched
	if count != len(q.items) || c.placed + len(items) > count || (len(items) == 0 && c.placed < count) {
		fetch_failed(c, BAD)
		return
	}
	for v in items {
		item, _ := v.(json.Object)
		index := int(number(item, "index", -1, server.MAX_ITEMS))
		if "index" not_in item || index < 0 || index >= count {
			fetch_failed(c, BAD)
			return
		}
		queue_set(q, index, item_read(item, context.temp_allocator))
		q.order[c.placed] = index
		c.placed += 1
	}
	if c.placed < count {
		ask_page(c, c.placed)
		return
	}
	seen := make([]bool, count, context.temp_allocator)
	for i in q.order {
		if seen[i] {
			fetch_failed(c, BAD)
			return
		}
		seen[i] = true
	}
	c.fetched = nil
	c.fetch_id = 0
	append(&c.events, q)
	c.opts.wake()
}

@(private)
status_read :: proc(obj: json.Object) -> ^Status {
	heap := runtime.heap_allocator()
	st := new(Status, heap)
	st.came = time.tick_now()
	switch text(obj, "state") {
	case "playing":
		st.state = .Playing
	case "paused":
		st.state = .Paused
	case "ended":
		st.state = .Ended
	}
	st.advancing = flag(obj, "advancing") && st.state == .Playing
	st.generation = u64(number(obj, "generation", 0, server.MAX_ID))
	st.index = int(number(obj, "index", -1, server.MAX_ITEMS))
	st.count = int(number(obj, "count", 0, server.MAX_ITEMS))
	st.position = number(obj, "position", 0, playback.MAX_POSITION)
	st.duration = number(obj, "duration", 0, playback.MAX_POSITION)
	st.volume = f32(number(obj, "volume", 0, 1))
	st.shuffle = flag(obj, "shuffle")
	switch text(obj, "repeat") {
	case "all":
		st.repeat = .All
	case "one":
		st.repeat = .One
	}
	st.waiting = playback.small(text(obj, "waiting"))
	st.message = playback.small(text(obj, "message"))
	if track, ok := obj["track"].(json.Object); ok && st.state != .Stopped {
		st.track = server.item_clone(item_read(track, context.temp_allocator), heap)
	} else {
		st.state = .Stopped
		st.index = -1
	}
	return st
}

// item_read is an item with its strings where obj has them.
@(private)
item_read :: proc(obj: json.Object, allocator: runtime.Allocator) -> (it: Item) {
	it.id = i64(number(obj, "id", 0, server.MAX_ID))
	it.title = text(obj, "title")
	it.artist = text(obj, "artist")
	it.album = text(obj, "album")
	it.cover = text(obj, "cover")
	it.seconds = int(number(obj, "seconds", 0, playback.MAX_POSITION))
	it.album_id = i64(number(obj, "album_id", 0, server.MAX_ID))
	it.track_num = int(number(obj, "track_num", 0, f64(max(i32))))
	if list, ok := obj["artists"].(json.Array); ok {
		n := min(len(list), server.MAX_ARTISTS)
		it.artists = make([]Artist, n, allocator)
		for v, i in list[:n] {
			artist, _ := v.(json.Object)
			it.artists[i] = {i64(number(artist, "id", 0, server.MAX_ID)), text(artist, "name")}
		}
	}
	return
}

// text, number and flag read a field from a server that may not be ours. A
// missing or wrong one is "", least or false.

@(private)
text :: proc(obj: json.Object, key: string) -> string {
	s, _ := obj[key].(json.String)
	return s
}

@(private)
number :: proc(obj: json.Object, key: string, least, most: f64) -> f64 {
	n, ok := obj[key].(json.Float)
	// NaN is neither.
	if ok && n >= least && n <= most {
		return n
	}
	return least
}

@(private)
flag :: proc(obj: json.Object, key: string) -> bool {
	b, _ := obj[key].(json.Boolean)
	return b
}
