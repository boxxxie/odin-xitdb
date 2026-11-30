package xitdb_tests

import "core:encoding/endian"
import "core:fmt"
import "core:os"
import "core:testing"
import xitdb "../xitdb"

@(test)
unit_cursor_reader_short_bytes_without_position :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	core := xitdb.core_memory_init(context.allocator)
	defer xitdb.core_destroy(&core)

	db, err := xitdb.database_init(&core, xitdb.sha256_hasher())
	testing.expect_value(t, err, nil)

	// Construct a Read_Cursor with a .Short_Bytes slot and position = nil.
	// Cursor_Reader must read directly from the inline short_bytes value without needing slot_ptr.position.
	raw := [8]u8{'h', 'e', 'l', 'l', 'o', 0, 0, 0}
	short_slot := xitdb.Slot{
		value = i64(endian.unchecked_get_u64be(raw[:])),
		tag   = .Short_Bytes,
	}
	rc := xitdb.Read_Cursor{
		slot_ptr = xitdb.Slot_Pointer{
			position = nil,
			slot     = short_slot,
		},
		db = &db,
	}

	reader, r_err := xitdb.cursor_reader(rc)
	testing.expect_value(t, r_err, nil)
	testing.expect_value(t, reader.size, i64(5))

	buf: [5]u8
	testing.expect_value(t, xitdb.cursor_reader_read_fully(&reader, buf[:]), nil)
	testing.expect_value(t, string(buf[:]), "hello")

	// Also verify cursor_reader_read and cursor_reader_read_all on an empty core
	empty_core := xitdb.core_memory_init(context.allocator)
	defer xitdb.core_destroy(&empty_core)
	empty_db := xitdb.Database{core = &empty_core}
	rc_empty := xitdb.Read_Cursor{
		slot_ptr = xitdb.Slot_Pointer{
			position = nil,
			slot     = short_slot,
		},
		db = &empty_db,
	}
	reader2, r2_err := xitdb.cursor_reader(rc_empty)
	testing.expect_value(t, r2_err, nil)
	part: [2]u8
	n_read, rd_err := xitdb.cursor_reader_read(&reader2, part[:])
	testing.expect_value(t, rd_err, nil)
	testing.expect_value(t, n_read, 2)
	testing.expect_value(t, string(part[:]), "he")

	rest, all_err := xitdb.cursor_reader_read_all(&reader2, context.allocator)
	defer delete(rest)
	testing.expect_value(t, all_err, nil)
	testing.expect_value(t, string(rest), "llo")
}

@(test)
unit_sorted_map_rank_rejects_unexpected_tag :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	core := xitdb.core_memory_init(context.allocator)
	defer xitdb.core_destroy(&core)

	db, err := xitdb.database_init(&core, xitdb.sha256_hasher())
	testing.expect_value(t, err, nil)

	rc := xitdb.Read_Cursor{
		slot_ptr = xitdb.Slot_Pointer{
			position = nil,
			slot     = xitdb.Slot{value = 42, tag = .Int},
		},
		db = &db,
	}
	sm := xitdb.Read_Sorted_Map{cursor = rc}
	_, rank_err := xitdb.sorted_map_rank(sm, "a")
	testing.expect_value(t, rank_err, xitdb.Error(xitdb.Xitdb_Error.Unexpected_Tag))
}

@(test)
unit_apply_replicated_validates_min_size_and_overflow :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	src_core := xitdb.core_memory_init(context.allocator)
	defer xitdb.core_destroy(&src_core)
	src_db, src_err := xitdb.database_init(&src_core, xitdb.sha256_hasher())
	testing.expect_value(t, src_err, nil)

	dst_core := xitdb.core_memory_init(context.allocator)
	defer xitdb.core_destroy(&dst_core)
	dst_db, dst_err := xitdb.database_init(&dst_core, xitdb.sha256_hasher())
	testing.expect_value(t, dst_err, nil)

	// Truncated header + root header without room for Root_Trailer must return .Invalid_Range
	src_bytes := xitdb.core_memory_bytes(&src_core)
	min_without_trailer := int(xitdb.database_file_size_start(src_db.header.version) + 8)
	below_min := min_without_trailer + xitdb.ROOT_TRAILER_LENGTH - 1
	testing.expect(t, len(src_bytes) >= min_without_trailer)
	short_payload := make([]u8, below_min, context.temp_allocator)
	copy(short_payload, src_bytes[:min(len(src_bytes), below_min)])
	trunc_err := xitdb.database_apply_replicated_bytes(&dst_db, 0, short_payload)
	testing.expect_value(t, trunc_err, xitdb.Error(xitdb.Xitdb_Error.Invalid_Range))

	// Core-to-core database_apply_replicated must enforce the same bounds and overflow check
	short_core := xitdb.core_memory_init_from_bytes(short_payload, context.allocator)
	defer xitdb.core_destroy(&short_core)
	testing.expect_value(t, xitdb.database_apply_replicated(&dst_db, 0, &short_core, i64(len(short_payload))), xitdb.Error(xitdb.Xitdb_Error.Invalid_Range))
	testing.expect_value(t, xitdb.database_apply_replicated(&dst_db, max(i64) - 2, &short_core, 4), xitdb.Error(xitdb.Xitdb_Error.Invalid_Range))

	// database_read_root_trailer must reject end < file_size_start + 8 + ROOT_TRAILER_LENGTH
	_, trailer_err := xitdb.database_read_root_trailer(&dst_db, i64(xitdb.ROOT_TRAILER_LENGTH))
	testing.expect_value(t, trailer_err, xitdb.Error(xitdb.Xitdb_Error.Invalid_Database))

	// Overflowing start + length must return .Invalid_Range
	ov_err := xitdb.database_apply_replicated_bytes(&dst_db, max(i64) - 2, []u8{1, 2, 3, 4})
	testing.expect_value(t, ov_err, xitdb.Error(xitdb.Xitdb_Error.Invalid_Range))
}

