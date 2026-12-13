module memory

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

fn test_law_alignment_arithmetic_algebra() ! {
	seed := u64(0x9e3779b97f4a7c15)
	mut rng := Prng{
		s: seed
	}

	for k := 0; k <= 63; k++ {
		a := u64(1) << u64(k)
		assert is_power_of_two(a), 'seed=${seed} step=${k}'

		for iter := 0; iter < 16; iter++ {
			step := k * 16 + iter
			r := rng.next()
			x := if a == 1 {
				r
			} else {
				r & ~(a - 1) - (r % a)
			}
			val := if iter == 0 {
				u64(0)
			} else if iter == 1 && a > 1 {
				a - 1
			} else {
				x
			}

			down := align_down(val, a)!
			assert down <= val, 'seed=${seed} step=${step}'
			assert (down & (a - 1)) == 0, 'seed=${seed} step=${step}'

			if val <= max_u64 - (a - 1) {
				up := align_up(val, a)!
				assert val <= up, 'seed=${seed} step=${step}'
				assert (up & (a - 1)) == 0, 'seed=${seed} step=${step}'
				diff := up - down
				assert diff == 0 || diff == a, 'seed=${seed} step=${step}'

				pad := padding_for(val, a)!
				assert pad == up - val, 'seed=${seed} step=${step}'
				assert pad < a, 'seed=${seed} step=${step}'

				up2 := align_up(up, a)!
				assert up2 == up, 'seed=${seed} step=${step}'
			}
		}
	}
}

fn run_law_buffer_view_copy_oracle(mut buf AlignedBuffer[u8], mut oracle []u8, mut tmp []u8, seed u64, n int) ! {
	mut rng := Prng{
		s: seed
	}
	// Initialize both with deterministic bytes.
	for i := 0; i < n; i++ {
		v := u8(rng.next() & 0xff)
		buf.set(i, v)!
		oracle[i] = v
	}

	for step := 0; step < 120; step++ {
		op := rng.next() % 4
		if op == 0 {
			// Single element write.
			idx := int(rng.next() % u64(n))
			val := u8(rng.next() & 0xff)
			buf.set(idx, val)!
			oracle[idx] = val
		} else if op == 1 {
			// Subview read check + shifted alignment check.
			a := int(rng.next() % u64(n + 1))
			b := a + int(rng.next() % u64(n - a + 1))
			v := buf.view(a, b)!
			assert v.len() == b - a, 'seed=${seed} step=${step}'
			for k := 0; k < v.len(); k++ {
				got := v.at(k)!
				assert got == oracle[a + k], 'seed=${seed} step=${step}'
			}
		} else {
			// Overlapping or disjoint copy_into vs independent oracle.
			len_c := int(rng.next() % u64(n / 2 + 1))
			src_start := int(rng.next() % u64(n - len_c + 1))
			dst_start := int(rng.next() % u64(n - len_c + 1))

			src := buf.view(src_start, src_start + len_c)!
			mut dst := buf.mut_view(dst_start, dst_start + len_c)!

			overlaps := len_c > 0 && ((src_start <= dst_start && dst_start - src_start < len_c)
				|| (dst_start < src_start && src_start - dst_start < len_c))

			if op == 2 {
				if copied := src.copy_into(mut dst, .forbid_overlap) {
					assert !overlaps, 'seed=${seed} step=${step}'
					assert copied == len_c, 'seed=${seed} step=${step}'
					for k := 0; k < len_c; k++ {
						tmp[k] = oracle[src_start + k]
					}
					for k := 0; k < len_c; k++ {
						oracle[dst_start + k] = tmp[k]
					}
				} else {
					assert overlaps, 'seed=${seed} step=${step}'
					assert err.code() == err_overlap_denied, 'seed=${seed} step=${step}'
					unsafe {
						err.free()
					}
				}
			} else {
				copied := src.copy_into(mut dst, .allow_overlap)!
				assert copied == len_c, 'seed=${seed} step=${step}'
				for k := 0; k < len_c; k++ {
					tmp[k] = oracle[src_start + k]
				}
				for k := 0; k < len_c; k++ {
					oracle[dst_start + k] = tmp[k]
				}
			}
		}

		// Full buffer-oracle equivalence check after every step.
		for i := 0; i < n; i++ {
			got := buf.at(i)!
			if got != oracle[i] {
				assert false, 'seed=${seed} step=${step}'
			}
		}
	}
}

