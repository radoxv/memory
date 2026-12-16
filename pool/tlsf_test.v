module pool

import base.errors
import base.resources

fn tlsf_expect_err(err IError, expected int) {
	code := err.code()
	errors.destroy_error(err)
	assert code == expected
}

fn test_tlsf_config_and_uninitialized() {
	if _ := new_tlsf(TlsfConfig{}) {
		assert false
	} else {
		tlsf_expect_err(err, err_invalid_config)
	}
	if _ := new_tlsf(TlsfConfig{
		capacity:        16
		base_alignment:  16
		max_allocations: 4
	})
	{
		assert false
	} else {
		tlsf_expect_err(err, err_invalid_config)
	}
	if _ := new_tlsf(TlsfConfig{
		capacity:        40
		base_alignment:  16
		max_allocations: 4
	})
	{
		assert false
	} else {
		tlsf_expect_err(err, err_invalid_config)
	}
	if _ := new_tlsf(TlsfConfig{
		capacity:        256
		base_alignment:  8
		max_allocations: 4
	})
	{
		assert false
	} else {
		tlsf_expect_err(err, err_invalid_config)
	}
	if _ := new_tlsf(TlsfConfig{
		capacity:        256
		base_alignment:  16
		max_allocations: 0
	})
	{
		assert false
	} else {
		tlsf_expect_err(err, err_invalid_config)
	}

	mut u := TlsfAllocator{}
	assert !u.is_valid()
	assert !u.contains(TlsfHandle{})
	assert !TlsfHandle{}.is_valid()
	assert TlsfHandle{}.slot_index() == -1
	assert TlsfHandle{}.generation() == 0
	st := u.stats()
	assert st.capacity_bytes == 0
	assert st.external_fragmentation_ppm() == 0

	if _ := u.alloc(16, 16) {
		assert false
	} else {
		tlsf_expect_err(err, err_uninitialized)
	}
	mut fh := TlsfHandle{}
	if _ := u.release(mut fh) {
		assert false
	} else {
		tlsf_expect_err(err, err_uninitialized)
	}
	if _ := u.realloc_in_place(fh, 32) {
		assert false
	} else {
		tlsf_expect_err(err, err_uninitialized)
	}
	if _ := u.view(fh) {
		assert false
	} else {
		tlsf_expect_err(err, err_uninitialized)
	}
	if _ := u.mut_view(fh) {
		assert false
	} else {
		tlsf_expect_err(err, err_uninitialized)
	}
	u.destroy()
	u.destroy()
}

