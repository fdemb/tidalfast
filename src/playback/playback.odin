package playback

// The play queue's engine, shared by the app and the server: which entry
// is current and which is next, handing their streams to src/audio,
// gapless handover, skipping tracks that fail, moving on at the end,
// seeking and re-resolving expired stream URLs.
//
// The host owns the queue. It sets entries and order, keeps whatever else
// it shows for each item (titles, covers) beside them, and resolves
// streams: the engine calls hooks.want for a track it needs, and the host
// answers with stream_resolved or stream_failed when its worker is done.
// Each track gets a serial, so an answer for a track no longer wanted is
// dropped. The player's status says which serial is audible, and observe
// moves the queue on when that's the next track's.
//
// With fake set, tracks are sine tones, 30 s each, and nothing resolves.

import "base:runtime"
import "core:fmt"
import "core:log"
import "core:math"
import "core:math/rand"
import "core:slice"
import "core:strings"
import "core:unicode/utf8"

import "../audio"
import "../tidal"

FAKE_TONE_SECONDS :: 30

// Positions stop here, far past any track, so that one in samples fits an
// i64 at any rate, multiplied by another rate too.
MAX_POSITION :: 7 * 24 * 60 * 60 // seconds
MAX_RATE :: 768000

// Track is a queue entry the player knows or is about to.
Track :: struct {
	serial:    u64, // 0 for none
	queue:     u32, // the queue it's from, see Engine.queue_gen
	item:      int,
	track:     i64, // its TIDAL track id, or the fake id
	resolved:  bool, // url and gain are set
	url:       string, // heap; for DASH the initialization segment
	segments:  []audio.Segment, // DASH; heap, urls too
	timescale: i64, // DASH: units of the segments' starts per second
	dash_end:  i64, // DASH: where the last segment ends, in those units
	gain:      f32,
	rate:      int,
	at:        i64, // where to start, in samples, once resolved
	retried:   bool, // re-resolved once after the stream URL stopped working
}

Hooks :: struct {
	user:  rawptr,
	// want asks the host for t's stream, unless the engine is fake, and
	// for anything else it shows with it, such as the cover.
	want:  proc(user: rawptr, e: ^Engine, t: ^Track),
	// title names queue item i in messages.
	title: proc(user: rawptr, e: ^Engine, i: int) -> string,
}

Engine :: struct {
	player:       ^audio.Player,
	hooks:        Hooks,
	entries:      []audio.Queue_Entry, // the host's
	order:        []int, // the entries in play order, the host's, see reorder
	fake:         bool,
	shuffle:      bool,
	repeat:       audio.Repeat,
	queue_gen:    u32, // the host raises it each time a new queue replaces the old one

	index:        int, // current item, -1 for none
	serial:       u64, // the last one given out
	cur:          Track,
	next:         Track,
	// The next track whose stream failed to resolve, by queue, item and
	// track id. It isn't asked for again until it's current or the queue
	// changes; serial is 0 for none.
	next_failed:  Track,
	// The next track drop_next took back last. The player may have decoded
	// its start by then and go on to it all the same, see observe.
	dropped:      u64,
	paused:       bool,
	status:       audio.Status,
	seek_id:      u32, // waiting for this seek to show up in status
	seek_serial:  u64, // the source it's for; it's dropped once that isn't current
	seek_sample:  i64,
	seek_seconds: f64,
	message:      Small, // why the last track didn't play
	error_seen:   u64,
}

// Small is a short string kept by value, cut at a whole character.
Small :: struct {
	len: u8,
	buf: [119]u8,
}

small :: proc(s: string) -> (out: Small) {
	n := min(len(s), len(out.buf))
	for n > 0 && n < len(s) && !utf8.rune_start(s[n]) {
		n -= 1
	}
	copy(out.buf[:], s[:n])
	out.len = u8(n)
	return
}

small_str :: proc(s: ^Small) -> string {
	return string(s.buf[:s.len])
}

