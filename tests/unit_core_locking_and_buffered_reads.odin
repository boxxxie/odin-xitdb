#+vet unused shadowing using-stmt style semicolon tabs
package xitdb_tests

import "core:fmt"
import "core:io"
import "core:os"
import "core:testing"
import xitdb "../xitdb"

@(private = "file")
test_temp_path :: proc(t: ^testing.T, suffix: string) -> string {
	dir, err := os.temp_directory(context.temp_allocator)
	if err != nil || len(dir) == 0 {
		dir = "."
	}
	return fmt.tprintf("%s/xitdb_core_lock_%p_%s", dir, t, suffix)
}

@(test)
test_buffered_file_mid_file_positional_reads :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	path := test_temp_path(t, "mid_file_buf_reads.bin")
	_ = os.remove(path)
	defer _ = os.remove(path)

	c, open_err := xitdb.core_buffered_file_open(path, 4096, {.Read, .Write, .Create, .Trunc}, false)
	testing.expect_value(t, open_err, nil)
	defer xitdb.core_destroy(&c, close_file = true)

	// 1. Write 8192 bytes (flushing well past the 4096-byte buffer so data exists on disk)
	initial := make([]u8, 8192, context.temp_allocator)
	for i in 0 ..< len(initial) {
		initial[i] = u8((i * 7 + 3) & 0xff)
	}
	testing.expect_value(t, xitdb.core_seek_to(&c, 0), nil)
	testing.expect_value(t, xitdb.core_write_all(&c, initial), nil)
	testing.expect_value(t, xitdb.core_flush(&c), nil)

	// 2. Perform a mid-file in-place overwrite at [100, 116), placing memory.buf at [100, 116)
	patch := [16]u8{0xAA, 0xBB, 0xCC, 0xDD, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88, 0x99, 0x00, 0xEE, 0xFF}
	expected := make([]u8, 8192, context.temp_allocator)
	copy(expected, initial)
	copy(expected[100:116], patch[:])

	testing.expect_value(t, xitdb.core_seek_to(&c, 100), nil)
	testing.expect_value(t, xitdb.core_write_all(&c, patch[:]), nil)

	// (a) Positional reads strictly after memory_pos + buf_len (both within 4096 and > 4096)
	for offset in ([?]i64{200, 5000}) {
		buf_at: [100]u8
		n, rerr := xitdb.core_read_at(&c, offset, buf_at[:])
		testing.expect_value(t, rerr, nil)
		testing.expect_value(t, n, 100)
		testing.expect_value(t, string(buf_at[:]), string(expected[offset:offset + 100]))

		exact_buf: [100]u8
		testing.expect_value(t, xitdb.core_read_exact_at(&c, offset, exact_buf[:]), nil)
		testing.expect_value(t, string(exact_buf[:]), string(expected[offset:offset + 100]))

		short_buf: [100]u8
		short_slice, serr := xitdb.core_read_short_at(&c, offset, short_buf[:])
		testing.expect_value(t, serr, nil)
		testing.expect_value(t, len(short_slice), 100)
		testing.expect_value(t, string(short_slice), string(expected[offset:offset + 100]))

		blk_buf: [100]u8
		blk_slice, berr := xitdb.core_read_block_at(&c, offset, blk_buf[:])
		testing.expect_value(t, berr, nil)
		testing.expect_value(t, len(blk_slice), 100)
		testing.expect_value(t, string(blk_slice), string(expected[offset:offset + 100]))
	}

	// (b) Read spanning before -> inside -> after buffered window ([90, 130))
	span_exact: [40]u8
	testing.expect_value(t, xitdb.core_read_exact_at(&c, 90, span_exact[:]), nil)
	testing.expect_value(t, string(span_exact[:]), string(expected[90:130]))

	span_short_buf: [40]u8
	span_short, span_serr := xitdb.core_read_short_at(&c, 110, span_short_buf[:20])
	testing.expect_value(t, span_serr, nil)
	testing.expect_value(t, len(span_short), 20)
	testing.expect_value(t, string(span_short), string(expected[110:130]))

	// (c) Real EOF past 8192 still reports EOF / short slice cleanly
	eof_buf: [16]u8
	eof_n, eof_err := xitdb.core_read_at(&c, 8192, eof_buf[:])
	testing.expect_value(t, eof_err, io.Error.EOF)
	testing.expect_value(t, eof_n, 0)

	// (d) Full Database tx > buffer_size (4096) with in-place updates commits & reads cleanly
	db_path := test_temp_path(t, "mid_file_db_tx.xit")
	_ = os.remove(db_path)
	defer _ = os.remove(db_path)

	db_core, db_oerr := xitdb.core_buffered_file_open(db_path, 4096, {.Read, .Write, .Create, .Trunc}, false)
	testing.expect_value(t, db_oerr, nil)
	defer xitdb.core_destroy(&db_core, close_file = true)

	db, init_err := xitdb.database_init(&db_core, xitdb.sha1_hasher())
	testing.expect_value(t, init_err, nil)

	tx := xitdb.tx_init(&db, nil, false, context.temp_allocator)
	for i in 0 ..< 160 {
		key := fmt.tprintf(".items[\"k_%04d\"]", i)
		val := fmt.tprintf("payload_value_%04d_padding_for_size_above_4096_bytes", i)
		testing.expect_value(t, xitdb.tx_put(&tx, key, val), nil)
	}
	_, cerr := xitdb.tx_commit(&tx)
	testing.expect_value(t, cerr, nil)

	got, gerr := xitdb.get_string(&db, "@0.items[\"k_0159\"]", context.temp_allocator)
	testing.expect_value(t, gerr, nil)
	testing.expect_value(t, got, "payload_value_0159_padding_for_size_above_4096_bytes")
}