fn test_tlsf_coalescing_guards_overalignment_and_zero_on_release() ! {
	cfg := TlsfConfig{
		capacity:        4096
		base_alignment:  64
		max_allocations: 64
		zero_on_release: true
	}
	mut t := new_tlsf(cfg)!
	mut other := new_tlsf(cfg)!
	defer {
		t.destroy()
		other.destroy()
	}

	// Invalid alloc parameters leave state untouched.
	if _ := t.alloc(0, 16) {
		assert false
	} else {
		tlsf_expect_err(err, err_invalid_size)
	}
	if _ := t.alloc(32, 3) {
		assert false
	} else {
		tlsf_expect_err(err, err_invalid_config)
	}
	if _ := t.alloc(u64(max_int) + 1, 16) {
		assert false
	} else {
		tlsf_expect_err(err, err_overflow)
	}

	// Allocate three adjacent blocks A, B, C and verify coalescing in all orders (left, right, both).
	mut ha := t.alloc(100, 16)!
	mut hb := t.alloc(200, 64)!
	mut hc := t.alloc(300, 128)!
	assert t.contains(ha)
	assert t.contains(hb)
	assert t.contains(hc)
	assert t.requested_len(ha)! == 100
	assert t.requested_len(hb)! == 200
	assert t.requested_len(hc)! == 300
	assert t.alignment_of(hb)! == 64
	assert t.alignment_of(hc)! == 128

	// Verify exact alignment on live views.
	va := t.view(ha)!
	vb := t.view(hb)!
	vc := t.view(hc)!
	assert va.address()! % 16 == 0
	assert vb.address()! % 64 == 0
	assert vc.address()! % 128 == 0

	// Write & read_into / write_from bounds checks.
	payload := [u8(0xDE), 0xAD, 0xBE, 0xEF]
	mut out := []u8{len: 4, cap: 4}
	defer {
		unsafe {
			payload.free()
			out.free()
		}
	}
	assert t.write_from(hb, 10, payload)! == 4
	assert t.read_into(hb, 10, mut out)! == 4
	assert out == payload
	if _ := t.write_from(hb, 198, payload) {
		assert false
	} else {
		tlsf_expect_err(err, err_out_of_bounds)
	}
	if _ := t.read_into(hb, 198, mut out) {
		assert false
	} else {
		tlsf_expect_err(err, err_out_of_bounds)
	}

	// Cross-allocator handle rejection (error-atomic: other_h remains live in other!).
	mut other_h := other.alloc(64, 16)!
	if _ := t.release(mut other_h) {
		assert false
	} else {
		tlsf_expect_err(err, err_stale_handle)
	}
	assert other.contains(other_h)
	other.release(mut other_h)!

	// Stale handle / double-free / UAF generation guard.
	mut hb_alias := hb
	t.release(mut hb)!
	assert !hb.is_valid()
	assert !t.contains(hb_alias)
	if _ := t.release(mut hb_alias) {
		assert false
	} else {
		tlsf_expect_err(err, err_stale_handle)
	}
	if _ := t.view(hb_alias) {
		assert false
	} else {
		tlsf_expect_err(err, err_stale_handle)
	}

	// Free A and C -> entire pool must coalesce back to 1 full free block of 4096 B!
	ha_addr := t.address_of(ha)!
	ha_fill := []u8{len: 100, cap: 100, init: 0xAB}
	defer {
		unsafe { ha_fill.free() }
	}
	assert t.write_from(ha, 0, ha_fill)! == 100
	t.release(mut ha)!
	// Direct post-release raw-byte scrub proof (past free-list links [0..24) and before footer):
	for off := u64(32); off < 92; off++ {
		b := unsafe { *(&u8(voidptr(ha_addr + off))) }
		assert b == 0
	}
	t.release(mut hc)!
	st := t.stats()
	assert st.live_allocations == 0
	assert st.live_bytes == 0
	assert st.used_block_bytes == 0
	assert st.free_bytes == 4096
	assert st.free_blocks == 1
	assert st.largest_free_block == 4096
	assert st.external_fragmentation_ppm() == 0
	assert st.peak_live_bytes == 600

	// Re-allocate full usable capacity (4096 - 16 = 4080 B) and verify zero_on_release cleared old bytes!
	mut hfull := t.alloc(4080, 16)!
	mut verify_buf := []u8{len: 4080, cap: 4080}
	defer {
		unsafe { verify_buf.free() }
	}
	assert t.read_into(hfull, 0, mut verify_buf)! == 4080
	for i := 0; i < verify_buf.len; i++ {
		assert verify_buf[i] == 0
	}
	t.release(mut hfull)!
}

fn test_tlsf_realloc_in_place_and_budget() ! {
	mut b := resources.new_budget(resources.BudgetOptions{
		limits:            resources.Limits{
			soft: resources.finite_limit(8192)
			hard: resources.finite_limit(8192)
		}
		max_active_leases: 4
	})!
	defer {
		b.destroy()
	}

	mut t := new_tlsf_with_budget(TlsfConfig{
		capacity:        1024
		base_alignment:  32
		max_allocations: 16
		zero_on_release: true
	}, mut b)!
	assert b.used() > 0

	mut h1 := t.alloc(64, 16)!
	mut h2 := t.alloc(64, 16)!
	mut h3 := t.alloc(64, 16)!

	src := [u8(1), 2, 3, 4, 5, 6, 7, 8]
	mut chk := []u8{len: 8, cap: 8}
	defer {
		unsafe {
			src.free()
			chk.free()
		}
	}
	assert t.write_from(h1, 0, src)! == 8

	// h2 is right after h1, so h1 cannot grow into h2 yet.
	assert t.realloc_in_place(h1, 200)! == .insufficient_space
	assert t.requested_len(h1)! == 64

	// Free h2 -> h1 can now grow in place into h2's space!
	t.release(mut h2)!
	assert t.realloc_in_place(h1, 120)! == .resized
	assert t.requested_len(h1)! == 120
	assert t.read_into(h1, 0, mut chk)! == 8
	assert chk == src

	// Shrink h1 -> splits trailing free block, coalesces with neighbor, and scrubs shrunk tail immediately!
	h1_addr := t.address_of(h1)!
	tail_fill := []u8{len: 80, cap: 80, init: 0xEE}
	defer {
		unsafe { tail_fill.free() }
	}
	assert t.write_from(h1, 32, tail_fill)! == 80
	assert t.realloc_in_place(h1, 32)! == .resized
	assert t.requested_len(h1)! == 32
	assert t.read_into(h1, 0, mut chk)! == 8
	assert chk == src
	// Verify tail bytes past the split block's 24-byte free-list header were scrubbed on shrink.
	for off := u64(64); off < 104; off++ {
		byte_val := unsafe { *(&u8(voidptr(h1_addr + off))) }
		assert byte_val == 0
	}

	// Invalid realloc arguments fail closed without mutating h1.
	if _ := t.realloc_in_place(h1, 0) {
		assert false
	} else {
		tlsf_expect_err(err, err_invalid_size)
	}
	assert t.requested_len(h1)! == 32

	t.release(mut h1)!
	t.release(mut h3)!
	st := t.stats()
	assert st.free_blocks == 1
	assert st.largest_free_block == 1024

	t.destroy()
	assert b.used() == 0

	// Uninitialized budget translates cleanly to err_uninitialized.
	mut uninit_budget := resources.Budget{}
	if _ := new_tlsf_with_budget(TlsfConfig{
		capacity:        128
		base_alignment:  16
		max_allocations: 4
		zero_on_release: false
	}, mut uninit_budget)
	{
		assert false
	} else {
		tlsf_expect_err(err, err_uninitialized)
	}
}

