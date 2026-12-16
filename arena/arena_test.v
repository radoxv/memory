module arena

import memory
import base.errors
import base.resources

fn test_arena_config_validation() ! {
	bad_cap := ArenaConfig{
		capacity:       0
		base_alignment: 8
		max_mark_depth: 4
		zero_on_reset:  true
	}
	if _ := new(bad_cap) {
		assert false
	} else {
		assert err.code() == err_invalid_capacity
		errors.destroy_error(err)
	}

	bad_depth := ArenaConfig{
		capacity:       64
		base_alignment: 8
		max_mark_depth: -1
		zero_on_reset:  true
	}
	if _ := new(bad_depth) {
		assert false
	} else {
		assert err.code() == err_invalid_capacity
		errors.destroy_error(err)
	}

	bad_aligns := [u64(0), 3, 6, memory.max_alignment * 2]!
	for al in bad_aligns {
		cfg := ArenaConfig{
			capacity:       64
			base_alignment: al
			max_mark_depth: 4
			zero_on_reset:  false
		}
		if _ := new(cfg) {
			assert false
		} else {
			assert err.code() == err_invalid_alignment
			errors.destroy_error(err)
		}
	}

	too_big := ArenaConfig{
		capacity:       u64(max_int) + 1
		base_alignment: 8
		max_mark_depth: 0
		zero_on_reset:  false
	}
	if _ := new(too_big) {
		assert false
	} else {
		assert err.code() == err_overflow
		errors.destroy_error(err)
	}

	mut ok := new(ArenaConfig{
		capacity:       64
		base_alignment: 16
		max_mark_depth: 0
		zero_on_reset:  false
	})!
	assert ok.is_valid()
	assert ok.capacity_bytes() == 64
	assert ok.used_bytes() == 0
	assert ok.remaining_bytes() == 64
	assert ok.mark_depth() == 0
	assert ok.generation() == 0
	ok.destroy()
	ok.destroy()
	assert !ok.is_valid()
}

fn test_arena_uninitialized_operations() {
	mut a := Arena{}
	assert !a.is_valid()
	assert a.used_bytes() == 0
	assert a.capacity_bytes() == 0
	assert a.remaining_bytes() == 0
	assert a.mark_depth() == 0
	assert a.generation() == 0
	assert !a.owns_ptr(unsafe { nil })

	if _ := a.alloc_bytes(8, 8) {
		assert false
	} else {
		assert err.code() == err_uninitialized
		errors.destroy_error(err)
	}
	if _ := a.alloc_slice[u64](2, 8) {
		assert false
	} else {
		assert err.code() == err_uninitialized
		errors.destroy_error(err)
	}
	if _ := a.mark() {
		assert false
	} else {
		assert err.code() == err_uninitialized
		errors.destroy_error(err)
	}
	if _ := a.reset_to(Mark{}) {
		assert false
	} else {
		assert err.code() == err_uninitialized
		errors.destroy_error(err)
	}
	if _ := a.reset() {
		assert false
	} else {
		assert err.code() == err_uninitialized
		errors.destroy_error(err)
	}
	a.destroy()
}

