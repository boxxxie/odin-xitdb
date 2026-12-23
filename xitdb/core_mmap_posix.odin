#+build linux, darwin, freebsd, netbsd
package xitdb

import "core:c"
import "core:os"
import "core:sys/posix"

// Maps `[offset, offset + length)` of `f` read-only with `MAP_SHARED` so committed reads
// bypass `os.read_at` syscalls while staying coherent with in-place writes to `f`.
// Returns `(nil, 0)` on invalid input or `mmap` failure so callers fall back to `os.read_at`.
@(private)
_core_mmap_read_only :: proc(f: ^os.File, offset: i64, length: i64) -> (data: [^]u8, mapped_len: i64) {
	if f == nil || offset < 0 || length <= 0 || offset > max(i64) - length {
		return nil, 0
	}
	if length > i64(max(int)) || u64(length) > u64(max(c.size_t)) {
		return nil, 0
	}
	raw_fd := os.fd(f)
	if int(raw_fd) < 0 {
		return nil, 0
	}
	ptr := posix.mmap(nil, c.size_t(length), {.READ}, {.SHARED}, posix.FD(raw_fd), posix.off_t(offset))
	if ptr == nil || uintptr(ptr) == ~uintptr(0) {
		return nil, 0
	}
	return cast([^]u8)ptr, length
}

@(private)
_core_munmap :: proc(data: [^]u8, length: i64) {
	if data == nil || length <= 0 {
		return
	}
	_ = posix.munmap(rawptr(data), c.size_t(length))
}
