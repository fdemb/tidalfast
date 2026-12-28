package server

// A headless player that other devices on the network control: it plays
// the queue a client sends it, streaming from TIDAL with its own login, and
// tells every connected client what it plays. src/playback runs the queue,
// as in the app.
//
// Threads: the main loop (run) owns the engine, the queue and the client
// list. An accept thread takes connections, a reader thread per client turns
// its lines into Commands for the inbox, and a worker resolves streams. Each
// of them, and the player, wakes the main loop through wake_gen, which
// sleeps otherwise, so an idle server uses no CPU.
//
// The protocol is in protocol.odin. Nothing on it carries a token: the
// login stays in the server's session file.

import "base:runtime"
import "core:log"
import vmem "core:mem/virtual"
import "core:net"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

import "../audio"
import "../jobs"
import "../playback"
import "../tidal"

Options :: struct {
	name:        string, // what clients show for this server
	listen:      net.Endpoint,
	session:     ^tidal.Session, // logged in; nil with fake
	fake:        bool, // sine tones in place of TIDAL's streams
	null_output: bool, // play to the silent null device
	volume:      f32,
	capture:     string, // TIDALFAST_AUDIO_CAPTURE: record what reaches the device
}

// Item is a queue entry with what clients show for it.
Item :: struct {
	id:                   i64,
	title, artist, album: string,
	cover:                string, // TIDAL's image id
	seconds:              int,
	album_id:             i64,
	track_num:            int,
}

Command_Kind :: enum u8 {
	Joined, // from the accept thread: client connected
	Gone, // from its reader: client disconnected
	Unreadable, // from its reader: a line that isn't a command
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
}

Command :: struct {
	kind:     Command_Kind,
	client:   ^Client,
	items:    []Item, // Play, in arena
	arena:    ^vmem.Arena, // Play: holds items; the queue takes it over
	index:    int, // Play: the item to start at
	position: f64, // Play and Seek: seconds
	paused:   bool, // Play
	on:       bool, // Shuffle
	volume:   f32, // Volume
	repeat:   audio.Repeat, // Repeat
}

Client :: struct {
	srv:    ^Server,
	socket: net.TCP_Socket,
	peer:   net.Endpoint,
	thread: ^thread.Thread,
}

Resolve_Job :: struct {
	serial: u64,
	track:  i64,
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
	port:      int, // the port it listens on, which listen may have left to the system

	// The queue: items beside the engine's entries and order, all in arena.
	arena:     ^vmem.Arena,
	items:     []Item,
	volume:    f32,
	sent_key:  u64, // the last status sent to every client

	listener:  net.TCP_Socket,
	acceptor:  ^thread.Thread,
	worker:    ^thread.Thread,
	clients:   [dynamic]^Client, // the main loop's
	mutex:     sync.Mutex,
	inbox:     [dynamic]Command, // guarded by mutex
	resolves:  jobs.Queue(Resolve_Job, 8),
	results:   jobs.Queue(Resolve_Result, 8),
	stopping:  bool, // atomic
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
	srv.logger = context.logger
	srv.listener = listener
	if ep, e := net.bound_endpoint(listener); e == nil {
		srv.port = ep.port
	}
	srv.volume = clamp(opts.volume, 0, 1)
	srv.inbox = make([dynamic]Command)
	srv.clients = make([dynamic]^Client)
	e := &srv.engine
	e.index = -1
	e.fake = opts.fake
	e.hooks = {user = srv, want = want, title = title}
	e.player = audio.create(wake, srv.volume, opts.capture, null_output = opts.null_output)
	srv.worker = thread.create_and_start_with_poly_data(srv, resolve_main)
	srv.acceptor = thread.create_and_start_with_poly_data(srv, accept_main)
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
	// accept() doesn't return for a closed socket everywhere; a connection
	// of our own ends it.
	if c, err := net.dial_tcp(net.Endpoint{address = net.IP4_Loopback, port = srv.port}); err == nil {
		net.close(c)
	}
	thread.join(srv.acceptor)
	thread.destroy(srv.acceptor)
	net.close(srv.listener)
	jobs.stop(&srv.resolves)
	jobs.stop(&srv.results)
	thread.join(srv.worker)
	thread.destroy(srv.worker)
	for {
		res, ok := jobs.try_pop(&srv.results)
		if !ok {
			break
		}
		arena_free(res.arena)
	}
	// Commands still in the inbox may name clients joined since; take them
	// in so each one is closed once.
	for cmd in take_inbox(srv) {
		#partial switch cmd.kind {
		case .Joined:
			append(&srv.clients, cmd.client)
		case .Gone:
			if i, found := slice.linear_search(srv.clients[:], cmd.client); found {
				unordered_remove(&srv.clients, i)
			}
			client_free(cmd.client)
		}
		arena_free(cmd.arena)
	}
	for c in srv.clients {
		net.shutdown(c.socket, .Both)
	}
	for c in srv.clients {
		client_free(c)
	}
	delete(srv.clients)
	delete(srv.inbox)
	audio.destroy(srv.engine.player)
	playback.release(&srv.engine)
	arena_free(srv.arena)
	delete(srv.opts.name)
	free(srv)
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
		sync.futex_wait(&wake_gen, u32(gen))
	}
}

