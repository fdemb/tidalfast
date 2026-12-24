package tidal_tests

// Clicking the player bar's cover goes to the playing track in the list the
// queue came from (src/app/reveal.odin).

import "core:mem"
import "core:testing"

import app "../src/app"
import "../src/audio"
import "../src/ui"

COVER_BUTTON :: "Show the playing track in its list"

@(private = "file")
reveal_state :: proc(fake: bool) -> ^app.State {
	s := library_state(fake)
	s.playback.player = audio.create(proc "c" () {}, 0, null_output = true)
	return s
}

@(private = "file")
reveal_state_free :: proc(s: ^app.State) {
	app.playback_shutdown(s)
	library_state_free(s)
}

// expect_revealed checks that row is selected and in view on this frame,
// clear of the headings and the player bar, and that the next frame keeps
// the list where it is.
@(private = "file")
expect_revealed :: proc(t: ^testing.T, s: ^app.State, f: ^Frame, row: int, loc := #caller_location) {
	testing.expect_value(t, s.library.selected, row, loc = loc)
	list := find_box(s.ui.root, "tracks")
	if !testing.expect(t, list != nil, loc = loc) {
		return
	}
	first := s.library.top_row
	last := first + int(list.rect.h / app.TRACK_ROW_H)
	testing.expectf(t, first < row && row < last, "row %d isn't within %d to %d", row, first, last, loc = loc)
	at := list.view_off.y
	library_frame(t, s, f, loc = loc)
	testing.expect_value(t, find_box(s.ui.root, "tracks").view_off.y, at, loc = loc)
}

@(test)
cover_goes_to_the_playing_row_of_its_playlist :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	s := reveal_state(true)
	defer reveal_state_free(s)
	f: Frame
	library_frame(t, s, &f)
	_, shown := access_node(s, COVER_BUTTON)
	testing.expect(t, !shown, "there's a cover button with nothing playing")
	app.playback_play_row(s, 5000)

	// From Home, the playlist opens at the row at once.
	library_frame(t, s, &f, press(s, "Home"))
	library_frame(t, s, &f)
	testing.expect(t, app.home_showing(s))
	library_frame(t, s, &f, press(s, COVER_BUTTON))
	library_frame(t, s, &f)
	testing.expect(t, !app.home_showing(s))
	expect_revealed(t, s, &f, 5000)

	// Back returns to Home.
	app.pending_set(s, app.Go_Back{})
	library_frame(t, s, &f)
	testing.expect(t, app.home_showing(s))

	// From another playlist.
	app.pending_set(s, app.Playlist_Place{index = 3})
	library_frame(t, s, &f)
	library_frame(t, s, &f, press(s, COVER_BUTTON))
	library_frame(t, s, &f)
	testing.expect_value(t, s.library.playlist, 0)
	expect_revealed(t, s, &f, 5000)

	// Already open: it scrolls there, adds no place, and then settles.
	count := s.history.count
	list := find_box(s.ui.root, "tracks")
	list.view_off.y, list.view_off_target.y = 0, 0
	library_frame(t, s, &f)
	library_frame(t, s, &f, press(s, COVER_BUTTON))
	library_frame(t, s, &f)
	for _ in 0 ..< 200 {
		library_frame(t, s, &f, dt = 0.05)
	}
	testing.expect(t, !f.animating)
	testing.expect_value(t, s.history.count, count)
	expect_revealed(t, s, &f, 5000)

	// The first and last rows stop at the list's ends.
	for row in ([]int{0, app.ROW_COUNT - 1}) {
		app.playback_play_row(s, row)
		app.pending_set(s, app.Home_Place{})
		library_frame(t, s, &f)
		library_frame(t, s, &f, press(s, COVER_BUTTON))
		library_frame(t, s, &f)
		at := find_box(s.ui.root, "tracks").view_off.y
		testing.expect_value(t, s.library.selected, row)
		library_frame(t, s, &f)
		testing.expect_value(t, find_box(s.ui.root, "tracks").view_off.y, at)
	}
}

@(test)
cover_goes_back_to_a_search_an_album_and_an_artist :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	s := reveal_state(true)
	defer reveal_state_free(s)
	f: Frame
	library_frame(t, s, &f)

	open_search(t, s, &f)
	library_frame(t, s, &f, type_text(&f, "a"))
	library_frame(t, s, &f, dt = 1)
	library_frame(t, s, &f)
	app.playback_play_row(s, 40)
	s.search.tab = .Albums
	library_frame(t, s, &f)
	library_frame(t, s, &f, press(s, COVER_BUTTON))
	library_frame(t, s, &f)
	testing.expect(t, app.search_showing(s) && s.search.tab == .Songs)
	expect_revealed(t, s, &f, 40)
	app.pending_set(s, app.Playlist_Place{index = 2})
	library_frame(t, s, &f)
	library_frame(t, s, &f, press(s, COVER_BUTTON))
	library_frame(t, s, &f)
	testing.expect(t, app.search_showing(s) && app.search_page_showing(s))
	expect_revealed(t, s, &f, 40)

	for source in ([]app.Source{.Album, .Artist}) {
		app.pending_set(s, app.List_Place{source = source, index = 7})
		library_frame(t, s, &f)
		row := app.view_count(s) - 1
		app.playback_play_row(s, row)
		app.pending_set(s, app.Home_Place{})
		library_frame(t, s, &f)
		library_frame(t, s, &f, press(s, COVER_BUTTON))
		library_frame(t, s, &f)
		testing.expect_value(t, s.search.fake_source, source)
		testing.expect(t, find_box(s.ui.root, "tracks") != nil, "the full list isn't showing")
		testing.expect_value(t, s.library.selected, row)
	}
}

