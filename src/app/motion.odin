package app

import "../platform"
import "../sys"

// Motion is whether the user asked the system for less motion. The macOS
// and Windows shells say so with every frame, so a change shows at once.
// On Linux the app asks the desktop portal once a launch.
Motion :: struct {
	forced: bool, // TIDALFAST_REDUCE_MOTION
	read:   Motion_Read,
}

// Motion_Read is the thread that asks the portal.
Motion_Read :: struct {
	thread:  sys.Thread,
	started: bool,
	taken:   bool,
	done:    b32, // atomic, set by the thread when it's finished
	reduce:  bool,
	wake:    proc "c" (),
}

motion_frame :: proc(s: ^State, input: ^platform.Frame_Input, shell: ^platform.Shell) {
	when ODIN_OS == .Linux {
		motion_poll(s, shell)
	}
	rd := &s.motion.read
	s.ui.reduce_motion = bool(input.reduce_motion) || s.motion.forced || (rd.taken && rd.reduce)
}
