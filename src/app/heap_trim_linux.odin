package app

import "core:c"

foreign import libc "system:c"

foreign libc {
	malloc_trim :: proc(pad: c.size_t) -> c.int ---
}

// heap_trim returns unused pages held by glibc malloc back to the OS.
heap_trim :: proc() {
	malloc_trim(0)
}
