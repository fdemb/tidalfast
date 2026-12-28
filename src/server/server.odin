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
// The protocol is in protocol.odin. Nothing on it carries a token: the
// login stays in the server's session file.

import "base:runtime"
import "core:bytes"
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
	Joined, // from the accept thread: a connection on socket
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
}

Command :: struct {
	kind:     Command_Kind,
	client:   ^Client,
	socket:   net.TCP_Socket, // Joined
	peer:     net.Endpoint, // Joined
	items:    []Item, // Play, in arena
	arena:    ^vmem.Arena, // Play: holds items; the queue takes it over
	index:    int, // Play: the item to start at
	position: f64, // Play and Seek: seconds
	paused:   bool, // Play
	on:       bool, // Shuffle
	volume:   f32, // Volume
	repeat:   audio.Repeat, // Repeat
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

	mutex:     sync.Mutex, // guards the rest
	unsent:    sync.Cond, // there's something to write, or finishing
	lines:     [dynamic]u8, // the hello and errors, sent in order
	status:    [dynamic]u8, // the latest status, if it hasn't gone out
	finishing: bool, // the writer returns once it has sent what's there
}

// MAX_UNSENT bounds a client's lines, past which it's closed. It only gets
// there by sending lines the server can't read and not reading the answers.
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
	// The serials of the engine's current and next tracks, guarded by
	// mutex. The worker leaves streams for any other alone.
	wanted:    [2]u64,
	rewanted:  sync.Cond, // wanted changed, or destroy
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
	srv.inbox = make([dynamic]Command, runtime.heap_allocator())
	srv.clients = make([dynamic]^Client, runtime.heap_allocator())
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
		switch a in ep.address {
		case net.IP4_Address:
			if a == net.IP4_Any {
				ep.address = net.IP4_Loopback
			}
		case net.IP6_Address:
			if a == net.IP6_Any {
				ep.address = net.IP6_Loopback
			}
		}
		if c, dial_err := net.dial_tcp(ep); dial_err == nil {
			net.close(c)
		}
	}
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
	wanted_set(srv)
	if key := status_key(srv); key != srv.sent_key {
		srv.sent_key = key
		line := status_line(srv, context.temp_allocator)
		for c in srv.clients {
			if c.greeted {
				send_status(c, line)
			}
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
		c := client_new(srv, cmd.socket, cmd.peer)
		if c == nil {
			log.error("server: couldn't start a client's threads")
			return
		}
		append(&srv.clients, c)
		log.infof("server: a client connected from %s", net.endpoint_to_string(cmd.peer, context.temp_allocator))
	case .Hello:
		cmd.client.greeted = true
		send_status(cmd.client, status_line(srv, context.temp_allocator))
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
// that stream is tried again for as long as the engine wants it.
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
		res, again := resolve(srv, &job)
		if again > 0 {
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
// next try, or 0 if res is the answer.
@(private)
resolve :: proc(srv: ^Server, job: ^Resolve_Job) -> (res: Resolve_Result, again: time.Duration) {
	res.serial = job.serial
	s := srv.opts.session
	if s == nil {
		res.failed, res.kind = true, .Not_Logged_In
		res.detail = playback.small("Not logged in")
		return res, 0
	}
	res.arena = arena_new()
	info, refused, err := tidal.resolve_stream_flac(s, job.track, vmem.arena_allocator(res.arena))
	if refused != nil {
		log.warnf("server: stream for track %d at HI_RES_LOSSLESS failed, asking for LOSSLESS: %s", job.track, tidal.error_summary(refused, context.temp_allocator))
	}
	e, failed := err.?
	if !failed {
		res.info = info
		return res, 0
	}
	// A server fault may be about this track alone, so it isn't retried here.
	if e.kind != .Http && temporary(&e) {
		arena_free(res.arena)
		again = retry_wait(s, job.tries)
		log.warnf("server: couldn't ask for track %d's stream, trying again in %.0f s: %s", job.track, time.duration_seconds(again), tidal.error_summary(err, context.temp_allocator))
		return {}, again
	}
	log.errorf("server: stream for track %d failed: %s", job.track, tidal.error_summary(err, context.temp_allocator))
	res.failed = true
	res.kind = e.kind
	res.detail = playback.small(tidal.error_string(err, context.temp_allocator))
	if e.kind == .Lossy_Stream {
		res.codec = playback.small(tidal.error_detail(&e))
	}
	return res, 0
}

@(private)
is_wanted :: proc(srv: ^Server, serial: u64) -> bool {
	sync.guard(&srv.mutex)
	return srv.wanted[0] == serial || srv.wanted[1] == serial
}

// resolve_pause waits for d, or until the engine wants other tracks or
// destroy. It says whether it waited for all of d.
@(private)
resolve_pause :: proc(srv: ^Server, serial: u64, d: time.Duration) -> bool {
	deadline := time.tick_add(time.tick_now(), d)
	sync.guard(&srv.mutex)
	before := srv.wanted
	for !sync.atomic_load(&srv.stopping) {
		// serial may have gone while its request was under way.
		if srv.wanted != before || (before[0] != serial && before[1] != serial) {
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

// MAX_LINE bounds a command, a Play with its whole queue included.
MAX_LINE :: 16 << 20

// read_main is a client's reader: each line it sends is a command, the
// first one a hello.
@(private)
read_main :: proc(c: ^Client) {
	context.logger = c.srv.logger
	read_lines(c)
	// Its writer may still have an error to send. Wait for that here, so
	// that a client that doesn't take it holds up nobody else.
	{
		sync.guard(&c.mutex)
		c.finishing = true
		sync.cond_signal(&c.unsent)
	}
	thread.join(c.writer)
	push(c.srv, {kind = .Gone, client = c})
}

// read_lines returns when the connection ends or has to be closed.
@(private)
read_lines :: proc(c: ^Client) {
	buf := make([dynamic]u8)
	defer delete(buf)
	chunk: [16 << 10]u8
	scanned := 0 // no line ends in buf before this
	greeted := false
	for {
		n, err := net.recv_tcp(c.socket, chunk[:])
		if err != nil || n == 0 {
			return
		}
		append(&buf, ..chunk[:n])
		start := 0
		for {
			nl := bytes.index_byte(buf[scanned:], '\n')
			end := scanned + nl if nl >= 0 else len(buf)
			if end - start > MAX_LINE {
				log.warn("server: a client sent a line too long, closing it")
				send(c, error_line("That line is too long.", context.temp_allocator))
				return
			}
			if nl < 0 {
				break
			}
			line := string(buf[start:end])
			start = end + 1
			scanned = start
			if greeted && strings.trim_space(line) == "" {
				continue
			}
			cmd, problem := parse_command(line)
			if problem == "" && !greeted && cmd.kind != .Hello {
				arena_free(cmd.arena)
				problem = HELLO_FIRST
			}
			if problem != "" {
				log.warn("server: a client sent a line that isn't a command it can take")
				send(c, error_line(problem, context.temp_allocator))
				// Not one of ours: a browser on this machine sending an
				// HTTP request with commands in its body, for one.
				if !greeted {
					return
				}
			} else {
				greeted = true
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
					return
				}
				sync.cond_wait(&c.unsent, &c.mutex)
			}
			append(&out, ..c.lines[:])
			append(&out, ..c.status[:])
			clear(&c.lines)
			clear(&c.status)
		}
		if _, err := net.send_tcp(c.socket, out[:]); err != nil {
			net.shutdown(c.socket, .Both)
			return
		}
	}
}

// send leaves line for c's writer, after any others.
@(private)
send :: proc(c: ^Client, line: string) {
	sync.guard(&c.mutex)
	if len(c.lines) + len(line) > MAX_UNSENT {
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
	c.lines = make([dynamic]u8)
	c.status = make([dynamic]u8)
	send(c, hello_line(srv, context.temp_allocator))
	c.writer = thread.create_and_start_with_poly_data(c, write_main)
	if c.writer != nil {
		c.reader = thread.create_and_start_with_poly_data(c, read_main)
		if c.reader == nil {
			sync.guard(&c.mutex)
			c.finishing = true
			sync.cond_signal(&c.unsent)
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
