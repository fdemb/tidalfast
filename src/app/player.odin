package app

// Playback on the UI thread's side: the play queue, resolving streams on
// the workers, handing tracks to src/audio, media commands, and Now Playing.
//
// Double-clicking a row snapshots the open list into the queue and plays
// from that row. src/playback runs the queue: it asks for each track's
// stream through playback_want, which pushes a Stream job, and takes the
// result from stream_result.
//
// The queue and where it was are kept on disk with the account's lists,
// so the next start shows the same track, paused at the same place
// (queue_save, playback_restore).
//
// With TIDALFAST_FAKE the fake rows play sine tones, so the player bar,
// queue and gapless switching work without an account.

import "base:intrinsics"
import "base:runtime"
import "core:c/libc"
import "core:log"
import "core:math/rand"
import "core:mem"
import vmem "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"

import "../audio"
import "../cover"
import "../platform"
import "../playback"

ARTWORK_SIZE :: 640
FAKE_TONE_SECONDS :: playback.FAKE_TONE_SECONDS
lossy_message :: playback.lossy_message

Queue_Item :: struct {
	title, artist, album, cover: string,
	seconds:                     int,
	album_id:                    i64,
	artists:                     []Artist_Ref,
	row:                         int, // with the fake data, its row in State.rows
}

Artwork :: struct {
	pixels: []u8, // stb_image's; freed once set_now_playing takes a copy
	w, h:   int,
	serial: u64, // the track it's for
	sent:   bool, // already handed to set_now_playing for this serial
}

// Playback is the queue's engine and what the app keeps beside it: the
// queue's strings, the artwork, and what was last saved and shown.
Playback :: struct {
	using engine:    playback.Engine,
	set_now_playing: proc "c" (info: ^platform.Now_Playing), // the shell's
	capture:         Small, // TIDALFAST_AUDIO_CAPTURE
	window:          int, // TIDALFAST_AUDIO_WINDOW_KB, in bytes
	null_output:     bool, // TIDALFAST_AUDIO_NULL: play to the silent null device

	// The queue: a snapshot of a list, strings in arena.
	arena:           vmem.Arena,
	has_arena:       bool,
	items:           []Queue_Item, // beside the engine's entries
	capacity:        int, // items, entries and order have room for this many
	loaded:          int, // rows loaded when the snapshot was taken
	moved:           u32, // the list's moved then
	list_key:        u64, // list_key of the list the queue came from
	origin:          List_Place, // that list, empty after a restart, see queue_place
	output_seen:     audio.Device_Info, // the last open output, kept while the device reopens; reset when the output setting changes
	dragging:        bool, // the progress bar is held: show the drag position
	drag_seconds:    f64,
	volume_sent:     f32,

	art:             Artwork, // the current track's, for Now Playing
	next_art:        Artwork, // the next track's, fetched with its stream
	np_key:          u64, // what was last sent to Now Playing
	save_key:        u64, // what the queue's rows were last written for
	place_key:       u64, // and where in it, see Queue_Position
	file_key:        u64, // the key of the queue's last file

	// The row of the open list found holding the current track, for when
	// the queue's index doesn't (see playing_row), and what it was found in.
	found_row:       int,
	found_track:     i64,
	found_gen:       u32,
	found_loaded:    int,
	found_count:     int,
}

playback_start :: proc(s: ^State, shell: ^platform.Shell) {
	pb := &s.playback
	pb.index = -1
	pb.set_now_playing = shell.set_now_playing
	pb.capture = small(os.get_env("TIDALFAST_AUDIO_CAPTURE", context.temp_allocator))
	pb.window = audio.STREAM_WINDOW
	if kb, ok := strconv.parse_int(os.get_env("TIDALFAST_AUDIO_WINDOW_KB", context.temp_allocator)); ok {
		pb.window = kb << 10
	}
	pb.null_output = os.get_env("TIDALFAST_AUDIO_NULL", context.temp_allocator) != ""
	s.data.launch_log_path = launch_log_path(runtime.heap_allocator())
	if v, ok := strconv.parse_f32(os.get_env("TIDALFAST_VOLUME", context.temp_allocator)); ok {
		s.volume_before_override = s.settings.volume
		s.settings.volume = clamp(v, 0, 1)
	}
	when !audio.BIT_PERFECT {
		s.settings.bit_perfect = false
	}
	// The app died with a device switched to a track's rate. Put it back
	// before anything plays.
	if s.settings.device.rate != 0 {
		audio.device_change_undo(&s.settings.device)
		s.settings.device = {}
		settings_queue(&s.data, settings_to_save(s))
	}
	pb.player = audio.create(shell.request_redraw, s.settings.volume, small_str(&pb.capture), pb.window, pb.null_output, output_of(s.settings))
	pb.volume_sent = s.settings.volume
}