@(test)
test_file_open_exclusive_flock_and_readonly_coexistence :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	for use_buffered in ([?]bool{false, true}) {
		suffix := "flock_buf.xit" if use_buffered else "flock_raw.xit"
		path := test_temp_path(t, suffix)
		_ = os.remove(path)
		defer _ = os.remove(path)

		// 1. Open writable handle #1 and write a committed moment
		c1: xitdb.Core
		oerr1: xitdb.Error
		if use_buffered {
			c1, oerr1 = xitdb.core_buffered_file_open(path, 4096, {.Read, .Write, .Create, .Trunc}, false)
		} else {
			c1, oerr1 = xitdb.core_file_open(path, {.Read, .Write, .Create, .Trunc}, false)
		}
		testing.expect_value(t, oerr1, nil)

		db1, ierr1 := xitdb.database_init(&c1, xitdb.sha1_hasher())
		testing.expect_value(t, ierr1, nil)
		tx := xitdb.tx_init(&db1, nil, false, context.temp_allocator)
		testing.expect_value(t, xitdb.tx_put(&tx, ".marker", "alive"), nil)
		_, cerr := xitdb.tx_commit(&tx)
		testing.expect_value(t, cerr, nil)
		testing.expect_value(t, xitdb.core_flush(&c1), nil)

		// 2. Second writable open (even with .Trunc!) must fail with .File_Locked and preserve data
		c2: xitdb.Core
		oerr2: xitdb.Error
		if use_buffered {
			c2, oerr2 = xitdb.core_buffered_file_open(path, 4096, {.Read, .Write, .Create, .Trunc}, false)
		} else {
			c2, oerr2 = xitdb.core_file_open(path, {.Read, .Write, .Create, .Trunc}, false)
		}
		testing.expect_value(t, oerr2, xitdb.Xitdb_Error.File_Locked)
		if oerr2 == nil {
			_ = xitdb.core_destroy(&c2, close_file = true)
		}

		// Verify handle #1's data was NOT truncated by contended open
		marker, merr := xitdb.get_string(&db1, "@-1.marker", context.temp_allocator)
		testing.expect_value(t, merr, nil)
		testing.expect_value(t, marker, "alive")

		// 3. Concurrent read-only open succeeds while writable handle is held
		ro_core: xitdb.Core
		ro_err: xitdb.Error
		if use_buffered {
			ro_core, ro_err = xitdb.core_buffered_file_open(path, 4096, {.Read}, false)
		} else {
			ro_core, ro_err = xitdb.core_file_open(path, {.Read}, false)
		}
		testing.expect_value(t, ro_err, nil)
		ro_db, ro_ierr := xitdb.database_init(&ro_core, xitdb.sha1_hasher())
		testing.expect_value(t, ro_ierr, nil)
		ro_val, ro_verr := xitdb.get_string(&ro_db, "@-1.marker", context.temp_allocator)
		testing.expect_value(t, ro_verr, nil)
		testing.expect_value(t, ro_val, "alive")
		// core_set_length on read-only handle remains a no-op
		testing.expect_value(t, xitdb.core_set_length(&ro_core, 0), nil)
		testing.expect_value(t, xitdb.core_destroy(&ro_core, close_file = true), nil)

		// 4. Closing handle #1 releases the OS lock so a subsequent writable open succeeds
		testing.expect_value(t, xitdb.core_destroy(&c1, close_file = true), nil)

		c3: xitdb.Core
		oerr3: xitdb.Error
		if use_buffered {
			c3, oerr3 = xitdb.core_buffered_file_open(path, 4096, {.Read, .Write, .Create}, false)
		} else {
			c3, oerr3 = xitdb.core_file_open(path, {.Read, .Write, .Create}, false)
		}
		testing.expect_value(t, oerr3, nil)
		db3, ierr3 := xitdb.database_init(&c3, xitdb.sha1_hasher())
		testing.expect_value(t, ierr3, nil)
		val3, verr3 := xitdb.get_string(&db3, "@-1.marker", context.temp_allocator)
		testing.expect_value(t, verr3, nil)
		testing.expect_value(t, val3, "alive")
		testing.expect_value(t, xitdb.core_destroy(&c3, close_file = true), nil)
	}
}

