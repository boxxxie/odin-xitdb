package xitdb

import "base:runtime"
import "core:encoding/endian"
import "core:io"
import "core:math/rand"
import "core:os"
import "core:path/filepath"
import "core:strings"

FORK_MAGIC          :: [3]u8{'x', 'i', 'f'}
FORK_FORMAT_VERSION :: u8(1)
FORK_PREFIX_OFFSET  :: i64(32)
FORK_PREFIX_MAX_LEN :: i64(64)
FORK_PATH_OFFSET    :: i64(96)
FORK_MAX_PATH_LEN   :: i64(4096)
FORK_TAIL_ALIGN     :: i64(64)
FORK_MAX_DEPTH      :: 16

// Fork_File_Info describes a persistent `"xif"` fork file's header metadata.
Fork_File_Info :: struct {
	version:      u8,
	tail_offset:  i64,
	base_size:    i64,
	base_file_id: u64,
	prefix_len:   i64,
	base_path:    string,
}

// Core_Fork_File is a persistent, zero-copy copy-on-write file backed by an
// immutable read-only parent `.xit` (or chained `.xif`) file frozen at `base_size`.
//
// Invariant (SIGBUS safety): parent files are opened unlocked with a read-only
// `mmap` covering `[0, base_size)`. External processes/handles must never truncate
// or rewrite an active parent inode in place (only append-only commits or atomic
// temp+rename replacement to a new inode are safe).
//
// On-disk `"xif"` v1 header layout:
//   0..3        magic = {'x', 'i', 'f'}
//   3           fork_version = 1
//   4..8        tail_offset (u32 BE, aligned to 64 bytes)
//   8..16       base_size (i64 BE, parent committed_size at fork creation)
//   16..24      base_file_id (u64 BE, parent Header.file_id)
//   24..28      prefix_len (u32 BE, min(64, base_size), >= 32)
//   28..32      base_path_len (u32 BE, 1..4096)
//   32..96      logical_prefix[64] (mutable copy of logical [0..prefix_len))
//   96..96+L    base_path (UTF-8, absolute or relative to fork directory)
//   96+L..T     zero padding up to tail_offset T
//   T..EOF      append-only delta tail (logical base_size + k <-> physical T + k)
Core_Fork_File :: struct {
	base:           ^Core,
	delta:          ^Core,
	base_size:      i64,
	base_file_id:   u64,
	prefix_len:     i64,
	tail_offset:    i64,
	logical_prefix: [FORK_PREFIX_MAX_LEN]u8,
	base_mmap_data: [^]u8,
	base_mmap_len:  i64,
	pos:            i64,
	read_only:      bool,
	allocator:      runtime.Allocator,
}

@(private)
_fork_align_up :: #force_inline proc(n: i64, align: i64) -> i64 {
	return ((n + align - 1) / align) * align
}

@(private)
_is_fork_magic :: #force_inline proc(hdr: []u8) -> bool {
	return len(hdr) >= 3 && hdr[0] == FORK_MAGIC[0] && hdr[1] == FORK_MAGIC[1] && hdr[2] == FORK_MAGIC[2]
}

@(private)
_fork_peek_magic :: proc(f: ^os.File) -> (is_fork: bool, err: Error) {
	if f == nil {
		return false, nil
	}
	fsize, sz_err := os.file_size(f)
	if sz_err != nil {
		return false, sz_err
	}
	if fsize < 4 {
		return false, nil
	}
	buf: [4]u8
	n, r_err := os.read_at(f, buf[:], 0)
	if r_err != nil && r_err != io.Error.EOF {
		return false, r_err
	}
	return n >= 3 && _is_fork_magic(buf[:n]), nil
}

@(private)
_fork_abs_path :: proc(path: string, allocator: runtime.Allocator) -> (abs_path: string, err: Error) {
	if filepath.is_abs(path) {
		cleaned, c_err := filepath.clean(path, allocator)
		if c_err != nil {
			return "", Xitdb_Error.Write_Failed
		}
		return cleaned, nil
	}
	cwd, cwd_err := os.get_working_directory(allocator)
	if cwd_err != nil {
		return "", cwd_err
	}
	defer delete(cwd, allocator)
	joined, j_err := filepath.join({cwd, path}, allocator)
	if j_err != nil {
		return "", Xitdb_Error.Write_Failed
	}
	defer delete(joined, allocator)
	cleaned, c_err := filepath.clean(joined, allocator)
	if c_err != nil {
		return "", Xitdb_Error.Write_Failed
	}
	return cleaned, nil
}

