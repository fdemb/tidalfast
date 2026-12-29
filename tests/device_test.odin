package tidal_tests

import "base:runtime"
import vmem "core:mem/virtual"
import "core:fmt"
import "core:net"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

import app "../src/app"
import "../src/audio"
import "../src/channel"
import "../src/playback"
import "../src/remote"
import "../src/server"
import "../src/tidal"
import "../src/ui"

// The app playing on a tidalfast-server in this process: moving playback
// there and back, controlling it, and what the player bar and its menu say.

@(private = "file")
Devices_Test :: struct {
	arena: vmem.Arena,
	s:     ^app.State,
	r:     Running,
	f:     Frame,
}

@(private = "file")
devices_begin :: proc(t: ^testing.T, d: ^Devices_Test, fake := true, opts := server.Options{name = "Kitchen", fake = true, volume = 0.8}) -> bool {
	_ = vmem.arena_init_growing(&d.arena)
	ok: bool
	d.r, ok = server_start(opts)
	testing.expect(t, ok, "the server listens")
	context.allocator = vmem.arena_allocator(&d.arena)
	d.s = library_state(true)
	d.s.data.fake = fake
	d.s.data.device_key = {state = .Ready, key = CLIENT_KEY, kept = true}
	d.s.playback.player = audio.create(proc "c" () {}, 0, null_output = true)
	d.s.settings.volume = 0.5
	d.f.now = 100
	library_frame(t, d.s, &d.f)
	return ok
}

@(private = "file")
devices_end :: proc(d: ^Devices_Test) {
	{
		context.allocator = vmem.arena_allocator(&d.arena)
		app.playback_shutdown(d.s)
		d.s.data.fake = true
		library_state_free(d.s)
	}
	if d.r.srv != nil {
		server_end(&d.r)
	}
	vmem.arena_destroy(&d.arena)
}

@(private = "file")
kitchen :: proc(d: ^Devices_Test) -> app.Device {
	return {name = app.small("Kitchen"), address = app.small(fmt.tprintf("127.0.0.1:%d", d.r.srv.port)), key = key_public(SERVER_KEY)}
}

// until runs frame starts until done says yes, for up to 6 s.
@(private = "file")
until :: proc(s: ^app.State, done: proc(s: ^app.State) -> bool) -> bool {
	start := time.tick_now()
	for time.tick_since(start) < 6 * time.Second {
		app.playback_update(s, nil)
		if done(s) {
			return true
		}
		time.sleep(2 * time.Millisecond)
	}
	return false
}

@(private = "file")
plays_there :: proc(s: ^app.State) -> bool {
	return app.remote_on(s) && s.remote.status != nil && s.remote.status.advancing && s.remote.mirror == s.remote.generation
}

@(private = "file")
settled :: proc(s: ^app.State) -> bool {
	r := &s.remote
	return r.mirror == r.generation && r.edit == 0 && len(r.edits) == 0 && r.play == 0 && !r.fetching
}

@(private = "file")
move_there :: proc(t: ^testing.T, d: ^Devices_Test, loc := #caller_location) -> bool {
	d.s.remote.pick = kitchen(d)
	return testing.expect(t, until(d.s, plays_there), "it plays there", loc = loc)
}

// server_says connects as another client and returns what the server plays.
@(private = "file")
server_says :: proc(d: ^Devices_Test) -> (state: remote.Play_State, track: i64) {
	c := remote.open(fmt.tprintf("127.0.0.1:%d", d.r.srv.port), {wake = proc "c" () {}, key = CLIENT_KEY, pin = key_public(SERVER_KEY)})
	defer remote.close(c, wait = true)
	start := time.tick_now()
	for time.tick_since(start) < 3 * time.Second {
		_, st := remote.take(c)
		if st != nil {
			state, track = st.state, st.track.id
			remote.status_free(st)
			return
		}
		time.sleep(2 * time.Millisecond)
	}
	return
}