@(test)
test_buffered_file_set_length_failure_preserves_buffer :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	path := test_temp_path(t, "set_len_err_buf.bin")
	_ = os.remove(path)
	defer _ = os.remove(path)

	seed, open_err := xitdb.core_buffered_file_open(path, 4096, {.Read, .Write, .Create, .Trunc}, false)
	testing.expect_value(t, open_err, nil)

	initial := make([]u8, 8192, context.temp_allocator)
	for i in 0 ..< len(initial) {
		initial[i] = u8((i * 7 + 3) & 0xff)
	}
	testing.expect_value(t, xitdb.core_seek_to(&seed, 0), nil)
	testing.expect_value(t, xitdb.core_write_all(&seed, initial), nil)
	testing.expect_value(t, xitdb.core_destroy(&seed, close_file = true), nil)

	ro_file, ro_err := os.open(path, {.Read})
	testing.expect_value(t, ro_err, nil)
	c := xitdb.core_buffered_file_init(ro_file, 4096, fsync = false, read_only = false)
	defer _ = xitdb.core_destroy(&c, close_file = true)

	patch := [16]u8{0xAA, 0xBB, 0xCC, 0xDD, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88, 0x99, 0x00, 0xEE, 0xFF}
	expected := make([]u8, 8192, context.temp_allocator)
	copy(expected, initial)
	copy(expected[100:116], patch[:])

	testing.expect_value(t, xitdb.core_seek_to(&c, 100), nil)
	testing.expect_value(t, xitdb.core_write_all(&c, patch[:]), nil)

	set_err := xitdb.core_set_length(&c, 0)
	testing.expect(t, set_err != nil, "expected os.truncate on O_RDONLY handle to fail")

	span_exact: [40]u8
	testing.expect_value(t, xitdb.core_read_exact_at(&c, 90, span_exact[:]), nil)
	testing.expect_value(t, string(span_exact[:]), string(expected[90:130]))
}