@(private)
_fork_resolve_base_path :: proc(fork_path: string, stored_path: string, allocator: runtime.Allocator) -> (resolved: string, err: Error) {
	if filepath.is_abs(stored_path) {
		return strings.clone(stored_path, allocator), nil
	}
	fork_dir := filepath.dir(fork_path)
	joined, j_err := filepath.join({fork_dir, stored_path}, allocator)
	if j_err != nil {
		return "", Xitdb_Error.Invalid_Database
	}
	return joined, nil
}

@(private)
_fork_read_header_from_file :: proc(f: ^os.File, allocator: runtime.Allocator) -> (info: Fork_File_Info, prefix: [FORK_PREFIX_MAX_LEN]u8, err: Error) {
	fsize := os.file_size(f) or_return
	if fsize < FORK_PATH_OFFSET {
		return {}, {}, Xitdb_Error.Invalid_Database
	}
	fixed: [FORK_PATH_OFFSET]u8
	n, r_err := os.read_at(f, fixed[:], 0)
	if r_err != nil && r_err != io.Error.EOF {
		return {}, {}, r_err
	}
	if n != int(FORK_PATH_OFFSET) {
		return {}, {}, Xitdb_Error.Invalid_Database
	}
	if !_is_fork_magic(fixed[:3]) {
		return {}, {}, Xitdb_Error.Invalid_Database
	}
	if fixed[3] != FORK_FORMAT_VERSION {
		return {}, {}, Xitdb_Error.Invalid_Version
	}

	tail_offset := i64(endian.unchecked_get_u32be(fixed[4:8]))
	base_size := i64(endian.unchecked_get_u64be(fixed[8:16]))
	base_file_id := endian.unchecked_get_u64be(fixed[16:24])
	prefix_len := i64(endian.unchecked_get_u32be(fixed[24:28]))
	path_len := i64(endian.unchecked_get_u32be(fixed[28:32]))

	if base_size <= 0 || prefix_len < 32 || prefix_len > FORK_PREFIX_MAX_LEN || prefix_len > base_size {
		return {}, {}, Xitdb_Error.Invalid_Database
	}
	if path_len <= 0 || path_len > FORK_MAX_PATH_LEN {
		return {}, {}, Xitdb_Error.Invalid_Database
	}
	if tail_offset < FORK_PATH_OFFSET + path_len || fsize < tail_offset {
		return {}, {}, Xitdb_Error.Invalid_Database
	}

	copy(prefix[:], fixed[FORK_PREFIX_OFFSET : FORK_PREFIX_OFFSET + FORK_PREFIX_MAX_LEN])

	// Validate the embedded logical xitdb header and ensure file_id matches base_file_id.
	hdr_fixed: [HEADER_LENGTH]u8
	copy(hdr_fixed[:], prefix[:HEADER_LENGTH])
	var_hdr := header_from_bytes(hdr_fixed)
	header_validate(var_hdr) or_return
	if prefix_len < database_file_size_start(var_hdr.version) + 8 {
		return {}, {}, Xitdb_Error.Invalid_Database
	}
	if var_hdr.file_id != base_file_id {
		return {}, {}, Xitdb_Error.Fork_Base_Mismatch
	}

	path_buf, alloc_err := make([]u8, int(path_len), allocator)
	if alloc_err != nil {
		return {}, {}, Xitdb_Error.Write_Failed
	}
	pn, pr_err := os.read_at(f, path_buf, FORK_PATH_OFFSET)
	if (pr_err != nil && pr_err != io.Error.EOF) || pn != int(path_len) {
		delete(path_buf, allocator)
		return {}, {}, Xitdb_Error.Invalid_Database
	}

	return Fork_File_Info{
		version      = fixed[3],
		tail_offset  = tail_offset,
		base_size    = base_size,
		base_file_id = base_file_id,
		prefix_len   = prefix_len,
		base_path    = string(path_buf),
	}, prefix, nil
}

// Inspects `path` to determine if it is a persistent `"xif"` fork file and parses its metadata.
// When `is_fork == true`, the caller owns `info.base_path` (allocated with `allocator`).
core_fork_file_info :: proc(path: string, allocator := context.allocator) -> (info: Fork_File_Info, is_fork: bool, err: Error) {
	f, o_err := os.open(path, {.Read})
	if o_err != nil {
		return {}, false, o_err
	}
	defer _ = os.close(f)

	fork_hit := _fork_peek_magic(f) or_return
	if !fork_hit {
		return {}, false, nil
	}
	parsed, _, p_err := _fork_read_header_from_file(f, allocator)
	if p_err != nil {
		return {}, true, p_err
	}
	return parsed, true, nil
}