@(test)
device_takes_playback_and_gives_it_back :: proc(t: ^testing.T) {
	d: Devices_Test
	defer devices_end(&d)
	if !devices_begin(t, &d) {
		return
	}
	s := d.s
	pb := &s.playback
	app.playback_play_row(s, 3)
	app.playback_seek(s, 5)
	testing.expect(t, until(s, proc(s: ^app.State) -> bool {return s.playback.seek_id == 0 && app.playback_position(s) > 5}))
	key := pb.list_key
	title := app.playback_item(s).title

	// As the settings have it after pairing, with an old name.
	s.settings.devices[0] = kitchen(&d)
	s.settings.devices[0].name = app.small("Old name")
	s.settings.device_count = 1
	if !move_there(t, &d) {
		return
	}
	testing.expect_value(t, app.playback_item(s).title, title)
	testing.expect_value(t, s.remote.track, 4)
	testing.expect_value(t, len(pb.entries), app.ROW_COUNT)
	testing.expect_value(t, app.playing_row(s), 3)
	at := app.playback_position(s)
	testing.expectf(t, at > 5 && at < 7, "it goes on from the same second, not %v", at)
	testing.expect_value(t, audio.status(pb.player).state, audio.Play_State.Idle)
	testing.expect_value(t, app.playback_volume(s), 0.8)
	line, fault, _ := app.remote_line(s)
	testing.expect_value(t, line, "Playing on Kitchen")
	testing.expect(t, !fault)
	testing.expect(t, strings.contains(app.status_bar_text(s), "Playing on Kitchen"))
	// The settings follow the name it gives, and keep its key.
	testing.expect_value(t, playback.small_str(&s.settings.devices[0].name), "Kitchen")
	testing.expect(t, s.settings.devices[0].key == key_public(SERVER_KEY))
	testing.expect_value(t, s.settings.devices[0].login, app.Device_Login.Fake)
	testing.expect_value(t, s.settings.device_count, 1)
	testing.expect_value(t, playback.small_str(&s.settings.devices[0].id), channel.key_id(key_public(SERVER_KEY), context.temp_allocator))

	// The controls show at once, and the server agrees.
	app.playback_toggle(s)
	testing.expect(t, !app.playback_playing(s))
	testing.expect(t, until(s, proc(s: ^app.State) -> bool {return s.remote.status.state == .Paused}))
	app.playback_seek(s, 9)
	testing.expect_value(t, app.playback_position(s), 9.0)
	testing.expect(t, until(s, proc(s: ^app.State) -> bool {return s.remote.status.position == 9}))
	for i in 1 ..= 20 {
		app.playback_set_volume(s, f32(i) / 50, .Drag)
	}
	testing.expect_value(t, app.playback_volume(s), 0.4)
	testing.expect(t, until(s, proc(s: ^app.State) -> bool {return s.remote.volume_id == 0 && abs(s.remote.status.volume - 0.4) < 0.001}), "the last volume gets there")
	testing.expect_value(t, s.settings.volume, 0.5)
	app.playback_set_repeat(s, .All)
	app.playback_toggle(s)
	app.playback_next(s)
	testing.expect(t, until(s, proc(s: ^app.State) -> bool {return s.playback.index == 4 && app.playback_playing(s) && s.remote.status.repeat == .All}))
	app.playback_seek(s, 12)
	testing.expect(t, until(s, plays_there))

	s.remote.pick = app.This_Computer{}
	testing.expect(t, until(s, proc(s: ^app.State) -> bool {return !app.remote_on(s) && s.playback.status.state == .Playing && s.playback.status.serial == s.playback.cur.serial}), "it plays here")
	testing.expect_value(t, pb.index, 4)
	testing.expect_value(t, len(pb.entries), app.ROW_COUNT)
	testing.expect_value(t, pb.list_key, key)
	testing.expect_value(t, app.playing_row(s), 4)
	testing.expect_value(t, s.settings.repeat, audio.Repeat.All)
	at = app.playback_position(s)
	testing.expectf(t, at >= 12 && at < 14, "from the server's place, not %v", at)
	state, _ := server_says(&d)
	testing.expect_value(t, state, remote.Play_State.Stopped)
}

// A paused queue moves paused, and a shuffled one keeps its order both ways.
@(test)
device_keeps_the_pause_and_the_shuffle :: proc(t: ^testing.T) {
	d: Devices_Test
	defer devices_end(&d)
	if !devices_begin(t, &d) {
		return
	}
	s := d.s
	pb := &s.playback
	s.settings.shuffle = true
	app.playback_play_row(s, 7)
	app.playback_set_paused(s, true)
	order := make([]int, 50)
	defer delete(order)
	copy(order, pb.order)
	s.remote.pick = kitchen(&d)
	testing.expect(t, until(s, proc(s: ^app.State) -> bool {return app.remote_on(s) && s.remote.status != nil && settled(s)}))
	testing.expect(t, !app.playback_playing(s))
	testing.expect(t, app.playback_shuffle(s))
	app.playback_next(s)
	@(static) want: int
	want = order[1]
	testing.expect(t, until(s, proc(s: ^app.State) -> bool {return s.playback.index == want}), "next is the same track as here")
	app.playback_set_paused(s, true)
	s.remote.pick = app.This_Computer{}
	testing.expect(t, until(s, proc(s: ^app.State) -> bool {return !app.remote_on(s)}))
	testing.expect_value(t, pb.index, order[1])
	testing.expect(t, !app.playback_playing(s))
	same := true
	for o, i in order {
		same &&= pb.order[i] == o
	}
	testing.expect(t, same, "the play order is as it was")
}