fn test_law_buffer_view_copy_oracle() ! {
	seed := u64(0x243f6a8885a308d3)
	n := 32

	mut buf := aligned[u8](n, 64)!
	mut oracle := []u8{len: n, cap: n}
	mut tmp := []u8{len: n, cap: n}
	defer {
		buf.destroy()
		unsafe {
			oracle.free()
			tmp.free()
		}
	}

	run_law_buffer_view_copy_oracle(mut buf, mut oracle, mut tmp, seed, n)!
}

fn test_law_allocator_accounting_oracle() ! {
	seed := u64(0x13198a2e03707344)
	mut rng := Prng{
		s: seed
	}
	max_bytes := u64(512)
	max_slots := 8

	mut alloc := new_heap_allocator(AllocatorConfig{
		max_bytes:       max_bytes
		max_alignment:   64
		max_allocations: max_slots
	})!

	mut blocks := []Allocation{len: max_slots, cap: max_slots}
	mut slot_live := []bool{len: max_slots, cap: max_slots}
	mut slot_size := []u64{len: max_slots, cap: max_slots}
	mut slot_reserved := []u64{len: max_slots, cap: max_slots}
	defer {
		for i := 0; i < max_slots; i++ {
			blocks[i].close()
		}
		alloc.destroy()
		unsafe {
			blocks.free()
			slot_live.free()
			slot_size.free()
			slot_reserved.free()
		}
	}

	mut oracle_live_bytes := u64(0)
	mut oracle_reserved := u64(0)
	mut oracle_live_count := u64(0)
	mut oracle_total_allocs := u64(0)
	mut oracle_total_frees := u64(0)
	mut oracle_total_payload_alloc := u64(0)
	mut oracle_total_payload_freed := u64(0)
	mut oracle_total_backing_alloc := u64(0)
	mut oracle_total_backing_freed := u64(0)
	mut oracle_peak_live_bytes := u64(0)
	expected_id := alloc.stats().allocator_id
	assert expected_id > 0
	aligns := [u64(1), 2, 4, 8, 16, 32, 64]!

	for step := 0; step < 200; step++ {
		idx := int(rng.next() % u64(max_slots))
		if !slot_live[idx] {
			size := (rng.next() % 96) + 1
			align := aligns[int(rng.next() % u64(aligns.len))]
			total := size + align - 1
			should_succeed := oracle_live_count < u64(max_slots)
				&& total <= max_bytes - oracle_reserved

			if blk := alloc.alloc(size, align) {
				if !should_succeed {
					assert false, 'seed=${seed} step=${step}'
				}
				addr := blk.address()!
				assert addr % align == 0, 'seed=${seed} step=${step}'
				blocks[idx] = blk
				slot_live[idx] = true
				slot_size[idx] = size
				slot_reserved[idx] = total
				oracle_live_bytes += size
				oracle_reserved += total
				oracle_live_count++
				oracle_total_allocs++
				oracle_total_payload_alloc += size
				oracle_total_backing_alloc += total
				if oracle_live_bytes > oracle_peak_live_bytes {
					oracle_peak_live_bytes = oracle_live_bytes
				}
			} else {
				if should_succeed {
					assert false, 'seed=${seed} step=${step}'
				}
				assert err.code() == err_limit_exceeded, 'seed=${seed} step=${step}'
				unsafe {
					err.free()
				}
			}
		} else {
			if (rng.next() & 1) == 0 {
				alloc.release(mut blocks[idx])!
			} else {
				blocks[idx].close()
			}
			slot_live[idx] = false
			oracle_live_bytes -= slot_size[idx]
			oracle_reserved -= slot_reserved[idx]
			oracle_live_count--
			oracle_total_frees++
			oracle_total_payload_freed += slot_size[idx]
			oracle_total_backing_freed += slot_reserved[idx]
		}

		st := alloc.stats()
		assert st.allocator_id == expected_id, 'seed=${seed} step=${step}'
		assert st.epoch == 1, 'seed=${seed} step=${step}'
		assert !st.counters_overflowed, 'seed=${seed} step=${step}'
		assert st.live_bytes == oracle_live_bytes, 'seed=${seed} step=${step}'
		assert st.reserved_bytes == oracle_reserved, 'seed=${seed} step=${step}'
		assert st.live_allocations == oracle_live_count, 'seed=${seed} step=${step}'
		assert st.total_allocations == oracle_total_allocs, 'seed=${seed} step=${step}'
		assert st.total_frees == oracle_total_frees, 'seed=${seed} step=${step}'
		assert st.total_payload_bytes_allocated == oracle_total_payload_alloc, 'seed=${seed} step=${step}'
		assert st.total_payload_bytes_freed == oracle_total_payload_freed, 'seed=${seed} step=${step}'
		assert st.total_backing_bytes_allocated == oracle_total_backing_alloc, 'seed=${seed} step=${step}'
		assert st.total_backing_bytes_freed == oracle_total_backing_freed, 'seed=${seed} step=${step}'
		assert st.peak_live_bytes == oracle_peak_live_bytes, 'seed=${seed} step=${step}'
		assert st.total_allocations - st.total_frees == st.live_allocations, 'seed=${seed} step=${step}'
		assert st.total_payload_bytes_allocated - st.total_payload_bytes_freed == st.live_bytes, 'seed=${seed} step=${step}'
		assert st.total_backing_bytes_allocated - st.total_backing_bytes_freed == st.reserved_bytes, 'seed=${seed} step=${step}'
		assert st.peak_live_bytes >= st.live_bytes, 'seed=${seed} step=${step}'
		assert st.total_backing_bytes_allocated >= st.total_payload_bytes_allocated, 'seed=${seed} step=${step}'
		assert st.total_backing_bytes_freed >= st.total_payload_bytes_freed, 'seed=${seed} step=${step}'
		assert st.live_bytes <= st.reserved_bytes, 'seed=${seed} step=${step}'
		assert st.reserved_bytes <= st.max_bytes, 'seed=${seed} step=${step}'
	}
}

