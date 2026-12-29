// The library screen, laid out like spotifast: a resizable sidebar of
// playlists, the main view with the playlist's track table, and the 88 pt
// player bar along the bottom. The data comes from data.odin: TIDAL, or
// the fake data with TIDALFAST_FAKE=1.
package app

import "core:fmt"
import "core:math"
import "core:math/rand"
import "core:strconv"
import "core:strings"

import "../audio"
import "../render"
import "../text"
import "../ui"

// Neutral greys and a cyan accent.
WINDOW_BG :: render.Color{0x10 / 255.0, 0x10 / 255.0, 0x10 / 255.0, 1}
PANEL :: render.Color{0x16 / 255.0, 0x16 / 255.0, 0x16 / 255.0, 1}
SURFACE :: render.Color{0x1f / 255.0, 0x1f / 255.0, 0x1f / 255.0, 1}
SURFACE_ACTIVE :: render.Color{0x31 / 255.0, 0x31 / 255.0, 0x31 / 255.0, 1}
// Row highlights: a selected row, or the open playlist, is a step brighter
// than a hovered one. Solid, one set per background, because the renderer
// blends in linear light, where a few percent of white over a dark grey
// comes out far brighter than the same numbers in CSS.
Row_Colors :: struct {
	selected, hover, selected_hover: render.Color,
}

SIDEBAR_ROWS :: Row_Colors {
	selected       = {0x25 / 255.0, 0x25 / 255.0, 0x25 / 255.0, 1},
	hover          = {0x1d / 255.0, 0x1d / 255.0, 0x1d / 255.0, 1},
	selected_hover = {0x2a / 255.0, 0x2a / 255.0, 0x2a / 255.0, 1},
}
SIDEBAR_SELECTED_BORDER :: render.Color{0x33 / 255.0, 0x33 / 255.0, 0x33 / 255.0, 1}
SIDEBAR_SELECTED_SHADOW :: ui.Shadow{blur = 2, y = 1, alpha = 0.35}

// sidebar_selected styles the next box as a lit sidebar row, raised a little
// with a hairline border and a soft shadow, when current.
sidebar_selected :: proc(current: bool) {
	row_highlight(SIDEBAR_ROWS, current)
	if current {
		ui.set_next_border_color(SIDEBAR_SELECTED_BORDER)
		ui.set_next_shadow(SIDEBAR_SELECTED_SHADOW)
		ui.set_next_flags({.Draw_Border, .Draw_Shadow})
	}
}

LIST_ROWS :: Row_Colors {
	selected       = {0x21 / 255.0, 0x21 / 255.0, 0x21 / 255.0, 1},
	hover          = {0x1a / 255.0, 0x1a / 255.0, 0x1a / 255.0, 1},
	selected_hover = {0x28 / 255.0, 0x28 / 255.0, 0x28 / 255.0, 1},
}

row_highlight :: proc(colors: Row_Colors, selected: bool) {
	ui.set_next_background(colors.selected if selected else {})
	ui.set_next_hover_color(colors.selected_hover if selected else colors.hover)
}
OUTLINE :: render.Color{0x2c / 255.0, 0x2c / 255.0, 0x2c / 255.0, 1}
TEXT :: render.Color{0xf3 / 255.0, 0xf3 / 255.0, 0xf3 / 255.0, 1}
SECONDARY :: render.Color{0xad / 255.0, 0xad / 255.0, 0xad / 255.0, 1}
NAV_TEXT :: render.Color{0xd6 / 255.0, 0xd6 / 255.0, 0xd6 / 255.0, 1} // the sidebar's Home and Search when not lit
QUIET :: render.Color{0x8f / 255.0, 0x8f / 255.0, 0x8f / 255.0, 1} // the sidebar's subtitles
DIM :: render.Color{0x74 / 255.0, 0x74 / 255.0, 0x74 / 255.0, 1}
ACCENT :: render.Color{0, 1, 1, 1}
PLAYBACK_ERROR :: render.Color{0xf0 / 255.0, 0x8a / 255.0, 0x6c / 255.0, 1}

SIDEBAR_MIN :: 210
SIDEBAR_MAX :: 600
SIDEBAR_DEFAULT :: 250
MAIN_MIN :: 360 // the sidebar stops growing before the main view gets narrower
HANDLE_W :: 5
PLAYER_BAR_H :: 88
PLAYER_COVER :: 56
STATUS_BAR_H :: 22
// The player bar's blur of the views under it.
BAR_BLUR :: 24
BAR_SATURATION :: 1.55
BAR_TINT :: render.Color{PANEL.r, PANEL.g, PANEL.b, 0.72}
PLAY_GLASS :: render.Color{1, 1, 1, 0.045} // the play button's tint
TRACK_ROW_H :: 56
PLAYLIST_ROW_H :: 50 // a playlist and the gap under it
PLAYLIST_GAP :: 2
PLAYLIST_COVER :: 36
HEADER_H :: 34
NAV_ROW_H :: 32 // Home and Search
NAV_GAP :: 2 // between Home and Search
NAV_TOP :: 4 // on macOS, between the room for the window's buttons and Home
HEADING_GAP :: 16 // between Search and the Your Library heading
HEADING_H :: 28
SIDEBAR_HEAD_H :: 2 * NAV_ROW_H + NAV_GAP + HEADING_GAP + HEADING_H // under sidebar_top, above the playlists
SIDEBAR_LIST_TOP :: 4 // between the heading and the first playlist
SIDEBAR_PAD :: 8 // between the sidebar's edges and its rows
ROW_PAD :: 10 // between a sidebar row's edge and its icon
SIDEBAR_INDENT :: SIDEBAR_PAD + ROW_PAD // where the icons, the heading and the search text start
LIST_PAD :: 16 // between the main view's sides and its rows
LIST_PAD_Y :: 8 // above the first row and below the last
NAV_PAD :: 8 // between Back and Forward and the main view's left edge, and its top without a titlebar
NAV_BUTTON_W :: 34
NAV_BUTTON_H :: 34
NAV_W :: 2 * NAV_BUTTON_W + 1 // the two and the line between them
NAV_H :: NAV_BUTTON_H + 2 * NAV_PAD // the room kept for them at the top without a titlebar
NAV_SHADOW_FADE :: 16 // points of scrolling over which their shadow fades in

Library :: struct {
	sidebar_w:     f32,
	drag_from_w:   f32, // sidebar width when the handle was pressed
	playlist:      int,
	selected:      int, // track row, -1 for none
	playing:       int, // the row playing in this list, -1 for none
	menu_row:      int, // the row the context menu is for
	menu_track:    i64, // row_key of menu_row when the menu opened
	menu_list:     u64, // list_gen when the menu opened
	item_menu:     Item_Menu,
	playing_menu:  [2]int, // playing_menu_key when the playing track's menu opened
	list_gen:      u32, // goes up when a sidebar entry or another list opens
	scrolled_gen:  u32, // the list_gen the track list's scroll offset is for
	drop_target:   int, // the playlist under a dragged row this frame, -1 for none
	status:        Status,
	status_track:  int,
	status_list:   int,
	status_name:   Small, // with .Copied_Item
	top_row:       int, // the first row in view, last frame
	top_offset:    f32, // how far it was scrolled past
	anchor_row:    int, // scroll this row to the top, -1 for none; see rows_moved
	anchor_offset: f32,
	songs:         Songs_Total, // list_songs's sum, for the header
	nav_float:     f32, // this frame's shadow under Back and Forward, 0 to 1 (nav_float)
	play_waiting:  bool, // the list Play_Place opened plays once it can
	play_gen:      u32, // its list_gen
	play_order:    Play_Order,
	reveal:        Reveal,
	table_shown:   bool, // the last frame had the track list
}

// Songs_Total is the open list's length in seconds, and the list_gen,
// count, loaded rows and moves it was summed at: any change to the rows
// changes one of them.
Songs_Total :: struct {
	key:     [4]u64,
	seconds: int,
}

Status :: enum u8 {
	None,
	Added,
	Copied,
	Copied_Page, // the link to the open artist, album or playlist
	Copied_Item, // the link to status_name, from a menu
	Adding,
	Already_In,
	Add_Failed,
}

PLAYLISTS := [?]string {
	"Liked Songs",
	"Discover Weekly",
	"Release Radar",
	"Daily Mix 1",
	"Daily Mix 2",
	"Late Night Jazz",
	"Polskie hity",
	"Deep Focus",
	"Workout Bangers",
	"Coffee & Rain",
	"夜のドライブ",
	"K-Pop Rising",
	"أغاني عربية",
	"Indie Summer 2024",
	"Classical Essentials",
	"Road Trip 🚗",
	"Lo-fi Beats",
	"90s Rock Anthems",
	"Ambient Sleep",
	"Hebrew Classics",
	"Morning Acoustic",
	"Dance Floor Fillers",
	"Old School Hip Hop",
	"Film Scores",
	"Rainy Day Piano",
	"Synthwave Nights",
	"Bossa Nova Brasil",
	"Chill Electronic",
	"Sunday Brunch",
	"Party Mix",
	"Throwback Thursday",
	"Songs to Sing in the Car",
}

// Track_Columns is the width of each column in the track table; 0 hides it.
// The title takes what's left.
Track_Columns :: struct {
	number, cover, album, added, heart, duration, more: f32,
}

// List_Kind is what the open list is, which picks its header and its
// columns.
List_Kind :: enum u8 {
	Playlist, // a playlist or Liked Songs, the only lists with dates added
	Album, // every row is the same album, so no cover or album column
	Artist, // an artist's top tracks
	Search, // the songs found
}

// list_kind is the open list's kind. The fake data's .None is its
// playlists, and so is the real data's before a list opens.
list_kind :: proc(s: ^State) -> List_Kind {
	source := s.search.fake_source if s.data.fake else s.data.view.source
	#partial switch source {
	case .Album:
		return .Album
	case .Artist:
		return .Artist
	case .Search:
		return .Search
	}
	return .Playlist
}

// track_columns follows spotifast: the album shows above 560 pt and the date
// added above 760, in lists that have them.
track_columns :: proc(width: f32, kind: List_Kind) -> Track_Columns {
	album := kind == .Album
	return {
		number = 44,
		cover = 0 if album else 52,
		album = clamp(width * 0.28, 140, 360) if width > 560 && !album else 0,
		added = 120 if kind == .Playlist && width > 760 else 0,
		heart = 36,
		duration = 56,
		more = 36,
	}
}

sidebar_limit :: proc(window_w: f32) -> f32 {
	return clamp(window_w - HANDLE_W - MAIN_MIN, SIDEBAR_MIN, SIDEBAR_MAX)
}

library_init :: proc(lib: ^Library) {
	lib^ = {
		sidebar_w   = SIDEBAR_DEFAULT,
		selected    = -1,
		playing     = -1,
		menu_row    = -1,
		drop_target = -1,
		anchor_row  = -1,
	}
}

