package app

import "base:runtime"
import "core:mem"
import "core:sync"

import "../os_services"
import "../platform"
import "../sys"

// motion_poll asks the portal on a thread of its own, once the first frame
// is out, so it doesn't hold up the launch.
motion_poll :: proc(s: ^State, shell: ^platform.Shell) {
	rd := &s.motion.read
	if s.ui.frame > 1 && !rd.started && !rd.taken {
		rd.wake = shell.request_redraw
		rd.started = sys.thread_start(&rd.thread, read_motion, rd)
		rd.taken = !rd.started
	}
	if rd.started && !rd.taken && sync.atomic_load(&rd.done) {
		rd.taken = true
		sys.thread_join(rd.thread)
	}
}

@(private = "file")
read_motion :: proc "c" (arg: rawptr) -> rawptr {
	context = runtime.default_context()
	buf: [16 << 10]u8
	arena: mem.Arena
	mem.arena_init(&arena, buf[:])
	context.allocator = mem.arena_allocator(&arena)
	context.temp_allocator = context.allocator
	rd := (^Motion_Read)(arg)
	rd.reduce = os_services.portal_reduced_motion()
	sync.atomic_store(&rd.done, true)
	if rd.reduce {
		rd.wake()
	}
	return nil
}
