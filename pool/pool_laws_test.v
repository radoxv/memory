module pool

fn next_rand(state u64) u64 {
	mut rng := state
	rng ^= rng << 13
	rng ^= rng >> 7
	rng ^= rng << 17
	return rng
}

fn test_law_pool_conservation_and_reference_oracle() {
	seed := u64(0x9e3779b97f4a7c15)
	mut rng := seed
	cap_n := 16

	mut p := new_pool[u64](PoolConfig{
		capacity:        cap_n
		zero_on_release: true
	}) or {
		unsafe { err.free() }
		assert false, 'seed=${seed} step=-1'
		return
	}
	defer {
		p.destroy()
	}

	mut leases := []Lease[u64]{len: cap_n, cap: cap_n}
	mut active := []bool{len: cap_n, cap: cap_n}
	mut model_vals := []u64{len: cap_n, cap: cap_n}
	mut model_in_use := 0

	for step := 0; step < 500; step++ {
		rng = next_rand(rng)
		op := rng % 3
		rng = next_rand(rng)
		slot_pick := int(rng % u64(cap_n))
		if op == 0 {
			// Acquire into first free model slot if any, else verify exhaustion.
			mut free_idx := -1
			for i := 0; i < cap_n; i++ {
				if !active[i] {
					free_idx = i
					break
				}
			}
			l, ok := p.try_acquire() or {
				unsafe { err.free() }
				assert false, 'seed=${seed} step=${step}'
				return
			}
			if free_idx < 0 {
				assert !ok, 'seed=${seed} step=${step}'
			} else {
				assert ok, 'seed=${seed} step=${step}'
				rng = next_rand(rng)
				val := rng | 1
				mut ml := l
				ml.set(val) or {
					unsafe { err.free() }
					assert false, 'seed=${seed} step=${step}'
				}
				leases[free_idx] = ml
				active[free_idx] = true
				model_vals[free_idx] = val
				model_in_use++
			}
		} else if op == 1 {
			if active[slot_pick] {
				got := leases[slot_pick].get() or {
					unsafe { err.free() }
					assert false, 'seed=${seed} step=${step}'
					u64(0)
				}
				assert got == model_vals[slot_pick], 'seed=${seed} step=${step}'
				rng = next_rand(rng)
				new_val := rng
				leases[slot_pick].set(new_val) or {
					unsafe { err.free() }
					assert false, 'seed=${seed} step=${step}'
				}
				model_vals[slot_pick] = new_val
			}
		} else {
			if active[slot_pick] {
				leases[slot_pick].close()
				// Idempotent second close.
				leases[slot_pick].close()
				assert !leases[slot_pick].is_active(), 'seed=${seed} step=${step}'
				active[slot_pick] = false
				model_in_use--
			}
		}

		st := p.stats()
		assert st.capacity == cap_n, 'seed=${seed} step=${step}'
		assert st.in_use == model_in_use, 'seed=${seed} step=${step}'
		assert st.available == cap_n - model_in_use, 'seed=${seed} step=${step}'
		assert st.in_use + st.available == st.capacity, 'seed=${seed} step=${step}'
	}

	for i := 0; i < cap_n; i++ {
		if active[i] {
			leases[i].close()
		}
	}
	assert p.in_use() == 0, 'seed=${seed} step=-1'
	assert p.available() == cap_n, 'seed=${seed} step=-1'

	unsafe {
		leases.free()
		active.free()
		model_vals.free()
	}
}