draw_library :: proc(s: ^State, w, h: f32) {
	lib := &s.library
	ui.text_style(.Regular, 13, TEXT)
	lib.sidebar_w = clamp(lib.sidebar_w, SIDEBAR_MIN, sidebar_limit(w))
	lib.drop_target = -1

	ui.set_next_background(WINDOW_BG)
	bg := ui.box_make("", {.Draw_Background}, ui.fill(), ui.fill())
	bg.child_axis = .Y
	ui.parent(bg)
	// The views' sizes come from the window's, worked out here and passed
	// down, so a scroll view knows how many rows fill it while it's built.
	body_h := h - status_bar_h(s) - (PLAYER_BAR_H if !s.blur_reference && !s.bar_over_content else 0)
	{
		ui.row("body", {}, ui.fill(), ui.px(body_h))
		draw_sidebar(s, body_h)
		draw_sidebar_handle(s, w)
		draw_main_view(s, w - lib.sidebar_w - HANDLE_W, body_h)
	}
	if !s.blur_reference {
		draw_player_bar(s, w, h)
	}
	if s.status_bar {
		draw_status_bar(s)
	}
	draw_toast(s, w, h - status_bar_h(s) - (0 if s.blur_reference else PLAYER_BAR_H))
	draw_track_menu(s)
	draw_item_menu(s)
	draw_playing_menu(s)
	draw_device_menus(s)
	draw_drag_ghost(s)
	library_shortcuts(s)
	draw_palette(s, w, h)
}

VOLUME_STEP :: 0.1

// The keys library_shortcuts takes for the player bar's buttons, shown in
// their tooltips.
PLAY_HINT :: "Space"
NEXT_HINT :: "⌘→" when ODIN_OS == .Darwin else "Ctrl+→"
PREVIOUS_HINT :: "⌘←" when ODIN_OS == .Darwin else "Ctrl+←"

// library_shortcuts runs the shortcuts that work anywhere in the library,
// with the keys the views didn't take, and the mouse's Back and Forward. A
// text field keeps its own keys.
library_shortcuts :: proc(s: ^State) {
	if ui.take_button(.Back) {
		pending_set(s, Go_Back{})
	}
	if ui.take_button(.Forward) {
		pending_set(s, Go_Forward{})
	}
	// On the search page the field takes these itself (focus_shortcut).
	for ui.take_key(.F, {ui.PRIMARY}) || ui.take_key(.L, {ui.PRIMARY}) {
		if ui.menu_is_open(PALETTE) {
			ui.close_menu()
		}
		pending_set(s, Search_Place{})
	}
	for ui.take_key(.K, {ui.PRIMARY}, repeats = false) {
		palette_toggle(s)
	}
	if ui.text_focused() {
		return
	}
	for ui.take_key(.Space, repeats = false) {
		playback_toggle(s)
		ui.data_changed()
	}
	for ui.take_key(.Right, {ui.PRIMARY}) {
		playback_next(s)
		ui.data_changed()
	}
	for ui.take_key(.Left, {ui.PRIMARY}) {
		playback_previous(s)
		ui.data_changed()
	}
	for ui.take_key(.Up, {ui.PRIMARY}) {
		step_volume(s, VOLUME_STEP)
		ui.data_changed()
	}
	for ui.take_key(.Down, {ui.PRIMARY}) {
		step_volume(s, -VOLUME_STEP)
		ui.data_changed()
	}
}

// draw_history_buttons is Back and Forward through the places visited
// (History), a pill over the main view's top left corner, built after the
// view so it stays on top as the view scrolls under it.
draw_history_buttons :: proc(s: ^State) {
	pos := [2]f32{NAV_PAD, (nav_h(s) - NAV_BUTTON_H) / 2}
	if s.library.nav_float > 0 {
		// A box of its own, so the shadow fades without the pill.
		ui.set_next_radius(NAV_BUTTON_H / 2)
		shadow := ui.box_make("", {.Floating_X, .Floating_Y, .Draw_Shadow}, ui.px(NAV_W), ui.px(NAV_BUTTON_H))
		shadow.fixed_pos = pos
		shadow.opacity = s.library.nav_float
	}
	ui.set_next_background(SURFACE)
	ui.set_next_border_color(OUTLINE)
	ui.set_next_radius(NAV_BUTTON_H / 2)
	pill := ui.row("history", {.Floating_X, .Floating_Y, .Clickable, .Click_Shield, .Draw_Background, .Draw_Border}, ui.px(NAV_W), ui.px(NAV_BUTTON_H))
	pill.fixed_pos = pos
	if history_button(text.ICON_CARET_LEFT + "###back", "Back", history_can_back(s)).clicked {
		pending_set(s, Go_Back{})
	}
	history_divider()
	if history_button(text.ICON_CARET_RIGHT + "###forward", "Forward", history_can_forward(s)).clicked {
		pending_set(s, Go_Forward{})
	}
}

// nav_reserve is the room for Back and Forward that the view under them
// keeps at the top of its scroll view, so that it scrolls under them: all
// of it on Home, Settings, the artist page, a track list and the search results. The
// empty search page and an artist's grid keep their headers still, and a
// view under the login notice is clear of them, so the main view keeps the
// room above those instead.
nav_reserve :: proc(s: ^State) -> f32 {
	if login_notice_shown(s) {
		return 0
	}
	if home_showing(s) || settings_showing(s) {
		return nav_h(s)
	}
	if p := artist_place(s); p != nil {
		_, grid := p.artist_view.(Artist_Grid)
		return 0 if grid else nav_h(s)
	}
	return 0 if search_page_showing(s) && !search_showing(s) else nav_h(s)
}

// nav_h is the room for Back and Forward at the top of the main view: the
// titlebar, so they're centred level with the window's buttons, or NAV_H
// without one.
nav_h :: proc(s: ^State) -> f32 {
	return max(s.titlebar_h, NAV_H)
}

// nav_float sets the shadow under Back and Forward for a view that keeps
// their room and has scrolled offset points under them, less what covers
// the view there, such as the track list's pinned bar. Docked at the top
// of the view or on the bar they cast none.
nav_float :: proc(s: ^State, offset: f32, covered: f32 = 0) {
	if nav_reserve(s) > 0 {
		s.library.nav_float = clamp(offset / NAV_SHADOW_FADE, 0, 1) * (1 - covered)
	}
}

// bar_inset is how much of a view that reaches the window's bottom the
// player bar covers.
bar_inset :: proc(s: ^State) -> f32 {
	return PLAYER_BAR_H if s.bar_over_content else 0
}

// history_divider is the line between Back and Forward.
history_divider :: proc() {
	ui.column("", {}, ui.px(1), ui.fill())
	ui.spacer(ui.fill())
	ui.set_next_background(SURFACE_ACTIVE)
	ui.box_make("", {.Draw_Background}, ui.fill(), ui.px(18))
	ui.spacer(ui.fill())
}

history_button :: proc(id, name: string, enabled: bool) -> ui.Signal {
	flags := ui.Box_Flags{.Clickable, .Focusable, .Draw_Text, .Draw_Hot_Effects, .Draw_Active_Effects}
	if !enabled {
		flags += {.Disabled}
	}
	ui.text_style(.Icon, 18, TEXT if enabled else DIM)
	ui.set_next_text_align(.Center)
	ui.set_next_radius(NAV_BUTTON_H / 2)
	b := ui.box_make(id, flags, ui.px(NAV_BUTTON_W), ui.fill())
	ui.accessible(b, .Button, name)
	return ui.signal(b)
}

// sidebar_top is the room above Home. On macOS, and on Linux with the
// window's buttons on the left, it's as tall as the main view's room for
// Back and Forward, which holds the buttons, and moves the window.
// Elsewhere Home is as far from the top as the rows are from the sides.
sidebar_top :: proc(s: ^State) -> f32 {
	when ODIN_OS == .Darwin {
		return nav_h(s) + NAV_TOP
	} else {
		return nav_h(s) + NAV_TOP if window_buttons_left(s) else SIDEBAR_PAD
	}
}

// draw_sidebar is the sidebar, h tall: Home, Search, the Your Library
// heading, the playlists under them and the user row at the bottom, above
// the player bar.
draw_sidebar :: proc(s: ^State, h: f32) {
	lib := &s.library
	ui.set_next_background(PANEL)
	ui.column("sidebar", {.Draw_Background, .Clip}, ui.px(lib.sidebar_w), ui.fill())
	top := sidebar_top(s)
	ui.box_make("", {.Window_Drag} if s.titlebar_h > 0 else {}, ui.fill(), ui.px(top))
	draw_home_entry(s)
	ui.spacer(ui.px(NAV_GAP))
	draw_search_entry(s)
	ui.spacer(ui.px(HEADING_GAP))
	{
		ui.row("", {}, ui.fill(), ui.px(HEADING_H))
		ui.spacer(ui.px(SIDEBAR_INDENT))
		ui.text_style(.Semibold, 11, DIM)
		heading := ui.label("Your Library", ui.fill(), ui.fill())
		ui.accessible(heading, .Static_Text, heading.label)
	}
	ui.spacer(ui.px(SIDEBAR_LIST_TOP))
	list_h := h - top - SIDEBAR_HEAD_H - SIDEBAR_LIST_TOP - LIST_PAD_Y - USER_ROW_H - bar_inset(s)
	{
		list := ui.scroll_view("playlists", ui.px(lib.sidebar_w), ui.px(list_h))
		list.pad.x = SIDEBAR_PAD
		ui.accessible(list, .List, "Playlists")
		{
			rows := ui.virtual_rows(list, sidebar_count(s), PLAYLIST_ROW_H)
			for i in rows.first ..< rows.last {
				draw_playlist_row(s, i)
				ui.spacer(ui.px(PLAYLIST_GAP))
			}
			sidebar_prefetch(s, rows.first - COVER_PREFETCH_ROWS, rows.first)
			sidebar_prefetch(s, rows.last, rows.last + COVER_PREFETCH_ROWS)
		}
		ui.spacer(ui.px(LIST_PAD_Y))
	}
	ui.spacer(ui.px(LIST_PAD_Y))
	draw_user_row(s)
}

