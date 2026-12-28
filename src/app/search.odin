package app

// Search, and the lists that aren't sidebar entries: search results, an
// album's tracks and an artist's top tracks.
//
// The field sits in the room at the top of the search page, right of Back
// and Forward. The sidebar's Search row, Cmd-F and Cmd-L open the page with
// the field focused. The page is a place in
// the history (Search_Place); without a query it shows what to search for.
// Each edit raises the query generation. Once typing has stopped for
// SEARCH_DEBOUNCE a Search job asks TIDAL for songs, albums, artists and
// playlists at once, and a result for an older generation is dropped. The
// songs open as the track list (Track_View with source .Search), so the
// table, covers, playing a row and the queue work as for a playlist, and
// further pages come as Tracks jobs. Albums, artists and playlists show as
// tabs above it and open their own lists. Clearing the field, or Escape,
// leaves the page empty and the sidebar's playlist open under it.
//
// With TIDALFAST_FAKE=1 the search runs over the fake rows on the UI
// thread, and its lists are row indices instead of a Track_View.

import "base:runtime"
import "core:fmt"
import "core:hash"
import "core:mem"
import vmem "core:mem/virtual"
import "core:log"
import "core:math"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:unicode"
import "core:unicode/utf8"

import "../cover"
import "../jobs"
import "../platform"
import "../text"
import "../tidal"
import "../ui"

SEARCH_DEBOUNCE :: 0.25 // seconds without typing before the request goes
SEARCH_PAGE :: 50
FOUND_MAX :: 50
SEARCH_BAR_MAX :: 480 // the field's widest
SEARCH_ICON_W :: 36 // the magnifying glass at the field's start
SEARCH_HEADER_H :: 106 // the results' title and what was found
SEARCH_PLACEHOLDER :: "What do you want to play?"
SEARCH_TABS_H :: 40 // the tabs under it, with their margins
SEARCH_TAB_GAP :: 6

Search_Tab :: enum u8 {
	Songs,
	Albums,
	Artists,
	Playlists,
}

// Found is an album, artist or playlist in the results.
Found :: struct {
	id:       i64, // album or artist
	uuid:     string, // playlist
	name:     string,
	subtitle: string,
	image:    string,
	tracks:   int,
	artist:   string, // an album's artists, also in subtitle
	artists:  []Artist_Ref,
	released: i64, // unix seconds an album came out, 0 when unknown; artist shelves only
}

FOUND_COVER := [Search_Tab]cover.Kind {
	.Songs     = .Album,
	.Albums    = .Album,
	.Artists   = .Artist,
	.Playlists = .Playlist,
}

FOUND_SOURCE := [Search_Tab]Source {
	.Songs     = .None,
	.Albums    = .Album,
	.Artists   = .Artist,
	.Playlists = .Playlist,
}

Found_Lists :: struct {
	albums, artists, playlists: []Found,
}

Search :: struct {
	field:       ui.Text_Field,
	gen:         u32, // goes up with every edit; results for an older one are dropped
	due:         f64, // when the debounce ends, 0 when no request waits
	loading:     bool,
	query:       Small, // what the results are for
	tab:         Search_Tab,
	// Where the tabs' highlight is, in tabs from the first, how fast it
	// moves, and the frame it was last drawn in.
	tab_at:      f32,
	tab_v:       f32,
	tab_frame:   u64,
	arena:       ^vmem.Arena, // owns found, adopted from the result
	found:       Found_Lists,
	error:       Small,
	// A list that isn't a sidebar entry is showing. Picking a sidebar entry
	// ends it.
	browsing:    bool,
	// The history place Back or Forward went to, which the history moves
	// to when its results show. nil for a new search.
	place:       Maybe(int),
	// The field takes the focus the next time it's built.
	focus:       bool,
	// The fake data's lists: indices into State.rows, and for the tabs
	// indices of rows (albums, artists) and of PLAYLISTS.
	fake:        []i32,
	fake_count:  int,
	fake_source: Source, // .None while the fake data shows a playlist
	fake_title:  Small,
	fake_found:  [3][FOUND_MAX]i32,
	fake_counts: [3]int,
}

search_init :: proc(s: ^State) {
	sr := &s.search
	sr.field.limit = len(Small{}.buf)
	if s.data.fake {
		sr.fake = make([]i32, len(s.rows))
	}
}

search_shutdown :: proc(s: ^State) {
	found_free(&s.search)
}

@(private = "file")
found_free :: proc(sr: ^Search) {
	arena_release(sr.arena)
	sr.arena = nil
	sr.found = {}
}

// SEARCH_HINT is the shortcut that opens search, shown at the end of the
// sidebar's Search row.
SEARCH_HINT :: "⌘F" when ODIN_OS == .Darwin else "Ctrl+F"

