package tidal_tests

// The right-click menus (src/app/menus.odin) and a text field's.

import "core:mem"
import "core:testing"

import app "../src/app"
import "../src/audio"
import "../src/platform"
import "../src/ui"

@(private = "file")
menus_state :: proc(fake: bool) -> ^app.State {
	s := library_state(fake)
	s.playback.player = audio.create(proc "c" () {}, 0, null_output = true)
	return s
}

@(private = "file")
menus_state_free :: proc(s: ^app.State) {
	app.playback_shutdown(s)
	library_state_free(s)
}

// item is the last frame's menu item labelled label.
@(private = "file")
item :: proc(s: ^app.State, label: string) -> (platform.Access_Node, bool) {
	nodes, _ := ui.access_tree(&s.ui)
	for n in nodes {
		if n.role == .Menu_Item && string(n.label) == label {
			return n, true
		}
	}
	return {}, false
}

@(private = "file")
choose :: proc(t: ^testing.T, s: ^app.State, f: ^Frame, label: string, loc := #caller_location) {
	n, ok := item(s, label)
	if testing.expectf(t, ok, "no menu item %q", label, loc = loc) {
		library_frame(t, s, f, platform.Event{kind = .Access_Press, target = n.id}, loc = loc)
		library_frame(t, s, f, loc = loc)
	}
}

@(private = "file")
right_click_at :: proc(t: ^testing.T, s: ^app.State, f: ^Frame, x, y: f32, loc := #caller_location) {
	library_frame(
		t,
		s,
		f,
		platform.Event{kind = .Mouse_Down, x = x, y = y, button = .Right, click_count = 1},
		platform.Event{kind = .Mouse_Up, x = x, y = y, button = .Right},
		// The mouse has moved on by the time the frame is built.
		platform.Event{kind = .Mouse_Move, x = x + 300, y = y + 60},
		loc = loc,
	)
	testing.expect_value(t, s.ui.menu_pos, [2]f32{x, y}, loc = loc)
	library_frame(t, s, f, loc = loc)
}

@(private = "file")
right_click_on :: proc(t: ^testing.T, s: ^app.State, f: ^Frame, label: string, loc := #caller_location) {
	n, ok := access_node(s, label)
	if testing.expect(t, ok, label, loc = loc) {
		right_click_at(t, s, f, n.frame[0] + 20, n.frame[1] + 20, loc)
	}
}

@(test)
sidebar_menu_plays_and_opens_a_playlist :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	s := menus_state(true)
	defer menus_state_free(s)
	f: Frame
	library_frame(t, s, &f)

	right_click_on(t, s, &f, "Release Radar")
	testing.expect(t, ui.menu_is_open(app.ITEM_MENU))
	testing.expect_value(t, s.library.playlist, 0)
	choose(t, s, &f, "Open")
	testing.expect_value(t, s.library.playlist, 2)
	testing.expect_value(t, s.playback.index, -1)

	right_click_on(t, s, &f, "Daily Mix 1")
	choose(t, s, &f, "Shuffle")
	testing.expect_value(t, s.library.playlist, 3)
	testing.expect(t, app.playback_item(s) != nil)
	testing.expect(t, s.settings.shuffle)

	right_click_on(t, s, &f, "Daily Mix 1")
	choose(t, s, &f, "Play")
	testing.expect(t, !s.settings.shuffle, "Play in a menu plays in order")
	testing.expect_value(t, app.playing_row(s), 0)
}

@(test)
card_menu_goes_to_the_artist :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	s := menus_state(true)
	defer menus_state_free(s)
	f: Frame
	library_frame(t, s, &f)
	library_frame(t, s, &f, press(s, "Home"))
	library_frame(t, s, &f)

	card := s.data.home.shelves[0].items[0]
	right_click_on(t, s, &f, app.cat(card.name, ", ", card.subtitle))
	testing.expect(t, app.home_showing(s), "a right click doesn't open the card")
	_, follows := item(s, "Follow")
	testing.expect(t, !follows, "an album can't be followed")
	choose(t, s, &f, "Go to artist")
	place := app.artist_place(s)
	if testing.expect(t, place != nil) {
		testing.expect_value(t, s.rows[place.index].artist, card.artist)
	}

	// A right click on the page's top opens its menu.
	hero := find_box(s.ui.root, "hero")
	right_click_at(t, s, &f, hero.rect.x + 60, hero.rect.y + 100)
	testing.expect(t, ui.menu_is_open("artist_menu"))
	id := app.artist_fake_key(place.index)
	choose(t, s, &f, "Follow")
	testing.expect(t, app.followed_has(&s.data, id))
}

// The menu outlives what it was opened on: its strings are its own.
@(test)
found_menu_keeps_its_own_copy :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	s := menus_state(false)
	defer menus_state_free(s)
	f: Frame
	library_frame(t, s, &f)

	joined := make([]u8, 9)
	copy(joined, "Ann & Bob")
	refs := []app.Artist_Ref{{id = 7, start = 0, end = 3}, {id = 8, start = 6, end = 9}}
	app.open_found_menu(s, .Album, {id = 42, name = "An album", artist = string(joined), artists = refs})
	for &b in joined {
		b = app.POISON
	}
	library_frame(t, s, &f)
	_, link := item(s, "Copy album link")
	testing.expect(t, link)
	choose(t, s, &f, "Go to Bob")
	testing.expect_value(t, s.data.view.source, app.Source.Artist)
	testing.expect_value(t, app.small_str(&s.data.view.id), "8")

	app.open_found_menu(s, .Album, {id = 42, name = "An album"})
	library_frame(t, s, &f)
	choose(t, s, &f, "Copy album link")
	testing.expect_value(t, app.status_text(s), "Copied the link to An album")

	// Without an id there's nothing to open.
	app.open_found_menu(s, .Playlist, {name = "No id"})
	testing.expect(t, !ui.menu_is_open(app.ITEM_MENU))
}

