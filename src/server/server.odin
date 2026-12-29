package server

// A headless player that other devices on the network control: it plays
// the queue a client sends it, streaming from TIDAL with its own login, and
// tells every connected client what it plays. src/playback runs the queue,
// as in the app.
//
// Threads: the main loop (run) owns the engine, the queue and the client
// list. An accept thread takes connections. Each client has a reader thread,
// which turns its lines into Commands for the inbox, and a writer thread,
// which sends it what the main loop and the reader left for it. A worker
// resolves streams. The main loop sleeps until one of them or the player
// wakes it through wake_gen, so an idle server uses no CPU.
//
// The protocol is in protocol.odin, who may connect in pairing.odin and
// identity.odin, and the TIDAL login in login.odin. No token ever leaves the
// server.

import "base:runtime"
import "core:bytes"
import "core:log"
import "core:math/rand"
import vmem "core:mem/virtual"
import "core:net"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

import "../audio"
import "../channel"
import "../discovery"
import "../jobs"
import "../playback"
import "../tidal"

Options :: struct {
	name:        string, // what clients show for this server
	key:         channel.Key, // its private key, which key_load reads; zero for a new one
	paired:      Paired_Clients, // from paired_load; without a path they're only in memory
	listen:      net.Endpoint,
	// The login to load and to let clients change, which has the session.
	login:       ^Login,
	session:     ^tidal.Session, // logged in, without login; nil with fake
	fake:        bool, // sine tones in place of TIDAL's streams
	null_output: bool, // play to the silent null device
	volume:      f32,
	capture:     string, // TIDALFAST_AUDIO_CAPTURE: record what reaches the device
	announce:    bool, // over mDNS, if listen can be reached from the network
	mdns:        discovery.Options,
	// For tests; 0 is PING_EVERY, HELLO_WAIT and PAIR_SPAN.
	ping_every:  time.Duration,
	hello_wait:  time.Duration,
	pair_span:   time.Duration,
}

// PING_EVERY is how often every client gets a ping, which wakes the main
// loop. One that sends nothing for SILENT_PINGS of them is closed.
PING_EVERY :: 30 * time.Second
SILENT_PINGS :: 2.5
// HELLO_WAIT is how long a connection may take to say hello.
HELLO_WAIT :: 10 * time.Second
// MAX_CLIENTS counts connections that haven't said hello too.
MAX_CLIENTS :: 32
// MAX_ITEMS bounds the queue.
MAX_ITEMS :: 100_000

// Item is a queue entry with what clients show for it.
Item :: struct {
	id:                   i64,
	title, artist, album: string,
	cover:                string, // TIDAL's image id
	seconds:              int,
	album_id:             i64,
	track_num:            int,
	artists:              []Artist, // the ones artist names, if the client said
}

Artist :: struct {
	id:   i64,
	name: string,
}

Command_Kind :: enum u8 {
	Joined, // from the accept thread: a connection on socket
	Met, // from client's reader: the handshake is done
	Gone, // from client's reader, which is about to return: its writer has
	Hello, // a client's first line
	Play,
	Pause,
	Resume,
	Toggle,
	Next,
	Previous,
	Seek,
	Volume,
	Shuffle,
	Repeat,
	Stop,
	Play_Index,
	Insert,
	Remove,
	Queue,
	Ping,
	Pong,
	Pair,
	Pair_Nonce,
	Pair_Confirm,
	Login_Begin,
	Login_Finish,
	Logout,
	// The owner's.
	Pair_Open,
	Pair_Answer,
	Clients,
	Forget,
}

// Access is what a client may do.
Access :: enum u8 {
	None, // still in the handshake
	Local, // unencrypted, from this machine: playback
	Unpaired, // pairing
	Paired, // playback and the login
	Owner, // it has the server's own key: anything
}

// Wire is how a client's lines travel.
Wire :: enum u8 {
	Unknown, // it hasn't sent anything yet
	Handshake,
	Plain,
	Noise,
}

Command :: struct {
	kind:     Command_Kind,
	client:   ^Client,
	id:       Maybe(i64), // the client's name for it, for the answer
	socket:   net.TCP_Socket, // Joined
	peer:     net.Endpoint, // Joined
	items:    []Item, // Play and Insert, in arena
	order:    []int, // Play: the play order with shuffle on, or nil, in arena
	arena:    ^vmem.Arena, // holds items, order or indexes; the queue takes a Play's over
	index:    int, // Play and Play_Index: the item to start at
	position: f64, // Play and Seek: seconds
	paused:   bool, // Play
	on:       bool, // Shuffle and Pair_Answer
	text:     string, // Pair: a name; Forget: an id; Login_Finish: the address. In arena
	nonce:    channel.Nonce, // Pair_Nonce
	volume:   f32, // Volume
	repeat:   audio.Repeat, // Repeat
	// Play_Index, Insert and Remove: the generation the client saw.
	generation: u64,
	at:       Maybe(int), // Insert: the first new item's index, the end if nil
	play_next: bool, // Insert: right after the current item, in place of at
	indexes:  []int, // Remove, in arena
	from:     int, // Queue: the first place in the play order
	count:    int, // Queue
}

// Client is a connection. The main loop makes it and frees it, both of its
// threads gone by then. All of it is on the heap allocator, since three
// threads touch it.
Client :: struct {
	srv:       ^Server,
	socket:    net.TCP_Socket,
	peer:      net.Endpoint,
	reader:    ^thread.Thread,
	writer:    ^thread.Thread,
	greeted:   bool, // it said hello, so it gets statuses; the main loop's
	leaving:   bool, // the main loop is closing it
	owed:      bool, // it gets a status this step whether or not one changed; the main loop's
	joined:    time.Tick,
	heard:     i64, // when it last sent something, a tick's _nsec; atomic
	access:    Access, // atomic
	wire:      Wire, // the reader sets it; atomic
	channel:   channel.Channel, // the reader's until wire is Noise
	// Pairing, the main loop's: its place in the queue, 0 if it isn't in it.
	pair_turn: u64,
	pair_since: time.Tick,
	pair_name: playback.Small,

	mutex:     sync.Mutex, // guards the rest
	unsent:    sync.Cond, // there's something to write, or finishing
	lines:     [dynamic]u8, // the hello and errors, sent in order
	status:    [dynamic]u8, // the latest status, if it hasn't gone out
	// The writer sends what's there, shuts the connection down and returns.
	finishing: bool,
}