playback_shutdown :: proc(s: ^State) {
	pb := &s.playback
	if pb.player != nil && pb.index >= 0 && disk_on(&s.data) {
		if remote_on(s) {
			remote_position_file(s)
		} else {
			pb.status = audio.status(pb.player)
		}
		queue_write_now(&s.data, queue_file(pb, context.temp_allocator))
	}
	remote_close(s)
	pair_end(s)
	devices_stop(s)
	audio.destroy(pb.player)
	pb.player = nil
	// destroy put the device back.
	if s.settings.device.rate != 0 {
		s.settings.device = {}
		settings_queue(&s.data, settings_to_save(s), now = true)
	}
	if pb.set_now_playing != nil {
		none: platform.Now_Playing
		pb.set_now_playing(&none)
	}
	playback.release(&pb.engine)
	if pb.has_arena {
		vmem.arena_destroy(&pb.arena)
		pb.has_arena = false
	}
	artwork_free(&pb.art)
	artwork_free(&pb.next_art)
}

// engine is the queue's engine, its hooks pointing at s and its shuffle
// and repeat the settings'. Every call into src/playback goes through it,
// since the tests make a State without playback_start.
engine :: proc(s: ^State) -> ^playback.Engine {
	e := &s.playback.engine
	e.hooks = {user = s, want = playback_want, title = playback_title}
	e.shuffle = s.settings.shuffle
	e.repeat = s.settings.repeat
	return e
}

// playback_want asks for t's stream and its cover for Now Playing.
@(private = "file")
playback_want :: proc(user: rawptr, e: ^playback.Engine, t: ^playback.Track) {
	s := (^State)(user)
	if !e.fake {
		push_job(&s.data, {payload = Stream_Job{track = e.entries[t.item].id, serial = t.serial}})
	}
	request_artwork(s, t)
}

@(private = "file")
playback_title :: proc(user: rawptr, e: ^playback.Engine, i: int) -> string {
	s := (^State)(user)
	return s.playback.items[i].title
}

@(private = "file")
artwork_free :: proc(a: ^Artwork) {
	cover.free_pixels(a.pixels)
	a^ = {}
}

// artwork_follow keeps the artwork with the engine's tracks: the next
// track's moves over when it becomes current, and any for a track no
// longer wanted is freed.
@(private = "file")
artwork_follow :: proc(s: ^State) {
	pb := &s.playback
	if pb.art.serial != pb.cur.serial && pb.next_art.serial == pb.cur.serial && pb.cur.serial != 0 {
		artwork_free(&pb.art)
		pb.art = pb.next_art
		pb.next_art = {}
	}
	if pb.art.serial != 0 && pb.art.serial != pb.cur.serial {
		artwork_free(&pb.art)
	}
	if pb.next_art.serial != 0 && pb.next_art.serial != pb.next.serial {
		artwork_free(&pb.next_art)
	}
}

// queue_snapshot copies v, the open list or the one the queue follows,
// into the queue. The fake data has only the open list.
queue_snapshot :: proc(s: ^State, v: ^Track_View) {
	pb := &s.playback
	n := view_count(s) if s.data.fake else v.count
	a := queue_reset(pb, n)
	pb.fake = s.data.fake
	s.data.queue_view = v.gen
	pb.loaded = v.loaded_rows
	pb.moved = v.moved
	for i in 0 ..< n {
		row := view_row(s, i) if s.data.fake else list_row(v, i)
		if row == nil {
			continue
		}
		queue_fill(pb, i, row, a)
		pb.items[i].row = fake_row_index(s, i)
		if pb.fake {
			pb.entries[i].id = -i64(i + 1)
		}
	}
}

// queue_follow brings the queue up to date with v, the list it was
// snapshot from, as its pages arrive: the rows that came since are copied
// in. Rows that moved take a new snapshot.
@(private = "file")
queue_follow :: proc(s: ^State, v: ^Track_View) {
	pb := &s.playback
	if v.moved != pb.moved || !pb.has_arena {
		queue_snapshot(s, v)
		return
	}
	a := vmem.arena_allocator(&pb.arena)
	if n, old := v.count, len(pb.items); n != old {
		if n > pb.capacity {
			pb.capacity = max(n, 2 * pb.capacity)
			items := make([]Queue_Item, pb.capacity, a)
			entries := make([]audio.Queue_Entry, pb.capacity, a)
			copy(items, pb.items)
			copy(entries, pb.entries)
			pb.items, pb.entries = items, entries
			pb.order = make([]int, pb.capacity, a)
		}
		pb.items = queue_len(pb.items, n)
		pb.entries = queue_len(pb.entries, n)
		pb.order = queue_len(pb.order, n)
		if n > old {
			slice.zero(pb.items[old:])
			slice.zero(pb.entries[old:])
		}
	}
	pb.loaded = v.loaded_rows
	for &e, i in pb.entries {
		if e.id != 0 {
			continue
		}
		if row := list_row(v, i); row != nil {
			queue_fill(pb, i, row, a)
		}
	}
}