fn test_tlsf_overaligned_exact_fit_and_generation_retirement() ! {
	// Exact-fit over-alignment regression (80 B pool, base_align=64):
	// alloc(32, 16) uses [0, 48); remaining [48, 80) has payload at offset 64 (already 64-aligned!).
	mut t := new_tlsf(TlsfConfig{
		capacity:        80
		base_alignment:  64
		max_allocations: 2
		zero_on_release: false
	})!
	defer {
		t.destroy()
	}
	mut h1 := t.alloc(32, 16)!
	mut h2 := t.alloc(16, 64)!
	assert t.address_of(h2)! % 64 == 0
	t.release(mut h1)!
	t.release(mut h2)!
	assert t.stats().free_blocks == 1
	assert t.stats().largest_free_block == 80

	// Generation retirement at max_u64: slot is permanently retired and stale handle never resurrects.
	mut t_gen := new_tlsf(TlsfConfig{
		capacity:        128
		base_alignment:  16
		max_allocations: 1
		zero_on_release: false
	})!
	defer {
		t_gen.destroy()
	}
	mut hg := t_gen.alloc(32, 16)!
	// Seed generation to max_u64 to test the boundary directly.
	mut sp := t_gen.slot_ptr(hg.slot_index())
	sp.gen = max_u64
	mut hg_max := TlsfHandle{
		alloc_id: t_gen.id
		slot:     hg.slot_index()
		gen:      max_u64
		valid:    true
	}
	mut hg_stale := hg_max
	t_gen.release(mut hg_max)!
	assert !t_gen.contains(hg_stale)
	// Slot 0 was permanently retired, so the single-slot allocator is now handle-exhausted.
	if _ := t_gen.alloc(32, 16) {
		assert false
	} else {
		tlsf_expect_err(err, err_exhausted)
	}
	if _ := t_gen.release(mut hg_stale) {
		assert false
	} else {
		tlsf_expect_err(err, err_stale_handle)
	}
}

struct TlsfPrng {
mut:
	s u64
}

fn (mut p TlsfPrng) next() u64 {
	mut x := p.s
	x ^= x << 13
	x ^= x >> 7
	x ^= x << 17
	p.s = x
	return x
}

struct TlsfOracleEntry {
mut:
	handle  TlsfHandle
	start   u64
	end     u64
	size    u64
	align   u64
	pattern u8
	live    bool
}

fn verify_lead_byte(mut t TlsfAllocator, h TlsfHandle, expected u8) ! {
	v := t.view(h)!
	assert v.at(0)! == expected
}

fn verify_pattern_in_view(mut t TlsfAllocator, h TlsfHandle, sz u64, pat u8) ! {
	v := t.view(h)!
	assert u64(v.len()) == sz
	assert v.at(0)! == pat
	if sz > 1 {
		assert v.at(int(sz - 1))! == u8(pat ^ 0x5A)
	}
	if sz > 16 {
		assert v.at(int(sz / 2))! == u8(pat ^ 0xA5)
	}
}