// MAX_UNSENT is how many bytes of lines a client may leave unsent before
// one more closes it. It only gets there by sending commands and not reading
// the answers.
MAX_UNSENT :: 256 << 10

Resolve_Job :: struct {
	serial: u64,
	track:  i64,
	tries:  int, // that failed for a reason that may pass
}

Resolve_Result :: struct {
	serial: u64,
	info:   tidal.Stream_Info, // strings in arena
	arena:  ^vmem.Arena,
	failed: bool,
	kind:   tidal.Error_Kind,
	detail: playback.Small, // what to show for a failure
	codec:  playback.Small, // a Lossy_Stream's codec
}

Server :: struct {
	opts:      Options,
	logger:    runtime.Logger, // create's, for the other threads
	engine:    playback.Engine,
	public:    channel.Key, // opts.key's
	id:        string, // public's key_id
	paired:    Paired_Clients, // the main loop's
	pairing:   Pairing, // the main loop's
	login_thread: ^thread.Thread, // nil without opts.login
	logins_sent: u64, // the logins the clients were told about
	port:      int, // the port it listens on, which listen may have left to the system

	// The queue: items beside the engine's entries and order, all in arena.
	arena:     ^vmem.Arena,
	items:     []Item,
	generation: u64, // goes up whenever items or the engine's order change
	volume:    f32,
	sent_key:  u64, // the last status sent to every client

	advancing: bool, // the status's, see advancing_update
	starved:   bool, // the audio ran dry, and hasn't played on for STARVED_HOLD yet
	starved_at: time.Tick, // when it last was dry
	underruns: u64, // the player's count at the last step
	audible:   [2]u64, // the serial and seek id those are for
	pinged:    time.Tick,

	listener:  net.TCP_Socket,
	acceptor:  ^thread.Thread,
	announcer: ^discovery.Announcer, // nil if it isn't announced
	worker:    ^thread.Thread,
	clients:   [dynamic]^Client, // the main loop's
	mutex:     sync.Mutex,
	inbox:     [dynamic]Command, // guarded by mutex
	// The serials of the engine's current and next tracks, guarded by
	// mutex. The worker leaves streams for any other alone.
	wanted:    [2]u64,
	rewanted:  sync.Cond, // wanted changed, or destroy
	held:      Held, // guarded by mutex
	logins:    u64, // goes up when the login changes, guarded by mutex
	resolves:  jobs.Queue(Resolve_Job, 8),
	results:   jobs.Queue(Resolve_Result, 8),
	stopping:  bool, // atomic
}

// Held is the last track the worker had to wait with, and why. It holds
// until that track resolves.
Held :: struct {
	serial: u64,
	why:    string, // one of protocol.odin's fixed texts
}

// wake_gen goes up for anything the main loop should look at. It's shared
// by every server in the process, since the player's wake callback takes no
// data; a server woken for another one's sake finds nothing to do.
@(private)
wake_gen: sync.Futex

wake :: proc "c" () {
	sync.atomic_add(&wake_gen, 1)
	sync.futex_broadcast(&wake_gen)
}

create :: proc(opts: Options) -> (srv: ^Server, err: net.Network_Error) {
	listener := net.listen_tcp(opts.listen) or_return
	srv = new(Server)
	srv.opts = opts
	srv.opts.name = strings.clone(opts.name)
	if srv.opts.key == {} {
		srv.opts.key = channel.key_generate()
	}
	srv.public = channel.key_public(&srv.opts.key)
	srv.id = channel.key_id(srv.public)
	srv.paired = opts.paired
	srv.paired.path = strings.clone(opts.paired.path)
	srv.logger = context.logger
	srv.listener = listener
	if ep, e := net.bound_endpoint(listener); e == nil {
		srv.port = ep.port
	}
	srv.volume = clamp(opts.volume, 0, 1)
	if srv.opts.ping_every <= 0 {
		srv.opts.ping_every = PING_EVERY
	}
	if srv.opts.hello_wait <= 0 {
		srv.opts.hello_wait = HELLO_WAIT
	}
	if srv.opts.pair_span <= 0 {
		srv.opts.pair_span = PAIR_SPAN
	}
	// A client may come back to a restarted server with the generation of a
	// queue the last one had.
	srv.generation = u64(rand.int63_max(1 << 40))
	srv.inbox = make([dynamic]Command, runtime.heap_allocator())
	srv.clients = make([dynamic]^Client, runtime.heap_allocator())
	e := &srv.engine
	e.index = -1
	e.fake = opts.fake
	e.hooks = {user = srv, want = want, title = title}
	e.player = audio.create(wake, srv.volume, opts.capture, null_output = opts.null_output)
	if l := opts.login; l != nil {
		srv.opts.session = l.session
		l.state, l.job = .Checking, .Load
		srv.login_thread = thread.create_and_start_with_poly_data(srv, login_main)
	}
	srv.worker = thread.create_and_start_with_poly_data(srv, resolve_main)
	srv.acceptor = thread.create_and_start_with_poly_data(srv, accept_main)
	one, reachable := discovery.announced_at(opts.listen.address)
	// The loopback option is a test's, which listens on 127.0.0.1.
	if opts.announce && (reachable || opts.mdns.loopback != 0) {
		srv.announcer = discovery.announce({name = srv.opts.name, id = srv.id, port = srv.port, address = one}, opts.mdns)
	}
	return srv, nil
}

// stop makes run return. It's safe from any thread.
stop :: proc "contextless" (srv: ^Server) {
	sync.atomic_store(&srv.stopping, true)
	wake()
}

