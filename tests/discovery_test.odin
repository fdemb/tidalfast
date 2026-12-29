package tidal_tests

import "core:fmt"
import "core:math/rand"
import "core:net"
import "core:testing"
import "core:time"

import "../src/channel"
import "../src/discovery"
import "../src/playback"

@(private = "file")
living_room := discovery.Announced {
	label = `Living.room \ é`,
	host  = "tidalfast-abc.local",
	port  = 7700,
	txt   = []string{"protocol=2", "id=abc"},
}

@(private = "file")
EVERY :: bit_set[discovery.Reply]{.Pointer, .Srv, .Txt, .Address}

@(private = "file")
answer_of :: proc(sv: ^discovery.Announced, which := EVERY, goodbye := false) -> discovery.Packet {
	data := discovery.encode({response = true, records = discovery.records_of(sv, which, {192, 168, 1, 5}, goodbye)})
	p, ok := discovery.decode(data)
	assert(ok)
	return p
}

@(private = "file")
listed :: proc(c: ^discovery.Cache) -> string {
	list: [discovery.MAX_FOUND]discovery.Found
	n := discovery.cache_list(c, list[:])
	out := ""
	for &f in list[:n] {
		out = fmt.tprintf("%s[%s|%s|%s]", out, playback.small_str(&f.name), playback.small_str(&f.id), playback.small_str(&f.address))
	}
	return out
}

@(test)
mdns_packets_come_back :: proc(t: ^testing.T) {
	p := answer_of(&living_room)
	testing.expect(t, p.response)
	testing.expect_value(t, len(p.records), 4)
	c := new(discovery.Cache, context.temp_allocator)
	now := time.tick_now()
	discovery.cache_take(c, &p, now)
	testing.expect_value(t, listed(c), `[Living.room \ é|abc|192.168.1.5:7700]`)

	// Goodbye, at once.
	p = answer_of(&living_room, goodbye = true)
	discovery.cache_take(c, &p, now)
	testing.expect_value(t, listed(c), "")
}

// Names in other responders' packets point back at earlier ones.
@(test)
mdns_reads_pointers :: proc(t: ^testing.T) {
	data := make([dynamic]u8, context.temp_allocator)
	append(&data, 0, 0, 0x84, 0, 0, 0, 0, 1, 0, 0, 0, 0)
	append(&data, 11)
	append(&data, "_tidalfast")
	data[12] = 10
	append(&data, 4)
	append(&data, "_tcp")
	append(&data, 5)
	append(&data, "local")
	append(&data, 0, 0, 12, 0, 1, 0, 0, 0, 120, 0, 6, 3)
	append(&data, "Den")
	append(&data, 0xc0, 12)
	p, ok := discovery.decode(data[:])
	testing.expect(t, ok)
	if ok {
		testing.expect_value(t, p.records[0].data.(string), "Den._tidalfast._tcp.local")
	}
	// A name that points at itself ends the packet, not the program.
	data[len(data) - 1] = u8(len(data) - 2)
	_, ok = discovery.decode(data[:])
	testing.expect(t, !ok)
}

// Whatever is cut short or changed in a packet, reading it ends, inside its
// bounds. The bounds checks of a debug build would stop the test.
@(test)
mdns_survives_bad_packets :: proc(t: ^testing.T) {
	q := []discovery.Question{{discovery.SERVICE_NAME, discovery.TYPE_PTR, discovery.CLASS_IN}}
	good := discovery.encode({response = true, questions = q, records = discovery.records_of(&living_room, EVERY, {10, 0, 0, 1})}, context.allocator)
	defer delete(good)
	for n in 0 ..< len(good) {
		_, ok := discovery.decode(good[:n])
		testing.expectf(t, !ok, "%d of %d bytes aren't a packet", n, len(good))
	}
	free_all(context.temp_allocator)
	c := new(discovery.Cache)
	defer free(c)
	buf: [600]u8
	for i in 0 ..< 60_000 {
		n := copy(buf[:], good)
		if i % 3 == 0 {
			n = 12 + rand.int_max(len(buf) - 12)
			_ = rand.read(buf[4:n])
			buf[4], buf[6], buf[8], buf[10] = 0, 0, 0, 0
		} else {
			for _ in 0 ..< 1 + rand.int_max(4) {
				buf[rand.int_max(n)] = u8(rand.int_max(256))
			}
		}
		if p, ok := discovery.decode(buf[:n]); ok {
			discovery.cache_take(c, &p, time.tick_now())
			_ = discovery.replies_to(&living_room, &p)
			_ = discovery.rival_in(&living_room, &p)
			_ = listed(c)
			_, _ = discovery.cache_questions(c)
		}
		free_all(context.temp_allocator)
	}
}

