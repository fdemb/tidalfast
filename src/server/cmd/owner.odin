package main

// The commands that talk to the server running on this machine. They connect
// as any client would, with the server's own key, which only someone who can
// read the state folder has.

import "core:bytes"
import "core:encoding/json"
import "core:fmt"
import "core:net"
import "core:os"
import "core:strings"
import "core:time"

import server ".."
import "../../channel"
import "../../playback"
import "../../tidal"

Owner :: struct {
	link: channel.Channel,
	buf:  [dynamic]u8,
}

// Line is any of the server's lines that matter here.
Line :: struct {
	type:    string,
	code:    string,
	address: string,
	name:    string,
	message: string,
	state:   string,
	url:     string,
	ok:      bool,
	clients: []Line_Client,
}

Line_Client :: struct {
	client:    string,
	name:      string,
	paired:    i64,
	connected: bool,
}

// owner_open connects to the running server. ok is false if there is none.
owner_open :: proc(a: ^Args) -> (o: Owner, ok: bool) {
	where_, err := os.read_entire_file(address_path(a), context.temp_allocator)
	if err != nil || !os.exists(key_path(a)) {
		return
	}
	ep := net.parse_endpoint(strings.trim_space(string(where_))) or_return
	key := server.key_load(key_path(a)) or_return
	defer channel.key_wipe(&key)
	socket, dial_err := net.dial_tcp(ep)
	if dial_err != nil {
		return
	}
	net.set_option(socket, .Receive_Timeout, 10 * time.Second)
	if why, _ := channel.connect(&o.link, socket, &key, channel.key_public(&key)); why != .None {
		net.close(socket)
		return
	}
	net.set_option(socket, .Receive_Timeout, time.Duration(0))
	if hello, said := owner_read(&o); !said || hello.type != "hello" {
		owner_close(&o)
		return
	}
	return o, true
}

owner_close :: proc(o: ^Owner) {
	net.close(o.link.socket)
	channel.destroy(&o.link)
	delete(o.buf)
}

owner_say :: proc(o: ^Owner, line: string) {
	channel.write(&o.link, transmute([]u8)strings.concatenate({line, "\n"}, context.temp_allocator))
}

// owner_read waits for the server's next line.
owner_read :: proc(o: ^Owner) -> (line: Line, ok: bool) {
	for {
		if nl := bytes.index_byte(o.buf[:], '\n'); nl >= 0 {
			err := json.unmarshal(o.buf[:nl], &line, allocator = context.temp_allocator)
			remove_range(&o.buf, 0, nl + 1)
			return line, err == nil
		}
		chunk: [4 << 10]u8
		n := channel.read(&o.link, chunk[:])
		if n == 0 {
			return {}, false
		}
		append(&o.buf, ..chunk[:n])
	}
}

NOT_RUNNING :: "tidalfast-server: no server is running with this state folder. Start one with: tidalfast-server run"
STOPPED :: "tidalfast-server: the server hung up"

// pair lets one client pair: it opens the window on the running server and
// asks about each code.
pair :: proc(a: ^Args) -> int {
	o, ok := owner_open(a)
	if !ok {
		fmt.eprintln(NOT_RUNNING)
		return 1
	}
	defer owner_close(&o)
	owner_say(&o, `{"cmd":"pair_open"}`)
	fmt.println("Pairing is open for 10 minutes. In TIDALfast, open the device menu and pick this")
	fmt.println("server, or add it by its address. Ctrl-C stops.")
	for {
		line, more := owner_read(&o)
		if !more {
			fmt.eprintln(STOPPED)
			return 1
		}
		switch line.type {
		case "pairing":
			fmt.printfln("\n\"%s\" at %s wants to pair. Its code is\n\n    %s\n", line.name, line.address, spaced(line.code))
			said := tidal.default_read_line("Does TIDALfast show the same code? [y/N] ", context.temp_allocator)
			yes := strings.to_lower(strings.trim_space(said), context.temp_allocator)
			if yes == "y" || yes == "yes" {
				fmt.println("Now confirm it in TIDALfast too, if you haven't.")
				owner_say(&o, `{"cmd":"pair_answer","ok":true}`)
			} else {
				owner_say(&o, `{"cmd":"pair_answer","ok":false}`)
			}
		case "pair_done":
			if line.ok {
				fmt.printfln("Paired with \"%s\".", line.name)
				return 0
			}
			fmt.printfln("Not paired with \"%s\": %s Pairing is still open.", line.name, line.message)
		case "error":
			// An answer to a code whose time had run out isn't the end.
			if line.message != server.PAIR_NO_CODE {
				fmt.eprintfln("tidalfast-server: %s", line.message)
				return 1
			}
		}
	}
}

