package remote

import "core:net"
import win "core:sys/windows"
import "core:time"

// DIAL_WAIT is how long an address may take to answer. The system's own
// limit is about 20 s.
@(private)
DIAL_WAIT :: 4 * time.Second

// dial connects to address, a host and a port.
@(private)
dial :: proc(address: string) -> (socket: net.TCP_Socket, ok: bool) {
	context.allocator = context.temp_allocator
	host, port := net.split_port(address) or_return
	addr := net.parse_address(host)
	if addr == nil {
		ep4, ep6, err := net.resolve(host)
		if err != nil {
			return {}, false
		}
		addr = ep4.address if ep4.address != nil else ep6.address
	}
	made, err := net.create_socket(net.family_from_address(addr), .TCP)
	if err != nil {
		return {}, false
	}
	s := made.(net.TCP_Socket)
	if net.set_blocking(s, false) == nil && connect(s, addr, port) && net.set_blocking(s, true) == nil {
		net.set_option(s, .TCP_Nodelay, true)
		return s, true
	}
	net.close(s)
	return {}, false
}

@(private = "file")
connect :: proc(s: net.TCP_Socket, addr: net.Address, port: int) -> bool {
	sa: win.SOCKADDR_STORAGE_LH
	size: i32
	switch a in addr {
	case net.IP4_Address:
		(^win.sockaddr_in)(&sa)^ = {sin_family = u16(win.AF_INET), sin_port = u16be(port), sin_addr = transmute(win.in_addr)a}
		size = size_of(win.sockaddr_in)
	case net.IP6_Address:
		(^win.sockaddr_in6)(&sa)^ = {sin6_family = u16(win.AF_INET6), sin6_port = u16be(port), sin6_addr = transmute(win.in6_addr)a}
		size = size_of(win.sockaddr_in6)
	}
	if win.connect(win.SOCKET(s), &sa, size) == 0 {
		return true
	}
	if win.WSAGetLastError() != i32(win.WSAEWOULDBLOCK) {
		return false
	}
	p := win.WSA_POLLFD{fd = win.SOCKET(s), events = win.POLLOUT}
	if win.WSAPoll(&p, 1, i32(time.duration_milliseconds(DIAL_WAIT))) != 1 {
		return false
	}
	err: i32
	size = size_of(err)
	return win.getsockopt(win.SOCKET(s), win.SOL_SOCKET, win.SO_ERROR, cast([^]u8)&err, &size) == 0 && err == 0
}