// reset forgets the tracks and the place in the queue, as at start. The
// player, hooks, fake, settings, serials and queue_gen stay.
reset :: proc(e: ^Engine) {
	if e.player != nil {
		audio.stop(e.player)
	}
	track_clear(&e.cur)
	track_clear(&e.next)
	e^ = {
		player    = e.player,
		hooks     = e.hooks,
		fake      = e.fake,
		shuffle   = e.shuffle,
		repeat    = e.repeat,
		serial    = e.serial,
		queue_gen = e.queue_gen,
		index     = -1,
	}
}

// release frees the tracks' URLs at shutdown. The player is the host's to
// destroy.
release :: proc(e: ^Engine) {
	track_clear(&e.cur)
	track_clear(&e.next)
}

track_clear :: proc(t: ^Track) {
	track_forget_url(t)
	t^ = {}
}

// track_forget_url frees the track's URLs.
track_forget_url :: proc(t: ^Track) {
	heap := runtime.heap_allocator()
	delete(t.url, heap)
	for seg in t.segments {
		delete(seg.url, heap)
	}
	delete(t.segments, heap)
	t.url, t.segments = "", nil
}

@(private = "file")
source_of :: proc(e: ^Engine, t: ^Track) -> audio.Source {
	if e.fake {
		hz := 220 * math.pow(2, f32(t.item % 24) / 12)
		return {kind = .Tone, serial = t.serial, gain = 1, seconds = FAKE_TONE_SECONDS, tone_hz = hz}
	}
	src := audio.Source {
		kind    = .Flac,
		serial  = t.serial,
		url     = t.url,
		gain    = t.gain,
		seconds = f64(e.entries[t.item].seconds),
	}
	if len(t.segments) > 0 {
		src.kind = .Dash
		src.segments = t.segments
		src.timescale = t.timescale
		src.dash_end = t.dash_end
	}
	return src
}

// reorder puts the queue in list order, or with shuffle on, the items in
// head and then the rest shuffled.
reorder :: proc(e: ^Engine, head: []int) {
	audio.queue_order(e.order, head if e.shuffle else nil, e.shuffle)
}

// clean_position is seconds as a position the engine can take: from 0 to
// MAX_POSITION, and 0 for NaN.
clean_position :: proc(seconds: f64) -> f64 {
	return min(seconds, MAX_POSITION) if seconds > 0 else 0
}

// start makes queue item i the current track, from sample at, and plays
// it unless paused is set.
start :: proc(e: ^Engine, i: int, at: i64 = 0, paused := false) {
	if i < 0 || i >= len(e.entries) || e.entries[i].id == 0 {
		return
	}
	from := clamp(at, 0, MAX_POSITION * MAX_RATE)
	e.index = i
	e.paused = paused
	e.seek_id = 0
	e.dropped = 0
	e.message = {}
	if next_failed(e, i) {
		e.next_failed = {}
	}
	// The preloaded next track: the player keeps its bytes.
	if e.next.serial != 0 && e.next.queue == e.queue_gen && e.next.item == i && e.next.track == e.entries[i].id {
		track_clear(&e.cur)
		e.cur = e.next
		e.next = {}
		e.cur.at = from
		if e.cur.resolved {
			audio.play(e.player, source_of(e, &e.cur), from, paused)
		} else {
			audio.play(e.player, {serial = e.cur.serial}, from, paused)
		}
		return
	}
	track_clear(&e.cur)
	track_clear(&e.next)
	e.serial += 1
	e.cur = {serial = e.serial, queue = e.queue_gen, item = i, track = e.entries[i].id, at = from}
	// Silence until the stream resolves, rather than more of the old track.
	if !e.fake {
		audio.play(e.player, {serial = e.cur.serial}, from, paused)
	}
	resolve(e, &e.cur)
}

// resolve asks for t's stream, or makes it a tone when fake.
@(private = "file")
resolve :: proc(e: ^Engine, t: ^Track) {
	if e.fake {
		t.resolved = true
		t.rate = 44100
		if t == &e.cur {
			audio.play(e.player, source_of(e, t), t.at, e.paused)
		} else {
			audio.set_next(e.player, source_of(e, t))
		}
	}
	if e.hooks.want != nil {
		e.hooks.want(e.hooks.user, e, t)
	}
}

