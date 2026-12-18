package app

foreign import libc "system:c"

foreign libc {
	malloc_zone_pressure_relief :: proc(zone: rawptr, goal: uint) -> uint ---
}

// heap_trim returns unused pages held in malloc magazines back to the OS.
heap_trim :: proc() {
	malloc_zone_pressure_relief(nil, 0)
}
