package app

// A click on the player bar's cover goes to the playing track in the list
// the play queue came from. The list may have to be opened first, and its
// rows can come later, so the track list scrolls to the row once it's there
// (reveal_scroll).

import "core:fmt"

import "../ui"

Reveal_Playing :: struct {}

// Reveal is a playing track the track list should scroll to.
Reveal :: struct {
	on:       bool,
	jump:     bool, // the list was just opened, so go there at once
	key:      u64, // list_key of the list to find it in
	track:    i64, // 0 with the fake data, where the queue's row has it
	search:   u32, // Search.gen then: a later search calls it off
	// Where the list was when it first showed. Moving either calls it off.
	seen:     bool,
	scroll:   f32,
	selected: int,
}

// queue_origin is the open list as playback_play_row keeps it, for
// queue_place to go back to.
queue_origin :: proc(s: ^State, i: int) -> List_Place {
	sr := &s.search
	if s.data.fake {
		if sr.fake_source == .Search {
			return {source = .Search, id = sr.query}
		}
		return {source = sr.fake_source, index = fake_row_index(s, i)}
	}
	v := &s.data.view
	return {source = v.source, id = v.id, name = v.name, image = v.image, hint = v.count}
}

// queue_place is the place that shows the list the queue came from, and
// that list's key. A queue restored at start has only the key, which names
// a sidebar entry, or the playing track's album or one of its artists. When
// it's none of them, the place is the track's album.
queue_place :: proc(s: ^State) -> (place: Place, key: u64, ok: bool) {
	pb := &s.playback
	item := playback_item(s)
	if item == nil {
		return
	}
	for i in 0 ..< (len(PLAYLISTS) if s.data.fake else len(s.data.sidebar.items) + 1) {
		if sidebar_queued(s, i) {
			return Playlist_Place{index = i}, pb.list_key, true
		}
	}
	from := pb.origin
	switch from.source {
	case .Search:
		return Search_Place{query = from.id}, pb.list_key, true
	case .Artist:
		// The page has only the first few of its tracks.
		return artist_view_place(from, Artist_Top_Tracks{}), pb.list_key, true
	case .Album, .Playlist:
		return from, pb.list_key, true
	case .None, .Liked:
	}
	for a in item.artists {
		id := fmt.tprint(a.id)
		if a.id != 0 && source_list_key(.Artist, id) == pb.list_key {
			p := List_Place{source = .Artist, id = small(id), name = small(artist_name(item.artist, a))}
			return artist_view_place(p, Artist_Top_Tracks{}), pb.list_key, true
		}
	}
	if item.album_id == 0 {
		return
	}
	id := fmt.tprint(item.album_id)
	return List_Place{source = .Album, id = small(id), name = small(item.album), image = small(item.cover)}, source_list_key(.Album, id), true
}

// reveal_playing opens the list the queue came from, unless it's showing,
// and has it scroll to the playing track.
reveal_playing :: proc(s: ^State) -> bool {
	place, key, ok := queue_place(s)
	if !ok {
		return false
	}
	pb := &s.playback
	showing := list_key(s) == key && s.library.table_shown
	s.library.reveal = {on = true, jump = !showing, key = key, track = 0 if pb.fake else playing_track(s)}
	defer s.library.reveal.search = s.search.gen
	if showing {
		return true
	}
	if search, is_search := place.(Search_Place); is_search {
		s.search.tab = .Songs
		if !search_page_showing(s) || !search_showing(s) || list_key(s) != key {
			search_go(s, small_str(&search.query), nil)
		}
		return true
	}
	history_visit(s, place)
	place_go(s, place)
	return true
}

// reveal_scroll scrolls list, the track list, to the track reveal_playing
// asked for and selects it, once its row has loaded. The rows start at
// rows_top, under pinned points of headings, in a view view_h tall. A list
// just opened starts there. Scrolling or selecting while the rows load calls
// it off.
reveal_scroll :: proc(s: ^State, list: ^ui.Box, rows_top, pinned, view_h: f32) {
	r := &s.library.reveal
	if !r.on {
		return
	}
	if r.search != s.search.gen {
		r.on = false
		return
	}
	if r.key != list_key(s) {
		return
	}
	lib := &s.library
	if !r.seen {
		r.seen, r.scroll, r.selected = true, list.view_off_target.y, lib.selected
	} else if r.scroll != list.view_off_target.y || r.selected != lib.selected {
		r.on = false
		return
	}
	row := reveal_row(s)
	if row < 0 {
		// A cached list may be out of date and on its way again.
		r.on = view_loading(&s.data.view) || s.data.refresh.source != .None
		return
	}
	r.on = false
	lib.selected = row
	lib.anchor_row = -1 // a refresh that just landed would keep the old place
	top := rows_top + f32(row) * TRACK_ROW_H
	shown := view_h - bar_inset(s)
	if !r.jump && top >= list.view_off_target.y + pinned && top + TRACK_ROW_H <= list.view_off_target.y + shown {
		return
	}
	// The row in the middle of what the headings leave.
	y := top + TRACK_ROW_H / 2 - (pinned + shown) / 2
	end := rows_top + f32(view_count(s)) * TRACK_ROW_H + LIST_PAD_Y
	y = clamp(y, 0, max(end - shown, 0))
	list.view_off_target.y = y
	if r.jump {
		list.view_off.y = y
	} else {
		ui.request_frame()
	}
}

@(private = "file")
reveal_row :: proc(s: ^State) -> int {
	if row := playing_row(s); row >= 0 {
		return row
	}
	track := s.library.reveal.track
	v := &s.data.view
	for i in 0 ..< min(v.count, len(v.loaded)) {
		if track != 0 && v.loaded[i] && v.rows[i].id == track {
			return i
		}
	}
	return -1
}

// playing_cover is the playing track's cover in the player bar, a button
// that goes to the track in its list.
playing_cover :: proc(s: ^State, item: ^Queue_Item, size: f32) {
	RADIUS :: 7
	ui.column("", {.Center_Children}, ui.px(size), ui.fill())
	ui.set_next_radius(RADIUS)
	b := ui.column("playing_cover", {.Clickable, .Focusable}, ui.px(size), ui.px(size))
	ui.accessible(b, .Button, "Show the playing track in its list")
	sig := ui.signal(b)
	if sig.clicked {
		pending_set(s, Reveal_Playing{})
	}
	ui.tooltip(sig, "Show in list")
	// A fake track keeps its row's colour when the queue changes.
	seed := item.row if s.playback.fake else s.playback.index
	cover_art(s, .Album, item.cover, u32(seed) * 2654435761 >> 7, size, ui.px(size), radius = RADIUS, texture_size = PLAYER_COVER)
	// Over the cover, which hides the button's own highlight and ring.
	ui.set_next_radius(RADIUS)
	ui.set_next_background({1, 1, 1, 0.12 * max(b.hot_t, b.active_t)})
	ui.set_next_border_color({ACCENT.r, ACCENT.g, ACCENT.b, b.focus_t})
	over := ui.box_make("", {.Floating_X, .Floating_Y, .Draw_Background, .Draw_Border}, ui.px(size), ui.px(size))
	over.fixed_pos = {}
}
