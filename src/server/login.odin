package server

// The server's login: a TIDAL session whose tokens are kept in a file. Each
// token refresh writes the file again, since TIDAL may hand out a new
// refresh token with it and stop taking the old one.
//
// For the same reason the login is never one a client has too. Of two
// holders of one refresh token, the first to refresh it could log the other
// out. So a client that gives the server a login has the user log in once
// more, for the server alone: the server makes the address to open, and gets
// back the one TIDAL ends on, whose code is worth nothing without the
// verifier the server kept.
//
// A thread of the server's (login_main) loads the login, finishes one, and
// logs out. The main loop only leaves it the next thing to do.

import "base:runtime"
import "core:crypto"
import "core:fmt"
import "core:log"
import "core:os"
import "core:strings"
import "core:sync"
import "core:time"

import "../playback"
import "../tidal"

Login :: struct {
	session:   ^tidal.Session,
	path:      string,
	stopping:  bool, // atomic
	cancelled: bool, // atomic: login_load gives up, for a logout
	file:      sync.Mutex, // held while the file is written or removed

	mutex:     sync.Mutex, // guards the rest
	asked:     sync.Cond, // there's something to do, or stopping
	state:     Login_State,
	name:      playback.Small, // whose login it is
	message:   string, // why there's none, one of protocol.odin's fixed texts
	job:       Login_Job,
	redirect:  string, // Finish's, on the heap
	began:     bool, // the verifier is for an address a client got
}

Login_State :: enum u8 {
	None,
	Checking,
	In,
}

Login_Job :: enum u8 {
	None,
	Load,
	Finish,
	Logout,
}

Login_Result :: enum {
	Ok,
	Stopped, // by login_stop
	Not_Logged_In, // no login in the file, or TIDAL refused it
	Failed, // anything else, see the error
}

// The wait between tries doubles from RETRY_FIRST up to RETRY_LAST.
RETRY_FIRST :: 1 * time.Second
RETRY_LAST :: 60 * time.Second

// login_load logs l.session in from l.path and saves its tokens there from
// then on. While TIDAL can't be reached, as when the machine starts before
// its network, it tries again until login_stop. l has to outlive the session.
login_load :: proc(l: ^Login) -> (result: Login_Result, err: tidal.Error) {
	s := l.session
	s.on_auth_change = login_changed
	s.on_auth_change_data = l
	for tries := 0; !login_over(l); tries += 1 {
		if a := tidal.session_auth(s, context.temp_allocator); a.access_token != "" {
			// An earlier try read the file, and may have refreshed the
			// tokens since. The session's are the latest even if writing
			// them failed.
			err = tidal.load_oauth_session(s, a.token_type, a.access_token, a.refresh_token, a.expiry_time, a.is_pkce)
		} else {
			err = tidal.session_load_file(s, l.path)
		}
		e, failed := err.?
		if !failed {
			return .Ok, nil
		}
		if login_over(l) {
			break
		}
		if login_refused(&e) {
			return .Not_Logged_In, err
		}
		if !temporary(&e) {
			return .Failed, err
		}
		wait := retry_wait(s, tries)
		log.warnf("server: couldn't log in to TIDAL, trying again in %.0f s: %s", time.duration_seconds(wait), tidal.error_summary(err, context.temp_allocator))
		login_sleep(l, wait)
		free_all(context.temp_allocator)
	}
	return .Stopped, nil
}

// login_stop makes login_load return. It's safe from any thread and from a
// signal handler.
login_stop :: proc "contextless" (l: ^Login) {
	sync.atomic_store(&l.stopping, true)
	sync.atomic_store(&l.session.abort, true)
	wake()
}

@(private = "file")
login_over :: proc(l: ^Login) -> bool {
	return sync.atomic_load(&l.stopping) || sync.atomic_load(&l.cancelled)
}

@(private = "file")
login_sleep :: proc(l: ^Login, d: time.Duration) {
	deadline := time.tick_add(time.tick_now(), d)
	for {
		gen := sync.atomic_load(&wake_gen)
		left := time.tick_diff(time.tick_now(), deadline)
		if left <= 0 || login_over(l) {
			return
		}
		sync.futex_wait_with_timeout(&wake_gen, u32(gen), left)
	}
}

@(private = "file")
login_changed :: proc(s: ^tidal.Session, data: rawptr) {
	l := (^Login)(data)
	sync.guard(&l.file)
	// A logout cleared it and removed the file.
	if tidal.session_auth(s, context.temp_allocator).access_token == "" {
		return
	}
	if err := tidal.session_write_file(s, l.path); err != nil {
		log.errorf("server: couldn't save the login: %s", tidal.error_summary(err, context.temp_allocator))
	}
}