fn stamp_pattern_in_view(mut t TlsfAllocator, h TlsfHandle, sz u64, pat u8) ! {
	mut mv := t.mut_view(h)!
	assert u64(mv.len()) == sz
	mv.set(0, pat)!
	if sz > 1 {
		mv.set(int(sz - 1), u8(pat ^ 0x5A))!
	}
	if sz > 16 {
		mv.set(int(sz / 2), u8(pat ^ 0xA5))!
	}
}

fn run_tlsf_50k_oracle(mut t TlsfAllocator, pool_cap u64, max_live int) ! {
	seed := u64(0x9e3779b97f4a7c15)
	mut rng := TlsfPrng{
		s: seed
	}
	aligns := [u64(1), 2, 4, 8, 16, 32, 64, 128, 256]!

	mut model := []TlsfOracleEntry{len: max_live, cap: max_live}
	mut live_indices := []int{cap: max_live}
	mut stale_handles := []TlsfHandle{cap: 256}
	defer {
		unsafe {
			model.free()
			live_indices.free()
			stale_handles.free()
		}
	}
	mut model_live_bytes := u64(0)
	mut model_live_count := 0

	for step := 0; step < 50_000; step++ {
		r := rng.next() % 100
		if r < 48 || model_live_count == 0 {
			// Allocate mixed power-of-2 and non-power-of-2 sizes across 1 B .. 16 KiB.
			size_bucket := rng.next() % 4
			sz := match size_bucket {
				0 { (rng.next() % 64) + 1 }
				1 { (rng.next() % 512) + 33 }
				2 { (rng.next() % 4096) + 513 }
				else { (rng.next() % 12288) + 4097 }
			}
			al := aligns[int(rng.next() % u64(aligns.len))]
			if h := t.alloc(sz, al) {
				addr := t.address_of(h)!
				end := addr + sz
				assert addr % al == 0, 'seed=${seed} step=${step}'
				// Verify zero byte overlap against ALL currently live model entries.
				for idx in live_indices {
					e := model[idx]
					assert end <= e.start || addr >= e.end, 'overlap seed=${seed} step=${step}'
				}
				pat := u8((rng.next() & 0xff) | 1)
				stamp_pattern_in_view(mut t, h, sz, pat)!
				slot_idx := h.slot_index()
				assert !model[slot_idx].live, 'seed=${seed} step=${step}'
				model[slot_idx] = TlsfOracleEntry{
					handle:  h
					start:   addr
					end:     end
					size:    sz
					align:   al
					pattern: pat
					live:    true
				}
				live_indices << slot_idx
				model_live_bytes += sz
				model_live_count++
			} else {
				tlsf_expect_err(err, err_exhausted)
			}
		} else if r < 60 && live_indices.len > 0 {
			// In-place realloc (shrink or attempt grow).
			pos := int(rng.next() % u64(live_indices.len))
			idx := live_indices[pos]
			e := model[idx]
			verify_pattern_in_view(mut t, e.handle, e.size, e.pattern)!
			new_sz := if (rng.next() & 1) == 0 {
				(rng.next() % e.size) + 1
			} else {
				e.size + (rng.next() % 512) + 1
			}
			outcome := t.realloc_in_place(e.handle, new_sz)!
			if outcome == .resized {
				addr := t.address_of(e.handle)!
				assert addr == e.start, 'moved addr seed=${seed} step=${step}'
				new_end := addr + new_sz
				for other_idx in live_indices {
					if other_idx == idx {
						continue
					}
					oe := model[other_idx]
					assert new_end <= oe.start || addr >= oe.end, 'realloc overlap seed=${seed} step=${step}'
				}
				// Leading byte must remain intact!
				verify_lead_byte(mut t, e.handle, e.pattern)!
				stamp_pattern_in_view(mut t, e.handle, new_sz, e.pattern)!
				model_live_bytes = model_live_bytes - e.size + new_sz
				model[idx].size = new_sz
				model[idx].end = new_end
			} else {
				assert t.requested_len(e.handle)! == e.size, 'seed=${seed} step=${step}'
			}
		} else {
			// Verify pattern and free a random live allocation.
			pos := int(rng.next() % u64(live_indices.len))
			idx := live_indices[pos]
			mut e := model[idx]
			verify_pattern_in_view(mut t, e.handle, e.size, e.pattern)!
			old_h := e.handle
			t.release(mut e.handle)!
			assert !t.contains(old_h), 'seed=${seed} step=${step}'
			model[idx].live = false
			model_live_bytes -= e.size
			model_live_count--
			last_idx := live_indices[live_indices.len - 1]
			live_indices[pos] = last_idx
			unsafe { live_indices.trim(live_indices.len - 1) }
			if stale_handles.len < 256 {
				stale_handles << old_h
			} else {
				stale_handles[step & 255] = old_h
			}
		}

		// Periodically probe stale handle rejection & full stats conservation.
		if (step & 127) == 0 {
			if stale_handles.len > 0 {
				mut sh := stale_handles[int(rng.next() % u64(stale_handles.len))]
				if _ := t.release(mut sh) {
					assert false, 'stale accepted seed=${seed} step=${step}'
				} else {
					tlsf_expect_err(err, err_stale_handle)
				}
			}
			st := t.stats()
			assert st.capacity_bytes == pool_cap, 'seed=${seed} step=${step}'
			assert st.live_allocations == model_live_count, 'seed=${seed} step=${step}'
			assert st.live_bytes == model_live_bytes, 'seed=${seed} step=${step}'
			assert st.used_block_bytes + st.free_bytes == pool_cap, 'seed=${seed} step=${step}'
			assert st.live_bytes <= st.used_block_bytes, 'seed=${seed} step=${step}'
			assert st.largest_free_block <= st.free_bytes, 'seed=${seed} step=${step}'
		}
	}

	// Drain all remaining live allocations, verifying byte patterns before each free.
	for idx in live_indices {
		mut e := model[idx]
		verify_pattern_in_view(mut t, e.handle, e.size, e.pattern)!
		t.release(mut e.handle)!
	}

	// Exact coalescing law: 1 single contiguous free block equal to entire pool capacity!
	final_st := t.stats()
	assert final_st.live_allocations == 0
	assert final_st.live_bytes == 0
	assert final_st.used_block_bytes == 0
	assert final_st.free_bytes == pool_cap
	assert final_st.free_blocks == 1
	assert final_st.largest_free_block == pool_cap
	assert final_st.external_fragmentation_ppm() == 0
}

