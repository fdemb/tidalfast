package tidal_tests

import "core:fmt"
import "core:math"
import "core:slice"
import "core:strings"
import "core:testing"
import "core:time"

import "../src/audio"
import "../src/playback"
import "../src/tidal"

// The engine on its own, as the server runs it: no app State, the queue
// and the hooks are the test's.

@(private = "file")
Host :: struct {
	titles: []string,
	wanted: [dynamic]playback.Track,
}

@(private = "file")
host_want :: proc(user: rawptr, e: ^playback.Engine, t: ^playback.Track) {
	h := (^Host)(user)
	append(&h.wanted, t^)
}

@(private = "file")
host_title :: proc(user: rawptr, e: ^playback.Engine, i: int) -> string {
	return (^Host)(user).titles[i]
}

@(private = "file")
no_wake :: proc "c" () {}

@(private = "file")
engine_new :: proc(h: ^Host, n: int, fake: bool) -> ^playback.Engine {
	e := new(playback.Engine)
	e.index = -1
	e.fake = fake
	e.hooks = {user = h, want = host_want, title = host_title}
	e.player = audio.create(no_wake, 0, null_output = true)
	e.entries = make([]audio.Queue_Entry, n)
	e.order = make([]int, n)
	titles := make([]string, n)
	for i in 0 ..< n {
		e.entries[i] = {id = i64(100 + i), seconds = playback.FAKE_TONE_SECONDS}
		titles[i] = fmt.aprintf("Track %d", i + 1)
	}
	h.titles = titles
	playback.reorder(e, nil)
	return e
}

@(private = "file")
engine_free :: proc(e: ^playback.Engine, h: ^Host) {
	audio.destroy(e.player)
	playback.release(e)
	delete(e.entries)
	delete(e.order)
	for s in h.titles {
		delete(s)
	}
	delete(h.titles)
	delete(h.wanted)
	free(e)
}

// observe_until feeds the engine the player's status until done says so,
// for at most 3 s.
@(private = "file")
observe_until :: proc(e: ^playback.Engine, done: proc(e: ^playback.Engine) -> bool) -> bool {
	start := time.tick_now()
	for time.tick_since(start) < 3 * time.Second {
		playback.observe(e, audio.status(e.player))
		if done(e) {
			return true
		}
		time.sleep(5 * time.Millisecond)
	}
	return false
}

// A fake queue plays through on its own: near the end of a track the
// engine asks for the next one, and moves on when the player does.
@(test)
engine_moves_on_gaplessly :: proc(t: ^testing.T) {
	h: Host
	e := engine_new(&h, 3, fake = true)
	defer engine_free(e, &h)

	playback.start(e, 0)
	testing.expect_value(t, e.index, 0)
	testing.expect(t, e.cur.resolved)
	testing.expect_value(t, len(h.wanted), 1)
	testing.expect(t, observe_until(e, proc(e: ^playback.Engine) -> bool {return e.status.serial == e.cur.serial && e.status.state == .Playing}))

	first := e.cur.serial
	playback.seek(e, playback.FAKE_TONE_SECONDS - 0.2)
	testing.expect(t, observe_until(e, proc(e: ^playback.Engine) -> bool {return e.index == 1}), "the queue moves on to the second track")
	testing.expect(t, e.cur.serial != first)
	testing.expect_value(t, e.cur.item, 1)
	testing.expect_value(t, len(h.wanted), 2)
	testing.expect_value(t, h.wanted[1].item, 1)
	testing.expect(t, playback.playing(e))
}

// A seek before the stream resolves lands on the same second once it does,
// whatever the stream's rate.
@(test)
engine_seeks_while_resolving :: proc(t: ^testing.T) {
	h: Host
	e := engine_new(&h, 2, fake = false)
	defer engine_free(e, &h)

	playback.start(e, 0)
	playback.seek(e, 30)
	testing.expect_value(t, playback.position(e), 30)
	info := tidal.Stream_Info{track_id = 100, url = "http://127.0.0.1:1/a.flac", sample_rate = 96000, bit_depth = 24}
	playback.stream_resolved(e, e.cur.serial, &info)
	testing.expect_value(t, e.cur.rate, 96000)
	testing.expect_value(t, e.cur.at, 30 * 96000)
}