// draw_playlist_row is sidebar entry i: its cover, name and number of
// songs, lit while it's open, its name in the accent while the queue came
// from it, with level bars while that plays.
@(private = "file")
draw_playlist_row :: proc(s: ^State, i: int) {
	lib := &s.library
	entry := sidebar_entry(s, i)
	current := playlist_showing(s, i)
	queued := sidebar_queued(s, i)
	ui.set_next_radius(10)
	sidebar_selected(current)
	item := ui.row(cat("##playlist", num(i)), {.Clickable, .Focusable, .Draw_Background, .Draw_Hot_Effects, .Draw_Border, .Instant_Hover}, ui.fill(), ui.px(PLAYLIST_ROW_H - PLAYLIST_GAP))
	ui.accessible(item, .Row, cat(entry.name, ", ", entry.subtitle), selected = current)
	if ui.drop_hover(item) {
		item.border_color = ACCENT
		lib.drop_target = i
	}
	if track, ok := ui.dropped(item); ok {
		add_to_list(s, int(track), i)
	}
	sig := ui.signal(item)
	if sig.clicked {
		pending_set(s, Playlist_Place{index = i})
	}
	if sig.double_clicked {
		pending_set(s, Play_Place{Playlist_Place{index = i}, .Keep})
	}
	if sig.right_clicked {
		open_entry_menu(s, i)
	}
	ui.spacer(ui.px(8))
	cover_art(s, .Playlist, entry.image, entry.seed, PLAYLIST_COVER, ui.px(PLAYLIST_COVER), radius = 6)
	ui.spacer(ui.px(10))
	{
		// The two lines, 33 pt, centred in the row.
		ui.column("", {}, ui.fill(), ui.fill()).pad.y = (PLAYLIST_ROW_H - PLAYLIST_GAP - 33) / 2
		ui.text_style(.Medium, 13, ACCENT if queued else TEXT)
		ui.label(entry.name, ui.fill(), ui.px(16))
		ui.spacer(ui.px(2))
		ui.text_style(.Regular, 12, QUIET)
		ui.label(entry.subtitle, ui.fill(), ui.px(15))
	}
	if queued && playback_playing(s) {
		draw_level_bars()
	}
	ui.spacer(ui.px(8))
}

// playlist_showing says whether the main view shows sidebar entry i.
playlist_showing :: proc(s: ^State, i: int) -> bool {
	return s.library.playlist == i && !s.search.browsing && !home_showing(s) && !settings_showing(s) && !search_page_showing(s)
}

// draw_level_bars is four short bars in the accent, standing for sound. They
// stay still, so a playing playlist asks for no frames.
@(private = "file")
draw_level_bars :: proc() {
	ui.row("", {}, ui.px(20), ui.fill())
	ui.spacer(ui.fill())
	bars := [4]f32{7, 12, 5, 9}
	for bar_h, j in bars {
		if j > 0 {
			ui.spacer(ui.px(2))
		}
		ui.column("", {}, ui.px(2), ui.fill())
		ui.spacer(ui.fill())
		ui.set_next_background(ACCENT)
		ui.set_next_radius(1)
		ui.box_make("", {.Draw_Background}, ui.px(2), ui.px(bar_h))
		ui.spacer(ui.px(18)) // the tallest bar centred in the row
	}
	ui.spacer(ui.fill())
}

@(private = "file")
sidebar_prefetch :: proc(s: ^State, first, last: int) {
	for i in max(first, 0) ..< min(last, sidebar_count(s)) {
		cover_want(s, .Playlist, sidebar_image(s, i), PLAYLIST_COVER, PRIORITY_COVER_NEAR)
	}
}

draw_sidebar_handle :: proc(s: ^State, window_w: f32) {
	lib := &s.library
	handle := ui.row("sidebar_handle", {.Clickable}, ui.px(HANDLE_W), ui.fill())
	sig := ui.signal(handle)
	if sig.pressed {
		lib.drag_from_w = lib.sidebar_w
	}
	if sig.held || sig.released {
		lib.sidebar_w = clamp(lib.drag_from_w + sig.drag_delta.x, SIDEBAR_MIN, sidebar_limit(window_w))
	}
	// The sidebar's background runs up to the line.
	ui.set_next_background(PANEL)
	ui.box_make("", {.Draw_Background}, ui.px(2), ui.fill())
	ui.set_next_background(mix(OUTLINE, ACCENT, max(handle.hot_t, handle.active_t)))
	ui.box_make("", {.Draw_Background}, ui.px(1), ui.fill())
}

// draw_main_view is the view the history's current place shows, main_w
// wide and h tall, with Back and Forward over it.
draw_main_view :: proc(s: ^State, main_w, h: f32) {
	ui.column("main", {.Clip}, ui.fill(), ui.fill())
	// Before anything: a search it sends replaces the results the view
	// would otherwise have built already, and results keep the room for
	// Back and Forward where the empty page doesn't.
	if search_page_showing(s) {
		search_tick(s)
	}
	// The room for Back and Forward, over the view when it keeps the room
	// itself. Like a toolbar, it moves the window.
	under := nav_reserve(s) > 0
	if s.titlebar_h > 0 {
		strip := ui.box_make("", {.Window_Drag}, ui.px(main_w), ui.px(nav_h(s)))
		if under {
			strip.flags += {.Floating_X, .Floating_Y}
		}
	} else if !under {
		ui.spacer(ui.px(nav_h(s)))
	}
	draw_login_notice(s)
	s.library.nav_float = 0
	view_h := h - (0 if under else nav_h(s)) - (LOGIN_NOTICE_H if login_notice_shown(s) else 0)
	draw_view(s, main_w, view_h)
	draw_history_buttons(s)
	if search_page_showing(s) {
		draw_search_bar(s, main_w)
	}
}

// draw_view is what the history's current place shows in the main view,
// w wide and h tall.
draw_view :: proc(s: ^State, w, h: f32) {
	s.library.table_shown = false
	if home_showing(s) {
		draw_home(s, w, h)
		return
	}
	if settings_showing(s) {
		draw_settings(s, w, h)
		return
	}
	if p := artist_place(s); p != nil {
		if _, table := p.artist_view.(Artist_Top_Tracks); !table {
			draw_artist(s, p, w, h)
			return
		}
	}
	if search_page_showing(s) {
		draw_search_page(s, w, h)
		return
	}
	draw_track_list(s, w, h)
}

// draw_track_list is the open list as one scroll view: its header (see
// list_header.odin), the column headings, the rows and, for an album, its
// footer. Row 0 is at the header's rows_top, which the anchor, the
// benchmarks and the keyboard's scrolling all go by. The view is main_w
// wide and view_h tall.
draw_track_list :: proc(s: ^State, main_w, view_h: f32) {
	lib := &s.library
	lib.table_shown = true
	kind := list_kind(s)
	cols := track_columns(main_w - 2 * LIST_PAD, kind)
	// Durations are m:ss however long, so the widest has the longest
	// track's count of minute digits.
	cols.duration = max(cols.duration, ui.counter_width(.Regular, 13, cat(num(max(s.data.view.longest / 60, 10)), ":00")) + 2 * CELL_PAD)
	h := list_header(kind, main_w, nav_reserve(s))
	rows_top := header_rows_top(h)
	n := view_count(s)
	art := hero_art(s, kind, h)
	artist := album_artist_page(s) if kind == .Album else nil
	defer draw_list_menu(s, kind)

	list := ui.scroll_view("tracks", ui.px(main_w), ui.px(view_h), inset_end = bar_inset(s), bar_top = window_bar_top(s))
	// One scroll view shows every list, so its offset belongs to the list
	// that was open. A refresh keeps list_gen, and the anchor below.
	if lib.scrolled_gen != lib.list_gen {
		lib.scrolled_gen = lib.list_gen
		list.view_off.y, list.view_off_target.y = 0, 0
	}
	history_scroll(s, list)
	reveal_scroll(s, list, rows_top, header_pinned_h(h), view_h)
	if s.bench.running && s.bench.ui {
		list.view_off.y = rows_top + bench_offset(s, view_h)
		list.view_off_target.y = list.view_off.y
	} else if s.data.bench.running {
		list.view_off.y = rows_top + cover_bench_offset(s, list)
		list.view_off_target.y = list.view_off.y
	} else if lib.anchor_row >= 0 {
		list.view_off.y = rows_top + f32(lib.anchor_row) * TRACK_ROW_H + lib.anchor_offset
		list.view_off_target.y = list.view_off.y
	}
	lib.anchor_row = -1
	// In the header top_offset is negative: the view is above row 0.
	lib.top_row = max(int(math.floor((list.view_off.y - rows_top) / TRACK_ROW_H)), 0)
	lib.top_offset = list.view_off.y - rows_top - f32(lib.top_row) * TRACK_ROW_H

	if list.view_off.y < header_table_y(h) && kind == .Search {
		draw_search_hero(s, h, list.view_off.y)
	} else if list.view_off.y < header_table_y(h) {
		draw_list_hero(s, h, kind, art, artist)
		draw_list_actions(s, kind, h)
	} else {
		ui.spacer(ui.px(header_table_y(h)))
	}
	table_header(cols)
	{
		// A keyed parent of its own, so the arrow keys find no other box
		// to move the focus to and reach table_keys.
		ui.column("rows_group", {}, ui.fill(), ui.children_sum())
		table := ui.column("rows", {.Focusable, .No_Focus_Ring}, ui.fill(), ui.children_sum())
		table.pad = {LIST_PAD, LIST_PAD_Y}
		ui.accessible(table, .Table, view_title(s))
		pinned := header_pinned_h(h)
		first_shown := int(math.ceil((list.view_off.y + pinned - rows_top) / TRACK_ROW_H))
		if table_keys(s, table, n, view_h - pinned, first_shown) {
			// Clear of the pinned bar and headings, with the padding above
			// and below, so the first and last rows show it.
			y := rows_top + f32(lib.selected) * TRACK_ROW_H
			ui.scroll_to(list, y - pinned - LIST_PAD_Y, y + TRACK_ROW_H + LIST_PAD_Y)
		}
		rows := ui.virtual_rows(list, n, TRACK_ROW_H, rows_top)
		for i in rows.first ..< rows.last {
			track_row(s, i, cols)
		}
		if cols.cover > 0 {
			cover_prefetch(s, rows.first - COVER_PREFETCH_ROWS, rows.first, 40)
			cover_prefetch(s, rows.last, rows.last + COVER_PREFETCH_ROWS, 40)
		}
	}
	if kind == .Album {
		draw_album_footer(s, list, view_h, artist, rows_top + f32(n) * TRACK_ROW_H + LIST_PAD_Y, main_w - list.gutter)
	}
	draw_pinned_header(s, list, h, cols, art)
}

// table_header is the column headings over the rows, and the line under
// them, across the whole view when pinned over it.
table_header :: proc(cols: Track_Columns, pinned := false) {
	{
		ui.row("", {}, ui.fill(), ui.px(HEADER_H))
		ui.text_style(.Regular, 12, SECONDARY)
		ui.spacer(ui.px(LIST_PAD + 8))
		ui.set_next_text_align(.Center)
		ui.label("#", ui.px(cols.number), ui.fill())
		ui.spacer(ui.px(cols.cover))
		ui.label("Title", ui.fill(), ui.fill())
		cell("Album", cols.album, .Left)
		cell("Date added", cols.added, .Left)
		if cols.heart > 0 {
			ui.spacer(ui.px(cols.heart))
		}
		cell("Time", cols.duration, .Right)
		ui.spacer(ui.px(cols.more + 8 + LIST_PAD))
	}
	ui.row("", {}, ui.fill(), ui.px(1))
	inset: f32 = 0 if pinned else LIST_PAD
	ui.spacer(ui.px(inset))
	ui.set_next_background(OUTLINE)
	ui.box_make("", {.Draw_Background}, ui.fill(), ui.fill())
	ui.spacer(ui.px(inset))
}