@(test)
test_buffered_file_set_length_flushes_before_extending_on_disk :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	path := test_temp_path(t, "set_len_flush_append.bin")
	_ = os.remove(path)
	defer _ = os.remove(path)

	c, open_err := xitdb.core_buffered_file_open(path, 4096, {.Read, .Write, .Create, .Trunc}, false)
	testing.expect_value(t, open_err, nil)
	defer _ = xitdb.core_destroy(&c, close_file = true)

	// Flush 100 bytes to disk, then buffer 100 more bytes (unflushed append at [100, 200))
	head := make([]u8, 100, context.temp_allocator)
	tail := make([]u8, 100, context.temp_allocator)
	for i in 0 ..< 100 {
		head[i] = u8(0x10 + (i & 0x0f))
		tail[i] = u8(0xA0 + (i & 0x0f))
	}
	testing.expect_value(t, xitdb.core_seek_to(&c, 0), nil)
	testing.expect_value(t, xitdb.core_write_all(&c, head), nil)
	testing.expect_value(t, xitdb.core_flush(&c), nil)
	testing.expect_value(t, xitdb.core_write_all(&c, tail), nil)

	// Partially rewind the unflushed append to 150: disk must receive tail[:50], not zeroes
	testing.expect_value(t, xitdb.core_set_length(&c, 150), nil)

	ro, ro_err := xitdb.core_file_open(path, {.Read}, false)
	testing.expect_value(t, ro_err, nil)
	defer _ = xitdb.core_destroy(&ro, close_file = true)

	disk_len, len_err := xitdb.core_length(&ro)
	testing.expect_value(t, len_err, nil)
	testing.expect_value(t, disk_len, i64(150))

	got_tail: [50]u8
	testing.expect_value(t, xitdb.core_read_exact_at(&ro, 100, got_tail[:]), nil)
	testing.expect_value(t, string(got_tail[:]), string(tail[:50]))

	// Also verify lock = false bypasses exclusive flock
	unlocked, uerr := xitdb.core_file_open(path, {.Read, .Write}, false, lock = false)
	testing.expect_value(t, uerr, nil)
	testing.expect_value(t, xitdb.core_destroy(&unlocked, close_file = true), nil)
}

@(test)
test_buffered_file_set_length_shrink_and_extend_branches :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	path := test_temp_path(t, "set_len_branches.bin")
	_ = os.remove(path)
	defer _ = os.remove(path)

	c, open_err := xitdb.core_buffered_file_open(path, 4096, {.Read, .Write, .Create, .Trunc}, false)
	testing.expect_value(t, open_err, nil)
	defer xitdb.core_destroy(&c, close_file = true)

	// Seed 200 bytes on disk, then dirty [100, 140)
	base: [200]u8
	for i in 0 ..< len(base) {
		base[i] = u8(0x20 + (i & 0x3f))
	}
	testing.expect_value(t, xitdb.core_seek_to(&c, 0), nil)
	testing.expect_value(t, xitdb.core_write_all(&c, base[:]), nil)
	testing.expect_value(t, xitdb.core_flush(&c), nil)

	dirty: [40]u8
	for i in 0 ..< len(dirty) {
		dirty[i] = u8(0xC0 + (i & 0x1f))
	}
	testing.expect_value(t, xitdb.core_seek_to(&c, 100), nil)
	testing.expect_value(t, xitdb.core_write_all(&c, dirty[:]), nil)

	// 1. Shrink into middle of dirty buffer (memory_pos < new_len < memory_pos + buf_size, disk_len >= new_len)
	testing.expect_value(t, xitdb.core_set_length(&c, 120), nil)
	cur_len, lerr1 := xitdb.core_length(&c)
	testing.expect_value(t, lerr1, nil)
	testing.expect_value(t, cur_len, i64(120))

	got_mid: [20]u8
	testing.expect_value(t, xitdb.core_read_exact_at(&c, 100, got_mid[:]), nil)
	testing.expect_value(t, string(got_mid[:]), string(dirty[:20]))

	eof_buf: [4]u8
	eof_n, eof_err := xitdb.core_read_at(&c, 120, eof_buf[:])
	testing.expect_value(t, eof_err, io.Error.EOF)
	testing.expect_value(t, eof_n, 0)

	// 2. Shrink below memory_pos (new_len <= memory_pos) clears dirty buffer
	testing.expect_value(t, xitdb.core_set_length(&c, 80), nil)
	cur_len2, lerr2 := xitdb.core_length(&c)
	testing.expect_value(t, lerr2, nil)
	testing.expect_value(t, cur_len2, i64(80))

	got_head: [80]u8
	testing.expect_value(t, xitdb.core_read_exact_at(&c, 0, got_head[:]), nil)
	testing.expect_value(t, string(got_head[:]), string(base[:80]))

	// 3. Extend past dirty buffer (new_len > memory_pos + buf_size) flushes dirty prefix and zero-fills tail
	ext_dirty: [20]u8
	for i in 0 ..< len(ext_dirty) {
		ext_dirty[i] = u8(0xE0 + (i & 0x0f))
	}
	testing.expect_value(t, xitdb.core_seek_to(&c, 80), nil)
	testing.expect_value(t, xitdb.core_write_all(&c, ext_dirty[:]), nil)
	testing.expect_value(t, xitdb.core_set_length(&c, 130), nil)

	ro, ro_err := xitdb.core_file_open(path, {.Read}, false)
	testing.expect_value(t, ro_err, nil)
	defer _ = xitdb.core_destroy(&ro, close_file = true)

	disk_len, dlerr := xitdb.core_length(&ro)
	testing.expect_value(t, dlerr, nil)
	testing.expect_value(t, disk_len, i64(130))

	got_ext: [50]u8
	testing.expect_value(t, xitdb.core_read_exact_at(&ro, 80, got_ext[:]), nil)
	testing.expect_value(t, string(got_ext[:20]), string(ext_dirty[:]))
	zeros: [30]u8
	testing.expect_value(t, string(got_ext[20:]), string(zeros[:]))
}