// With nothing playing here, picking a device that plays joins it.
@(test)
device_that_plays_is_joined :: proc(t: ^testing.T) {
	d: Devices_Test
	defer devices_end(&d)
	if !devices_begin(t, &d) {
		return
	}
	s := d.s
	c := remote.open(fmt.tprintf("127.0.0.1:%d", d.r.srv.port), {wake = proc "c" () {}, key = CLIENT_KEY, pin = key_public(SERVER_KEY)})
	defer remote.close(c, wait = true)
	id: i64
	for start := time.tick_now(); id == 0 && time.tick_since(start) < 3 * time.Second; {
		q := remote.queue_new(2)
		remote.queue_set(q, 0, {id = 21, title = "First"})
		remote.queue_set(q, 1, {id = 22, title = "Second", artist = "A, B", artists = []remote.Artist{{1, "A"}, {2, "B"}}})
		id = remote.play(c, q, 1, 0, false)
		time.sleep(2 * time.Millisecond)
	}
	for start := time.tick_now(); time.tick_since(start) < 3 * time.Second; {
		if _, st := remote.take(c); st != nil {
			playing := st.advancing
			remote.status_free(st)
			if playing {
				break
			}
		}
		time.sleep(2 * time.Millisecond)
	}
	s.remote.pick = kitchen(&d)
	testing.expect(t, until(s, plays_there))
	item := app.playback_item(s)
	if testing.expect(t, item != nil) {
		testing.expect_value(t, item.title, "Second")
		testing.expect_value(t, len(item.artists), 2)
		testing.expect_value(t, app.artist_name(item.artist, item.artists[1]), "B")
	}
	testing.expect_value(t, len(s.playback.entries), 2)
	testing.expect_value(t, s.playback.list_key, 0)
	testing.expect_value(t, app.playing_row(s), -1)
}

@(test)
device_plays_a_row_and_edits_its_queue :: proc(t: ^testing.T) {
	d: Devices_Test
	defer devices_end(&d)
	if !devices_begin(t, &d) {
		return
	}
	s := d.s
	pb := &s.playback
	s.remote.pick = kitchen(&d)
	testing.expect(t, until(s, proc(s: ^app.State) -> bool {return app.remote_on(s) && s.remote.status != nil}))
	line, _, _ := app.remote_line(s)
	testing.expect_value(t, line, "Connected to Kitchen")

	app.playback_play_row(s, 2)
	testing.expect_value(t, app.playback_item(s).title, s.rows[2].title)
	testing.expect(t, until(s, plays_there))
	testing.expect_value(t, app.playing_row(s), 2)

	app.playback_queue_row(s, 100, true)
	app.playback_queue_row(s, 200, false)
	testing.expect(t, until(s, settled))
	n := app.ROW_COUNT + 2
	testing.expect_value(t, len(pb.entries), n)
	testing.expect_value(t, pb.items[3].row, 100)
	testing.expect_value(t, pb.items[n - 1].row, 200)
	testing.expect_value(t, app.playing_row(s), 2)
	app.playback_queue_remove(s)
	testing.expect(t, until(s, proc(s: ^app.State) -> bool {return settled(s) && len(s.playback.entries) == app.ROW_COUNT + 1 && s.remote.track == 101}), "the next one plays")

	// Another client's edit makes ours stale, and it goes again on the new
	// queue.
	c := remote.open(fmt.tprintf("127.0.0.1:%d", d.r.srv.port), {wake = proc "c" () {}, key = CLIENT_KEY, pin = key_public(SERVER_KEY)})
	defer remote.close(c, wait = true)
	for start := time.tick_now(); remote.remove(c, s.remote.generation, 0) == 0 && time.tick_since(start) < 3 * time.Second; {
		time.sleep(2 * time.Millisecond)
	}
	for start := time.tick_now(); time.tick_since(start) < 3 * time.Second; {
		events, st := remote.take(c)
		remote.status_free(st)
		done := false
		for e in events {
			_, answered := e.(remote.Answer)
			done |= answered
		}
		if done {
			break
		}
		time.sleep(2 * time.Millisecond)
	}
	app.playback_queue_row(s, 300, true)
	testing.expect(t, until(s, proc(s: ^app.State) -> bool {
		pb := &s.playback
		return settled(s) && len(pb.entries) == app.ROW_COUNT + 1 && pb.index >= 0 && pb.items[pb.index + 1].row == 300
	}), "the edit is made on the new queue")
	testing.expect_value(t, pb.items[0].row, 1)
	testing.expect_value(t, s.remote.error.len, 0)
}