@(test)
unit_buffered_file_sparse_gap_reads_zeroes :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	dir, dir_err := os.temp_directory(context.temp_allocator)
	if dir_err != nil || len(dir) == 0 {
		dir = "."
	}
	path := fmt.tprintf("%s/xitdb_sparse_gap_%p_%d.bin", dir, t, os.get_pid())
	defer os.remove(path)

	f, open_err := os.open(path, {.Read, .Write, .Create, .Trunc}, os.Permissions_Default_File)
	testing.expect_value(t, open_err, nil)
	if open_err != nil {
		return
	}
	defer os.close(f)

	c := xitdb.core_buffered_file_init(f, 4096, fsync = false)
	defer xitdb.core_destroy(&c)

	// Write 4 bytes at offset 0 and flush to disk so disk EOF is 4.
	testing.expect_value(t, xitdb.core_write_all(&c, []u8{1, 2, 3, 4}), nil)
	testing.expect_value(t, xitdb.core_flush(&c), nil)

	// Seek past disk EOF (to offset 16) and write 4 bytes into the in-memory buffer.
	// Gap [4..16) is between disk EOF and memory_pos.
	testing.expect_value(t, xitdb.core_seek_to(&c, 16), nil)
	testing.expect_value(t, xitdb.core_write_all(&c, []u8{9, 8, 7, 6}), nil)

	// Positional read across the gap [4..16) should return zeroes.
	gap_at: [12]u8
	for &b in gap_at {
		b = 0xAA
	}
	testing.expect_value(t, xitdb.core_read_exact_at(&c, 4, gap_at[:]), nil)
	for b in gap_at {
		testing.expect_value(t, b, u8(0))
	}

	// Sequential read across the gap [4..16) should also return zeroes.
	testing.expect_value(t, xitdb.core_seek_to(&c, 4), nil)
	gap_seq: [12]u8
	for &b in gap_seq {
		b = 0xBB
	}
	testing.expect_value(t, xitdb.core_read_exact(&c, gap_seq[:]), nil)
	for b in gap_seq {
		testing.expect_value(t, b, u8(0))
	}

	// Reading at offset 16 should still return the buffered bytes.
	tail: [4]u8
	testing.expect_value(t, xitdb.core_read_exact_at(&c, 16, tail[:]), nil)
	testing.expect_value(t, tail, [4]u8{9, 8, 7, 6})

	// Read straddling disk bytes [2..4), sparse gap [4..16), and buffered bytes [16..18).
	straddle: [16]u8
	for &b in straddle {
		b = 0xCC
	}
	testing.expect_value(t, xitdb.core_read_exact_at(&c, 2, straddle[:]), nil)
	testing.expect_value(t, straddle[0], u8(3))
	testing.expect_value(t, straddle[1], u8(4))
	for b in straddle[2:14] {
		testing.expect_value(t, b, u8(0))
	}
	testing.expect_value(t, straddle[14], u8(9))
	testing.expect_value(t, straddle[15], u8(8))

	testing.expect_value(t, xitdb.core_seek_to(&c, 2), nil)
	for &b in straddle {
		b = 0xDD
	}
	testing.expect_value(t, xitdb.core_read_exact(&c, straddle[:]), nil)
	testing.expect_value(t, straddle[0], u8(3))
	testing.expect_value(t, straddle[1], u8(4))
	for b in straddle[2:14] {
		testing.expect_value(t, b, u8(0))
	}
	testing.expect_value(t, straddle[14], u8(9))
	testing.expect_value(t, straddle[15], u8(8))
}