fn test_law_buffer_pool_size_class_spill_and_alignment() {
	seed := u64(0x123456789abcdef1)
	mut rng := seed
	classes := [
		SizeClass{ block_size: 32, count: 2 },
		SizeClass{ block_size: 128, count: 2 },
		SizeClass{ block_size: 512, count: 1 },
	]

	mut bp_exact := new_buffer_pool(BufferPoolConfig{
		classes:         classes
		alignment:       64
		spill:           .exact_class
		zero_on_release: true
	}) or {
		unsafe { err.free() }
		assert false, 'seed=${seed} step=-1'
		return
	}
	defer {
		bp_exact.destroy()
	}

	// Exhaust class 0; class 1 has free blocks, but .exact_class must fail closed.
	mut e1 := bp_exact.acquire(20) or {
		unsafe { err.free() }
		assert false, 'seed=${seed} step=-1'
		return
	}
	mut e2 := bp_exact.acquire(32) or {
		unsafe { err.free() }
		assert false, 'seed=${seed} step=-1'
		return
	}
	if _ := bp_exact.acquire(1) {
		assert false, 'seed=${seed} step=-1'
	} else {
		code := err.code()
		unsafe { err.free() }
		assert code == err_exhausted, 'seed=${seed} step=-1'
	}
	e1.close()
	e2.close()

	mut bp_spill := new_buffer_pool(BufferPoolConfig{
		classes:         classes
		alignment:       64
		spill:           .allow_larger_class
		zero_on_release: true
	}) or {
		unsafe { err.free() }
		assert false, 'seed=${seed} step=-1'
		return
	}
	defer {
		bp_spill.destroy()
	}

	mut held := []BufferLease{len: 5, cap: 5}
	mut held_active := []bool{len: 5, cap: 5}
	for step := 0; step < 5; step++ {
		rng = next_rand(rng)
		req := u64(1) + (rng % 32)
		mut bl := bp_spill.acquire(req) or {
			unsafe { err.free() }
			assert false, 'seed=${seed} step=${step}'
			return
		}
		assert bl.class_size() >= req, 'seed=${seed} step=${step}'
		assert bl.alignment() == 64, 'seed=${seed} step=${step}'
		v := bl.as_view() or {
			unsafe { err.free() }
			assert false, 'seed=${seed} step=${step}'
			return
		}
		addr := v.address() or {
			unsafe { err.free() }
			assert false, 'seed=${seed} step=${step}'
			return
		}
		assert addr % 64 == 0, 'seed=${seed} step=${step}'
		held[step] = bl
		held_active[step] = true
	}
	for i := 0; i < 5; i++ {
		if held_active[i] {
			held[i].close()
		}
	}
	unsafe {
		held.free()
		held_active.free()
		classes.free()
	}
}

fn test_law_slab_bitmap_generation_consistency() ! {
	seed := u64(0xdeadbeefcafebabe)
	mut rng := seed
	cap_n := 100

	mut s := unsafe { &Slab[u64](voidptr(vcalloc(int(sizeof(Slab[u64]))))) }
	if s == unsafe { nil } {
		panic('test slab allocation failed')
	}
	unsafe {
		*s = new_slab[u64](SlabConfig{
			capacity:       cap_n
			alignment:      32
			zero_on_remove: true
		})!
	}
	defer {
		s.destroy()
		unsafe { free(s) }
	}

	mut model_toks := []SlotToken{len: cap_n, cap: cap_n}
	mut model_used := []bool{len: cap_n, cap: cap_n}
	mut model_vals := []u64{len: cap_n, cap: cap_n}
	mut model_len := 0

	for step := 0; step < 600; step++ {
		rng = next_rand(rng)
		op := rng % 3
		if op == 0 {
			rng = next_rand(rng)
			val := rng
			if model_len == cap_n {
				if _ := s.insert(val) {
					assert false, 'seed=${seed} step=${step}'
				} else {
					code := err.code()
					unsafe { err.free() }
					assert code == err_exhausted, 'seed=${seed} step=${step}'
				}
			} else {
				tok := s.insert(val) or {
					unsafe { err.free() }
					assert false, 'seed=${seed} step=${step}'
					return
				}
				idx := tok.index()
				assert idx >= 0 && idx < cap_n, 'seed=${seed} step=${step}'
				assert !model_used[idx], 'seed=${seed} step=${step}'
				model_toks[idx] = tok
				model_used[idx] = true
				model_vals[idx] = val
				model_len++
			}
		} else if op == 1 {
			rng = next_rand(rng)
			pick := int(rng % u64(cap_n))
			if model_used[pick] {
				got := s.get(model_toks[pick]) or {
					unsafe { err.free() }
					assert false, 'seed=${seed} step=${step}'
					u64(0)
				}
				assert got == model_vals[pick], 'seed=${seed} step=${step}'
			}
		} else {
			rng = next_rand(rng)
			pick := int(rng % u64(cap_n))
			if model_used[pick] {
				old_tok := model_toks[pick]
				rem := s.remove(old_tok) or {
					unsafe { err.free() }
					assert false, 'seed=${seed} step=${step}'
					u64(0)
				}
				assert rem == model_vals[pick], 'seed=${seed} step=${step}'
				assert !s.contains(old_tok), 'seed=${seed} step=${step}'
				model_used[pick] = false
				model_len--
			}
		}

		// Audit popcount(bitmap) == slab.len() == model_len.
		mut pop := 0
		for i := 0; i < cap_n; i++ {
			occ := s.is_occupied(i) or {
				unsafe { err.free() }
				assert false, 'seed=${seed} step=${step}'
				false
			}
			assert occ == model_used[i], 'seed=${seed} step=${step}'
			if occ {
				pop++
			}
		}
		assert pop == model_len, 'seed=${seed} step=${step}'
		assert s.len() == model_len, 'seed=${seed} step=${step}'
	}

	unsafe {
		model_toks.free()
		model_used.free()
		model_vals.free()
	}
}
