package server

// The server's login: a TIDAL session whose tokens are kept in a file. Each
// token refresh writes the file again, since TIDAL may hand out a new
// refresh token with it and stop taking the old one.

import "core:fmt"
import "core:log"
import "core:sync"
import "core:time"

import "../tidal"

Login :: struct {
	session:  ^tidal.Session,
	path:     string,
	stopping: bool, // atomic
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
	for tries := 0; !sync.atomic_load(&l.stopping); tries += 1 {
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
		if sync.atomic_load(&l.stopping) {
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
login_sleep :: proc(l: ^Login, d: time.Duration) {
	deadline := time.tick_add(time.tick_now(), d)
	for {
		gen := sync.atomic_load(&wake_gen)
		left := time.tick_diff(time.tick_now(), deadline)
		if left <= 0 || sync.atomic_load(&l.stopping) {
			return
		}
		sync.futex_wait_with_timeout(&wake_gen, u32(gen), left)
	}
}

@(private = "file")
login_changed :: proc(s: ^tidal.Session, data: rawptr) {
	l := (^Login)(data)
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
