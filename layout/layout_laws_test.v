module layout

import memory

struct Prng {
mut:
	s u64
}

fn (mut p Prng) next() u64 {
	mut x := p.s
	x ^= x << 13
	x ^= x >> 7
	x ^= x << 17
	p.s = x
	return x
}

struct LargeLawSlot {
	words [16]u64
}

fn test_law_layout_padding_and_stride_conservation() ! {
	seed := u64(0x9e3779b97f4a7c15)
	mut rng := Prng{
		s: seed
	}
	aligns := [u64(1), 2, 4, 8, 16, 64]!

	for step := 0; step < 40; step++ {
		n := int(rng.next() % 8) + 1
		mut specs := []FieldSpec{cap: n}
		defer {
			unsafe { specs.free() }
		}
		mut sum_sizes := u64(0)
		for _ in 0 .. n {
			sz := (rng.next() % 64) + 1
			al := aligns[int(rng.next() % u64(aligns.len))]
			specs << FieldSpec{
				size:  sz
				align: al
			}
			sum_sizes += sz
		}
		mut l := compute_layout(specs)!
		defer {
			l.destroy()
		}
		assert l.is_valid(), 'seed=${seed} step=${step}'
		assert l.field_count() == n, 'seed=${seed} step=${step}'
		assert sum_sizes + l.padding_bytes() == l.size_bytes(), 'seed=${seed} step=${step}'
		assert l.stride_bytes() % l.alignment() == 0, 'seed=${seed} step=${step}'

		for i := 0; i < n; i++ {
			off := l.field_offset(i)!
			assert off % specs[i].align == 0, 'seed=${seed} step=${step}'
			if i + 1 < n {
				next_off := l.field_offset(i + 1)!
				assert off + specs[i].size <= next_off, 'seed=${seed} step=${step}'
			} else {
				assert off + specs[i].size <= l.size_bytes(), 'seed=${seed} step=${step}'
			}
		}
	}
}

fn test_law_false_sharing_cache_line_separation() ! {
	line_sizes := [u64(64), 128, 256]!
	for ls in line_sizes {
		seed := ls
		mut a_u8 := padded_array[u8](5, ls)!
		for i in 0 .. 5 {
			step := i
			addr := a_u8.slot_address(i)!
			assert addr % ls == 0, 'seed=${seed} step=${step}'
			if i > 0 {
				prev := a_u8.slot_address(i - 1)!
				assert addr - prev == a_u8.stride_bytes(), 'seed=${seed} step=${step}'
				assert a_u8.stride_bytes() >= ls, 'seed=${seed} step=${step}'
			}
			for j in 0 .. 5 {
				if i != j {
					assert a_u8.slot_address(i)! / ls != a_u8.slot_address(j)! / ls, 'seed=${seed} step=${step}'
				}
			}
		}
		a_u8.destroy()

		mut a_u64 := padded_array[u64](5, ls)!
		for i in 0 .. 5 {
			step := i
			addr := a_u64.slot_address(i)!
			assert addr % ls == 0, 'seed=${seed} step=${step}'
			for j in 0 .. 5 {
				if i != j {
					assert a_u64.slot_address(i)! / ls != a_u64.slot_address(j)! / ls, 'seed=${seed} step=${step}'
				}
			}
		}
		a_u64.destroy()

		mut a_large := padded_array[LargeLawSlot](4, ls)!
		for i in 0 .. 4 {
			step := i
			addr := a_large.slot_address(i)!
			assert addr % ls == 0, 'seed=${seed} step=${step}'
			assert a_large.stride_bytes() >= u64(sizeof(LargeLawSlot)), 'seed=${seed} step=${step}'
			assert a_large.stride_bytes() >= ls, 'seed=${seed} step=${step}'
			for j in 0 .. 4 {
				if i != j {
					assert a_large.slot_address(i)! / ls != a_large.slot_address(j)! / ls, 'seed=${seed} step=${step}'
				}
			}
		}
		a_large.destroy()
	}
}

