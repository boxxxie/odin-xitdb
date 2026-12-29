#+vet unused shadowing using-stmt style semicolon tabs
package xitdb_tests

import "core:fmt"
import "core:os"
import "core:testing"
import xitdb "../xitdb"

@(private = "file")
fork_temp_path :: proc(t: ^testing.T, suffix: string) -> string {
	dir, err := os.temp_directory(context.temp_allocator)
	if err != nil || len(dir) == 0 {
		dir = "."
	}
	return fmt.tprintf("%s/xitdb_fork_%p_%s", dir, t, suffix)
}

@(private = "file")
write_kv :: proc(db: ^xitdb.Database, key: string, val: string) -> xitdb.Error {
	tx := xitdb.tx_init(db, nil, false, context.temp_allocator)
	xitdb.tx_put(&tx, fmt.tprintf(".%s", key), val) or_return
	_, err := xitdb.tx_commit(&tx)
	return err
}

@(private = "file")
read_kv_at :: proc(db: ^xitdb.Database, moment: i64, key: string) -> (val: string, ok: bool) {
	got, err := xitdb.get_string(db, fmt.tprintf("@%d.%s", moment, key), context.temp_allocator)
	if err != nil {
		return "", false
	}
	return got, true
}

@(private = "file")
read_bytes_file :: proc(path: string, allocator := context.temp_allocator) -> (data: []u8, err: os.Error) {
	return os.read_entire_file_from_path(path, allocator)
}

