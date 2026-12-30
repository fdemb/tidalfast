package tidal_tests

import "core:net"
import "core:testing"
import "core:thread"
import "core:time"

import "../src/sys"

// A receive waiting on another thread ends when we hang up, though the other
// end keeps its side open.
@(test)
hang_up_ends_a_receive :: proc(t: ^testing.T) {
	listener, listen_err := net.listen_tcp({address = net.IP4_Loopback, port = 0})
	testing.expect(t, listen_err == nil)
	if listen_err != nil {
		return
	}
	defer net.close(listener)
	ep, _ := net.bound_endpoint(listener)
	peer, dial_err := net.dial_tcp(ep)
	testing.expect(t, dial_err == nil)
	if dial_err != nil {
		return
	}
	defer net.close(peer)
	socket, _, accept_err := net.accept_tcp(listener)
	testing.expect(t, accept_err == nil)
	if accept_err != nil {
		return
	}
	defer net.close(socket)
	// Without a hang-up the receive still ends, but late.
	net.set_option(socket, .Receive_Timeout, 5 * time.Second)
	reader := thread.create_and_start_with_poly_data(socket, proc(socket: net.TCP_Socket) {
		buf: [16]u8
		net.recv_tcp(socket, buf[:])
	})
	time.sleep(200 * time.Millisecond)
	start := time.tick_now()
	sys.hang_up(socket)
	thread.destroy(reader)
	testing.expectf(t, time.tick_since(start) < time.Second, "the receive ended after %v", time.tick_since(start))
}
