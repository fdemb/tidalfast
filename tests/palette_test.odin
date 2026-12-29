package tidal_tests

// The command palette (src/app/palette.odin).

import vmem "core:mem/virtual"
import "core:strings"
import "core:testing"

import app "../src/app"
import "../src/ui"

@(test)
palette_matches_names_accents_and_other_words :: proc(t: ^testing.T) {
	score :: proc(q, name: string, words := "") -> int {
		return app.palette_score(app.palette_fold(q), app.palette_fold(name), words)
	}
	testing.expect_value(t, app.palette_fold("Zażółć GĘŚLĄ Jaźń"), "zazolc gesla jazn")
	testing.expect_value(t, score("joga", "Jóga"), 4)
	testing.expect_value(t, score("songs", "Liked Songs"), 3)
	testing.expect_value(t, score("songs lik", "Liked Songs"), 3)
	testing.expect_value(t, score("ked", "Liked Songs"), 2)
	testing.expect_value(t, score("pref", "Settings", "options preferences"), 1)
	testing.expect_value(t, score("ref", "Settings", "options preferences"), 0)
	testing.expect_value(t, score("liked zebra", "Liked Songs"), 0)
}

@(private = "file")
palette_open :: proc(t: ^testing.T, s: ^app.State, f: ^Frame) {
	library_frame(t, s, f, key(.K, {ui.PRIMARY}))
	library_frame(t, s, f)
	testing.expect(t, ui.menu_is_open(app.PALETTE) && ui.text_focused(), "open, with the field focused")
}

// The arrows go round the list while the field keeps the focus, and Return
// runs the line picked.
@(test)
palette_goes_places_by_keyboard :: proc(t: ^testing.T) {
	arena: vmem.Arena
	_ = vmem.arena_init_growing(&arena)
	defer vmem.arena_destroy(&arena)
	context.allocator = vmem.arena_allocator(&arena)
	s := library_state(true)
	defer library_state_free(s)
	f: Frame
	library_frame(t, s, &f)
	library_frame(t, s, &f)

	palette_open(t, s, &f)
	library_frame(t, s, &f, type_text(&f, "prefer"))
	library_frame(t, s, &f, key(.Down))
	testing.expect_value(t, s.palette.selected, 1)
	library_frame(t, s, &f, key(.Down))
	testing.expect_value(t, s.palette.selected, 0)
	testing.expect(t, ui.text_focused())
	library_frame(t, s, &f, key(.Return))
	testing.expect(t, app.settings_showing(s) && !ui.menu_is_open(app.PALETTE))

	// Its last line searches TIDAL for what's typed.
	palette_open(t, s, &f)
	testing.expect_value(t, ui.field_text(&s.palette.field), "")
	word := strings.fields(s.rows[0].album)[0]
	library_frame(t, s, &f, type_text(&f, word))
	library_frame(t, s, &f, key(.Up))
	library_frame(t, s, &f, key(.Return))
	library_frame(t, s, &f)
	testing.expect(t, app.search_page_showing(s) && app.search_showing(s))
	testing.expect_value(t, app.search_query(s), word)

	// Settings, visited before, isn't among the places lately, but the
	// album opened from here is.
	album := s.rows[0].album
	app.open_album(s, 0, "", "", 0)
	library_frame(t, s, &f)
	library_frame(t, s, &f, press(s, "Home"))
	library_frame(t, s, &f)
	palette_open(t, s, &f)
	testing.expect_value(t, app.palette_entries(s, "")[0].name, album)

	// Space goes to the field, and Escape closes it with text in it.
	library_frame(t, s, &f, key(.Space), type_text(&f, " x"))
	testing.expect_value(t, ui.field_text(&s.palette.field), " x")
	library_frame(t, s, &f, key(.Escape))
	testing.expect(t, !ui.menu_is_open(app.PALETTE))
	for _ in 0 ..< 30 {
		library_frame(t, s, &f)
	}
	testing.expect(t, !f.animating, "it settles")
}

// The mouse picks what it moves over. Lying still, it leaves the arrows'
// pick alone. A click outside closes the palette.
@(test)
palette_follows_a_moving_mouse :: proc(t: ^testing.T) {
	arena: vmem.Arena
	_ = vmem.arena_init_growing(&arena)
	defer vmem.arena_destroy(&arena)
	context.allocator = vmem.arena_allocator(&arena)
	s := library_state(true)
	defer library_state_free(s)
	f: Frame
	library_frame(t, s, &f)
	palette_open(t, s, &f)
	for _ in 0 ..< 20 {
		library_frame(t, s, &f)
	}
	r := node_box(s, "Settings").rect
	x, y := r.x + r.w / 2, r.y + r.h / 2
	library_frame(t, s, &f, {kind = .Mouse_Move, x = x, y = y})
	library_frame(t, s, &f)
	at := s.palette.selected
	testing.expect_value(t, app.palette_entries(s, "")[at].name, "Settings")
	testing.expect(t, ui.text_focused(), "the field keeps the focus")
	library_frame(t, s, &f, key(.Down))
	library_frame(t, s, &f)
	testing.expect_value(t, s.palette.selected, at + 1)
	library_frame(t, s, &f, {kind = .Mouse_Down, x = 5, y = 5, button = .Left, click_count = 1})
	testing.expect(t, !ui.menu_is_open(app.PALETTE) && !app.settings_showing(s))

	palette_open(t, s, &f)
	for _ in 0 ..< 20 {
		library_frame(t, s, &f)
	}
	library_frame(t, s, &f, {kind = .Mouse_Move, x = x, y = y}, {kind = .Mouse_Down, x = x, y = y, button = .Left, click_count = 1})
	library_frame(t, s, &f, {kind = .Mouse_Up, x = x, y = y, button = .Left})
	testing.expect(t, app.settings_showing(s))
}

// A pairing dialog closes only with Escape or its own buttons, so Cmd-K
// leaves it alone.
@(test)
palette_stays_closed_under_a_dialog :: proc(t: ^testing.T) {
	arena: vmem.Arena
	_ = vmem.arena_init_growing(&arena)
	defer vmem.arena_destroy(&arena)
	context.allocator = vmem.arena_allocator(&arena)
	s := library_state(true)
	defer library_state_free(s)
	f: Frame
	library_frame(t, s, &f)
	app.pair_open(s, {name = app.small("Kitchen"), address = app.small("192.168.1.20:7700")}, false)
	library_frame(t, s, &f)
	library_frame(t, s, &f, key(.K, {ui.PRIMARY}))
	library_frame(t, s, &f)
	testing.expect(t, ui.menu_is_open(app.PAIR_DIALOG) && s.ui.menu_modal)
}

@(test)
palette_opens_the_device_menu :: proc(t: ^testing.T) {
	arena: vmem.Arena
	_ = vmem.arena_init_growing(&arena)
	defer vmem.arena_destroy(&arena)
	context.allocator = vmem.arena_allocator(&arena)
	s := library_state(true)
	defer library_state_free(s)
	f: Frame
	library_frame(t, s, &f)
	palette_open(t, s, &f)
	library_frame(t, s, &f, type_text(&f, "devices"))
	library_frame(t, s, &f, key(.Return))
	library_frame(t, s, &f)
	testing.expect(t, ui.menu_is_open(app.DEVICE_MENU))
	testing.expect(t, node_box(s, "This computer") != nil)
}