@(private = "file")
title :: proc(e: ^Engine, i: int) -> string {
	if e.hooks.title == nil {
		return fmt.tprintf("track %d", i + 1)
	}
	return e.hooks.title(e.hooks.user, e, i)
}

// track_of is the current or next track with serial, or nil for a track
// no longer wanted.
track_of :: proc(e: ^Engine, serial: u64) -> ^Track {
	switch serial {
	case 0:
		return nil
	case e.cur.serial:
		return &e.cur
	case e.next.serial:
		return &e.next
	}
	return nil
}

// stream_resolved takes the stream the host resolved for serial.
stream_resolved :: proc(e: ^Engine, serial: u64, info: ^tidal.Stream_Info) {
	t := track_of(e, serial)
	if t == nil {
		return
	}
	mode := audio.queue_gain_mode(e.entries, e.order, t.item)
	rg := audio.Replay_Gain{info.track_gain, info.track_peak, info.album_gain, info.album_peak}
	heap := runtime.heap_allocator()
	track_forget_url(t)
	t.url = strings.clone(info.url, heap)
	if info.dash {
		t.segments = make([]audio.Segment, len(info.segments), heap)
		for seg, i in info.segments {
			t.segments[i] = {strings.clone(seg.url, heap), seg.start}
		}
		last := info.segments[len(info.segments) - 1]
		t.timescale = i64(info.timescale)
		t.dash_end = last.start + last.length
	}
	t.gain = audio.replay_gain_linear(rg, mode)
	// A restored position is in the rate it was saved at.
	if t.rate > 0 && info.sample_rate > 0 && t.rate != info.sample_rate {
		t.at = t.at * i64(info.sample_rate) / i64(t.rate)
	}
	t.rate = info.sample_rate
	t.resolved = true
	log.infof("playback: track %d resolved: %s %s%s, %d-bit %d Hz, %s gain %.2f dB -> x%.3f", info.track_id, tidal.quality_name(info.quality), tidal.codec_name(info.codec), fmt.tprintf(" in DASH, %d segments", len(info.segments)) if info.dash else "", info.bit_depth, info.sample_rate, mode, 20 * math.log10(f64(t.gain)), t.gain)
	if t == &e.cur {
		audio.play(e.player, source_of(e, t), t.at, e.paused)
	} else {
		audio.set_next(e.player, source_of(e, t))
	}
}

// stream_failed takes a stream that didn't resolve for serial: kind and
// the text to show, and for Lossy_Stream the manifest's codec.
stream_failed :: proc(e: ^Engine, serial: u64, kind: tidal.Error_Kind, detail: string, codec := "") {
	t := track_of(e, serial)
	if t == nil {
		return
	}
	if t == &e.next {
		// Try it again when it's current, and say so then. Until then the
		// player's want_next stays up, and it isn't asked for again.
		e.next_failed = {serial = e.next.serial, queue = e.next.queue, item = e.next.item, track = e.next.track}
		track_clear(&e.next)
		return
	}
	if kind == .Lossy_Stream {
		// Every track comes like this for this login, so skipping on would
		// only fail through the queue.
		e.message = small(lossy_message(codec))
		stop_current(e)
		return
	}
	e.message = small(fmt.tprintf("Couldn't play %s: %s", title(e, t.item), detail))
	skip_failed(e)
}

// lossy_message is the line shown when TIDAL sent a lossy stream in place
// of FLAC.
lossy_message :: proc(codec: string) -> string {
	if codec == "" || strings.has_prefix(codec, "MP4A") || strings.has_prefix(codec, "AAC") {
		return "TIDAL sent AAC for this login. Log in with TIDAL again for lossless."
	}
	return fmt.tprintf("TIDAL sent %s for this login, which TIDALfast doesn't play. Log in with TIDAL again for lossless.", codec)
}

// skip_failed moves past a track that can't play.
@(private = "file")
skip_failed :: proc(e: ^Engine) {
	// Not round again on repeat: a queue where nothing plays would go on
	// asking for streams.
	n := audio.queue_next(e.entries, e.order, e.index)
	if n < 0 {
		stop_current(e)
		return
	}
	msg := e.message
	start(e, n, paused = e.paused)
	e.message = msg
}