// queue_len is s at length n, which can be up to the queue's capacity.
@(private = "file")
queue_len :: proc(s: []$T, n: int) -> []T {
	return ([^]T)(raw_data(s))[:n]
}

// queue_reset makes a new, empty queue of n items, and returns its
// arena's allocator.
queue_reset :: proc(pb: ^Playback, n: int) -> runtime.Allocator {
	if pb.has_arena {
		vmem.arena_destroy(&pb.arena)
	}
	pb.has_arena = vmem.arena_init_growing(&pb.arena) == nil
	a := vmem.arena_allocator(&pb.arena)
	pb.items = make([]Queue_Item, n, a)
	pb.entries = make([]audio.Queue_Entry, n, a)
	pb.order = make([]int, n, a)
	pb.capacity = n
	audio.queue_order(pb.order, nil, false)
	return a
}

// queue_fill makes queue item i row, its strings copied with a.
queue_fill :: proc(pb: ^Playback, i: int, row: ^Row, a: runtime.Allocator) {
	pb.items[i] = {
		title    = strings.clone(row.title, a),
		artist   = strings.clone(row.artist, a),
		album    = strings.clone(row.album, a),
		cover    = strings.clone(row.cover, a),
		seconds  = row.seconds,
		album_id = row.album_id,
		artists  = slice.clone(row.artists, a),
	}
	pb.entries[i] = {id = row.id, album_id = row.album_id, track_num = row.track, seconds = row.seconds}
}

// playback_play_row plays row i of the open list, with the rest of the
// list queued after it. A track preloaded from the old queue isn't reused,
// even at the same row.
playback_play_row :: proc(s: ^State, i: int) {
	if !row_playable(s, i) {
		return
	}
	if remote_on(s) {
		remote_play_row(s, i)
		return
	}
	queue_snapshot(s, &s.data.view)
	s.playback.list_key = list_key(s)
	s.playback.origin = queue_origin(s, i)
	e := engine(s)
	playback.reorder(e, {i})
	e.queue_gen += 1
	playback.start(e, i)
}

// queue_fixed says whether the queue can be edited: something is in it, and
// the list it came from isn't still loading into it.
queue_fixed :: proc(s: ^State) -> bool {
	if playback_item(s) == nil {
		return false
	}
	if remote_on(s) {
		return s.remote.online && !s.remote.following
	}
	v := queue_list(&s.data)
	return s.playback.fake || v == nil || !view_filling(v)
}

// playback_queue_row adds row i of the open list to the queue, right after
// the current track or at the end.
playback_queue_row :: proc(s: ^State, i: int, next: bool) {
	pb := &s.playback
	if !queue_fixed(s) || !row_playable(s, i) {
		return
	}
	if remote_on(s) {
		remote_queue_add(s, i, next)
		return
	}
	n := len(pb.entries)
	at := pb.index + 1 if next else n
	moved := make([]int, n, context.temp_allocator)
	for &m, k in moved {
		m = k if k < at else k + 1
	}
	queue_rebuild(s, moved, n + 1, view_row(s, i), fake_row_index(s, i), at, next)
}

// playback_queue_remove takes the current track out of the queue. The one
// after it plays.
playback_queue_remove :: proc(s: ^State) {
	pb := &s.playback
	if !queue_fixed(s) {
		return
	}
	if remote_on(s) {
		remote_queue_remove(s, pb.index)
		return
	}
	n := len(pb.entries)
	if n == 1 {
		playback_stop(s)
		return
	}
	moved := make([]int, n, context.temp_allocator)
	for &m, k in moved {
		m = k if k < pb.index else k - 1
	}
	moved[pb.index] = -1
	queue_rebuild(s, moved, n - 1, nil, 0, n - 1, false)
}

