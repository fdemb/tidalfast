package app

// Cover art in the UI. Drawing a cover asks the cache for it at the size it
// shows at on this display. After the frame is built, covers_schedule
// queues a job for each new one, drops queued jobs for covers no longer on
// screen and evicts the least recently used textures over the budget. A
// cover shows a placeholder until its texture arrives, then fades in.

import "../cover"
import "../jobs"
import "../render"
import "../ui"

COVER_PREFETCH_ROWS :: 4 // rows above and below the view whose covers load too
DATA_SLOTS :: 16 // job queue slots covers leave free for data jobs
COVER_RIM :: render.Rim{lift = 0.025, darken = 0.025} // the 1 pt rim around a cover
COVER_TILT_RATE :: 12 // how fast a hovered cover's tilt comes in and goes, see ui.slide

// cover_art draws a cover size points square, centred in a cell of width
// cell_w. Without an image id it draws the fake data's gradient for seed.
// A radius of half the size draws it round, as artist pictures are. A cover
// whose size follows the window's passes its largest as texture_size and is
// drawn scaled down from that, so a resize asks for nothing new. A cover
// given hovered leans under the pointer while it's true (render.push_tilt),
// unless the settings keep covers still.
cover_art :: proc(s: ^State, kind: cover.Kind, id: string, seed: u32, size: f32, cell_w: ui.Size, radius: f32 = 4, texture_size: f32 = 0, hovered: Maybe(bool) = nil) {
	ui.column("", {.Center_Children}, cell_w, ui.fill())
	ui.radius(radius)
	hue := f32(seed % 997) / 997
	ui.set_next_background(hsv(hue, 0.55, 0.75) if id == "" else SURFACE_ACTIVE)
	on, tilts := hovered.?
	tilts &&= render.TILT && !s.settings.still_covers
	// Keyed when it tilts, to keep how far in the tilt is.
	b := ui.box_make("##cover" if tilts else "", {.Draw_Background}, ui.px(size), ui.px(size))
	b.rim = COVER_RIM
	tilt: render.Tilt
	if tilts {
		tilt.amount = ui.slide(b, on, COVER_TILT_RATE)
	}
	b.tilt = tilt
	if id == "" {
		b.gradient = hsv(hue + 0.08, 0.7, 0.35)
		return
	}
	e := cover_want(s, kind, id, max(size, texture_size), PRIORITY_COVER)
	measure_count_cover(s, e != nil && e.state == .Ready)
	if e != nil && e.state == .Ready {
		ui.parent(b)
		img := ui.box_make("", {}, ui.fill(), ui.fill())
		img.texture = cover.texture(&s.data.covers, e)
		img.texture_src = cover.src(&s.data.covers, e)
		img.rim = COVER_RIM
		img.tilt = tilt
		img.opacity = cover.alpha(e, s.ui.time)
		if img.opacity < 1 {
			ui.request_frame()
		}
	}
}

cover_want :: proc(s: ^State, kind: cover.Kind, id: string, points: f32, priority: u8) -> ^cover.Entry {
	if s.data.fake || id == "" {
		return nil
	}
	px := int(points * s.renderer.scale + 0.5)
	fetch := cover.pick_size(kind, points, s.renderer.scale)
	cache := &s.data.covers
	e := cover.want(cache, kind, id, px, fetch, s.frame_count, priority)
	if kind != .Album || points >= PLAYER_COVER || cover.alpha(e, s.ui.time) == 1 {
		return e
	}
	// Keep showing the player image until the thumbnail has finished fading in.
	player_px := int(PLAYER_COVER * s.renderer.scale + 0.5)
	player := cover.lookup(cache, cover.key_of(id, player_px))
	if player == nil || player.state != .Ready {
		return e
	}
	if e != nil && e.state == .Ready && e.ready_time <= player.ready_time {
		return e
	}
	player.last_used = s.frame_count
	player.wanted_frame = s.frame_count
	return player
}

// cover_prefetch asks for the covers of rows [first, last) without drawing
// them, behind the visible ones.
cover_prefetch :: proc(s: ^State, first, last: int, points: f32) {
	for i in max(first, 0) ..< min(last, view_count(s)) {
		if row := view_row(s, i); row != nil {
			cover_want(s, .Album, row.cover, points, PRIORITY_COVER_NEAR)
		}
	}
}

