module layout

import memory
import base.errors

struct Align8Struct {
	a u64
	b u32
}

struct LargeSlot {
mut:
	words [16]u64
}

fn expect_err_code(err IError, expected_code int) {
	assert err.code() == expected_code
	errors.destroy_error(err)
}

fn test_layout_from_size_align_and_layout_of() ! {
	mut l := from_size_align(5, 4)!
	assert l.is_valid()
	assert l.size_bytes() == 5
	assert l.alignment() == 4
	assert l.stride_bytes() == 8
	assert l.padding_bytes() == 3
	assert l.field_count() == 0
	l.destroy()
	l.destroy()
	assert !l.is_valid()
	assert l.size_bytes() == 0
	assert l.alignment() == 0
	assert l.stride_bytes() == 0
	assert l.padding_bytes() == 0

	if _ := from_size_align(0, 4) {
		assert false
	} else {
		expect_err_code(err, err_invalid_layout)
	}
	if _ := from_size_align(8, 3) {
		assert false
	} else {
		expect_err_code(err, err_invalid_layout)
	}
	if _ := from_size_align(max_u64, 2) {
		assert false
	} else {
		expect_err_code(err, err_overflow)
	}

	mut lt := layout_of[Align8Struct](16)!
	assert lt.is_valid()
	assert lt.alignment() == 16
	assert lt.size_bytes() == u64(sizeof(Align8Struct))
	assert lt.stride_bytes() % 16 == 0
	lt.destroy()

	// Under-aligned relative to memory.align_of[Align8Struct]() (8) must fail.
	if _ := layout_of[Align8Struct](4) {
		assert false
	} else {
		expect_err_code(err, err_invalid_layout)
	}
	if _ := layout_of[Align8Struct](6) {
		assert false
	} else {
		expect_err_code(err, err_invalid_layout)
	}
}

fn test_compute_layout_and_array_layout() ! {
	mut specs := []FieldSpec{cap: 3}
	defer {
		unsafe { specs.free() }
	}
	specs << FieldSpec{
		size:  1
		align: 1
	}
	specs << FieldSpec{
		size:  8
		align: 8
	}
	specs << FieldSpec{
		size:  2
		align: 2
	}
	mut l := compute_layout(specs)!
	defer {
		l.destroy()
	}

	assert l.is_valid()
	assert l.field_count() == 3
	assert l.field_offset(0)! == 0
	assert l.field_offset(1)! == 8
	assert l.field_offset(2)! == 16
	assert l.alignment() == 8
	assert l.size_bytes() == 24
	assert l.stride_bytes() == 24
	assert l.padding_bytes() == 13

	if _ := l.field_offset(-1) {
		assert false
	} else {
		expect_err_code(err, err_out_of_bounds)
	}
	if _ := l.field_offset(3) {
		assert false
	} else {
		expect_err_code(err, err_out_of_bounds)
	}

	mut arr := l.array_layout(4)!
	assert arr.is_valid()
	assert arr.size_bytes() == 96
	assert arr.stride_bytes() == 96
	assert arr.alignment() == 8
	assert arr.padding_bytes() == 0
	arr.destroy()

	if _ := l.array_layout(0) {
		assert false
	} else {
		expect_err_code(err, err_invalid_layout)
	}
	if _ := l.array_layout(max_u64) {
		assert false
	} else {
		expect_err_code(err, err_overflow)
	}

	l.destroy()
	l.destroy()
	assert !l.is_valid()

	if _ := l.field_offset(0) {
		assert false
	} else {
		expect_err_code(err, err_uninitialized)
	}
	if _ := l.array_layout(2) {
		assert false
	} else {
		expect_err_code(err, err_uninitialized)
	}

	empty_specs := []FieldSpec{}
	if _ := compute_layout(empty_specs) {
		assert false
	} else {
		expect_err_code(err, err_invalid_layout)
	}

	mut bad_specs := []FieldSpec{cap: 2}
	bad_specs << FieldSpec{
		size:  4
		align: 4
	}
	bad_specs << FieldSpec{
		size:  0
		align: 4
	}
	if _ := compute_layout(bad_specs) {
		assert false
	} else {
		expect_err_code(err, err_invalid_layout)
	}
	unsafe {
		bad_specs.free()
	}
}