// 50,000-operation randomized differential oracle:
// Mixed variable sizes (1 B .. 16 KiB) + alignments (1 .. 256 B) + realloc_in_place + stale probes:
// - Verifies zero byte overlap across every live allocation
// - Verifies written byte patterns remain uncorrupted until free
// - Verifies exact byte conservation (used_block_bytes + free_bytes == capacity)
// - Verifies exact coalescing back to 1 full contiguous free block when all live allocations are freed
fn test_law_tlsf_50000_op_differential_oracle() ! {
	pool_cap := u64(512 * 1024)
	max_live := 256
	mut t := new_tlsf(TlsfConfig{
		capacity:        pool_cap
		base_alignment:  256
		max_allocations: max_live
		zero_on_release: false
	})!
	defer {
		t.destroy()
	}
	run_tlsf_50k_oracle(mut t, pool_cap, max_live)!
}

fn test_tlsf_external_fragmentation_ppm_large_u64_no_overflow() {
	s_half := TlsfStats{
		free_bytes:         u64(1) << 50
		largest_free_block: u64(1) << 49
	}
	assert s_half.external_fragmentation_ppm() == 500_000

	s_full := TlsfStats{
		free_bytes:         max_u64
		largest_free_block: 0
	}
	assert s_full.external_fragmentation_ppm() == 1_000_000

	s_almost := TlsfStats{
		free_bytes:         max_u64
		largest_free_block: 1
	}
	assert s_almost.external_fragmentation_ppm() == 999_999

	s_three_quarters := TlsfStats{
		free_bytes:         max_u64
		largest_free_block: max_u64 / 4
	}
	assert s_three_quarters.external_fragmentation_ppm() == 750_000

	// Direct threshold boundary: max_u64 / 1_000_000 - 1, ==, and + 1 (fast vs slow path parity).
	thresh := max_u64 / 1_000_000
	s_below := TlsfStats{
		free_bytes:         thresh * 2
		largest_free_block: thresh + 1
	}
	assert s_below.external_fragmentation_ppm() == ((thresh - 1) * 1_000_000) / (thresh * 2)
	s_at := TlsfStats{
		free_bytes:         thresh * 2
		largest_free_block: thresh
	}
	assert s_at.external_fragmentation_ppm() == 500_000
	s_above := TlsfStats{
		free_bytes:         (thresh + 1) * 2
		largest_free_block: thresh + 1
	}
	assert s_above.external_fragmentation_ppm() == 500_000
}
