package xitdb

import "base:runtime"
import "core:encoding/endian"
import "core:io"
import "core:mem"
import vmem "core:mem/virtual"
import "core:os"

DEFAULT_BUFFER_SIZE :: 2 * 1024 * 1024

when size_of(int) >= 8 {
	DEFAULT_VMEM_RESERVE_SIZE :: 1 << 30 // 1 GiB virtual reservation on 64-bit platforms
} else {
	DEFAULT_VMEM_RESERVE_SIZE :: 128 << 20 // 128 MiB on 32-bit platforms
}

// Core_Memory stores a xitdb database in a contiguous byte array in memory.
// When initialized via core_memory_init / core_memory_init_from_bytes, it reserves a
// fixed virtual address space (vmem_reserved > 0) and commits physical pages on demand
// so raw_data(buf) never moves across appends, enabling lock-free concurrent readers.
Core_Memory :: struct {
	buf:           [dynamic]u8,
	pos:           i64,
	max_size:      Maybe(i64),
	allocator:     runtime.Allocator,
	vmem_reserved: int,
}

// Core_File stores a xitdb database directly on an OS file handle.
Core_File :: struct {
	file:      ^os.File,
	fsync:     bool,
	read_only: bool,
}

MMAP_CHUNK_SIZE :: i64(64 * 1024 * 1024)

// Core_Buffered_File wraps an OS file handle with an in-memory contiguous write window
// matching xitdb's CoreBufferedFile semantics. When `mmap_enabled` is true (exclusively
// locked writable handles by default), committed bytes are served via immutable 64 MiB
// POSIX `MAP_SHARED` chunks plus a single `< 64 MiB` tail segment to avoid per-slot
// `pread` syscalls and full-file `munmap` teardowns on append.
//
// Slices returned by `core_slice_at` / `core_read_block_at` are valid only until the
// next write/flush/truncate/destroy. Concurrent readers and writers on `Core_Buffered_File`
// require external synchronization (such as an RWLock).
Core_Buffered_File :: struct {
	memory:          Core_Memory,
	memory_max_size: i64,
	memory_pos:      i64,
	pos:             i64,
	file:            Core_File,
	file_len:        Maybe(i64),
	mmap_enabled:    bool,
	mmap_chunks:     [dynamic][^]u8,
	mmap_tail_data:  [^]u8,
	mmap_tail_off:   i64,
	mmap_tail_len:   i64,
}

OVERLAY_PAGE_SIZE :: 4096

// Core_Overlay is a zero-copy, copy-on-write view of another core frozen at `base_size` bytes
// (e.g. a database's committed size), used to fork a database without copying it:
// - bytes `[0, base_size)` are read straight from `base` (stateless `core_read_at`), except pages
//   captured in `pages` (the header page is snapshotted at init; any later write below `base_size`
//   copies its page first);
// - bytes `>= base_size` live in the overlay's own `tail` buffer.
// xitdb is append-only apart from the root header, so in practice only page 0 is ever copied and a
// fork costs O(1) memory plus whatever it writes. `base` is never written through the overlay and
// must outlive it; the parent may keep appending/committing past `base_size` concurrently on the
// same thread without affecting the overlay's view.
Core_Overlay :: struct {
	base:           ^Core,
	base_size:      i64,
	base_mmap_data: [^]u8,
	base_mmap_len:  i64,
	pages:          map[i64][]u8,
	tail:           Core_Memory,
	pos:            i64,
	allocator:      runtime.Allocator,
}

// Core is the unified storage backend union.
Core :: union {
	Core_Memory,
	Core_File,
	Core_Buffered_File,
	Core_Overlay,
	Core_Fork_File,
}

@(private)
_vmem_align_page :: #force_inline proc(size: int) -> int {
	page_sz := int(mem.PAGE_SIZE)
	if page_sz <= 0 {
		page_sz = 4096
	}
	return mem.align_forward_int(max(size, page_sz), page_sz)
}

core_memory_init :: proc(allocator := context.allocator, reserve_size: int = DEFAULT_VMEM_RESERVE_SIZE) -> Core {
	if reserve_size > 0 {
		aligned_reserve := _vmem_align_page(reserve_size)
		if reserved_slice, r_err := vmem.reserve(uint(aligned_reserve)); r_err == .None && raw_data(reserved_slice) != nil {
			initial_commit := min(_vmem_align_page(4096), aligned_reserve)
			if c_err := vmem.commit(raw_data(reserved_slice), uint(initial_commit)); c_err == .None {
				raw_arr := runtime.Raw_Dynamic_Array{
					data      = raw_data(reserved_slice),
					len       = 0,
					cap       = initial_commit,
					allocator = runtime.nil_allocator(),
				}
				return Core_Memory{
					buf           = transmute([dynamic]u8)raw_arr,
					pos           = 0,
					allocator     = allocator,
					vmem_reserved = aligned_reserve,
				}
			}
			vmem.release(raw_data(reserved_slice), uint(aligned_reserve))
		}
	}
	return Core_Memory{
		buf       = make([dynamic]u8, 0, 1024, allocator),
		pos       = 0,
		allocator = allocator,
	}
}

core_memory_init_from_bytes :: proc(data: []u8, allocator := context.allocator, reserve_size: int = DEFAULT_VMEM_RESERVE_SIZE) -> Core {
	c := core_memory_init(allocator, max(reserve_size, len(data)))
	if len(data) > 0 {
		m := &c.(Core_Memory)
		if err := _memory_resize(m, len(data)); err == nil {
			copy(m.buf[:len(data)], data)
		}
	}
	return c
}

core_memory_bytes :: proc(c: ^Core) -> []u8 {
	#partial switch &v in c {
	case Core_Memory:
		return v.buf[:]
	}
	return nil
}

// Wraps an already-open `^os.File` without acquiring an OS file lock.
// Pass `read_only = true` for read-only handles so `core_set_length` remains a no-op.
core_file_init :: proc(file: ^os.File, fsync := true, read_only := false) -> Core {
	return Core_File{file = file, fsync = fsync, read_only = read_only}
}

core_memory_from_bytes :: proc(data: []u8, allocator := context.allocator) -> Core {
	return core_memory_init_from_bytes(data, allocator)
}

@(private)
_is_writable_flags :: #force_inline proc(flags: os.File_Flags) -> bool {
	return (.Write in flags) || (.Append in flags)
}

@(private, require_results)
_open_and_lock_file :: proc(path: string, flags: os.File_Flags, lock := true) -> (f: ^os.File, err: Error) {
	if lock && _is_writable_flags(flags) {
		// Acquire the exclusive OS lock before applying `.Trunc` so a contending open
		// never destroys an active writer's file contents.
		open_flags := flags - {.Trunc}
		opened := os.open(path, open_flags, os.Permissions_Default_File) or_return
		if lock_err := _core_try_lock_exclusive(opened); lock_err != nil {
			_ = os.close(opened)
			return nil, lock_err
		}
		if .Trunc in flags {
			if trunc_err := os.truncate(opened, 0); trunc_err != nil {
				_ = os.close(opened)
				return nil, trunc_err
			}
		}
		return opened, nil
	}
	return os.open(path, flags, os.Permissions_Default_File)
}