// The local queue takes the same edits.
@(test)
queue_edits_on_this_computer :: proc(t: ^testing.T) {
	d: Devices_Test
	defer devices_end(&d)
	if !devices_begin(t, &d) {
		return
	}
	s := d.s
	pb := &s.playback
	app.playback_queue_row(s, 5, true)
	testing.expect_value(t, pb.index, -1)
	app.playback_play_row(s, 2)
	app.playback_queue_row(s, 100, true)
	app.playback_queue_row(s, 200, false)
	testing.expect_value(t, len(pb.entries), app.ROW_COUNT + 2)
	testing.expect_value(t, app.playing_row(s), 2)
	app.playback_queue_remove(s)
	testing.expect_value(t, app.playback_item(s).title, s.rows[100].title)
	testing.expect_value(t, app.playing_row(s), 100)
	testing.expect(t, app.playback_playing(s))
	app.playback_next(s)
	testing.expect_value(t, app.playback_item(s).title, s.rows[3].title)
	testing.expect_value(t, app.playing_row(s), 3)
}

// The server goes away and comes back: the bar says so, nothing is lost here,
// and the app is connected again without a click.
@(test)
device_that_drops_is_found_again :: proc(t: ^testing.T) {
	d: Devices_Test
	defer devices_end(&d)
	if !devices_begin(t, &d) {
		return
	}
	s := d.s
	app.playback_play_row(s, 1)
	if !move_there(t, &d) {
		return
	}
	port := d.r.srv.port
	server_end(&d.r)
	d.r = {}
	testing.expect(t, until(s, proc(s: ^app.State) -> bool {return !s.remote.online}))
	line, fault, _ := app.remote_line(s)
	testing.expect_value(t, line, "Reconnecting to Kitchen…")
	testing.expect(t, fault)
	testing.expect_value(t, app.playback_item(s).title, s.rows[1].title)
	app.playback_set_paused(s, true)
	testing.expect(t, app.playback_playing(s), "a command that can't go out changes nothing")

	ok: bool
	d.r, ok = server_start({name = "Kitchen", fake = true, volume = 1, listen = {address = net.IP4_Loopback, port = port}})
	testing.expect(t, ok)
	testing.expect(t, until(s, proc(s: ^app.State) -> bool {return s.remote.online && s.remote.state == .Stopped}), "it's back, with nothing playing")
	app.playback_play_row(s, 6)
	testing.expect(t, until(s, plays_there))
	testing.expect_value(t, app.playing_row(s), 6)
}

// Without the server the queue still comes back, paused, since the server
// may be playing on.
@(test)
device_out_of_reach_leaves_the_queue :: proc(t: ^testing.T) {
	d: Devices_Test
	defer devices_end(&d)
	if !devices_begin(t, &d) {
		return
	}
	s := d.s
	app.playback_play_row(s, 1)
	if !move_there(t, &d) {
		return
	}
	server_end(&d.r)
	d.r = {}
	testing.expect(t, until(s, proc(s: ^app.State) -> bool {return !s.remote.online}))
	s.remote.pick = app.This_Computer{}
	testing.expect(t, until(s, proc(s: ^app.State) -> bool {return !app.remote_on(s)}))
	testing.expect_value(t, s.playback.index, 1)
	testing.expect(t, !app.playback_playing(s))
	source, _ := app.current_error(s)
	testing.expect_value(t, source, app.Error_Source.Device)
}

// One that can't be reached at all leaves playback here as it was.
@(test)
device_that_fails_changes_nothing :: proc(t: ^testing.T) {
	d: Devices_Test
	defer devices_end(&d)
	if !devices_begin(t, &d) {
		return
	}
	s := d.s
	app.playback_play_row(s, 1)
	gone := kitchen(&d)
	server_end(&d.r)
	d.r = {}
	s.remote.pick = gone
	testing.expect(t, until(s, proc(s: ^app.State) -> bool {return s.remote.error.len > 0}))
	_, text := app.current_error(s)
	testing.expect_value(t, text, "Couldn't play on Kitchen. " + remote.UNREACHABLE)
	testing.expect(t, !app.remote_on(s) && app.playback_playing(s))
	testing.expect_value(t, s.playback.index, 1)
	testing.expect_value(t, s.settings.device_count, 0)
}