@(test)
test_fork_file_create_persist_isolate_and_compact :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	base_path := fork_temp_path(t, "base.xit")
	fork_a := fork_temp_path(t, "fork_a.xit")
	fork_b := fork_temp_path(t, "fork_b.xit")
	compact_path := fork_temp_path(t, "compact.xit")
	defer _ = os.remove(base_path)
	defer _ = os.remove(fork_a)
	defer _ = os.remove(fork_b)
	defer _ = os.remove(compact_path)
	_ = os.remove(base_path)
	_ = os.remove(fork_a)
	_ = os.remove(fork_b)
	_ = os.remove(compact_path)

	// 1. Seed parent with 2 moments and snapshot its raw bytes.
	{
		base_core, oerr := xitdb.core_buffered_file_open(base_path, 4096, {.Read, .Write, .Create, .Trunc}, false)
		testing.expect_value(t, oerr, nil)
		defer _ = xitdb.core_destroy(&base_core, close_file = true)

		db, derr := xitdb.database_init(&base_core, xitdb.sha1_hasher())
		testing.expect_value(t, derr, nil)
		testing.expect_value(t, write_kv(&db, "name", "alice"), nil)
		testing.expect_value(t, write_kv(&db, "name", "bob"), nil)
		testing.expect_value(t, xitdb.core_sync(&base_core), nil)
	}

	parent_before, rb_err := read_bytes_file(base_path)
	testing.expect_value(t, rb_err, nil)

	// 2. Create two persistent forks (must be tiny headers, << parent).
	testing.expect_value(t, xitdb.core_fork_file_create(base_path, fork_a), nil)
	testing.expect_value(t, xitdb.core_fork_file_create(base_path, fork_b, relative = true), nil)
	// Existing target must fail when overwrite == false.
	testing.expect_value(t, xitdb.core_fork_file_create(base_path, fork_a), xitdb.Xitdb_Error.Target_Not_Empty)

	fi_a, sz_err := os.stat(fork_a, context.temp_allocator)
	testing.expect_value(t, sz_err, nil)
	testing.expect(t, fi_a.size > 0 && fi_a.size < 4096, "expected fork header < 4 KiB")

	info, is_fork, info_err := xitdb.core_fork_file_info(fork_b, context.temp_allocator)
	testing.expect_value(t, info_err, nil)
	testing.expect(t, is_fork, "fork_b should be detected as xif")
	testing.expect_value(t, info.base_path, fmt.tprintf("xitdb_fork_%p_base.xit", t))

	// 3. Write different commits into fork_a and fork_b while parent stays open & appends moment 2.
	{
		parent_c, poerr := xitdb.core_buffered_file_open(base_path, 4096, {.Read, .Write}, false)
		testing.expect_value(t, poerr, nil)
		defer _ = xitdb.core_destroy(&parent_c, close_file = true)
		parent_db, pderr := xitdb.database_init(&parent_c, xitdb.sha1_hasher())
		testing.expect_value(t, pderr, nil)

		fa_c, faerr := xitdb.core_buffered_file_open(fork_a, 4096, {.Read, .Write}, false)
		testing.expect_value(t, faerr, nil)
		defer _ = xitdb.core_destroy(&fa_c, close_file = true)
		fa_db, faderr := xitdb.database_init(&fa_c, xitdb.sha1_hasher())
		testing.expect_value(t, faderr, nil)

		fb_c, fberr := xitdb.core_file_open(fork_b, {.Read, .Write}, false)
		testing.expect_value(t, fberr, nil)
		defer _ = xitdb.core_destroy(&fb_c, close_file = true)
		fb_db, fbderr := xitdb.database_init(&fb_c, xitdb.sha1_hasher())
		testing.expect_value(t, fbderr, nil)

		// Verify parent bytes right after opening forks (before parent appends) are untouched.
		parent_during, r_dur_err := read_bytes_file(base_path)
		testing.expect_value(t, r_dur_err, nil)
		testing.expect_value(t, len(parent_during), len(parent_before))
		for i in 0 ..< len(parent_before) {
			if parent_during[i] != parent_before[i] {
				testing.fail_now(t, "parent mutated by fork creation or open")
			}
		}

		// Commit diverging moments in parent, fork_a, fork_b.
		testing.expect_value(t, write_kv(&parent_db, "name", "parent-v3"), nil)
		testing.expect_value(t, write_kv(&fa_db, "name", "fork-a-v3"), nil)
		testing.expect_value(t, write_kv(&fb_db, "name", "fork-b-v3"), nil)
		testing.expect_value(t, xitdb.core_sync(&fa_c), nil)
		testing.expect_value(t, xitdb.core_sync(&fb_c), nil)

		// Concurrent read-only reader sees fork_a's committed state.
		ro_c, ro_err := xitdb.core_file_open(fork_a, {.Read}, false)
		testing.expect_value(t, ro_err, nil)
		defer _ = xitdb.core_destroy(&ro_c, close_file = true)
		ro_db, rod_err := xitdb.database_init(&ro_c, xitdb.sha1_hasher())
		testing.expect_value(t, rod_err, nil)

		v0, ok0 := read_kv_at(&ro_db, 0, "name")
		v1, ok1 := read_kv_at(&ro_db, 1, "name")
		v2, ok2 := read_kv_at(&ro_db, 2, "name")
		testing.expect(t, ok0 && ok1 && ok2, "expected 3 moments in fork_a")
		testing.expect_value(t, v0, "alice")
		testing.expect_value(t, v1, "bob")
		testing.expect_value(t, v2, "fork-a-v3")
	}

	// 4. Reopen fork_a and fork_b persistently and verify isolation + Core_Overlay + compact.
	{
		fa_c, faerr := xitdb.core_buffered_file_open(fork_a, 4096, {.Read, .Write}, false)
		testing.expect_value(t, faerr, nil)
		defer _ = xitdb.core_destroy(&fa_c, close_file = true)
		fa_db, faderr := xitdb.database_init(&fa_c, xitdb.sha1_hasher())
		testing.expect_value(t, faderr, nil)

		v2a, ok2a := read_kv_at(&fa_db, 2, "name")
		testing.expect(t, ok2a, "fork_a moment 2 should persist")
		testing.expect_value(t, v2a, "fork-a-v3")

		// Denies truncation below base_size.
		ff := fa_c.(xitdb.Core_Fork_File)
		testing.expect_value(t, xitdb.core_set_length(&fa_c, ff.base_size - 1), xitdb.Xitdb_Error.Write_Not_Allowed)

		// Core_Overlay over Core_Fork_File works cleanly.
		committed_sz, csz_err := xitdb.database_committed_size(&fa_db)
		testing.expect_value(t, csz_err, nil)
		ov_c, ov_err := xitdb.core_overlay_init(&fa_c, committed_sz)
		testing.expect_value(t, ov_err, nil)
		defer _ = xitdb.core_destroy(&ov_c)
		ov_db, ovd_err := xitdb.database_init(&ov_c, xitdb.sha1_hasher())
		testing.expect_value(t, ovd_err, nil)
		testing.expect_value(t, write_kv(&ov_db, "name", "overlay-v4"), nil)
		ov_v, ov_ok := read_kv_at(&ov_db, 3, "name")
		testing.expect(t, ov_ok, "overlay moment 3 should exist")
		testing.expect_value(t, ov_v, "overlay-v4")

		// Compact fork_a into standalone xit file.
		comp_c, comp_err := xitdb.core_buffered_file_open(compact_path, 4096, {.Read, .Write, .Create, .Trunc}, false)
		testing.expect_value(t, comp_err, nil)
		defer _ = xitdb.core_destroy(&comp_c, close_file = true)
		_, cerr := xitdb.database_compact(&fa_db, &comp_c)
		testing.expect_value(t, cerr, nil)
	}

	// Verify compacted file is standalone (not a fork) and reads fork_a's latest moment.
	_, comp_is_fork, _ := xitdb.core_fork_file_info(compact_path, context.temp_allocator)
	testing.expect(t, !comp_is_fork, "compacted db must be standalone xit")
	{
		cc, cerr := xitdb.core_file_open(compact_path, {.Read}, false)
		testing.expect_value(t, cerr, nil)
		defer _ = xitdb.core_destroy(&cc, close_file = true)
		cdb, cderr := xitdb.database_init(&cc, xitdb.sha1_hasher())
		testing.expect_value(t, cderr, nil)
		cv, cok := read_kv_at(&cdb, 0, "name")
		testing.expect(t, cok, "compacted db should hold latest moment")
		testing.expect_value(t, cv, "fork-a-v3")
	}

	// Verify fork_b kept its own moment 2.
	{
		fb_c, fberr := xitdb.core_file_open(fork_b, {.Read}, false)
		testing.expect_value(t, fberr, nil)
		defer _ = xitdb.core_destroy(&fb_c, close_file = true)
		fb_db, fbderr := xitdb.database_init(&fb_c, xitdb.sha1_hasher())
		testing.expect_value(t, fbderr, nil)
		v2b, ok2b := read_kv_at(&fb_db, 2, "name")
		testing.expect(t, ok2b, "fork_b moment 2 should persist")
		testing.expect_value(t, v2b, "fork-b-v3")
	}
}