@(test)
test_buffered_file_read_block_at_spanning_and_eof :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	path := test_temp_path(t, "read_block_span_eof.bin")
	_ = os.remove(path)
	defer _ = os.remove(path)

	c, open_err := xitdb.core_buffered_file_open(path, 4096, {.Read, .Write, .Create, .Trunc}, false)
	testing.expect_value(t, open_err, nil)
	defer xitdb.core_destroy(&c, close_file = true)

	initial: [200]u8
	for i in 0 ..< len(initial) {
		initial[i] = u8((i * 5 + 1) & 0xff)
	}
	testing.expect_value(t, xitdb.core_seek_to(&c, 0), nil)
	testing.expect_value(t, xitdb.core_write_all(&c, initial[:]), nil)
	testing.expect_value(t, xitdb.core_flush(&c), nil)

	patch := [16]u8{0xAA, 0xBB, 0xCC, 0xDD, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88, 0x99, 0x00, 0xEE, 0xFF}
	expected := initial
	copy(expected[100:116], patch[:])

	testing.expect_value(t, xitdb.core_seek_to(&c, 100), nil)
	testing.expect_value(t, xitdb.core_write_all(&c, patch[:]), nil)

	// Spanning from inside dirty buffer [110, 116) into on-disk bytes [116, 130)
	buf: [20]u8
	span_blk, serr := xitdb.core_read_block_at(&c, 110, buf[:])
	testing.expect_value(t, serr, nil)
	testing.expect_value(t, len(span_blk), 20)
	testing.expect_value(t, string(span_blk), string(expected[110:130]))

	// Partial read at EOF [190, 200)
	tail_blk, terr := xitdb.core_read_block_at(&c, 190, buf[:])
	testing.expect_value(t, terr, nil)
	testing.expect_value(t, len(tail_blk), 10)
	testing.expect_value(t, string(tail_blk), string(expected[190:200]))

	// Read exactly at EOF returns empty slice with nil error
	eof_blk, eerr := xitdb.core_read_block_at(&c, 200, buf[:])
	testing.expect_value(t, eerr, nil)
	testing.expect_value(t, len(eof_blk), 0)
}