// Creates a persistent zero-copy `"xif"` fork file at `fork_path` referencing the committed
// snapshot of `base_path`. The parent file is opened strictly read-only without locking.
//
// Callers must ensure active parent inodes are never truncated in place while forks are open.
core_fork_file_create :: proc(
	base_path: string,
	fork_path: string,
	overwrite := false,
	relative := false,
	allocator := context.allocator,
) -> Error {
	if len(base_path) == 0 || len(fork_path) == 0 {
		return Xitdb_Error.Invalid_Database
	}

	abs_base := _fork_abs_path(base_path, allocator) or_return
	defer delete(abs_base, allocator)

	abs_fork := _fork_abs_path(fork_path, allocator) or_return
	defer delete(abs_fork, allocator)

	if abs_base == abs_fork {
		return Xitdb_Error.Target_Not_Empty
	}
	if bfi, b_err := os.stat(abs_base, allocator); b_err == nil {
		defer os.file_info_delete(bfi, allocator)
		if ffi, f_err := os.stat(abs_fork, allocator); f_err == nil {
			defer os.file_info_delete(ffi, allocator)
			if os.same_file(bfi, ffi) {
				return Xitdb_Error.Target_Not_Empty
			}
		}
	}

	if !overwrite && os.exists(fork_path) {
		return Xitdb_Error.Target_Not_Empty
	}

	// The new fork sits at depth 0 on open, so its parent opens at depth 1.
	base_core := _core_file_open_depth(base_path, {.Read}, fsync = false, lock = false, depth = 1, allocator = allocator) or_return
	defer _ = core_destroy(&base_core, close_file = true)

	probe_db := Database{core = &base_core}
	hdr := database_read_and_validate_header(&probe_db) or_return
	probe_db.header = hdr
	root_hdr := database_read_root_header(&probe_db) or_return
	base_size := root_hdr.file_size
	fs_off := int(database_file_size_start(hdr.version))
	if base_size < i64(fs_off + 8) {
		return Xitdb_Error.Invalid_Database
	}

	prefix_len := min(FORK_PREFIX_MAX_LEN, base_size)
	prefix: [FORK_PREFIX_MAX_LEN]u8
	core_read_exact_at(&base_core, 0, prefix[:int(prefix_len)]) or_return
	// Stamp exact committed base_size into the fork's mutable root header copy.
	endian.unchecked_put_u64be(prefix[fs_off : fs_off + 8], u64(base_size))
	// Re-validate header + trailer consistency against the snapshot read.
	if _, tr_err := database_read_root_trailer(&probe_db, base_size); tr_err != nil {
		return Xitdb_Error.Invalid_Database
	}

	stored_path := abs_base
	rel_buf := ""
	defer if len(rel_buf) > 0 { delete(rel_buf, allocator) }
	if relative {
		fork_dir := filepath.dir(abs_fork)
		rel, r_err := filepath.rel(fork_dir, abs_base, allocator)
		if r_err != nil {
			return Xitdb_Error.Invalid_Database
		}
		rel_buf = rel
		stored_path = rel_buf
	}

	if len(stored_path) == 0 || i64(len(stored_path)) > FORK_MAX_PATH_LEN {
		return Xitdb_Error.Invalid_Database
	}

	tail_offset := _fork_align_up(FORK_PATH_OFFSET + i64(len(stored_path)), FORK_TAIL_ALIGN)
	hdr_buf, h_alloc_err := make([]u8, int(tail_offset), allocator)
	if h_alloc_err != nil {
		return Xitdb_Error.Write_Failed
	}
	defer delete(hdr_buf, allocator)

	magic := FORK_MAGIC
	copy(hdr_buf[0:3], magic[:])
	hdr_buf[3] = FORK_FORMAT_VERSION
	endian.unchecked_put_u32be(hdr_buf[4:8], u32(tail_offset))
	endian.unchecked_put_u64be(hdr_buf[8:16], u64(base_size))
	endian.unchecked_put_u64be(hdr_buf[16:24], hdr.file_id)
	endian.unchecked_put_u32be(hdr_buf[24:28], u32(prefix_len))
	endian.unchecked_put_u32be(hdr_buf[28:32], u32(len(stored_path)))
	copy(hdr_buf[FORK_PREFIX_OFFSET : FORK_PREFIX_OFFSET + FORK_PREFIX_MAX_LEN], prefix[:])
	copy(hdr_buf[FORK_PATH_OFFSET : FORK_PATH_OFFSET + i64(len(stored_path))], stored_path)

	// Write atomically via temp sibling + sync + publish so readers never observe a half-written header.
	rand_hex := _fork_random_hex(allocator)
	defer delete(rand_hex, allocator)
	tmp_full, tmp_err := strings.concatenate({fork_path, ".tmp.", rand_hex}, allocator)
	if tmp_err != nil {
		return Xitdb_Error.Write_Failed
	}
	defer delete(tmp_full, allocator)

	tmp_f, tf_err := os.open(tmp_full, {.Read, .Write, .Create, .Trunc}, os.Permissions_Default_File)
	if tf_err != nil {
		return tf_err
	}
	write_ok := false
	defer if !write_ok {
		if tmp_f != nil {
			_ = os.close(tmp_f)
		}
		_ = os.remove(tmp_full)
	}

	written := 0
	for written < len(hdr_buf) {
		wn, w_err := os.write(tmp_f, hdr_buf[written:])
		if w_err != nil {
			return w_err
		}
		if wn == 0 {
			return io.Error.Short_Write
		}
		written += wn
	}
	os.sync(tmp_f) or_return
	close_err := os.close(tmp_f)
	tmp_f = nil
	if close_err != nil {
		return close_err
	}
	write_ok = true

	if pub_err := _fork_publish_file(tmp_full, fork_path, overwrite); pub_err != nil {
		_ = os.remove(tmp_full)
		return pub_err
	}
	return nil
}