@(test)
test_fork_file_chained_and_mismatch_errors :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	base_path := fork_temp_path(t, "chain_base.xit")
	chain_paths: [xitdb.FORK_MAX_DEPTH + 2]string
	defer _ = os.remove(base_path)
	_ = os.remove(base_path)
	for i in 0 ..< len(chain_paths) {
		chain_paths[i] = fork_temp_path(t, fmt.tprintf("chain_%d.xit", i))
		_ = os.remove(chain_paths[i])
	}
	defer for p in chain_paths { _ = os.remove(p) }

	// Seed base.
	{
		c, oerr := xitdb.core_buffered_file_open(base_path, 4096, {.Read, .Write, .Create, .Trunc}, false)
		testing.expect_value(t, oerr, nil)
		defer _ = xitdb.core_destroy(&c, close_file = true)
		db, derr := xitdb.database_init(&c, xitdb.sha1_hasher())
		testing.expect_value(t, derr, nil)
		testing.expect_value(t, write_kv(&db, "k", "base-v0"), nil)
		testing.expect_value(t, xitdb.core_sync(&c), nil)
	}

	// Chains up to FORK_MAX_DEPTH forks (indices 0..FORK_MAX_DEPTH-1) can be created and opened;
	// creating a (FORK_MAX_DEPTH + 1)-deep chain fails immediately with Fork_Depth_Exceeded.
	prev := base_path
	for i in 0 ..< len(chain_paths) {
		err := xitdb.core_fork_file_create(prev, chain_paths[i])
		if i < xitdb.FORK_MAX_DEPTH {
			testing.expect_value(t, err, nil)
		} else {
			testing.expect_value(t, err, xitdb.Xitdb_Error.Fork_Depth_Exceeded)
			break
		}
		prev = chain_paths[i]
	}

	// Read from deepest valid fork, and verify intermediate writes stay isolated across the chain.
	{
		c, oerr := xitdb.core_buffered_file_open(chain_paths[1], 4096, {.Read, .Write}, false)
		testing.expect_value(t, oerr, nil)
		defer _ = xitdb.core_destroy(&c, close_file = true)
		db, derr := xitdb.database_init(&c, xitdb.sha1_hasher())
		testing.expect_value(t, derr, nil)
		testing.expect_value(t, write_kv(&db, "k", "chain-1"), nil)
		testing.expect_value(t, xitdb.core_sync(&c), nil)
	}
	{
		c, oerr := xitdb.core_file_open(chain_paths[xitdb.FORK_MAX_DEPTH - 1], {.Read}, false)
		testing.expect_value(t, oerr, nil)
		defer _ = xitdb.core_destroy(&c, close_file = true)
		db, derr := xitdb.database_init(&c, xitdb.sha1_hasher())
		testing.expect_value(t, derr, nil)
		v, ok := read_kv_at(&db, 0, "k")
		testing.expect(t, ok, "deepest valid chained fork should read base")
		testing.expect_value(t, v, "base-v0")
	}

	// Self-fork with overwrite = true must fail and leave base intact.
	testing.expect_value(t, xitdb.core_fork_file_create(base_path, base_path, overwrite = true), xitdb.Xitdb_Error.Target_Not_Empty)
	{
		c, oerr := xitdb.core_file_open(base_path, {.Read}, false)
		testing.expect_value(t, oerr, nil)
		defer _ = xitdb.core_destroy(&c, close_file = true)
		db, derr := xitdb.database_init(&c, xitdb.sha1_hasher())
		testing.expect_value(t, derr, nil)
		v, ok := read_kv_at(&db, 0, "k")
		testing.expect(t, ok, "base must remain intact after rejected self-fork")
		testing.expect_value(t, v, "base-v0")
	}

	// Replace base with a fresh DB (different file_id) -> Fork_Base_Mismatch.
	{
		c, oerr := xitdb.core_buffered_file_open(base_path, 4096, {.Read, .Write, .Create, .Trunc}, false)
		testing.expect_value(t, oerr, nil)
		defer _ = xitdb.core_destroy(&c, close_file = true)
		db, derr := xitdb.database_init(&c, xitdb.sha1_hasher())
		testing.expect_value(t, derr, nil)
		testing.expect_value(t, write_kv(&db, "k", "replaced"), nil)
		testing.expect_value(t, xitdb.core_sync(&c), nil)
	}
	_, open_err := xitdb.core_file_open(chain_paths[0], {.Read}, false)
	testing.expect_value(t, open_err, xitdb.Xitdb_Error.Fork_Base_Mismatch)

	// Missing parent returns error.
	_ = os.remove(base_path)
	_, miss_err := xitdb.core_file_open(chain_paths[0], {.Read}, false)
	testing.expect(t, miss_err != nil, "missing parent must fail open")
}