// queue_rebuild makes the queue one of n items, each going where moved says,
// with row, if it isn't nil, new at place at. The queue stops following its
// list, and still counts as that list's.
@(private = "file")
queue_rebuild :: proc(s: ^State, moved: []int, n: int, row: ^Row, fake_row, at: int, play_next: bool) {
	pb := &s.playback
	e := engine(s)
	arena: vmem.Arena
	if vmem.arena_init_growing(&arena) != nil {
		return
	}
	a := vmem.arena_allocator(&arena)
	items := make([]Queue_Item, n, a)
	entries := make([]audio.Queue_Entry, n, a)
	order := make([]int, n, a)
	fake_id: i64
	for m, i in moved {
		fake_id = min(fake_id, pb.entries[i].id)
		if m < 0 {
			continue
		}
		it := pb.items[i]
		it.title, it.artist = strings.clone(it.title, a), strings.clone(it.artist, a)
		it.album, it.cover = strings.clone(it.album, a), strings.clone(it.cover, a)
		it.artists = slice.clone(it.artists, a)
		items[m], entries[m] = it, pb.entries[i]
	}
	old := pb.arena
	pb.arena = arena
	pb.items = items
	added := 0
	if row != nil {
		added = 1
		// queue_fill writes to the engine's entries, which it still needs.
		was := pb.entries
		pb.entries = entries
		queue_fill(pb, at, row, vmem.arena_allocator(&pb.arena))
		pb.entries = was
		if pb.fake {
			items[at].row = fake_row
			entries[at].id = fake_id - 1
		}
	}
	left := playback.queue_edit(e, entries, order, moved, at, added, play_next)
	vmem.arena_destroy(&old)
	pb.capacity, pb.loaded = n, n
	s.data.queue_view = view_gen(&s.data)
	if !left {
		playback_stop(s)
	}
}

// playback_stop stops the player and forgets the queue and Now Playing,
// as at start. The player and its settings stay.
playback_stop :: proc(s: ^State) {
	pb := &s.playback
	remote_close(s)
	playback.reset(engine(s))
	artwork_free(&pb.art)
	artwork_free(&pb.next_art)
	if pb.has_arena {
		vmem.arena_destroy(&pb.arena)
	}
	pb^ = {
		engine          = pb.engine,
		set_now_playing = pb.set_now_playing,
		capture         = pb.capture,
		window          = pb.window,
		null_output     = pb.null_output,
		volume_sent     = pb.volume_sent,
		save_key        = pb.save_key,
	}
	if pb.set_now_playing != nil {
		none: platform.Now_Playing
		pb.set_now_playing(&none)
	}
	s.library.playing = -1
}

@(private = "file")
request_artwork :: proc(s: ^State, t: ^playback.Track) {
	pb := &s.playback
	artwork_push(s, t, &pb.items[t.item])
}

// artwork_push asks for item's cover, for track t.
artwork_push :: proc(s: ^State, t: ^playback.Track, item: ^Queue_Item) {
	pb := &s.playback
	if pb.fake {
		fake_artwork(pb, t)
		return
	}
	if item.cover == "" {
		return
	}
	image := Image_Job{id = small(item.cover), size = ARTWORK_SIZE, fetch = ARTWORK_SIZE}
	push_job(&s.data, {payload = Artwork_Job{serial = t.serial, image = image}}, PRIORITY_COVER)
}

// fake_artwork gives a fake track a small cover of its own colour, so Now
// Playing shows one without a server.
@(private = "file")
fake_artwork :: proc(pb: ^Playback, t: ^playback.Track) {
	SIDE :: 64
	pixels := ([^]u8)(libc.malloc(SIDE * SIDE * 4)) // freed as stb_image's are
	if pixels == nil {
		return
	}
	h := u32(t.track) * 2654435761
	for i in 0 ..< SIDE * SIDE {
		pixels[i * 4 + 0] = u8(h >> 8)
		pixels[i * 4 + 1] = u8(h >> 16)
		pixels[i * 4 + 2] = u8(i % SIDE * 4)
		pixels[i * 4 + 3] = 255
	}
	a := &pb.art if t == &pb.cur else &pb.next_art
	artwork_free(a)
	a^ = {pixels = pixels[:SIDE * SIDE * 4], w = SIDE, h = SIDE, serial = t.serial}
}

// artwork_result takes an Artwork job's result.
artwork_result :: proc(s: ^State, res: ^Result, job: Artwork_Job) {
	pb := &s.playback
	a: ^Artwork
	switch job.serial {
	case 0:
		return
	case pb.cur.serial:
		a = &pb.art
	case pb.next.serial:
		a = &pb.next_art
	case:
		return
	}
	img, ok := &res.payload.(Image_Result)
	if !ok || img.pixels == nil {
		return
	}
	artwork_free(a)
	a^ = {pixels = take(&img.pixels), w = img.w, h = img.h, serial = job.serial}
}

// stream_result takes a Stream job's result.
stream_result :: proc(s: ^State, res: ^Result, job: Stream_Job) {
	e := engine(s)
	stream, _ := res.payload.(Stream_Result)
	if err, failed := res.err.?; failed {
		playback.stream_failed(e, job.serial, err, small_str(&res.message), small_str(&stream.codec))
		return
	}
	playback.stream_resolved(e, job.serial, &stream.info)
}