// destroy closes the connections, stops the threads and the player, and
// frees srv, after run has returned.
destroy :: proc(srv: ^Server) {
	sync.atomic_store(&srv.stopping, true)
	discovery.announce_stop(srv.announcer)
	accept_end(srv)
	thread.join(srv.acceptor)
	thread.destroy(srv.acceptor)
	net.close(srv.listener)
	jobs.stop(&srv.resolves)
	jobs.stop(&srv.results)
	{
		sync.guard(&srv.mutex)
		sync.cond_broadcast(&srv.rewanted)
	}
	// A request in flight could take its whole timeout.
	if srv.opts.session != nil {
		tidal.session_abort(srv.opts.session, true)
	}
	thread.join(srv.worker)
	thread.destroy(srv.worker)
	if l := srv.opts.login; l != nil {
		login_stop(l)
		{
			sync.guard(&l.mutex)
			sync.cond_broadcast(&l.asked)
		}
		thread.join(srv.login_thread)
		thread.destroy(srv.login_thread)
		login_text_free(l.redirect)
		l.redirect = ""
	}
	if srv.opts.session != nil {
		tidal.session_abort(srv.opts.session, false)
	}
	for {
		res, ok := jobs.try_pop(&srv.results)
		if !ok {
			break
		}
		arena_free(res.arena)
	}
	for c in srv.clients {
		net.shutdown(c.socket, .Both)
	}
	for c in srv.clients {
		client_free(c)
	}
	for cmd in take_inbox(srv) {
		if cmd.kind == .Joined {
			net.close(cmd.socket)
		}
		arena_free(cmd.arena)
	}
	delete(srv.clients)
	delete(srv.inbox)
	audio.destroy(srv.engine.player)
	playback.release(&srv.engine)
	arena_free(srv.arena)
	delete(srv.opts.name)
	delete(srv.id)
	delete(srv.paired.path)
	channel.key_wipe(&srv.opts.key)
	free(srv)
}

// accept_end makes the accept thread's accept return, now that stopping is
// set.
@(private)
accept_end :: proc(srv: ^Server) {
	when ODIN_OS == .Linux {
		net.shutdown(srv.listener, .Both)
	} else {
		// Neither a shutdown nor a close ends accept everywhere. A
		// connection of our own does.
		ep, err := net.bound_endpoint(srv.listener)
		if err != nil {
			ep = srv.opts.listen
			ep.port = srv.port
		}
		if c, dial_err := net.dial_tcp(reach(ep)); dial_err == nil {
			net.close(c)
		}
	}
}

// reach is where this machine can connect to a server that listens on ep.
reach :: proc(ep: net.Endpoint) -> net.Endpoint {
	if ep.address == net.IP4_Any {
		return {net.IP4_Loopback, ep.port}
	}
	if ep.address == net.IP6_Any {
		return {net.IP6_Loopback, ep.port}
	}
	return ep
}

// run serves until stop.
run :: proc(srv: ^Server) {
	log.infof("server: \"%s\" listening on port %d", srv.opts.name, srv.port)
	for !sync.atomic_load(&srv.stopping) {
		gen := sync.atomic_load(&wake_gen)
		step(srv)
		free_all(context.temp_allocator)
		if sync.atomic_load(&srv.stopping) {
			break
		}
		if wait, timed := clients_check(srv).?; timed {
			sync.futex_wait_with_timeout(&wake_gen, u32(gen), wait)
		} else {
			sync.futex_wait(&wake_gen, u32(gen))
		}
	}
}

// clients_check pings the clients when that's due and closes the ones that
// went silent or never said hello. It returns how long until it has to run
// again, or nil with no clients.
@(private)
clients_check :: proc(srv: ^Server) -> Maybe(time.Duration) {
	if len(srv.clients) == 0 {
		return nil
	}
	now := time.tick_now()
	ping := time.tick_diff(srv.pinged, now) >= srv.opts.ping_every
	if ping {
		srv.pinged = now
	}
	silence := time.Duration(f64(srv.opts.ping_every) * SILENT_PINGS)
	wait := srv.opts.ping_every - time.tick_diff(srv.pinged, now)
	for c in srv.clients {
		if c.leaving {
			continue
		}
		left: time.Duration
		access := sync.atomic_load(&c.access)
		if access == .Owner {
			// It has our key, and may wait at a prompt for as long as it likes.
			continue
		}
		if c.greeted || c.pair_turn != 0 {
			left = silence - time.tick_diff(time.Tick{sync.atomic_load(&c.heard)}, now)
			if left <= 0 {
				log.info("server: a client went silent, closing it")
				c.leaving = true
				net.shutdown(c.socket, .Both)
				continue
			}
			if ping {
				send(c, PING_LINE)
			}
			if c.pair_turn != 0 && srv.pairing.client != c {
				waited := PAIR_WAIT - time.tick_diff(c.pair_since, now)
				if waited <= 0 {
					dismiss(c, PAIR_LATE)
					continue
				}
				left = min(left, waited)
			}
		} else {
			left = srv.opts.hello_wait - time.tick_diff(c.joined, now)
			if left <= 0 {
				dismiss(c, HELLO_LATE)
				continue
			}
		}
		wait = min(wait, left)
	}
	wait = min(wait, pairing_check(srv, now))
	// Something due right now still leaves the loop a moment to sleep.
	return max(wait, time.Millisecond)
}

