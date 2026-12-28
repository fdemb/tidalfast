// The command palette, which Cmd-K opens over any page: a field, and under
// it the pages, playlists, places visited lately and player actions that
// match what's typed. The last line searches TIDAL for it. It's a menu
// (ui.menu) with a text field in it, so a click outside, Escape and the
// focus behave as for any other menu.
package app

import "core:fmt"
import "core:slice"
import "core:strings"
import "core:unicode"

import "../audio"
import "../text"
import "../ui"

PALETTE :: "palette"
PALETTE_HINT :: "⌘K" when ODIN_OS == .Darwin else "Ctrl+K"
PALETTE_W :: 520
PALETTE_ROWS :: 8 // there's no scrolling; typing narrows it down
PALETTE_RECENT :: 3 // places visited shown before anything is typed
PALETTE_ROW_H :: 36
PALETTE_FIELD_H :: 44
PALETTE_PLACEHOLDER :: "Go to, play or search"

Palette :: struct {
	field:    ui.Text_Field,
	selected: int,
	mouse:    [2]f32, // where it was last frame: only a moving mouse selects
}

Palette_Command :: enum u8 {
	Toggle_Play,
	Next,
	Previous,
	Shuffle,
	Repeat,
	Mute,
	Like,
	Reveal,
	Bit_Perfect,
}

Palette_Action :: union {
	Place,
	Palette_Command,
}

Palette_Entry :: struct {
	icon:   string,
	font:   text.Font, // .Icon or .Icon_Fill, which has the icon
	name:   string,
	words:  string, // other words that find it, not shown
	note:   string, // dim at the end: its shortcut, or what kind of thing it is
	action: Palette_Action,
}

palette_toggle :: proc(s: ^State) {
	if ui.menu_is_open(PALETTE) {
		ui.close_menu()
		return
	}
	ui.field_set_text(&s.palette.field, "")
	s.palette.selected = 0
	s.palette.mouse = ui.mouse()
	ui.open_menu(PALETTE, {})
}

draw_palette :: proc(s: ^State, w, h: f32) {
	open := ui.menu_is_open(PALETTE)
	if open && ui.take_field_key(.Escape) {
		ui.close_menu()
		open = false
	}
	if open {
		// Kept in the middle as the window changes size.
		width := min(w - 32, PALETTE_W)
		s.ui.menu_pos = {(w - width) / 2, min(h * 0.16, 120)}
	}
	if ui.menu(PALETTE, min(w - 32, PALETTE_W)) {
		palette_contents(s, open)
	}
}

@(private = "file")
palette_contents :: proc(s: ^State, open: bool) {
	p := &s.palette
	step := 0
	if open {
		for ui.take_field_key(.Down) {
			step += 1
		}
		for ui.take_field_key(.Up) {
			step -= 1
		}
	}
	// The field has the focus as long as the palette is open.
	ui.text_style(.Regular, 15, TEXT)
	field := ui.text_field("field", &p.field, PALETTE_PLACEHOLDER, ui.fill(), PALETTE_FIELD_H, focus = open && s.ui.focus == 0, has_menu = false)
	field.box.flags -= {.Draw_Background, .Draw_Border}
	if field.changed {
		p.selected = 0
	}
	ui.menu_separator()

	entries := palette_entries(s, strings.trim_space(ui.field_text(&p.field)))
	n := len(entries)
	p.selected = clamp(p.selected, 0, n - 1)
	if step != 0 {
		p.selected = ((p.selected + step) % n + n) % n
	}
	moved := ui.mouse() != p.mouse
	p.mouse = ui.mouse()
	picked := p.selected if field.submitted else -1
	for e, i in entries {
		sig := palette_row(s, e, i)
		if moved && sig.hovering && p.selected != i {
			p.selected = i
			ui.data_changed()
		}
		if sig.clicked {
			picked = i
		}
	}
	if open && picked >= 0 {
		// Closed first, so what it does can take the focus.
		ui.close_menu(at_once = true)
		palette_run(s, entries[picked].action)
	}
}

@(private = "file")
palette_row :: proc(s: ^State, e: Palette_Entry, i: int) -> ui.Signal {
	selected := i == s.palette.selected
	ui.set_next_radius(ui.MENU_RADIUS - ui.MENU_PAD)
	ui.set_next_background({1, 1, 1, 0.05} if selected else {})
	b := ui.row(fmt.tprintf("###row%d", i), {.Clickable, .Draw_Background}, ui.fill(), ui.px(PALETTE_ROW_H))
	ui.accessible(b, .Menu_Item, e.name, e.note, selected = selected)
	ui.spacer(ui.px(ui.MENU_ITEM_PAD))
	{
		ui.text_style(e.font, 16, TEXT if selected else SECONDARY)
		ui.set_next_text_align(.Center)
		ui.label(e.icon, ui.px(18), ui.fill())
	}
	ui.spacer(ui.px(10))
	{
		ui.text_style(.Regular, 13, TEXT)
		ui.label(e.name, ui.fill(), ui.fill())
	}
	ui.spacer(ui.px(10))
	ui.text_style(.Regular, 12, QUIET)
	ui.label(e.note, ui.text_size(), ui.fill())
	ui.spacer(ui.px(ui.MENU_ITEM_PAD))
	return ui.signal(b)
}