playback_next :: proc(s: ^State) {
	if remote_on(s) {
		remote_command(s, "next")
		return
	}
	playback.next(engine(s))
}

playback_previous :: proc(s: ^State) {
	if remote_on(s) {
		remote_command(s, "previous")
		return
	}
	playback.previous(engine(s))
}

// playback_shuffle, playback_repeat and playback_volume are the settings of
// the device that plays.
playback_shuffle :: proc(s: ^State) -> bool {
	return s.remote.shuffle if remote_on(s) else s.settings.shuffle
}

playback_repeat :: proc(s: ^State) -> audio.Repeat {
	return s.remote.repeat if remote_on(s) else s.settings.repeat
}

playback_volume :: proc(s: ^State) -> f32 {
	return s.remote.volume if remote_on(s) else s.settings.volume
}

// playback_set_shuffle turns shuffle on or off. Turning it on shuffles
// what's after the current track; off goes back to list order from it.
playback_set_shuffle :: proc(s: ^State, on: bool) {
	if remote_on(s) {
		remote_set_shuffle(s, on)
		return
	}
	s.settings.shuffle = on
	settings_queue(&s.data, settings_to_save(s))
	if e := engine(s); e.index >= 0 {
		playback.reorder(e, {e.index})
		playback.drop_next(e)
	}
}

playback_set_repeat :: proc(s: ^State, repeat: audio.Repeat) {
	if remote_on(s) {
		remote_set_repeat(s, repeat)
		return
	}
	s.settings.repeat = repeat
	settings_queue(&s.data, settings_to_save(s))
	playback.drop_next(engine(s))
}

// playback_toggle plays when nothing plays (idle, paused or at the end of
// the queue) and pauses otherwise.
playback_toggle :: proc(s: ^State) {
	playback_set_paused(s, playback_playing(s))
}

// playback_set_paused pauses or plays. Playing with nothing loaded starts
// the selected row, or the first; playing at the end of the queue starts
// it again from the top.
playback_set_paused :: proc(s: ^State, paused: bool) {
	pb := &s.playback
	if !paused && (s.remote.state == .Stopped if remote_on(s) else pb.index < 0 || pb.cur.serial == 0) {
		sel := s.library.selected
		playback_play_row(s, sel if sel >= 0 else 0)
		return
	}
	if remote_on(s) {
		remote_set_paused(s, paused)
		return
	}
	playback.set_paused(engine(s), paused)
}

playback_seek :: proc(s: ^State, seconds: f64) {
	if remote_on(s) {
		remote_seek(s, seconds)
		return
	}
	playback.seek(engine(s), seconds)
}

Volume_Change :: enum {Drag, Scroll, Commit}

playback_set_volume :: proc(s: ^State, v: f32, change := Volume_Change.Commit) {
	pb := &s.playback
	s.volume_tip_until = s.ui.time + 0.8 if change != .Drag && !s.ui.menu_open else 0
	if remote_on(s) {
		remote_set_volume(s, v)
		if v > 0 && change != .Drag {
			s.remote.volume_unmute = v
		}
		return
	}
	s.settings.volume = v
	if pb.player != nil && v != pb.volume_sent {
		audio.set_volume(pb.player, v)
		pb.volume_sent = v
	}
	if change == .Drag {
		return
	}
	s.volume_before_override = nil
	if v > 0 && change == .Commit {
		s.volume_before_mute = v
	}
	if change == .Scroll {
		// Keep the latest value for shutdown, but write once after the gesture.
		settings_put(&s.data.settings_store, s.settings)
		s.volume_save_at = s.ui.time + 0.3
	} else {
		s.volume_save_at = 0
		settings_queue(&s.data, s.settings)
	}
}

// playback_position is the current track's position in seconds, as the
// player bar shows it: a drag or a pending seek shows its target at once.
playback_position :: proc(s: ^State) -> f64 {
	if s.playback.dragging {
		return s.playback.drag_seconds
	}
	if remote_on(s) {
		return remote_position(s)
	}
	return playback.position(&s.playback.engine)
}

// playback_duration is the current track's length in seconds: the file's
// once the player knows it, else what TIDAL said.
playback_duration :: proc(s: ^State) -> f64 {
	pb := &s.playback
	if remote_on(s) && s.remote.duration > 0 {
		return s.remote.duration
	}
	if d := playback.file_duration(&pb.engine); d > 0 {
		return d
	}
	if item := playback_item(s); item != nil {
		return FAKE_TONE_SECONDS if pb.fake else f64(item.seconds)
	}
	return 0
}