@(test)
test_fork_file_hardening_guards_and_live_reader :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	base_path := fork_temp_path(t, "hardening_base.xit")
	link_path := fork_temp_path(t, "hardening_link.xit")
	fork_path := fork_temp_path(t, "hardening_fork.xit")
	child_path := fork_temp_path(t, "hardening_child.xit")
	empty_base := fork_temp_path(t, "hardening_empty_base.xit")
	empty_fork := fork_temp_path(t, "hardening_empty_fork.xit")
	for p in ([]string{base_path, link_path, fork_path, child_path, empty_base, empty_fork}) {
		_ = os.remove(p)
	}
	defer for p in ([]string{base_path, link_path, fork_path, child_path, empty_base, empty_fork}) {
		_ = os.remove(p)
	}

	// Empty freshly-initialized DB fork (base_size < FORK_PREFIX_MAX_LEN).
	{
		c, oerr := xitdb.core_buffered_file_open(empty_base, 4096, {.Read, .Write, .Create, .Trunc}, false)
		testing.expect_value(t, oerr, nil)
		defer _ = xitdb.core_destroy(&c, close_file = true)
		_, derr := xitdb.database_init(&c, xitdb.sha1_hasher())
		testing.expect_value(t, derr, nil)
		testing.expect_value(t, xitdb.core_sync(&c), nil)
	}
	testing.expect_value(t, xitdb.core_fork_file_create(empty_base, empty_fork), nil)
	{
		c, oerr := xitdb.core_buffered_file_open(empty_fork, 4096, {.Read, .Write}, false)
		testing.expect_value(t, oerr, nil)
		defer _ = xitdb.core_destroy(&c, close_file = true)
		db, derr := xitdb.database_init(&c, xitdb.sha1_hasher())
		testing.expect_value(t, derr, nil)
		testing.expect_value(t, write_kv(&db, "k", "from-empty"), nil)
		testing.expect_value(t, xitdb.core_sync(&c), nil)
		v, ok := read_kv_at(&db, 0, "k")
		testing.expect(t, ok, "empty DB fork should accept writes")
		testing.expect_value(t, v, "from-empty")
	}

	// Seed base DB.
	{
		c, oerr := xitdb.core_buffered_file_open(base_path, 4096, {.Read, .Write, .Create, .Trunc}, false)
		testing.expect_value(t, oerr, nil)
		defer _ = xitdb.core_destroy(&c, close_file = true)
		db, derr := xitdb.database_init(&c, xitdb.sha1_hasher())
		testing.expect_value(t, derr, nil)
		testing.expect_value(t, write_kv(&db, "k", "v0"), nil)
		testing.expect_value(t, xitdb.core_sync(&c), nil)
	}

	// Symlink self-fork with overwrite = true must fail without destroying base.
	// Windows runners lack unprivileged symlink creation rights; same-path guard is tested cross-platform.
	when ODIN_OS != .Windows {
		testing.expect_value(t, os.symlink(base_path, link_path), nil)
		testing.expect_value(t, xitdb.core_fork_file_create(base_path, link_path, overwrite = true), xitdb.Xitdb_Error.Target_Not_Empty)
	}

	// Create fork, open long-lived read-only handle BEFORE writer commits, verify live read + lock contention.
	testing.expect_value(t, xitdb.core_fork_file_create(base_path, fork_path), nil)
	{
		ro_c, ro_err := xitdb.core_file_open(fork_path, {.Read}, false)
		testing.expect_value(t, ro_err, nil)
		defer _ = xitdb.core_destroy(&ro_c, close_file = true)
		ro_db, ro_derr := xitdb.database_init(&ro_c, xitdb.sha1_hasher())
		testing.expect_value(t, ro_derr, nil)

		rw_c, rw_err := xitdb.core_buffered_file_open(fork_path, 4096, {.Read, .Write}, false)
		testing.expect_value(t, rw_err, nil)
		rw_db, rw_derr := xitdb.database_init(&rw_c, xitdb.sha1_hasher())
		testing.expect_value(t, rw_derr, nil)

		// Second concurrent writer on the same fork returns File_Locked.
		_, lock_err := xitdb.core_buffered_file_open(fork_path, 4096, {.Read, .Write}, false)
		testing.expect_value(t, lock_err, xitdb.Xitdb_Error.File_Locked)

		// Negative pos and cross-boundary writes must fail without corrupting logical_prefix.
		prefix_before := rw_c.(xitdb.Core_Fork_File).logical_prefix
		neg_buf := [4]u8{1, 2, 3, 4}
		(&rw_c.(xitdb.Core_Fork_File)).pos = -4
		testing.expect_value(t, xitdb.core_write_all(&rw_c, neg_buf[:]), xitdb.Xitdb_Error.Expected_Unsigned_Long)
		cross_buf := [16]u8{9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9}
		testing.expect_value(t, xitdb.core_seek_to(&rw_c, 56), nil)
		testing.expect_value(t, xitdb.core_write_all(&rw_c, cross_buf[:]), xitdb.Xitdb_Error.Write_Not_Allowed)
		testing.expect_value(t, rw_c.(xitdb.Core_Fork_File).logical_prefix, prefix_before)

		testing.expect_value(t, write_kv(&rw_db, "k", "v1-fork"), nil)
		testing.expect_value(t, xitdb.core_sync(&rw_c), nil)
		testing.expect_value(t, xitdb.core_destroy(&rw_c, close_file = true), nil)

		v_live, ok_live := read_kv_at(&ro_db, 1, "k")
		testing.expect(t, ok_live, "long-lived read-only handle should observe new commit on fork")
		testing.expect_value(t, v_live, "v1-fork")
	}

	// Diverged parent fork with the same file_id is caught by Root_Trailer check at child base_size.
	testing.expect_value(t, xitdb.core_fork_file_create(fork_path, child_path), nil)
	testing.expect_value(t, xitdb.core_fork_file_create(base_path, fork_path, overwrite = true), nil)
	{
		c, oerr := xitdb.core_buffered_file_open(fork_path, 4096, {.Read, .Write}, false)
		testing.expect_value(t, oerr, nil)
		defer _ = xitdb.core_destroy(&c, close_file = true)
		db, derr := xitdb.database_init(&c, xitdb.sha1_hasher())
		testing.expect_value(t, derr, nil)
		testing.expect_value(t, write_kv(&db, "k", "diverged-payload-longer-than-before"), nil)
		testing.expect_value(t, xitdb.core_sync(&c), nil)
	}
	div_c, div_err := xitdb.core_file_open(child_path, {.Read}, false)
	if div_err == nil {
		_ = xitdb.core_destroy(&div_c, close_file = true)
	}
	testing.expect_value(t, div_err, xitdb.Xitdb_Error.Fork_Base_Mismatch)
}