// table_keys moves the selection among the first count rows with the
// arrow keys while the table has the focus, and plays the selected row with
// Enter. A row selected past count, as in an artist's full top
// tracks, isn't one of them. It returns true when the selection moved, for
// the caller to scroll it into view. Page Up and Down go by view_h, the
// height the rows show in. The table has no focus ring: its selected row
// shows the focus, so the keyboard coming into it selects first_shown, the
// first row in view, when none is.
table_keys :: proc(s: ^State, list: ^ui.Box, count: int, view_h: f32, first_shown: int) -> (moved: bool) {
	lib := &s.library
	sel := lib.selected if lib.selected < count else -1
	if ui.has_focus(list) && ui.focus_visible() && sel < 0 && count > 0 {
		sel = clamp(first_shown, 0, count - 1)
		lib.selected = sel
	}
	if ui.signal(list).keyboard && sel >= 0 {
		play(s, sel)
	}
	if !ui.has_focus(list) {
		return
	}
	page := max(int(view_h / TRACK_ROW_H) - 1, 1)
	moved = true
	switch {
	case ui.take_key(.Down):
		sel += 1
	case ui.take_key(.Up):
		sel = sel - 1 if sel >= 0 else 0
	case ui.take_key(.Page_Down):
		sel += page
	case ui.take_key(.Page_Up):
		sel -= page
	case ui.take_key(.Home):
		sel = 0
	case ui.take_key(.End):
		sel = count - 1
	case:
		moved = false
	}
	if moved {
		lib.selected = clamp(sel, 0, count - 1)
	}
	return
}

track_row :: proc(s: ^State, i: int, cols: Track_Columns) {
	lib := &s.library
	track := view_row(s, i)
	if track == nil {
		loading_row(i, cols)
		return
	}
	s.measure.rows += 1
	ui.radius(6)
	selected := lib.selected == i
	row_highlight(LIST_ROWS, selected)
	row := ui.row(cat("##track", num(i)), {.Clickable, .Draw_Background, .Draw_Hot_Effects, .Instant_Hover}, ui.fill(), ui.px(TRACK_ROW_H))
	ui.accessible(row, .Row, cat(track.title, ", ", track.artist, ", ", track.album), selected = selected)
	sig := ui.signal(row)
	if sig.pressed || sig.right_clicked {
		lib.selected = i
	}
	// A press from an assistive app comes as a keyboard click.
	if sig.double_clicked || (sig.clicked && sig.keyboard) {
		lib.selected = i
		play(s, i)
	}
	if sig.right_clicked {
		open_track_menu(s, i, ui.right_click_pos())
	}
	if sig.dragging {
		ui.drag_begin(u64(i))
	}

	current := lib.playing == i
	ui.spacer(ui.px(8))
	{
		ui.text_style(.Regular, 14, ACCENT if current else SECONDARY)
		ui.set_next_text_align(.Center)
		ui.label(num(i + 1), ui.px(cols.number), ui.fill())
		if cols.cover > 0 {
			cover_art(s, .Album, track.cover, u32(i) * 2654435761 >> 7, 40, ui.px(cols.cover))
		}
	}
	{
		ui.column("", {}, ui.fill(), ui.fill()).pad.y = 9
		ui.set_next_text_pad(4)
		ui.set_next_font(.Medium)
		ui.set_next_font_size(14)
		ui.set_next_text_color(ACCENT if current else TEXT)
		title := ui.label(track.title, ui.fill(), ui.px(20))
		ui.accessible(title, .Static_Text, track.title)
		ui.text_style(.Regular, 13, SECONDARY)
		ui.flags({.Click_On_Release})
		if k, link := artist_links(s, track.artist, track.artists, 4, ui.px(18)); row_link(s, i, link) {
			go_to_artist(s, i, k)
		}
	}
	ui.text_style(.Regular, 13, SECONDARY)
	if cols.album > 0 {
		ui.row("", {}, ui.px(cols.album), ui.fill())
		ui.spacer(ui.px(CELL_PAD - 4))
		ui.flags({.Click_On_Release})
		ui.text_pad(4)
		if row_link(s, i, text_link(s, track.album, "###album", track.album_id != 0, ui.fill())) {
			go_to_album(s, i)
		}
	}
	cell(track.added, cols.added, .Left)
	key := i64(fake_row_index(s, i)) if s.data.fake else track.id
	liked := liked_has(&s.data, key)
	// The buttons show while the row is lit, which end_frame may settle
	// after this build: a row that scrolled under the mouse.
	heart_sig := heart_button("heart", liked, cat("Unlike " if liked else "Like ", track.title), TEXT, 1 if selected else 0, cols.heart)
	ui.show_on_hover(heart_sig.box, row)
	if heart_sig.clicked {
		lib.selected = i
		liked_toggle(s, key)
		ui.data_changed() // this frame drew the old heart
	}
	cell(track.duration, cols.duration, .Right)

	more, more_sig := icon_button("more", text.ICON_DOTS_THREE, cat("More options for ", track.title), TEXT, 1 if selected else 0, cols.more)
	ui.show_on_hover(more, row)
	if more_sig.clicked {
		lib.selected = i
		open_track_menu(s, i, {more.rect.x, more.rect.y + more.rect.h})
	}
	ui.tooltip(more_sig, "More")
	ui.spacer(ui.px(8))
}

// icon_button is a square icon button of side, centred in the cell it sits
// in: the square is the click and hover area. id is its key, and the icon
// its label, so the icon can change. hot is its opacity, so 0
// hides it while it still clicks. Returns the button's box for anything
// anchored to it, such as a menu. flags adds to the button's, such as
// Focusable for one outside a row. Its corners, background and hover colour
// come from the style stacks.
icon_button :: proc(id, icon, name: string, color: render.Color, hot: f32, side: f32, flags: ui.Box_Flags = {}, size: f32 = 16) -> (^ui.Box, ui.Signal) {
	ui.column("", {.Center_Children}, ui.px(side), ui.fill())
	ui.set_next_text_align(.Center)
	ui.set_next_font(.Icon)
	ui.set_next_font_size(size)
	ui.set_next_text_color(color)
	b := ui.box_make(id, {.Clickable, .Draw_Text, .Draw_Hot_Effects} + flags, ui.px(side), ui.px(side))
	b.label = icon
	b.opacity = hot
	ui.accessible(b, .Button, name)
	sig := ui.signal(b)
	return b, sig
}

// heart_button is a filled heart in the accent when the track is liked,
// and an outline in color at opacity hot otherwise (0 hides it, but it
// still clicks).
heart_button :: proc(id: string, liked: bool, name: string, color: render.Color, hot: f32, side: f32) -> ui.Signal {
	_, sig := icon_button(
		id,
		text.ICON_HEART_FILL if liked else text.ICON_HEART,
		name,
		ACCENT if liked else color,
		1 if liked else hot,
		side,
	)
	ui.tooltip(sig, "Remove from Liked Songs" if liked else "Save to Liked Songs")
	return sig
}

// row_link takes the signal of a link in row i of the track table, and
// returns true when it was clicked. A press, a right click or a drag on it
// does what it does on the row, so the link must have Click_On_Release.
row_link :: proc(s: ^State, i: int, sig: ui.Signal) -> bool {
	if sig.pressed || sig.right_clicked {
		s.library.selected = i
	}
	if sig.right_clicked {
		open_track_menu(s, i, ui.right_click_pos())
	}
	if sig.dragging {
		ui.drag_begin(u64(i))
	}
	return sig.clicked && !sig.dragging
}

// text_link is a link to an album or an artist when it has an id to open
// (the fake data goes by name), and plain text when it hasn't. It goes
// inside a row of its own, since it's only as wide as its text.
text_link :: proc(s: ^State, label, id: string, has_id: bool, height: ui.Size) -> ui.Signal {
	if !has_id && !s.data.fake {
		b := ui.label(label, ui.fill(), height)
		ui.accessible(b, .Static_Text, label)
		return {}
	}
	return ui.link(id, TEXT, height, label)
}

// artist_links shows the artists in joined, each a link to its top tracks,
// with the commas between them as plain text. Without refs the whole
// string is one link for the fake data and text otherwise. When they don't
// fit, the one that crosses the edge ends in an ellipsis and the rest get
// no room (Shrink_From_End), as the layout of this frame finds them. sig is
// the signal of the link that was clicked, pressed or dragged, and k says
// which artist it is. pad is the room left and right of the names.
artist_links :: proc(s: ^State, joined: string, refs: []Artist_Ref, pad: f32, height := ui.Size{}) -> (k: int, sig: ui.Signal) {
	box := ui.row("###artists", {.Clip, .Shrink_From_End}, ui.fill(), height if height.kind != .Null else ui.fill())
	box.pad.x = pad
	ui.text_pad(0)
	for j in 0 ..< max(len(refs), 1) {
		name, linked := joined, s.data.fake
		if len(refs) > 0 {
			name, linked = artist_name(joined, refs[j]), refs[j].id != 0
		}
		if j > 0 {
			ui.label(joined[refs[j - 1].end:refs[j].start], ui.text_size(0, 0), ui.fill())
		}
		if linked {
			link := ui.link(ARTIST_LINKS[j] if j < len(ARTIST_LINKS) else cat("###artist", num(j)), TEXT, ui.fill(), name)
			if link.clicked || link.pressed || link.right_clicked || link.dragging {
				k, sig = j, link
			}
		} else {
			b := ui.label(name, ui.text_size(0, 0), ui.fill())
			ui.accessible(b, .Static_Text, name)
		}
	}
	return
}

@(private = "file")
ARTIST_LINKS := [?]string{"###artist0", "###artist1", "###artist2", "###artist3", "###artist4", "###artist5", "###artist6", "###artist7"}

