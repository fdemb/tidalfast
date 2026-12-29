// tidalfast-server: plays TIDAL on this machine for TIDALfast on other
// devices. See docs/server.md.
package main

import "core:c/libc"
import "core:fmt"
import "core:log"
import "core:net"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:sync"

import server ".."
import "../../channel"
import "../../discovery"
import "../../sys"
import "../../tidal"

USAGE :: `usage: tidalfast-server run [-name=NAME] [-listen=ADDR:PORT] [-state=DIR] [-volume=0..1]
                           [-no-announce] [-fake] [-null]
       tidalfast-server pair | clients | forget ID | login | logout  [-state=DIR]

run      plays what a paired TIDALfast on another device sends it
pair     lets one TIDALfast pair with the running server, and shows the code to
         compare
clients  lists the paired clients, with their ids
forget   takes a client off that list and hangs up on it
login    logs in to TIDAL in a browser on any device and keeps the login in
         DIR/session.json, readable only by you. A paired TIDALfast can do
         this too
logout   deletes that login

-listen   where to take connections, 0.0.0.0:7700 by default, the whole
          network. Only paired clients can do anything there.
          127.0.0.1:7700 takes them from this machine alone
-name     what TIDALfast shows for this server, the host name by default
-no-announce  don't make the server known on the network over mDNS. One that
          listens on 127.0.0.1 never does
-state    where the server's key, its clients and its login are kept
          (default: ` + "$XDG_STATE_HOME/tidalfast-server" + `)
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
	client:  string, // forget's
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
	case "logout":
		os.exit(logout(&args))
	case "pair":
		os.exit(pair(&args))
	case "clients":
		os.exit(clients(&args))
	case "forget":
		os.exit(forget(&args))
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
	a.listen = fmt.tprintf("0.0.0.0:%d", DEFAULT_PORT)
	rest := list[1:]
	if a.command == "forget" && len(rest) > 0 && !strings.has_prefix(rest[0], "-") {
		a.client = rest[0]
		rest = rest[1:]
	}
	for arg in rest {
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

// state_dir is where the server keeps its files when -state doesn't say.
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
	if name := sys.host_name(context.temp_allocator); name != "" {
		return name
	}
	return "TIDALfast server"
}

session_path :: proc(a: ^Args) -> string {
	return join({a.state, "session.json"})
}

// key_path has the server's private key, clients_path the clients it's
// paired with, and address_path where the running server is reached from
// this machine.
key_path :: proc(a: ^Args) -> string {
	return join({a.state, "identity"})
}

clients_path :: proc(a: ^Args) -> string {
	return join({a.state, "clients.json"})
}

address_path :: proc(a: ^Args) -> string {
	return join({a.state, "address"})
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

// ask_redirect has the user log in at url, and returns the address TIDAL
// ends on.
ask_redirect :: proc(url: string) -> string {
	fmt.println("Open this address in a browser on any device and log in to TIDAL:\n")
	fmt.println(url)
	fmt.println("\nTIDAL then shows a page that says \"Oops\". Copy that page's whole address from the")
	fmt.println("browser's address bar and paste it here.\n")
	redirect := os.get_env("TIDALFAST_PKCE_REDIRECT", context.temp_allocator) when ODIN_DEBUG else ""
	if redirect == "" {
		redirect = tidal.default_read_line("Address: ", context.temp_allocator)
	}
	return strings.trim_space(redirect)
}

LOGGED_OUT :: "Logged out. The login is deleted. TIDAL still lists the device under your account until you remove it there."

logout :: proc(a: ^Args) -> int {
	if o, running := owner_open(a); running {
		defer owner_close(&o)
		return running_logout(&o)
	}
	if err := os.remove(session_path(a)); err != nil && err != .Not_Exist {
		fmt.eprintfln("tidalfast-server: couldn't remove %s: %v", session_path(a), err)
		return 1
	}
	fmt.println(LOGGED_OUT)
	return 0
}

login :: proc(a: ^Args) -> int {
	if o, running := owner_open(a); running {
		defer owner_close(&o)
		return running_login(&o)
	}
	s, ok := open_session(a)
	if !ok {
		return 2
	}
	defer tidal.session_destroy(s)
	if err := make_state_dir(a); err != nil {
		fmt.eprintfln("tidalfast-server: can't make %s: %v", a.state, err)
		return 1
	}
	redirect := ask_redirect(tidal.pkce_login_url(s, context.temp_allocator))
	if err := tidal.login_pkce_complete(s, redirect); err != nil {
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

// What the signal handler stops. Both atomic.
running: ^server.Server
stopped: bool

on_signal :: proc "c" (sig: i32) {
	sync.atomic_store(&stopped, true)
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
	if err := make_state_dir(a); err != nil {
		fmt.eprintfln("tidalfast-server: can't make %s: %v", a.state, err)
		return 1
	}
	key, key_ok := server.key_load(key_path(a))
	if !key_ok {
		fmt.eprintfln("tidalfast-server: can't read or write the server's key in %s. If the file is broken, delete it. Every client then has to pair again", key_path(a))
		return 1
	}
	defer channel.key_wipe(&key)
	paired, paired_ok := server.paired_load(clients_path(a))
	if !paired_ok {
		fmt.eprintfln("tidalfast-server: can't read the paired clients in %s. If the file is broken, delete it. Every client then has to pair again", clients_path(a))
		return 1
	}
	opts := server.Options {
		name        = a.name,
		key         = key,
		paired      = paired,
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
		opts.login = &saved
	}
	defer if saved.session != nil {
		tidal.session_destroy(saved.session)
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
	if where_, err := net.bound_endpoint(srv.listener); err == nil {
		// For the other commands, which run on this machine.
		text := net.endpoint_to_string(server.reach(where_), context.temp_allocator)
		if werr := tidal.write_private_file(address_path(a), transmute([]u8)text); werr != nil {
			log.warnf("server: couldn't write %s, so pair and the other commands won't find the server", address_path(a))
		}
	}
	defer _ = os.remove(address_path(a))
	if paired.count == 0 {
		log.info("server: no client is paired yet. Pair one with: tidalfast-server pair")
	}
	server.run(srv)
	sync.atomic_store(&running, nil)
	server.destroy(srv)
	log.info("server: stopped")
	return 0
}