@(private = "file")
login_refused :: proc(e: ^tidal.Api_Error) -> bool {
	#partial switch e.kind {
	case .Io, .Authentication, .Not_Logged_In, .Invalid_Argument:
		return true
	case .Bad_Response:
		return e.status == 0 // the file isn't a login
	case .Http:
		return e.status == 401
	}
	return false
}

// temporary says whether a request that failed with e may work later with
// nothing changed here: TIDAL couldn't be reached, had a fault, or asked to
// slow down.
@(private)
temporary :: proc(e: ^tidal.Api_Error) -> bool {
	#partial switch e.kind {
	case .Network, .Timeout, .Backing_Off, .Too_Many_Requests, .Abuse_Detected, .Refresh_Failed:
		return true
	case .Http:
		return e.status >= 500
	}
	return false
}

// retry_wait is how long to wait after tries failed tries before this one.
// It's at least what's left of the session's backoff, up to RETRY_LAST.
@(private)
retry_wait :: proc(s: ^tidal.Session, tries: int) -> time.Duration {
	wait := RETRY_FIRST << uint(min(tries, 6))
	backoff := time.Duration(tidal.backoff_remaining(s) * f64(time.Second))
	return min(max(wait, backoff), RETRY_LAST)
}

// login_main is the server's login thread.
@(private)
login_main :: proc(srv: ^Server) {
	context.logger = srv.logger
	l := srv.opts.login
	for {
		job := Login_Job.None
		redirect := ""
		{
			sync.guard(&l.mutex)
			for l.job == .None && !sync.atomic_load(&l.stopping) {
				sync.cond_wait(&l.asked, &l.mutex)
			}
			if sync.atomic_load(&l.stopping) {
				return
			}
			job, redirect = l.job, l.redirect
			l.job, l.redirect = .None, ""
			// Set with a Logout, which is under way now.
			if job == .Logout && sync.atomic_exchange(&l.cancelled, false) {
				tidal.session_abort(l.session, false)
			}
		}
		switch job {
		case .None:
		case .Load:
			login_run_load(srv, l)
		case .Finish:
			login_run_finish(srv, l, redirect)
		case .Logout:
			// The state first, so the worker holds the tracks whose requests
			// the clearing cancels.
			login_set(srv, .None, "")
			tidal.session_clear_auth(l.session)
			sync.guard(&l.file)
			if err := os.remove(l.path); err != nil && err != .Not_Exist {
				log.errorf("server: couldn't remove the login: %v", err)
				login_set(srv, .None, LOGIN_KEPT)
			} else {
				log.info("server: logged out of TIDAL")
			}
		}
		login_text_free(redirect)
		free_all(context.temp_allocator)
	}
}

@(private = "file")
login_run_load :: proc(srv: ^Server, l: ^Login) {
	login_set(srv, .Checking, "")
	result, err := login_load(l)
	switch result {
	case .Ok:
		login_set(srv, .In, "")
	case .Stopped:
	case .Not_Logged_In:
		e, _ := err.?
		login_set(srv, .None, "" if e.kind == .Io else LOGIN_LOST)
		log.warnf("server: not logged in to TIDAL (%s)", tidal.error_summary(err, context.temp_allocator))
	case .Failed:
		login_set(srv, .None, LOGIN_FAILED)
		log.errorf("server: couldn't log in to TIDAL (%s)", tidal.error_summary(err, context.temp_allocator))
	}
}

@(private = "file")
login_run_finish :: proc(srv: ^Server, l: ^Login, redirect: string) {
	login_set(srv, .Checking, "")
	s := l.session
	s.on_auth_change, s.on_auth_change_data = login_changed, l
	tidal.session_clear_auth(s) // what a refused login left
	err := tidal.login_pkce_complete(s, redirect)
	e, failed := err.?
	if !failed {
		login_set(srv, .In, "")
		log.info("server: logged in to TIDAL")
		return
	}
	log.errorf("server: the login failed (%s)", tidal.error_summary(err, context.temp_allocator))
	if tidal.session_auth(s, context.temp_allocator).access_token != "" && temporary(&e) {
		// TIDAL gave the tokens and then couldn't say whose they are. The
		// code is used up, so keep them and ask again.
		login_changed(s, l)
		login_run_load(srv, l)
		return
	}
	tidal.session_clear_auth(s)
	why := LOGIN_FAILED
	#partial switch e.kind {
	case .Invalid_Argument:
		why = LOGIN_ADDRESS
	case .Authentication:
		why = LOGIN_REFUSED
	case .Network, .Timeout:
		why = LOGIN_NETWORK
	case .Too_Many_Requests, .Abuse_Detected, .Backing_Off:
		why = LOGIN_LIMIT
	case .Cancelled:
		why = ""
	}
	login_set(srv, .None, why)
}