@(private, require_results)
_core_file_open_depth :: proc(path: string, flags := os.File_Flags{.Read, .Write, .Create}, fsync := true, lock := true, depth := 0, allocator := context.allocator) -> (c: Core, err: Error) {
	f := _open_and_lock_file(path, flags, lock) or_return
	writable := _is_writable_flags(flags)
	if !(.Trunc in flags) {
		is_fork, peek_err := _fork_peek_magic(f)
		if peek_err != nil {
			_ = os.close(f)
			return nil, peek_err
		}
		if is_fork {
			ff, ff_err := _core_fork_file_open_from_handle(f, path, buffered = false, buffer_size = 0, fsync = fsync, read_only = !writable, lock = lock, depth = depth, allocator = allocator)
			if ff_err != nil {
				_ = os.close(f)
				return nil, ff_err
			}
			return ff, nil
		}
	}
	return Core_File{file = f, fsync = fsync, read_only = !writable}, nil
}

@(require_results)
core_file_open :: proc(path: string, flags := os.File_Flags{.Read, .Write, .Create}, fsync := true, lock := true) -> (c: Core, err: Error) {
	return _core_file_open_depth(path, flags, fsync, lock, depth = 0)
}

// Wraps an already-open `^os.File` with a write buffer without acquiring an OS file lock.
// Pass `read_only = true` for read-only handles so `core_set_length` remains a no-op.
// Pass `enable_mmap = true` only when the caller guarantees no external process/handle
// can truncate the file while this handle is open.
core_buffered_file_init :: proc(file: ^os.File, buffer_size: i64 = DEFAULT_BUFFER_SIZE, fsync := true, allocator := context.allocator, read_only := false, enable_mmap := false) -> Core {
	sz := buffer_size if buffer_size > 0 else DEFAULT_BUFFER_SIZE
	bf := Core_Buffered_File{
		memory = Core_Memory{
			buf       = make([dynamic]u8, 0, int(min(sz, 65536)), allocator),
			pos       = 0,
			allocator = allocator,
		},
		memory_max_size = sz,
		memory_pos      = 0,
		pos             = 0,
		file            = Core_File{file = file, fsync = fsync, read_only = read_only},
		file_len        = nil,
		mmap_enabled    = enable_mmap && !read_only,
	}
	if bf.mmap_enabled {
		_buffered_mmap_refresh(&bf)
	}
	return bf
}

@(private, require_results)
_core_buffered_file_open_depth :: proc(path: string, buffer_size: i64 = DEFAULT_BUFFER_SIZE, flags := os.File_Flags{.Read, .Write, .Create}, fsync := true, allocator := context.allocator, lock := true, depth := 0) -> (c: Core, err: Error) {
	f := _open_and_lock_file(path, flags, lock) or_return
	writable := _is_writable_flags(flags)
	if !(.Trunc in flags) {
		is_fork, peek_err := _fork_peek_magic(f)
		if peek_err != nil {
			_ = os.close(f)
			return nil, peek_err
		}
		if is_fork {
			ff, ff_err := _core_fork_file_open_from_handle(f, path, buffered = true, buffer_size = buffer_size, fsync = fsync, read_only = !writable, lock = lock, depth = depth, allocator = allocator)
			if ff_err != nil {
				_ = os.close(f)
				return nil, ff_err
			}
			return ff, nil
		}
	}
	return core_buffered_file_init(f, buffer_size, fsync, allocator, !writable, enable_mmap = lock && writable), nil
}

@(require_results)
core_buffered_file_open :: proc(path: string, buffer_size: i64 = DEFAULT_BUFFER_SIZE, flags := os.File_Flags{.Read, .Write, .Create}, fsync := true, allocator := context.allocator, lock := true) -> (c: Core, err: Error) {
	return _core_buffered_file_open_depth(path, buffer_size, flags, fsync, allocator, lock, depth = 0)
}

// Creates a copy-on-write overlay over the first `base_size` bytes of `base` (see `Core_Overlay`).
core_overlay_init :: proc(base: ^Core, base_size: i64, allocator := context.allocator) -> (c: Core, err: Error) {
	if base == nil || base_size < 0 {
		return nil, Xitdb_Error.Invalid_Offset
	}
	base_len := core_length(base) or_return
	if base_size > base_len {
		return nil, Xitdb_Error.Invalid_Offset
	}
	tail := core_memory_init(allocator)
	o := Core_Overlay{
		base      = base,
		base_size = base_size,
		pages     = make(map[i64][]u8, 4, allocator),
		tail      = tail.(Core_Memory),
		allocator = allocator,
	}
	// Give overlays over mmap-enabled buffered files their own independent read-only
	// mapping of [0, base_size) so concurrent parent tail remaps cannot unmap fork reads.
	#partial switch &bf in base {
	case Core_Buffered_File:
		if bf.mmap_enabled && base_size > 0 && bf.file.file != nil {
			o.base_mmap_data, o.base_mmap_len = _core_mmap_read_only(bf.file.file, 0, base_size)
		}
	}
	// Snapshot the header page: the parent rewrites its root header in place on every commit.
	if base_size > 0 {
		if _, p_err := _overlay_page(&o, 0); p_err != nil {
			_overlay_destroy(&o)
			return nil, p_err
		}
	}
	return o, nil
}

// Number of bytes owned by the overlay itself (copied pages + appended tail), excluding the shared base.
core_overlay_owned_bytes :: proc(c: ^Core) -> i64 {
	o, ok := c.(Core_Overlay)
	if !ok {
		return 0
	}
	total := i64(len(o.tail.buf))
	for _, page in o.pages {
		total += i64(len(page))
	}
	return total
}

@(private)
_memory_destroy :: proc(m: ^Core_Memory) {
	if m.vmem_reserved > 0 {
		if raw_data(m.buf) != nil {
			vmem.release(raw_data(m.buf), uint(m.vmem_reserved))
		}
		m.buf = nil
		m.vmem_reserved = 0
	} else {
		delete(m.buf)
		m.buf = nil
	}
	m.pos = 0
}

@(private)
_overlay_destroy :: proc(o: ^Core_Overlay) {
	if o.base_mmap_data != nil {
		_core_munmap(o.base_mmap_data, o.base_mmap_len)
		o.base_mmap_data = nil
		o.base_mmap_len = 0
	}
	for _, page in o.pages {
		delete(page, o.allocator)
	}
	delete(o.pages)
	o.pages = nil
	_memory_destroy(&o.tail)
	o.base = nil
	o.pos = 0
}

// Returns the copy-on-write page `idx` (clipped at `base_size`), copying it from `base` on first use.
@(private)
_overlay_page :: proc(o: ^Core_Overlay, idx: i64) -> (page: []u8, err: Error) {
	if existing, ok := o.pages[idx]; ok {
		return existing, nil
	}
	start := idx * OVERLAY_PAGE_SIZE
	size := int(min(i64(OVERLAY_PAGE_SIZE), o.base_size - start))
	if size <= 0 {
		return nil, Xitdb_Error.Invalid_Offset
	}
	buf, alloc_err := make([]u8, size, o.allocator)
	if alloc_err != nil {
		return nil, Xitdb_Error.Write_Failed
	}
	if r_err := core_read_exact_at(o.base, start, buf); r_err != nil {
		delete(buf, o.allocator)
		return nil, r_err
	}
	o.pages[idx] = buf
	return buf, nil
}

@(private)
_overlay_length :: #force_inline proc(o: ^Core_Overlay) -> i64 {
	return o.base_size + i64(len(o.tail.buf))
}