// step takes in the commands, the resolved streams and the player's
// status, and tells the clients if what they show changed.
step :: proc(srv: ^Server) {
	inbox := take_inbox(srv)
	if len(inbox) > 0 {
		// The commands are for what plays now, not at the last step.
		playback.observe(&srv.engine, audio.status(srv.engine.player))
	}
	for &cmd in inbox {
		// What came behind the line it's being hung up on for doesn't count.
		if cmd.client == nil || !cmd.client.leaving || cmd.kind == .Gone {
			problem, over := refusal(&cmd)
			if problem == "" {
				problem = apply(srv, &cmd)
				over = problem != "" && cmd.client != nil && !cmd.client.greeted && cmd.kind == .Pair
			}
			answer(srv, &cmd, problem)
			if over {
				cmd.client.leaving = true
				finish(cmd.client)
			}
		}
		arena_free(cmd.arena)
	}
	for {
		res, ok := jobs.try_pop(&srv.results)
		if !ok {
			break
		}
		if res.failed {
			playback.stream_failed(&srv.engine, res.serial, res.kind, playback.small_str(&res.detail), playback.small_str(&res.codec))
		} else {
			playback.stream_resolved(&srv.engine, res.serial, &res.info)
		}
		arena_free(res.arena)
	}
	pairing_run(srv)
	playback.observe(&srv.engine, audio.status(srv.engine.player))
	wanted_set(srv)
	advancing_update(srv)
	key := status_key(srv)
	changed := key != srv.sent_key
	srv.sent_key = key
	if logins := logins_now(srv); logins != srv.logins_sent {
		srv.logins_sent = logins
		for c in srv.clients {
			if access := sync.atomic_load(&c.access); (access == .Paired && c.greeted) || access == .Owner {
				send(c, login_line(srv, context.temp_allocator))
			}
		}
	}
	line: string
	for c in srv.clients {
		if c.leaving {
			continue
		}
		if (changed && c.greeted) || c.owed {
			c.owed = false
			if line == "" {
				line = status_line(srv, context.temp_allocator)
			}
			send_status(c, line)
		}
	}
}

// STARVED_HOLD is how long the audio has to play without a gap after it ran
// dry before a status says it advances again. On a network slower than the
// stream it stops and goes on many times a second.
STARVED_HOLD :: 1 * time.Second

// advancing_update works out whether the position moves on by itself: the
// track's audio is reaching the device. It doesn't while the stream
// resolves, before its first bytes, through a seek and when the bytes come
// too slowly.
@(private)
advancing_update :: proc(srv: ^Server) {
	e := &srv.engine
	st := &e.status
	flowing := playback.playing(e) && e.cur.resolved && e.seek_id == 0 && st.serial == e.cur.serial && st.flowing
	now := time.tick_now()
	if audible := ([2]u64{st.serial, u64(st.seek_id)}); audible != srv.audible || !playback.playing(e) {
		srv.audible = audible
		srv.starved = false
	} else if srv.advancing && (!flowing || st.underruns != srv.underruns) {
		srv.starved = true
	}
	if srv.starved {
		if !flowing || st.underruns != srv.underruns {
			srv.starved_at = now
		} else if time.tick_diff(srv.starved_at, now) >= STARVED_HOLD {
			srv.starved = false
		}
	}
	srv.underruns = st.underruns
	srv.advancing = flowing && !srv.starved
}

// answer tells the client that sent cmd what came of it: an error, or for
// a command with an id, that it was done. Queue and Ping have answers of
// their own.
@(private)
answer :: proc(srv: ^Server, cmd: ^Command, problem: string) {
	if cmd.client == nil {
		return // Joined, and Gone, whose client is freed
	}
	a := context.temp_allocator
	id, has_id := cmd.id.?
	switch {
	case problem != "":
		send(cmd.client, error_line(problem, cmd.id, a))
	case cmd.kind == .Queue:
		send(cmd.client, queue_line(srv, cmd, a))
	case cmd.kind == .Ping:
		send(cmd.client, pong_line(cmd.id, a))
	case cmd.kind == .Clients:
		send(cmd.client, clients_line(srv, cmd.id))
	case cmd.kind == .Login_Begin: // login_begin sent the address
	case has_id:
		send(cmd.client, ok_line(id, srv.generation, a))
		cmd.client.owed = cmd.client.greeted
	}
	if cmd.kind == .Hello && problem == "" {
		cmd.client.owed = true
		if sync.atomic_load(&cmd.client.access) != .Local {
			send(cmd.client, login_line(srv, a))
		}
	}
}

@(private)
take_inbox :: proc(srv: ^Server) -> []Command {
	sync.guard(&srv.mutex)
	if len(srv.inbox) == 0 {
		return nil
	}
	out := slice.clone(srv.inbox[:], context.temp_allocator)
	clear(&srv.inbox)
	return out
}

@(private)
push :: proc(srv: ^Server, cmd: Command) {
	{
		sync.guard(&srv.mutex)
		append(&srv.inbox, cmd)
	}
	wake()
}

// refusal says why cmd's client may not send it now, or "". With over, the
// client is hung up on for it.
@(private)
refusal :: proc(cmd: ^Command) -> (problem: string, over: bool) {
	c := cmd.client
	#partial switch cmd.kind {
	case .Joined, .Met, .Gone:
		return "", false
	}
	access := sync.atomic_load(&c.access)
	if access == .Owner {
		return "", false
	}
	#partial switch cmd.kind {
	case .Pair_Open, .Pair_Answer, .Clients, .Forget:
		if access == .Paired && c.greeted {
			return OWNER_ONLY, false
		}
	case .Pair, .Pair_Nonce, .Pair_Confirm:
		return PLAIN_LIMITED if access == .Local else "", false
	case .Login_Begin, .Login_Finish, .Logout:
		if access == .Local {
			return PLAIN_LIMITED, false
		}
	case .Pong:
		return "", false
	}
	if access != .Local && access != .Paired {
		return NOT_PAIRED, true
	}
	if !c.greeted && cmd.kind != .Hello {
		return HELLO_NEEDED, true
	}
	if access == .Local {
		#partial switch cmd.kind {
		case .Pair_Open, .Pair_Answer, .Clients, .Forget:
			return OWNER_ONLY, false
		}
	}
	return "", false
}

@(private)
client_access :: proc(c: ^Client, access: Access) {
	sync.atomic_store(&c.access, access)
}

// dismiss tells c why it's hung up on, and does it.
@(private)
dismiss :: proc(c: ^Client, why: string) {
	send(c, error_line(why, allocator = context.temp_allocator))
	c.leaving = true
	finish(c)
}