fn test_padded_and_padded_array() ! {
	mut p := padded[u64](42, 64)!
	assert p.is_valid()
	assert p.line_size() == 64
	assert p.stride_bytes() == 64
	assert p.get()! == 42
	assert p.address()! % 64 == 0
	p.set(99)!
	assert p.get()! == 99
	p.destroy()
	p.destroy()
	assert !p.is_valid()
	assert p.line_size() == 0
	assert p.stride_bytes() == 0

	if _ := p.get() {
		assert false
	} else {
		expect_err_code(err, err_uninitialized)
	}
	if _ := p.set(1) {
		assert false
	} else {
		expect_err_code(err, err_uninitialized)
	}
	if _ := p.address() {
		assert false
	} else {
		expect_err_code(err, err_uninitialized)
	}

	// Invalid line_size cases: 0, non-power-of-two, < align_of[u64](), > max_alignment.
	if _ := padded[u64](1, 0) {
		assert false
	} else {
		expect_err_code(err, err_invalid_line_size)
	}
	if _ := padded[u64](1, 48) {
		assert false
	} else {
		expect_err_code(err, err_invalid_line_size)
	}
	if _ := padded[u64](1, 4) {
		assert false
	} else {
		expect_err_code(err, err_invalid_line_size)
	}
	if _ := padded[u64](1, memory.max_alignment * 2) {
		assert false
	} else {
		expect_err_code(err, err_invalid_line_size)
	}

	// PaddedArray with line_size = 64 and 128.
	mut arr64 := padded_array[u64](4, 64)!
	assert arr64.is_valid()
	assert arr64.len() == 4
	assert arr64.line_size() == 64
	assert arr64.stride_bytes() == 64
	for i in 0 .. 4 {
		assert arr64.at(i)! == 0
		arr64.set(i, u64(100 + i))!
		assert arr64.at(i)! == u64(100 + i)
		assert arr64.slot_address(i)! % 64 == 0
	}
	if _ := arr64.at(4) {
		assert false
	} else {
		expect_err_code(err, err_out_of_bounds)
	}
	if _ := arr64.set(-1, 5) {
		assert false
	} else {
		expect_err_code(err, err_out_of_bounds)
	}
	if _ := arr64.slot_address(4) {
		assert false
	} else {
		expect_err_code(err, err_out_of_bounds)
	}
	arr64.destroy()
	arr64.destroy()
	assert !arr64.is_valid()

	mut arr128 := padded_array[u64](3, 128)!
	assert arr128.stride_bytes() == 128
	assert arr128.slot_address(1)! - arr128.slot_address(0)! == 128
	arr128.destroy()

	// Struct larger than line_size (128 bytes > 64 bytes -> stride 128, disjoint cache lines).
	mut large := padded_array[LargeSlot](3, 64)!
	assert large.stride_bytes() == 128
	mut s0 := LargeSlot{}
	s0.words[0] = 0xCAFE
	s0.words[15] = 0xBEEF
	large.set(0, s0)!
	got0 := large.at(0)!
	assert got0.words[0] == 0xCAFE && got0.words[15] == 0xBEEF
	assert large.slot_address(0)! % 64 == 0
	assert large.slot_address(1)! - large.slot_address(0)! == 128
	assert large.slot_address(0)! / 64 != large.slot_address(1)! / 64
	large.destroy()

	if _ := padded_array[u64](0, 64) {
		assert false
	} else {
		expect_err_code(err, err_invalid_layout)
	}
	if _ := padded_array[u64]((max_int / 64) + 1, 64) {
		assert false
	} else {
		expect_err_code(err, err_limit_exceeded)
	}
}