// stop_current drops the current track after a failure that ends playback.
// The player was playing its placeholder's silence, so it stops too.
@(private = "file")
stop_current :: proc(e: ^Engine) {
	track_clear(&e.cur)
	e.paused = true
	audio.stop(e.player)
}

next :: proc(e: ^Engine) {
	if n := audio.queue_after(e.entries, e.order, e.index, e.repeat, user = true); n >= 0 {
		start(e, n)
	}
}

previous :: proc(e: ^Engine) {
	if e.index < 0 {
		return
	}
	i := audio.queue_previous_action(e.entries, e.order, e.index, position(e))
	if i == e.index {
		seek(e, 0)
	} else {
		start(e, i)
	}
}

// drop_next forgets the preloaded next track after what comes next has
// changed. The player then asks for the next one again.
drop_next :: proc(e: ^Engine) {
	if e.next.serial == 0 || e.status.serial == e.next.serial {
		return
	}
	e.dropped = e.next.serial
	track_clear(&e.next)
	audio.set_next(e.player, {})
}

// set_paused pauses or plays the current track. Playing at the end of the
// queue starts it again from the top, and playing a track that failed and
// stopped the queue tries it again.
set_paused :: proc(e: ^Engine, paused: bool) {
	if !paused && ended(e) {
		if first := audio.queue_next(e.entries, e.order, -1); first >= 0 {
			start(e, first)
		}
		return
	}
	if e.index < 0 {
		return
	}
	if !paused && e.cur.serial == 0 {
		start(e, e.index)
		return
	}
	e.paused = paused
	audio.set_paused(e.player, paused)
}

seek :: proc(e: ^Engine, seconds: f64) {
	if e.cur.serial == 0 {
		return
	}
	at := clean_position(seconds)
	rate := e.cur.rate if e.cur.rate > 0 else 44100
	if e.status.serial == e.cur.serial && e.status.rate > 0 {
		rate = e.status.rate
	}
	sample := i64(at * f64(rate))
	if !e.cur.resolved {
		// stream_resolved converts it from this rate to the stream's.
		e.cur.at, e.cur.rate = sample, rate
		// The silent placeholder holds the position status reports.
		if !e.fake {
			audio.play(e.player, {serial = e.cur.serial}, sample, e.paused)
		}
		return
	}
	if ended(e) {
		audio.play(e.player, source_of(e, &e.cur), sample, e.paused)
		return
	}
	e.seek_id = audio.seek(e.player, e.cur.serial, sample)
	e.seek_serial = e.cur.serial
	e.seek_sample = sample
	e.seek_seconds = at
}

// position is the current track's position in seconds: a pending seek
// shows its target at once.
position :: proc(e: ^Engine) -> f64 {
	switch {
	case e.seek_id != 0 && e.seek_serial == e.cur.serial:
		return e.seek_seconds
	case e.status.serial == e.cur.serial && (e.status.rate > 0 || e.cur.rate > 0):
		// The player learns the rate from the file a moment after the first
		// samples are in; until then TIDAL's is as good.
		return f64(e.status.sample) / f64(e.status.rate if e.status.rate > 0 else e.cur.rate)
	case e.cur.rate > 0:
		return f64(e.cur.at) / f64(e.cur.rate)
	}
	return 0
}

// duration is the current track's length in seconds: the file's once the
// player knows it, else what TIDAL said.
duration :: proc(e: ^Engine) -> f64 {
	if d := file_duration(e); d > 0 {
		return d
	}
	if e.index >= 0 && e.index < len(e.entries) {
		return FAKE_TONE_SECONDS if e.fake else f64(e.entries[e.index].seconds)
	}
	return 0
}

// file_duration is the current track's length in seconds as the player
// read it from the file, or 0 before it has.
file_duration :: proc(e: ^Engine) -> f64 {
	if e.status.serial == e.cur.serial && e.status.rate > 0 && e.status.total > 0 {
		return f64(e.status.total) / f64(e.status.rate)
	}
	return 0
}