// palette_entries is what the palette lists for query, best first. Before
// anything is typed that's where the user was lately, then the pages and
// actions, without the playlists.
palette_entries :: proc(s: ^State, query: string) -> []Palette_Entry {
	all := make([dynamic]Palette_Entry, 0, 64, context.temp_allocator)
	if query == "" {
		add_recent(s, &all, PALETTE_RECENT)
		add_pages(&all)
		add_commands(s, &all)
		return all[:min(len(all), PALETTE_ROWS)]
	}
	add_pages(&all)
	add_commands(s, &all)
	add_recent(s, &all, HISTORY_MAX)
	for i in 1 ..< sidebar_count(s) {
		add_place(s, &all, playlist_place(s, i))
	}

	Match :: struct {
		score, at: int,
	}
	matches := make([dynamic]Match, 0, len(all), context.temp_allocator)
	q := palette_fold(query)
	for e, at in all {
		if score := palette_score(q, palette_fold(e.name), e.words); score > 0 {
			append(&matches, Match{score, at})
		}
	}
	slice.stable_sort_by(matches[:], proc(a, b: Match) -> bool {return a.score > b.score})
	count := min(len(matches), PALETTE_ROWS - 1)
	out := make([]Palette_Entry, count + 1, context.temp_allocator)
	for m, i in matches[:count] {
		out[i] = all[m.at]
	}
	out[count] = {
		icon   = text.ICON_MAGNIFYING_GLASS,
		font   = .Icon,
		name   = fmt.tprintf("Search TIDAL for “%s”", query),
		action = Place(Search_Place{query = small(query)}),
	}
	return out
}

// palette_score is how well an entry matches q, 0 for not at all. Every
// word of q has to be in its name, or start one of its other words. All of
// them are folded.
palette_score :: proc(q, name, words: string) -> int {
	if strings.has_prefix(name, q) {
		return 4
	}
	starts :: proc(s, word: string) -> bool {
		return strings.has_prefix(s, word) || strings.contains(s, fmt.tprintf(" %s", word))
	}
	score := 3
	rest := q
	for word in strings.fields_iterator(&rest) {
		switch {
		case starts(name, word):
		case strings.contains(name, word):
			score = min(score, 2)
		case starts(words, word):
			score = min(score, 1)
		case:
			return 0
		}
	}
	return score
}

// palette_fold is s in lower case without the accents of Latin letters, so
// "joga" finds "Jóga".
palette_fold :: proc(s: string) -> string {
	b := strings.builder_make(0, len(s), context.temp_allocator)
	for r in s {
		c := unicode.to_lower(r)
		switch c {
		case 'à' ..= 'å', 'ā', 'ă', 'ą':
			c = 'a'
		case 'ç', 'ć', 'č':
			c = 'c'
		case 'ď', 'đ':
			c = 'd'
		case 'è' ..= 'ë', 'ē', 'ė', 'ę', 'ě':
			c = 'e'
		case 'ğ':
			c = 'g'
		case 'ì' ..= 'ï', 'ī', 'į', 'ı':
			c = 'i'
		case 'ł', 'ľ':
			c = 'l'
		case 'ñ', 'ń', 'ň':
			c = 'n'
		case 'ò' ..= 'ö', 'ø', 'ō', 'ő':
			c = 'o'
		case 'ř':
			c = 'r'
		case 'ś', 'š', 'ş', 'ș':
			c = 's'
		case 'ť', 'ţ', 'ț':
			c = 't'
		case 'ù' ..= 'ü', 'ū', 'ů', 'ű', 'ų':
			c = 'u'
		case 'ý', 'ÿ':
			c = 'y'
		case 'ź', 'ż', 'ž':
			c = 'z'
		}
		strings.write_rune(&b, c)
	}
	return strings.to_string(b)
}

@(private = "file")
add_pages :: proc(all: ^[dynamic]Palette_Entry) {
	append(all, Palette_Entry{text.ICON_HOUSE, .Icon, "Home", "start page", "", Place(Home_Place{})})
	append(all, Palette_Entry{text.ICON_MAGNIFYING_GLASS, .Icon, "Search", "find", SEARCH_HINT, Place(Search_Place{})})
	append(all, Palette_Entry{text.ICON_HEART, .Icon, "Liked Songs", "favourites favorites collection library", "", Place(Playlist_Place{})})
	append(all, Palette_Entry{text.ICON_GEAR, .Icon, "Settings", "preferences options appearance scrollbars blur cover title bar account", "", Place(Settings_Place{})})
}