// step takes in the commands, the resolved streams and the player's
// status, and tells the clients if what they show changed.
step :: proc(srv: ^Server) {
	for &cmd in take_inbox(srv) {
		apply(srv, &cmd)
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
	playback.observe(&srv.engine, audio.status(srv.engine.player))
	if key := status_key(srv); key != srv.sent_key {
		srv.sent_key = key
		line := status_line(srv, context.temp_allocator)
		for c in srv.clients {
			send(c, line)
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

@(private)
apply :: proc(srv: ^Server, cmd: ^Command) {
	e := &srv.engine
	switch cmd.kind {
	case .Joined:
		append(&srv.clients, cmd.client)
		log.infof("server: a client connected from %s", net.endpoint_to_string(cmd.client.peer, context.temp_allocator))
		send(cmd.client, hello_line(srv, context.temp_allocator))
		send(cmd.client, status_line(srv, context.temp_allocator))
	case .Unreadable:
		send(cmd.client, error_line("That line isn't a command the server knows. Each command is one JSON object on one line.", context.temp_allocator))
	case .Gone:
		if i, found := slice.linear_search(srv.clients[:], cmd.client); found {
			unordered_remove(&srv.clients, i)
		}
		log.info("server: a client disconnected")
		client_free(cmd.client)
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
			playback.reorder(e, {e.index})
			playback.drop_next(e)
		}
	case .Repeat:
		e.repeat = cmd.repeat
		playback.drop_next(e)
	case .Stop:
		playback.reset(e)
		arena_free(srv.arena)
		srv.arena, srv.items = nil, nil
	}
}

// queue_take makes a Play command's items the queue and starts at its
// index, from its position, paused if it says so.
@(private)
queue_take :: proc(srv: ^Server, cmd: ^Command) {
	e := &srv.engine
	n := len(cmd.items)
	if cmd.index < 0 || cmd.index >= n {
		arena_free(cmd.arena)
		cmd.arena = nil
		return
	}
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
		e.entries[i] = {id = it.id, album_id = it.album_id, track_num = it.track_num, seconds = it.seconds}
	}
	e.queue_gen += 1
	playback.reorder(e, {cmd.index})
	// Positions are in samples at the track's rate, which comes with its
	// stream; stream_resolved scales this one to it.
	RATE :: 44100
	playback.start(e, cmd.index, i64(max(cmd.position, 0) * RATE), cmd.paused)
	if e.cur.serial != 0 && !e.cur.resolved {
		e.cur.rate = RATE
	}
}

@(private)
want :: proc(user: rawptr, e: ^playback.Engine, t: ^playback.Track) {
	srv := (^Server)(user)
	if e.fake {
		return
	}
	if !jobs.push(&srv.resolves, Resolve_Job{serial = t.serial, track = t.track}) {
		log.warnf("server: too many streams waiting, track %d not asked for", t.track)
	}
}

@(private)
title :: proc(user: rawptr, e: ^playback.Engine, i: int) -> string {
	srv := (^Server)(user)
	return srv.items[i].title if i >= 0 && i < len(srv.items) else ""
}

// resolve_main is the worker: it asks TIDAL for each stream the engine
// wants. While TIDAL rate-limits the login it waits for the backoff to end
// rather than failing every track in the queue.
@(private)
resolve_main :: proc(srv: ^Server) {
	context.logger = srv.logger
	for {
		job, _, ok := jobs.pop_wait(&srv.resolves)
		if !ok {
			return
		}
		res := Resolve_Result{serial = job.serial}
		if srv.opts.session == nil {
			res.failed, res.kind = true, .Not_Logged_In
			res.detail = playback.small("Not logged in")
		}
		for !res.failed {
			res.arena = arena_new()
			info, refused, err := tidal.resolve_stream_flac(srv.opts.session, job.track, vmem.arena_allocator(res.arena))
			if refused != nil {
				log.warnf("server: stream for track %d at HI_RES_LOSSLESS failed, asking for LOSSLESS: %s", job.track, tidal.error_summary(refused, context.temp_allocator))
			}
			e, failed := err.?
			if failed && e.kind == .Backing_Off && !sync.atomic_load(&srv.stopping) {
				arena_free(res.arena)
				wait := max(tidal.backoff_remaining(srv.opts.session), 1)
				log.warnf("server: TIDAL asked to slow down, waiting %.0f s", wait)
				if jobs.sleep(&srv.resolves, time.Duration(wait * f64(time.Second))) {
					jobs.done(&srv.resolves)
					return
				}
				continue
			}
			if failed {
				log.errorf("server: stream for track %d failed: %s", job.track, tidal.error_summary(err, context.temp_allocator))
				res.failed = true
				res.kind = e.kind
				res.detail = playback.small(tidal.error_string(err, context.temp_allocator))
				if e.kind == .Lossy_Stream {
					res.codec = playback.small(tidal.error_detail(&e))
				}
			} else {
				res.info = info
			}
			break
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
		// A client that stops reading mustn't hold up the others.
		net.set_option(sock, .Send_Timeout, 2 * time.Second)
		c := new(Client)
		c^ = {srv = srv, socket = sock, peer = peer}
		c.thread = thread.create_and_start_with_poly_data(c, read_main)
		push(srv, {kind = .Joined, client = c})
	}
}

// MAX_LINE bounds a command, a Play with its whole queue included.
MAX_LINE :: 16 << 20

// read_main is a client's reader: each line it sends is a command.
@(private)
read_main :: proc(c: ^Client) {
	context.logger = c.srv.logger
	buf := make([dynamic]u8)
	defer delete(buf)
	chunk: [16 << 10]u8
	reading: for {
		n, err := net.recv_tcp(c.socket, chunk[:])
		if err != nil || n == 0 {
			break
		}
		append(&buf, ..chunk[:n])
		start := 0
		for {
			nl, found := slice.linear_search(buf[start:], '\n')
			if !found {
				break
			}
			line := string(buf[start:][:nl])
			start += nl + 1
			if strings.trim_space(line) == "" {
				continue
			}
			if cmd, ok := parse_command(line); ok {
				cmd.client = c
				push(c.srv, cmd)
			} else {
				log.warn("server: a client sent a line that isn't a command")
				push(c.srv, {kind = .Unreadable, client = c})
			}
			free_all(context.temp_allocator)
		}
		remove_range(&buf, 0, start)
		if len(buf) > MAX_LINE {
			log.warn("server: a client sent a line too long, closing it")
			break reading
		}
	}
	push(c.srv, {kind = .Gone, client = c})
}

// send writes line to c. One that fails is shut down, and its reader then
// says it's gone.
@(private)
send :: proc(c: ^Client, line: string) {
	if _, err := net.send_tcp(c.socket, transmute([]u8)line); err != nil {
		net.shutdown(c.socket, .Both)
	}
}

@(private)
client_free :: proc(c: ^Client) {
	thread.join(c.thread)
	thread.destroy(c.thread)
	net.close(c.socket)
	free(c)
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
