package app

import win "core:sys/windows"

foreign import kernel32 "system:Kernel32.lib"

@(default_calling_convention = "system")
foreign kernel32 {
	GetProcessHeap :: proc() -> win.HANDLE ---
	HeapCompact :: proc(hHeap: win.HANDLE, dwFlags: win.DWORD) -> win.SIZE_T ---
}

// heap_trim compacts the process heap so free blocks can be uncommitted.
heap_trim :: proc() {
	HeapCompact(GetProcessHeap(), 0)
}