// add_commands adds the player's actions, named for what they'd do now.
@(private = "file")
add_commands :: proc(s: ^State, all: ^[dynamic]Palette_Entry) {
	add :: proc(all: ^[dynamic]Palette_Entry, icon: string, font: text.Font, name, words, note: string, c: Palette_Command) {
		append(all, Palette_Entry{icon, font, name, words, note, c})
	}
	if playback_item(s) != nil {
		if playback_playing(s) {
			add(all, text.ICON_PAUSE, .Icon_Fill, "Pause", "stop music", PLAY_HINT, .Toggle_Play)
		} else {
			add(all, text.ICON_PLAY, .Icon_Fill, "Play", "resume start music", PLAY_HINT, .Toggle_Play)
		}
		add(all, text.ICON_SKIP_FORWARD, .Icon_Fill, "Next song", "skip forward track", NEXT_HINT, .Next)
		add(all, text.ICON_SKIP_BACK, .Icon_Fill, "Previous song", "back last track", PREVIOUS_HINT, .Previous)
		track := playing_track(s)
		if s.data.fake || track > 0 {
			liked := liked_has(&s.data, track)
			add(all, text.ICON_HEART_FILL if liked else text.ICON_HEART, .Icon_Fill if liked else .Icon, "Remove the playing song from Liked Songs" if liked else "Save the playing song to Liked Songs", "like unlike heart favourite favorite", "", .Like)
		}
		add(all, text.ICON_PLAYLIST, .Icon, "Show the playing song in its list", "reveal current where", "", .Reveal)
	}
	add(all, text.ICON_SHUFFLE, .Icon, "Turn shuffle off" if s.settings.shuffle else "Turn shuffle on", "random mix", "", .Shuffle)
	switch s.settings.repeat {
	case .Off:
		add(all, text.ICON_REPEAT, .Icon, "Repeat all", "loop", "", .Repeat)
	case .All:
		add(all, text.ICON_REPEAT_ONCE, .Icon, "Repeat one", "loop", "", .Repeat)
	case .One:
		add(all, text.ICON_REPEAT, .Icon, "Turn repeat off", "loop", "", .Repeat)
	}
	if !output_on(s) {
		if s.settings.volume == 0 {
			add(all, text.ICON_SPEAKER_HIGH, .Icon, "Unmute", "volume sound", "", .Mute)
		} else {
			add(all, text.ICON_SPEAKER_SLASH, .Icon, "Mute", "volume sound silence quiet", "", .Mute)
		}
	}
	when audio.BIT_PERFECT {
		add(all, text.ICON_SPEAKER_HIFI, .Icon, "Turn bit-perfect output off" if s.settings.bit_perfect else "Turn bit-perfect output on", "exclusive hi-res sample rate dac audio quality", "", .Bit_Perfect)
	}
}

// add_recent adds up to most places from the history, newest first, except
// the one showing.
@(private = "file")
add_recent :: proc(s: ^State, all: ^[dynamic]Palette_Entry, most: int) {
	h := &s.history
	left := most
	for i := h.count - 1; i >= 0 && left > 0; i -= 1 {
		if i != h.at && add_place(s, all, h.places[i]) {
			left -= 1
		}
	}
}

// add_place adds a playlist, an album or an artist, unless it's there
// already.
@(private = "file")
add_place :: proc(s: ^State, all: ^[dynamic]Palette_Entry, place: Place) -> bool {
	e := Palette_Entry {
		font   = .Icon,
		action = place,
	}
	#partial switch p in place {
	case Playlist_Place:
		at := p
		i := playlist_index(s, &at)
		if i < 1 || i >= sidebar_count(s) {
			return false // Liked Songs is with the pages
		}
		e.icon, e.note, e.name = text.ICON_PLAYLIST, "Playlist", sidebar_entry(s, i).name
	case List_Place:
		at := p
		if s.data.fake {
			row := &s.rows[p.index]
			e.name = row.artist if p.source == .Artist else row.album
		} else {
			e.name = strings.clone(small_str(&at.name), context.temp_allocator)
		}
		#partial switch p.source {
		case .Album:
			e.icon, e.note = text.ICON_VINYL, "Album"
		case .Artist:
			at.artist_view = nil // the page, not a list on it
			e.icon, e.note, e.action = text.ICON_USER, "Artist", Place(at)
		case .Playlist:
			e.icon, e.note = text.ICON_PLAYLIST, "Playlist"
		case:
			return false
		}
	case:
		return false
	}
	if e.name == "" {
		return false
	}
	for old in all {
		if p, ok := old.action.(Place); ok && same_place(p, e.action.(Place)) {
			return false
		}
	}
	append(all, e)
	return true
}

@(private = "file")
palette_run :: proc(s: ^State, action: Palette_Action) {
	switch a in action {
	case Place:
		open_place(s, a)
	case Palette_Command:
		switch a {
		case .Toggle_Play:
			playback_toggle(s)
		case .Next:
			playback_next(s)
		case .Previous:
			playback_previous(s)
		case .Shuffle:
			playback_set_shuffle(s, !s.settings.shuffle)
		case .Repeat:
			playback_set_repeat(s, audio.Repeat((int(s.settings.repeat) + 1) % len(audio.Repeat)))
		case .Mute:
			toggle_mute(s)
		case .Like:
			liked_toggle(s, playing_track(s))
		case .Reveal:
			pending_set(s, Reveal_Playing{})
		case .Bit_Perfect:
			st := s.settings
			st.bit_perfect = !st.bit_perfect
			settings_set(s, st)
		}
	}
	ui.data_changed()
}