@(private)
_fork_publish_file :: proc(tmp_full: string, fork_path: string, overwrite: bool) -> Error {
	if overwrite {
		return os.rename(tmp_full, fork_path)
	}
	when ODIN_OS != .Windows {
		// Atomic no-clobber publish: hard link fails with .Exist if fork_path was created concurrently.
		if link_err := os.link(tmp_full, fork_path); link_err != nil {
			if link_err == os.General_Error.Exist {
				return Xitdb_Error.Target_Not_Empty
			}
			return link_err
		}
		_ = os.remove(tmp_full)
		return nil
	} else {
		if os.exists(fork_path) {
			return Xitdb_Error.Target_Not_Empty
		}
		return os.rename(tmp_full, fork_path)
	}
}

@(private)
_fork_random_hex :: proc(allocator: runtime.Allocator) -> string {
	digits := "0123456789abcdef"
	v := rand.uint64()
	buf := make([]u8, 16, allocator)
	for i in 0 ..< 16 {
		buf[i] = digits[(v >> uint((15 - i) * 4)) & 0xf]
	}
	return string(buf)
}

@(private, require_results)
_core_fork_file_open_from_handle :: proc(
	f: ^os.File,
	fork_path: string,
	buffered: bool,
	buffer_size: i64,
	fsync: bool,
	read_only: bool,
	lock: bool,
	depth: int,
	allocator: runtime.Allocator,
) -> (c: Core, err: Error) {
	if depth >= FORK_MAX_DEPTH {
		return nil, Xitdb_Error.Fork_Depth_Exceeded
	}

	info, prefix, h_err := _fork_read_header_from_file(f, allocator)
	if h_err != nil {
		return nil, h_err
	}
	defer delete(info.base_path, allocator)

	resolved_base := _fork_resolve_base_path(fork_path, info.base_path, allocator) or_return
	defer delete(resolved_base, allocator)

	base_core := _core_file_open_depth(resolved_base, {.Read}, fsync = false, lock = false, depth = depth + 1, allocator = allocator) or_return
	base_ok := false
	defer if !base_ok {
		_ = core_destroy(&base_core, close_file = true)
	}

	base_len := core_length(&base_core) or_return
	if base_len < info.base_size {
		return nil, Xitdb_Error.Fork_Base_Mismatch
	}

	base_hdr_bytes: [HEADER_LENGTH]u8
	core_read_exact_at(&base_core, 0, base_hdr_bytes[:]) or_return
	base_hdr := header_from_bytes(base_hdr_bytes)
	header_validate(base_hdr) or_return
	if base_hdr.file_id != info.base_file_id {
		return nil, Xitdb_Error.Fork_Base_Mismatch
	}
	probe_base := Database{core = &base_core, header = base_hdr}
	if _, tr_err := database_read_root_trailer(&probe_base, info.base_size); tr_err != nil {
		return nil, Xitdb_Error.Fork_Base_Mismatch
	}

	base_ptr, bp_err := new(Core, allocator)
	if bp_err != nil {
		return nil, Xitdb_Error.Write_Failed
	}
	base_ptr^ = base_core
	base_ok = true
	ptr_ok := false
	defer if !ptr_ok {
		_ = core_destroy(base_ptr, close_file = true)
		free(base_ptr, allocator)
	}

	base_mmap_data: [^]u8 = nil
	base_mmap_len: i64 = 0
	#partial switch &bf in base_ptr {
	case Core_File:
		if info.base_size > 0 && bf.file != nil {
			base_mmap_data, base_mmap_len = _core_mmap_read_only(bf.file, 0, info.base_size)
		}
	}
	defer if !ptr_ok && base_mmap_data != nil {
		_core_munmap(base_mmap_data, base_mmap_len)
	}

	delta_ptr, dp_err := new(Core, allocator)
	if dp_err != nil {
		return nil, Xitdb_Error.Write_Failed
	}
	if buffered {
		delta_ptr^ = core_buffered_file_init(f, buffer_size, fsync, allocator, read_only, enable_mmap = lock && !read_only)
	} else {
		delta_ptr^ = core_file_init(f, fsync, read_only)
	}
	ptr_ok = true

	return Core_Fork_File{
		base           = base_ptr,
		delta          = delta_ptr,
		base_size      = info.base_size,
		base_file_id   = info.base_file_id,
		prefix_len     = info.prefix_len,
		tail_offset    = info.tail_offset,
		logical_prefix = prefix,
		base_mmap_data = base_mmap_data,
		base_mmap_len  = base_mmap_len,
		pos            = 0,
		read_only      = read_only,
		allocator      = allocator,
	}, nil
}