@(private)
_overlay_read_at :: proc(o: ^Core_Overlay, pos: i64, p: []u8) -> (read_n: int, err: Error) {
	if pos < 0 {
		return 0, Xitdb_Error.Expected_Unsigned_Long
	}
	length := _overlay_length(o)
	if pos >= length {
		return 0, io.Error.EOF
	}
	total := 0
	cur := pos
	for total < len(p) && cur < length {
		if cur < o.base_size {
			idx := cur / OVERLAY_PAGE_SIZE
			page_end := min((idx + 1) * OVERLAY_PAGE_SIZE, o.base_size)
			chunk := int(min(i64(len(p) - total), page_end - cur))
			if page, ok := o.pages[idx]; ok {
				off := int(cur - idx * OVERLAY_PAGE_SIZE)
				copy(p[total:total + chunk], page[off:off + chunk])
			} else if o.base_mmap_data != nil && cur >= 0 && cur <= o.base_mmap_len && i64(chunk) <= o.base_mmap_len - cur {
				cpos := int(cur)
				copy(p[total:total + chunk], o.base_mmap_data[cpos:cpos + chunk])
			} else {
				core_read_exact_at(o.base, cur, p[total:total + chunk]) or_return
			}
			total += chunk
			cur += i64(chunk)
		} else {
			rel := int(cur - o.base_size)
			chunk := min(len(p) - total, len(o.tail.buf) - rel)
			copy(p[total:total + chunk], o.tail.buf[rel:rel + chunk])
			total += chunk
			cur += i64(chunk)
		}
	}
	return total, nil
}

@(private)
_overlay_write_at :: proc(o: ^Core_Overlay, pos: i64, p: []u8) -> Error {
	total := 0
	cur := pos
	for total < len(p) {
		if cur < o.base_size {
			idx := cur / OVERLAY_PAGE_SIZE
			page := _overlay_page(o, idx) or_return
			off := int(cur - idx * OVERLAY_PAGE_SIZE)
			chunk := min(len(p) - total, len(page) - off)
			copy(page[off:off + chunk], p[total:total + chunk])
			total += chunk
			cur += i64(chunk)
		} else {
			rel := int(cur - o.base_size)
			end := rel + (len(p) - total)
			_memory_resize(&o.tail, end) or_return
			copy(o.tail.buf[rel:end], p[total:])
			return nil
		}
	}
	return nil
}

@(private)
_overlay_slice_at :: proc(o: ^Core_Overlay, pos: i64, n: int) -> (slice: []u8, in_mem: bool, err: Error) {
	ov_len := _overlay_length(o)
	if pos < 0 || n < 0 || pos > ov_len || i64(n) > ov_len - pos {
		return nil, true, Xitdb_Error.Unexpected_EOF
	}
	end := pos + i64(n)
	if pos >= o.base_size {
		rel := int(pos - o.base_size)
		return o.tail.buf[rel:rel + n], true, nil
	}
	if end > o.base_size {
		return nil, false, nil // spans base and tail
	}
	first := pos / OVERLAY_PAGE_SIZE
	last := (end - 1) / OVERLAY_PAGE_SIZE if n > 0 else first
	if first == last {
		if page, ok := o.pages[first]; ok {
			off := int(pos - first * OVERLAY_PAGE_SIZE)
			return page[off:off + n], true, nil
		}
	}
	for idx in first ..= last {
		if idx in o.pages {
			return nil, false, nil // partially copied range: fall back to positional reads
		}
	}
	if o.base_mmap_data != nil && pos <= o.base_mmap_len && i64(n) <= o.base_mmap_len - pos {
		p := int(pos)
		return o.base_mmap_data[p : p + n], true, nil
	}
	return core_slice_at(o.base, pos, n)
}

core_destroy :: proc(c: ^Core, close_file := false) -> Error {
	switch &v in c {
	case Core_Memory:
		_memory_destroy(&v)
	case Core_File:
		if close_file && v.file != nil {
			os.close(v.file) or_return
			v.file = nil
		}
	case Core_Buffered_File:
		_ = _buffered_flush(&v, refresh_mmap = false)
		_buffered_mmap_unmap(&v)
		if v.memory.vmem_reserved > 0 {
			if raw_data(v.memory.buf) != nil {
				vmem.release(raw_data(v.memory.buf), uint(v.memory.vmem_reserved))
			}
			v.memory.buf = nil
			v.memory.vmem_reserved = 0
		} else {
			delete(v.memory.buf)
			v.memory.buf = nil
		}
		if close_file && v.file.file != nil {
			os.close(v.file.file) or_return
			v.file.file = nil
		}
	case Core_Overlay:
		_overlay_destroy(&v)
	case Core_Fork_File:
		_fork_file_destroy(&v, close_file) or_return
	}
	return nil
}

@(private)
_buffered_write_to_file :: proc(bf: ^Core_Buffered_File, pos: i64, data: []u8) -> Error {
	cached_len := bf.file_len
	bf.file_len = nil
	os.seek(bf.file.file, pos, .Start) or_return
	written := 0
	for written < len(data) {
		n := os.write(bf.file.file, data[written:]) or_return
		if n == 0 {
			return io.Error.Short_Write
		}
		written += n
	}
	if cl, ok := cached_len.?; ok {
		bf.file_len = max(cl, pos + i64(len(data)))
	}
	return nil
}

@(private)
_buffered_mmap_unmap :: proc(bf: ^Core_Buffered_File) {
	if bf.mmap_tail_data != nil {
		_core_munmap(bf.mmap_tail_data, bf.mmap_tail_len)
		bf.mmap_tail_data = nil
		bf.mmap_tail_len = 0
		bf.mmap_tail_off = 0
	}
	for ptr, i in bf.mmap_chunks {
		if ptr != nil {
			_core_munmap(ptr, MMAP_CHUNK_SIZE)
		}
		bf.mmap_chunks[i] = nil
	}
	delete(bf.mmap_chunks)
	bf.mmap_chunks = nil
}

@(private)
_buffered_mmap_refresh :: proc(bf: ^Core_Buffered_File, known_len: i64 = -1) {
	if !bf.mmap_enabled || bf.file.file == nil {
		_buffered_mmap_unmap(bf)
		return
	}
	disk_len := known_len
	if disk_len < 0 {
		sz, err := os.file_size(bf.file.file)
		if err != nil {
			_buffered_mmap_unmap(bf)
			return
		}
		disk_len = sz
	}
	bf.file_len = disk_len
	if disk_len <= 0 {
		_buffered_mmap_unmap(bf)
		return
	}
	want_full := int(disk_len / MMAP_CHUNK_SIZE)
	tail_off := i64(want_full) * MMAP_CHUNK_SIZE
	tail_len := disk_len - tail_off

	if len(bf.mmap_chunks) == want_full &&
	   bf.mmap_tail_off == tail_off &&
	   bf.mmap_tail_len == tail_len &&
	   (tail_len == 0 || bf.mmap_tail_data != nil) {
		return
	}

	// Shrink: unmap any full chunks beyond the new file length.
	for len(bf.mmap_chunks) > want_full {
		ptr := pop(&bf.mmap_chunks)
		if ptr != nil {
			_core_munmap(ptr, MMAP_CHUNK_SIZE)
		}
	}

	// Grow: append newly completed 64 MiB immutable chunks without unmapping existing ones.
	for len(bf.mmap_chunks) < want_full {
		chunk_off := i64(len(bf.mmap_chunks)) * MMAP_CHUNK_SIZE
		ptr, mapped := _core_mmap_read_only(bf.file.file, chunk_off, MMAP_CHUNK_SIZE)
		if ptr == nil || mapped != MMAP_CHUNK_SIZE {
			break
		}
		if bf.mmap_chunks == nil {
			bf.mmap_chunks = make([dynamic][^]u8, 0, want_full, bf.memory.allocator)
		}
		if _, a_err := append(&bf.mmap_chunks, ptr); a_err != .None {
			_core_munmap(ptr, MMAP_CHUNK_SIZE)
			break
		}
	}

	if len(bf.mmap_chunks) != want_full {
		if bf.mmap_tail_data != nil {
			_core_munmap(bf.mmap_tail_data, bf.mmap_tail_len)
			bf.mmap_tail_data = nil
			bf.mmap_tail_off = 0
			bf.mmap_tail_len = 0
		}
		return
	}

	if bf.mmap_tail_off != tail_off || bf.mmap_tail_len != tail_len || (tail_len > 0 && bf.mmap_tail_data == nil) {
		if bf.mmap_tail_data != nil {
			_core_munmap(bf.mmap_tail_data, bf.mmap_tail_len)
			bf.mmap_tail_data = nil
			bf.mmap_tail_off = 0
			bf.mmap_tail_len = 0
		}
		if tail_len > 0 {
			ptr, mapped := _core_mmap_read_only(bf.file.file, tail_off, tail_len)
			if ptr != nil && mapped == tail_len {
				bf.mmap_tail_data = ptr
				bf.mmap_tail_off = tail_off
				bf.mmap_tail_len = tail_len
			}
		}
	}
}