// draw_search_entry is the Search row under Home in the sidebar, lit while
// the search page shows.
draw_search_entry :: proc(s: ^State) {
	current := search_page_showing(s)
	icon := text.ICON_MAGNIFYING_GLASS_FILL if current else text.ICON_MAGNIFYING_GLASS
	if sidebar_nav_row("##search_entry", "Search", icon, current, SEARCH_HINT) {
		pending_set(s, Search_Place{})
	}
}

// search_page_showing says whether the main view shows the search page:
// the history's current place is a search, with or without a query.
search_page_showing :: proc(s: ^State) -> bool {
	h := &s.history
	if h.count == 0 {
		return false
	}
	_, ok := h.places[h.at].(Search_Place)
	return ok
}

// search_open shows the search page with the field focused, for
// pending_apply. Text left in the field is searched for again, so its
// results come back. With query it searches for that, and leaves the focus.
search_open :: proc(s: ^State, query := "") {
	if query != "" {
		if !search_page_showing(s) {
			history_visit(s, Search_Place{})
		}
		search_go(s, query, nil)
		return
	}
	s.search.focus = true
	if search_page_showing(s) {
		return
	}
	history_visit(s, Search_Place{})
	if q := search_query(s); q != "" {
		search_go(s, q, nil)
	}
}

// draw_search_page is the search page under the field, main_w wide and
// view_h tall: the results, or with none showing what the field is for.
draw_search_page :: proc(s: ^State, main_w, view_h: f32) {
	if !search_showing(s) {
		draw_search_empty(s, view_h)
	} else if s.search.tab == .Songs {
		draw_track_list(s, main_w, view_h)
	} else {
		draw_found_list(s, main_w, view_h)
	}
}

// draw_search_bar is the search page's field, a pill like Back and Forward
// and as tall, right of them in the main view's room at the top, which is
// main_w wide. Like them it's built after the view, over the bar the
// results pin there. It stops short of the window's buttons. So Return asks for its search once the frame is done
// (Search_Now), and the debounce runs before the view (search_tick).
draw_search_bar :: proc(s: ^State, main_w: f32) {
	sr := &s.search
	x := f32(NAV_PAD + NAV_W + NAV_PAD)
	w := clamp(main_w - x - NAV_PAD - window_buttons_w(s), 0, SEARCH_BAR_MAX)
	bar := ui.row("search_bar", {.Floating_X, .Floating_Y}, ui.px(w), ui.px(NAV_BUTTON_H))
	bar.fixed_pos = {x, (nav_h(s) - NAV_BUTTON_H) / 2}
	ui.text_style(.Regular, 14, TEXT)
	ui.set_next_background(SURFACE)
	ui.set_next_border_color(OUTLINE)
	ui.set_next_radius(NAV_BUTTON_H / 2)
	sig := ui.text_field("search", &sr.field, SEARCH_PLACEHOLDER, ui.fill(), NAV_BUTTON_H, inset = SEARCH_ICON_W - ui.FIELD_PAD, focus = sr.focus)
	sr.focus = false
	{
		ui.parent(sig.box)
		ui.text_style(.Icon, 16, SECONDARY)
		ui.set_next_text_align(.Center)
		icon := ui.box_make("", {.Floating_X, .Floating_Y, .Draw_Text}, ui.px(SEARCH_ICON_W), ui.px(NAV_BUTTON_H))
		icon.label = text.ICON_MAGNIFYING_GLASS
		icon.fixed_pos = {2, 0}
	}
	ui.focus_shortcut(sig.box, .F, {ui.PRIMARY})
	ui.focus_shortcut(sig.box, .L, {ui.PRIMARY})
	// Return searches for the text it was pressed on. An edit after it that
	// empties the field closes the search instead, since the last Pending
	// wins.
	if submitted := strings.trim_space(sig.submitted_text); sig.submitted && submitted != "" {
		pending_set(s, Search_Now{query = small(submitted)})
	}
	if sig.changed {
		search_edited(s)
	}
}

// search_tick sends the search once typing has stopped for the debounce.
// It runs before the view is built, since the results replace what the
// view would show. Nothing goes while the input method is still composing.
search_tick :: proc(s: ^State) {
	sr := &s.search
	if sr.due > 0 && !sr.field.marked {
		if s.ui.time >= sr.due {
			search_send(s, search_query(s))
		} else {
			ui.wake_at(sr.due)
		}
	}
}

// search_now searches for q at once, for Return, once the frame is done.
// Text typed after Return in that frame starts the debounce over, as it
// would in the next frame.
search_now :: proc(s: ^State, q: string) {
	sr := &s.search
	search_stop(s)
	search_send(s, q)
	if search_query(s) != q {
		sr.due = s.ui.time + SEARCH_DEBOUNCE
	}
}