@(test)
mdns_cache_asks_and_forgets :: proc(t: ^testing.T) {
	c := new(discovery.Cache, context.temp_allocator)
	now := time.tick_now()
	// Records about a server nobody pointed at are left out.
	p := answer_of(&living_room, {.Srv, .Txt, .Address})
	discovery.cache_take(c, &p, now)
	testing.expect_value(t, c.count, 0)

	p = answer_of(&living_room, {.Pointer})
	discovery.cache_take(c, &p, now)
	testing.expect_value(t, listed(c), "")
	questions, missing := discovery.cache_questions(c)
	testing.expect(t, missing)
	testing.expect_value(t, len(questions), 2)
	// Its own answer to what the cache asks completes it.
	asked, _ := discovery.decode(discovery.encode({questions = questions}))
	p = answer_of(&living_room, discovery.replies_to(&living_room, &asked))
	discovery.cache_take(c, &p, now)
	testing.expect(t, listed(c) != "")

	// The address is good for 2 minutes and the rest for 75.
	discovery.cache_expire(c, time.tick_add(now, 121 * time.Second))
	testing.expect_value(t, listed(c), "")
	testing.expect_value(t, c.count, 1)
	next, any := discovery.cache_expire(c, time.tick_add(now, 4501 * time.Second))
	testing.expect(t, !any, fmt.tprint(next))
	testing.expect_value(t, c.count, 0)

	// A flood of servers fills the cache and no more.
	for i in 0 ..< 100 {
		sv := living_room
		sv.label = fmt.tprintf("Room %d", i)
		p = answer_of(&sv)
		discovery.cache_take(c, &p, now)
	}
	testing.expect_value(t, c.count, discovery.MAX_FOUND)

	// One that speaks another protocol isn't listed.
	c^ = {}
	sv := living_room
	sv.txt = []string{"protocol=3", "id=abc"}
	p = answer_of(&sv)
	discovery.cache_take(c, &p, now)
	testing.expect_value(t, listed(c), "")
}

@(test)
mdns_two_servers_of_one_name :: proc(t: ^testing.T) {
	a, b := living_room, living_room
	b.host = "tidalfast-xyz.local"
	p := answer_of(&a)
	testing.expect_value(t, discovery.rival_in(&b, &p), discovery.Rival.Taken)
	testing.expect_value(t, discovery.rival_in(&a, &p), discovery.Rival.None)
	// Both probing: exactly one of them goes first.
	probe :: proc(sv: ^discovery.Announced) -> discovery.Packet {
		out, _ := discovery.decode(discovery.encode({authorities = discovery.records_of(sv, {.Srv}, {10, 0, 0, 1})}))
		return out
	}
	pa, pb := probe(&a), probe(&b)
	testing.expect_value(t, discovery.rival_in(&a, &pb), discovery.Rival.Probing)
	testing.expect_value(t, discovery.rival_in(&b, &pa), discovery.Rival.None)
	testing.expect_value(t, discovery.next_label("Den", 2, context.temp_allocator), "Den (2)")
	long := discovery.next_label("ééééééééééééééééééééééééééééééééé", 10, context.temp_allocator)
	testing.expect(t, len(long) <= discovery.MAX_LABEL)
}

@(test)
only_servers_on_the_network_are_announced :: proc(t: ^testing.T) {
	one, ok := discovery.announced_at(net.IP4_Loopback)
	testing.expect(t, !ok)
	_, ok = discovery.announced_at(net.IP6_Loopback)
	testing.expect(t, !ok)
	one, ok = discovery.announced_at(net.IP4_Any)
	testing.expect(t, ok && one == nil)
	one, ok = discovery.announced_at(net.IP4_Address{192, 168, 1, 5})
	testing.expect(t, ok && one == net.IP4_Address{192, 168, 1, 5})
}

// A real server announces itself, over multicast on the loopback interface
// alone, a browser finds it, and its goodbye takes it away. A second one of
// the same name gets another. Skipped where lo has no multicast.
@(test)
server_is_found_over_mdns :: proc(t: ^testing.T) {
	when ODIN_OS == .Linux {
		opts := discovery.Options{loopback = 20_000 + rand.int_max(20_000)}
		sock, _ := net.make_unbound_udp_socket(.IP4)
		_, sent := net.send_udp(sock, []u8{0}, {net.IP4_Address{224, 0, 0, 251}, opts.loopback})
		net.close(sock)
		if sent != nil {
			return // no route for multicast at all, as in a network namespace
		}
		r, ok := server_start({name = "Den", fake = true, volume = 1, announce = true, mdns = opts})
		testing.expect(t, ok)
		if !ok {
			return
		}
		b := discovery.browse_start(proc "c" () {}, opts)
		testing.expect(t, b != nil)
		if b == nil {
			server_end(&r)
			return
		}
		defer discovery.browse_stop(b)
		list: [discovery.MAX_FOUND]discovery.Found
		wait :: proc(b: ^discovery.Browser, list: []discovery.Found, n: int) -> bool {
			start := time.tick_now()
			for time.tick_since(start) < 6 * time.Second {
				if discovery.browse_found(b, list) == n {
					return true
				}
				time.sleep(5 * time.Millisecond)
			}
			return false
		}
		testing.expect(t, wait(b, list[:], 1), "it's found")
		testing.expect_value(t, playback.small_str(&list[0].name), "Den")
		testing.expect_value(t, playback.small_str(&list[0].id), channel.key_id(key_public(SERVER_KEY), context.temp_allocator))
		testing.expect_value(t, playback.small_str(&list[0].address), fmt.tprintf("127.0.0.1:%d", r.srv.port))

		second, ok2 := server_start({name = "Den", key = channel.Key{0 ..= 31 = 0x52}, fake = true, volume = 1, announce = true, mdns = opts})
		testing.expect(t, ok2)
		if ok2 {
			testing.expect(t, wait(b, list[:], 2), "the second is found")
			testing.expect_value(t, playback.small_str(&list[1].name), "Den (2)")
			server_end(&second)
			testing.expect(t, wait(b, list[:], 1), "it said goodbye")
		}
		server_end(&r)
		testing.expect(t, wait(b, list[:], 0), "so did the first")
	}
}
