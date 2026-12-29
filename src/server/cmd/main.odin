// tidalfast-server: plays TIDAL on this machine for TIDALfast on other
// devices. See docs/server.md.
package main

import "core:c/libc"
import "core:fmt"
import "core:log"
import "core:math/rand"
import "core:net"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:sync"

import server ".."
import "../../discovery"
import "../../tidal"

USAGE :: `usage: tidalfast-server login [-state=DIR]
       tidalfast-server run [-name=NAME] [-listen=ADDR:PORT] [-state=DIR] [-volume=0..1]
                           [-no-announce] [-fake] [-null]

login   logs in to TIDAL in a browser on any device and keeps the login in
        DIR/session.json, readable only by you
run     plays what TIDALfast on another device sends it

-listen   where to take connections, 127.0.0.1:7700 by default; 0.0.0.0:7700
          for the whole network. Anyone who reaches the port can control
          playback, though no login ever goes over it
-name     what TIDALfast shows for this server, the host name by default
-no-announce  don't make the server known on the network over mDNS. One that
          listens on 127.0.0.1 never does
-state    where the login is kept (default: ` + "$XDG_STATE_HOME/tidalfast-server" + `)
-fake     play sine tones for any track, without a login
-null     play to a silent device that keeps real time`

DEFAULT_PORT :: 7700

COMMIT :: #config(TIDALFAST_COMMIT, "unknown") // build.py sets it

Args :: struct {
	command: string,
	name:    string,
	listen:  string,
	state:   string,
	api:     string,
	volume:  f32,
	fake:    bool,
	null:    bool,
	quiet:   bool, // -no-announce
}

main :: proc() {
	context.logger = log.create_console_logger(.Info, {.Level, .Terminal_Color})
	args, ok := parse_args(os.args[1:])
	if !ok {
		fmt.eprintln(USAGE)
		os.exit(2)
	}
	switch args.command {
	case "login":
		os.exit(login(&args))
	case "run":
		os.exit(serve(&args))
	}
	fmt.eprintln(USAGE)
	os.exit(2)
}

parse_args :: proc(list: []string) -> (a: Args, ok: bool) {
	if len(list) == 0 {
		return {}, false
	}
	a.command = list[0]
	a.volume = 1
	a.listen = fmt.tprintf("127.0.0.1:%d", DEFAULT_PORT)
	for arg in list[1:] {
		key, _, value := strings.partition(strings.trim_left(arg, "-"), "=")
		switch key {
		case "name":
			a.name = value
		case "listen":
			a.listen = value
		case "state":
			a.state = value
		case "api":
			a.api = value
		case "volume":
			v, vok := strconv.parse_f32(value)
			if !vok {
				return {}, false
			}
			a.volume = clamp(v, 0, 1)
		case "fake":
			a.fake = true
		case "null":
			a.null = true
		case "no-announce":
			a.quiet = true
		case:
			return {}, false
		}
	}
	if a.state == "" {
		a.state = state_dir()
	}
	if a.name == "" {
		a.name = host_name()
	}
	return a, a.state != ""
}

// state_dir is where the login is kept when -state doesn't say.
state_dir :: proc() -> string {
	when ODIN_OS == .Windows {
		base := os.get_env("LOCALAPPDATA", context.temp_allocator)
	} else when ODIN_OS == .Darwin {
		home := os.get_env("HOME", context.temp_allocator)
		base := join({home, "Library", "Application Support"}) if home != "" else ""
	} else {
		base := os.get_env("XDG_STATE_HOME", context.temp_allocator)
		if base == "" {
			if home := os.get_env("HOME", context.temp_allocator); home != "" {
				base = join({home, ".local", "state"})
			}
		}
	}
	if base == "" {
		return ""
	}
	return join({base, "tidalfast-server"})
}

join :: proc(parts: []string) -> string {
	path, _ := filepath.join(parts, context.temp_allocator)
	return path
}

host_name :: proc() -> string {
	for key in ([]string{"TIDALFAST_SERVER_NAME", "COMPUTERNAME", "HOSTNAME"}) {
		if v := os.get_env(key, context.temp_allocator); v != "" {
			return v
		}
	}
	when ODIN_OS == .Linux {
		if data, err := os.read_entire_file("/etc/hostname", context.temp_allocator); err == nil {
			if name := strings.trim_space(string(data)); name != "" {
				return name
			}
		}
	}
	return "TIDALfast server"
}

session_path :: proc(a: ^Args) -> string {
	return join({a.state, "session.json"})
}

// open_session makes the session, pointed at -api when a debug build is
// given one on this machine.
open_session :: proc(a: ^Args) -> (s: ^tidal.Session, ok: bool) {
	s = tidal.session_create()
	if a.api != "" {
		when !ODIN_DEBUG {
			fmt.eprintln("tidalfast-server: release builds don't take -api")
			tidal.session_destroy(s)
			return nil, false
		} else {
			if !tidal.is_loopback_url(a.api) {
				fmt.eprintln("tidalfast-server: -api must be an http(s) URL on 127.0.0.1, ::1 or localhost")
				tidal.session_destroy(s)
				return nil, false
			}
			tidal.session_point_at(s, a.api)
		}
	}
	return s, true
}

