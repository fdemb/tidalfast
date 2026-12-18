package text

import "base:runtime"
import "core:c"
import "core:c/libc"
import vmem "core:mem/virtual"
import "core:sync"

import "../../third_party/kbts"
import "../sys"

// Fallback fonts load on a worker thread. Finding one can mean CoreText
// going through every installed font, and loading one maps the file and
// parses it: 21 ms on the UI thread for the first Hebrew. Meanwhile the UI
// thread shapes without the font and marks the run pending; begin_frame
// takes finished faces and pending runs get reshaped when next asked for.
//
// Everything the thread shares with the UI thread is in Loader, guarded by
// mutex.

LOAD_QUEUE :: 256
LOAD_RESULTS :: 16

Load_Request :: struct {
	font:      Font,
	codepoint: rune, // find a fallback for font that has this
	ct:        Font_Ref, // macOS: or load this CoreText font; retained, released by the UI thread
	name:      u64, // ct's name hash
}

Load_Result :: struct {
	using request: Load_Request,
	found:         u64, // name hash of the face found, 0 for none
	face:          Face, // set if loaded: the face wasn't loaded before
	loaded:        bool,
}

@(private)
Known_Face :: struct {
	name:         u64,
	file_key:     u64, // hash of the file path for single-face files, so variable instances share kb and file
	kb:           kbts.font,
	file:         []byte,
	trak:         []byte,
	units_per_em: f32,
	ascent:       f32,
	descent:      f32,
}

Loader :: struct {
	mutex:         sync.Mutex,
	cond:          sync.Cond, // requests arrived, results room freed, or stop
	stop:          bool,
	running:       bool,
	busy:          bool, // the worker is loading a request
	thread:        sys.Thread,
	wake:          proc "c" (), // the shell's request_redraw
	requests:      [LOAD_QUEUE]Load_Request, // a ring
	request_head:  int,
	request_count: int,
	results:       [LOAD_RESULTS]Load_Result,
	result_count:  int,

	// Only the worker touches these after init: every face loaded so far,
	// primary fonts first, with its own copy of each kb_text_shape font to
	// check coverage without reading State.faces.
	known:         [MAX_FACES]Known_Face,
	known_count:   int,
	primary:       [Font]Font_Ref,
	native:        Loader_Native, // what the OS's fallback needs, set in init
}

@(private)
loader_start :: proc(l: ^Loader) {
	if l.running {
		return
	}
	l.stop = false
	l.running = sys.thread_start(&l.thread, loader_main, l)
}

// loader_stop waits for the worker to finish the request in hand and exit.
// Queued requests and unread results stay.
@(private)
loader_stop :: proc(l: ^Loader) {
	if !l.running {
		return
	}
	sync.mutex_lock(&l.mutex)
	l.stop = true
	sync.cond_broadcast(&l.cond)
	sync.mutex_unlock(&l.mutex)
	sys.thread_join(l.thread)
	l.running = false
}

// load_request queues a request, starting the loader thread on the first
// request. False if the queue is full.
@(private)
load_request :: proc(l: ^Loader, req: Load_Request) -> bool {
	if !l.running {
		loader_start(l)
	}
	sync.mutex_lock(&l.mutex)
	defer sync.mutex_unlock(&l.mutex)
	if l.request_count == LOAD_QUEUE {
		return false
	}
	l.requests[(l.request_head + l.request_count) % LOAD_QUEUE] = req
	l.request_count += 1
	sync.cond_signal(&l.cond)
	return true
}

// take_results moves finished results into out and returns how many.
@(private)
take_results :: proc(l: ^Loader, out: ^[LOAD_RESULTS]Load_Result) -> int {
	sync.mutex_lock(&l.mutex)
	defer sync.mutex_unlock(&l.mutex)
	n := l.result_count
	copy(out[:n], l.results[:n])
	l.result_count = 0
	if n > 0 {
		sync.cond_signal(&l.cond)
	}
	return n
}

// loading is true while a font request is queued, being loaded, or
// finished but not yet taken by begin_frame.
loading :: proc(t: ^State) -> bool {
	l := &t.loader
	sync.mutex_lock(&l.mutex)
	defer sync.mutex_unlock(&l.mutex)
	return l.request_count > 0 || l.busy || l.result_count > 0
}