// draw_search_hero is the top of the search results' scroll view, under
// the room for the bar: their title and what was found, then the tabs,
// unless they're pinned (draw_pinned_header).
draw_search_hero :: proc(s: ^State, h: List_Header, offset: f32) {
	ui.spacer(ui.px(h.nav))
	draw_search_header(s)
	if header_collapse(h, offset).pinned {
		ui.spacer(ui.px(h.actions))
	} else {
		draw_search_tabs(s)
	}
}

// draw_search_header is the search results' title and what was found,
// above the tabs.
@(private = "file")
draw_search_header :: proc(s: ^State) {
	ui.row("", {}, ui.fill(), ui.px(SEARCH_HEADER_H))
	ui.spacer(ui.px(24))
	ui.column("", {}, ui.fill(), ui.fill())
	ui.spacer(ui.px(26))
	ui.text_style(.Bold, 28, TEXT)
	title := ui.label(view_title(s), ui.fill(), ui.px(38))
	ui.accessible(title, .Static_Text, title.label)
	ui.text_style(.Regular, 13, SECONDARY)
	subtitle := ui.label(view_subtitle(s), ui.fill(), ui.px(20))
	ui.accessible(subtitle, .Static_Text, subtitle.label)
}

// draw_search_empty is the search page under the field, h tall, while no
// results show: what to search for, that a search is out, or why the last
// one failed.
@(private = "file")
draw_search_empty :: proc(s: ^State, h: f32) {
	sr := &s.search
	q := search_query(s)
	title, line := "Search TIDAL", "Songs, albums, artists and playlists"
	switch {
	case q != "" && (sr.loading || sr.due > 0):
		title, line = fmt.tprintf("Searching for “%s”", q), ""
	case q != "" && sr.error.len > 0:
		title, line = fmt.tprintf("Couldn't search for “%s”", q), small_str(&sr.error)
	}
	ui.column("search_empty", {}, ui.fill(), ui.px(h))
	ui.spacer(ui.px(min(h * 0.25, 120)))
	ui.text_style(.Icon, 48, DIM)
	ui.set_next_text_align(.Center)
	ui.label(text.ICON_MAGNIFYING_GLASS, ui.fill(), ui.px(64))
	ui.spacer(ui.px(12))
	ui.text_style(.Bold, 22, TEXT)
	ui.set_next_text_align(.Center)
	ui.accessible(ui.label(title, ui.fill(), ui.px(30)), .Static_Text, title)
	if line != "" {
		ui.spacer(ui.px(4))
		ui.text_style(.Regular, 14, SECONDARY)
		ui.set_next_text_align(.Center)
		ui.accessible(ui.label(line, ui.fill(), ui.px(20)), .Static_Text, line)
	}
}

search_query :: proc(s: ^State) -> string {
	return strings.trim_space(ui.field_text(&s.search.field))
}

@(private = "file")
drop_search_jobs :: proc(job: ^Job, _: rawptr) -> bool {
	_, search := job.payload.(Search_Job)
	return search
}

// search_edited starts the debounce over. An empty field ends the search
// once the frame is done.
@(private = "file")
search_edited :: proc(s: ^State) {
	search_stop(s)
	if search_query(s) == "" {
		pending_set(s, Close_Search{})
		return
	}
	s.search.due = s.ui.time + SEARCH_DEBOUNCE
	ui.wake_at(s.search.due)
}

// search_stop forgets the search that's waiting or out: the debounce, the
// queued or held job, and the result, which arrives for an older generation.
search_stop :: proc(s: ^State) {
	sr := &s.search
	sr.gen += 1
	sr.due = 0
	sr.loading = false
	sr.place = nil
	if !s.data.fake {
		jobs.remove_if(&s.data.queue, drop_search_jobs, nil)
		held_remove_if(&s.data, drop_search_jobs, nil)
	}
}

@(private = "file")
search_send :: proc(s: ^State, q: string) {
	sr := &s.search
	sr.due = 0
	log.infof("search: \"%s\" (query %d)", q, sr.gen)
	if s.data.fake {
		fake_search(s, q)
		return
	}
	if s.data.account != .Signed_In || search_from_memory(s, q) {
		return
	}
	sr.loading = true
	push_job(&s.data, {payload = Search_Job{gen = sr.gen, query = small(q)}})
}

// search_go puts q in the field and searches for it, for Back and Forward
// to the search at history place at.
search_go :: proc(s: ^State, q: string, at: Maybe(int)) {
	search_stop(s)
	s.search.place = at
	ui.field_set_text(&s.search.field, q)
	search_send(s, q)
}

