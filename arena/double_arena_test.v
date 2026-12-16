module arena

import memory
import base.errors
import base.resources

fn da_expect_err(err IError, expected int) {
	code := err.code()
	errors.destroy_error(err)
	assert code == expected
}

fn test_double_arena_config_and_uninitialized() ! {
	if _ := new_double_arena(ArenaConfig{}) {
		assert false
	} else {
		da_expect_err(err, err_invalid_capacity)
	}
	if _ := new_double_arena(ArenaConfig{
		capacity:       64
		base_alignment: 12
		max_mark_depth: 2
	})
	{
		assert false
	} else {
		da_expect_err(err, err_invalid_alignment)
	}
	if _ := new_double_arena(ArenaConfig{
		capacity:       u64(max_int) + 1
		base_alignment: 16
		max_mark_depth: 2
	})
	{
		assert false
	} else {
		da_expect_err(err, err_overflow)
	}
	if _ := new_double_arena(ArenaConfig{
		capacity:       u64(max_int)
		base_alignment: 16
		max_mark_depth: 2
	})
	{
		assert false
	} else {
		da_expect_err(err, err_overflow)
	}

	mut u := DoubleArena{}
	assert !u.is_valid()
	assert u.front_used_bytes() == 0
	assert u.back_used_bytes() == 0
	assert u.used_bytes() == 0
	assert u.peak_used_bytes() == 0
	assert u.capacity_bytes() == 0
	assert u.remaining_bytes() == 0
	assert u.front_mark_depth() == 0
	assert u.back_mark_depth() == 0
	assert !u.owns_ptr(unsafe { nil })
	assert !FrontMark{}.is_valid()
	assert FrontMark{}.offset() == 0
	assert FrontMark{}.generation() == 0
	assert !BackMark{}.is_valid()
	assert BackMark{}.offset() == 0
	assert BackMark{}.generation() == 0

	if _ := u.alloc_front_bytes(8, 8) {
		assert false
	} else {
		da_expect_err(err, err_uninitialized)
	}
	if _ := u.alloc_back_bytes(8, 8) {
		assert false
	} else {
		da_expect_err(err, err_uninitialized)
	}
	if _ := u.alloc_front_slice[u64](2, 8) {
		assert false
	} else {
		da_expect_err(err, err_uninitialized)
	}
	if _ := u.alloc_back_slice[u64](2, 8) {
		assert false
	} else {
		da_expect_err(err, err_uninitialized)
	}
	if _ := u.mark_front() {
		assert false
	} else {
		da_expect_err(err, err_uninitialized)
	}
	if _ := u.mark_back() {
		assert false
	} else {
		da_expect_err(err, err_uninitialized)
	}
	if _ := u.reset_front_to(FrontMark{}) {
		assert false
	} else {
		da_expect_err(err, err_uninitialized)
	}
	if _ := u.reset_back_to(BackMark{}) {
		assert false
	} else {
		da_expect_err(err, err_uninitialized)
	}
	if _ := u.reset_front() {
		assert false
	} else {
		da_expect_err(err, err_uninitialized)
	}
	if _ := u.reset_back() {
		assert false
	} else {
		da_expect_err(err, err_uninitialized)
	}
	if _ := u.reset() {
		assert false
	} else {
		da_expect_err(err, err_uninitialized)
	}
	u.destroy()
	u.destroy()
}

fn check_double_arena_zeroed(mut v memory.MutView[u8], fill u8) ! {
	for i := 0; i < v.len(); i++ {
		assert v.at(i)! == 0
		v.set(i, fill)!
	}
}

fn check_double_arena_filled(v memory.MutView[u8], expected u8) ! {
	for i := 0; i < v.len(); i++ {
		assert v.at(i)! == expected
	}
}