fn test_block_layout_and_blocks() ! {
	geom := new_block_layout(10, 4)!
	assert geom.is_valid()
	assert geom.total_len() == 10
	assert geom.lanes() == 4
	assert geom.block_count() == 3
	assert geom.full_block_count() == 2
	assert geom.tail_len() == 2
	assert geom.padded_len() == 12
	assert geom.block_valid_len(0)! == 4
	assert geom.block_valid_len(1)! == 4
	assert geom.block_valid_len(2)! == 2

	if _ := geom.block_valid_len(3) {
		assert false
	} else {
		expect_err_code(err, err_out_of_bounds)
	}
	if _ := new_block_layout(-1, 4) {
		assert false
	} else {
		expect_err_code(err, err_invalid_layout)
	}
	if _ := new_block_layout(10, 0) {
		assert false
	} else {
		expect_err_code(err, err_invalid_lanes)
	}
	// Overflow near max_int.
	if _ := new_block_layout(max_int, 2) {
		assert false
	} else {
		expect_err_code(err, err_overflow)
	}

	// Empty Blocks[T] with 0 heap allocations.
	empty_items := []u64{}
	mut eb := block[u64](empty_items, 4, 16)!
	assert eb.is_valid()
	assert eb.len() == 0
	assert eb.lanes() == 4
	assert eb.alignment() == 16
	assert eb.block_count() == 0
	assert eb.full_block_count() == 0
	assert eb.tail_len() == 0
	mut dst_buf := memory.buffer[u64](4)!
	mut dst_mv := dst_buf.as_mut_view()!
	assert eb.flatten_into(mut dst_mv)! == 0
	dst_buf.destroy()
	eb.destroy()
	eb.destroy()
	assert !eb.is_valid()

	// Populated Blocks[u64] with partial tail.
	mut items := []u64{cap: 6}
	defer {
		unsafe { items.free() }
	}
	for i in 1 .. 7 {
		items << u64(i * 10)
	}
	mut b := block[u64](items, 4, 32)!
	defer {
		b.destroy()
	}
	assert b.is_valid()
	assert b.len() == 6
	assert b.block_count() == 2
	assert b.full_block_count() == 1
	assert b.tail_len() == 2

	bv1 := b.block_view(1)!
	assert bv1.len() == 4
	assert bv1.at(0)! == 50
	assert bv1.at(1)! == 60
	assert bv1.at(2)! == 0
	assert bv1.at(3)! == 0

	bvv1 := b.block_valid_view(1)!
	assert bvv1.len() == 2
	assert bvv1.at(0)! == 50
	assert bvv1.at(1)! == 60

	b.set(5, 777)!
	assert b.at(5)! == 777

	mut small_dst := memory.buffer[u64](5)!
	mut small_mv := small_dst.as_mut_view()!
	if _ := b.flatten_into(mut small_mv) {
		assert false
	} else {
		expect_err_code(err, err_column_length_mismatch)
	}
	small_dst.destroy()

	mut full_dst := memory.buffer[u64](6)!
	mut full_mv := full_dst.as_mut_view()!
	copied := b.flatten_into(mut full_mv)!
	assert copied == 6
	assert full_dst.at(0)! == 10
	assert full_dst.at(5)! == 777
	full_dst.destroy()

	if _ := b.at(6) {
		assert false
	} else {
		expect_err_code(err, err_out_of_bounds)
	}
	if _ := b.set(6, 1) {
		assert false
	} else {
		expect_err_code(err, err_out_of_bounds)
	}
	b.destroy()
	b.destroy()
	assert !b.is_valid()

	if _ := block[u64](empty_items, 4, 4) {
		assert false
	} else {
		expect_err_code(err, err_invalid_layout)
	}
}