// Positions that make no sense neither trap nor overflow.
@(test)
engine_takes_any_position :: proc(t: ^testing.T) {
	h: Host
	e := engine_new(&h, 1, fake = false)
	defer engine_free(e, &h)

	nan := math.nan_f64()
	inf := math.inf_f64(1)
	MOST :: playback.MAX_POSITION
	for c in ([][2]f64{{nan, 0}, {inf, MOST}, {-inf, 0}, {1e300, MOST}, {-1e300, 0}, {-1, 0}, {12.5, 12.5}}) {
		playback.start(e, 0)
		playback.seek(e, c[0])
		testing.expectf(t, playback.position(e) == c[1], "a seek to %v goes to %v, not %v", c[0], c[1], playback.position(e))
	}
	// A saved position goes in as samples, and comes out at another rate.
	playback.start(e, 0, max(i64))
	e.cur.rate = 44100
	info := tidal.Stream_Info{track_id = 100, url = "http://127.0.0.1:1/a.flac", sample_rate = 192000}
	playback.stream_resolved(e, e.cur.serial, &info)
	testing.expect(t, e.cur.at > 0, "the position didn't overflow")
	playback.start(e, 0, min(i64))
	testing.expect_value(t, e.cur.at, 0)
}

// A track that doesn't resolve is skipped with a message naming it. A
// lossy stream stops the queue, since every track would come the same.
// An answer for a track no longer wanted changes nothing.
@(test)
engine_skips_and_stops_on_failures :: proc(t: ^testing.T) {
	h: Host
	e := engine_new(&h, 3, fake = false)
	defer engine_free(e, &h)

	playback.start(e, 0)
	testing.expect_value(t, len(h.wanted), 1)
	testing.expect(t, !e.cur.resolved)
	first := h.wanted[0].serial

	playback.stream_failed(e, first, .Stream_Not_Available, "not available")
	testing.expect_value(t, e.index, 1)
	testing.expect(t, strings.has_prefix(playback.small_str(&e.message), "Couldn't play Track 1: not available"), playback.small_str(&e.message))
	testing.expect_value(t, len(h.wanted), 2)
	testing.expect_value(t, h.wanted[1].track, i64(101))

	// The first track's answer comes late: nothing happens.
	playback.stream_failed(e, first, .Http, "late")
	testing.expect_value(t, e.index, 1)
	testing.expect_value(t, len(h.wanted), 2)

	playback.stream_failed(e, h.wanted[1].serial, .Lossy_Stream, "", "MP4A")
	testing.expect_value(t, playback.small_str(&e.message), playback.lossy_message("MP4A"))
	testing.expect_value(t, e.cur.serial, u64(0))
	testing.expect(t, e.paused)
	testing.expect_value(t, len(h.wanted), 2)
}

// edit runs queue_edit as a host does: the entries at out go and the new
// ones, with ids from 900, go in at first. It frees the old arrays.
@(private = "file")
edit :: proc(e: ^playback.Engine, out: []int, first := 0, added := 0, play_next := false) -> bool {
	moved := make([]int, len(e.entries), context.temp_allocator)
	for i in out {
		moved[i] = -1
	}
	n := 0
	for &m in moved {
		if m >= 0 {
			if n == first {
				n += added
			}
			m = n
			n += 1
		}
	}
	n = len(e.entries) - len(out) + added
	entries, order := make([]audio.Queue_Entry, n), make([]int, n)
	for m, i in moved {
		if m >= 0 {
			entries[m] = e.entries[i]
		}
	}
	for i in 0 ..< added {
		entries[first + i] = {id = i64(900 + i), seconds = playback.FAKE_TONE_SECONDS}
	}
	old_entries, old_order := e.entries, e.order
	left := playback.queue_edit(e, entries, order, moved, first, added, play_next)
	delete(old_entries)
	delete(old_order)
	return left
}