fn test_arena_alloc_bytes_mixed_alignments_and_oom_atomicity() ! {
	mut a := unsafe { &Arena(voidptr(vcalloc(int(sizeof(Arena))))) }
	if a == unsafe { nil } {
		panic('test arena allocation failed')
	}
	unsafe {
		*a = new(ArenaConfig{
			capacity:       16384
			base_alignment: 4096
			max_mark_depth: 4
			zero_on_reset:  true
		})!
	}

	aligns := [u64(1), 2, 4, 8, 16, 32, 64, 128, 256, 512, 1024, 4096]!
	mut v := unsafe { &memory.MutView[u8](voidptr(vcalloc(int(sizeof(memory.MutView[u8]))))) }
	if v == unsafe { nil } {
		panic('test view allocation failed')
	}
	for idx, al in aligns {
		sz := u64(idx + 3)
		unsafe {
			*v = a.alloc_bytes(sz, al)!
		}
		addr := v.address()!
		assert addr % al == 0
		for i := 0; i < v.len(); i++ {
			assert v.at(i)! == 0
			v.set(i, u8((idx + i) & 0xff))!
		}
		assert a.owns_ptr(voidptr(addr))
		assert a.owns_ptr(voidptr(addr + sz - 1))
	}
	unsafe { free(v) }
	assert !a.owns_ptr(unsafe { nil })
	base_addr := a.buf.address()!
	assert !a.owns_ptr(voidptr(base_addr + a.used_bytes()))
	assert a.used_bytes() + a.remaining_bytes() == a.capacity_bytes()

	// Invalid size/alignment/overflow checks.
	if _ := a.alloc_bytes(0, 8) {
		assert false
	} else {
		assert err.code() == err_invalid_size
		errors.destroy_error(err)
	}
	if _ := a.alloc_bytes(8, 3) {
		assert false
	} else {
		assert err.code() == err_invalid_alignment
		errors.destroy_error(err)
	}
	if _ := a.alloc_bytes(u64(max_int) + 1, 8) {
		assert false
	} else {
		assert err.code() == err_overflow
		errors.destroy_error(err)
	}

	// OOM atomicity: offset must remain unchanged.
	before_used := a.used_bytes()
	before_rem := a.remaining_bytes()
	if _ := a.alloc_bytes(before_rem + 1, 1) {
		assert false
	} else {
		assert err.code() == err_out_of_memory
		errors.destroy_error(err)
	}
	assert a.used_bytes() == before_used
	assert a.remaining_bytes() == before_rem
	a.destroy()
	unsafe { free(a) }
}

fn test_arena_alloc_slice_and_under_alignment() ! {
	mut a := new(ArenaConfig{
		capacity:       1024
		base_alignment: 64
		max_mark_depth: 2
		zero_on_reset:  true
	})!
	defer {
		a.destroy()
	}

	// Reject under-aligned u64 (align_of[u64]() == 8).
	if _ := a.alloc_slice[u64](4, 4) {
		assert false
	} else {
		assert err.code() == err_invalid_alignment
		errors.destroy_error(err)
	}
	if _ := a.alloc_slice[u64](0, 8) {
		assert false
	} else {
		assert err.code() == err_invalid_size
		errors.destroy_error(err)
	}
	if _ := a.alloc_slice[u64](-2, 8) {
		assert false
	} else {
		assert err.code() == err_invalid_size
		errors.destroy_error(err)
	}
	if _ := a.alloc_slice[u64](max_int, 8) {
		assert false
	} else {
		assert err.code() == err_overflow
		errors.destroy_error(err)
	}

	mut s := a.alloc_slice[u64](8, 64)!
	assert s.address()! % 64 == 0
	assert s.len() == 8
	for i := 0; i < 8; i++ {
		assert s.at(i)! == 0
		s.set(i, u64(i + 100))!
	}
	for i := 0; i < 8; i++ {
		assert s.at(i)! == u64(i + 100)
	}
}

fn test_arena_nested_marks_loop_and_depth_limit() ! {
	mut a := new(ArenaConfig{
		capacity:       1024
		base_alignment: 16
		max_mark_depth: 2
		zero_on_reset:  true
	})!
	defer {
		a.destroy()
	}

	// 1000-iteration nested mark/alloc/reset_to loop with max_mark_depth=2 must never overflow.
	for iter := 0; iter < 1000; iter++ {
		m := a.mark()!
		assert m.is_valid()
		assert m.offset() == 0
		assert m.generation() == 0
		assert a.mark_depth() == 1

		inner := a.mark()!
		assert a.mark_depth() == 2

		// Exceeding max_mark_depth fails cleanly.
		if _ := a.mark() {
			assert false
		} else {
			assert err.code() == err_mark_depth_exceeded
			errors.destroy_error(err)
		}
		assert a.mark_depth() == 2

		mut v := a.alloc_bytes(32, 8)!
		v.set(0, u8(iter & 0xff))!
		assert a.used_bytes() >= 32

		a.reset_to(inner)!
		assert a.mark_depth() == 1
		assert a.used_bytes() == 0

		a.reset_to(m)!
		assert a.mark_depth() == 0
		assert a.used_bytes() == 0
	}
}

