// Package remote is a client of tidalfast-server: it keeps a connection to
// one, sends it commands and hands back its statuses. The protocol is at the
// top of src/server/protocol.odin. Everything goes over a src/channel, and
// never any other way: a server that doesn't have the pinned key is an error.
//
// A Client has two threads. The reader connects, reads lines and connects
// again when the connection drops, and the writer sends the commands. Every
// call here only queues something or takes what has come, so the UI thread
// never waits for the network. The threads call wake when there's something
// to take. A ping is answered without that, so an app connected to an idle
// server sleeps.
package remote

import "base:runtime"
import vmem "core:mem/virtual"
import "core:net"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

import "../audio"
import "../channel"
import "../playback"
import "../server"
import "../sys"

Item :: server.Item
Artist :: server.Artist
MAX_ARTISTS :: server.MAX_ARTISTS
Small :: playback.Small

Options :: struct {
	wake:         proc "c" (), // called from the threads
	key:          channel.Key, // our private key
	pin:          Maybe(channel.Key), // the server's public key, from when they paired
	// With pair it pairs with whichever server is at the address, and pins
	// its key if that works. name is what the server calls us.
	pair:         bool,
	name:         string,
	// For tests; 0 is SILENCE, ANSWER_WAIT and RETRY_FIRST.
	silence:      time.Duration,
	answer_wait:  time.Duration,
	retry_first:  time.Duration,
}

// SILENCE is how long the server may say nothing, not even a ping, before
// it's taken to be gone.
SILENCE :: 75 * time.Second
// ANSWER_WAIT is how long a command may wait for its answer before the
// connection is taken to be dead, as after a laptop slept.
ANSWER_WAIT :: 6 * time.Second
// The wait before connecting again starts at RETRY_FIRST and doubles up to
// RETRY_MOST.
RETRY_FIRST :: 1 * time.Second
RETRY_MOST :: 30 * time.Second

Play_State :: enum u8 {
	Stopped,
	Playing,
	Paused,
	Ended,
}

// Status is the server's, with when it came. It and its strings are on the
// heap, see status_free.
Status :: struct {
	came:       time.Tick,
	state:      Play_State,
	advancing:  bool,
	generation: u64,
	index:      int, // in list order, -1 when stopped
	count:      int,
	position:   f64, // seconds, at came
	duration:   f64,
	volume:     f32,
	shuffle:    bool,
	repeat:     audio.Repeat,
	track:      Item, // id 0 when stopped
	waiting:    Small,
	message:    Small,
}

// Queue is a queue, from the server or for it, all of it in arena.
Queue :: struct {
	arena:      vmem.Arena,
	generation: u64,
	items:      []Item, // in list order
	order:      []int, // the play order, or nil to leave it to the server
}

// Online is a connection made, once the server has said hello.
Online :: struct {
	name: Small,
	id:   Small, // its key's channel.key_id
}

// Offline is a connection lost or not made. Commands without an answer yet
// may or may not have run. The client is trying again, or with final waits
// for retry_now.
Offline :: struct {
	reason: Small,
	why:    Why,
	final:  bool,
}

Why :: enum u8 {
	None,
	Unreachable,
	Lost,
	Not_A_Server,
	Other_Version,
	Too_Many,
	Identity_Changed, // it doesn't have the pinned key
	Not_Paired, // it doesn't know us, or we don't know it
	Pair_Failed,
}

// Pair_Waiting is the server waiting for someone to let clients pair there.
Pair_Waiting :: struct {}

// Pair_Code is the code the server shows too, if nobody is in between. The
// user compares them, and pair_confirm says they match.
Pair_Code :: struct {
	code: channel.Code,
}

// Paired is both sides having agreed. Online follows.
Paired :: struct {
	key: channel.Key, // the server's, to pin
}

// Login is the TIDAL login the server plays with. It comes after Online and
// when it changes.
Login :: struct {
	state:   Login_State,
	name:    Small, // whose it is
	message: Small, // why there's none
}

Login_State :: enum u8 {
	None,
	Checking,
	In,
	Fake, // it plays test tones
}

// Login_Url is login_begin's answer.
Login_Url :: struct {
	id:  i64,
	url: string, // heap
}

// Answer is what came of command id.
Answer :: struct {
	id:         i64,
	generation: u64, // the queue's, after it
	failed:     bool,
	stale:      bool, // failed, for a queue that has changed since
	message:    Small, // failed: why
}

// Event is what happened, for take. The queue and the URL are the taker's to
// free, see event_free.
Event :: union {
	Online,
	Offline,
	Answer,
	^Queue,
	Pair_Waiting,
	Pair_Code,
	Paired,
	Login,
	Login_Url,
}

event_free :: proc(e: Event) {
	#partial switch v in e {
	case ^Queue:
		queue_free(v)
	case Login_Url:
		delete(v.url, runtime.heap_allocator())
	}
}

// Message is a command for the writer. One with a queue is encoded there,
// since a long one takes a while.
@(private)
Message :: struct {
	text:   string, // heap; for a queue, the line up to its items
	queue:  ^Queue,
}

