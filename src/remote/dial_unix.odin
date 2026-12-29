#+build linux, darwin
package remote

import "core:c"
import "core:fmt"
import "core:net"
import "core:strings"
import "core:sys/posix"
import "core:time"

// DIAL_WAIT is how long an address may take to answer. The system's own
// limit is over two minutes on Linux.
@(private)
DIAL_WAIT :: 4 * time.Second

// dial connects to address, a host and a port. It uses the system's
// resolver, which knows .local names where the system does.
@(private)
dial :: proc(address: string) -> (socket: net.TCP_Socket, ok: bool) {
	host, port := net.split_port(address) or_return
	hints := posix.addrinfo {
		ai_socktype = .STREAM,
	}
	found: ^posix.addrinfo
	node := strings.clone_to_cstring(host, context.temp_allocator)
	service := fmt.ctprintf("%d", port)
	if posix.getaddrinfo(node, service, &hints, &found) != nil || found == nil {
		return {}, false
	}
	defer posix.freeaddrinfo(found)
	for ai := found; ai != nil; ai = ai.ai_next {
		fd := posix.socket(ai.ai_family, ai.ai_socktype, ai.ai_protocol)
		if fd < 0 {
			continue
		}
		s := net.TCP_Socket(fd)
		if net.set_blocking(s, false) == nil && connect(fd, ai) && net.set_blocking(s, true) == nil {
			net.set_option(s, .TCP_Nodelay, true)
			when ODIN_OS == .Darwin {
				net.set_option(s, .No_SIGPIPE_From_EPIPE, true)
			}
			return s, true
		}
		net.close(s)
	}
	return {}, false
}

@(private = "file")
connect :: proc(fd: posix.FD, ai: ^posix.addrinfo) -> bool {
	if posix.connect(fd, ai.ai_addr, ai.ai_addrlen) == .OK {
		return true
	}
	if posix.errno() != .EINPROGRESS {
		return false
	}
	p := posix.pollfd{fd = fd, events = {.OUT}}
	if posix.poll(&p, 1, c.int(time.duration_milliseconds(DIAL_WAIT))) != 1 {
		return false
	}
	err: c.int
	size := posix.socklen_t(size_of(err))
	return posix.getsockopt(fd, posix.SOL_SOCKET, .ERROR, &err, &size) == .OK && err == 0
}