fn test_double_arena_collision_alignment_and_zero_on_reset() ! {
	mut da := unsafe { &DoubleArena(voidptr(vcalloc(int(sizeof(DoubleArena))))) }
	if da == unsafe { nil } {
		panic('test double arena alloc failed')
	}
	defer {
		da.destroy()
		unsafe { free(da) }
	}
	unsafe {
		*da = new_double_arena(ArenaConfig{
			capacity:       128
			base_alignment: 64
			max_mark_depth: 4
			zero_on_reset:  true
		})!
	}

	mut fv := da.alloc_front_bytes(48, 16)!
	assert fv.address()! % 16 == 0
	check_double_arena_zeroed(mut fv, 0xAA)!
	assert da.front_used_bytes() == 48
	assert da.back_used_bytes() == 0
	assert da.remaining_bytes() == 80
	assert da.owns_front_ptr(voidptr(fv.address()!))
	assert !da.owns_back_ptr(voidptr(fv.address()!))

	mut bv := da.alloc_back_bytes(48, 32)!
	b_addr := bv.address()!
	assert b_addr % 32 == 0
	check_double_arena_zeroed(mut bv, 0x55)!
	assert da.owns_back_ptr(voidptr(b_addr))
	assert !da.owns_front_ptr(voidptr(b_addr))
	// Front [0, 48), back aligned down from 128-48=80 to 64 -> [64, 112), free gap [48, 64) = 16 B.
	assert da.back_used_bytes() == 64
	assert da.remaining_bytes() == 16

	// Collision check from front: requesting 17 B fails atomically.
	if _ := da.alloc_front_bytes(17, 1) {
		assert false
	} else {
		da_expect_err(err, err_out_of_memory)
	}
	assert da.front_used_bytes() == 48
	assert da.back_used_bytes() == 64

	// Collision check from back via align_down: requesting 16 B at align 32 requires addr <= 64-16=48 aligned down to 32 < 48!
	if _ := da.alloc_back_bytes(16, 32) {
		assert false
	} else {
		da_expect_err(err, err_out_of_memory)
	}
	assert da.front_used_bytes() == 48
	assert da.back_used_bytes() == 64

	// Exact fill of remaining 16 bytes at align 16 succeeds (front == back == 48).
	mut bv2 := da.alloc_back_bytes(16, 16)!
	assert bv2.address()! % 16 == 0
	check_double_arena_zeroed(mut bv2, 0x77)!
	assert da.remaining_bytes() == 0
	assert da.used_bytes() == 128
	assert da.peak_used_bytes() == 128

	// Any further allocation from either end fails atomically.
	if _ := da.alloc_front_bytes(1, 1) {
		assert false
	} else {
		da_expect_err(err, err_out_of_memory)
	}
	if _ := da.alloc_back_bytes(1, 1) {
		assert false
	} else {
		da_expect_err(err, err_out_of_memory)
	}

	// Verify zero_on_reset scrubbed back bytes on reset_back while front bytes stay intact!
	da.reset_back()!
	assert da.front_used_bytes() == 48
	assert da.back_used_bytes() == 0
	assert da.remaining_bytes() == 80
	check_double_arena_filled(fv, 0xAA)!
	base_addr := da.buf.address()!
	for off := u64(48); off < 128; off++ {
		b := unsafe { *(&u8(voidptr(base_addr + off))) }
		assert b == 0
	}
}