// preload starts entry i and has the engine ask for the one after it.
@(private = "file")
preload :: proc(e: ^playback.Engine, i: int) {
	playback.start(e, i)
	playback.observe(e, {serial = e.cur.serial, state = .Playing, want_next = true})
}

// An edit around the current track and the preloaded next one keeps both,
// and one that changes what comes next drops the preloaded one.
@(test)
engine_edits_the_queue :: proc(t: ^testing.T) {
	h: Host
	e := engine_new(&h, 6, fake = false)
	defer engine_free(e, &h)

	preload(e, 2)
	cur, next := e.cur.serial, e.next.serial
	testing.expect(t, next != 0)
	// 100 101 [102] 103 104 105 -> 900 901 101 [102] 103 105
	testing.expect(t, edit(e, {0, 4}, first = 0, added = 2))
	testing.expect_value(t, e.index, 3)
	testing.expect_value(t, e.cur.item, 3)
	testing.expect_value(t, e.cur.serial, cur)
	testing.expect_value(t, e.next.serial, next)
	testing.expect_value(t, e.next.item, 4)
	testing.expect_value(t, len(h.wanted), 2)

	// Something else comes next now.
	testing.expect(t, edit(e, {}, first = 4, added = 1, play_next = true))
	testing.expect_value(t, e.next.serial, u64(0))
	playback.observe(e, {serial = cur, state = .Playing, want_next = true})
	testing.expect_value(t, e.next.track, i64(900))
	// Taking it out goes back to the one before it.
	testing.expect(t, edit(e, {4}))
	testing.expect_value(t, e.next.serial, u64(0))
	playback.observe(e, {serial = cur, state = .Playing, want_next = true})
	testing.expect_value(t, e.next.track, i64(103))
	next = e.next.serial

	// Without the current track the preloaded one takes over, still paused.
	playback.set_paused(e, true)
	testing.expect(t, edit(e, {e.index}))
	testing.expect_value(t, e.cur.serial, next)
	testing.expect_value(t, e.entries[e.index].id, i64(103))
	testing.expect_value(t, e.cur.item, e.index)
	testing.expect(t, e.paused)

	// The last track gone, with nothing after it: back to the first, paused.
	playback.start(e, len(e.entries) - 1)
	testing.expect(t, edit(e, {len(e.entries) - 1}))
	testing.expect_value(t, e.index, 0)
	testing.expect(t, e.paused)
	// On repeat the queue goes round instead, and plays on.
	e.repeat = .All
	playback.start(e, len(e.entries) - 1)
	testing.expect(t, edit(e, {len(e.entries) - 1}))
	testing.expect_value(t, e.index, 0)
	testing.expect(t, !e.paused)

	// On repeat one the current track is its own next, and stays so.
	e.repeat = .One
	preload(e, 1)
	next = e.next.serial
	testing.expect_value(t, e.next.item, 1)
	testing.expect(t, edit(e, {}, first = 0, added = 3))
	testing.expect_value(t, e.index, 4)
	testing.expect_value(t, e.next.item, 4)
	testing.expect_value(t, e.next.serial, next)

	all := make([]int, len(e.entries), context.temp_allocator)
	for &a, i in all {
		a = i
	}
	testing.expect(t, !edit(e, all), "nothing is left")
}