@(test)
test_file_open_write_append_locks_and_readonly_init :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	path := test_temp_path(t, "write_append_ro_init.bin")
	_ = os.remove(path)
	defer _ = os.remove(path)

	// 1. Write-only open ({.Write, .Create}) acquires exclusive lock
	wo, wo_err := xitdb.core_file_open(path, {.Write, .Create, .Trunc}, false)
	testing.expect_value(t, wo_err, nil)
	testing.expect_value(t, xitdb.core_write_all(&wo, transmute([]u8)string("hello")), nil)

	contend1, c1_err := xitdb.core_file_open(path, {.Write}, false)
	testing.expect_value(t, c1_err, xitdb.Xitdb_Error.File_Locked)
	if c1_err == nil {
		_ = xitdb.core_destroy(&contend1, close_file = true)
	}
	testing.expect_value(t, xitdb.core_destroy(&wo, close_file = true), nil)

	// 2. Append open ({.Read, .Append}) acquires exclusive lock
	ap, ap_err := xitdb.core_file_open(path, {.Read, .Append}, false)
	testing.expect_value(t, ap_err, nil)

	contend2, c2_err := xitdb.core_file_open(path, {.Read, .Write}, false)
	testing.expect_value(t, c2_err, xitdb.Xitdb_Error.File_Locked)
	if c2_err == nil {
		_ = xitdb.core_destroy(&contend2, close_file = true)
	}
	testing.expect_value(t, xitdb.core_destroy(&ap, close_file = true), nil)

	// 3. core_file_init / core_buffered_file_init with read_only = true ignore core_set_length
	f1, f1_err := os.open(path, {.Read})
	testing.expect_value(t, f1_err, nil)
	ro_raw := xitdb.core_file_init(f1, fsync = false, read_only = true)
	testing.expect_value(t, xitdb.core_set_length(&ro_raw, 0), nil)
	len1, l1_err := xitdb.core_length(&ro_raw)
	testing.expect_value(t, l1_err, nil)
	testing.expect_value(t, len1, i64(5))
	testing.expect_value(t, xitdb.core_destroy(&ro_raw, close_file = true), nil)

	f2, f2_err := os.open(path, {.Read})
	testing.expect_value(t, f2_err, nil)
	ro_buf := xitdb.core_buffered_file_init(f2, 4096, fsync = false, read_only = true)
	testing.expect_value(t, xitdb.core_set_length(&ro_buf, 0), nil)
	len2, l2_err := xitdb.core_length(&ro_buf)
	testing.expect_value(t, l2_err, nil)
	testing.expect_value(t, len2, i64(5))
	testing.expect_value(t, xitdb.core_destroy(&ro_buf, close_file = true), nil)
}