// loading_row stands in for a row whose page hasn't arrived: its number
// and grey bars where the cover and text go.
loading_row :: proc(i: int, cols: Track_Columns) {
	ui.row(cat("##track", num(i)), {}, ui.fill(), ui.px(TRACK_ROW_H))
	ui.spacer(ui.px(8))
	ui.text_style(.Regular, 14, DIM)
	ui.set_next_text_align(.Center)
	ui.label(num(i + 1), ui.px(cols.number), ui.fill())
	bar :: proc(w, h: f32, cell: ui.Size, color: render.Color) {
		ui.column("", {}, cell, ui.fill())
		ui.spacer(ui.fill())
		ui.set_next_background(color)
		ui.set_next_radius(4)
		ui.box_make("", {.Draw_Background}, ui.px(w), ui.px(h))
		ui.spacer(ui.fill())
	}
	if cols.cover > 0 {
		bar(40, 40, ui.px(cols.cover), SURFACE)
	}
	ui.spacer(ui.px(4))
	bar(180, 12, ui.fill(), SURFACE)
}

cell :: proc(s: string, width: f32, align: ui.Align) -> ^ui.Box {
	if width <= 0 {
		return nil
	}
	ui.set_next_text_pad(CELL_PAD)
	ui.set_next_text_align(align)
	return ui.label(s, ui.px(width), ui.fill())
}

CELL_PAD :: 12

// cat joins parts in the frame's memory. The views build ids and labels
// with it every frame, where fmt.tprintf costs several times as much.
cat :: proc(parts: ..string) -> string {
	return strings.concatenate(parts, context.temp_allocator)
}

// num is n in decimal, in the frame's memory.
num :: proc(n: int) -> string {
	return strconv.write_int(make([]u8, 24, context.temp_allocator), i64(n), 10)
}

// list_gen tells the open list from the lists before it.
list_gen :: proc(s: ^State) -> u64 {
	return u64(s.data.view.gen) << 32 | u64(s.library.list_gen)
}

// row_key tells row i of the open list from the other rows: its TIDAL id,
// or with the fake data its index in State.rows. -1 while it's loading.
row_key :: proc(s: ^State, i: int) -> i64 {
	row := view_row(s, i)
	if row == nil {
		return -1
	}
	return i64(fake_row_index(s, i)) if s.data.fake else row.id
}

// open_track_menu opens the track menu for row i, bound to the list and
// the track it was opened on.
open_track_menu :: proc(s: ^State, i: int, pos: [2]f32) {
	lib := &s.library
	lib.menu_row = i
	lib.menu_track = row_key(s, i)
	lib.menu_list = list_gen(s)
	ui.open_menu("track_menu", pos)
}

// track_menu_row is the row the track menu is for, or -1 when another list
// has replaced the one it opened on, or the row holds another track.
track_menu_row :: proc(s: ^State) -> int {
	lib := &s.library
	if lib.menu_list != list_gen(s) || row_key(s, lib.menu_row) != lib.menu_track {
		return -1
	}
	return lib.menu_row
}

// draw_track_menu offers what the row's data allows: the album and artist
// need their ids (the fake data goes by name), the link a TIDAL track id.
// Its actions wait for the end of the frame (see Pending): the player bar
// built above it shows the queue that Play replaces. It closes once its
// row is gone, and does nothing while it fades out.
draw_track_menu :: proc(s: ^State) {
	i := track_menu_row(s)
	if i < 0 && ui.menu_is_open("track_menu") {
		ui.close_menu(at_once = true)
	}
	row := view_row(s, i)
	if ui.menu("track_menu", MENU_W) {
		ui.text_style(.Regular, 13, TEXT)
		if ui.menu_item("Play", text.ICON_PLAY_OUTLINE, row_playable(s, i)).clicked {
			pending_set(s, Play_Row{index = i})
		}
		can_queue := row_playable(s, i) && queue_fixed(s)
		if ui.menu_item("Play next", text.ICON_LIST_PLUS, can_queue).clicked {
			pending_set(s, Queue_Row{i, true})
		}
		if ui.menu_item("Add to queue", text.ICON_QUEUE, can_queue).clicked {
			pending_set(s, Queue_Row{i, false})
		}
		if row == nil {
			return
		}
		like_item(s, row_key(s, i))
		go_to_items(s, row.album, row.album_id, row.cover, row.artist, row.artists, fake_row_index(s, i))
		if row.id > 0 {
			ui.menu_separator()
			if ui.menu_item("Copy song link", text.ICON_LINK).clicked {
				ui.copy_to_clipboard(track_link(row.id))
				set_status(s, .Copied, i)
			}
		}
	}
}

// draw_drag_ghost follows the mouse with the dragged row's title.
draw_drag_ghost :: proc(s: ^State) {
	lib := &s.library
	track, dragging := ui.drag_payload()
	if !dragging {
		return
	}
	ui.floating()
	ui.set_next_background(SURFACE_ACTIVE)
	ui.set_next_border_color(ACCENT if lib.drop_target >= 0 else OUTLINE)
	ui.set_next_radius(6)
	ghost := ui.row("drag_ghost", {.Floating_X, .Floating_Y, .Draw_Background, .Draw_Shadow, .Draw_Border}, ui.px(260), ui.px(40))
	ghost.fixed_pos = ui.mouse() + {12, 10}
	ghost.opacity = 0.95
	ui.text_style(.Medium, 13, TEXT)
	row := view_row(s, int(track))
	ui.set_next_text_pad(12)
	ui.label(row.title if row != nil else "", ui.fill(), ui.fill())
}

draw_player_bar :: proc(s: ^State, w, h: f32) {
	ui.set_next_background(BAR_TINT if s.bar_over_content else PANEL)
	bar := ui.column("player", {.Draw_Background}, ui.px(w), ui.px(PLAYER_BAR_H))
	if s.bar_over_content {
		// Over the bottom of the views, blurring them. Clickable so a press
		// on it doesn't reach the row under it.
		bar.flags += {.Draw_Backdrop, .Clickable, .Click_Shield, .Floating_X, .Floating_Y}
		bar.fixed_pos = {0, h - PLAYER_BAR_H - status_bar_h(s)}
		bar.backdrop = {blur = BAR_BLUR, saturation = BAR_SATURATION}
	}
	ui.set_next_background({1, 1, 1, 0.025})
	ui.box_make("", {.Draw_Background}, ui.fill(), ui.px(1))
	ui.row("", {}, ui.fill(), ui.fill())
	// Keep the transport centred until the title needs some of the room
	// on the right. At 480 pt leave room for the three icons on the right.
	tight := w < 640
	pad: f32 = 12 if tight else 18
	transport := clamp(math.round(w * 0.42), 208, TRANSPORT_MAX)
	sides := w - 2 * pad - transport
	title_side := min(max(sides / 2, 184), sides - EXTRAS_MIN)
	title_width := min(title_side - 8, 420)
	side := sides - title_side
	ui.spacer(ui.px(pad))

	item := playback_item(s)
	{
		area := ui.row("now_playing", {}, ui.px(title_width), ui.fill())
		defer if item != nil && ui.right_clicked_in(area) {
			open_playing_menu(s)
		}
		title := "Nothing playing"
		if item != nil {
			title = item.title
			cover_size: f32 = 44 if tight else PLAYER_COVER
			playing_cover(s, item, cover_size)
			ui.spacer(ui.px(8 if tight else 12))
		}
		ui.column("", {}, ui.fill(), ui.fill())
		ui.spacer(ui.fill())
		ui.text_style(.Semibold, 14, TEXT)
		if item == nil {
			ui.accessible(ui.label(title, ui.fill(), ui.px(20)), .Static_Text, title)
		} else {
			ui.row("", {}, ui.fill(), ui.px(20))
			if text_link(s, title, "###album", item.album_id != 0, ui.fill()).clicked {
				open_album(s, item.album_id, item.album, item.cover, item.row)
			}
			ui.spacer(ui.px(4))
			playing := playing_track(s)
			liked := liked_has(&s.data, playing)
			ui.radius(6)
			if heart_button("heart_bar", liked, "Unlike" if liked else "Like", SECONDARY, 1, 20).clicked {
				liked_toggle(s, playing)
				ui.data_changed()
			}
		}
		// A track that couldn't play says why in place of the artist, on
		// two lines when it's two sentences.
		msg := small_str(&s.playback.message)
		if msg == "" {
			ui.text_style(.Regular, 12, SECONDARY)
			if item == nil {
				ui.spacer(ui.px(18))
			} else if k, sig := artist_links(s, item.artist, item.artists, 0, ui.px(18)); sig.clicked {
				open_artist_of(s, item.artist, item.artists, k, item.row)
			}
			if draw_device_line(s) {
				// In place of the format, which the server doesn't say.
			} else if format := track_format(s); format != "" {
				ui.text_style(.Regular, 11, QUIET)
				ui.text_pad(0)
				if sig := ui.link("###track_format", SECONDARY, ui.px(16), format); sig.clicked {
					open_output_menu(sig.box.rect.x, sig.box.rect.y - 8)
				}
			}
		} else {
			ui.text_style(.Regular, 12, PLAYBACK_ERROR)
			first, rest := msg, ""
			if i := strings.index(msg, ". "); i >= 0 {
				first, rest = msg[:i + 1], msg[i + 2:]
			}
			ui.accessible(ui.label(first, ui.fill(), ui.px(16)), .Static_Text, msg)
			if rest != "" {
				ui.label(rest, ui.fill(), ui.px(16))
			} else {
				draw_device_line(s)
			}
		}
		ui.spacer(ui.fill())
	}

	ui.spacer(ui.px(title_side - title_width))
	{
		ui.column("transport", {}, ui.px(transport), ui.fill())
		gap := min((transport - PLAY_SIZE - 4 * TRANSPORT_BUTTON) / 4, 12)
		ui.spacer(ui.px(10))
		{
			ui.row("", {}, ui.fill(), ui.px(PLAY_SIZE))
			ui.text_align(.Center)
			ui.radius(18)
			ui.spacer(ui.fill())
			shuffle := playback_shuffle(s)
			shuffle_sig := toggle_button("shuffle", text.ICON_SHUFFLE, "Shuffle", "On" if shuffle else "Off", shuffle)
			if shuffle_sig.clicked {
				playback_set_shuffle(s, !shuffle)
				ui.data_changed() // this frame drew the old state
			}
			ui.tooltip(shuffle_sig, "Shuffle")
			ui.spacer(ui.px(gap))
			prev := skip_button("prev", false)
			if prev.clicked {
				playback_previous(s)
			}
			ui.tooltip(prev, "Previous", PREVIOUS_HINT)
			ui.spacer(ui.px(gap))
			playing := playback_playing(s)
			sig := play_button(playing)
			if sig.clicked {
				playback_toggle(s)
			}
			ui.tooltip(sig, "Pause" if playing else "Play", PLAY_HINT)
			ui.spacer(ui.px(gap))
			next := skip_button("next", true)
			if next.clicked {
				playback_next(s)
			}
			ui.tooltip(next, "Next", NEXT_HINT)
			ui.spacer(ui.px(gap))
			repeat := playback_repeat(s)
			REPEAT_NAMES := [audio.Repeat]string {
				.Off = "Off",
				.All = "All",
				.One = "One",
			}
			repeat_sig := toggle_button("repeat", text.ICON_REPEAT_ONCE if repeat == .One else text.ICON_REPEAT, "Repeat", REPEAT_NAMES[repeat], repeat != .Off)
			if repeat_sig.clicked {
				playback_set_repeat(s, audio.Repeat((int(repeat) + 1) % len(audio.Repeat)))
				ui.data_changed()
			}
			ui.tooltip(repeat_sig, "Repeat one" if repeat == .One else "Repeat")
			ui.spacer(ui.fill())
		}
		{
			ui.row("", {}, ui.fill(), ui.px(26))
			ui.text_style(.Regular, 11, SECONDARY)
			ui.text_pad(TIME_PAD)
			duration := playback_duration(s)
			position := playback_position(s)
			if remote_on(s) && s.remote.advancing && position < duration {
				// Four times a second, as the local player asks for frames.
				ui.wake_at(s.ui.time + 0.251 - math.mod(position, 0.25))
			}
			// Reserve the same width on both sides, including the minus sign.
			longest := cat("-", clock(max(duration, position)))
			counter := ui.px(ui.counter_width(.Regular, 11, longest) + 2 * TIME_PAD)
			ui.set_next_text_align(.Right)
			ui.label(clock(position), counter, ui.fill())
			draw_progress(s, position, duration, item != nil)
			left := "0:00"
			if item != nil {
				left = cat("-", clock(max(duration - position, 0)))
			}
			ui.label(left, counter, ui.fill())
		}
	}

	{
		ui.row("extras", {}, ui.px(side), ui.fill())
		compact := w < VOLUME_INLINE_AT
		volume_w: f32 = VOLUME_BUTTON if compact else VOLUME_BUTTON + VOLUME_W
		gap: f32 = 0 if tight else OUTPUT_GAP
		ui.spacer(ui.fill())
		draw_device_button(s, {w - pad, h - status_bar_h(s) - PLAYER_BAR_H - 6})
		ui.spacer(ui.px(gap))
		if !remote_on(s) {
			available := side - volume_w - DEVICE_W - 2 * gap
			output_w := OUTPUT_ICON_W if tight || available < 88 else min(output_width(s), available)
			draw_output_button(s, output_w)
			ui.spacer(ui.px(gap))
		}
		draw_volume(s, compact)
	}
	ui.spacer(ui.px(pad))
}

