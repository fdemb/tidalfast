package sys

import "base:runtime"
import "core:mem"
import vmem "core:mem/virtual"
import "core:sync"

// The owner may destroy the arena between jobs. The memory breakdown
// reads its blocks under the same lock that arena_destroy takes.
arena_start :: proc(a: ^vmem.Arena, size: uint) -> bool {
	sync.mutex_guard(&a.mutex)
	return vmem.arena_init_growing(a, size) == nil
}

scratch_allocator :: proc(a: ^vmem.Arena, size: uint = 64 << 10) -> mem.Allocator {
	if a.curr_block == nil && !arena_start(a, size) {
		return runtime.default_context().temp_allocator
	}
	return vmem.arena_allocator(a)
}