// apply runs cmd. problem says why it couldn't, in fixed text, with nothing
// changed.
@(private)
apply :: proc(srv: ^Server, cmd: ^Command) -> (problem: string) {
	e := &srv.engine
	switch cmd.kind {
	case .Joined:
		if len(srv.clients) >= MAX_CLIENTS {
			log.warn("server: too many clients, refusing one")
			net.set_option(cmd.socket, .Send_Timeout, 2 * time.Second)
			// A new connection has room for this, so it doesn't wait.
			net.send_tcp(cmd.socket, transmute([]u8)error_line(TOO_MANY_CLIENTS, allocator = context.temp_allocator))
			net.close(cmd.socket)
			return
		}
		if len(srv.clients) == 0 {
			srv.pinged = time.tick_now()
		}
		c := client_new(srv, cmd.socket, cmd.peer)
		if c == nil {
			log.error("server: couldn't start a client's threads")
			return
		}
		append(&srv.clients, c)
		log.infof("server: a client connected from %s", net.endpoint_to_string(cmd.peer, context.temp_allocator))
	case .Met:
		c := cmd.client
		switch {
		case channel.key_equal(c.channel.peer, srv.public):
			client_access(c, .Owner)
		case paired_find(&srv.paired, c.channel.peer) >= 0:
			client_access(c, .Paired)
		case:
			client_access(c, .Unpaired)
		}
		send(c, hello_line(srv, c, context.temp_allocator))
	case .Hello:
		cmd.client.greeted = true
	case .Gone:
		pairing_gone(srv, cmd.client)
		if i, found := slice.linear_search(srv.clients[:], cmd.client); found {
			unordered_remove(&srv.clients, i)
		}
		log.info("server: a client disconnected")
		client_free(cmd.client)
		cmd.client = nil
	case .Play:
		queue_take(srv, cmd)
	case .Pause:
		playback.set_paused(e, true)
	case .Resume:
		playback.set_paused(e, false)
	case .Toggle:
		playback.set_paused(e, playback.playing(e))
	case .Next:
		playback.next(e)
	case .Previous:
		playback.previous(e)
	case .Seek:
		playback.seek(e, cmd.position)
	case .Volume:
		srv.volume = clamp(cmd.volume, 0, 1)
		audio.set_volume(e.player, srv.volume)
	case .Shuffle:
		e.shuffle = cmd.on
		if e.index >= 0 {
			before := slice.clone(e.order, context.temp_allocator)
			playback.reorder(e, {e.index})
			playback.drop_next(e)
			if !slice.equal(before, e.order) {
				srv.generation += 1
			}
		}
	case .Repeat:
		e.repeat = cmd.repeat
		playback.drop_next(e)
	case .Stop:
		queue_clear(srv)
	case .Play_Index:
		problem = queue_check(srv, cmd)
		switch {
		case problem != "":
		case cmd.index >= len(srv.items):
			problem = "There's no item at that index."
		case srv.items[cmd.index].id == 0:
			problem = "The item at that index can't be played, since its id is 0."
		case:
			playback.start(e, cmd.index)
		}
	case .Insert:
		problem = queue_insert(srv, cmd)
	case .Remove:
		problem = queue_remove(srv, cmd)
	case .Pair:
		if sync.atomic_load(&cmd.client.access) == .Owner {
			return "The server can't pair with itself."
		}
		problem = pair_ask(srv, cmd)
	case .Pair_Nonce:
		problem = pair_nonce(srv, cmd)
	case .Pair_Confirm:
		problem = pair_agree(srv, cmd)
	case .Pair_Open:
		if srv.pairing.owner != nil {
			return PAIR_BUSY
		}
		srv.pairing.owner = cmd.client
		srv.pairing.opened = time.tick_now()
		log.info("server: pairing window open")
	case .Pair_Answer:
		problem = pair_answer(srv, cmd)
	case .Forget:
		problem = client_forget(srv, cmd.text)
	case .Login_Begin:
		problem = login_begin(srv, cmd)
	case .Login_Finish:
		problem = login_finish(srv, cmd)
	case .Logout:
		problem = login_out(srv)
	case .Queue, .Ping, .Pong, .Clients:
	}
	return
}

@(private)
queue_clear :: proc(srv: ^Server) {
	if len(srv.items) > 0 {
		srv.generation += 1
	}
	playback.reset(&srv.engine)
	arena_free(srv.arena)
	srv.arena, srv.items = nil, nil
}

// queue_check says what stops a command made for the queue the client saw.
@(private)
queue_check :: proc(srv: ^Server, cmd: ^Command) -> (problem: string) {
	if cmd.generation != srv.generation {
		return STALE
	}
	if len(srv.items) == 0 {
		return "There's no queue. Send play with the items."
	}
	return ""
}

@(private)
queue_insert :: proc(srv: ^Server, cmd: ^Command) -> (problem: string) {
	if problem = queue_check(srv, cmd); problem != "" {
		return
	}
	n := len(srv.items)
	at := cmd.at.? or_else n
	if cmd.play_next {
		at = srv.engine.index + 1
	}
	if at > n {
		return "insert's at is past the end of the queue."
	}
	if n + len(cmd.items) > MAX_ITEMS {
		return QUEUE_FULL
	}
	moved := make([]int, n, context.temp_allocator)
	for &m, i in moved {
		m = i if i < at else i + len(cmd.items)
	}
	return queue_rebuild(srv, moved, cmd.items, at, cmd.play_next)
}

@(private)
queue_remove :: proc(srv: ^Server, cmd: ^Command) -> (problem: string) {
	if problem = queue_check(srv, cmd); problem != "" {
		return
	}
	moved := make([]int, len(srv.items), context.temp_allocator)
	for i in cmd.indexes {
		if i >= len(moved) {
			return "There's no item at one of remove's indexes."
		}
		moved[i] = -1
	}
	n := 0
	for &m in moved {
		if m >= 0 {
			m = n
			n += 1
		}
	}
	return queue_rebuild(srv, moved, nil, n, false)
}