TRANSPORT_BUTTON :: 36
TRANSPORT_MAX :: 580 // includes both counters
TIME_PAD :: 5
SLIDER_PAD :: 6 // keep the whole handle inside the hit area at both ends
OUTPUT_GAP :: 6
EXTRAS_MIN :: DEVICE_W + OUTPUT_ICON_W + VOLUME_BUTTON
VOLUME_INLINE_AT :: 900
VOLUME_BUTTON :: 36
VOLUME_W :: 104
VOLUME_H :: 28

// clock formats seconds as m:ss, or h:mm:ss from an hour.
clock :: proc(seconds: f64) -> string {
	t := int(max(seconds, 0))
	sec := [2]u8{'0' + u8(t % 60 / 10), '0' + u8(t % 10)}
	if t >= 3600 {
		mins := [2]u8{'0' + u8(t / 60 % 60 / 10), '0' + u8(t / 60 % 10)}
		return cat(num(t / 3600), ":", string(mins[:]), ":", string(sec[:]))
	}
	return cat(num(t / 60), ":", string(sec[:]))
}

// progress_fraction is how much of the bar is filled: position over
// duration, both in seconds at the track's own rate, kept to [0, 1].
progress_fraction :: proc(position, duration: f64) -> f32 {
	if duration <= 0 || math.is_nan(position) {
		return 0
	}
	return f32(clamp(position / duration, 0, 1))
}

// draw_progress is the seek bar. Pressing or dragging shows that position
// straight away; letting go seeks there.
draw_progress :: proc(s: ^State, position, duration: f64, active: bool) {
	pb := &s.playback
	slider := ui.column("progress", {.Clickable} if active else {}, ui.fill(), ui.fill())
	ui.accessible(slider, .Slider, "Position", cat(clock(position), " of ", clock(duration)))
	sig := ui.signal(slider)
	can_seek := active && duration > 0 && slider.rect.w > 2 * SLIDER_PAD
	if can_seek && (sig.held || sig.released) {
		pb.drag_seconds = f64(slider_fraction(slider, sig.mouse.x)) * duration
		pb.dragging = !sig.released
		if sig.released {
			playback_seek(s, pb.drag_seconds)
		}
	} else if !sig.held {
		pb.dragging = false
	}
	if can_seek && (sig.held || sig.hovering && !s.ui.menu_open && s.ui.input.buttons == {}) {
		frac := slider_fraction(slider, ui.mouse().x)
		tip := slider_tip("seek_preview", slider, clock(f64(frac) * duration))
		tip.fixed_pos.x = (frac - 0.5) * (slider.rect.w - 2 * SLIDER_PAD)
	}
	draw_slider(slider, progress_fraction(playback_position(s), duration), active)
}

slider_tip :: proc(id: string, anchor: ^ui.Box, value: string) -> ^ui.Box {
	ui.floating()
	ui.text_style(.Medium, 12, TEXT)
	ui.set_next_text_align(.Center)
	ui.set_next_text_pad(8)
	ui.set_next_background(ui.TOOLTIP_BACKGROUND)
	ui.set_next_border_color(ui.TOOLTIP_BORDER)
	ui.set_next_radius(ui.TOOLTIP_RADIUS)
	ui.set_next_shadow({blur = 8, y = 2, alpha = 0.35})
	b := ui.box_make(id, {.Floating_X, .Floating_Y, .Draw_Text, .Draw_Background, .Draw_Border, .Draw_Shadow}, ui.text_size(), ui.px(ui.TOOLTIP_H))
	b.label = value
	b.anchor = anchor
	b.above = true
	return b
}

slider_fraction :: proc(slider: ^ui.Box, x: f32) -> f32 {
	r := slider.rect
	return clamp((x - r.x - SLIDER_PAD) / (r.w - 2 * SLIDER_PAD), 0, 1)
}

// The zero-width column follows the fill in layout, so the handle lands
// on its end even on the first frame and at either limit.
draw_slider :: proc(slider: ^ui.Box, fraction: f32, enabled: bool) {
	slider.pad.x = SLIDER_PAD
	hot := max(slider.hot_t, slider.active_t)
	ui.spacer(ui.fill())
	{
		ui.set_next_radius(2)
		ui.set_next_background({1, 1, 1, 0.065})
		ui.row("", {.Draw_Background}, ui.fill(), ui.px(4))
		if enabled {
			ui.set_next_radius(2)
			ui.set_next_background(mix(NAV_TEXT, ACCENT, hot))
			ui.box_make("", {.Draw_Background}, ui.pct(fraction, 1), ui.fill())
			ui.column("", {}, ui.px(0), ui.fill())
			r := 5 + hot
			ui.set_next_radius(r)
			ui.set_next_shadow({blur = 3, y = 1, alpha = 0.45})
			ui.set_next_background(TEXT)
			handle := ui.box_make("", {.Floating_X, .Floating_Y, .Draw_Shadow, .Draw_Background}, ui.px(2 * r), ui.px(2 * r))
			handle.fixed_pos = {-r, 2 - r}
		}
	}
	ui.spacer(ui.fill())
}

PLAY_SIZE :: 44

// play_button is a disc of glass over the player bar, with the icon in white.
play_button :: proc(playing: bool) -> ui.Signal {
	ui.text_style(.Icon, 20, TEXT)
	id := text.ICON_PAUSE + "###play" if playing else text.ICON_PLAY + "###play"
	ui.set_next_background(PLAY_GLASS)
	ui.set_next_radius(PLAY_SIZE / 2)
	b := ui.box_make(id, {.Clickable, .Focusable, .Draw_Glass, .Draw_Text}, ui.px(PLAY_SIZE), ui.px(PLAY_SIZE))
	ui.accessible(b, .Button, "Pause" if playing else "Play")
	return ui.signal(b)
}

skip_button :: proc(id: string, forward: bool) -> ui.Signal {
	ui.column("", {.Center_Children}, ui.px(TRANSPORT_BUTTON), ui.fill()) // level with the taller play button
	ui.text_style(.Icon, 18, SECONDARY)
	icon := text.ICON_SKIP_FORWARD if forward else text.ICON_SKIP_BACK
	b := ui.box_make(id, {.Clickable, .Focusable, .Draw_Text, .Draw_Hot_Effects, .Draw_Active_Effects}, ui.px(TRANSPORT_BUTTON), ui.px(TRANSPORT_BUTTON))
	b.label = icon
	ui.accessible(b, .Button, "Next" if forward else "Previous")
	return ui.signal(b)
}

// toggle_button is a transport button lit while on.
toggle_button :: proc(id, icon, name, value: string, on: bool) -> ui.Signal {
	ui.column("", {.Center_Children}, ui.px(TRANSPORT_BUTTON), ui.fill()) // level with the taller play button
	ui.text_style(.Icon, 18, ACCENT if on else SECONDARY)
	b := ui.box_make(id, {.Clickable, .Focusable, .Draw_Text, .Draw_Hot_Effects, .Draw_Active_Effects}, ui.px(TRANSPORT_BUTTON), ui.px(TRANSPORT_BUTTON))
	b.label = icon
	ui.accessible(b, .Button, name, value)
	if on {
		b.flags += {.Draw_Icon_Glow}
		ui.parent(b)
		DOT :: 3
		ui.set_next_background(ACCENT)
		ui.set_next_radius(DOT / 2.0)
		dot := ui.box_make("", {.Floating_X, .Floating_Y, .Draw_Background}, ui.px(DOT), ui.px(DOT))
		dot.fixed_pos = {(TRANSPORT_BUTTON - DOT) / 2.0, TRANSPORT_BUTTON - DOT - 3}
	}
	return ui.signal(b)
}

volume_icon :: proc(volume: f32) -> string {
	if volume == 0 {
		return text.ICON_SPEAKER_SLASH
	}
	return text.ICON_SPEAKER_LOW if volume < 0.5 else text.ICON_SPEAKER_HIGH
}

// step_volume is a press of a volume key.
step_volume :: proc(s: ^State, step: f32) {
	if volume_bypassed(s) {
		show_volume_bypass(s)
		return
	}
	playback_set_volume(s, clamp(playback_volume(s) + step, 0, 1))
}

scroll_volume :: proc(s: ^State, dy: f32) {
	if dy == 0 {
		return
	}
	level := clamp(playback_volume(s) + dy * (0.02 / ui.SCROLL_LINE), 0, 1)
	playback_set_volume(s, level, .Scroll)
}