@(test)
cover_waits_for_the_rows_to_load :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	s := reveal_state(false)
	defer reveal_state_free(s)
	N :: 300
	rows := make([]app.Row, N)
	for &r, i in rows {
		r = {title = "Song", artist = "A", duration = "3:00", seconds = 180, id = i64(1000 + i)}
	}
	f: Frame
	Moved :: enum {No, Wheel, Key, Refresh}
	for moved in Moved {
		s.search.browsing = true
		app.view_open(&s.data, .Playlist, "list-a", "List A", "", N)
		app.view_add_rows(&s.data.view, 0, N, rows, N)
		app.playback_play_row(s, 200)
		app.pending_set(s, app.Home_Place{})
		app.view_open(&s.data, .Liked, "", "Liked Songs", "", 0)
		library_frame(t, s, &f)
		library_frame(t, s, &f)
		s.library.selected = -1

		library_frame(t, s, &f, press(s, COVER_BUTTON))
		v := &s.data.view
		testing.expect(t, v.source == .Playlist)
		// Its first page comes, without the track.
		app.view_open(&s.data, .Playlist, "list-a", "List A", "", N)
		app.view_add_rows(v, 0, 100, rows[:100], N)
		library_frame(t, s, &f)
		testing.expect_value(t, s.library.selected, -1)
		testing.expect(t, s.library.reveal.on)
		#partial switch moved {
		case .Wheel:
			list := find_box(s.ui.root, "tracks").rect
			x, y := list.x + 200, list.y + 300
			library_frame(t, s, &f, {kind = .Mouse_Move, x = x, y = y})
			library_frame(t, s, &f, {kind = .Scroll, x = x, y = y, dy = -2})
		case .Key:
			s.ui.focus = find_box(s.ui.root, "rows").key
			library_frame(t, s, &f, key(.Down))
		}
		selected := s.library.selected
		if moved == .Refresh {
			// The cached copy ends without the track, and a newer one has it.
			v.load = app.List_Ended{}
			app.refresh_start(&s.data)
			library_frame(t, s, &f)
			testing.expect(t, s.library.reveal.on)
			app.view_add_rows(&s.data.refresh, 0, N, rows, N)
			app.refresh_land(s)
		} else {
			app.view_add_rows(v, 100, 200, rows[100:], N)
		}
		library_frame(t, s, &f)
		if moved == .Wheel || moved == .Key {
			testing.expect(t, !s.library.reveal.on)
			testing.expect_value(t, s.library.selected, selected)
			testing.expect(t, s.library.top_row < 10)
		} else {
			expect_revealed(t, s, &f, 200)
		}
	}
}

// A search that never came back must not move the list when the same words
// are searched for later.
@(test)
failed_search_forgets_the_cover_click :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	s := reveal_state(false)
	defer reveal_state_free(s)
	rows := make([]app.Row, 100)
	for &r, i in rows {
		r = {title = "Song", artist = "A", duration = "3:00", seconds = 180, id = i64(1000 + i)}
	}
	results :: proc(s: ^app.State, rows: []app.Row) {
		s.search.browsing = true
		s.search.query = app.small("quiet")
		app.view_open(&s.data, .Search, "quiet", "quiet", "", len(rows))
		app.view_add_rows(&s.data.view, 0, len(rows), rows, len(rows))
		app.history_visit(s, app.Search_Place{query = s.search.query})
	}
	f: Frame
	for again in ([]bool{false, true}) {
		results(s, rows)
		app.playback_play_row(s, 80)
		app.pending_set(s, app.Playlist_Place{index = 0})
		library_frame(t, s, &f)
		library_frame(t, s, &f)
		library_frame(t, s, &f, press(s, COVER_BUTTON))
		testing.expect(t, s.library.reveal.on)
		if again {
			s.search.loading = false
			app.search_now(s, "quiet")
		}
		results(s, rows)
		library_frame(t, s, &f)
		testing.expect_value(t, s.library.selected, -1 if again else 80)
	}
}

// After a restart the queue has its list's key and not its place.
@(test)
restored_queue_finds_its_list :: proc(t: ^testing.T) {
	s := reveal_state(false)
	defer free(s)
	defer reveal_state_free(s)
	artists := []app.Artist_Ref{{id = 7, start = 0, end = 5}}
	rows := []app.Row{{title = "One", artist = "Bjork", artists = artists, album = "Post", album_id = 9, seconds = 30, id = 101}}

	Case :: struct {
		key:    u64,
		source: app.Source, // .None for a sidebar entry
		id:     string,
		found:  bool, // in the list it came from, rather than the album instead
	}
	cases := []Case {
		{app.source_list_key(.Liked, ""), .None, "", true},
		{app.source_list_key(.Album, "9"), .Album, "9", true},
		{app.source_list_key(.Artist, "7"), .Artist, "7", true},
		{app.source_list_key(.Search, "gone"), .Album, "9", false},
	}
	for c in cases {
		app.playback_stop(s)
		app.playback_restore(s, {header = {list_key = c.key, rate = 44100}, rows = rows})
		place, key, ok := app.queue_place(s)
		testing.expect(t, ok)
		testing.expect_value(t, key == c.key, c.found)
		if c.source == .None {
			p, is_playlist := place.(app.Playlist_Place)
			testing.expect(t, is_playlist && p.index == 0)
			continue
		}
		p, is_list := place.(app.List_Place)
		if testing.expect(t, is_list) {
			testing.expect_value(t, p.source, c.source)
			testing.expect_value(t, app.small_str(&p.id), c.id)
		}
	}
}