@(private = "file")
spaced :: proc(code: string) -> string {
	return fmt.tprintf("%s %s", code[:3], code[3:]) if len(code) == channel.CODE_LEN else code
}

// clients lists the paired clients, from the server if it runs and from its
// file if not.
clients :: proc(a: ^Args) -> int {
	list: []Line_Client
	if o, ok := owner_open(a); ok {
		defer owner_close(&o)
		owner_say(&o, `{"cmd":"clients"}`)
		answer, got := owner_answer(&o, "clients")
		if !got {
			return 1
		}
		list = answer.clients
	} else {
		p, read := server.paired_load(clients_path(a))
		if !read {
			fmt.eprintfln("tidalfast-server: can't read %s", clients_path(a))
			return 1
		}
		list = make([]Line_Client, p.count, context.temp_allocator)
		for &c, i in p.list[:p.count] {
			list[i] = {channel.key_id(c.key, context.temp_allocator), strings.clone(playback.small_str(&c.name), context.temp_allocator), c.paired, false}
		}
	}
	if len(list) == 0 {
		fmt.println("No client is paired. Pair one with: tidalfast-server pair")
	}
	for c in list {
		y, m, d := time.date(time.unix(c.paired, 0))
		fmt.printfln("%s  paired %04d-%02d-%02d  %s%s", c.client, y, int(m), d, c.name, "  (connected)" if c.connected else "")
	}
	return 0
}

forget :: proc(a: ^Args) -> int {
	if a.client == "" || strings.trim_left(a.client, "0123456789abcdef") != "" {
		fmt.eprintln("tidalfast-server: forget wants a client's id, which `tidalfast-server clients` lists")
		return 2
	}
	if o, ok := owner_open(a); ok {
		defer owner_close(&o)
		owner_say(&o, fmt.tprintf(`{{"cmd":"forget","client":"%s","id":1}}`, a.client))
		if _, got := owner_answer(&o, "ok"); !got {
			return 1
		}
	} else {
		p, read := server.paired_load(clients_path(a))
		at := server.paired_find_id(&p, a.client) if read else -1
		if at < 0 {
			fmt.eprintln("tidalfast-server: no paired client has that id")
			return 1
		}
		if !server.paired_remove(&p, at) {
			return 1
		}
	}
	fmt.println("Forgotten. It has to pair again to connect.")
	return 0
}

// owner_answer waits for a line of a type, and prints an error that comes
// in its place.
@(private = "file")
owner_answer :: proc(o: ^Owner, type: string) -> (line: Line, ok: bool) {
	for {
		line = owner_read(o) or_break
		switch line.type {
		case type:
			return line, true
		case "error":
			fmt.eprintfln("tidalfast-server: %s", line.message)
			return {}, false
		}
	}
	fmt.eprintln(STOPPED)
	return {}, false
}

// running_login logs the running server in, which has the session and would
// write over a file made beside it.
running_login :: proc(o: ^Owner) -> int {
	owner_say(o, `{"cmd":"login_begin","id":1}`)
	at, ok := owner_answer(o, "login_url")
	if !ok {
		return 1
	}
	owner_say(o, fmt.tprintf(`{{"cmd":"login_finish","redirect":%s}}`, quoted(ask_redirect(at.url))))
	checking := false
	for {
		line, more := owner_read(o)
		if !more {
			fmt.eprintln(STOPPED)
			return 1
		}
		switch {
		case line.type == "error":
			fmt.eprintfln("tidalfast-server: %s", line.message)
			return 1
		case line.type != "login":
		case line.state == "checking":
			checking = true
		case line.state == "in":
			fmt.println("Logged in. The running server uses the login from now on.")
			return 0
		case checking:
			fmt.eprintfln("tidalfast-server: the login failed: %s", line.message)
			return 1
		}
	}
}

running_logout :: proc(o: ^Owner) -> int {
	owner_say(o, `{"cmd":"logout","id":1}`)
	if _, ok := owner_answer(o, "ok"); !ok {
		return 1
	}
	fmt.println(LOGGED_OUT)
	return 0
}

@(private = "file")
quoted :: proc(s: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	server.write_json_string(&b, s)
	return strings.to_string(b)
}