@(private)
_buffered_mmap_slice_at :: #force_inline proc(bf: ^Core_Buffered_File, pos: i64, n: i64) -> (slice: []u8, ok: bool) {
	if !bf.mmap_enabled || pos < 0 || n < 0 || pos > max(i64) - n {
		return nil, false
	}
	buf_len := i64(len(bf.memory.buf))
	if buf_len > 0 && (pos < bf.memory_pos || pos - bf.memory_pos < buf_len) && pos + n > bf.memory_pos {
		return nil, false
	}
	chunk_idx := pos / MMAP_CHUNK_SIZE
	if chunk_idx < i64(len(bf.mmap_chunks)) {
		off := pos - chunk_idx * MMAP_CHUNK_SIZE
		if n <= MMAP_CHUNK_SIZE - off {
			p := int(off)
			return bf.mmap_chunks[int(chunk_idx)][p : p + int(n)], true
		}
		return nil, false
	}
	if bf.mmap_tail_data != nil && pos >= bf.mmap_tail_off {
		rel := pos - bf.mmap_tail_off
		if rel <= bf.mmap_tail_len && n <= bf.mmap_tail_len - rel {
			p := int(rel)
			return bf.mmap_tail_data[p : p + int(n)], true
		}
	}
	return nil, false
}

@(private)
_buffered_mmap_avail_at :: #force_inline proc(bf: ^Core_Buffered_File, pos: i64, max_size: int) -> (slice: []u8, ok: bool) {
	if !bf.mmap_enabled || pos < 0 || max_size <= 0 {
		return nil, false
	}
	chunk_idx := pos / MMAP_CHUNK_SIZE
	if chunk_idx < i64(len(bf.mmap_chunks)) {
		off := pos - chunk_idx * MMAP_CHUNK_SIZE
		copy_n := int(min(i64(max_size), MMAP_CHUNK_SIZE - off))
		if copy_n > 0 {
			p := int(off)
			return bf.mmap_chunks[int(chunk_idx)][p : p + copy_n], true
		}
		return nil, false
	}
	if bf.mmap_tail_data != nil && pos >= bf.mmap_tail_off && pos < bf.mmap_tail_off + bf.mmap_tail_len {
		rel := pos - bf.mmap_tail_off
		copy_n := int(min(i64(max_size), bf.mmap_tail_len - rel))
		if copy_n > 0 {
			p := int(rel)
			return bf.mmap_tail_data[p : p + copy_n], true
		}
	}
	return nil, false
}

@(private)
_buffered_flush :: proc(bf: ^Core_Buffered_File, refresh_mmap := false) -> Error {
	if !bf.mmap_enabled {
		bf.file_len = nil
	}
	if len(bf.memory.buf) > 0 {
		_buffered_write_to_file(bf, bf.memory_pos, bf.memory.buf[:]) or_return
		clear(&bf.memory.buf)
	}
	if refresh_mmap {
		_buffered_mmap_refresh(bf)
	}
	return nil
}

core_length :: proc(c: ^Core) -> (length: i64, err: Error) {
	switch &v in c {
	case Core_Memory:
		return i64(len(v.buf)), nil
	case Core_File:
		return os.file_size(v.file)
	case Core_Buffered_File:
		flen: i64
		if fl, ok := v.file_len.?; ok {
			flen = fl
		} else {
			flen = os.file_size(v.file.file) or_return
		}
		buf_size := i64(len(v.memory.buf))
		if buf_size == 0 {
			return flen, nil
		}
		return max(v.memory_pos + buf_size, flen), nil
	case Core_Overlay:
		return _overlay_length(&v), nil
	case Core_Fork_File:
		return _fork_file_length(&v)
	}
	return 0, .Invalid_Database
}

core_seek_to :: proc(c: ^Core, pos: i64) -> Error {
	if pos < 0 {
		return .Expected_Unsigned_Long
	}
	switch &v in c {
	case Core_Memory:
		v.pos = pos
		return nil
	case Core_File:
		os.seek(v.file, pos, .Start) or_return
		return nil
	case Core_Buffered_File:
		v.pos = pos
		return nil
	case Core_Overlay:
		v.pos = pos
		return nil
	case Core_Fork_File:
		v.pos = pos
		return nil
	}
	return .Invalid_Database
}

core_position :: proc(c: ^Core) -> (pos: i64, err: Error) {
	switch &v in c {
	case Core_Memory:
		return v.pos, nil
	case Core_File:
		return os.seek(v.file, 0, .Current)
	case Core_Buffered_File:
		return v.pos, nil
	case Core_Overlay:
		return v.pos, nil
	case Core_Fork_File:
		return v.pos, nil
	}
	return 0, .Invalid_Database
}

core_flush :: proc(c: ^Core) -> Error {
	switch &v in c {
	case Core_Memory:
		return nil
	case Core_File:
		return os.flush(v.file)
	case Core_Buffered_File:
		_buffered_flush(&v, refresh_mmap = true) or_return
		return os.flush(v.file.file)
	case Core_Overlay:
		return nil
	case Core_Fork_File:
		if v.read_only {
			return nil
		}
		return core_flush(v.delta)
	}
	return .Invalid_Database
}

core_sync :: proc(c: ^Core) -> Error {
	switch &v in c {
	case Core_Memory:
		return nil
	case Core_File:
		if !v.fsync {
			return nil
		}
		return os.sync(v.file)
	case Core_Buffered_File:
		_buffered_flush(&v, refresh_mmap = true) or_return
		if !v.file.fsync {
			return nil
		}
		return os.sync(v.file.file)
	case Core_Overlay:
		return nil
	case Core_Fork_File:
		if v.read_only {
			return nil
		}
		return core_sync(v.delta)
	}
	return .Invalid_Database
}

