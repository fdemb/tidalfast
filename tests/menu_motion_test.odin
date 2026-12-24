package tidal_tests

// How a menu moves as it opens and closes (ui.menu).

import "core:math"
import "core:mem"
import "core:testing"

import "../src/platform"
import "../src/render"
import "../src/ui"

@(private = "file")
STEP :: 1.0 / 60

// motion_renderer only collects what's drawn, at two pixels to a point.
@(private = "file")
motion_renderer :: proc() -> ^render.Renderer {
	r := new(render.Renderer, context.allocator)
	r.instances = raw_data(make([]render.Instance, 256, context.allocator))
	r.capacity[0] = 256
	r.scale = 2
	r.width, r.height = 800, 600
	r.clip_depth = 1
	r.clips[0] = {-1e9, -1e9, 1e9, 1e9}
	r.backdrop = {batch = -1}
	return r
}

@(private = "file")
motion_frame :: proc(u: ^ui.State, r: ^render.Renderer, now: ^f64, events: ..platform.Event) -> ^ui.Box {
	now^ += STEP
	free_all(context.temp_allocator)
	r.instance_count, r.batch_count = 0, 0
	ui.begin_frame(u, events, r, nil, 400, 300, now^)
	if ui.menu("menu") {
		ui.menu_item("One")
		ui.menu_item("Two")
	}
	ui.end_frame()
	b := ui.box_lookup(u, ui.key_from_string(0, "menu"))
	return b if b != nil && b.last_frame == u.frame else nil
}

// The panel stays on whole pixels, as text does, or the two would shake
// against each other. It moves away from where it was opened, one way, and
// each step is no longer than the one before.
@(test)
menu_slides_on_whole_pixels :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	u := new(ui.State)
	ui.init(u)
	r := motion_renderer()
	now := 0.0
	motion_frame(u, r, &now)
	// Below the point, above it as asked, and above it for want of room.
	for c in ([]struct {
			pos: [2]f32,
			up:  bool,
			dir: f32,
		}{{{20.3, 40.3}, false, 1}, {{20.3, 200.3}, true, -1}, {{20.3, 290.3}, false, -1}}) {
		ui.open_menu("menu", c.pos, c.up)
		b := motion_frame(u, r, &now)
		first := b.rect.y
		testing.expect(t, b.opacity < 0.5, "it fades in from nothing")
		last, step := first, f32(ui.MENU_SLIDE)
		for i in 0 ..< 30 {
			b = motion_frame(u, r, &now)
			y := b.rect.y
			testing.expect_value(t, y * 2, math.round(y * 2))
			moved := (y - last) * c.dir
			testing.expectf(t, moved >= 0, "frame %d goes back by %v", i, moved)
			// Rounding can lengthen a step by a pixel.
			testing.expectf(t, moved <= step + 0.5, "frame %d moves %v after %v", i, moved, step)
			last, step = y, moved
		}
		testing.expect_value(t, b.opacity, 1)
		testing.expect(t, (last - first) * c.dir >= ui.MENU_SLIDE / 2)
		testing.expect(t, !u.animating, "it settles")

		// Opened elsewhere, it starts over there.
		ui.open_menu("menu", {120, 100})
		b = motion_frame(u, r, &now)
		testing.expect(t, b.opacity < 0.5)
		for _ in 0 ..< 30 {
			b = motion_frame(u, r, &now)
		}

		// Closed, it fades out where it is.
		y := b.rect.y
		ui.close_menu()
		faded := 0
		for b = motion_frame(u, r, &now); b != nil; b = motion_frame(u, r, &now) {
			testing.expect(t, b.opacity == 0 || b.rect.y == y, "it stays put, or draws nothing")
			faded += 1
		}
		testing.expectf(t, faded >= 3 && faded <= 8, "%d frames of fading out", faded)
	}
}

// Choosing an item can change what the menu would hold, so it doesn't stay
// to fade out.
@(test)
menu_goes_at_once_when_an_item_is_chosen :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	u := new(ui.State)
	ui.init(u)
	r := motion_renderer()
	now := 0.0
	motion_frame(u, r, &now)
	ui.open_menu("menu", {20, 40})
	motion_frame(u, r, &now)
	motion_frame(u, r, &now)
	item := ui.key_from_string(ui.key_from_string(0, "menu"), "Two")
	testing.expect(t, motion_frame(u, r, &now, {kind = .Access_Press, target = u64(item)}) != nil)
	testing.expect(t, motion_frame(u, r, &now) == nil, "it's gone on the next frame")
	testing.expect(t, !ui.menu_is_open("menu"))
}