// search_shown records the results that just became the open list in the
// history: at the place Back or Forward went to, or as a new place. Until
// then the history stays at the place still showing, so a search cleared
// or failed before its results came leaves the history as it was.
@(private = "file")
search_shown :: proc(s: ^State) {
	sr := &s.search
	if at, ok := sr.place.?; ok {
		s.history.at = at
		s.history.restore = s.history.scroll[at]
		sr.place = nil
		return
	}
	history_visit(s, Search_Place{query = sr.query})
}

// search_close leaves the results for the sidebar's playlist.
search_close :: proc(s: ^State) {
	sr := &s.search
	showing := sr.fake_source == .Search if s.data.fake else s.data.view.source == .Search
	if showing {
		select_playlist(s, s.library.playlist)
	}
	found_free(sr)
	sr.query = {}
	sr.error = {}
	sr.fake_counts = {}
}

// search_forget drops the query, its results and the field's text, for a
// sign-out: the next account doesn't see this one's search.
search_forget :: proc(s: ^State) {
	sr := &s.search
	search_stop(s)
	found_free(sr)
	ui.field_set_text(&sr.field, "")
	sr.query = {}
	sr.error = {}
	sr.browsing = false
}

// search_leave is for select_playlist: the sidebar's list replaces
// whatever was browsed.
search_leave :: proc(s: ^State) -> (was_browsing: bool) {
	sr := &s.search
	was_browsing = sr.browsing
	sr.browsing = false
	sr.fake_source = .None
	return
}

// search_result takes a Search job's result.
search_result :: proc(s: ^State, res: ^Result, job: Search_Job) {
	sr := &s.search
	if job.gen != sr.gen {
		return // for an older query
	}
	sr.loading = false
	if _, failed := res.err.?; failed {
		sr.error = res.message
		return
	}
	answer, _ := res.payload.(Search_Result)
	sr.error = {}
	found_free(sr)
	sr.arena = take(&res.arena)
	sr.found = answer.found
	sr.query = job.query
	q := small_str(&sr.query)
	log.infof("search: \"%s\": %d songs, %d albums, %d artists, %d playlists", q, len(answer.rows), len(sr.found.albums), len(sr.found.artists), len(sr.found.playlists))

	browse_begin(s)
	d := &s.data
	view_close(d)
	v := &d.view
	v.source = .Search
	v.id = sr.query
	v.name = small(fmt.tprintf("Results for “%s”", q))
	view_init(v)
	if v.has_arena {
		v.found = found_clone(sr.found, vmem.arena_allocator(&v.arena))
	}
	view_add_rows(v, 0, SEARCH_PAGE, answer.rows)
	v.next_offset = SEARCH_PAGE
	view_request_pages(d)
	list_loaded(d, v)
	search_shown(s)
}

// search_from_memory shows the results kept for q, if they're recent
// enough (list_stale), without asking TIDAL.
@(private = "file")
search_from_memory :: proc(s: ^State, q: string) -> bool {
	d := &s.data
	i := lru_find(d, .Search, q)
	if i < 0 {
		return false
	}
	e := &d.lists.entries[i].view
	if list_stale(.Search, {}, e.fetched, nil, unix_now()) {
		lru_drop(d, i)
		return false
	}
	sr := &s.search
	sr.loading = false
	sr.error = {}
	found_free(sr)
	sr.arena = arena_new()
	if sr.arena == nil {
		return false
	}
	sr.found = found_clone(e.found, vmem.arena_allocator(sr.arena))
	sr.query = small(q)
	browse_begin(s)
	// Out of memory first, so closing the open list can't drop it.
	kept := lru_remove(d, i)
	view_close(d)
	kept.gen = d.view.gen
	d.view = kept
	log.infof("search: \"%s\": %d songs from memory", q, d.view.count)
	search_shown(s)
	return true
}

// found_clone copies found lists into a.
found_clone :: proc(f: Found_Lists, a: runtime.Allocator) -> Found_Lists {
	clone :: proc(list: []Found, a: runtime.Allocator) -> []Found {
		out := make([]Found, len(list), a)
		for x, i in list {
			out[i] = found_copy(x, a)
		}
		return out
	}
	return {clone(f.albums, a), clone(f.artists, a), clone(f.playlists, a)}
}

// found_copy is f with its strings and artists copied into a.
found_copy :: proc(f: Found, a: runtime.Allocator) -> Found {
	out := f
	out.uuid = strings.clone(f.uuid, a)
	out.name = strings.clone(f.name, a)
	out.subtitle = strings.clone(f.subtitle, a)
	out.image = strings.clone(f.image, a)
	out.artist = strings.clone(f.artist, a)
	out.artists = slice.clone(f.artists, a)
	return out
}

// browse_begin resets the table's selection for a list that isn't a
// sidebar entry.
@(private = "file")
browse_begin :: proc(s: ^State) {
	lib := &s.library
	lib.selected = -1
	lib.playing = -1
	lib.status = .None
	lib.list_gen += 1
	s.search.browsing = true
}