draw_volume :: proc(s: ^State, compact: bool) {
	if volume_bypassed(s) {
		bypassed_volume(s, compact)
	} else if compact {
		compact_volume(s)
	} else {
		volume_button(s, VOLUME_BUTTON)
		volume_slider(s, VOLUME_W)
	}
	if s.volume_save_at > 0 {
		if s.ui.time >= s.volume_save_at {
			settings_request_flush(&s.data)
			s.volume_save_at = 0
			if s.settings.volume > 0 {
				s.volume_before_mute = s.settings.volume
			}
		} else {
			ui.wake_at(s.volume_save_at)
		}
	}
}

// volume_bypassed says whether the volume does nothing, as with bit-perfect
// output on this computer.
volume_bypassed :: proc(s: ^State) -> bool {
	return output_on(s) && !remote_on(s)
}

VOLUME_BYPASS :: "Bit-perfect output bypasses the volume"

// bypassed_volume stands in for the volume controls in bit-perfect mode,
// where the volume does nothing. It is dim, has no handle, and answers a
// click or a scroll with the reason.
bypassed_volume :: proc(s: ^State, compact: bool) {
	ui.set_next_radius(VOLUME_BUTTON / 2)
	b := ui.row("volume_bypassed", {.Clickable, .Focusable, .Scroll_Adjust}, ui.px(VOLUME_BUTTON if compact else VOLUME_BUTTON + VOLUME_W), ui.fill())
	ui.accessible(b, .Button, "Volume", VOLUME_BYPASS)
	sig := ui.signal(b)
	if sig.clicked || sig.scroll.y != 0 {
		show_volume_bypass(s)
	}
	ui.set_next_text_align(.Center)
	ui.set_next_font(.Icon)
	ui.set_next_font_size(18 if compact else 17)
	ui.set_next_text_color(DIM)
	icon := ui.box_make("", {.Draw_Text}, ui.px(VOLUME_BUTTON), ui.fill())
	icon.label = text.ICON_SPEAKER_HIGH
	icon.opacity = 0.6
	if !compact {
		draw_slider(ui.column("", {}, ui.px(VOLUME_W), ui.fill()), 1, false)
	}
	if s.ui.time < s.volume_tip_until && !s.ui.menu_open {
		slider_tip("volume_preview", b, VOLUME_BYPASS)
		ui.wake_at(s.volume_tip_until)
	} else {
		ui.tooltip(sig, VOLUME_BYPASS)
	}
}

show_volume_bypass :: proc(s: ^State) {
	s.volume_tip_until = s.ui.time + 2
}

// compact_volume is the volume where the bar has no room for the slider:
// the speaker, and once the mouse rests on it a pill that opens to its
// left with the slider, over what's there. The speaker stays put, so a
// click still mutes.
compact_volume :: proc(s: ^State) {
	ui.row("", {}, ui.px(VOLUME_BUTTON), ui.fill())
	ui.set_next_radius(VOLUME_BUTTON / 2)
	ui.set_next_background(SURFACE)
	ui.set_next_border_color(OUTLINE)
	pill := ui.box_make("volume_pill", {.Floating_X, .Floating_Y, .Clickable, .Click_Shield, .Clip, .Draw_Background, .Draw_Border})
	open := ui.reveal(pill)
	slider_w := open * VOLUME_W
	pill.background.a = min(pill.open_t * 4, 1)
	pill.border_color.a = min(pill.open_t * 4, 1)
	pill.pref_size = {.X = ui.px(VOLUME_BUTTON + slider_w), .Y = ui.px(VOLUME_BUTTON)}
	pill.fixed_pos = {-slider_w, (PLAYER_BAR_H - 1 - VOLUME_BUTTON) / 2}
	ui.accessible(pill, .Group, "Volume", volume_percent(s))
	ui.parent(pill)
	if open > 0 {
		volume_slider(s, slider_w)
	} else {
		volume_tip(s, pill)
	}
	volume_button(s, VOLUME_BUTTON)
}

volume_percent :: proc(s: ^State) -> string {
	return cat(num(int(math.round(playback_volume(s) * 100))), "%")
}

volume_tip :: proc(s: ^State, anchor: ^ui.Box, held := false) -> bool {
	if s.ui.menu_open || (!held && s.ui.time >= s.volume_tip_until) {
		return false
	}
	slider_tip("volume_preview", anchor, volume_percent(s))
	if !held {
		ui.wake_at(s.volume_tip_until)
	}
	return true
}

// volume_button is the speaker, which mutes and unmutes.
volume_button :: proc(s: ^State, side: f32) {
	ui.radius(side / 2)
	name := "Unmute" if playback_volume(s) == 0 else "Mute"
	icon, sig := icon_button("mute", "", name, SECONDARY, 1, side, {.Focusable, .Scroll_Adjust}, 17)
	if sig.clicked {
		toggle_mute(s)
	}
	scroll_volume(s, sig.scroll.y)
	if s.ui.time >= s.volume_tip_until {
		ui.tooltip(sig, name)
	}
	icon.label = volume_icon(playback_volume(s))
}

toggle_mute :: proc(s: ^State) {
	if playback_volume(s) == 0 {
		level := s.remote.volume_unmute if remote_on(s) else s.volume_before_mute
		playback_set_volume(s, level if level > 0 else VOLUME_DEFAULT)
	} else {
		if remote_on(s) {
			s.remote.volume_unmute = playback_volume(s)
		} else {
			s.volume_before_mute = s.settings.volume
		}
		playback_set_volume(s, 0)
	}
	ui.data_changed()
}

volume_slider :: proc(s: ^State, width: f32) {
	ui.column("", {.Center_Children}, ui.px(width), ui.fill())
	slider := ui.column("volume", {.Clickable, .Scroll_Adjust}, ui.fill(), ui.px(VOLUME_H))
	sig := ui.signal(slider)
	if (sig.held || sig.released) && slider.rect.w > 2 * SLIDER_PAD {
		playback_set_volume(s, slider_fraction(slider, sig.mouse.x), .Commit if sig.released else .Drag)
	} else {
		scroll_volume(s, sig.scroll.y)
	}
	volume_tip(s, slider, sig.held)
	ui.accessible(slider, .Slider, "Volume", volume_percent(s))
	draw_slider(slider, playback_volume(s), true)
}

play :: proc(s: ^State, i: int) {
	if view_row(s, i) == nil {
		return
	}
	playback_play_row(s, i)
}

// row_playable says whether row i of the open list is loaded and can play.
row_playable :: proc(s: ^State, i: int) -> bool {
	row := view_row(s, i)
	return row != nil && (row.id != 0 || s.data.fake)
}

// play_ordered plays the row of a Play_Row. With an order it first sets
// shuffle to match, then plays the first row, or a loaded row picked at
// random. It returns false when there's nothing to play.
play_ordered :: proc(s: ^State, p: Play_Row) -> bool {
	i := p.index
	switch p.order {
	case .Keep:
	case .In_Order:
		i = 0
	case .Shuffled:
		// Each playable row is picked with the same chance, in one pass.
		seen := 0
		for j in 0 ..< view_count(s) {
			if row_playable(s, j) {
				seen += 1
				if rand.int_max(seen) == 0 {
					i = j
				}
			}
		}
	}
	if !row_playable(s, i) {
		return false
	}
	if p.order != .Keep && playback_shuffle(s) != (p.order == .Shuffled) {
		playback_set_shuffle(s, p.order == .Shuffled)
	}
	play(s, i)
	return true
}

set_status :: proc(s: ^State, status: Status, track: int, list := -1) {
	s.library.status = status
	s.library.status_track = track
	s.library.status_list = list
}

status_text :: proc(s: ^State) -> string {
	lib := &s.library
	if status := data_status(s); status != "" {
		return status
	}
	if lib.status == .Copied_Page {
		return fmt.tprintf("Copied the link to %s", view_title(s))
	}
	if lib.status == .Copied_Item {
		return fmt.tprintf("Copied the link to %s", small_str(&lib.status_name))
	}
	t := view_row(s, lib.status_track)
	if lib.status == .None || t == nil {
		return ""
	}
	switch lib.status {
	case .None:
	case .Adding:
		return fmt.tprintf("Adding %s to %s…", t.title, sidebar_entry(s, lib.status_list).name)
	case .Added:
		return fmt.tprintf("Added %s to %s", t.title, sidebar_entry(s, lib.status_list).name)
	case .Already_In:
		return fmt.tprintf("%s is already in %s", t.title, sidebar_entry(s, lib.status_list).name)
	case .Add_Failed:
		return fmt.tprintf("Couldn't add %s to %s", t.title, sidebar_entry(s, lib.status_list).name)
	case .Copied:
		return fmt.tprintf("Copied the link to %s", t.title)
	case .Copied_Page, .Copied_Item:
	}
	return ""
}

// Pending is something the frame being built asked for that frees memory
// the frame still uses. Boxes and the accessibility tree borrow their
// strings until end_frame: from the open list's arena (its rows, and the
// row a menu is for), from the search results' arena and from the play
// queue's. So opening another list, closing the search or replacing the
// queue waits until the frame is done, and pending_apply does it then.
// The last one asked for in a frame wins.
Pending :: union {
	Playlist_Place,
	Play_Place,
	List_Place,
	Home_Place,
	Settings_Place,
	Search_Place, // the search page, with the field focused, or a search for its query
	Search_Now,
	Close_Search,
	Play_Row,
	Queue_Row,
	Queue_Remove,
	Reveal_Playing,
	Go_Back,
	Go_Forward,
	Log_Out,
}

Close_Search :: struct {}

// Play_Place is a double-click on a sidebar entry, or Play or Shuffle in a
// menu: open place, then play it once its first song has come
// (play_when_ready). With .Keep it plays from the top, or with shuffle on
// from any row.
Play_Place :: struct {
	place: Place,
	order: Play_Order,
}

// Search_Now is Return in the search field: search for query at once.
Search_Now :: struct {
	query: Small,
}

// Play_Row plays row index of the open list, or with an order the row it
// picks.
Play_Row :: struct {
	index: int,
	order: Play_Order,
}

// Queue_Row adds row index of the open list to the queue, to play next or
// at the end.
Queue_Row :: struct {
	index: int,
	next:  bool,
}

// Queue_Remove takes the playing track out of the queue.
Queue_Remove :: struct {}

Go_Back :: struct {}
Go_Forward :: struct {}
Log_Out :: struct {}

// Play_Order is what Play and Shuffle on a page ask Play_Row for: the first
// row with shuffle off, or a random row with it on. Keep plays index and
// leaves shuffle as it is.
Play_Order :: enum u8 {
	Keep,
	In_Order,
	Shuffled,
}

// Place is what the main view shows, as the History keeps it. A search
// with a query becomes a place when its results show (search_shown); one
// without is the search page with nothing searched for.
Place :: union {
	Playlist_Place,
	List_Place,
	Search_Place,
	Home_Place,
	Settings_Place,
}

