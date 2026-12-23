#+build !linux
#+build !darwin
#+build !freebsd
#+build !openbsd
#+build !netbsd
package xitdb

import "core:os"

@(private)
_core_mmap_read_only :: proc(_: ^os.File, _: i64) -> (data: [^]u8, mapped_len: i64) {
	return nil, 0
}

@(private)
_core_munmap :: proc(_: [^]u8, _: i64) {}