playback_item :: proc(s: ^State) -> ^Queue_Item {
	pb := &s.playback
	if remote_on(s) {
		return remote_item(s)
	}
	if pb.index < 0 || pb.index >= len(pb.items) {
		return nil
	}
	return &pb.items[pb.index]
}

playback_playing :: proc(s: ^State) -> bool {
	if remote_on(s) {
		return s.remote.state == .Playing
	}
	return playback.playing(&s.playback.engine)
}

// playback_media runs the media commands among events.
playback_media :: proc(s: ^State, events: []platform.Event) {
	for e in events {
		if e.kind != .Media {
			continue
		}
		switch e.media {
		case .None:
		case .Play:
			playback_set_paused(s, false)
		case .Pause:
			playback_set_paused(s, true)
		case .Toggle:
			playback_toggle(s)
		case .Next:
			playback_next(s)
		case .Previous:
			playback_previous(s)
		case .Seek:
			playback_seek(s, f64(e.dx))
		}
	}
}

// playback_observe takes in the player's status: it keeps the device
// change on disk, and the engine settles seeks and moves the queue on.
playback_observe :: proc(s: ^State, status: audio.Status) {
	pb := &s.playback
	if status.device.rate > 0 {
		pb.output_seen = status.device
	}
	// Keep what bit-perfect output changed on the device on disk while it
	// lasts, so a start after a crash can put it back.
	if status.change != s.settings.device {
		s.settings.device = status.change
		settings_queue(&s.data, settings_to_save(s))
	}
	if !remote_on(s) {
		playback.observe(engine(s), status)
	}
	artwork_follow(s)
}

// playback_update runs once a frame after data_update: news from another
// device, media commands, the player's status, the queue moving on, and Now
// Playing.
playback_update :: proc(s: ^State, events: []platform.Event) {
	pb := &s.playback
	if pb.player == nil {
		return
	}
	remote_update(s)
	playback_media(s, events)
	playback_observe(s, audio.status(pb.player))

	// Keep the queue in step with its list while pages arrive, whether or
	// not the list is still open. A page that came back short moves the
	// rows after it up, and the queue's tracks with them.
	d := &s.data
	if v := queue_list(d); !remote_on(s) && !pb.fake && pb.index >= 0 && v != nil && (pb.loaded != v.loaded_rows || pb.moved != v.moved) {
		e := engine(s)
		played := playback.order_played(e)
		queue_follow(s, v)
		playback.queue_moved(e, played)
	}
	caught_up := pb.index < 0 || pb.loaded == d.queued.loaded_rows
	if remote_on(s) {
		caught_up = !s.remote.following
	}
	if q := &d.queued; q.source != .None && (q.gen != d.queue_view || !view_loading(q) && q.in_flight == 0 && caught_up) {
		queued_drop(d)
	}
	artwork_follow(s)
	s.library.playing = playing_row(s)
	update_now_playing(s)
	queue_save(s)
}

// list_key names the open list: its kind and TIDAL id, or the search's
// query. A list opened again gets the same key, a different one another.
list_key :: proc(s: ^State) -> u64 {
	if s.data.fake {
		sr := &s.search
		return fake_list_key(sr.fake_source, s.library.playlist, small_str(&sr.fake_title))
	}
	v := &s.data.view
	if v.source == .None {
		return 0
	}
	return source_list_key(v.source, small_str(&v.id))
}

// source_list_key is list_key for a TIDAL list. Queue files keep it, so it
// mustn't change.
source_list_key :: proc(source: Source, id: string) -> u64 {
	h := fnv(FNV_BASIS, u8(source))
	for b in transmute([]u8)id {
		h = fnv(h, b)
	}
	return h
}

// fake_list_key is list_key for the fake data: the playlist while no fake
// list is browsed, the browsed list's title otherwise.
fake_list_key :: proc(source: Source, playlist: int, title: string) -> u64 {
	h := fnv(FNV_BASIS, u8(source))
	if source != .None {
		for b in transmute([]u8)title {
			h = fnv(h, b)
		}
		return h
	}
	return fnv(fnv(h, u8(playlist)), u8(playlist >> 8))
}

FNV_BASIS :: 14695981039346656037

@(private = "file")
fnv :: proc(h: u64, b: u8) -> u64 {
	return (h ~ u64(b)) * 1099511628211
}

// sidebar_queued says whether the play queue came from sidebar entry i.
sidebar_queued :: proc(s: ^State, i: int) -> bool {
	pb := &s.playback
	if pb.index < 0 || pb.index >= len(pb.entries) {
		return false
	}
	key: u64
	switch {
	case s.data.fake:
		key = fake_list_key(.None, i, "")
	case i == 0:
		key = source_list_key(.Liked, "")
	case i - 1 < len(s.data.sidebar.items):
		key = source_list_key(.Playlist, s.data.sidebar.items[i - 1].id)
	case:
		return false
	}
	return pb.list_key == key
}