// open_list opens an album's tracks, an artist's top tracks or a playlist
// that isn't in the sidebar, for pending_apply. With the fake data it lists
// the rows of an album or artist.
open_list :: proc(s: ^State, p: ^List_Place) {
	if p.source == .Artist {
		artist_visit(s, artist_key(s, p), p.name, p.image)
		if artist_list_open(s, p) {
			return // the page, its full top tracks and its grids share it
		}
	}
	if s.data.fake {
		fake_filter(s, p.source, p.index)
		return
	}
	browse_begin(s)
	list_open(&s.data, p.source, small_str(&p.id), small_str(&p.name), small_str(&p.image), p.hint)
}

// go_to_album opens the album of row i once the frame is done.
go_to_album :: proc(s: ^State, i: int) {
	if row := view_row(s, i); row != nil {
		open_album(s, row.album_id, row.album, row.cover, fake_row_index(s, i))
	}
}

// go_to_artist opens artist k of row i once the frame is done. The fake
// data has one artist a row.
go_to_artist :: proc(s: ^State, i: int, k := 0) {
	row := view_row(s, i)
	if row == nil {
		return
	}
	open_artist_of(s, row.artist, row.artists, k, fake_row_index(s, i))
}

// open_album opens an album once the frame is done. The fake data goes by
// the album of row at in State.rows.
open_album :: proc(s: ^State, id: i64, name, image: string, at: int) {
	if s.data.fake {
		pending_set(s, List_Place{source = .Album, index = at})
	} else if id != 0 {
		pending_set(s, List_Place{source = .Album, id = small(fmt.tprint(id)), name = small(name), image = small(image)})
	}
}

open_artist :: proc(s: ^State, id: i64, name: string, at: int) {
	if s.data.fake {
		pending_set(s, List_Place{source = .Artist, index = at})
	} else if id != 0 {
		pending_set(s, List_Place{source = .Artist, id = small(fmt.tprint(id)), name = small(name)})
	}
}

// open_artist_of opens artist k of artists, or with the fake data the
// artist of row at in State.rows.
open_artist_of :: proc(s: ^State, joined: string, artists: []Artist_Ref, k: int, at: int) {
	if k < len(artists) {
		open_artist(s, artists[k].id, artist_name(joined, artists[k]), at)
	} else {
		open_artist(s, 0, joined, at)
	}
}

// track_link is what Copy song link puts on the clipboard.
track_link :: proc(id: i64) -> string {
	return fmt.tprintf("https://tidal.com/browse/track/%d", id)
}

// browse_header is the title and subtitle for a list that isn't a sidebar
// entry; ok is false for a sidebar entry.
browse_header :: proc(s: ^State) -> (title, subtitle: string, ok: bool) {
	sr := &s.search
	kinds := [Source]string {
		.None     = "",
		.Liked    = "Playlist",
		.Playlist = "Playlist",
		.Search   = "Search",
		.Album    = "Album",
		.Artist   = "Artist · Top tracks",
	}
	if s.data.fake {
		if sr.fake_source == .None {
			return
		}
		return small_str(&sr.fake_title), cat(kinds[sr.fake_source], " · ", songs(sr.fake_count)), true
	}
	v := &s.data.view
	if !sr.browsing || v.source == .None {
		return
	}
	title = small_str(&v.name)
	if view_loading(v) {
		subtitle = cat(kinds[v.source], " · loading, ", songs(v.loaded_rows), " so far")
	} else {
		subtitle = cat(kinds[v.source], " · ", songs(v.count))
	}
	if v.source == .Search && (sr.loading || sr.due > 0) {
		subtitle = fmt.tprintf("%s · searching for “%s”", subtitle, search_query(s))
	}
	return title, subtitle, true
}

// search_showing says whether the search results are the open list.
search_showing :: proc(s: ^State) -> bool {
	if s.data.fake {
		return s.search.fake_source == .Search
	}
	return s.search.browsing && s.data.view.source == .Search
}

// search_status says a search is out while its results aren't showing.
search_status :: proc(s: ^State) -> string {
	sr := &s.search
	if (sr.loading || sr.due > 0) && !search_showing(s) {
		return fmt.tprintf("Searching for “%s”…", search_query(s))
	}
	return ""
}