core_set_length :: proc(c: ^Core, new_len: i64) -> Error {
	if new_len < 0 {
		return .Expected_Unsigned_Long
	}
	switch &v in c {
	case Core_Memory:
		if new_len > i64(len(v.buf)) {
			return Xitdb_Error.Invalid_Offset
		}
		if v.vmem_reserved > 0 {
			raw_arr := (^runtime.Raw_Dynamic_Array)(&v.buf)
			raw_arr.len = int(new_len)
		} else {
			resize(&v.buf, int(new_len))
		}
		if v.pos > new_len {
			v.pos = new_len
		}
		return nil
	case Core_File:
		if v.read_only {
			// Read-only file handles ignore setLength just like Zig/Go xitdb.
			return nil
		}
		os.truncate(v.file, new_len) or_return
		pos := os.seek(v.file, 0, .Current) or_return
		if pos > new_len {
			os.seek(v.file, new_len, .Start) or_return
		}
		return nil
	case Core_Buffered_File:
		if v.file.read_only {
			return nil
		}
		buf_size := i64(len(v.memory.buf))
		if buf_size > 0 && new_len > v.memory_pos {
			// If `os.truncate` would extend the on-disk file past dirty buffered bytes,
			// write the surviving dirty prefix first so readers/crashes never observe zero-fill.
			disk_len, len_ok := v.file_len.?
			if !len_ok {
				disk_len = os.file_size(v.file.file) or_return
			}
			if disk_len < new_len {
				keep := int(min(buf_size, new_len - v.memory_pos))
				_buffered_write_to_file(&v, v.memory_pos, v.memory.buf[:keep]) or_return
				os.truncate(v.file.file, new_len) or_return
				clear(&v.memory.buf)
				v.memory_pos = new_len
				v.file_len = new_len
				_buffered_mmap_refresh(&v, new_len)
				if v.pos > new_len {
					v.pos = new_len
				}
				return nil
			}
		}
		os.truncate(v.file.file, new_len) or_return
		_buffered_mmap_refresh(&v, new_len)
		if new_len <= v.memory_pos {
			clear(&v.memory.buf)
			v.memory_pos = new_len
		} else if new_len - v.memory_pos < buf_size {
			new_buf_len := int(new_len - v.memory_pos)
			if v.memory.vmem_reserved > 0 {
				raw_arr := (^runtime.Raw_Dynamic_Array)(&v.memory.buf)
				raw_arr.len = new_buf_len
			} else {
				resize(&v.memory.buf, new_buf_len)
			}
		}
		v.file_len = new_len
		if v.pos > new_len {
			v.pos = new_len
		}
		return nil
	case Core_Overlay:
		tail_len := new_len - v.base_size
		if tail_len < 0 || tail_len > i64(len(v.tail.buf)) {
			return Xitdb_Error.Invalid_Offset
		}
		if v.tail.vmem_reserved > 0 {
			raw_arr := (^runtime.Raw_Dynamic_Array)(&v.tail.buf)
			raw_arr.len = int(tail_len)
		} else {
			resize(&v.tail.buf, int(tail_len))
		}
		if v.pos > new_len {
			v.pos = new_len
		}
		return nil
	case Core_Fork_File:
		return _fork_file_set_length(&v, new_len)
	}
	return .Invalid_Database
}

// Read up to len(p) bytes into p. Returns 0, io.Error.EOF at end of stream.
core_read :: proc(c: ^Core, p: []u8) -> (read_n: int, err: Error) {
	if len(p) == 0 {
		return 0, nil
	}
	switch &v in c {
	case Core_Memory:
		if v.pos >= i64(len(v.buf)) {
			return 0, io.Error.EOF
		}
		avail := int(i64(len(v.buf)) - v.pos)
		to_read := min(len(p), avail)
		copy(p[:to_read], v.buf[int(v.pos):int(v.pos) + to_read])
		v.pos += i64(to_read)
		return to_read, nil
	case Core_File:
		n, r_err := os.read(v.file, p)
		if r_err == io.Error.EOF {
			return n, io.Error.EOF
		}
		return n, r_err
	case Core_Buffered_File:
		buf_len := i64(len(v.memory.buf))
		if buf_len > 0 && v.pos >= v.memory_pos && v.pos < v.memory_pos + buf_len {
			mem_off := int(v.pos - v.memory_pos)
			size := min(len(p), int(buf_len) - mem_off)
			copy(p[:size], v.memory.buf[mem_off:mem_off + size])
			v.pos += i64(size)
			return size, nil
		}
		before_buffer := buf_len > 0 && v.pos < v.memory_pos
		max_size := int(min(i64(len(p)), v.memory_pos - v.pos)) if before_buffer else len(p)
		if sl, ok := _buffered_mmap_avail_at(&v, v.pos, max_size); ok {
			copy(p[:len(sl)], sl)
			v.pos += i64(len(sl))
			return len(sl), nil
		}
		os.seek(v.file.file, v.pos, .Start) or_return
		n, r_err := os.read(v.file.file, p[:max_size])
		if before_buffer && (r_err == nil || r_err == io.Error.EOF) {
			if n == 0 && max_size > 0 {
				// A sparse write can position the buffer past the file's end;
				// the gap between disk EOF and memory_pos reads as zeroes.
				mem.zero_slice(p[:max_size])
				v.pos += i64(max_size)
				return max_size, nil
			}
			if n > 0 && r_err == io.Error.EOF {
				v.pos += i64(n)
				return n, nil
			}
		}
		v.pos += i64(n)
		if r_err == io.Error.EOF {
			return n, io.Error.EOF
		}
		return n, r_err
	case Core_Overlay:
		n, r_err := _overlay_read_at(&v, v.pos, p)
		v.pos += i64(n)
		return n, r_err
	case Core_Fork_File:
		n, r_err := _fork_file_read_at(&v, v.pos, p)
		v.pos += i64(n)
		return n, r_err
	}
	return 0, .Invalid_Database
}

// Read exactly len(p) bytes or return an error (.Unexpected_EOF on short read).
core_read_exact :: proc(c: ^Core, p: []u8) -> Error {
	if len(p) == 0 {
		return nil
	}
	#partial switch &v in c {
	case Core_Memory:
		buf_len := i64(len(v.buf))
		if v.pos < 0 || v.pos > buf_len || i64(len(p)) > buf_len - v.pos {
			v.pos = buf_len
			return Xitdb_Error.Unexpected_EOF
		}
		end_pos := v.pos + i64(len(p))
		copy(p, v.buf[int(v.pos):int(end_pos)])
		v.pos = end_pos
		return nil
	}
	total := 0
	for total < len(p) {
		n, err := core_read(c, p[total:])
		total += n
		if err != nil {
			if err == io.Error.EOF {
				if total == len(p) {
					return nil
				}
				return Xitdb_Error.Unexpected_EOF
			}
			return err
		}
		if n == 0 {
			return Xitdb_Error.Unexpected_EOF
		}
	}
	return nil
}