make_state_dir :: proc(a: ^Args) -> os.Error {
	err := os.make_directory_all(a.state, {.Read_User, .Write_User, .Execute_User})
	return nil if err == .Exist else err
}

ID_LEN :: 16

// server_id is what TIDALfast knows this server by when its name or address
// changes. It's made on the first run and kept in DIR/server-id.
server_id :: proc(a: ^Args) -> string {
	path := join({a.state, "server-id"})
	if data, err := os.read_entire_file(path, context.temp_allocator); err == nil {
		id := strings.trim_space(string(data))
		if len(id) == ID_LEN && strings.trim_left(id, "0123456789abcdef") == "" {
			return id
		}
	}
	id := fmt.tprintf("%016x", rand.uint64())
	err := make_state_dir(a)
	if err == nil {
		err = os.write_entire_file(path, transmute([]u8)id)
	}
	if err != nil {
		log.warnf("server: couldn't write %s (%v), so its id lasts until it stops", path, err)
	}
	return id
}

login :: proc(a: ^Args) -> int {
	s, ok := open_session(a)
	if !ok {
		return 2
	}
	defer tidal.session_destroy(s)
	if err := make_state_dir(a); err != nil {
		fmt.eprintfln("tidalfast-server: can't make %s: %v", a.state, err)
		return 1
	}
	fmt.println("Open this address in a browser on any device and log in to TIDAL:\n")
	fmt.println(tidal.pkce_login_url(s, context.temp_allocator))
	fmt.println("\nTIDAL then shows a page that says \"Oops\". Copy that page's whole address from the")
	fmt.println("browser's address bar and paste it here.\n")
	redirect := os.get_env("TIDALFAST_PKCE_REDIRECT", context.temp_allocator) when ODIN_DEBUG else ""
	if redirect == "" {
		redirect = tidal.default_read_line("Address: ", context.temp_allocator)
	}
	if err := tidal.login_pkce_complete(s, strings.trim_space(redirect)); err != nil {
		fmt.eprintln("tidalfast-server: the login failed:", server.login_error_text(err, context.temp_allocator))
		return 1
	}
	if err := tidal.session_write_file(s, session_path(a)); err != nil {
		fmt.eprintfln("tidalfast-server: couldn't write the login to %s (%s)", session_path(a), tidal.error_summary(err, context.temp_allocator))
		return 1
	}
	fmt.printfln("Logged in. The login is in %s.", session_path(a))
	return 0
}

// What the signal handler stops: the login while it loads, then the server.
// All atomic.
loading: ^server.Login
running: ^server.Server
stopped: bool

on_signal :: proc "c" (sig: i32) {
	sync.atomic_store(&stopped, true)
	if l := sync.atomic_load(&loading); l != nil {
		server.login_stop(l)
	}
	if srv := sync.atomic_load(&running); srv != nil {
		server.stop(srv)
	}
}

serve :: proc(a: ^Args) -> int {
	ep, ok := net.parse_endpoint(a.listen)
	if !ok {
		fmt.eprintln("tidalfast-server: -listen wants an address and a port, such as 0.0.0.0:7700")
		return 2
	}
	opts := server.Options {
		name        = a.name,
		id          = server_id(a),
		announce    = !a.quiet,
		mdns        = discovery.options_from_env(),
		listen      = ep,
		fake        = a.fake,
		null_output = a.null || os.get_env("TIDALFAST_AUDIO_NULL", context.temp_allocator) != "",
		volume      = a.volume,
		capture     = os.get_env("TIDALFAST_AUDIO_CAPTURE", context.temp_allocator),
	}
	libc.signal(libc.SIGINT, on_signal)
	libc.signal(libc.SIGTERM, on_signal)
	log.infof("server: tidalfast-server at commit %s", COMMIT)
	saved := server.Login {
		path = strings.clone(session_path(a)),
	}
	defer delete(saved.path)
	if !a.fake {
		s, sok := open_session(a)
		if !sok {
			return 2
		}
		saved.session = s
		sync.atomic_store(&loading, &saved)
		if sync.atomic_load(&stopped) {
			server.login_stop(&saved)
		}
		result, err := server.login_load(&saved)
		sync.atomic_store(&loading, nil)
		if result != .Ok {
			#partial switch result {
			case .Stopped:
				log.info("server: stopped")
			case .Not_Logged_In:
				fmt.eprintfln("tidalfast-server: not logged in (%s). Run: tidalfast-server login", tidal.error_summary(err, context.temp_allocator))
			case .Failed:
				fmt.eprintfln("tidalfast-server: couldn't log in to TIDAL (%s)", tidal.error_summary(err, context.temp_allocator))
			}
			tidal.session_destroy(s)
			return 0 if result == .Stopped else 1
		}
		opts.session = s
	}
	defer if opts.session != nil {
		tidal.session_destroy(opts.session)
	}
	srv, err := server.create(opts)
	if err != nil {
		fmt.eprintfln("tidalfast-server: can't listen on %s: %v", a.listen, err)
		return 1
	}
	sync.atomic_store(&running, srv)
	if sync.atomic_load(&stopped) {
		server.stop(srv)
	}
	server.run(srv)
	sync.atomic_store(&running, nil)
	server.destroy(srv)
	log.info("server: stopped")
	return 0
}