@(test)
unit_sorted_map_branch_split_leaves_right_separator_zero_empty :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	core := xitdb.core_memory_init(context.allocator)
	defer xitdb.core_destroy(&core)

	db, err := xitdb.database_init(&core, xitdb.sha256_hasher())
	testing.expect_value(t, err, nil)

	root := xitdb.database_root_cursor(&db)
	history, h_err := xitdb.write_array_list_init(root)
	testing.expect_value(t, h_err, nil)

	tx_run :: proc(cur: ^xitdb.Write_Cursor, _: rawptr) -> xitdb.Error {
		sm := xitdb.write_sorted_map_init(cur^) or_return
		for i in 0 ..< 300 {
			k := fmt.tprintf("k%04d", i)
			xitdb.sorted_map_put(&sm, k, xitdb.new_int(i64(i))) or_return
		}
		return nil
	}
	testing.expect_value(t, xitdb.array_list_append_context(&history, xitdb.Slot{}, tx_run, nil), nil)

	moment, m_err := xitdb.array_list_get_cursor(xitdb.Read_Array_List{cursor = history.write_cursor.read_cursor}, -1)
	testing.expect_value(t, m_err, nil)
	mc, has_mc := moment.?
	testing.expect(t, has_mc)

	hb: [xitdb.BTREE_HEADER_LENGTH]u8
	testing.expect_value(t, xitdb.core_read_exact_at(db.core, mc.slot_ptr.slot.value, hb[:]), nil)
	header, bh_err := xitdb.btree_header_from_bytes(hb)
	testing.expect_value(t, bh_err, nil)

	// Walk all branch nodes and verify separators[0] is always empty (Slot{}).
	stack: [64]i64
	sp := 0
	stack[sp] = header.root_ptr
	sp += 1
	branch_count := 0

	for sp > 0 {
		sp -= 1
		node, n_err := xitdb.read_sorted_node(&db, stack[sp])
		testing.expect_value(t, n_err, nil)
		if node.kind == .Branch {
			branch_count += 1
			testing.expect_value(t, node.separators[0], xitdb.Slot{})
			for i in 0 ..< int(node.num) {
				if node.children[i].tag == .Index {
					stack[sp] = node.children[i].value
					sp += 1
				}
			}
		}
	}
	// 300 keys with 16-way B+Tree must split at least one branch node (height >= 3, >= 3 branches).
	testing.expect(t, branch_count >= 3)
}

@(test)
unit_compactor_rejects_empty_btree_and_sorted_map_branch :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	for is_sorted in ([]bool{false, true}) {
		core := xitdb.core_memory_init(context.allocator)
		defer xitdb.core_destroy(&core)

		db, err := xitdb.database_init(&core, xitdb.sha256_hasher())
		testing.expect_value(t, err, nil)

		root := xitdb.database_root_cursor(&db)
		history, h_err := xitdb.write_array_list_init(root)
		testing.expect_value(t, h_err, nil)

		tx_ctx :: struct {
			sorted: bool,
		}
		tx_run :: proc(cur: ^xitdb.Write_Cursor, user_data: rawptr) -> xitdb.Error {
			c := (^tx_ctx)(user_data)
			if c.sorted {
				sm := xitdb.write_sorted_map_init(cur^) or_return
				xitdb.sorted_map_put(&sm, "a", xitdb.new_int(1)) or_return
			} else {
				ll := xitdb.write_linked_array_list_init(cur^) or_return
				xitdb.linked_array_list_append(&ll, xitdb.new_int(1)) or_return
			}
			return nil
		}
		ctx := tx_ctx{sorted = is_sorted}
		testing.expect_value(t, xitdb.array_list_append_context(&history, xitdb.Slot{}, tx_run, &ctx), nil)

		moment, m_err := xitdb.array_list_get_cursor(xitdb.Read_Array_List{cursor = history.write_cursor.read_cursor}, -1)
		testing.expect_value(t, m_err, nil)
		mc, has_mc := moment.?
		testing.expect(t, has_mc)

		hb: [xitdb.BTREE_HEADER_LENGTH]u8
		testing.expect_value(t, xitdb.core_read_exact_at(db.core, mc.slot_ptr.slot.value, hb[:]), nil)
		header, bh_err := xitdb.btree_header_from_bytes(hb)
		testing.expect_value(t, bh_err, nil)

		// Corrupt the root node header in-place to .Branch with num == 0.
		raw := xitdb.core_memory_bytes(&core)
		raw[int(header.root_ptr)] = u8(xitdb.BTree_Node_Kind.Branch)
		raw[int(header.root_ptr) + 1] = 0

		target_core := xitdb.core_memory_init(context.allocator)
		defer xitdb.core_destroy(&target_core)

		_, compact_err := xitdb.database_compact(&db, &target_core)
		testing.expect_value(t, compact_err, xitdb.Error(xitdb.Xitdb_Error.Invalid_BTree_Node))
	}
}