fn run_law_zeroize_oracle(mut buf AlignedBuffer[u8], mut oracle []u8, seed u64, n int) ! {
	mut rng := Prng{
		s: seed
	}
	base := buf.address()!
	for step := 0; step < 128; step++ {
		for i := 0; i < n; i++ {
			v := u8((rng.next() & 0xff) | 1)
			buf.set(i, v)!
			oracle[i] = v
		}
		off := int(rng.next() % u64(n + 1))
		span := if step % 8 == 0 {
			0
		} else {
			int(rng.next() % u64(n - off + 1))
		}
		ptr := unsafe { &u8(voidptr(base + u64(off))) }
		zeroize_raw_bytes(ptr, u64(span))
		for k := off; k < off + span; k++ {
			oracle[k] = 0
		}
		for i := 0; i < n; i++ {
			got := buf.at(i)!
			assert got == oracle[i], 'seed=${seed} step=${step} idx=${i}'
		}
	}
}

fn test_law_zeroize_aligned_and_unaligned_slices() ! {
	seed := u64(0x6c62272e07bb0142)
	n := 131
	mut buf := aligned[u8](n, 64)!
	mut oracle := []u8{len: n, cap: n}
	defer {
		buf.destroy()
		unsafe { oracle.free() }
	}
	run_law_zeroize_oracle(mut buf, mut oracle, seed, n)!
}