fn test_arena_rewound_branch_post_reset_and_cross_arena_marks() ! {
	mut a1 := new(ArenaConfig{
		capacity:       512
		base_alignment: 16
		max_mark_depth: 4
		zero_on_reset:  true
	})!

	a1.alloc_bytes(16, 8)!
	m1 := a1.mark()!
	a1.alloc_bytes(16, 8)!
	m2 := a1.mark()!
	a1.alloc_bytes(16, 8)!

	// Rewind to m1; m2 is on a rewound branch and must be permanently invalid.
	a1.reset_to(m1)!
	// Advance past m2.offset() and push a new mark at depth 0 to ensure seq catches stale m2.
	a1.alloc_bytes(64, 8)!
	m_new := a1.mark()!
	assert m_new.is_valid()
	used_before := a1.used_bytes()
	depth_before := a1.mark_depth()

	if _ := a1.reset_to(m2) {
		assert false
	} else {
		assert err.code() == err_invalid_mark
		errors.destroy_error(err)
	}
	// Already-consumed m1 must also be rejected.
	if _ := a1.reset_to(m1) {
		assert false
	} else {
		assert err.code() == err_invalid_mark
		errors.destroy_error(err)
	}
	assert a1.used_bytes() == used_before
	assert a1.mark_depth() == depth_before

	// Post-reset mark rejection.
	a1.reset()!
	assert a1.generation() == 1
	assert a1.used_bytes() == 0
	assert a1.mark_depth() == 0
	if _ := a1.reset_to(m_new) {
		assert false
	} else {
		assert err.code() == err_invalid_mark
		errors.destroy_error(err)
	}

	// Cross-arena mark rejection across destroy-and-recreate.
	m_cross := a1.mark()!
	a1.destroy()

	mut a2 := new(ArenaConfig{
		capacity:       512
		base_alignment: 16
		max_mark_depth: 4
		zero_on_reset:  true
	})!
	defer {
		a2.destroy()
	}
	_ = a2.mark()!
	if _ := a2.reset_to(m_cross) {
		assert false
	} else {
		assert err.code() == err_invalid_mark
		errors.destroy_error(err)
	}
}

fn test_arena_zero_on_reset_scrubbing() ! {
	mut a := unsafe { &Arena(voidptr(vcalloc(int(sizeof(Arena))))) }
	if a == unsafe { nil } {
		panic('test arena allocation failed')
	}
	unsafe {
		*a = new(ArenaConfig{
			capacity:       128
			base_alignment: 16
			max_mark_depth: 2
			zero_on_reset:  true
		})!
	}

	m := a.mark()!
	mut v := unsafe { &memory.MutView[u8](voidptr(vcalloc(int(sizeof(memory.MutView[u8]))))) }
	if v == unsafe { nil } {
		panic('test view allocation failed')
	}
	unsafe {
		*v = a.alloc_bytes(32, 8)!
	}
	v.fill(0xAA)!
	a.reset_to(m)!

	for i := 0; i < 32; i++ {
		assert a.buf.at(i)! == 0
	}

	unsafe {
		*v = a.alloc_bytes(32, 8)!
	}
	v.fill(0xBB)!
	a.reset()!
	for i := 0; i < 32; i++ {
		assert a.buf.at(i)! == 0
	}
	unsafe { free(v) }
	a.destroy()
	unsafe { free(a) }
}