// Stateless positional read up to len(p) bytes at `pos` without mutating any cursor position.
core_read_at :: proc(c: ^Core, pos: i64, p: []u8) -> (read_n: int, err: Error) {
	if pos < 0 {
		return 0, Xitdb_Error.Expected_Unsigned_Long
	}
	if len(p) == 0 {
		return 0, nil
	}
	switch &v in c {
	case Core_Memory:
		if pos >= i64(len(v.buf)) {
			return 0, io.Error.EOF
		}
		avail := int(i64(len(v.buf)) - pos)
		to_read := min(len(p), avail)
		copy(p[:to_read], v.buf[int(pos):int(pos) + to_read])
		return to_read, nil
	case Core_File:
		n, r_err := os.read_at(v.file, p, pos)
		if r_err == io.Error.EOF {
			return n, io.Error.EOF
		}
		return n, r_err
	case Core_Buffered_File:
		buf_len := i64(len(v.memory.buf))
		if buf_len > 0 && pos >= v.memory_pos {
			rel_off := pos - v.memory_pos
			if rel_off < buf_len {
				mem_off := int(rel_off)
				size := min(len(p), int(buf_len) - mem_off)
				copy(p[:size], v.memory.buf[mem_off:mem_off + size])
				return size, nil
			}
		}
		before_buffer := buf_len > 0 && pos < v.memory_pos
		max_size := int(min(i64(len(p)), v.memory_pos - pos)) if before_buffer else len(p)
		if sl, ok := _buffered_mmap_avail_at(&v, pos, max_size); ok {
			copy(p[:len(sl)], sl)
			return len(sl), nil
		}
		n, r_err := os.read_at(v.file.file, p[:max_size], pos)
		if before_buffer && (r_err == nil || r_err == io.Error.EOF) {
			if n == 0 && max_size > 0 {
				// A sparse write can position the buffer past the file's end;
				// the gap between disk EOF and memory_pos reads as zeroes.
				mem.zero_slice(p[:max_size])
				return max_size, nil
			}
			if n > 0 && r_err == io.Error.EOF {
				return n, nil
			}
		}
		if r_err == io.Error.EOF {
			return n, io.Error.EOF
		}
		return n, r_err
	case Core_Overlay:
		return _overlay_read_at(&v, pos, p)
	case Core_Fork_File:
		return _fork_file_read_at(&v, pos, p)
	}
	return 0, .Invalid_Database
}

// Stateless positional read of exactly len(p) bytes at `pos` without mutating any cursor position.
core_read_exact_at :: proc(c: ^Core, pos: i64, p: []u8) -> Error {
	if pos < 0 {
		return Xitdb_Error.Expected_Unsigned_Long
	}
	if len(p) == 0 {
		return nil
	}
	#partial switch &v in c {
	case Core_Memory:
		buf_len := i64(len(v.buf))
		if pos > buf_len || i64(len(p)) > buf_len - pos {
			return Xitdb_Error.Unexpected_EOF
		}
		end_pos := pos + i64(len(p))
		copy(p, v.buf[int(pos):int(end_pos)])
		return nil
	case Core_Buffered_File:
		buf_len := i64(len(v.memory.buf))
		if buf_len > 0 && pos >= v.memory_pos {
			rel_off := pos - v.memory_pos
			if rel_off < buf_len && i64(len(p)) <= buf_len - rel_off {
				mem_off := int(rel_off)
				copy(p, v.memory.buf[mem_off : mem_off + len(p)])
				return nil
			}
		}
		if sl, ok := _buffered_mmap_slice_at(&v, pos, i64(len(p))); ok {
			copy(p, sl)
			return nil
		}
	}
	total := 0
	for total < len(p) {
		if pos > max(i64) - i64(total) {
			return Xitdb_Error.Unexpected_EOF
		}
		n, err := core_read_at(c, pos + i64(total), p[total:])
		total += n
		if err != nil {
			if err == io.Error.EOF {
				if total == len(p) {
					return nil
				}
				return Xitdb_Error.Unexpected_EOF
			}
			return err
		}
		if n == 0 {
			return Xitdb_Error.Unexpected_EOF
		}
	}
	return nil
}

// Stateless positional read of up to len(p) bytes at `pos` into `p`. Reaching EOF before len(p)
// returns the subslice `p[:total]` read without error (matching Zig's readSliceShort).
core_read_short_at :: proc(c: ^Core, pos: i64, p: []u8) -> (block: []u8, err: Error) {
	if pos < 0 {
		return nil, Xitdb_Error.Expected_Unsigned_Long
	}
	if len(p) == 0 {
		return p[:0], nil
	}
	#partial switch &v in c {
	case Core_Memory:
		if pos >= i64(len(v.buf)) {
			return p[:0], nil
		}
		avail := min(len(p), len(v.buf) - int(pos))
		copy(p[:avail], v.buf[int(pos) : int(pos) + avail])
		return p[:avail], nil
	case Core_Buffered_File:
		buf_len := i64(len(v.memory.buf))
		if buf_len > 0 && pos >= v.memory_pos {
			rel_off := pos - v.memory_pos
			if rel_off < buf_len && i64(len(p)) <= buf_len - rel_off {
				mem_off := int(rel_off)
				copy(p, v.memory.buf[mem_off : mem_off + len(p)])
				return p, nil
			}
		}
		if sl, ok := _buffered_mmap_slice_at(&v, pos, i64(len(p))); ok {
			copy(p, sl)
			return p, nil
		}
	}
	total := 0
	for total < len(p) {
		if pos > max(i64) - i64(total) {
			return p[:total], nil
		}
		n, r_err := core_read_at(c, pos + i64(total), p[total:])
		total += n
		if r_err != nil {
			if r_err == io.Error.EOF {
				return p[:total], nil
			}
			return nil, r_err
		}
		if n == 0 {
			return p[:total], nil
		}
	}
	return p[:total], nil
}

// Returns a zero-copy slice of up to `len(buf)` bytes at `pos` when backed by memory,
// or reads up to `len(buf)` bytes into `buf` in a single short read when backed by a file.
core_read_block_at :: #force_inline proc(c: ^Core, pos: i64, buf: []u8) -> (block: []u8, err: Error) {
	if pos < 0 {
		return nil, Xitdb_Error.Expected_Unsigned_Long
	}
	#partial switch &v in c {
	case Core_Memory:
		if pos >= i64(len(v.buf)) {
			return nil, nil
		}
		avail := min(len(buf), len(v.buf) - int(pos))
		return v.buf[int(pos) : int(pos) + avail], nil
	case Core_Buffered_File:
		buf_len := i64(len(v.memory.buf))
		if buf_len > 0 && pos >= v.memory_pos {
			rel_off := pos - v.memory_pos
			if rel_off < buf_len && i64(len(buf)) <= buf_len - rel_off {
				mem_off := int(rel_off)
				return v.memory.buf[mem_off : mem_off + len(buf)], nil
			}
		}
		if sl, ok := _buffered_mmap_slice_at(&v, pos, i64(len(buf))); ok {
			return sl, nil
		}
	}
	return core_read_short_at(c, pos, buf)
}

// Write all bytes of `p` to `c`.
@(private)
_memory_reserve :: #force_inline proc(m: ^Core_Memory, want_cap: int) -> Error {
	if want_cap <= cap(m.buf) {
		return nil
	}
	if max_sz, ok := m.max_size.?; ok && i64(want_cap) > max_sz {
		return Xitdb_Error.Write_Failed
	}
	if m.vmem_reserved > 0 {
		if want_cap > m.vmem_reserved {
			return Xitdb_Error.Write_Failed
		}
		raw_arr := (^runtime.Raw_Dynamic_Array)(&m.buf)
		cur_cap := raw_arr.cap
		new_cap := max(cur_cap * 2, want_cap, 65536)
		new_cap = min(_vmem_align_page(new_cap), m.vmem_reserved)
		commit_ptr := rawptr(uintptr(raw_arr.data) + uintptr(cur_cap))
		commit_size := uint(new_cap - cur_cap)
		if c_err := vmem.commit(commit_ptr, commit_size); c_err != .None {
			return Xitdb_Error.Write_Failed
		}
		raw_arr.cap = new_cap
		return nil
	}
	if alloc_err := reserve(&m.buf, want_cap); alloc_err != nil {
		return Xitdb_Error.Write_Failed
	}
	return nil
}