// A list still loading goes with the rows it has, and the server gets the
// rest as they come, without the ones that can't play.
@(test)
device_gets_the_rest_of_a_loading_list :: proc(t: ^testing.T) {
	N :: 40
	d: Devices_Test
	defer devices_end(&d)
	if !devices_begin(t, &d, fake = false) {
		return
	}
	s := d.s
	pb := &s.playback
	rows: [N]app.Row
	loaded: [N]bool
	for &row, i in rows {
		row = {id = i64(500 + i), title = fmt.tprintf("Track %d", i), seconds = 200}
	}
	rows[12].id = 0
	v := &s.data.view
	v^ = {gen = app.view_gen(&s.data), source = .Playlist, id = app.small("list"), rows = rows[:], loaded = loaded[:], count = N, load = app.List_Paging{}}
	load :: proc(v: ^app.Track_View, from, to: int) {
		for i in from ..< to {
			v.loaded[i] = true
			v.loaded_rows += 1
		}
	}
	s.remote.pick = kitchen(&d)
	testing.expect(t, until(s, proc(s: ^app.State) -> bool {return app.remote_on(s) && s.remote.status != nil}))
	load(v, 10, 20)
	app.playback_play_row(s, 15)
	testing.expect(t, until(s, plays_there))
	testing.expect_value(t, len(pb.entries), 9)
	testing.expect(t, !app.queue_fixed(s))
	load(v, 0, 10)
	testing.expect(t, until(s, proc(s: ^app.State) -> bool {return settled(s) && len(s.playback.entries) == 19}))
	load(v, 20, N)
	v.load = app.List_Ended{}
	testing.expect(t, until(s, proc(s: ^app.State) -> bool {return settled(s) && !s.remote.following}))
	testing.expect_value(t, len(pb.entries), N - 1)
	in_order := true
	for e, i in pb.entries {
		in_order &&= e.id == i64(500 + (i if i < 12 else i + 1))
	}
	testing.expect(t, in_order, "the rows are in the list's order")
	testing.expect_value(t, app.playing_row(s), 15)
	testing.expect_value(t, app.playing_track(s), 515)
	testing.expect(t, app.queue_fixed(s))
	testing.expect(t, app.playback_playing(s))
	// The view's rows are this test's.
	v^ = {}
}

@(test)
device_addresses :: proc(t: ^testing.T) {
	for c in ([][2]string{
		{"192.168.1.20", "192.168.1.20:7700"},
		{" kitchen.local:7800 ", "kitchen.local:7800"},
		{"::1", "[::1]:7700"},
		{"[fe80::1]:80", "[fe80::1]:80"},
		{"", ""},
		{":7700", ""},
		{"kitchen:", ""},
		{"kitchen:0", ""},
		{"kitchen:70000", ""},
		{"http://kitchen", ""},
		{"two words", ""},
		{"a:b:c", ""},
		{"[::1", ""},
		{"[::1]7700", ""},
	}) {
		address, ok := app.device_address(c[0])
		testing.expect_value(t, ok, c[1] != "")
		testing.expect_value(t, playback.small_str(&address), c[1])
	}
}

@(test)
devices_are_saved :: proc(t: ^testing.T) {
	path := fmt.tprintf("%s/tidalfast-devices-%d.json", os.temp_directory(context.temp_allocator) or_else "/tmp", os.get_pid())
	defer os.remove(path)
	st := app.Settings{volume = 0.5, device_count = 2}
	st.devices[0] = {name = app.small("Living \"room\""), address = app.small("10.0.0.2:7700"), id = app.small("abc"), key = key_public(SERVER_KEY), login = .In, account = app.small("Ann")}
	st.devices[1] = {address = app.small("den.local:7700")}
	testing.expect(t, app.settings_save(path, st))
	back, ok := app.settings_load(path)
	testing.expect(t, ok)
	testing.expect_value(t, back.device_count, 2)
	testing.expect(t, back.devices == st.devices)
}