// With shuffle on, an edit keeps the play order of what stays. New entries
// go in after the current and the preloaded next track, or with play_next
// right after the current one in the order they came.
@(test)
engine_edits_a_shuffled_queue :: proc(t: ^testing.T) {
	h: Host
	e := engine_new(&h, 40, fake = false)
	defer engine_free(e, &h)
	e.shuffle = true
	playback.reorder(e, {7})
	preload(e, e.order[10])
	next := e.next.serial

	ids :: proc(e: ^playback.Engine) -> []i64 {
		out := make([]i64, len(e.order), context.temp_allocator)
		seen := make([]bool, len(e.order), context.temp_allocator)
		for i, p in e.order {
			assert(!seen[i])
			seen[i] = true
			out[p] = e.entries[i].id
		}
		return out
	}
	old :: proc(list: []i64) -> []i64 {
		out := make([dynamic]i64, context.temp_allocator)
		for id in list {
			if id < 900 {
				append(&out, id)
			}
		}
		return out[:]
	}
	before := ids(e)
	testing.expect(t, edit(e, {}, first = 5, added = 20))
	after := ids(e)
	testing.expect(t, slice.equal(old(after), before), "the rest keep their order")
	testing.expect(t, slice.equal(after[:12], before[:12]), "what played, the current and the next track stay in front")
	testing.expect_value(t, e.next.serial, next)
	testing.expect_value(t, e.entries[e.index].id, before[10])

	testing.expect(t, edit(e, {}, first = e.index + 1, added = 3, play_next = true))
	after = ids(e)
	testing.expect_value(t, after[10], before[10])
	testing.expect(t, slice.equal(after[11:14], []i64{900, 901, 902}), "play next goes right after the current one, in order")
	testing.expect_value(t, e.next.serial, u64(0))
}

// Near the end of a track the player has decoded the start of the next one
// already. If that one is dropped then, the player goes on to it, and the
// engine puts the right one in its place.
@(test)
engine_replaces_a_next_track_dropped_late :: proc(t: ^testing.T) {
	h: Host
	e := engine_new(&h, 3, fake = true)
	defer engine_free(e, &h)

	playback.start(e, 0)
	testing.expect(t, observe_until(e, proc(e: ^playback.Engine) -> bool {return e.status.serial == e.cur.serial && e.status.state == .Playing}))
	playback.seek(e, playback.FAKE_TONE_SECONDS - 1)
	testing.expect(t, observe_until(e, proc(e: ^playback.Engine) -> bool {
		return e.seek_id == 0 && e.next.serial != 0 && e.status.next_serial == 0 && e.status.sample > 29 * 44100
	}))
	time.sleep(100 * time.Millisecond)
	testing.expect_value(t, e.next.item, 1)
	e.repeat = .One
	playback.drop_next(e)
	first := e.cur.serial
	testing.expect(t, observe_until(e, proc(e: ^playback.Engine) -> bool {return e.cur.serial > 2 && e.status.serial == e.cur.serial && e.status.flowing}), "the queue goes on")
	testing.expect(t, e.cur.serial != first)
	testing.expect_value(t, e.index, 0)
}

// A next track still resolving when the current one ends becomes the
// current one. The queue hasn't ended, and its stream isn't asked for twice.
@(test)
engine_moves_on_to_a_track_still_resolving :: proc(t: ^testing.T) {
	h: Host
	e := engine_new(&h, 2, fake = false)
	defer engine_free(e, &h)
	preload(e, 0)
	next := e.next.serial
	playback.observe(e, {serial = e.cur.serial, state = .Ended})
	testing.expect_value(t, e.index, 1)
	testing.expect_value(t, e.cur.serial, next)
	testing.expect(t, playback.playing(e))
	testing.expect_value(t, len(h.wanted), 2)
}

// Playing again after a track that stopped the queue tries it again.
@(test)
engine_retries_the_track_that_stopped_it :: proc(t: ^testing.T) {
	h: Host
	e := engine_new(&h, 2, fake = false)
	defer engine_free(e, &h)
	playback.start(e, 0)
	playback.stream_failed(e, e.cur.serial, .Lossy_Stream, "", "MP4A")
	testing.expect(t, e.paused)
	playback.set_paused(e, false)
	testing.expect_value(t, len(h.wanted), 2)
	testing.expect_value(t, h.wanted[1].track, i64(100))
	testing.expect(t, playback.playing(e))
}

// A skip to a next track still resolving stops the old one's audio, as a
// skip to any other track does.
@(test)
engine_silences_the_old_track_on_a_skip :: proc(t: ^testing.T) {
	h: Host
	e := engine_new(&h, 2, fake = false)
	defer engine_free(e, &h)
	preload(e, 0)
	playback.next(e)
	testing.expect_value(t, e.index, 1)
	testing.expect(t, observe_until(e, proc(e: ^playback.Engine) -> bool {return e.status.serial == e.cur.serial}), "the player has left the old track")
}