@(test)
playing_menu_is_for_the_track_it_opened_on :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	s := menus_state(true)
	defer menus_state_free(s)
	f: Frame
	library_frame(t, s, &f)
	area := find_box(s.ui.root, "now_playing")
	library_frame(t, s, &f, platform.Event{kind = .Mouse_Down, x = area.rect.x + 20, y = area.rect.y + 40, button = .Right})
	testing.expect(t, !ui.menu_is_open(app.PLAYING_MENU), "nothing is playing")

	app.playback_play_row(s, 5)
	library_frame(t, s, &f)
	library_frame(t, s, &f)
	// On the cover, which takes its own clicks, and beside the text.
	right_click_at(t, s, &f, area.rect.x + 20, area.rect.y + 40)
	testing.expect(t, ui.menu_is_open(app.PLAYING_MENU))
	track := app.playing_track(s)
	was := app.liked_has(&s.data, track)
	choose(t, s, &f, "Remove from Liked Songs" if was else "Save to Liked Songs")
	testing.expect_value(t, app.liked_has(&s.data, track), !was)

	right_click_at(t, s, &f, area.rect.x + area.rect.w - 4, area.rect.y + 4)
	testing.expect(t, ui.menu_is_open(app.PLAYING_MENU))
	app.playback_play_row(s, 6)
	library_frame(t, s, &f)
	testing.expect(t, !ui.menu_is_open(app.PLAYING_MENU), "another track plays")
}

@(private = "file")
test_clipboard: string

@(test)
text_field_menu_edits_the_field :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	s := menus_state(true)
	defer menus_state_free(s)
	ui.set_clipboard(&s.ui, proc "c" (buffer: [^]u8, capacity: uint) -> uint {
			if buffer != nil {
				copy(buffer[:capacity], test_clipboard)
			}
			return len(test_clipboard)
		}, nil)
	test_clipboard = "love"
	f: Frame
	library_frame(t, s, &f)
	open_search(t, s, &f)
	library_frame(t, s, &f, type_text(&f, "jazz"))
	right_click_on(t, s, &f, app.SEARCH_PLACEHOLDER)
	field := &s.search.field
	cut, _ := item(s, "Cut")
	testing.expect(t, .Disabled in cut.flags, "nothing is selected")
	choose(t, s, &f, "Select all")
	lo, hi := ui.field_selection(field)
	testing.expect_value(t, [2]int{lo, hi}, [2]int{0, 4})

	right_click_on(t, s, &f, app.SEARCH_PLACEHOLDER)
	lo, hi = ui.field_selection(field)
	testing.expect_value(t, [2]int{lo, hi}, [2]int{0, 4})
	choose(t, s, &f, "Paste")
	testing.expect_value(t, ui.field_text(field), "love")
	library_frame(t, s, &f, type_text(&f, "!"))
	testing.expect_value(t, ui.field_text(field), "love!")
}

// A playlist's menu keeps its id, since the sidebar can change under it.
@(test)
playlist_menu_goes_by_id :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	s := menus_state(false)
	defer menus_state_free(s)
	first, second := app.Sidebar_Item{id = "aaa", name = "First"}, app.Sidebar_Item{id = "bbb", name = "Second"}
	s.data.sidebar.items = {first, second}
	s.data.sidebar.loaded = true
	defer s.data.sidebar.items = nil
	f: Frame
	library_frame(t, s, &f)
	library_frame(t, s, &f, press(s, "Home"))
	library_frame(t, s, &f)

	right_click_on(t, s, &f, "Second")
	s.data.sidebar.items = {second, first}
	choose(t, s, &f, "Open")
	testing.expect_value(t, s.library.playlist, 1)
	testing.expect_value(t, app.small_str(&s.data.view.id), "bbb")
	place, _ := s.history.places[s.history.at].(app.Playlist_Place)
	testing.expect_value(t, app.small_str(&place.id), "bbb")

	// Playing one that's gone plays nothing in its place.
	right_click_on(t, s, &f, "First")
	s.data.sidebar.items = {second}
	choose(t, s, &f, "Play")
	testing.expect_value(t, app.small_str(&s.data.view.id), "bbb")
	testing.expect(t, !s.library.play_waiting)

	// Playing the album that's open keeps its rows.
	album := app.Found{id = 42, name = "An album"}
	app.open_card(s, .Album, album)
	library_frame(t, s, &f)
	library_frame(t, s, &f)
	gen := s.library.list_gen
	app.open_found_menu(s, .Album, album)
	library_frame(t, s, &f)
	choose(t, s, &f, "Play")
	testing.expect_value(t, s.library.list_gen, gen)
	testing.expect(t, s.library.play_waiting)
}