// draw_search_tabs is the row of tabs over the search results. A tab other
// than Songs shows its list in place of the table.
draw_search_tabs :: proc(s: ^State) {
	sr := &s.search
	counts := [Search_Tab]int {
		.Songs     = view_count(s),
		.Albums    = found_count(s, .Albums),
		.Artists   = found_count(s, .Artists),
		.Playlists = found_count(s, .Playlists),
	}
	names := [Search_Tab]string {
		.Songs     = "Songs",
		.Albums    = "Albums",
		.Artists   = "Artists",
		.Playlists = "Playlists",
	}
	ui.column("", {}, ui.fill(), ui.px(SEARCH_TABS_H))
	ui.spacer(ui.px(4))
	{
		ui.row("search_tabs", {}, ui.fill(), ui.px(30))
		ui.spacer(ui.px(LIST_PAD))
		ui.text_pad(10)
		ui.text_align(.Center)
		ui.radius(15)
		// The highlight slides to the tab picked, over the ones between,
		// and takes on their widths and lights their labels on the way. The
		// widths are measured here, as a new row has no rects to go by.
		if sr.tab_frame + 1 < s.ui.frame {
			sr.tab_at, sr.tab_v = f32(sr.tab), 0
		}
		sr.tab_frame = s.ui.frame
		ui.spring(&s.ui, &sr.tab_at, &sr.tab_v, f32(sr.tab), 36)
		labels: [Search_Tab]string
		tab_x, tab_w: [Search_Tab]f32
		x: f32 = LIST_PAD
		for tab in Search_Tab {
			labels[tab] = fmt.tprintf("%s  %d", names[tab], counts[tab])
			tab_x[tab] = x
			tab_w[tab] = ui.text_width(.Medium, 13, labels[tab]) + 32
			x += tab_w[tab] + SEARCH_TAB_GAP
		}
		from := Search_Tab(clamp(int(sr.tab_at), 0, len(Search_Tab) - 2))
		to := Search_Tab(int(from) + 1)
		part := sr.tab_at - f32(from)
		ui.set_next_background(SURFACE_ACTIVE)
		lit := ui.box_make("", {.Floating_X, .Floating_Y, .Draw_Background}, ui.px(math.lerp(tab_w[from], tab_w[to], part)), ui.px(30))
		lit.fixed_pos.x = math.lerp(tab_x[from], tab_x[to], part)
		for tab in Search_Tab {
			ui.text_style(.Medium, 13, mix(SECONDARY, TEXT, max(1 - abs(sr.tab_at - f32(tab)), 0)))
			sig := ui.button(fmt.tprintf("%s###tab%d", labels[tab], int(tab)), ui.px(tab_w[tab]), ui.fill())
			if sig.clicked {
				sr.tab = tab
				ui.data_changed()
			}
			ui.spacer(ui.px(SEARCH_TAB_GAP))
		}
	}
}

@(private = "file")
found_count :: proc(s: ^State, tab: Search_Tab) -> int {
	sr := &s.search
	if s.data.fake {
		return sr.fake_counts[int(tab) - 1] if tab != .Songs else sr.fake_count
	}
	switch tab {
	case .Songs:
		return view_count(s)
	case .Albums:
		return len(sr.found.albums)
	case .Artists:
		return len(sr.found.artists)
	case .Playlists:
		return len(sr.found.playlists)
	}
	return 0
}

// found_at is item i of a tab other than Songs.
@(private = "file")
found_at :: proc(s: ^State, tab: Search_Tab, i: int) -> Found {
	sr := &s.search
	if !s.data.fake {
		switch tab {
		case .Songs:
		case .Albums:
			return sr.found.albums[i]
		case .Artists:
			return sr.found.artists[i]
		case .Playlists:
			return sr.found.playlists[i]
		}
		return {}
	}
	at := sr.fake_found[int(tab) - 1][i]
	#partial switch tab {
	case .Albums:
		row := &s.rows[at]
		return {id = i64(at), name = row.album, subtitle = fmt.tprintf("Album · %s", row.artist), artist = row.artist}
	case .Artists:
		return {id = i64(at), name = s.rows[at].artist, subtitle = "Artist"}
	case .Playlists:
		return {id = i64(at), name = PLAYLISTS[at], subtitle = "Playlist"}
	}
	return {}
}