@(test)
test_buffered_file_mmap_reads_shadowing_growth_and_truncate :: proc(t: ^testing.T) {
	when ODIN_OS == .Linux || ODIN_OS == .Darwin || ODIN_OS == .FreeBSD || ODIN_OS == .NetBSD {
		defer free_all(context.temp_allocator)

		path := test_temp_path(t, "mmap.xit")
		_ = os.remove(path)
		defer _ = os.remove(path)

		c, open_err := xitdb.core_buffered_file_open(path, 4096, {.Read, .Write, .Create, .Trunc}, false)
		testing.expect_value(t, open_err, nil)
		defer xitdb.core_destroy(&c, close_file = true)

		initial := make([]u8, 64, context.temp_allocator)
		for i in 0 ..< len(initial) {
			initial[i] = u8(i + 1)
		}
		testing.expect_value(t, xitdb.core_write_all(&c, initial), nil)
		testing.expect_value(t, xitdb.core_flush(&c), nil)

		bf := &c.(xitdb.Core_Buffered_File)
		testing.expect(t, bf.mmap_enabled)
		testing.expect(t, bf.mmap_tail_data != nil)
		testing.expect_value(t, bf.mmap_tail_len, i64(64))

		// Zero-copy slice served straight from mmap.
		sl, in_mem, sl_err := xitdb.core_slice_at(&c, 0, 8)
		testing.expect_value(t, sl_err, nil)
		testing.expect(t, in_mem)
		testing.expect_value(t, sl[0], u8(1))
		testing.expect_value(t, sl[7], u8(8))

		// Exercise read fast paths purely within mmap.
		b0, b0_err := xitdb.core_read_byte_at(&c, 2)
		testing.expect_value(t, b0_err, nil)
		testing.expect_value(t, b0, u8(3))

		_, i64_at_err := xitdb.core_read_i64_at(&c, 0)
		testing.expect_value(t, i64_at_err, nil)

		testing.expect_value(t, xitdb.core_seek_to(&c, 0), nil)
		_, i64_seq_err := xitdb.core_read_i64(&c)
		testing.expect_value(t, i64_seq_err, nil)

		_, slot_at_err := xitdb.core_read_slot_raw_at(&c, 8)
		testing.expect_value(t, slot_at_err, nil)

		testing.expect_value(t, xitdb.core_seek_to(&c, 8), nil)
		_, slot_seq_err := xitdb.core_read_slot_raw(&c)
		testing.expect_value(t, slot_seq_err, nil)

		blk_buf: [16]u8
		blk, blk_err := xitdb.core_read_block_at(&c, 16, blk_buf[:])
		testing.expect_value(t, blk_err, nil)
		testing.expect_value(t, len(blk), 16)
		testing.expect_value(t, blk[0], u8(17))

		short_buf: [16]u8
		sh, sh_err := xitdb.core_read_short_at(&c, 56, short_buf[:])
		testing.expect_value(t, sh_err, nil)
		testing.expect_value(t, len(sh), 8)
		testing.expect_value(t, sh[7], u8(64))

		// Dirty overwrite at offset 4 before flush must shadow mmap bytes.
		testing.expect_value(t, xitdb.core_seek_to(&c, 4), nil)
		dirty := [4]u8{0xAA, 0xBB, 0xCC, 0xDD}
		testing.expect_value(t, xitdb.core_write_all(&c, dirty[:]), nil)

		// Read fully inside dirty window.
		head_buf: [4]u8
		testing.expect_value(t, xitdb.core_read_exact_at(&c, 4, head_buf[:]), nil)
		testing.expect_value(t, head_buf, dirty)

		// Read spanning before -> dirty -> after.
		span_buf: [12]u8
		testing.expect_value(t, xitdb.core_read_exact_at(&c, 0, span_buf[:]), nil)
		testing.expect_value(t, span_buf[0], u8(1))
		testing.expect_value(t, span_buf[3], u8(4))
		testing.expect_value(t, span_buf[4], u8(0xAA))
		testing.expect_value(t, span_buf[7], u8(0xDD))
		testing.expect_value(t, span_buf[8], u8(9))
		testing.expect_value(t, span_buf[11], u8(12))

		// Sequential core_read spanning before -> dirty.
		testing.expect_value(t, xitdb.core_seek_to(&c, 2), nil)
		seq_buf: [6]u8
		seq_n, seq_err := xitdb.core_read(&c, seq_buf[:])
		testing.expect_value(t, seq_err, nil)
		testing.expect_value(t, seq_n, 2)
		testing.expect_value(t, seq_buf[0], u8(3))
		testing.expect_value(t, seq_buf[1], u8(4))
		seq_n2, seq_err2 := xitdb.core_read(&c, seq_buf[2:])
		testing.expect_value(t, seq_err2, nil)
		testing.expect_value(t, seq_n2, 4)
		testing.expect_value(t, seq_buf[2], u8(0xAA))
		testing.expect_value(t, seq_buf[5], u8(0xDD))

		// Flush commits dirty prefix and keeps mmap coherent.
		testing.expect_value(t, xitdb.core_flush(&c), nil)
		sl2, in_mem2, sl2_err := xitdb.core_slice_at(&c, 4, 4)
		testing.expect_value(t, sl2_err, nil)
		testing.expect(t, in_mem2)
		testing.expect_value(t, sl2[0], u8(0xAA))
		testing.expect_value(t, sl2[3], u8(0xDD))

		// Grow past multiple OS pages (16 KiB) and verify overlay independence.
		big := make([]u8, 16384, context.temp_allocator)
		for i in 0 ..< len(big) {
			big[i] = u8((i * 13 + 7) & 0xff)
		}
		testing.expect_value(t, xitdb.core_seek_to(&c, 0), nil)
		testing.expect_value(t, xitdb.core_write_all(&c, big), nil)
		testing.expect_value(t, xitdb.core_flush(&c), nil)
		testing.expect_value(t, bf.mmap_tail_len, i64(16384))

		// Overlay over Core_Buffered_File gets its own read-only base mapping.
		ov, ov_err := xitdb.core_overlay_init(&c, 16384)
		testing.expect_value(t, ov_err, nil)
		defer xitdb.core_destroy(&ov)
		ov_s := &ov.(xitdb.Core_Overlay)
		testing.expect(t, ov_s.base_mmap_data != nil)
		testing.expect_value(t, ov_s.base_mmap_len, i64(16384))

		// Parent appends and flushes; overlay reads remain exact.
		extra := make([]u8, 4096, context.temp_allocator)
		for i in 0 ..< len(extra) {
			extra[i] = u8(0x55)
		}
		testing.expect_value(t, xitdb.core_seek_to(&c, 16384), nil)
		testing.expect_value(t, xitdb.core_write_all(&c, extra), nil)
		testing.expect_value(t, xitdb.core_flush(&c), nil)
		testing.expect_value(t, bf.mmap_tail_len, i64(20480))

		ov_sl, ov_in_mem, ov_sl_err := xitdb.core_slice_at(&ov, 8192, 8)
		testing.expect_value(t, ov_sl_err, nil)
		testing.expect(t, ov_in_mem)
		testing.expect_value(t, ov_sl[0], big[8192])
		testing.expect_value(t, ov_sl[7], big[8199])

		// Read-only handle never enables mmap, staying safe on concurrent writer truncate.
		ro_c, ro_err := xitdb.core_buffered_file_open(path, 4096, {.Read}, false)
		testing.expect_value(t, ro_err, nil)
		defer xitdb.core_destroy(&ro_c, close_file = true)
		ro_bf := &ro_c.(xitdb.Core_Buffered_File)
		testing.expect(t, !ro_bf.mmap_enabled)
		testing.expect(t, ro_bf.mmap_tail_data == nil)

		// Truncate across multiple OS page boundaries (20 KiB -> 4 KiB -> 0).
		testing.expect_value(t, xitdb.core_set_length(&c, 4096), nil)
		testing.expect_value(t, bf.mmap_tail_len, i64(4096))
		_, oob_in_mem, oob_err := xitdb.core_slice_at(&c, 8192, 4)
		testing.expect_value(t, oob_err, nil)
		testing.expect(t, !oob_in_mem)
		oob_buf: [4]u8
		testing.expect_value(t, xitdb.core_read_exact_at(&c, 8192, oob_buf[:]), xitdb.Xitdb_Error.Unexpected_EOF)
		testing.expect_value(t, xitdb.core_read_exact_at(&ro_c, 8192, oob_buf[:]), xitdb.Xitdb_Error.Unexpected_EOF)

		testing.expect_value(t, xitdb.core_set_length(&c, 0), nil)
		testing.expect(t, bf.mmap_tail_data == nil)
		testing.expect_value(t, bf.mmap_tail_len, i64(0))
		testing.expect_value(t, xitdb.core_read_exact_at(&ro_c, 0, oob_buf[:]), xitdb.Xitdb_Error.Unexpected_EOF)

		// Unlocked writable handle must not enable mmap.
		ul_c, ul_err := xitdb.core_buffered_file_open(path, 4096, {.Read, .Write}, false, context.allocator, lock = false)
		testing.expect_value(t, ul_err, nil)
		defer xitdb.core_destroy(&ul_c, close_file = true)
		ul_bf := &ul_c.(xitdb.Core_Buffered_File)
		testing.expect(t, !ul_bf.mmap_enabled)
		testing.expect(t, ul_bf.mmap_tail_data == nil)
	}
}