Pair_Step :: enum u8 {
	None,
	Asked,
	Committed, // the server is bound to its nonce, and has ours
	Compare, // the user has the code
	Confirmed, // and said it matches
}

Client :: struct {
	opts:        Options,
	address:     string, // host:port
	refs:        int, // its owner's and its threads', atomic; the last one frees it

	mutex:       sync.Mutex, // guards the rest, but for the reader's
	work:        sync.Cond, // for the writer: a message, an answer, a connection or closing
	retry:       sync.Cond, // for the reader: closing or retry_now
	closing:     bool,
	hurry:       bool, // retry_now
	socket:      net.TCP_Socket,
	connected:   bool, // socket is open
	writable:    bool, // and the handshake is done, so the writer may use link
	greeted:     bool, // and the server has let us in
	link:        channel.Channel,
	pair_step:   Pair_Step,
	server_name: Small, // from its hello
	sending:     bool, // the writer is sending on socket without the mutex
	sent:        sync.Cond, // for the reader: sending ended
	out:         [dynamic]Message,
	last_id:     i64,
	unanswered:  int, // commands, but for queue
	waiting:     time.Tick, // when a command or the last answer was, while something is unanswered
	fetch_id:    i64, // the queue command without an answer yet, 0 for none
	fresh:       ^Status, // the latest, for take
	held:        ^Status, // one that came while commands were unanswered
	events:      [dynamic]Event,

	// The reader's.
	fetched:     ^Queue, // the pages so far
	placed:      int, // items in fetched
	commitment:  channel.Nonce, // the server's
	nonce:       channel.Nonce, // ours
}

// open starts connecting to the server at address, a host and a port.
open :: proc(address: string, opts: Options) -> ^Client {
	context.allocator = runtime.heap_allocator()
	c := new(Client)
	c.opts = opts
	if c.opts.silence <= 0 {
		c.opts.silence = SILENCE
	}
	if c.opts.answer_wait <= 0 {
		c.opts.answer_wait = ANSWER_WAIT
	}
	if c.opts.retry_first <= 0 {
		c.opts.retry_first = RETRY_FIRST
	}
	c.opts.name = strings.clone(opts.name)
	c.address = strings.clone(address)
	c.out = make([dynamic]Message)
	c.events = make([dynamic]Event)
	c.refs = 1
	for main in ([]proc(c: ^Client){read_main, write_main}) {
		sync.atomic_add(&c.refs, 1)
		if thread.create_and_start_with_poly_data(c, main, self_cleanup = true) == nil {
			sync.atomic_sub(&c.refs, 1)
		}
	}
	return c
}

// close hangs up once what's been queued is sent, and leaves c to its
// threads to free. wake isn't called after it returns. The server plays on.
// With wait it returns when the threads are done with c.
close :: proc(c: ^Client, wait := false) {
	{
		sync.guard(&c.mutex)
		c.closing = true
		if c.connected && !c.greeted {
			sys.hang_up(c.socket)
		}
		sync.cond_broadcast(&c.work)
		sync.cond_broadcast(&c.retry)
	}
	for wait && sync.atomic_load(&c.refs) > 1 {
		time.sleep(time.Millisecond)
	}
	release(c)
}

@(private)
release :: proc(c: ^Client) {
	if sync.atomic_sub(&c.refs, 1) != 1 {
		return
	}
	heap := runtime.heap_allocator()
	drop_messages(c)
	for e in c.events {
		event_free(e)
	}
	status_free(c.fresh)
	status_free(c.held)
	queue_free(c.fetched)
	delete(c.out)
	delete(c.events)
	delete(c.address, heap)
	delete(c.opts.name, heap)
	channel.key_wipe(&c.opts.key)
	free(c, heap)
}

@(private)
drop_messages :: proc(c: ^Client) {
	for m in c.out {
		message_free(m)
	}
	clear(&c.out)
}

@(private)
message_free :: proc(m: Message) {
	delete(m.text, runtime.heap_allocator())
	queue_free(m.queue)
}

// retry_now ends the wait before connecting again.
retry_now :: proc(c: ^Client) {
	sync.guard(&c.mutex)
	c.hurry = true
	sync.cond_signal(&c.retry)
}

// take gives what happened since the last call, and the latest status, nil
// if none came. A status that a command sent since may have outdated is
// kept back until the command's answer, after which a newer one comes.
// The status is the caller's to free.
take :: proc(c: ^Client, allocator := context.temp_allocator) -> (events: []Event, status: ^Status) {
	sync.guard(&c.mutex)
	if len(c.events) > 0 {
		events = make([]Event, len(c.events), allocator)
		copy(events, c.events[:])
		clear(&c.events)
	}
	status = c.fresh
	c.fresh = nil
	return
}

// The commands. Each returns the id its Answer will have, or 0 when there's
// no connection to send it on, and nothing is kept for later: by the time
// there is one the server may play something else.

command :: proc(c: ^Client, name: string) -> i64 {
	return post(c, {`"cmd":"`, name, `"`})
}