// The menu lists this computer, what the settings remember and what's found,
// each once. Add device takes an address, and says when it isn't one.
@(test)
device_menu_picks_and_adds :: proc(t: ^testing.T) {
	d: Devices_Test
	defer devices_end(&d)
	if !devices_begin(t, &d) {
		return
	}
	context.allocator = vmem.arena_allocator(&d.arena)
	s := d.s
	s.data.device_key.key = STRANGER_KEY // the server doesn't know it
	s.settings.devices[0] = {name = app.small("Den"), address = app.small("10.0.0.2:7700"), id = app.small("d1"), key = {0 = 1}}
	s.settings.device_count = 1
	dv := &s.remote.devices
	dv.found[0] = {app.small("Den"), app.small("d1"), app.small("10.0.0.3:7700")}
	dv.found[1] = {app.small("Attic"), app.small("a1"), app.small("10.0.0.4:7700")}
	dv.found_count = 2
	library_frame(t, s, &d.f, press(s, "Play on another device"))
	library_frame(t, s, &d.f)
	testing.expect(t, ui.menu_is_open(app.DEVICE_MENU))
	here, _ := access_node(s, "This computer")
	testing.expect_value(t, string(here.value), "On")
	testing.expect_value(t, len(app.device_rows(s)), 2)
	_, attic := access_node(s, "Attic")
	testing.expect(t, attic)
	den, _ := access_node(s, "Den")
	testing.expect_value(t, string(den.value), "Online")
	unknown, _ := access_node(s, "Attic")
	testing.expect_value(t, string(unknown.value), "Not paired")

	library_frame(t, s, &d.f, press(s, "Add device"))
	library_frame(t, s, &d.f)
	testing.expect(t, ui.menu_is_open(app.ADD_DEVICE_MENU))
	library_frame(t, s, &d.f, type_text(&d.f, "not an address"))
	library_frame(t, s, &d.f, key(.Return))
	library_frame(t, s, &d.f)
	_, bad := access_node(s, "That isn't an address.")
	testing.expect(t, bad)
	library_frame(t, s, &d.f, key(.A, {ui.PRIMARY}))
	address := kitchen(&d).address
	library_frame(t, s, &d.f, type_text(&d.f, playback.small_str(&address)))
	library_frame(t, s, &d.f, key(.Return))
	testing.expect(t, !ui.menu_is_open(app.ADD_DEVICE_MENU))
	pair_through_dialog(t, &d)
	testing.expect(t, !ui.menu_is_open(app.PAIR_DIALOG), "with nothing left to ask it plays there")
	testing.expect(t, until(s, proc(s: ^app.State) -> bool {return app.remote_on(s) && s.remote.online}))
	testing.expect_value(t, s.settings.device_count, 2)
	testing.expect_value(t, playback.small_str(&s.settings.devices[1].name), "Kitchen")
	library_frame(t, s, &d.f)
	library_frame(t, s, &d.f, press(s, "Play on another device"))
	library_frame(t, s, &d.f)
	node, _ := access_node(s, "Kitchen")
	testing.expect_value(t, string(node.value), "On")

	app.device_forget(s, 0)
	testing.expect_value(t, s.settings.device_count, 1)
	testing.expect_value(t, playback.small_str(&s.settings.devices[0].name), "Kitchen")
}

// pair_through_dialog has the owner open pairing and says yes on both sides.
@(private = "file")
pair_through_dialog :: proc(t: ^testing.T, d: ^Devices_Test, loc := #caller_location) {
	s := d.s
	testing.expect(t, until(s, proc(s: ^app.State) -> bool {return s.remote.pair.step == .Waiting}), "it waits for the device", loc = loc)
	library_frame(t, s, &d.f)
	library_frame(t, s, &d.f)
	_, says_how := access_node(s, "tidalfast-server pair")
	testing.expect(t, says_how, loc = loc)
	owner, ok := noise_dial(&d.r, SERVER_KEY)
	if !testing.expect(t, ok, loc = loc) {
		return
	}
	defer noise_hang_up(&owner)
	noise_say(&owner, `{"cmd":"pair_open"}`)
	testing.expect(t, until(s, proc(s: ^app.State) -> bool {return s.remote.pair.step == .Code}), loc = loc)
	code := text_of(noise_next(&owner, "pairing"), "code")
	if !testing.expect_value(t, len(code), 6, loc = loc) {
		return
	}
	label := strings.concatenate({code[:3], " ", code[3:]})
	defer delete(label)
	library_frame(t, s, &d.f)
	_, shown := access_node(s, label)
	testing.expect(t, shown, "both sides show one code", loc = loc)
	library_frame(t, s, &d.f, press(s, "They match"))
	testing.expect_value(t, s.remote.pair.step, app.Pair_Step.Confirmed, loc = loc)
	pair_answer(&owner, true)
	testing.expect(t, until(s, proc(s: ^app.State) -> bool {
		p := &s.remote.pair
		return p.step == .None || (p.step == .Manage && p.knows_login)
	}), "it's paired", loc = loc)
	library_frame(t, s, &d.f)
}