// playing_row is the row of the open list that plays, or -1. Only the list
// the queue came from has one, so the same track in another list isn't
// lit. It's the queue's index while that row holds the track. After the
// list was opened again its rows may differ, so it's the first row with
// the track's id, looked for once each time the rows change.
playing_row :: proc(s: ^State) -> int {
	pb := &s.playback
	if pb.index < 0 || pb.index >= len(pb.entries) || pb.list_key != list_key(s) {
		return -1
	}
	if pb.fake {
		return fake_playing_row(s)
	}
	track := pb.entries[pb.index].id
	if row := view_row(s, pb.index); row != nil && row.id == track {
		return pb.index
	}
	v := &s.data.view
	if pb.found_track != track || pb.found_gen != v.gen || pb.found_loaded != v.loaded_rows || pb.found_count != v.count {
		pb.found_track, pb.found_gen, pb.found_loaded, pb.found_count = track, v.gen, v.loaded_rows, v.count
		pb.found_row = -1
		for i in 0 ..< min(v.count, len(v.loaded)) {
			if v.loaded[i] && v.rows[i].id == track {
				pb.found_row = i
				break
			}
		}
	}
	return pb.found_row
}

// fake_playing_row is playing_row for the fake data, whose tracks go by row.
@(private = "file")
fake_playing_row :: proc(s: ^State) -> int {
	pb := &s.playback
	row := pb.items[pb.index].row
	n := view_count(s)
	if pb.index < n && fake_row_index(s, pb.index) == row {
		return pb.index
	}
	if gen := s.library.list_gen; pb.found_track != i64(row) || pb.found_gen != gen || pb.found_count != n {
		pb.found_track, pb.found_gen, pb.found_count = i64(row), gen, n
		pb.found_row = -1
		for i in 0 ..< n {
			if fake_row_index(s, i) == row {
				pb.found_row = i
				break
			}
		}
	}
	return pb.found_row
}

// update_now_playing tells the system what plays when the track, its
// state, its length, a finished seek or the artwork changed. The system
// moves the elapsed time along by itself from the rate.
@(private = "file")
update_now_playing :: proc(s: ^State) {
	pb := &s.playback
	if pb.set_now_playing == nil {
		return
	}
	item := playback_item(s)
	state := platform.Now_Playing_State.Stopped
	if item != nil {
		state = .Playing if playback_playing(s) else .Paused
	}
	duration := playback_duration(s)
	art := pb.art.pixels if pb.art.serial == pb.cur.serial else nil
	has_art := pb.art.serial == pb.cur.serial && (len(art) > 0 || pb.art.sent)
	// A seek sends the target when asked for and the real position once
	// the audio is there.
	key: u64 = 14695981039346656037
	for v in ([]u64{pb.cur.serial, u64(state), u64(pb.seek_id), u64(pb.status.seek_id), u64(duration * 10), u64(has_art), s.remote.jumps}) {
		key = (key ~ v) * 1099511628211
	}
	if item == nil {
		key = 0
	}
	if key == pb.np_key {
		return
	}
	pb.np_key = key
	if item == nil {
		none: platform.Now_Playing
		pb.set_now_playing(&none)
		return
	}
	np := platform.Now_Playing {
		title       = strings.clone_to_cstring(item.title, context.temp_allocator),
		artist      = strings.clone_to_cstring(item.artist, context.temp_allocator),
		album       = strings.clone_to_cstring(item.album, context.temp_allocator),
		duration    = duration,
		elapsed     = playback_position(s),
		state       = state,
		artwork_key = pb.art.serial if has_art else 0,
	}
	if len(art) > 0 {
		np.artwork = raw_data(art)
		np.artwork_width = u32(pb.art.w)
		np.artwork_height = u32(pb.art.h)
	}
	pb.set_now_playing(&np)
	if len(art) > 0 {
		cover.free_pixels(pb.art.pixels)
		pb.art.pixels = nil
		pb.art.sent = true
	}
}