// Playlist_Place is a sidebar entry. A TIDAL playlist goes by id once it's
// in the History (playlist_place), since the sidebar can change order
// before Back returns to it.
Playlist_Place :: struct {
	index: int,
	id:    Small,
}

// List_Place is an album, an artist or a playlist that isn't in the
// sidebar. With the fake data index is the row in State.rows whose album or
// artist to list.
List_Place :: struct {
	source:      Source,
	index:       int,
	id:          Small,
	name:        Small,
	image:       Small,
	hint:        int,
	// .Artist: the page, its full top tracks or a shelf's grid.
	artist_view: Artist_View,
}

Search_Place :: struct {
	query: Small,
}

pending_set :: proc(s: ^State, p: Pending) {
	s.pending = p
}

// pending_apply does what the last frame asked for, and plays a list
// Play_Place opened whose first song has come since. Run it after
// the frame is drawn; it returns true when it changed something worth a
// frame.
pending_apply :: proc(s: ^State) -> bool {
	played := play_when_ready(s)
	return apply_pending(s) || played
}

// play_when_ready plays the open list in the order Play_Place asked for,
// when that opened it and its first song can play.
// Opening another list drops the wait.
play_when_ready :: proc(s: ^State) -> bool {
	lib := &s.library
	if !lib.play_waiting {
		return false
	}
	if lib.play_gen != lib.list_gen {
		lib.play_waiting = false
		return false
	}
	if !row_playable(s, 0) {
		return false
	}
	lib.play_waiting = false
	order := lib.play_order
	if order == .Keep {
		order = .Shuffled if playback_shuffle(s) else .In_Order
	}
	return play_ordered(s, {order = order})
}

@(private = "file")
apply_pending :: proc(s: ^State) -> bool {
	pending := s.pending
	s.pending = nil
	if pending != nil {
		s.library.reveal = {} // going elsewhere calls it off
	}
	// Cmd-F and Cmd-L go to the search field only while it's built.
	on_search_page := search_page_showing(s)
	defer if on_search_page && !search_page_showing(s) {
		ui.drop_shortcuts()
	}
	switch p in pending {
	case nil:
		return false
	case Playlist_Place:
		history_visit(s, p)
		place_go(s, p)
	case Play_Place:
		place, showing := p.place, false
		#partial switch &v in place {
		case Playlist_Place:
			i := playlist_index(s, &v)
			if i < 0 {
				return false // gone from the sidebar since the menu opened
			}
			showing = playlist_showing(s, i)
		case List_Place:
			showing = list_place_showing(s, &v)
		}
		if !showing {
			history_visit(s, p.place)
			place_go(s, p.place)
		}
		s.library.play_waiting = true
		s.library.play_order = p.order
		s.library.play_gen = s.library.list_gen
		play_when_ready(s)
	case List_Place:
		history_visit(s, p)
		place_go(s, p)
	case Home_Place:
		history_visit(s, p)
		place_go(s, p)
	case Settings_Place:
		history_visit(s, p)
		place_go(s, p)
	case Search_Place:
		q := p.query
		search_open(s, small_str(&q))
	case Search_Now:
		q := p.query
		search_now(s, small_str(&q))
	case Close_Search:
		if search_page_showing(s) {
			history_visit(s, Search_Place{})
		}
		search_close(s)
	case Play_Row:
		if !play_ordered(s, p) {
			return false
		}
	case Queue_Row:
		playback_queue_row(s, p.index, p.next)
	case Queue_Remove:
		playback_queue_remove(s)
	case Reveal_Playing:
		if !reveal_playing(s) {
			return false
		}
	case Go_Back:
		if !history_step(s, -1) {
			return false
		}
	case Go_Forward:
		if !history_step(s, 1) {
			return false
		}
	case Log_Out:
		sign_out(s, "")
	}
	ui.data_changed()
	return true
}

// list_place_showing says whether p is where the History is and its list is
// the open one, so playing it needn't load it again. The fake data's lists
// load at once, so there it's always false.
@(private = "file")
list_place_showing :: proc(s: ^State, p: ^List_Place) -> bool {
	h, v := &s.history, &s.data.view
	return h.count > 0 && !s.data.fake && same_place(h.places[h.at], p^) && v.source == p.source && small_str(&v.id) == small_str(&p.id)
}

// history_step goes by places back or forward from history_from. A search
// is searched for again, and the history moves to it once its results show
// (search_shown). The search page without a query shows at once.
history_step :: proc(s: ^State, by: int) -> bool {
	h := &s.history
	to := history_from(s) + by
	if to < 0 || to >= h.count {
		return false
	}
	if search, ok := h.places[to].(Search_Place); ok && search.query.len > 0 {
		search_go(s, small_str(&search.query), to)
		return true
	}
	h.at = to
	place_go(s, h.places[to])
	h.restore = h.scroll[to]
	return true
}

// place_go shows a sidebar entry, a list, Home or the empty search page
// without recording it in the history. A search with a query is searched
// for again instead, see history_step.
place_go :: proc(s: ^State, place: Place) {
	search_stop(s)
	place := place
	switch &p in place {
	case Playlist_Place:
		select_playlist(s, playlist_index(s, &p))
	case List_Place:
		open_list(s, &p)
	case Home_Place:
		home_visit(s)
	case Settings_Place:
	case Search_Place:
		ui.field_set_text(&s.search.field, "")
	}
}

HISTORY_MAX :: 50

// History is the places visited, oldest first; at is the one showing.
// scroll is how far down each place's view was when it was last shown,
// and restore the offset Back or Forward wants on the next view built
// (history_scroll).
History :: struct {
	places:  [HISTORY_MAX]Place,
	scroll:  [HISTORY_MAX]f32,
	count:   int,
	at:      int,
	restore: Maybe(f32),
}

// history_scroll puts view, the main view's scroll view, where Back or
// Forward left its place, on the first frame it shows again, and records
// how far down it is for the next time. Call it right after the view is
// made, before anything reads its offset.
history_scroll :: proc(s: ^State, view: ^ui.Box) {
	h := &s.history
	if y, ok := h.restore.?; ok {
		view.view_off.y, view.view_off_target.y = y, y
		h.restore = nil
	}
	h.scroll[h.at] = view.view_off_target.y
}

// history_visit records p as the place showing next, dropping the places
// Forward would have gone to. Searches in a row are one place, so typing a
// query leaves one entry however many times the debounce ran out.
history_visit :: proc(s: ^State, p: Place) {
	h := &s.history
	if h.count == 0 {
		h.places[0] = playlist_place(s, s.library.playlist)
		h.count, h.at = 1, 0
	}
	h.restore = nil
	p := p
	if entry, ok := p.(Playlist_Place); ok && entry.id.len == 0 {
		p = playlist_place(s, entry.index)
	}
	now := h.places[h.at]
	if same_place(now, p) {
		return
	}
	_, was_search := now.(Search_Place)
	_, is_search := p.(Search_Place)
	if !was_search || !is_search {
		if h.at == HISTORY_MAX - 1 {
			copy(h.places[:], h.places[1:])
			copy(h.scroll[:], h.scroll[1:])
			h.at -= 1
		}
		h.at += 1
	}
	h.places[h.at] = p
	h.scroll[h.at] = 0
	h.count = h.at + 1
}

same_place :: proc(a, b: Place) -> bool {
	switch x in a {
	case nil:
		return b == nil
	case Playlist_Place:
		y, ok := b.(Playlist_Place)
		return ok && x == y
	case List_Place:
		y, ok := b.(List_Place)
		return ok && x.source == y.source && x.index == y.index && x.id == y.id && same_artist_view(x.artist_view, y.artist_view)
	case Search_Place:
		y, ok := b.(Search_Place)
		return ok && x == y
	case Home_Place:
		_, ok := b.(Home_Place)
		return ok
	case Settings_Place:
		_, ok := b.(Settings_Place)
		return ok
	}
	return false
}

// playlist_place is sidebar entry i as a place. A TIDAL playlist goes by
// its id, since the sidebar can change order before Back returns to it.
playlist_place :: proc(s: ^State, i: int) -> Playlist_Place {
	items := s.data.sidebar.items
	if s.data.fake || i < 1 || i > len(items) {
		return {index = i}
	}
	return {id = small(items[i - 1].id)}
}

// playlist_index is where a playlist place is in the sidebar now, -1 when
// it's gone.
playlist_index :: proc(s: ^State, p: ^Playlist_Place) -> int {
	if p.id.len == 0 {
		return p.index
	}
	for it, i in s.data.sidebar.items {
		if it.id == small_str(&p.id) {
			return i + 1
		}
	}
	return -1
}

// history_from is the place Back and Forward step from: the search they
// went to, which the history moves to only once its results show, or else
// the place showing.
history_from :: proc(s: ^State) -> int {
	return s.search.place.? or_else s.history.at
}

history_can_back :: proc(s: ^State) -> bool {
	return history_from(s) > 0
}

history_can_forward :: proc(s: ^State) -> bool {
	return history_from(s) + 1 < s.history.count
}

mix :: proc(a, b: render.Color, t: f32) -> render.Color {
	return a + (b - a) * t
}

status_bar_h :: proc(s: ^State) -> f32 {
	return STATUS_BAR_H if s.status_bar else 0
}

// draw_status_bar is the line under the player bar that TIDALFAST_STATUS_BAR
// turns on, for agents that read the window instead of watching it.
draw_status_bar :: proc(s: ^State) {
	ui.set_next_background(WINDOW_BG)
	ui.row("status_bar", {.Draw_Background}, ui.fill(), ui.px(STATUS_BAR_H))
	ui.spacer(ui.px(SIDEBAR_INDENT))
	ui.text_style(.Regular, 12, SECONDARY)
	line := ui.label(status_bar_text(s), ui.fill(), ui.fill())
	ui.accessible(line, .Static_Text, line.label)
	ui.spacer(ui.px(SIDEBAR_INDENT))
}

// status_bar_text is what's playing, then the status.
status_bar_text :: proc(s: ^State) -> string {
	playing := "Nothing playing"
	if item := playback_item(s); item != nil {
		pb := &s.playback
		state := "Playing"
		switch {
		case remote_on(s):
			#partial switch s.remote.state {
			case .Paused:
				state = "Paused"
			case .Ended:
				state = "Ended"
			}
		case pb.status.state == .Ended && pb.status.serial == pb.cur.serial:
			state = "Ended"
		case pb.paused:
			state = "Paused"
		}
		playing = fmt.tprintf("%s %s by %s", state, item.title, item.artist)
	}
	if line, _, _ := remote_line(s); line != "" {
		playing = fmt.tprintf("%s · %s", playing, line)
	}
	if status := status_text(s); status != "" {
		return fmt.tprintf("%s · %s", playing, status)
	}
	return playing
}