fn test_law_aosoa_round_trip_and_tail_zeroing() ! {
	seed := u64(0x517cc1b727220a95)
	mut rng := Prng{
		s: seed
	}
	lanes_list := [1, 3, 4, 8, 16]!
	mut step := 0

	for lanes in lanes_list {
		lengths := [0, 1, if lanes > 1 { lanes - 1 } else { 1 }, lanes, lanes + 1, 3 * lanes + 2]!
		for total_len in lengths {
			mut oracle := []u64{cap: total_len}
			defer {
				unsafe { oracle.free() }
			}
			for _ in 0 .. total_len {
				oracle << rng.next()
			}

			mut b := block[u64](oracle, lanes, 32)!
			defer {
				b.destroy()
			}
			assert b.block_count() * b.lanes() >= total_len, 'seed=${seed} step=${step}'

			if total_len > 0 {
				mut dst_buf := memory.buffer[u64](total_len)!
				defer {
					dst_buf.destroy()
				}
				mut dst_mv := dst_buf.as_mut_view()!
				copied := b.flatten_into(mut dst_mv)!
				assert copied == total_len, 'seed=${seed} step=${step}'
				for i in 0 .. total_len {
					assert dst_buf.at(i)! == oracle[i], 'seed=${seed} step=${step}'
					assert b.at(i)! == oracle[i], 'seed=${seed} step=${step}'
				}

				for blk in 0 .. b.block_count() {
					bv := b.block_view(blk)!
					valid_n := b.block_valid_len(blk)!
					assert bv.len() == lanes, 'seed=${seed} step=${step}'
					for k in valid_n .. lanes {
						assert bv.at(k)! == 0, 'seed=${seed} step=${step}'
					}
				}
			}
			step++
		}
	}
}

fn test_law_soa_equal_length_and_transpose_round_trip() ! {
	seed := u64(0xd6e8feb86659fd93)
	mut rng := Prng{
		s: seed
	}
	rows_list := [0, 1, 7, 64]!
	aligns := [u64(8), 32, 64]!
	mut step := 0

	for cols in 1 .. 9 {
		for rows in rows_list {
			for align in aligns {
				mut s := new_soa_columns[u64](cols, rows, align)!
				assert s.verify_equal_lengths(), 'seed=${seed} step=${step}'
				for c in 0 .. cols {
					cv := s.column_view(c)!
					assert cv.len() == rows, 'seed=${seed} step=${step}'
				}

				if rows > 0 {
					total := cols * rows
					mut src_buf := memory.buffer[u64](total)!
					mut out_buf := memory.buffer[u64](total)!
					for i in 0 .. total {
						src_buf.set(i, rng.next())!
					}
					s.transpose_from_aos(src_buf.as_view()!)!
					mut out_mv := out_buf.as_mut_view()!
					s.transpose_into_aos(mut out_mv)!
					for i in 0 .. total {
						assert out_buf.at(i)! == src_buf.at(i)!, 'seed=${seed} step=${step}'
					}
					src_buf.destroy()
					out_buf.destroy()
				}
				s.destroy()
				step++
			}
		}
	}

	// SoaLayout disjoint & aligned column ranges.
	mut specs := []ColumnSpec{cap: 4}
	defer {
		unsafe { specs.free() }
	}
	specs << ColumnSpec{
		elem_size: 1
		align:     1
	}
	specs << ColumnSpec{
		elem_size: 4
		align:     4
	}
	specs << ColumnSpec{
		elem_size: 8
		align:     16
	}
	specs << ColumnSpec{
		elem_size: 3
		align:     8
	}
	mut sl := new_soa_layout(specs, 17)!
	defer {
		sl.destroy()
	}
	assert sl.total_bytes() % sl.max_alignment() == 0, 'seed=${seed} step=${step}'
	for i in 0 .. sl.column_count() {
		off := sl.column_offset(i)!
		sz := sl.column_size_bytes(i)!
		if i + 1 < sl.column_count() {
			assert off + sz <= sl.column_offset(i + 1)!, 'seed=${seed} step=${step}'
		} else {
			assert off + sz <= sl.total_bytes(), 'seed=${seed} step=${step}'
		}
	}
}