// ended says whether the current track played to its end and nothing
// followed it.
ended :: proc(e: ^Engine) -> bool {
	return e.status.state == .Ended && e.status.serial == e.cur.serial
}

playing :: proc(e: ^Engine) -> bool {
	return e.index >= 0 && !e.paused && !ended(e)
}

// observe takes in the player's status: it settles seeks, moves the queue
// on, asks for the next track, and gets a new stream URL when one expires.
observe :: proc(e: ^Engine, status: audio.Status) {
	e.status = status
	st := &e.status
	if e.seek_id != 0 && (e.seek_serial != e.cur.serial || (st.serial == e.cur.serial && st.seek_id >= e.seek_id)) {
		e.seek_id = 0
	}

	// The player went on to the preloaded track.
	if e.next.serial != 0 && st.serial == e.next.serial {
		track_clear(&e.cur)
		e.cur = e.next
		e.next = {}
		e.index = e.cur.item
		e.seek_id = 0
	}
	// It went on to a track dropped too late to stop it. What should follow
	// the current one plays in its place.
	if e.dropped != 0 && st.serial == e.dropped {
		if n := audio.queue_after(e.entries, e.order, e.index, e.repeat, user = false); n >= 0 {
			start(e, n, paused = e.paused)
		} else {
			start_over(e)
		}
	}
	// It wants the track after the current one.
	if st.want_next && e.next.serial == 0 && st.serial == e.cur.serial {
		if n := audio.queue_after(e.entries, e.order, e.index, e.repeat, user = false); n >= 0 && !next_failed(e, n) {
			e.serial += 1
			e.next = {serial = e.serial, queue = e.queue_gen, item = n, track = e.entries[n].id}
			resolve(e, &e.next)
		}
	}
	// The queue ran out, or the next track wasn't ready in time. One still
	// resolving becomes the current one, so the queue doesn't pass for ended
	// while the host waits for the network.
	if st.state == .Ended && st.serial == e.cur.serial && st.serial != 0 {
		if n := audio.queue_after(e.entries, e.order, e.index, e.repeat, user = false); n >= 0 && !e.next.resolved {
			start(e, n, paused = e.paused)
		}
	}
	if err := st.error; err.serial != 0 && err.serial == e.cur.serial && err.serial != e.error_seen {
		e.error_seen = err.serial
		expired := err.http_status >= 400 && err.http_status < 500
		if expired && !e.cur.retried {
			// Stream URLs expire. Get a new one and carry on from here.
			e.cur.retried = true
			e.cur.resolved = false
			e.cur.at = st.sample if st.serial == e.cur.serial else e.cur.at
			track_forget_url(&e.cur)
			e.serial += 1
			e.cur.serial = e.serial
			resolve(e, &e.cur)
		} else {
			e.message = small(fmt.tprintf("Couldn't play %s: %s", title(e, e.cur.item), audio.error_text(&err)))
		}
	}
}

Place :: struct {
	item:  int,
	track: i64,
}

// order_played is the queue's items in play order up to the current one,
// then the next if it's chosen, by track and item, in the temp allocator.
// Pass it to queue_moved after the host changes the entries. Without
// shuffle it's nil, since list order needs no help.
order_played :: proc(e: ^Engine) -> []Place {
	if !e.shuffle {
		return nil
	}
	out := make([dynamic]Place, context.temp_allocator)
	for i in e.order {
		append(&out, Place{i, e.entries[i].id})
		if i == e.index {
			break
		}
	}
	if e.next.serial != 0 {
		append(&out, Place{e.next.item, e.next.track})
	}
	return out[:]
}

// queue_moved finds the current, next and failed tracks again after the
// host changed the entries under them, such as a page that came back
// short and moved the rows after it up, and orders the queue again with
// played, from order_played before the change, kept in front.
queue_moved :: proc(e: ^Engine, played: []Place) {
	e.index = queue_find(e, e.cur.track, e.index)
	e.cur.item = e.index
	if e.next.serial != 0 {
		e.next.item = queue_find(e, e.next.track, e.next.item)
	}
	if e.next_failed.serial != 0 {
		e.next_failed.item = queue_find(e, e.next_failed.track, e.next_failed.item)
	}
	head := make([]int, len(played), context.temp_allocator)
	for p, i in played {
		head[i] = queue_find(e, p.track, p.item)
	}
	reorder(e, head)
}