@(private)
_fork_file_destroy :: proc(ff: ^Core_Fork_File, close_file: bool) -> Error {
	if ff.base_mmap_data != nil {
		_core_munmap(ff.base_mmap_data, ff.base_mmap_len)
		ff.base_mmap_data = nil
		ff.base_mmap_len = 0
	}
	delta_err: Error = nil
	if ff.delta != nil {
		delta_err = core_destroy(ff.delta, close_file = close_file)
		free(ff.delta, ff.allocator)
		ff.delta = nil
	}
	base_err: Error = nil
	if ff.base != nil {
		base_err = core_destroy(ff.base, close_file = true)
		free(ff.base, ff.allocator)
		ff.base = nil
	}
	ff.pos = 0
	if delta_err != nil {
		return delta_err
	}
	return base_err
}

@(private)
_fork_file_refresh_prefix :: proc(ff: ^Core_Fork_File) -> Error {
	if ff.delta == nil {
		return Xitdb_Error.Invalid_Database
	}
	return core_read_exact_at(ff.delta, FORK_PREFIX_OFFSET, ff.logical_prefix[:int(ff.prefix_len)])
}

@(private)
_fork_file_length :: proc(ff: ^Core_Fork_File) -> (length: i64, err: Error) {
	delta_len := core_length(ff.delta) or_return
	if delta_len < ff.tail_offset {
		return 0, Xitdb_Error.Invalid_Database
	}
	return ff.base_size + (delta_len - ff.tail_offset), nil
}

@(private)
_fork_file_read_at :: proc(ff: ^Core_Fork_File, pos: i64, p: []u8) -> (read_n: int, err: Error) {
	if pos < 0 {
		return 0, Xitdb_Error.Expected_Unsigned_Long
	}
	length: i64 = -1
	total := 0
	cur := pos
	for total < len(p) {
		if cur < ff.prefix_len {
			chunk := int(min(i64(len(p) - total), ff.prefix_len - cur))
			if ff.read_only {
				core_read_exact_at(ff.delta, FORK_PREFIX_OFFSET + cur, p[total : total + chunk]) or_return
			} else {
				copy(p[total : total + chunk], ff.logical_prefix[int(cur) : int(cur) + chunk])
			}
			total += chunk
			cur += i64(chunk)
		} else if cur < ff.base_size {
			chunk := int(min(i64(len(p) - total), ff.base_size - cur))
			if ff.base_mmap_data != nil && cur <= ff.base_mmap_len && i64(chunk) <= ff.base_mmap_len - cur {
				cpos := int(cur)
				copy(p[total : total + chunk], ff.base_mmap_data[cpos : cpos + chunk])
			} else {
				core_read_exact_at(ff.base, cur, p[total : total + chunk]) or_return
			}
			total += chunk
			cur += i64(chunk)
		} else {
			if length < 0 {
				length = _fork_file_length(ff) or_return
			}
			if cur >= length {
				if total == 0 {
					return 0, io.Error.EOF
				}
				break
			}
			phys := ff.tail_offset + (cur - ff.base_size)
			chunk := int(min(i64(len(p) - total), length - cur))
			n, r_err := core_read_at(ff.delta, phys, p[total : total + chunk])
			total += n
			cur += i64(n)
			if r_err != nil {
				if r_err == io.Error.EOF {
					if total == len(p) || cur >= length {
						return total, nil
					}
					return total, io.Error.EOF
				}
				return total, r_err
			}
			if n == 0 {
				break
			}
		}
	}
	return total, nil
}