fn test_arena_with_budget_and_denial() ! {
	mut budget := resources.new_budget(resources.BudgetOptions{
		limits:            resources.Limits{
			soft: resources.finite_limit(256)
			hard: resources.finite_limit(256)
		}
		max_active_leases: 4
	})!
	defer {
		budget.destroy()
	}

	mut a1 := new_with_budget(ArenaConfig{
		capacity:       128
		base_alignment: 16
		max_mark_depth: 2
		zero_on_reset:  false
	}, mut budget)!
	assert a1.is_valid()
	assert budget.used() >= 128

	if _ := new_with_budget(ArenaConfig{
		capacity:       200
		base_alignment: 16
		max_mark_depth: 2
		zero_on_reset:  false
	}, mut budget)
	{
		assert false
	} else {
		assert err.code() == err_budget_exceeded
		errors.destroy_error(err)
	}

	a1.destroy()
	assert budget.used() == 0

	mut a2 := new_with_budget(ArenaConfig{
		capacity:       200
		base_alignment: 16
		max_mark_depth: 2
		zero_on_reset:  false
	}, mut budget)!
	a2.destroy()
	assert budget.used() == 0

	budget.close()
	if _ := new_with_budget(ArenaConfig{
		capacity:       64
		base_alignment: 16
		max_mark_depth: 1
		zero_on_reset:  false
	}, mut budget)
	{
		assert false
	} else {
		assert err.code() == err_closed
		errors.destroy_error(err)
	}
}

fn test_scratch_peak_clone_bytes_and_budget() ! {
	mut empty_s := unsafe { &Scratch(voidptr(vcalloc(int(sizeof(Scratch))))) }
	if empty_s == unsafe { nil } {
		panic('test scratch allocation failed')
	}
	assert !empty_s.is_valid()
	assert empty_s.used_bytes() == 0
	assert empty_s.peak_bytes() == 0
	assert empty_s.capacity_bytes() == 0
	assert empty_s.generation() == 0
	if _ := empty_s.alloc_bytes(8, 8) {
		assert false
	} else {
		assert err.code() == err_uninitialized
		errors.destroy_error(err)
	}
	if _ := empty_s.clone_bytes(memory.View[u8]{}) {
		assert false
	} else {
		assert err.code() == err_uninitialized
		errors.destroy_error(err)
	}
	empty_s.destroy()
	unsafe { free(empty_s) }

	mut budget := unsafe { &resources.Budget(voidptr(vcalloc(int(sizeof(resources.Budget))))) }
	if budget == unsafe { nil } {
		panic('test budget allocation failed')
	}
	unsafe {
		*budget = resources.new_budget(resources.BudgetOptions{
			limits:            resources.Limits{
				soft: resources.finite_limit(512)
				hard: resources.finite_limit(512)
			}
			max_active_leases: 4
		})!
	}

	mut s := unsafe { &Scratch(voidptr(vcalloc(int(sizeof(Scratch))))) }
	if s == unsafe { nil } {
		panic('test scratch allocation failed')
	}
	unsafe {
		*s = new_scratch_with_budget(ArenaConfig{
			capacity:       256
			base_alignment: 16
			max_mark_depth: 2
			zero_on_reset:  true
		}, mut budget)!
	}
	assert s.is_valid()
	assert s.capacity_bytes() == 256

	mut v1 := unsafe { &memory.MutView[u8](voidptr(vcalloc(int(sizeof(memory.MutView[u8]))))) }
	if v1 == unsafe { nil } {
		panic('test view allocation failed')
	}
	unsafe {
		*v1 = s.alloc_bytes(64, 8)!
	}
	for i := 0; i < 64; i++ {
		v1.set(i, u8(i + 1))!
	}
	_ = s.alloc_slice[u64](4, 8)!
	peak1 := s.peak_bytes()
	assert peak1 >= 96

	mut cloned := unsafe { &memory.Buffer[u8](voidptr(vcalloc(int(sizeof(memory.Buffer[u8]))))) }
	if cloned == unsafe { nil } {
		panic('test buffer allocation failed')
	}
	unsafe {
		*cloned = s.clone_bytes(v1.as_view()!)!
		free(v1)
	}

	s.reset()!
	assert s.used_bytes() == 0
	assert s.peak_bytes() == peak1
	assert s.generation() == 1

	// Allocate less in cycle 2; peak remains peak1.
	_ = s.alloc_bytes(16, 8)!
	assert s.peak_bytes() == peak1

	s.destroy()
	s.destroy()
	assert !s.is_valid()
	assert budget.used() == 0
	unsafe { free(s) }

	// Cloned buffer survives scratch reset and destroy.
	assert cloned.len() == 64
	for i := 0; i < 64; i++ {
		assert cloned.at(i)! == u8(i + 1)
	}
	cloned.destroy()
	budget.destroy()
	unsafe {
		free(cloned)
		free(budget)
	}
}