// queue_rebuild makes a queue of the items that stay, each going to where
// moved says, and added from first on, in an arena of its own so the ones
// taken out don't stay in memory.
@(private)
queue_rebuild :: proc(srv: ^Server, moved: []int, added: []Item, first: int, play_next: bool) -> (problem: string) {
	e := &srv.engine
	n := len(added)
	for m in moved {
		if m >= 0 {
			n += 1
		}
	}
	if n == 0 {
		queue_clear(srv)
		return ""
	}
	arena := arena_new()
	if arena == nil {
		return NO_MEMORY
	}
	a := vmem.arena_allocator(arena)
	items := make([]Item, n, a)
	entries := make([]audio.Queue_Entry, n, a)
	order := make([]int, n, a)
	for m, i in moved {
		if m >= 0 {
			items[m] = item_clone(srv.items[i], a)
		}
	}
	for it, i in added {
		items[first + i] = item_clone(it, a)
	}
	for it, i in items {
		entries[i] = queue_entry(it)
	}
	srv.items = items
	srv.generation += 1
	left := playback.queue_edit(e, entries, order, moved, first, len(added), play_next)
	arena_free(srv.arena)
	srv.arena = arena
	if !left {
		queue_clear(srv)
	}
	return ""
}

item_clone :: proc(it: Item, a: runtime.Allocator) -> Item {
	c := it
	c.title = strings.clone(it.title, a)
	c.artist = strings.clone(it.artist, a)
	c.album = strings.clone(it.album, a)
	c.cover = strings.clone(it.cover, a)
	c.artists = slice.clone(it.artists, a)
	for &artist in c.artists {
		artist.name = strings.clone(artist.name, a)
	}
	return c
}

@(private)
queue_entry :: proc(it: Item) -> audio.Queue_Entry {
	return {id = it.id, album_id = it.album_id, track_num = it.track_num, seconds = it.seconds}
}

// queue_take makes a Play command's items the queue and starts at its
// index, from its position, paused if it says so.
@(private)
queue_take :: proc(srv: ^Server, cmd: ^Command) {
	e := &srv.engine
	n := len(cmd.items)
	srv.generation += 1
	// The engine's tracks point into the old queue's entries.
	playback.reset(e)
	arena_free(srv.arena)
	srv.arena = cmd.arena
	cmd.arena = nil
	srv.items = cmd.items
	a := vmem.arena_allocator(srv.arena)
	e.entries = make([]audio.Queue_Entry, n, a)
	e.order = make([]int, n, a)
	for it, i in srv.items {
		e.entries[i] = queue_entry(it)
	}
	e.queue_gen += 1
	if e.shuffle && cmd.order != nil {
		copy(e.order, cmd.order)
	} else {
		playback.reorder(e, {cmd.index})
	}
	// Positions are in samples at the track's rate, which comes with its
	// stream; stream_resolved scales this one to it.
	RATE :: 44100
	playback.start(e, cmd.index, i64(playback.clean_position(cmd.position) * RATE), cmd.paused)
	if e.cur.serial != 0 && !e.cur.resolved {
		e.cur.rate = RATE
	}
}

// want is the engine asking for t's stream. Jobs for tracks skipped since
// leave the queue first, so with the busy one it holds three at most.
@(private)
want :: proc(user: rawptr, e: ^playback.Engine, t: ^playback.Track) {
	srv := (^Server)(user)
	if e.fake {
		return
	}
	wanted_set(srv)
	jobs.remove_if(&srv.resolves, proc(job: ^Resolve_Job, data: rawptr) -> bool {
		return playback.track_of((^playback.Engine)(data), job.serial) == nil
	}, e)
	// The current track's stream first, even when the next one's was asked
	// for before it.
	priority := u8(0 if t == &e.cur else 1)
	if !jobs.push(&srv.resolves, Resolve_Job{serial = t.serial, track = t.track}, priority) {
		log.errorf("server: no room to ask for track %d's stream", t.track)
	}
}

// wanted_set tells the worker which tracks the engine has now.
@(private)
wanted_set :: proc(srv: ^Server) {
	now := [2]u64{srv.engine.cur.serial, srv.engine.next.serial}
	sync.guard(&srv.mutex)
	if srv.wanted != now {
		srv.wanted = now
		sync.cond_broadcast(&srv.rewanted)
	}
}

@(private)
title :: proc(user: rawptr, e: ^playback.Engine, i: int) -> string {
	srv := (^Server)(user)
	return srv.items[i].title if i >= 0 && i < len(srv.items) else ""
}

// resolve_main is the worker: it asks TIDAL for each stream the engine
// wants. A failure that has nothing to do with the track, such as no network
// or TIDAL rate-limiting the login, would fail every track in the queue, so
// that stream is tried again for as long as the engine wants it. So is one
// TIDAL answers with a 5xx: it may be about that track alone, but an outage
// looks the same.
@(private)
resolve_main :: proc(srv: ^Server) {
	context.logger = srv.logger
	for {
		job, ticket, ok := jobs.pop_wait(&srv.resolves)
		if !ok {
			return
		}
		if !is_wanted(srv, job.serial) {
			jobs.done(&srv.resolves)
			continue
		}
		res, again, why := resolve(srv, &job)
		if again > 0 {
			{
				sync.guard(&srv.mutex)
				srv.held = {job.serial, why}
			}
			wake()
			// Back in its place, behind the current track if this is the next.
			if resolve_pause(srv, job.serial, again) {
				job.tries += 1
			}
			jobs.requeue(&srv.resolves, job, ticket)
			free_all(context.temp_allocator)
			continue
		}
		jobs.done(&srv.resolves)
		if !jobs.push_wait(&srv.results, res) {
			arena_free(res.arena)
			return
		}
		wake()
		free_all(context.temp_allocator)
	}
}