// start_over goes back to the first track in the order, paused. False if
// there's none that can play.
@(private = "file")
start_over :: proc(e: ^Engine) -> bool {
	first := audio.queue_next(e.entries, e.order, -1)
	start(e, first, paused = true)
	return first >= 0
}

// queue_edit replaces the queue with an edited copy of it: entries, and
// order, which it fills in. moved is where each old entry is in entries, -1
// for one taken out, and entries[first:][:added] are new. The host still
// holds the old entries and order until it returns.
//
// The current track plays on. If it's taken out, the one that would have
// followed it starts, paused if it was, or with none left after it, the
// first in the order, paused. It returns false if nothing left can play, for
// the host to reset the engine.
//
// The rest keep their play order. With shuffle on the new entries go right
// after the current one if play_next is set, and otherwise at random places
// after it and a preloaded next track.
queue_edit :: proc(e: ^Engine, entries: []audio.Queue_Entry, order, moved: []int, first, added: int, play_next: bool) -> bool {
	gone := moved[e.index] < 0
	follower := -1
	if gone {
		at, _ := slice.linear_search(e.order, e.index)
		for k in 1 ..< len(e.order) {
			p := at + k
			if p >= len(e.order) {
				if e.repeat == .Off {
					break
				}
				p -= len(e.order)
			}
			if i := e.order[p]; e.entries[i].id != 0 && moved[i] >= 0 {
				follower = moved[i]
				break
			}
		}
	}

	if e.shuffle {
		n, cut := 0, 0
		for i in e.order {
			if moved[i] >= 0 {
				order[n] = moved[i]
				n += 1
			}
			if i == e.index || (!play_next && e.next.serial != 0 && i == e.next.item) {
				cut = max(cut, n)
			}
		}
		rest := slice.clone(order[cut:n], context.temp_allocator)
		fresh := make([]int, added, context.temp_allocator)
		for &f, i in fresh {
			f = first + i
		}
		if !play_next {
			rand.shuffle(fresh)
		}
		for &o in order[cut:] {
			from := &fresh
			if len(fresh) == 0 || (!play_next && rand.int_max(len(fresh) + len(rest)) >= len(fresh)) {
				from = &rest
			}
			o = from[0]
			from^ = from[1:]
		}
	} else {
		for &o, i in order {
			o = i
		}
	}
	e.entries, e.order = entries, order

	if e.next.serial != 0 {
		if i := moved[e.next.item]; i >= 0 {
			e.next.item = i
		} else {
			drop_next(e)
		}
	}
	if e.next_failed.serial != 0 {
		if i := moved[e.next_failed.item]; i >= 0 {
			e.next_failed.item = i
		} else {
			e.next_failed = {}
		}
	}
	if gone {
		if follower < 0 {
			return start_over(e)
		}
		start(e, follower, paused = e.paused)
		return true
	}
	e.index = moved[e.index]
	e.cur.item = e.index
	if e.next.serial != 0 && e.next.item != audio.queue_after(e.entries, e.order, e.index, e.repeat, user = false) {
		drop_next(e)
	}
	return true
}

// next_failed says whether queue item i is the next track that failed to
// resolve in this queue.
@(private = "file")
next_failed :: proc(e: ^Engine, i: int) -> bool {
	f := &e.next_failed
	return f.serial != 0 && f.queue == e.queue_gen && f.item == i && i < len(e.entries) && f.track == e.entries[i].id
}

// queue_find is the queue entry holding track: at, if it does, or else the
// nearest one before it, where a gap closing in the list moved it.
queue_find :: proc(e: ^Engine, track: i64, at: int) -> int {
	if at >= 0 && at < len(e.entries) && e.entries[at].id == track {
		return at
	}
	for i := min(at, len(e.entries) - 1); i >= 0; i -= 1 {
		if e.entries[i].id == track {
			return i
		}
	}
	return at
}
