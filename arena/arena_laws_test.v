module arena

import base.errors

struct ArenaLawPrng {
mut:
	s u64
}

fn (mut p ArenaLawPrng) next() u64 {
	mut x := p.s
	x ^= x << 13
	x ^= x >> 7
	x ^= x << 17
	p.s = x
	return x
}

struct LiveSpan {
	start u64
	end   u64
}

fn test_law_boundedness_and_alignment_monotonicity() ! {
	seeds := [u64(0x9e3779b97f4a7c15), 0x123456789abcdef0, 0xdeadbeefcafebabe]!
	aligns := [u64(1), 2, 4, 8, 16, 32, 64, 128, 256, 512, 1024, 4096]!
	cap := u64(8192)

	for seed in seeds {
		mut rng := ArenaLawPrng{
			s: seed
		}
		mut a := new(ArenaConfig{
			capacity:       cap
			base_alignment: 4096
			max_mark_depth: 8
			zero_on_reset:  true
		})!
		defer {
			a.destroy()
		}
		mut spans := []LiveSpan{cap: 256}
		defer {
			unsafe { spans.free() }
		}

		for step := 0; step < 200; step++ {
			al := aligns[int(rng.next() % u64(aligns.len))]
			sz := (rng.next() % 192) + 1
			prev_used := a.used_bytes()

			if rng.next() % 4 == 0 && al >= 8 {
				cnt := int((rng.next() % 16) + 1)
				if v := a.alloc_slice[u64](cnt, al) {
					addr := v.address()!
					assert addr % al == 0, 'seed=${seed} step=${step}'
					end := addr + v.size_bytes()
					for sp in spans {
						assert end <= sp.start || addr >= sp.end, 'seed=${seed} step=${step}'
					}
					if spans.len < 256 {
						spans << LiveSpan{
							start: addr
							end:   end
						}
					}
				} else {
					assert err.code() == err_out_of_memory, 'seed=${seed} step=${step}'
					errors.destroy_error(err)
					assert a.used_bytes() == prev_used, 'seed=${seed} step=${step}'
				}
			} else {
				if v := a.alloc_bytes(sz, al) {
					addr := v.address()!
					assert addr % al == 0, 'seed=${seed} step=${step}'
					end := addr + v.size_bytes()
					for sp in spans {
						assert end <= sp.start || addr >= sp.end, 'seed=${seed} step=${step}'
					}
					if spans.len < 256 {
						spans << LiveSpan{
							start: addr
							end:   end
						}
					}
				} else {
					assert err.code() == err_out_of_memory, 'seed=${seed} step=${step}'
					errors.destroy_error(err)
					assert a.used_bytes() == prev_used, 'seed=${seed} step=${step}'
				}
			}

			assert a.used_bytes() <= a.capacity_bytes(), 'seed=${seed} step=${step}'
			assert a.used_bytes() + a.remaining_bytes() == a.capacity_bytes(), 'seed=${seed} step=${step}'
		}
	}
}

struct OracleMark {
	mark   Mark
	offset u64
}