@(private)
_fork_file_write_at :: proc(ff: ^Core_Fork_File, pos: i64, p: []u8) -> Error {
	if ff.read_only {
		return Xitdb_Error.Write_Not_Allowed
	}
	if pos < 0 {
		return Xitdb_Error.Expected_Unsigned_Long
	}
	if len(p) == 0 {
		return nil
	}
	if pos > max(i64) - i64(len(p)) {
		return Xitdb_Error.Invalid_Offset
	}
	end := pos + i64(len(p))
	if ff.prefix_len < ff.base_size && pos < ff.base_size && end > ff.prefix_len {
		return Xitdb_Error.Write_Not_Allowed
	}
	if end > ff.base_size && (end - ff.base_size) > max(i64) - ff.tail_offset {
		return Xitdb_Error.Invalid_Offset
	}
	total := 0
	cur := pos
	for total < len(p) {
		if cur < ff.prefix_len {
			chunk := int(min(i64(len(p) - total), ff.prefix_len - cur))
			core_seek_to(ff.delta, FORK_PREFIX_OFFSET + cur) or_return
			core_write_all(ff.delta, p[total : total + chunk]) or_return
			copy(ff.logical_prefix[int(cur) : int(cur) + chunk], p[total : total + chunk])
			total += chunk
			cur += i64(chunk)
		} else if cur < ff.base_size {
			return Xitdb_Error.Write_Not_Allowed
		} else {
			phys := ff.tail_offset + (cur - ff.base_size)
			core_seek_to(ff.delta, phys) or_return
			core_write_all(ff.delta, p[total:]) or_return
			return nil
		}
	}
	return nil
}

@(private)
_fork_file_set_length :: proc(ff: ^Core_Fork_File, new_len: i64) -> Error {
	if ff.read_only {
		return nil
	}
	if new_len < ff.base_size {
		return Xitdb_Error.Write_Not_Allowed
	}
	if (new_len - ff.base_size) > max(i64) - ff.tail_offset {
		return Xitdb_Error.Invalid_Offset
	}
	phys_len := ff.tail_offset + (new_len - ff.base_size)
	core_set_length(ff.delta, phys_len) or_return
	if ff.pos > new_len {
		ff.pos = new_len
	}
	return nil
}

@(private)
_fork_file_slice_at :: proc(ff: ^Core_Fork_File, pos: i64, n: int) -> (slice: []u8, in_mem: bool, err: Error) {
	if pos < 0 || n < 0 {
		return nil, true, Xitdb_Error.Unexpected_EOF
	}
	if n == 0 {
		return nil, false, nil
	}
	if pos > max(i64) - i64(n) {
		return nil, true, Xitdb_Error.Unexpected_EOF
	}
	end := pos + i64(n)
	if end <= ff.prefix_len {
		if ff.read_only {
			return nil, false, nil
		}
		p := int(pos)
		return ff.logical_prefix[p : p + n], true, nil
	}
	if pos >= ff.prefix_len && end <= ff.base_size {
		if ff.base_mmap_data != nil && pos <= ff.base_mmap_len && i64(n) <= ff.base_mmap_len - pos {
			p := int(pos)
			return ff.base_mmap_data[p : p + n], true, nil
		}
		return core_slice_at(ff.base, pos, n)
	}
	if pos >= ff.base_size {
		if (pos - ff.base_size) > max(i64) - ff.tail_offset {
			return nil, true, Xitdb_Error.Unexpected_EOF
		}
		phys := ff.tail_offset + (pos - ff.base_size)
		return core_slice_at(ff.delta, phys, n)
	}
	return nil, false, nil
}