@(private = "file")
Stale_Covers :: struct {
	cache: ^cover.Cache,
	frame: u64,
}

@(private = "file")
drop_stale_cover :: proc(job: ^Job, data: rawptr) -> bool {
	p, is_cover := job.payload.(Cover_Job)
	if !is_cover {
		return false
	}
	st := (^Stale_Covers)(data)
	e := cover.lookup(st.cache, p.key)
	if e != nil && e.wanted_frame == st.frame {
		return false
	}
	if e != nil {
		cover.remove(st.cache, e)
	}
	return true
}

// covers_schedule runs after the frame is built. Covers scrolled away
// before a worker got to them are dropped from the queue; the ones a
// worker already has finish and stay in the cache.
covers_schedule :: proc(s: ^State) {
	d := &s.data
	if d.fake {
		return
	}
	frame := s.frame_count
	st := Stale_Covers{&d.covers, frame}
	jobs.remove_if(&d.queue, drop_stale_cover, &st)
	// A cover the queue has no room for stays Wanted and is pushed again
	// next frame.
	room := jobs.room(&d.queue) - DATA_SLOTS
	for &e in d.covers.entries {
		switch e.state {
		case .Free, .Queued, .Ready:
		case .Wanted:
			if e.wanted_frame != frame {
				cover.remove(&d.covers, &e)
				continue
			}
			job := Job {
				payload = Cover_Job{key = e.key, image = {id = small(cover.entry_id(&e)), size = e.px, fetch = e.fetch}},
			}
			if room > 0 && jobs.push(&d.queue, job, e.priority) {
				e.state = .Queued
				room -= 1
			}
		case .Failed:
			// Forgotten once off screen, so it's tried again when it comes
			// back, or after a while if it stays.
			if e.wanted_frame != frame {
				cover.remove(&d.covers, &e)
			} else if s.ui.time - e.ready_time > cover.RETRY_SECONDS {
				e.state = .Wanted
			}
		}
	}
	n := cover.trim(&d.covers, frame, d.evicted[:])
	for t in d.evicted[:n] {
		render.texture_destroy(&s.renderer, t)
	}
}

// covers_forget drops every cover in a texture, after the renderer lost
// its textures with its GPU device. Those still on screen are asked for
// again, and decoded again.
covers_forget :: proc(s: ^State) {
	d := &s.data
	n := cover.forget(&d.covers, d.evicted[:])
	for t in d.evicted[:n] {
		render.texture_destroy(&s.renderer, t)
	}
}

// cover_result puts a decoded cover in its page, or marks it failed.
cover_result :: proc(s: ^State, res: ^Result, p: Cover_Job, now: f64) {
	d := &s.data
	failed := res.err != nil
	key := p.key
	img, _ := res.payload.(Image_Result)
	if failed || img.pixels == nil {
		cover.set_failed(&d.covers, key, now)
		return
	}
	// The worker scaled it to the entry's size. Nil from place: the
	// entry is gone or every page is in use; failed covers are retried.
	e := cover.lookup(&d.covers, key)
	page: ^cover.Page
	if e != nil && img.w == int(e.px) && img.h == int(e.px) {
		e, page = cover.place(&d.covers, key, s.frame_count, now)
	}
	if page == nil {
		cover.set_failed(&d.covers, key, now)
		return
	}
	r := &s.renderer
	want_w, want_h := cover.page_size(page)
	if page.texture == 0 {
		page.texture = render.texture_create(r, want_w, want_h, .RGBA8)
	} else if cur := render.texture_size(r, page.texture); cur.x < want_w || cur.y < want_h {
		if t := render.texture_create(r, want_w, want_h, .RGBA8); t != 0 {
			render.texture_copy(r, page.texture, t, cur.x, cur.y)
			render.texture_destroy(r, page.texture)
			page.texture = t
		} else {
			cover.remove(&d.covers, e)
			cover.set_failed(&d.covers, key, now)
			return
		}
	}
	if page.texture == 0 {
		cover.remove(&d.covers, e)
		cover.set_failed(&d.covers, key, now)
		return
	}
	src := cover.src(&d.covers, e)
	render.texture_update(r, page.texture, img.pixels, int(src.x), int(src.y), img.w, img.h, converted = true)
	d.bench.uploads += 1
	d.bench.frame_uploads += 1
}