fn test_double_arena_independent_nested_marks_and_stale_rejection() ! {
	cfg := ArenaConfig{
		capacity:       512
		base_alignment: 64
		max_mark_depth: 3
		zero_on_reset:  true
	}
	mut a := new_double_arena(cfg)!
	mut other := new_double_arena(cfg)!
	defer {
		a.destroy()
		other.destroy()
	}

	fm1 := a.mark_front()!
	_ = a.alloc_front_bytes(32, 16)!
	bm1 := a.mark_back()!
	_ = a.alloc_back_bytes(48, 16)!
	fm2 := a.mark_front()!
	_ = a.alloc_front_bytes(64, 16)!
	bm2 := a.mark_back()!
	_ = a.alloc_back_bytes(64, 16)!

	// Rewinding back to bm2 must leave front cursor and FrontMarks completely intact.
	a.reset_back_to(bm2)!
	assert a.front_used_bytes() == 96
	assert a.front_mark_depth() == 2
	assert a.back_mark_depth() == 1
	assert a.back_used_bytes() == 48

	// Reusing consumed bm2 fails closed.
	if _ := a.reset_back_to(bm2) {
		assert false
	} else {
		da_expect_err(err, err_invalid_mark)
	}

	// Rewinding front to fm1 invalidates fm2 while keeping bm1 alive!
	a.reset_front_to(fm1)!
	assert a.front_used_bytes() == 0
	assert a.front_mark_depth() == 0
	assert a.back_used_bytes() == 48
	assert a.back_mark_depth() == 1
	if _ := a.reset_front_to(fm2) {
		assert false
	} else {
		da_expect_err(err, err_invalid_mark)
	}

	// bm1 is still valid!
	a.reset_back_to(bm1)!
	assert a.back_used_bytes() == 0
	assert a.back_mark_depth() == 0

	// Cross-arena marks fail closed.
	other_fm := other.mark_front()!
	other_bm := other.mark_back()!
	if _ := a.reset_front_to(other_fm) {
		assert false
	} else {
		da_expect_err(err, err_invalid_mark)
	}
	if _ := a.reset_back_to(other_bm) {
		assert false
	} else {
		da_expect_err(err, err_invalid_mark)
	}

	// Mark depth limit enforced independently per end.
	_ = a.mark_front()!
	_ = a.mark_front()!
	_ = a.mark_front()!
	if _ := a.mark_front() {
		assert false
	} else {
		da_expect_err(err, err_mark_depth_exceeded)
	}
	// Back stack still has all 3 slots free!
	_ = a.mark_back()!
	_ = a.mark_back()!
	_ = a.mark_back()!
	if _ := a.mark_back() {
		assert false
	} else {
		da_expect_err(err, err_mark_depth_exceeded)
	}

	// reset_front invalidates front marks only; back marks survive.
	a.reset_front()!
	assert a.front_mark_depth() == 0
	assert a.front_generation() == 1
	assert a.back_mark_depth() == 3
	assert a.back_generation() == 0

	// Full reset invalidates both.
	a.reset()!
	assert a.front_generation() == 2
	assert a.back_generation() == 1
	assert a.back_mark_depth() == 0
}

fn test_double_arena_with_budget_and_slices() ! {
	mut b := resources.new_budget(resources.BudgetOptions{
		limits:            resources.Limits{
			soft: resources.finite_limit(4096)
			hard: resources.finite_limit(4096)
		}
		max_active_leases: 4
	})!
	defer {
		b.destroy()
	}

	mut da := new_double_arena_with_budget(ArenaConfig{
		capacity:       1024
		base_alignment: 64
		max_mark_depth: 4
		zero_on_reset:  false
	}, mut b)!
	assert b.used() > 0

	mut fs := da.alloc_front_slice[u64](8, 64)!
	mut bs := da.alloc_back_slice[u64](8, 64)!
	assert fs.address()! % 64 == 0
	assert bs.address()! % 64 == 0
	assert fs.address()! + fs.size_bytes() <= bs.address()!
	for i := 0; i < 8; i++ {
		fs.set(i, u64(100 + i))!
		bs.set(i, u64(200 + i))!
	}
	for i := 0; i < 8; i++ {
		assert fs.at(i)! == u64(100 + i)
		assert bs.at(i)! == u64(200 + i)
	}
	da.destroy()
	assert b.used() == 0
}

struct DaPrng {
mut:
	s u64
}

fn (mut p DaPrng) next() u64 {
	mut x := p.s
	x ^= x << 13
	x ^= x >> 7
	x ^= x << 17
	p.s = x
	return x
}

struct DaSpan {
	start u64
	end   u64
	side  u8 // 0 = front, 1 = back
}

struct DaOracleFrontMark {
	mark       FrontMark
	front_off  u64
	span_count int
}

struct DaOracleBackMark {
	mark       BackMark
	back_off   u64
	span_count int
}