struct RegionProbeState {
mut:
	region      &Region = unsafe { nil }
	order       [4]int
	order_len   int
	read_values [4]u64
	reenter_ok  bool
}

fn region_probe_cb_0(user_data voidptr) {
	mut st := unsafe { &RegionProbeState(user_data) }
	if st.order_len < 4 {
		st.order[st.order_len] = 0
		st.order_len++
	}
}

fn region_probe_cb_1(user_data voidptr) {
	mut st := unsafe { &RegionProbeState(user_data) }
	if st.order_len < 4 {
		st.order[st.order_len] = 1
		st.order_len++
	}
	// Reentrant probes during .closing must be safe and fail closed where specified.
	if st.region != unsafe { nil } {
		mut r := st.region
		assert r.is_closed()
		r.close()
		r.destroy()
		mut alloc_denied := false
		if _ := r.alloc_bytes(8, 8) {
			alloc_denied = false
		} else {
			alloc_denied = err.code() == err_closed
			errors.destroy_error(err)
		}
		mut defer_denied := false
		if _ := r.defer_cleanup(region_probe_cb_0, user_data) {
			defer_denied = false
		} else {
			defer_denied = err.code() == err_closed
			errors.destroy_error(err)
		}
		st.reenter_ok = alloc_denied && defer_denied
	}
}

fn region_probe_cb_2(user_data voidptr) {
	mut st := unsafe { &RegionProbeState(user_data) }
	if st.order_len < 4 {
		st.order[st.order_len] = 2
		st.order_len++
	}
}

struct RegionReadCtx {
	view  memory.View[u64]
	state &RegionProbeState = unsafe { nil }
	slot  int
}

fn region_read_arena_cb(user_data voidptr) {
	ctx := unsafe { &RegionReadCtx(user_data) }
	mut st := ctx.state
	val := ctx.view.at(ctx.slot) or {
		unsafe { err.free() }
		0
	}
	if ctx.slot >= 0 && ctx.slot < 4 {
		st.read_values[ctx.slot] = val
	}
}