@(private)
loader_main :: proc "c" (arg: rawptr) -> rawptr {
	context = runtime.default_context()
	// A small growing arena in place of the 4 MB default temp allocator,
	// destroyed whenever the queue drains so idle sessions keep no scratch.
	temp: vmem.Arena
	temp_on := false
	l := (^Loader)(arg)
	for {
		sync.mutex_lock(&l.mutex)
		if !l.stop && (l.request_count == 0 || l.result_count == LOAD_RESULTS) {
			if temp_on {
				vmem.arena_destroy(&temp)
				temp_on = false
			}
			for !l.stop && (l.request_count == 0 || l.result_count == LOAD_RESULTS) {
				sync.cond_wait(&l.cond, &l.mutex)
			}
		}
		if l.stop {
			sync.mutex_unlock(&l.mutex)
			break
		}
		req := l.requests[l.request_head]
		l.request_head = (l.request_head + 1) % LOAD_QUEUE
		l.request_count -= 1
		l.busy = true
		sync.mutex_unlock(&l.mutex)

		if !temp_on && vmem.arena_init_growing(&temp, 64 << 10) == nil {
			temp_on = true
		}
		if temp_on {
			context.temp_allocator = vmem.arena_allocator(&temp)
		}
		result := load(l, req)
		free_all(context.temp_allocator)

		sync.mutex_lock(&l.mutex)
		l.results[l.result_count] = result
		l.result_count += 1
		l.busy = false
		sync.mutex_unlock(&l.mutex)
		if l.wake != nil {
			l.wake()
		}
	}
	if temp_on {
		vmem.arena_destroy(&temp)
	}
	return nil
}

// load_face loads font file data into kb_text_shape and readies the face
// for rasterizing: on macOS a copy of ct at BASE_SIZE (face_native_init).
// False if loading fails or kb_text_shape doesn't find need (if not -1) in
// the font. Safe on any thread.
@(private)
load_face :: proc(face: ^Face, ct: Font_Ref, data: []byte, index: int, mapped: bool, need: rune = -1) -> bool {
	face^ = {}
	blob, ok := load_kb_font(&face.kb, data, index)
	if !ok {
		return false
	}
	face.blob = blob
	if need >= 0 && kbts.CodepointToGlyphId(&face.kb, need) == 0 {
		libc.free(blob)
		return false
	}
	info: kbts.font_info2_1
	info.Size = size_of(info)
	kbts.GetFontInfo2(&face.kb, &info)
	face.units_per_em = f32(info.UnitsPerEm)
	face.ascent = f32(info.Ascent) / face.units_per_em
	face.descent = -f32(info.Descent) / face.units_per_em
	face.file = data
	face.mapped = mapped
	face.trak = font_table(data, index, "trak")
	if !face_native_init(face, ct, index) {
		libc.free(blob)
		face^ = {}
		return false
	}
	return true
}

// load_kb_font parses a font into kb_text_shape, placing its blob in
// malloc'd memory, which the face owns. Scratch comes from its own mapping
// so large transient buffers don't fragment the heap next to permanent blobs.
@(private)
load_kb_font :: proc(f: ^kbts.font, data: []byte, index: int) -> (blob: rawptr, ok: bool) {
	state: kbts.load_font_state
	scratch_size, out_size, err := kbts.LoadFont(f, &state, data, c.int(index))
	if err != .NEED_TO_CREATE_BLOB {
		return nil, err == .NONE
	}
	// PlaceBlob fails on a null buffer even when it needs no bytes.
	scratch_bytes, verr := vmem.reserve_and_commit(uint(max(scratch_size, 1)))
	if verr != nil {
		return nil, false
	}
	defer vmem.release(raw_data(scratch_bytes), len(scratch_bytes))
	blob = libc.malloc(uint(max(out_size, 1)))
	if blob == nil {
		return nil, false
	}
	if kbts.PlaceBlob(f, &state, raw_data(scratch_bytes), blob) != .NONE {
		libc.free(blob)
		return nil, false
	}
	return blob, true
}

// free_face releases what a face owns.
@(private)
free_face :: proc(face: ^Face) {
	face_native_free(face)
	if face.mapped {
		sys.unmap_file(face.file)
	}
	libc.free(face.blob)
	face^ = {}
}

// mapped_fonts counts the fallback font files mapped with mmap, their bytes
// and how many of those bytes are in RAM. Mapped files count toward the
// process's resident size but not its footprint: the kernel can drop their
// pages and read them back from the file. UI thread only.
mapped_fonts :: proc(t: ^State) -> (count, mapped, resident: int) {
	page := uintptr(sys.page_size())
	vec: [1024]u8
	for &face in t.faces[:t.face_count] {
		if !face.mapped {
			continue
		}
		count += 1
		mapped += len(face.file)
		end := uintptr(raw_data(face.file)) + uintptr(len(face.file))
		for at := uintptr(raw_data(face.file)) &~ (page - 1); at < end; {
			n := min(int((end - at + page - 1) / page), len(vec))
			if !sys.page_flags(rawptr(at), vec[:n]) {
				break
			}
			for v in vec[:n] {
				resident += int(page) if v & 1 != 0 else 0
			}
			at += uintptr(n) * page
		}
	}
	return
}
