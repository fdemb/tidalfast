package tidal_tests

import "core:fmt"
import "core:strings"
import "core:testing"
import "core:time"

import "../src/audio"
import "../src/playback"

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