fn test_region_lifo_reentrancy_and_budget() ! {
	bad_cfg := RegionConfig{
		arena:          ArenaConfig{
			capacity:       128
			base_alignment: 8
			max_mark_depth: 1
			zero_on_reset:  true
		}
		max_finalizers: -1
	}
	if _ := new_region(bad_cfg) {
		assert false
	} else {
		assert err.code() == err_invalid_capacity
		errors.destroy_error(err)
	}

	for bad_count in [max_int, max_int / 2]! {
		bad_arena_cfg := ArenaConfig{
			capacity:       128
			base_alignment: 8
			max_mark_depth: bad_count
			zero_on_reset:  true
		}
		if _ := bad_arena_cfg.validate() {
			assert false
		} else {
			assert err.code() == err_overflow
			errors.destroy_error(err)
		}
		if _ := new(bad_arena_cfg) {
			assert false
		} else {
			assert err.code() == err_overflow
			errors.destroy_error(err)
		}
		bad_region_cfg := RegionConfig{
			arena:          ArenaConfig{
				capacity:       128
				base_alignment: 8
				max_mark_depth: 1
				zero_on_reset:  true
			}
			max_finalizers: bad_count
		}
		if _ := bad_region_cfg.validate() {
			assert false
		} else {
			assert err.code() == err_overflow
			errors.destroy_error(err)
		}
		if _ := new_region(bad_region_cfg) {
			assert false
		} else {
			assert err.code() == err_overflow
			errors.destroy_error(err)
		}
	}

	mut empty_r := Region{}
	assert empty_r.is_closed()
	assert empty_r.finalizer_count() == 0
	assert empty_r.used_bytes() == 0
	assert empty_r.capacity_bytes() == 0
	if _ := empty_r.alloc_bytes(8, 8) {
		assert false
	} else {
		assert err.code() == err_uninitialized
		errors.destroy_error(err)
	}
	if _ := empty_r.defer_cleanup(region_probe_cb_0, unsafe { nil }) {
		assert false
	} else {
		assert err.code() == err_uninitialized
		errors.destroy_error(err)
	}
	empty_r.destroy()

	mut budget := resources.new_budget(resources.BudgetOptions{
		limits:            resources.Limits{
			soft: resources.finite_limit(512)
			hard: resources.finite_limit(512)
		}
		max_active_leases: 4
	})!
	defer {
		budget.destroy()
	}

	mut r := new_region_with_budget(RegionConfig{
		arena:          ArenaConfig{
			capacity:       256
			base_alignment: 16
			max_mark_depth: 2
			zero_on_reset:  true
		}
		max_finalizers: 4
	}, mut budget)!
	assert !r.is_closed()
	assert r.capacity_bytes() == 256

	mut slice := r.alloc_slice[u64](2, 8)!
	slice.set(0, 0x1122334455667788)!
	slice.set(1, 0x99aabbccddeeff00)!

	mut state := RegionProbeState{
		region: &r
	}
	read_ctx := RegionReadCtx{
		view:  slice.as_view()!
		state: &state
		slot:  0
	}

	// Nil callback rejected atomically.
	if _ := r.defer_cleanup(unsafe { nil }, unsafe { nil }) {
		assert false
	} else {
		assert err.code() == err_invalid_callback
		errors.destroy_error(err)
	}
	assert r.finalizer_count() == 0

	r.defer_cleanup(region_probe_cb_0, voidptr(&state))!
	r.defer_cleanup(region_probe_cb_1, voidptr(&state))!
	r.defer_cleanup(region_probe_cb_2, voidptr(&state))!
	r.defer_cleanup(region_read_arena_cb, voidptr(&read_ctx))!
	assert r.finalizer_count() == 4

	// Table full rejected atomically.
	if _ := r.defer_cleanup(region_probe_cb_0, voidptr(&state)) {
		assert false
	} else {
		assert err.code() == err_finalizers_full
		errors.destroy_error(err)
	}
	assert r.finalizer_count() == 4

	r.close()
	assert r.is_closed()
	assert r.finalizer_count() == 0
	assert r.used_bytes() == 0
	assert state.order_len == 3
	assert state.order[0] == 2
	assert state.order[1] == 1
	assert state.order[2] == 0
	assert state.read_values[0] == 0x1122334455667788
	assert state.reenter_ok

	// Repeated close runs 0 extra callbacks.
	r.close()
	assert state.order_len == 3

	// Post-close operations fail with err_closed.
	if _ := r.alloc_bytes(8, 8) {
		assert false
	} else {
		assert err.code() == err_closed
		errors.destroy_error(err)
	}
	if _ := r.alloc_slice[u64](1, 8) {
		assert false
	} else {
		assert err.code() == err_closed
		errors.destroy_error(err)
	}
	if _ := r.defer_cleanup(region_probe_cb_0, voidptr(&state)) {
		assert false
	} else {
		assert err.code() == err_closed
		errors.destroy_error(err)
	}

	r.destroy()
	r.destroy()
	assert budget.used() == 0
}

fn test_arena_max_int_alignment_slack_overflow() ! {
	near_max_cfg := ArenaConfig{
		capacity:       u64(max_int)
		base_alignment: 16
		max_mark_depth: 2
		zero_on_reset:  false
	}
	if _ := new(near_max_cfg) {
		assert false
	} else {
		assert err.code() == err_overflow
		errors.destroy_error(err)
	}

	mut budget := resources.new_budget(resources.BudgetOptions{
		limits:            resources.Limits{
			soft: resources.finite_limit(max_u64)
			hard: resources.finite_limit(max_u64)
		}
		max_active_leases: 2
	})!
	defer {
		budget.destroy()
	}
	if _ := new_with_budget(near_max_cfg, mut budget) {
		assert false
	} else {
		assert err.code() == err_overflow
		errors.destroy_error(err)
	}
	assert budget.used() == 0
}