seek :: proc(c: ^Client, seconds: f64) -> i64 {
	buf: [64]u8
	return post(c, {`"cmd":"seek","position":`, decimal(buf[:], playback.clean_position(seconds))})
}

set_volume :: proc(c: ^Client, volume: f32) -> i64 {
	buf: [64]u8
	return post(c, {`"cmd":"volume","value":`, decimal(buf[:], f64(clamp(volume, 0, 1)))})
}

set_shuffle :: proc(c: ^Client, on: bool) -> i64 {
	return post(c, {`"cmd":"shuffle","on":`, "true" if on else "false"})
}

set_repeat :: proc(c: ^Client, repeat: audio.Repeat) -> i64 {
	names := [audio.Repeat]string {
		.Off = "off",
		.All = "all",
		.One = "one",
	}
	return post(c, {`"cmd":"repeat","mode":"`, names[repeat], `"`})
}

// play replaces the server's queue with q, which it takes over.
play :: proc(c: ^Client, q: ^Queue, index: int, seconds: f64, paused: bool) -> i64 {
	a, b: [64]u8
	return post(c, {`"cmd":"play","index":`, whole(a[:], i64(index)), `,"position":`, decimal(b[:], playback.clean_position(seconds)), `,"paused":`, "true" if paused else "false"}, q)
}

// insert puts q's items, which it takes over, in the queue of that
// generation: at index at, or right after the current item with nil.
insert :: proc(c: ^Client, q: ^Queue, generation: u64, at: Maybe(int)) -> i64 {
	a, b: [64]u8
	g := whole(a[:], i64(generation))
	if i, ok := at.?; ok {
		return post(c, {`"cmd":"insert","generation":`, g, `,"at":`, whole(b[:], i64(i))}, q)
	}
	return post(c, {`"cmd":"insert","generation":`, g, `,"next":true`}, q)
}

// remove takes item index out of the queue of that generation.
remove :: proc(c: ^Client, generation: u64, index: int) -> i64 {
	a, b: [64]u8
	return post(c, {`"cmd":"remove","generation":`, whole(a[:], i64(generation)), `,"indexes":[`, whole(b[:], i64(index)), `]`})
}

// pair_confirm says that the user has seen the same code on both sides.
pair_confirm :: proc(c: ^Client) {
	sync.guard(&c.mutex)
	if c.pair_step == .Compare {
		c.pair_step = .Confirmed
		enqueue_line(c, `{"cmd":"pair_confirm"}`)
	}
}

// login_begin asks for the address where the user can log in to TIDAL for
// the server, which comes as a Login_Url. login_finish gives the server the
// one TIDAL ends on.
login_begin :: proc(c: ^Client) -> i64 {
	return command(c, "login_begin")
}

login_finish :: proc(c: ^Client, redirect: string) -> i64 {
	b := strings.builder_make(context.temp_allocator)
	server.write_json_string(&b, redirect)
	return post(c, {`"cmd":"login_finish","redirect":`, strings.to_string(b)})
}

logout :: proc(c: ^Client) -> i64 {
	return command(c, "logout")
}

// fetch_queue asks for the server's whole queue, which comes as a ^Queue
// event, or a failed Answer with the id 0. One already under way is enough.
fetch_queue :: proc(c: ^Client) -> bool {
	sync.guard(&c.mutex)
	if !c.greeted || c.closing {
		return false
	}
	if c.fetch_id == 0 {
		ask_page(c, 0)
	}
	return true
}

// queue_new is a queue of n items to fill with queue_set. nil without the
// memory for it.
queue_new :: proc(n: int, ordered := false) -> ^Queue {
	q := new(Queue, runtime.heap_allocator())
	if vmem.arena_init_growing(&q.arena) != nil {
		free(q, runtime.heap_allocator())
		return nil
	}
	a := vmem.arena_allocator(&q.arena)
	q.items = make([]Item, n, a)
	if ordered {
		q.order = make([]int, n, a)
	}
	return q
}

// queue_set makes item i a copy of it.
queue_set :: proc(q: ^Queue, i: int, it: Item) {
	q.items[i] = server.item_clone(it, vmem.arena_allocator(&q.arena))
}

queue_free :: proc(q: ^Queue) {
	if q == nil {
		return
	}
	vmem.arena_destroy(&q.arena)
	free(q, runtime.heap_allocator())
}

status_free :: proc(st: ^Status) {
	if st == nil {
		return
	}
	heap := runtime.heap_allocator()
	it := &st.track
	for s in ([]string{it.title, it.artist, it.album, it.cover}) {
		delete(s, heap)
	}
	for a in it.artists {
		delete(a.name, heap)
	}
	delete(it.artists, heap)
	free(st, heap)
}

// position is where the track is at now: a status with advancing moves on
// in real time from when it came.
position :: proc(seconds: f64, came: time.Tick, advancing: bool, duration: f64, now: time.Tick) -> f64 {
	p := seconds
	if advancing {
		p += time.duration_seconds(time.tick_diff(came, now))
	}
	return clamp(p, 0, duration) if duration > 0 else max(p, 0)
}