// queue_save writes the queue's file when its rows change, and its
// position file when only its place does: its current track, pause, a
// finished seek or the end. The running position isn't one of those;
// playback_shutdown writes the last one. A write still queued is dropped
// for the newer one. A queue that stopped is deleted, so it doesn't come
// back.
@(private = "file")
queue_save :: proc(s: ^State) {
	pb := &s.playback
	// What another device plays is written once, by playback_shutdown.
	if pb.fake || remote_on(s) {
		return
	}
	d := &s.data
	if pb.index < 0 {
		if pb.save_key != 0 {
			pb.save_key, pb.place_key = 0, 0
			disk_drop_queued(d, {.Write_Queue, .Write_Queue_Position})
			disk_push(d, {op = .Delete_Queue})
		}
		return
	}
	ended := pb.status.state == .Ended && pb.status.serial == pb.cur.serial
	count, loaded := u64(len(pb.entries)), u64(pb.loaded)
	if v := queue_list(d); v != nil && view_filling(v) {
		count, loaded = 0, floor_pow2(loaded)
	}
	rows := fnv_u64({u64(pb.queue_gen), count, loaded})
	place := fnv_u64({u64(pb.index), u64(pb.cur.track), u64(pb.paused), u64(pb.status.seek_id), u64(ended)})
	if rows != pb.save_key {
		pb.save_key, pb.place_key = rows, place
		disk_drop_queued(d, {.Write_Queue, .Write_Queue_Position})
		disk_push(d, {op = .Write_Queue, blob = queue_file(pb, runtime.heap_allocator())})
	} else if place != pb.place_key {
		pb.place_key = place
		disk_drop_queued(d, {.Write_Queue_Position})
		h := queue_head(pb)
		p := Queue_Position{magic = QUEUE_POSITION_MAGIC, key = h.key, index = h.index, sample = h.sample, rate = h.rate}
		disk_push(d, {op = .Write_Queue_Position, blob = slice.clone(mem.ptr_to_bytes(&p), runtime.heap_allocator())})
	}
}

@(private = "file")
fnv_u64 :: proc(values: []u64) -> u64 {
	key: u64 = 14695981039346656037
	for v in values {
		key = (key ~ v) * 1099511628211
	}
	return key
}

@(private = "file")
floor_pow2 :: proc(n: u64) -> u64 {
	return 0 if n == 0 else 1 << (63 - intrinsics.count_leading_zeros(n))
}

// queue_file is the queue as its file, at the current position, with a new
// key so no older position file goes with it.
@(private = "file")
queue_file :: proc(pb: ^Playback, allocator: runtime.Allocator) -> []u8 {
	pb.file_key = rand.uint64() | 1
	head := queue_head(pb)
	rows := make([]Row, len(pb.items), context.temp_allocator)
	for &it, i in pb.items {
		e := pb.entries[i]
		rows[i] = {
			title    = it.title,
			artist   = it.artist,
			album    = it.album,
			cover    = it.cover,
			seconds  = it.seconds,
			id       = e.id,
			album_id = it.album_id,
			artists  = it.artists,
			track    = e.track_num,
		}
	}
	return queue_encode(head, rows, allocator)
}

// queue_head is the queue's file header, at the current position.
@(private = "file")
queue_head :: proc(pb: ^Playback) -> Queue_Header {
	st := &pb.status
	head := Queue_Header {
		index    = i64(pb.index),
		sample   = pb.cur.at,
		rate     = i64(pb.cur.rate),
		list_key = pb.list_key,
		key      = pb.file_key,
	}
	if st.serial != 0 && st.serial == pb.cur.serial {
		head.sample = st.sample
		if st.rate > 0 {
			head.rate = i64(st.rate)
		}
		if st.state == .Ended {
			head.sample = 0
		}
	}
	if pb.seek_id != 0 && pb.seek_serial == pb.cur.serial {
		head.sample = pb.seek_sample
	}
	return head
}

// playback_restore takes the queue's file read at sign-in: the queue comes
// back with its track paused where it was, its stream resolving so play
// starts at once.
playback_restore :: proc(s: ^State, file: Queue_File_Result) {
	pb := &s.playback
	if pb.index >= 0 || remote_on(s) || s.data.fake || pb.player == nil || len(file.rows) == 0 {
		return
	}
	head := file.header
	a := queue_reset(pb, len(file.rows))
	for &row, i in file.rows {
		queue_fill(pb, i, &row, a)
	}
	pb.fake = false
	pb.list_key = head.list_key
	// A gen no view is given, so playback_update never takes the queue
	// for a snapshot of the open list.
	s.data.queue_view = view_gen(&s.data)
	pb.loaded = len(file.rows)
	pb.queue_gen += 1
	i := int(head.index)
	at := head.sample
	if i < 0 || i >= len(pb.entries) || pb.entries[i].id == 0 {
		i = audio.queue_next(pb.entries, pb.order, clamp(i, 0, len(pb.entries)) - 1)
		at = 0
	}
	if i < 0 {
		queue_reset(pb, 0)
		return
	}
	e := engine(s)
	playback.reorder(e, {i})
	playback.start(e, i, max(at, 0), paused = true)
	pb.cur.rate = int(head.rate)
	log.infof("app: resumed the queue at item %d of %d, %.1f s in", i, len(pb.entries), playback_position(s))
}