@(private)
_memory_resize :: #force_inline proc(m: ^Core_Memory, end_pos: int) -> Error {
	if end_pos > len(m.buf) {
		if max_sz, ok := m.max_size.?; ok && i64(end_pos) > max_sz {
			return Xitdb_Error.Write_Failed
		}
		if m.vmem_reserved > 0 {
			if end_pos > cap(m.buf) {
				_memory_reserve(m, end_pos) or_return
			}
			raw_arr := (^runtime.Raw_Dynamic_Array)(&m.buf)
			raw_arr.len = end_pos
			return nil
		}
		if alloc_err := resize(&m.buf, end_pos); alloc_err != nil {
			return Xitdb_Error.Write_Failed
		}
	}
	return nil
}

core_write_all :: proc(c: ^Core, p: []u8) -> Error {
	if len(p) == 0 {
		return nil
	}
	switch &v in c {
	case Core_Memory:
		end_pos := int(v.pos) + len(p)
		_memory_resize(&v, end_pos) or_return
		copy(v.buf[int(v.pos):end_pos], p)
		v.pos = i64(end_pos)
		return nil
	case Core_File:
		written := 0
		for written < len(p) {
			n := os.write(v.file, p[written:]) or_return
			if n == 0 {
				return io.Error.Short_Write
			}
			written += n
		}
		return nil
	case Core_Buffered_File:
		n := i64(len(p))
		buf_size := i64(len(v.memory.buf))
		if buf_size == 0 {
			v.memory_pos = v.pos
		} else if v.pos > v.memory_pos + buf_size ||
		          (v.pos >= v.memory_pos && v.pos - v.memory_pos + n > v.memory_max_size) {
			_buffered_flush(&v, refresh_mmap = false) or_return
			v.memory_pos = v.pos
		}
		if v.pos >= v.memory_pos && v.pos - v.memory_pos + n <= v.memory_max_size {
			fl: i64
			if existing_fl, ok := v.file_len.?; ok {
				fl = existing_fl
			} else {
				fl = os.file_size(v.file.file) or_return
			}
			rel_off := int(v.pos - v.memory_pos)
			end_off := rel_off + len(p)
			_memory_resize(&v.memory, end_off) or_return
			v.file_len = fl
			copy(v.memory.buf[rel_off:end_off], p)
		} else {
			if v.pos < v.memory_pos + i64(len(v.memory.buf)) && v.pos + n > v.memory_pos {
				_buffered_flush(&v, refresh_mmap = false) or_return
			}
			if _, ok := v.file_len.?; !ok {
				v.file_len = os.file_size(v.file.file) or_return
			}
			_buffered_write_to_file(&v, v.pos, p) or_return
		}
		v.pos += n
		return nil
	case Core_Overlay:
		_overlay_write_at(&v, v.pos, p) or_return
		v.pos += i64(len(p))
		return nil
	case Core_Fork_File:
		_fork_file_write_at(&v, v.pos, p) or_return
		v.pos += i64(len(p))
		return nil
	}
	return .Invalid_Database
}

// Returns a read-only slice of `n` bytes at `pos` when backed by an in-memory buffer,
// or `(nil, false, nil)` when file I/O is required.
core_slice_at :: #force_inline proc(c: ^Core, pos: i64, n: int) -> (slice: []u8, in_mem: bool, err: Error) {
	if pos < 0 || n < 0 {
		return nil, true, Xitdb_Error.Unexpected_EOF
	}
	#partial switch &v in c {
	case Core_Memory:
		buf_len := i64(len(v.buf))
		if pos > buf_len || i64(n) > buf_len - pos {
			return nil, true, Xitdb_Error.Unexpected_EOF
		}
		p := int(pos)
		return v.buf[p : p + n], true, nil
	case Core_Buffered_File:
		buf_len := i64(len(v.memory.buf))
		if buf_len > 0 && pos >= v.memory_pos && pos <= v.memory_pos + buf_len && i64(n) <= (v.memory_pos + buf_len) - pos {
			mem_off := int(pos - v.memory_pos)
			return v.memory.buf[mem_off : mem_off + n], true, nil
		}
		if sl, ok := _buffered_mmap_slice_at(&v, pos, i64(n)); ok {
			return sl, true, nil
		}
	case Core_Overlay:
		return _overlay_slice_at(&v, pos, n)
	case Core_Fork_File:
		return _fork_file_slice_at(&v, pos, n)
	}
	return nil, false, nil
}

core_read_byte :: proc(c: ^Core) -> (v: u8, err: Error) {
	b: [1]u8 = ---
	core_read_exact(c, b[:]) or_return
	return b[0], nil
}

core_write_byte :: proc(c: ^Core, v: u8) -> Error {
	b := [1]u8{v}
	return core_write_all(c, b[:])
}

core_read_u16 :: proc(c: ^Core) -> (v: u16, err: Error) {
	b: [2]u8 = ---
	core_read_exact(c, b[:]) or_return
	return endian.unchecked_get_u16be(b[:]), nil
}

core_write_u16 :: proc(c: ^Core, v: u16) -> Error {
	b: [2]u8 = ---
	endian.unchecked_put_u16be(b[:], v)
	return core_write_all(c, b[:])
}

core_read_u32 :: proc(c: ^Core) -> (v: u32, err: Error) {
	b: [4]u8 = ---
	core_read_exact(c, b[:]) or_return
	return endian.unchecked_get_u32be(b[:]), nil
}

core_write_u32 :: proc(c: ^Core, v: u32) -> Error {
	b: [4]u8 = ---
	endian.unchecked_put_u32be(b[:], v)
	return core_write_all(c, b[:])
}

core_read_long :: #force_inline proc(c: ^Core) -> (res: i64, err: Error) {
	res = core_read_i64(c) or_return
	if res < 0 {
		return 0, Xitdb_Error.Expected_Unsigned_Long
	}
	return res, nil
}

core_write_long :: #force_inline proc(c: ^Core, v: i64) -> Error {
	if v < 0 {
		return Xitdb_Error.Expected_Unsigned_Long
	}
	return core_write_i64(c, v)
}

core_read_i64 :: #force_inline proc(c: ^Core) -> (res: i64, err: Error) {
	#partial switch &v in c {
	case Core_Memory:
		buf_len := i64(len(v.buf))
		if v.pos < 0 || v.pos > buf_len || 8 > buf_len - v.pos {
			v.pos = buf_len
			return 0, Xitdb_Error.Unexpected_EOF
		}
		end_pos := v.pos + 8
		res = i64(endian.unchecked_get_u64be(v.buf[int(v.pos):int(end_pos)]))
		v.pos = end_pos
		return res, nil
	case Core_Buffered_File:
		buf_len := i64(len(v.memory.buf))
		mem_end := v.memory_pos + buf_len
		if buf_len > 0 && v.pos >= v.memory_pos && v.pos <= mem_end && 8 <= mem_end - v.pos {
			mem_off := int(v.pos - v.memory_pos)
			res = i64(endian.unchecked_get_u64be(v.memory.buf[mem_off : mem_off + 8]))
			v.pos += 8
			return res, nil
		}
		if sl, ok := _buffered_mmap_slice_at(&v, v.pos, 8); ok {
			res = i64(endian.unchecked_get_u64be(sl))
			v.pos += 8
			return res, nil
		}
	}
	b: [8]u8 = ---
	core_read_exact(c, b[:]) or_return
	return i64(endian.unchecked_get_u64be(b[:])), nil
}

