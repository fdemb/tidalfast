package tidal_tests

// The spring under what slides (ui.spring), and the switch and the search
// tabs that move on it.

import "core:mem"
import vmem "core:mem/virtual"
import "core:testing"

import app "../src/app"
import "../src/ui"

@(test)
spring_gets_there_without_passing_it :: proc(t: ^testing.T) {
	u := new(ui.State)
	defer free(u)
	for hz in ([]f32{30, 60, 120}) {
		u.dt = 1 / hz
		x, v: f32
		last := x
		frames := 0
		for u.animating = true; u.animating && frames < 200; frames += 1 {
			u.animating = false
			ui.spring(u, &x, &v, 1, 30)
			testing.expect(t, x >= last && x <= 1)
			last = x
		}
		testing.expect_value(t, x, 1)
		testing.expect_value(t, v, 0)
		testing.expectf(t, f32(frames) / hz < 0.5, "%d frames at %v Hz", frames, hz)
	}
	// The same place after the same time, whatever the refresh rate.
	at: [2]f32
	for steps, i in ([2]int{3, 12}) {
		u.dt = 0.1 / f32(steps)
		x, v: f32
		for _ in 0 ..< steps {
			ui.spring(u, &x, &v, 1, 30)
		}
		at[i] = x
	}
	testing.expect(t, abs(at[0] - at[1]) < 1e-4)
}

// Turned around on the way, it carries on a little before it comes back,
// rather than stopping dead.
@(test)
spring_keeps_its_speed_when_turned_around :: proc(t: ^testing.T) {
	u := new(ui.State)
	defer free(u)
	u.dt = 1.0 / 120
	x, v: f32
	for _ in 0 ..< 4 {
		ui.spring(u, &x, &v, 1, 30)
	}
	before := x
	ui.spring(u, &x, &v, 0, 30)
	testing.expect(t, v > 0 && x > before)

	u.reduce_motion, u.animating = true, false
	ui.spring(u, &x, &v, 1, 30)
	testing.expect(t, x == 1 && v == 0 && !u.animating, "with less motion it jumps")
}

@(test)
search_tab_highlight_slides :: proc(t: ^testing.T) {
	arena: vmem.Arena
	_ = vmem.arena_init_growing(&arena)
	defer vmem.arena_destroy(&arena)
	context.allocator = vmem.arena_allocator(&arena)
	s := library_state(true)
	defer library_state_free(s)
	f := Frame{now = 100}
	open_search(t, s, &f)
	library_frame(t, s, &f, type_text(&f, "a"))
	library_frame(t, s, &f, dt = 1)
	for _ in 0 ..< 60 {
		library_frame(t, s, &f)
	}
	testing.expect_value(t, s.search.tab_at, 0)
	library_frame(t, s, &f, press(s, "Playlists  "))
	last: f32
	for _ in 0 ..< 60 {
		library_frame(t, s, &f)
		testing.expect(t, s.search.tab_at >= last)
		last = s.search.tab_at
	}
	testing.expect_value(t, last, 3)
	testing.expect(t, !f.animating, "it settles")
	s.ui.reduce_motion = true
	library_frame(t, s, &f, press(s, "Albums  "))
	library_frame(t, s, &f)
	testing.expect_value(t, s.search.tab_at, 1)
}

// The switch's knob stretches as it goes, stays inside the switch, and
// ends round.
@(test)
switch_knob_stretches_and_settles :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	s := library_state(true)
	defer library_state_free(s)
	f := Frame{size = {1000, 900}, now = 100} // past the scrollbars' first second
	library_frame(t, s, &f)
	app.pending_set(s, app.Settings_Place{})
	app.pending_apply(s)
	library_frame(t, s, &f)
	knob :: proc(s: ^app.State) -> (sw, k: ^ui.Box) {
		sw = find_box(s.ui.root, "###switch_Bit-perfect output")
		return sw, sw.first.next.first
	}
	sw, _ := knob(s)
	library_frame(t, s, &f, {kind = .Access_Press, target = u64(sw.key)})
	widest: f32
	for _ in 0 ..< 60 {
		library_frame(t, s, &f)
		sw, k := knob(s)
		widest = max(widest, k.rect.w)
		testing.expect(t, k.rect.x >= sw.rect.x + 2 && k.rect.x + k.rect.w <= sw.rect.x + sw.rect.w - 2)
	}
	_, k := knob(s)
	testing.expect_value(t, k.rect.w, app.SWITCH_KNOB)
	testing.expect(t, widest > app.SWITCH_KNOB + 1 && widest <= app.SWITCH_KNOB + 2.5)
	testing.expect(t, !f.animating, "it settles")
}