// A device that shows another key than the pinned one says so, plays
// nothing, and takes the user to pair again.
@(test)
device_with_another_key_is_refused :: proc(t: ^testing.T) {
	d: Devices_Test
	defer devices_end(&d)
	if !devices_begin(t, &d) {
		return
	}
	context.allocator = vmem.arena_allocator(&d.arena)
	s := d.s
	known := kitchen(&d)
	known.key = {0 = 9}
	known.id = app.small("0123456789abcdef")
	s.settings.devices[0] = known
	s.settings.device_count = 1
	app.playback_play_row(s, 1)
	s.remote.pick = known
	testing.expect(t, until(s, proc(s: ^app.State) -> bool {return s.remote.pair.step == .Changed}))
	testing.expect(t, !app.remote_on(s) && app.playback_playing(s), "playback stays here")
	testing.expect(t, s.settings.devices[0].key == known.key, "the pin stays")
	library_frame(t, s, &d.f)
	library_frame(t, s, &d.f)
	_, says := access_node(s, "This device's identity changed")
	testing.expect(t, says)
	_, toast := app.current_error(s)
	testing.expect_value(t, toast, "The identity of Kitchen changed.")

	library_frame(t, s, &d.f, press(s, "Cancel"))
	library_frame(t, s, &d.f)
	library_frame(t, s, &d.f, press(s, "Play on another device"))
	library_frame(t, s, &d.f)
	row, _ := access_node(s, "Kitchen")
	testing.expect_value(t, string(row.value), "Identity changed")
	library_frame(t, s, &d.f, press(s, "Kitchen"))
	testing.expect(t, until(s, proc(s: ^app.State) -> bool {return s.remote.pair.step == .Changed}), "it isn't let in the second time either")
	library_frame(t, s, &d.f)
	library_frame(t, s, &d.f)
	library_frame(t, s, &d.f, press(s, "Pair again"))
	pair_through_dialog(t, &d)
	testing.expect(t, until(s, plays_there))
	testing.expect_value(t, s.settings.device_count, 1)
	testing.expect(t, s.settings.devices[0].key == key_public(SERVER_KEY), "the new key is pinned")
}

// Settings has a device's login: the user logs it in through the browser,
// and logs it out.
@(test)
device_gets_a_login_in_settings :: proc(t: ^testing.T) {
	context.logger.lowest_level = .Fatal
	m: Mock
	mock_start(&m)
	defer mock_stop(&m)
	dir := temp_dir(t)
	defer os.remove_all(dir)
	l := server.Login {
		session = tidal.session_create(),
		path    = fmt.tprintf("%s/session.json", dir),
	}
	defer delete(l.path)
	l.path = strings.clone(l.path)
	defer tidal.session_destroy(l.session)
	tidal.session_point_at(l.session, m.base_url)
	l.session.config.api_oauth2_token = fmt.aprintf("%stoken", m.base_url)
	defer delete(l.session.config.api_oauth2_token)
	d: Devices_Test
	defer devices_end(&d)
	if !devices_begin(t, &d, opts = {name = "Kitchen", login = &l, volume = 1}) {
		return
	}
	context.allocator = vmem.arena_allocator(&d.arena)
	s := d.s
	s.settings.devices[0] = kitchen(&d)
	s.settings.device_count = 1
	app.pending_set(s, app.Settings_Place{})
	app.pending_apply(s)
	library_frame(t, s, &d.f)
	library_frame(t, s, &d.f, press(s, "Manage Kitchen"))
	@(static) opened: int
	@(static) url: app.Small
	opened = 0
	s.remote.pair.open_url = proc(address: string) -> bool {
		opened += 1
		url = app.small(address)
		return true
	}
	testing.expect(t, until(s, proc(s: ^app.State) -> bool {return s.remote.pair.knows_login && s.remote.pair.login.state == .None}))

	// The mock's login page isn't TIDAL's, so it isn't opened.
	library_frame(t, s, &d.f)
	library_frame(t, s, &d.f)
	library_frame(t, s, &d.f, press(s, "Log in with TIDAL"))
	testing.expect(t, until(s, proc(s: ^app.State) -> bool {return s.remote.pair.note.len > 0}))
	testing.expect_value(t, opened, 0)
	testing.expect_value(t, s.remote.pair.step, app.Pair_Step.Manage)

	// An app pointed at the mock takes it.
	s.data.session = tidal.session_create(allocator = runtime.heap_allocator())
	tidal.session_point_at(s.data.session, m.base_url)
	library_frame(t, s, &d.f)
	library_frame(t, s, &d.f, press(s, "Log in with TIDAL"))
	testing.expect(t, until(s, proc(s: ^app.State) -> bool {return s.remote.pair.step == .Paste}))
	testing.expect_value(t, opened, 1)
	testing.expect(t, strings.has_prefix(playback.small_str(&url), m.base_url))
	library_frame(t, s, &d.f)
	library_frame(t, s, &d.f, type_text(&d.f, "https://example.com/?code=1"))
	library_frame(t, s, &d.f, key(.Return))
	testing.expect(t, s.remote.pair.note.len > 0 && s.remote.pair.asked == 0, "a wrong address stays here")
	library_frame(t, s, &d.f, key(.A, {ui.PRIMARY}))
	library_frame(t, s, &d.f, type_text(&d.f, fmt.tprintf("%sandroid/login/auth?code=abc", m.base_url)))
	library_frame(t, s, &d.f, key(.Return))
	testing.expect(t, until(s, proc(s: ^app.State) -> bool {return s.remote.pair.step == .Manage && s.remote.pair.login.state == .In}))
	testing.expect_value(t, s.settings.devices[0].login, app.Device_Login.In)
	library_frame(t, s, &d.f)
	library_frame(t, s, &d.f, press(s, "Log it out"))
	testing.expect(t, until(s, proc(s: ^app.State) -> bool {return s.remote.pair.login.state == .None}))
	testing.expect_value(t, s.settings.devices[0].login, app.Device_Login.None)
	library_frame(t, s, &d.f)
	library_frame(t, s, &d.f, key(.Escape))
	app.playback_update(s, nil)
	testing.expect(t, s.remote.pair.client == nil, "Escape closes it and hangs up")
}