// draw_found_list lists the albums, artists or playlists found in a view w
// wide and h tall, under the same header as the songs, which collapses the
// same way. A click opens one.
draw_found_list :: proc(s: ^State, w, h: f32) {
	sr := &s.search
	tab := sr.tab
	head := search_list_header(nav_reserve(s))
	top := head.hero + head.actions
	list := ui.scroll_view("found", ui.px(w), ui.px(h), inset_end = bar_inset(s), bar_top = window_bar_top(s))
	history_scroll(s, list)
	if list.view_off.y < top {
		draw_search_hero(s, head, list.view_off.y)
	} else {
		ui.spacer(ui.px(top))
	}
	{
		items := ui.column("found_rows", {}, ui.fill(), ui.children_sum())
		items.pad = {LIST_PAD, LIST_PAD_Y}
		ui.accessible(items, .List, fmt.tprintf("%v", tab))
		n := found_count(s, tab)
		rows := ui.virtual_rows(list, n, TRACK_ROW_H, top + LIST_PAD_Y)
		for i in rows.first ..< rows.last {
			f := found_at(s, tab, i)
			ui.set_next_radius(6)
			row_highlight(LIST_ROWS, false)
			row := ui.row(fmt.tprintf("##found%d", i), {.Clickable, .Draw_Background, .Draw_Hot_Effects, .Instant_Hover}, ui.fill(), ui.px(TRACK_ROW_H))
			ui.accessible(row, .Row, fmt.tprintf("%s, %s", f.name, f.subtitle))
			source := FOUND_SOURCE[tab]
			if ui.signal(row).clicked {
				open_card(s, source, f)
			}
			defer if ui.right_clicked_in(row) {
				open_found_menu(s, source, f)
			}
			ui.spacer(ui.px(16))
			kind := FOUND_COVER[tab]
			cover_art(s, kind, f.image, u32(i) * 2654435761 >> 7, 40, ui.px(52), 20 if kind == .Artist else 4)
			ui.spacer(ui.px(8))
			ui.column("", {}, ui.fill(), ui.fill())
			ui.spacer(ui.px(9))
			ui.text_pad(4)
			ui.text_style(.Medium, 14, TEXT)
			ui.label(f.name, ui.fill(), ui.px(20))
			ui.text_style(.Regular, 13, SECONDARY)
			if tab == .Albums && f.artist != "" {
				ui.row("", {}, ui.fill(), ui.px(18))
				ui.label("Album ·", ui.text_size(), ui.fill())
				// The fake data's album id is the row it's found at.
				if k, sig := artist_links(s, f.artist, f.artists, 0); sig.clicked {
					open_artist_of(s, f.artist, f.artists, k, int(f.id))
				}
			} else {
				ui.label(f.subtitle, ui.fill(), ui.px(18))
			}
		}
	}
	draw_pinned_header(s, list, head, {}, {}, headings = false)
}

// view_cover is the cover the list header shows, if any.
view_cover :: proc(s: ^State) -> (kind: cover.Kind, id: string, show: bool) {
	v := &s.data.view
	if s.data.fake {
		return
	}
	#partial switch v.source {
	case .None, .Search:
		return
	case .Album:
		return .Album, small_str(&v.image), true
	case .Artist:
		// Opened from a row the list has no picture; the page's Info has.
		n, _ := strconv.parse_i64(small_str(&v.id))
		if page := artist_find(&s.data, n); page != nil && page.picture.len > 0 {
			return .Artist, small_str(&page.picture), true
		}
		return .Artist, small_str(&v.image), true
	}
	return .Playlist, small_str(&v.image), true
}

// The worker's side.

// found_lists turns TIDAL's search results into what the tabs show.
found_lists :: proc(r: tidal.Search_Results, a: runtime.Allocator) -> (out: Found_Lists) {
	albums := make([]Found, min(len(r.albums), FOUND_MAX), a)
	for &f, i in albums {
		al := r.albums[i]
		f = {id = al.id, name = al.name, image = al.cover, tracks = al.num_tracks}
		f.artist, f.artists = join_artists(al.artists, al.artist, a)
		f.subtitle = fmt.aprintf("Album · %s", f.artist, allocator = a) if f.artist != "" else "Album"
	}
	artists := make([]Found, min(len(r.artists), FOUND_MAX), a)
	for &f, i in artists {
		ar := r.artists[i]
		f = {id = ar.id, name = ar.name, image = ar.picture, subtitle = "Artist"}
	}
	playlists := make([]Found, min(len(r.playlists), FOUND_MAX), a)
	for &f, i in playlists {
		pl := r.playlists[i]
		f = {uuid = pl.id, name = pl.name, image = pl.square_picture, tracks = pl.num_tracks}
		f.subtitle = strings.concatenate({"Playlist · ", songs(pl.num_tracks)}, a)
	}
	return {albums, artists, playlists}
}

// more_tracks is a page of a list that isn't a sidebar entry, for a Tracks
// job: more search results, an album's tracks or an artist's top tracks.
more_tracks :: proc(s: ^tidal.Session, job: Tracks_Job, a: runtime.Allocator) -> (tracks: []tidal.Track, err: tidal.Error) {
	id := job.id
	key := small_str(&id)
	#partial switch job.source {
	case .Search:
		found := tidal.search(s, key, {.Track}, int(job.limit), int(job.offset), a) or_return
		return found.tracks, nil
	case .Album:
		n, _ := strconv.parse_i64(key)
		return tidal.album_tracks(s, n, int(job.limit), int(job.offset), allocator = a)
	case .Artist:
		n, _ := strconv.parse_i64(key)
		return tidal.artist_top_tracks(s, n, int(job.limit), int(job.offset), a)
	}
	return nil, nil
}