fn test_law_mark_stack_and_branch_invalidation_oracle() ! {
	seeds := [u64(0x517cc1b727220a95), 0xfeedface12345678]!
	max_depth := 8
	cap := u64(4096)

	for seed in seeds {
		mut rng := ArenaLawPrng{
			s: seed
		}
		mut a := unsafe { &Arena(voidptr(vcalloc(int(sizeof(Arena))))) }
		if a == unsafe { nil } {
			panic('test arena allocation failed')
		}
		defer {
			a.destroy()
			unsafe { free(a) }
		}
		unsafe {
			*a = new(ArenaConfig{
				capacity:       cap
				base_alignment: 64
				max_mark_depth: max_depth
				zero_on_reset:  true
			})!
		}

		mut oracle_stack := []OracleMark{cap: max_depth}
		mut stale_marks := []Mark{cap: 512}
		defer {
			unsafe {
				oracle_stack.free()
				stale_marks.free()
			}
		}
		mut oracle_gen := u64(0)

		for step := 0; step < 300; step++ {
			op := rng.next() % 10
			if op < 4 {
				// Allocate random bytes.
				sz := (rng.next() % 128) + 1
				al := u64(1) << u64(rng.next() % 6)
				before := a.used_bytes()
				if _ := a.alloc_bytes(sz, al) {
					assert a.used_bytes() >= before + sz, 'seed=${seed} step=${step}'
				} else {
					assert err.code() == err_out_of_memory, 'seed=${seed} step=${step}'
					errors.destroy_error(err)
					assert a.used_bytes() == before, 'seed=${seed} step=${step}'
				}
			} else if op < 7 {
				// Push mark.
				if m := a.mark() {
					assert oracle_stack.len < max_depth, 'seed=${seed} step=${step}'
					assert m.offset() == a.used_bytes(), 'seed=${seed} step=${step}'
					assert m.generation() == oracle_gen, 'seed=${seed} step=${step}'
					oracle_stack << OracleMark{
						mark:   m
						offset: a.used_bytes()
					}
				} else {
					assert err.code() == err_mark_depth_exceeded, 'seed=${seed} step=${step}'
					errors.destroy_error(err)
					assert oracle_stack.len == max_depth, 'seed=${seed} step=${step}'
				}
			} else if op < 9 {
				// Reset to a live mark (if any) and retire popped marks.
				if oracle_stack.len > 0 {
					idx := int(rng.next() % u64(oracle_stack.len))
					target := oracle_stack[idx]
					a.reset_to(target.mark)!
					assert a.used_bytes() == target.offset, 'seed=${seed} step=${step}'
					assert a.mark_depth() == idx, 'seed=${seed} step=${step}'
					for j := idx; j < oracle_stack.len; j++ {
						if stale_marks.len < 512 {
							stale_marks << oracle_stack[j].mark
						}
					}
					unsafe { oracle_stack.trim(idx) }
				}
			} else {
				// Full reset.
				a.reset()!
				oracle_gen++
				assert a.generation() == oracle_gen, 'seed=${seed} step=${step}'
				assert a.used_bytes() == 0, 'seed=${seed} step=${step}'
				assert a.mark_depth() == 0, 'seed=${seed} step=${step}'
				for j := 0; j < oracle_stack.len; j++ {
					if stale_marks.len < 512 {
						stale_marks << oracle_stack[j].mark
					}
				}
				oracle_stack.clear()
			}

			// Probe a random stale mark and verify rejection without state mutation.
			if stale_marks.len > 0 {
				s_idx := int(rng.next() % u64(stale_marks.len))
				sm := stale_marks[s_idx]
				u_before := a.used_bytes()
				d_before := a.mark_depth()
				if _ := a.reset_to(sm) {
					assert false, 'seed=${seed} step=${step}'
				} else {
					assert err.code() == err_invalid_mark, 'seed=${seed} step=${step}'
					errors.destroy_error(err)
				}
				assert a.used_bytes() == u_before, 'seed=${seed} step=${step}'
				assert a.mark_depth() == d_before, 'seed=${seed} step=${step}'
			}

			assert a.mark_depth() == oracle_stack.len, 'seed=${seed} step=${step}'
		}
	}
}

struct LawFinalizerLog {
mut:
	items [16]int
	len   int
}

struct LawFinalizerArg {
	id  int
	log &LawFinalizerLog = unsafe { nil }
}

fn law_finalizer_cb(user_data voidptr) {
	arg := unsafe { &LawFinalizerArg(user_data) }
	mut log := arg.log
	if log.len < 16 {
		log.items[log.len] = arg.id
		log.len++
	}
}

fn test_law_region_lifo_finalizer_order() ! {
	max_fin := 12
	seed := u64(max_fin)
	for step := 0; step <= max_fin; step++ {
		count := step
		mut log := unsafe { &LawFinalizerLog(voidptr(vcalloc(int(sizeof(LawFinalizerLog))))) }
		if log == unsafe { nil } {
			panic('test finalizer log allocation failed')
		}
		mut args := []LawFinalizerArg{cap: max_fin}
		defer {
			unsafe {
				args.free()
				free(log)
			}
		}
		mut r := new_region(RegionConfig{
			arena:          ArenaConfig{
				capacity:       512
				base_alignment: 16
				max_mark_depth: 2
				zero_on_reset:  true
			}
			max_finalizers: max_fin
		})!
		defer {
			r.destroy()
		}
		for i := 0; i < count; i++ {
			args << LawFinalizerArg{
				id:  i
				log: log
			}
		}
		for i := 0; i < count; i++ {
			r.defer_cleanup(law_finalizer_cb, unsafe { voidptr(&args[i]) })!
		}
		assert r.finalizer_count() == count, 'seed=${seed} step=${step}'

		r.close()
		assert r.is_closed(), 'seed=${seed} step=${step}'
		assert r.finalizer_count() == 0, 'seed=${seed} step=${step}'
		assert log.len == count, 'seed=${seed} step=${step}'
		for i := 0; i < count; i++ {
			assert log.items[i] == count - 1 - i, 'seed=${seed} step=${step}'
		}

		// Idempotent close runs 0 additional finalizers.
		r.close()
		assert log.len == count, 'seed=${seed} step=${step}'

		r.destroy()
	}
}