// resolve asks for job's stream once. again is how long to wait before the
// next try, and why what to tell clients meanwhile. again is 0 if res is the
// answer.
@(private)
resolve :: proc(srv: ^Server, job: ^Resolve_Job) -> (res: Resolve_Result, again: time.Duration, why: string) {
	res.serial = job.serial
	s := srv.opts.session
	if s == nil {
		res.failed, res.kind = true, .Not_Logged_In
		res.detail = playback.small("Not logged in")
		return res, 0, ""
	}
	// Without a login every track would fail. They wait for one instead.
	logins := logins_now(srv)
	if state := login_state(srv); state != .In {
		return {}, RETRY_LAST, WAITING_CHECKING if state == .Checking else WAITING_SIGNED_OUT
	}
	res.arena = arena_new()
	info, refused, err := tidal.resolve_stream_flac(s, job.track, vmem.arena_allocator(res.arena))
	if refused != nil {
		log.warnf("server: stream for track %d at HI_RES_LOSSLESS failed, asking for LOSSLESS: %s", job.track, tidal.error_summary(refused, context.temp_allocator))
	}
	e, failed := err.?
	if !failed {
		res.info = info
		return res, 0, ""
	}
	if srv.opts.login != nil {
		if e.kind == .Authentication {
			login_lost(srv)
		}
		sync.guard(&srv.mutex)
		if srv.logins != logins {
			// The login went or came while TIDAL was asked.
			arena_free(res.arena)
			return {}, time.Millisecond, WAITING_CHECKING
		}
	}
	if temporary(&e) {
		arena_free(res.arena)
		again = retry_wait(s, job.tries)
		log.warnf("server: couldn't ask for track %d's stream, trying again in %.0f s: %s", job.track, time.duration_seconds(again), tidal.error_summary(err, context.temp_allocator))
		return {}, again, held_text(&e)
	}
	log.errorf("server: stream for track %d failed: %s", job.track, tidal.error_summary(err, context.temp_allocator))
	res.failed = true
	res.kind = e.kind
	res.detail = playback.small(tidal.error_string(err, context.temp_allocator))
	if e.kind == .Lossy_Stream {
		res.codec = playback.small(tidal.error_detail(&e))
	}
	return res, 0, ""
}

@(private)
logins_now :: proc(srv: ^Server) -> u64 {
	sync.guard(&srv.mutex)
	return srv.logins
}

@(private)
is_wanted :: proc(srv: ^Server, serial: u64) -> bool {
	sync.guard(&srv.mutex)
	return srv.wanted[0] == serial || srv.wanted[1] == serial
}

// resolve_pause waits for d, or until the engine wants other tracks, the
// login changes, or destroy. It says whether it waited for all of d.
@(private)
resolve_pause :: proc(srv: ^Server, serial: u64, d: time.Duration) -> bool {
	deadline := time.tick_add(time.tick_now(), d)
	sync.guard(&srv.mutex)
	before, logins := srv.wanted, srv.logins
	for !sync.atomic_load(&srv.stopping) {
		// serial may have gone while its request was under way.
		if srv.wanted != before || srv.logins != logins || (before[0] != serial && before[1] != serial) {
			return false
		}
		left := time.tick_diff(time.tick_now(), deadline)
		if left <= 0 {
			return true
		}
		sync.cond_wait_with_timeout(&srv.rewanted, &srv.mutex, left)
	}
	return false
}

@(private)
accept_main :: proc(srv: ^Server) {
	context.logger = srv.logger
	for {
		sock, peer, err := net.accept_tcp(srv.listener)
		if sync.atomic_load(&srv.stopping) {
			if err == nil {
				net.close(sock)
			}
			return
		}
		if err != nil {
			log.warnf("server: accept failed: %v", err)
			time.sleep(100 * time.Millisecond)
			continue
		}
		push(srv, {kind = .Joined, socket = sock, peer = peer})
	}
}

// MAX_LINE bounds a command, a Play with its whole queue included, and
// MAX_HELLO a client's first line.
MAX_LINE :: 16 << 20
MAX_HELLO :: 4 << 10

// read_main is a client's reader: it makes the handshake, and then each line
// the client sends is a command.
@(private)
read_main :: proc(c: ^Client) {
	context.logger = c.srv.logger
	if start, ok := client_meet(c); ok {
		read_lines(c, start)
	}
	// Its writer may still have an error to send. Wait for that here, so
	// that a client that doesn't take it holds up nobody else.
	finish(c)
	thread.join(c.writer)
	push(c.srv, {kind = .Gone, client = c})
}

// client_meet finds out how the client speaks. start is what it sent of its
// first line. Whatever takes too long here, the main loop ends.
@(private)
client_meet :: proc(c: ^Client) -> (start: string, ok: bool) {
	said, err := channel.greeting(c.socket)
	#partial switch err {
	case .None:
		sync.atomic_store(&c.wire, .Handshake)
		if channel.accept(&c.channel, c.socket, &c.srv.opts.key) != .None {
			log.info("server: a client's handshake failed")
			return "", false
		}
		sync.atomic_store(&c.wire, .Noise)
		push(c.srv, {kind = .Met, client = c})
		return "", true
	case .Plain:
		sync.atomic_store(&c.wire, .Plain)
		if !is_loopback(c.peer.address) {
			// The hello is for a TIDALfast that only speaks protocol 1. It
			// then says the server has another version.
			client_access(c, .Unpaired)
			send(c, hello_line(c.srv, c, context.temp_allocator))
			send(c, error_line(PLAIN_REFUSED, allocator = context.temp_allocator))
			return "", false
		}
		client_access(c, .Local)
		send(c, hello_line(c.srv, c, context.temp_allocator))
		return said, true
	case .Other_Version:
		// Its own prelude tells the client which version this is.
		prelude := channel.PRELUDE
		net.send_tcp(c.socket, transmute([]u8)prelude)
	}
	return "", false
}

// is_loopback says whether an address is this machine's own.
is_loopback :: proc(address: net.Address) -> bool {
	switch a in address {
	case net.IP4_Address:
		return a[0] == 127
	case net.IP6_Address:
		// ::ffff:127.0.0.0/8 is IPv4 on a socket that takes both.
		mapped := net.IP6_Address{5 = 0xffff, 6 = a[6], 7 = a[7]}
		return a == net.IP6_Loopback || (a == mapped && a[6] >> 8 == 127)
	}
	return false
}