@(test)
test_buffered_file_mmap_preserved_on_truncate_failure :: proc(t: ^testing.T) {
	when ODIN_OS == .Linux || ODIN_OS == .Darwin || ODIN_OS == .FreeBSD || ODIN_OS == .NetBSD {
		defer free_all(context.temp_allocator)

		path := test_temp_path(t, "mmap_trunc_fail.xit")
		_ = os.remove(path)
		defer _ = os.remove(path)

		seed, seed_err := xitdb.core_buffered_file_open(path, 4096, {.Read, .Write, .Create, .Trunc}, false)
		testing.expect_value(t, seed_err, nil)
		data := make([]u8, 8192, context.temp_allocator)
		for i in 0 ..< len(data) {
			data[i] = u8(i & 0xff)
		}
		testing.expect_value(t, xitdb.core_write_all(&seed, data), nil)
		testing.expect_value(t, xitdb.core_flush(&seed), nil)
		testing.expect_value(t, xitdb.core_destroy(&seed, close_file = true), nil)

		// Open read-only fd but pass read_only=false + enable_mmap=true to force os.truncate failure.
		ro_f, f_err := os.open(path, {.Read})
		testing.expect_value(t, f_err, nil)
		c := xitdb.core_buffered_file_init(ro_f, 4096, fsync = false, read_only = false, enable_mmap = true)
		defer xitdb.core_destroy(&c, close_file = true)
		bf := &c.(xitdb.Core_Buffered_File)
		testing.expect(t, bf.mmap_tail_data != nil)
		testing.expect_value(t, bf.mmap_tail_len, i64(8192))

		trunc_err := xitdb.core_set_length(&c, 16)
		testing.expect(t, trunc_err != nil)
		testing.expect(t, bf.mmap_tail_data != nil)
		testing.expect_value(t, bf.mmap_tail_len, i64(8192))
	}
}