// The key servers know the app by is made once and kept beside the login,
// and one that's there but can't be read isn't written over.
@(test)
device_key_is_kept :: proc(t: ^testing.T) {
	memory: app.Memory_Keychain
	k: app.Keychain = &memory
	defer app.keychain_delete(&k)
	defer app.keychain_delete(&k, app.KEYCHAIN_DEVICE_ACCOUNT)
	login := "the login"
	app.keychain_set(&k, transmute([]u8)login)

	key, kept := app.device_key_load(&k)
	testing.expect(t, kept && key != {})
	again, still := app.device_key_load(&k)
	testing.expect(t, still && again == key)
	testing.expect_value(t, string(memory.item), login)

	broken := "not a key"
	app.keychain_set(&k, transmute([]u8)broken, app.KEYCHAIN_DEVICE_ACCOUNT)
	other: channel.Key
	other, kept = app.device_key_load(&k)
	testing.expect(t, !kept && other != {} && other != key)
	testing.expect_value(t, string(memory.key), broken)
}

// The palette's shuffle, repeat and mute are the device's, as the player
// bar's are, and leave this computer's settings alone.
@(test)
palette_controls_the_device :: proc(t: ^testing.T) {
	d: Devices_Test
	defer devices_end(&d)
	if !devices_begin(t, &d) {
		return
	}
	s := d.s
	app.playback_play_row(s, 3)
	if !move_there(t, &d) {
		return
	}
	run :: proc(t: ^testing.T, d: ^Devices_Test, name: string) {
		library_frame(t, d.s, &d.f, key(.K, {ui.PRIMARY}))
		library_frame(t, d.s, &d.f)
		library_frame(t, d.s, &d.f, type_text(&d.f, name))
		testing.expect_value(t, app.palette_entries(d.s, name)[0].name, name)
		library_frame(t, d.s, &d.f, key(.Return))
		library_frame(t, d.s, &d.f)
	}
	shuffle, repeat := s.settings.shuffle, s.settings.repeat
	before := app.playback_repeat(s)
	run(t, &d, "Turn shuffle off" if app.playback_shuffle(s) else "Turn shuffle on")
	run(t, &d, "Repeat all" if before == .Off else "Repeat one" if before == .All else "Turn repeat off")
	testing.expect(t, app.playback_repeat(s) != before)
	run(t, &d, "Mute")
	testing.expect_value(t, app.playback_volume(s), 0)
	run(t, &d, "Unmute")
	testing.expect(t, abs(app.playback_volume(s) - 0.8) < 0.01)
	testing.expect_value(t, s.settings.shuffle, shuffle)
	testing.expect_value(t, s.settings.repeat, repeat)
	testing.expect_value(t, s.settings.volume, 0.5)
}