// read_lines returns when the connection ends or has to be closed. start is
// what was read already.
@(private)
read_lines :: proc(c: ^Client, start: string) {
	plain := sync.atomic_load(&c.wire) == .Plain
	buf := make([dynamic]u8)
	defer delete(buf)
	append(&buf, start)
	chunk: [16 << 10]u8
	scanned := 0 // no line ends in buf before this
	greeted := false
	for {
		n: int
		if plain {
			err: net.TCP_Recv_Error
			if n, err = net.recv_tcp(c.socket, chunk[:]); err != nil {
				return
			}
		} else {
			n = channel.read(&c.channel, chunk[:])
		}
		if n == 0 {
			return
		}
		sync.atomic_store(&c.heard, time.tick_now()._nsec)
		append(&buf, ..chunk[:n])
		start := 0
		for {
			nl := bytes.index_byte(buf[scanned:], '\n')
			end := scanned + nl if nl >= 0 else len(buf)
			// One that isn't paired yet can't make the server hold much.
			trusted := greeted && sync.atomic_load(&c.access) != .Unpaired
			if end - start > (MAX_LINE if trusted else MAX_HELLO) {
				log.warn("server: a client sent a line too long, closing it")
				send(c, error_line("That line is too long.", allocator = context.temp_allocator))
				return
			}
			if nl < 0 {
				break
			}
			line := string(buf[start:end])
			start = end + 1
			scanned = start
			if (greeted || !plain) && strings.trim_space(line) == "" {
				continue
			}
			cmd, problem := parse_command(line, PROTOCOL_PLAIN if plain else PROTOCOL)
			if problem == "" && plain && !greeted && cmd.kind != .Hello {
				arena_free(cmd.arena)
				problem = HELLO_FIRST
			}
			if problem != "" {
				log.warn("server: a client sent a line that isn't a command it can take")
				send(c, error_line(problem, cmd.id, context.temp_allocator))
				// Not one of ours: a browser on this machine sending an
				// HTTP request with commands in its body, for one.
				if !greeted {
					return
				}
			} else {
				greeted ||= cmd.kind == .Hello
				cmd.client = c
				push(c.srv, cmd)
			}
			free_all(context.temp_allocator)
		}
		remove_range(&buf, 0, start)
		scanned = len(buf)
	}
}

// write_main is a client's writer. When the client doesn't take what it's
// sent for 2 s the connection is shut down, and its reader then returns.
@(private)
write_main :: proc(c: ^Client) {
	context.logger = c.srv.logger
	out := make([dynamic]u8)
	defer delete(out)
	for {
		clear(&out)
		{
			sync.guard(&c.mutex)
			for len(c.lines) == 0 && len(c.status) == 0 {
				if c.finishing {
					net.shutdown(c.socket, .Both)
					return
				}
				sync.cond_wait(&c.unsent, &c.mutex)
			}
			append(&out, ..c.lines[:])
			append(&out, ..c.status[:])
			clear(&c.lines)
			clear(&c.status)
		}
		sent: bool
		switch sync.atomic_load(&c.wire) {
		case .Unknown, .Plain:
			// Unknown is a client told that it took too long to say anything.
			_, err := net.send_tcp(c.socket, out[:])
			sent = err == nil
		case .Handshake: // the reader is writing, and the client reads no lines yet
		case .Noise:
			sent = channel.write(&c.channel, out[:])
		}
		if !sent {
			net.shutdown(c.socket, .Both)
			return
		}
	}
}

// finish has c's writer send what's there and shut the connection down,
// after which the reader returns.
@(private)
finish :: proc(c: ^Client) {
	sync.guard(&c.mutex)
	c.finishing = true
	sync.cond_signal(&c.unsent)
}

// send leaves line for c's writer, after any others.
@(private)
send :: proc(c: ^Client, line: string) {
	sync.guard(&c.mutex)
	if len(c.lines) > MAX_UNSENT {
		net.shutdown(c.socket, .Both)
		return
	}
	append(&c.lines, line)
	sync.cond_signal(&c.unsent)
}

// send_status leaves a status for c's writer, in place of one it hasn't
// sent yet.
@(private)
send_status :: proc(c: ^Client, line: string) {
	sync.guard(&c.mutex)
	clear(&c.status)
	append(&c.status, line)
	sync.cond_signal(&c.unsent)
}

// client_new takes over a connection and starts its threads. nil if they
// don't start, with the connection closed.
@(private)
client_new :: proc(srv: ^Server, socket: net.TCP_Socket, peer: net.Endpoint) -> ^Client {
	context.allocator = runtime.heap_allocator()
	net.set_option(socket, .Send_Timeout, 2 * time.Second)
	c := new(Client)
	c.srv, c.socket, c.peer = srv, socket, peer
	c.joined = time.tick_now()
	c.heard = c.joined._nsec
	c.lines = make([dynamic]u8)
	c.status = make([dynamic]u8)
	c.writer = thread.create_and_start_with_poly_data(c, write_main)
	if c.writer != nil {
		c.reader = thread.create_and_start_with_poly_data(c, read_main)
		if c.reader == nil {
			finish(c)
		}
	}
	if c.reader == nil {
		client_free(c)
		return nil
	}
	return c
}

// client_free waits for c's threads, which are ending, and frees it.
@(private)
client_free :: proc(c: ^Client) {
	if c.reader != nil {
		thread.destroy(c.reader)
	}
	if c.writer != nil {
		thread.destroy(c.writer)
	}
	net.close(c.socket)
	channel.destroy(&c.channel)
	delete(c.lines)
	delete(c.status)
	free(c, runtime.heap_allocator())
}

arena_new :: proc() -> ^vmem.Arena {
	a := new(vmem.Arena, runtime.heap_allocator())
	if vmem.arena_init_growing(a) != nil {
		free(a, runtime.heap_allocator())
		return nil
	}
	return a
}

arena_free :: proc(a: ^vmem.Arena) {
	if a == nil {
		return
	}
	vmem.arena_destroy(a)
	free(a, runtime.heap_allocator())
}