@(private)
login_set :: proc(srv: ^Server, state: Login_State, message: string) {
	l := srv.opts.login
	name: playback.Small
	if state == .In {
		if u, ok := tidal.session_user(l.session, context.temp_allocator); ok {
			name = playback.small(strings.trim_space(strings.concatenate({u.first_name, " ", u.last_name}, context.temp_allocator)))
		}
	}
	sync.lock(&l.mutex)
	l.state, l.name, l.message = state, name, message
	sync.unlock(&l.mutex)
	// The worker holds its tracks for a login.
	sync.guard(&srv.mutex)
	srv.logins += 1
	sync.cond_broadcast(&srv.rewanted)
	wake()
}

@(private)
login_state :: proc(srv: ^Server) -> Login_State {
	l := srv.opts.login
	if l == nil {
		return .In if srv.opts.fake || srv.opts.session != nil else .None
	}
	sync.guard(&l.mutex)
	return l.state
}

@(private)
login_text_free :: proc(s: string) {
	crypto.zero_explicit(raw_data(s), len(s))
	delete(s, runtime.heap_allocator())
}

// login_begin, login_finish and login_out are the main loop's, for the
// commands of the same names.

@(private)
login_begin :: proc(srv: ^Server, cmd: ^Command) -> (problem: string) {
	l := srv.opts.login
	if l == nil {
		return LOGIN_NOT_TAKEN
	}
	sync.guard(&l.mutex)
	if l.state != .None || l.job != .None {
		return LOGIN_THERE
	}
	// One verifier per address, so an address someone saw is good for one
	// login at most.
	verifier, client := tidal.pkce_new_state(context.temp_allocator)
	tidal.session_set_pkce_state(l.session, verifier, client)
	l.began = true
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"type":"login_url"`)
	write_id(&b, cmd.id)
	strings.write_string(&b, `,"url":`)
	write_json_string(&b, tidal.pkce_login_url(l.session, context.temp_allocator))
	strings.write_string(&b, "}\n")
	send(cmd.client, strings.to_string(b))
	return ""
}

@(private)
login_finish :: proc(srv: ^Server, cmd: ^Command) -> (problem: string) {
	l := srv.opts.login
	if l == nil {
		return LOGIN_NOT_TAKEN
	}
	sync.guard(&l.mutex)
	if l.state != .None || l.job != .None {
		return LOGIN_THERE
	}
	if !l.began {
		return "Ask for the login's address with login_begin first."
	}
	l.began = false
	l.job = .Finish
	l.redirect = strings.clone(cmd.text, runtime.heap_allocator())
	sync.cond_signal(&l.asked)
	return ""
}

@(private)
login_out :: proc(srv: ^Server) -> (problem: string) {
	l := srv.opts.login
	if l == nil {
		return LOGIN_NOT_TAKEN
	}
	sync.guard(&l.mutex)
	l.job = .Logout
	if l.state == .Checking {
		sync.atomic_store(&l.cancelled, true)
		tidal.session_abort(l.session, true)
	}
	sync.cond_signal(&l.asked)
	wake()
	return ""
}

// login_lost is the worker finding out that TIDAL ended the login, unless
// that's about one before the logins the worker saw.
@(private)
login_lost :: proc(srv: ^Server) {
	if srv.opts.login != nil && login_state(srv) == .In {
		login_set(srv, .None, LOGIN_LOST)
	}
}

// login_error_text says in fixed words why a login didn't work, with
// nothing the server or the user sent in it.
login_error_text :: proc(err: tidal.Error, allocator := context.allocator) -> string {
	e, _ := err.?
	why := "TIDAL couldn't complete it"
	#partial switch e.kind {
	case .Invalid_Argument:
		why = "that isn't the address of TIDAL's \"Oops\" page. Copy the whole address and try again"
	case .Authentication:
		why = "TIDAL didn't accept it. Run login again for a new address"
	case .Network, .Timeout:
		why = "TIDAL couldn't be reached"
	case .Too_Many_Requests, .Abuse_Detected, .Backing_Off:
		why = "TIDAL asked to slow down. Try again later"
	}
	return fmt.aprintf("%s (%s)", why, tidal.error_summary(err, context.temp_allocator), allocator = allocator)
}