fn test_soa_columns_and_soa_layout() ! {
	// Empty rows (row_count == 0) must be valid with 0 buffer allocations and valid empty views.
	mut es := new_soa_columns[u64](3, 0, 16)!
	assert es.is_valid()
	assert es.column_count() == 3
	assert es.row_count() == 0
	assert es.alignment() == 16
	assert es.verify_equal_lengths()
	ev := es.column_view(1)!
	assert ev.is_valid() && ev.len() == 0
	emv := es.column_mut_view(2)!
	assert emv.is_valid() && emv.len() == 0
	es.destroy()
	es.destroy()
	assert !es.is_valid()

	if _ := new_soa_columns[u64](0, 4, 8) {
		assert false
	} else {
		expect_err_code(err, err_invalid_layout)
	}
	if _ := new_soa_columns[u64](2, -1, 8) {
		assert false
	} else {
		expect_err_code(err, err_invalid_layout)
	}
	if _ := new_soa_columns[u64](2, 4, 4) {
		assert false
	} else {
		expect_err_code(err, err_invalid_layout)
	}
	for bad_cols in [max_int, max_int / 2]! {
		if _ := new_soa_columns[u64](bad_cols, 0, 8) {
			assert false
		} else {
			expect_err_code(err, err_overflow)
		}
	}

	mut s := new_soa_columns[u64](2, 3, 32)!
	assert s.verify_equal_lengths()
	s.set(0, 0, 111)!
	s.set(1, 2, 222)!

	// Error atomicity: mismatch AoS length leaves sentinel values untouched.
	mut bad_aos := memory.buffer[u64](5)!
	if _ := s.transpose_from_aos(bad_aos.as_view()!) {
		assert false
	} else {
		expect_err_code(err, err_column_length_mismatch)
	}
	mut bad_aos_mv := bad_aos.as_mut_view()!
	if _ := s.transpose_into_aos(mut bad_aos_mv) {
		assert false
	} else {
		expect_err_code(err, err_column_length_mismatch)
	}
	bad_aos.destroy()

	assert s.at(0, 0)! == 111
	assert s.at(1, 2)! == 222

	mut aos := memory.buffer[u64](6)!
	for i in 0 .. 6 {
		aos.set(i, u64(i + 1))!
	}
	s.transpose_from_aos(aos.as_view()!)!
	assert s.at(0, 0)! == 1
	assert s.at(1, 0)! == 2
	assert s.at(0, 1)! == 3
	assert s.at(1, 1)! == 4
	assert s.at(0, 2)! == 5
	assert s.at(1, 2)! == 6

	mut out_aos := memory.buffer[u64](6)!
	mut out_mv := out_aos.as_mut_view()!
	s.transpose_into_aos(mut out_mv)!
	for i in 0 .. 6 {
		assert out_aos.at(i)! == u64(i + 1)
	}
	aos.destroy()
	out_aos.destroy()
	s.destroy()
	s.destroy()

	// SoaLayout tests.
	mut col_specs := []ColumnSpec{cap: 2}
	defer {
		unsafe { col_specs.free() }
	}
	col_specs << ColumnSpec{
		elem_size: 1
		align:     1
	}
	col_specs << ColumnSpec{
		elem_size: 8
		align:     16
	}
	mut sl := new_soa_layout(col_specs, 5)!
	defer {
		sl.destroy()
	}
	assert sl.is_valid()
	assert sl.column_count() == 2
	assert sl.row_count() == 5
	assert sl.column_offset(0)! == 0
	assert sl.column_size_bytes(0)! == 5
	assert sl.column_offset(1)! == 16
	assert sl.column_size_bytes(1)! == 40
	assert sl.max_alignment() == 16
	assert sl.total_bytes() == 64

	if _ := sl.column_offset(2) {
		assert false
	} else {
		expect_err_code(err, err_out_of_bounds)
	}
	sl.destroy()
	sl.destroy()
	assert !sl.is_valid()
}