core_write_i64 :: #force_inline proc(c: ^Core, v: i64) -> Error {
	#partial switch &m in c {
	case Core_Memory:
		pos := int(m.pos)
		end_pos := pos + 8
		_memory_resize(&m, end_pos) or_return
		endian.unchecked_put_u64be(m.buf[pos:end_pos], u64(v))
		m.pos = i64(end_pos)
		return nil
	}
	b: [8]u8 = ---
	endian.unchecked_put_u64be(b[:], u64(v))
	return core_write_all(c, b[:])
}

core_read_slot_raw :: #force_inline proc(c: ^Core) -> (s: Slot, err: Error) {
	#partial switch &v in c {
	case Core_Memory:
		buf_len := i64(len(v.buf))
		if v.pos < 0 || v.pos > buf_len || SLOT_LENGTH > buf_len - v.pos {
			v.pos = buf_len
			return {}, Xitdb_Error.Unexpected_EOF
		}
		end_pos := v.pos + SLOT_LENGTH
		s = slot_from_slice_raw(v.buf[int(v.pos):int(end_pos)])
		v.pos = end_pos
		return s, nil
	case Core_Buffered_File:
		buf_len := i64(len(v.memory.buf))
		mem_end := v.memory_pos + buf_len
		if buf_len > 0 && v.pos >= v.memory_pos && v.pos <= mem_end && SLOT_LENGTH <= mem_end - v.pos {
			mem_off := int(v.pos - v.memory_pos)
			s = slot_from_slice_raw(v.memory.buf[mem_off : mem_off + SLOT_LENGTH])
			v.pos += SLOT_LENGTH
			return s, nil
		}
		if sl, ok := _buffered_mmap_slice_at(&v, v.pos, SLOT_LENGTH); ok {
			s = slot_from_slice_raw(sl)
			v.pos += SLOT_LENGTH
			return s, nil
		}
	}
	buf: [SLOT_LENGTH]u8 = ---
	core_read_exact(c, buf[:]) or_return
	return slot_from_bytes_raw(buf), nil
}

core_read_slot :: #force_inline proc(c: ^Core) -> (s: Slot, err: Error) {
	s = core_read_slot_raw(c) or_return
	tag_validate(s.tag) or_return
	return s, nil
}

core_write_slot :: #force_inline proc(c: ^Core, s: Slot) -> Error {
	#partial switch &v in c {
	case Core_Memory:
		pos := int(v.pos)
		end_pos := pos + SLOT_LENGTH
		_memory_resize(&v, end_pos) or_return
		full_bit := u8(0x80) if s.full else u8(0)
		v.buf[pos] = full_bit | (u8(s.tag) & 0x7f)
		endian.unchecked_put_u64be(v.buf[pos + 1 : end_pos], u64(s.value))
		v.pos = i64(end_pos)
		return nil
	}
	buf := slot_to_bytes(s)
	return core_write_all(c, buf[:])
}

core_read_byte_at :: #force_inline proc(c: ^Core, pos: i64) -> (v: u8, err: Error) {
	if pos < 0 {
		return 0, Xitdb_Error.Expected_Unsigned_Long
	}
	#partial switch &m in c {
	case Core_Memory:
		if pos >= i64(len(m.buf)) {
			return 0, Xitdb_Error.Unexpected_EOF
		}
		return m.buf[int(pos)], nil
	case Core_Buffered_File:
		buf_len := i64(len(m.memory.buf))
		if buf_len > 0 && pos >= m.memory_pos && pos < m.memory_pos + buf_len {
			return m.memory.buf[int(pos - m.memory_pos)], nil
		}
		if sl, ok := _buffered_mmap_slice_at(&m, pos, 1); ok {
			return sl[0], nil
		}
	}
	b: [1]u8 = ---
	core_read_exact_at(c, pos, b[:]) or_return
	return b[0], nil
}

core_read_u16_at :: #force_inline proc(c: ^Core, pos: i64) -> (v: u16, err: Error) {
	b: [2]u8 = ---
	core_read_exact_at(c, pos, b[:]) or_return
	return endian.unchecked_get_u16be(b[:]), nil
}

core_read_u32_at :: #force_inline proc(c: ^Core, pos: i64) -> (v: u32, err: Error) {
	b: [4]u8 = ---
	core_read_exact_at(c, pos, b[:]) or_return
	return endian.unchecked_get_u32be(b[:]), nil
}

core_read_i64_at :: #force_inline proc(c: ^Core, pos: i64) -> (res: i64, err: Error) {
	if pos < 0 {
		return 0, Xitdb_Error.Expected_Unsigned_Long
	}
	#partial switch &v in c {
	case Core_Memory:
		buf_len := i64(len(v.buf))
		if pos > buf_len || 8 > buf_len - pos {
			return 0, Xitdb_Error.Unexpected_EOF
		}
		end_pos := pos + 8
		return i64(endian.unchecked_get_u64be(v.buf[int(pos):int(end_pos)])), nil
	case Core_Buffered_File:
		buf_len := i64(len(v.memory.buf))
		mem_end := v.memory_pos + buf_len
		if buf_len > 0 && pos >= v.memory_pos && pos <= mem_end && 8 <= mem_end - pos {
			mem_off := int(pos - v.memory_pos)
			return i64(endian.unchecked_get_u64be(v.memory.buf[mem_off : mem_off + 8])), nil
		}
		if sl, ok := _buffered_mmap_slice_at(&v, pos, 8); ok {
			return i64(endian.unchecked_get_u64be(sl)), nil
		}
	}
	b: [8]u8 = ---
	core_read_exact_at(c, pos, b[:]) or_return
	return i64(endian.unchecked_get_u64be(b[:])), nil
}

core_read_long_at :: #force_inline proc(c: ^Core, pos: i64) -> (res: i64, err: Error) {
	res = core_read_i64_at(c, pos) or_return
	if res < 0 {
		return 0, Xitdb_Error.Expected_Unsigned_Long
	}
	return res, nil
}

core_read_slot_raw_at :: #force_inline proc(c: ^Core, pos: i64) -> (s: Slot, err: Error) {
	if pos < 0 {
		return {}, Xitdb_Error.Expected_Unsigned_Long
	}
	#partial switch &v in c {
	case Core_Memory:
		buf_len := i64(len(v.buf))
		if pos > buf_len || SLOT_LENGTH > buf_len - pos {
			return {}, Xitdb_Error.Unexpected_EOF
		}
		end_pos := pos + SLOT_LENGTH
		return slot_from_slice_raw(v.buf[int(pos):int(end_pos)]), nil
	case Core_Buffered_File:
		buf_len := i64(len(v.memory.buf))
		mem_end := v.memory_pos + buf_len
		if buf_len > 0 && pos >= v.memory_pos && pos <= mem_end && SLOT_LENGTH <= mem_end - pos {
			mem_off := int(pos - v.memory_pos)
			return slot_from_slice_raw(v.memory.buf[mem_off : mem_off + SLOT_LENGTH]), nil
		}
		if sl, ok := _buffered_mmap_slice_at(&v, pos, SLOT_LENGTH); ok {
			return slot_from_slice_raw(sl), nil
		}
	}
	buf: [SLOT_LENGTH]u8 = ---
	core_read_exact_at(c, pos, buf[:]) or_return
	return slot_from_bytes_raw(buf), nil
}

core_read_slot_at :: #force_inline proc(c: ^Core, pos: i64) -> (s: Slot, err: Error) {
	s = core_read_slot_raw_at(c, pos) or_return
	tag_validate(s.tag) or_return
	return s, nil
}