// Differential oracle: models exact single free interval [front, back) with real base_addr
// alignment (align_up for front, align_down for back), non-overlap of every live front/back
// allocation, exact mark stacks, and stale mark rejection over randomized sequences.
fn test_law_double_arena_differential_oracle() ! {
	seeds := [u64(0x9e3779b97f4a7c15), 0xfeedfacecafe1234, 0x13579bdf2468ace0]!
	aligns := [u64(1), 2, 4, 8, 16, 32, 64, 128, 256]!
	cap_n := u64(4096)
	max_depth := 6

	for seed in seeds {
		mut rng := DaPrng{
			s: seed
		}
		mut da := unsafe { &DoubleArena(voidptr(vcalloc(int(sizeof(DoubleArena))))) }
		if da == unsafe { nil } {
			panic('test double arena alloc failed')
		}
		defer {
			da.destroy()
			unsafe { free(da) }
		}
		unsafe {
			*da = new_double_arena(ArenaConfig{
				capacity:       cap_n
				base_alignment: 256
				max_mark_depth: max_depth
				zero_on_reset:  true
			})!
		}
		base_addr := da.buf.address()!

		mut m_front := u64(0)
		mut m_back := cap_n
		mut f_spans := []DaSpan{cap: 512}
		mut b_spans := []DaSpan{cap: 512}
		mut f_marks := []DaOracleFrontMark{cap: max_depth}
		mut b_marks := []DaOracleBackMark{cap: max_depth}
		mut stale_f := []FrontMark{cap: 512}
		mut stale_b := []BackMark{cap: 512}
		defer {
			unsafe {
				f_spans.free()
				b_spans.free()
				f_marks.free()
				b_marks.free()
				stale_f.free()
				stale_b.free()
			}
		}

		for step := 0; step < 500; step++ {
			op := rng.next() % 12
			if op < 3 {
				// Front alloc
				sz := (rng.next() % 192) + 1
				al := aligns[int(rng.next() % u64(aligns.len))]
				cur_addr := base_addr + m_front
				exp_addr := memory.align_up(cur_addr, al)!
				pad := exp_addr - cur_addr
				can_fit := pad <= (m_back - m_front) && sz <= (m_back - m_front) - pad
				if v := da.alloc_front_bytes(sz, al) {
					assert can_fit, 'seed=${seed} step=${step}'
					addr := v.address()!
					assert addr == exp_addr, 'seed=${seed} step=${step}'
					assert addr % al == 0, 'seed=${seed} step=${step}'
					end := addr + sz
					for sp in f_spans {
						assert end <= sp.start || addr >= sp.end, 'seed=${seed} step=${step}'
					}
					for sp in b_spans {
						assert end <= sp.start || addr >= sp.end, 'seed=${seed} step=${step}'
					}
					if f_spans.len < 512 {
						f_spans << DaSpan{
							start: addr
							end:   end
							side:  0
						}
					}
					m_front += pad + sz
				} else {
					assert !can_fit, 'seed=${seed} step=${step}'
					da_expect_err(err, err_out_of_memory)
				}
			} else if op < 6 {
				// Back alloc
				sz := (rng.next() % 192) + 1
				al := aligns[int(rng.next() % u64(aligns.len))]
				front_addr := base_addr + m_front
				back_addr := base_addr + m_back
				mut can_fit := false
				mut exp_addr := u64(0)
				if sz <= m_back - m_front {
					raw_start := back_addr - sz
					exp_addr = memory.align_down(raw_start, al)!
					if exp_addr >= front_addr {
						can_fit = true
					}
				}
				if v := da.alloc_back_bytes(sz, al) {
					assert can_fit, 'seed=${seed} step=${step}'
					addr := v.address()!
					assert addr == exp_addr, 'seed=${seed} step=${step}'
					assert addr % al == 0, 'seed=${seed} step=${step}'
					end := addr + sz
					for sp in f_spans {
						assert end <= sp.start || addr >= sp.end, 'seed=${seed} step=${step}'
					}
					for sp in b_spans {
						assert end <= sp.start || addr >= sp.end, 'seed=${seed} step=${step}'
					}
					if b_spans.len < 512 {
						b_spans << DaSpan{
							start: addr
							end:   end
							side:  1
						}
					}
					m_back = exp_addr - base_addr
				} else {
					assert !can_fit, 'seed=${seed} step=${step}'
					da_expect_err(err, err_out_of_memory)
				}
			} else if op == 6 {
				// Mark front
				if fm := da.mark_front() {
					assert f_marks.len < max_depth, 'seed=${seed} step=${step}'
					f_marks << DaOracleFrontMark{
						mark:       fm
						front_off:  m_front
						span_count: f_spans.len
					}
				} else {
					assert f_marks.len == max_depth, 'seed=${seed} step=${step}'
					da_expect_err(err, err_mark_depth_exceeded)
				}
			} else if op == 7 {
				// Mark back
				if bm := da.mark_back() {
					assert b_marks.len < max_depth, 'seed=${seed} step=${step}'
					b_marks << DaOracleBackMark{
						mark:       bm
						back_off:   m_back
						span_count: b_spans.len
					}
				} else {
					assert b_marks.len == max_depth, 'seed=${seed} step=${step}'
					da_expect_err(err, err_mark_depth_exceeded)
				}
			} else if op == 8 && f_marks.len > 0 {
				idx := int(rng.next() % u64(f_marks.len))
				target := f_marks[idx]
				da.reset_front_to(target.mark)!
				m_front = target.front_off
				unsafe { f_spans.trim(target.span_count) }
				for j := idx; j < f_marks.len; j++ {
					if stale_f.len < 512 {
						stale_f << f_marks[j].mark
					}
				}
				unsafe { f_marks.trim(idx) }
			} else if op == 9 && b_marks.len > 0 {
				idx := int(rng.next() % u64(b_marks.len))
				target := b_marks[idx]
				da.reset_back_to(target.mark)!
				m_back = target.back_off
				unsafe { b_spans.trim(target.span_count) }
				for j := idx; j < b_marks.len; j++ {
					if stale_b.len < 512 {
						stale_b << b_marks[j].mark
					}
				}
				unsafe { b_marks.trim(idx) }
			} else if op == 10 {
				da.reset_back()!
				m_back = cap_n
				b_spans.clear()
				for j := 0; j < b_marks.len; j++ {
					if stale_b.len < 512 {
						stale_b << b_marks[j].mark
					}
				}
				b_marks.clear()
			} else {
				da.reset()!
				m_front = 0
				m_back = cap_n
				f_spans.clear()
				b_spans.clear()
				for j := 0; j < f_marks.len; j++ {
					if stale_f.len < 512 {
						stale_f << f_marks[j].mark
					}
				}
				for j := 0; j < b_marks.len; j++ {
					if stale_b.len < 512 {
						stale_b << b_marks[j].mark
					}
				}
				f_marks.clear()
				b_marks.clear()
			}

			// Probe random stale marks.
			if stale_f.len > 0 {
				sm := stale_f[int(rng.next() % u64(stale_f.len))]
				if _ := da.reset_front_to(sm) {
					assert false, 'seed=${seed} step=${step}'
				} else {
					da_expect_err(err, err_invalid_mark)
				}
			}
			if stale_b.len > 0 {
				sm := stale_b[int(rng.next() % u64(stale_b.len))]
				if _ := da.reset_back_to(sm) {
					assert false, 'seed=${seed} step=${step}'
				} else {
					da_expect_err(err, err_invalid_mark)
				}
			}

			// Verify exact oracle parity.
			assert da.front_used_bytes() == m_front, 'seed=${seed} step=${step}'
			assert da.back_used_bytes() == cap_n - m_back, 'seed=${seed} step=${step}'
			assert da.remaining_bytes() == m_back - m_front, 'seed=${seed} step=${step}'
			assert da.front_used_bytes() + da.back_used_bytes() + da.remaining_bytes() == cap_n, 'seed=${seed} step=${step}'
			assert da.front_mark_depth() == f_marks.len, 'seed=${seed} step=${step}'
			assert da.back_mark_depth() == b_marks.len, 'seed=${seed} step=${step}'
		}
	}
}