// Fake data

// fold lowercases s for matching without case.
@(private = "file")
fold :: proc(s: string) -> string {
	b := make([dynamic]u8, 0, len(s), context.temp_allocator)
	for r in s {
		bytes, n := utf8.encode_rune(unicode.to_lower(r))
		append(&b, ..bytes[:n])
	}
	return string(b[:])
}

@(private = "file")
fake_add_found :: proc(s: ^State, kind: int, at: i32, name: proc(row: ^Row) -> string) {
	sr := &s.search
	if sr.fake_counts[kind] >= FOUND_MAX {
		return
	}
	for j in sr.fake_found[kind][:sr.fake_counts[kind]] {
		if name(&s.rows[j]) == name(&s.rows[at]) {
			return
		}
	}
	sr.fake_found[kind][sr.fake_counts[kind]] = at
	sr.fake_counts[kind] += 1
}

// fake_search finds the fake rows whose title, artist or album has q in
// it, and the albums, artists and playlists among them.
@(private = "file")
fake_search :: proc(s: ^State, q: string) {
	sr := &s.search
	needle := fold(q)
	sr.fake_count = 0
	sr.fake_counts = {}
	for &row, i in s.rows {
		if !strings.contains(fold(row.title), needle) && !strings.contains(fold(row.artist), needle) && !strings.contains(fold(row.album), needle) {
			continue
		}
		sr.fake[sr.fake_count] = i32(i)
		sr.fake_count += 1
		fake_add_found(s, 0, i32(i), proc(r: ^Row) -> string {return r.album})
		fake_add_found(s, 1, i32(i), proc(r: ^Row) -> string {return r.artist})
	}
	for name, i in PLAYLISTS {
		if strings.contains(fold(name), needle) && sr.fake_counts[2] < FOUND_MAX {
			sr.fake_found[2][sr.fake_counts[2]] = i32(i)
			sr.fake_counts[2] += 1
		}
	}
	browse_begin(s)
	sr.query = small(q)
	sr.fake_source = .Search
	sr.fake_title = small(fmt.tprintf("Results for “%s”", q))
	log.infof("search: \"%s\": %d songs, %d albums, %d artists, %d playlists", q, sr.fake_count, sr.fake_counts[0], sr.fake_counts[1], sr.fake_counts[2])
	search_shown(s)
}

// fake_filter lists the fake rows of the album or artist of row at.
@(private = "file")
fake_filter :: proc(s: ^State, source: Source, at: int) {
	sr := &s.search
	name := s.rows[at].album if source == .Album else s.rows[at].artist
	title := small(name)
	sr.fake_count = 0
	for &row, i in s.rows {
		if (source == .Album && row.album == name) || (source == .Artist && row.artist == name) {
			sr.fake[sr.fake_count] = i32(i)
			sr.fake_count += 1
		}
	}
	browse_begin(s)
	sr.fake_source = source
	sr.fake_title = title
}

// fake_row is row i of a fake list, or nil when no fake list is showing.
fake_row :: proc(s: ^State, i: int) -> (row: ^Row, listed: bool) {
	sr := &s.search
	if sr.fake_source == .None {
		return nil, false
	}
	if i < 0 || i >= sr.fake_count {
		return nil, true
	}
	return &s.rows[sr.fake[i]], true
}

// fake_row_index is the index in State.rows of row i of the open list.
fake_row_index :: proc(s: ^State, i: int) -> int {
	sr := &s.search
	return int(sr.fake[i]) if sr.fake_source != .None else i
}

fake_count :: proc(s: ^State) -> (n: int, listed: bool) {
	sr := &s.search
	return sr.fake_count, sr.fake_source != .None
}

// Shell

// shell_update tells the shell about the focused text field, the
// accessibility tree and the drag regions when they changed. Run it after ui.end_frame.
shell_update :: proc(s: ^State, shell: ^platform.Shell) {
	if input, changed := ui.text_input(&s.ui); changed && shell.set_text_input != nil {
		shell.set_text_input(&input)
	}
	nodes, h := ui.access_tree(&s.ui)
	if h != s.access_sent && shell.set_accessibility != nil {
		shell.set_accessibility(raw_data(nodes), u32(len(nodes)))
		s.access_sent = h
	}
	rects := ui.drag_regions(&s.ui)
	if dh := hash.fnv64a(mem.slice_to_bytes(rects)); dh != s.drag_sent && shell.set_drag_regions != nil {
		shell.set_drag_regions(cast([^][4]f32)raw_data(rects), u32(len(rects)))
		s.drag_sent = dh
	}
	send_decorations(s, shell)
}
