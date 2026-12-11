module pool

import memory
import sync.stdatomic
import base.errors
import base.resources

struct PoolItem {
mut:
	a u64
	b u64
}

fn expect_err_code(err IError, expected int) {
	code := err.code()
	errors.destroy_error(err)
	assert code == expected
}

fn test_pool_config_and_uninitialized() {
	bad_cfg := PoolConfig{
		capacity:        0
		zero_on_release: true
	}
	if _ := new_pool[u64](bad_cfg) {
		assert false
	} else {
		expect_err_code(err, err_invalid_config)
	}

	mut uninit := Pool[u64]{}
	assert uninit.cap() == 0
	assert uninit.in_use() == 0
	assert uninit.available() == 0
	assert uninit.is_closed()
	if _ := uninit.acquire() {
		assert false
	} else {
		expect_err_code(err, err_uninitialized)
	}
	if _, _ := uninit.try_acquire() {
		assert false
	} else {
		expect_err_code(err, err_uninitialized)
	}
	uninit.close()
	uninit.destroy()

	mut stale := Lease[u64]{}
	assert !stale.is_active()
	if _ := stale.get() {
		assert false
	} else {
		expect_err_code(err, err_stale_handle)
	}
	if _ := stale.set(42) {
		assert false
	} else {
		expect_err_code(err, err_stale_handle)
	}
	stale.close()
}

fn test_pool_acquire_exhaustion_and_idempotent_lease() {
	mut p := new_pool[u64](PoolConfig{
		capacity:        3
		zero_on_release: true
	}) or {
		unsafe { err.free() }
		assert false
		return
	}
	defer {
		p.destroy()
	}

	assert p.cap() == 3
	assert p.in_use() == 0
	assert p.available() == 3
	assert !p.is_closed()

	mut l1 := p.acquire() or {
		unsafe { err.free() }
		assert false
		return
	}
	mut l2 := p.acquire() or {
		unsafe { err.free() }
		assert false
		return
	}
	mut l3, ok3 := p.try_acquire() or {
		unsafe { err.free() }
		assert false
		return
	}
	assert ok3

	l1.set(101) or {
		unsafe { err.free() }
		assert false
	}
	l2.set(202) or {
		unsafe { err.free() }
		assert false
	}
	l3.set(303) or {
		unsafe { err.free() }
		assert false
	}

	assert (l1.get() or { u64(0) }) == 101
	assert (l2.get() or { u64(0) }) == 202
	assert (l3.get() or { u64(0) }) == 303

	st := p.stats()
	assert st.capacity == 3
	assert st.in_use == 3
	assert st.available == 0
	assert !st.closed

	if _ := p.acquire() {
		assert false
	} else {
		expect_err_code(err, err_exhausted)
	}
	l4, ok4 := p.try_acquire() or {
		unsafe { err.free() }
		assert false
		return
	}
	assert !ok4
	assert !l4.is_active()

	// Accidental alias copy closed while pool is alive returns slot at most once.
	mut l2_alias := l2
	l2.close()
	assert !l2.is_active()
	assert !l2_alias.is_active()
	assert p.in_use() == 2
	assert p.available() == 1

	l2_alias.close()
	l2.close()
	assert p.in_use() == 2
	assert p.available() == 1

	if _ := l2.get() {
		assert false
	} else {
		expect_err_code(err, err_stale_handle)
	}
	if _ := l2.set(999) {
		assert false
	} else {
		expect_err_code(err, err_stale_handle)
	}

	l1.close()
	l3.close()
	assert p.in_use() == 0
	assert p.available() == 3
}

fn test_pool_zero_on_release_policies() {
	mut p_zero := new_pool[PoolItem](PoolConfig{
		capacity:        1
		zero_on_release: true
	}) or {
		unsafe { err.free() }
		assert false
		return
	}
	mut l1 := p_zero.acquire() or {
		unsafe { err.free() }
		assert false
		return
	}
	l1.set(PoolItem{ a: 0x11223344, b: 0x55667788 }) or {
		unsafe { err.free() }
		assert false
	}
	l1.close()

	mut l2 := p_zero.acquire() or {
		unsafe { err.free() }
		assert false
		return
	}
	v2 := l2.get() or {
		unsafe { err.free() }
		assert false
		return
	}
	assert v2.a == 0
	assert v2.b == 0
	l2.close()
	p_zero.destroy()

	mut p_keep := new_pool[PoolItem](PoolConfig{
		capacity:        1
		zero_on_release: false
	}) or {
		unsafe { err.free() }
		assert false
		return
	}
	mut k1 := p_keep.acquire() or {
		unsafe { err.free() }
		assert false
		return
	}
	k1.set(PoolItem{ a: 0xdeadbeef, b: 0xcafebabe }) or {
		unsafe { err.free() }
		assert false
	}
	k1.close()

	mut k2 := p_keep.acquire() or {
		unsafe { err.free() }
		assert false
		return
	}
	vk2 := k2.get() or {
		unsafe { err.free() }
		assert false
		return
	}
	assert vk2.a == 0xdeadbeef
	assert vk2.b == 0xcafebabe
	k2.close()
	p_keep.destroy()
}

fn test_pool_late_release_after_close_and_destroy() {
	mut p := new_pool[u64](PoolConfig{
		capacity:        2
		zero_on_release: true
	}) or {
		unsafe { err.free() }
		assert false
		return
	}
	mut l1 := p.acquire() or {
		unsafe { err.free() }
		assert false
		return
	}
	mut l2 := p.acquire() or {
		unsafe { err.free() }
		assert false
		return
	}
	l1.set(11) or {
		unsafe { err.free() }
		assert false
	}
	l2.set(22) or {
		unsafe { err.free() }
		assert false
	}

	p.close()
	assert p.is_closed()
	if _ := p.acquire() {
		assert false
	} else {
		expect_err_code(err, err_closed)
	}
	l1.close()
	assert p.in_use() == 1

	p.destroy()
	p.destroy()
	assert l2.is_active()
	assert (l2.get() or { u64(0) }) == 22
	l2.close()
	l2.close()
}

fn test_pool_with_budget_and_rollback() {
	mut tiny_budget := resources.new_budget(resources.BudgetOptions{
		limits:            resources.Limits{
			soft: resources.finite_limit(4)
			hard: resources.finite_limit(4)
		}
		max_active_leases: 4
	}) or {
		unsafe { err.free() }
		assert false
		return
	}
	defer {
		tiny_budget.destroy()
	}

	if _ := new_pool_with_budget[u64](PoolConfig{ capacity: 4, zero_on_release: true }, mut
		tiny_budget)
	{
		assert false
	} else {
		expect_err_code(err, err_budget_exceeded)
	}
	assert tiny_budget.used() == 0

	mut ok_budget := resources.new_budget(resources.BudgetOptions{
		limits:            resources.Limits{
			soft: resources.finite_limit(4096)
			hard: resources.finite_limit(4096)
		}
		max_active_leases: 4
	}) or {
		unsafe { err.free() }
		assert false
		return
	}
	defer {
		ok_budget.destroy()
	}

	mut p := new_pool_with_budget[u64](PoolConfig{ capacity: 4, zero_on_release: true }, mut
		ok_budget) or {
		unsafe { err.free() }
		assert false
		return
	}
	assert ok_budget.used() > 0

	mut l := p.acquire() or {
		unsafe { err.free() }
		assert false
		return
	}
	p.destroy()
	// Budget lease stays held until last Lease closes!
	assert ok_budget.used() > 0
	l.close()
	assert ok_budget.used() == 0
}

struct PoolConcurrencyShared {
mut:
	total_success     u64
	unexpected_errors u64
	barrier_hold      u64
	barrier_verified  u64
	barrier_destroy   u64
	destroyed         u64
}

fn pool_worker(p_in &Pool[u64], mut shared PoolConcurrencyShared, worker_id u64, num_workers u64, iterations int) {
	mut p := Pool[u64]{
		state: p_in.state
	}

	// Phase 1: hold distinct leases simultaneously and verify per-lease sentinels.
	mut hold_lease := p.acquire() or {
		unsafe { err.free() }
		stdatomic.add_u64(&shared.unexpected_errors, 1)
		stdatomic.add_u64(&shared.barrier_hold, 1)
		stdatomic.add_u64(&shared.barrier_verified, 1)
		stdatomic.add_u64(&shared.barrier_destroy, 1)
		return
	}
	hold_val := (worker_id << 32) | u64(0xA5A55A5A)
	hold_lease.set(hold_val) or {
		unsafe { err.free() }
		stdatomic.add_u64(&shared.unexpected_errors, 1)
	}
	stdatomic.add_u64(&shared.barrier_hold, 1)
	for stdatomic.load_u64(&shared.barrier_hold) < num_workers {
	}
	got_hold := hold_lease.get() or {
		unsafe { err.free() }
		stdatomic.add_u64(&shared.unexpected_errors, 1)
		u64(0)
	}
	if got_hold != hold_val {
		stdatomic.add_u64(&shared.unexpected_errors, 1)
	} else {
		stdatomic.add_u64(&shared.total_success, 1)
	}
	stdatomic.add_u64(&shared.barrier_verified, 1)
	for stdatomic.load_u64(&shared.barrier_verified) < num_workers {
	}
	hold_lease.close()

	// Phase 2: concurrent try_acquire/set/get/close contention.
	for i := 0; i < iterations; i++ {
		mut l, ok := p.try_acquire() or {
			unsafe { err.free() }
			stdatomic.add_u64(&shared.unexpected_errors, 1)
			continue
		}
		if ok {
			val := (worker_id << 32) | u64(i)
			mut set_ok := true
			l.set(val) or {
				unsafe { err.free() }
				stdatomic.add_u64(&shared.unexpected_errors, 1)
				set_ok = false
			}
			got := l.get() or {
				unsafe { err.free() }
				stdatomic.add_u64(&shared.unexpected_errors, 1)
				set_ok = false
				u64(0)
			}
			if set_ok {
				if got != val {
					stdatomic.add_u64(&shared.unexpected_errors, 1)
				} else {
					stdatomic.add_u64(&shared.total_success, 1)
				}
			}
			l.close()
		}
	}

	// Phase 3: hold active lease across Pool.destroy(), then verify and release concurrently.
	mut late_lease := p.acquire() or {
		unsafe { err.free() }
		stdatomic.add_u64(&shared.unexpected_errors, 1)
		stdatomic.add_u64(&shared.barrier_destroy, 1)
		return
	}
	late_val := (worker_id << 32) | u64(0xCAFEBABE)
	late_lease.set(late_val) or {
		unsafe { err.free() }
		stdatomic.add_u64(&shared.unexpected_errors, 1)
	}
	stdatomic.add_u64(&shared.barrier_destroy, 1)
	for stdatomic.load_u64(&shared.destroyed) == 0 {
	}
	late_got := late_lease.get() or {
		unsafe { err.free() }
		stdatomic.add_u64(&shared.unexpected_errors, 1)
		u64(0)
	}
	if late_got != late_val {
		stdatomic.add_u64(&shared.unexpected_errors, 1)
	} else {
		stdatomic.add_u64(&shared.total_success, 1)
	}
	late_lease.close()
}

fn test_pool_concurrent_contention() ! {
	num_workers := 4
	mut p := unsafe { &Pool[u64](voidptr(vcalloc(int(sizeof(Pool[u64]))))) }
	if p == unsafe { nil } {
		panic('test pool allocation failed')
	}
	unsafe {
		*p = new_pool[u64](PoolConfig{
			capacity:        num_workers
			zero_on_release: true
		})!
	}
	mut shared := unsafe { &PoolConcurrencyShared(voidptr(vcalloc(int(sizeof(PoolConcurrencyShared))))) }
	if shared == unsafe { nil } {
		panic('test shared state allocation failed')
	}
	defer {
		p.destroy()
		unsafe {
			free(p)
			free(shared)
		}
	}

	mut threads := []thread{len: num_workers, cap: num_workers}
	for i := 0; i < num_workers; i++ {
		threads[i] = spawn pool_worker(p, mut shared, u64(i + 1), u64(num_workers), 100)
	}
	for stdatomic.load_u64(&shared.barrier_destroy) < u64(num_workers) {
	}
	// Destroy pool while all worker leases are still active.
	p.destroy()
	stdatomic.store_u64(&shared.destroyed, 1)

	for i := 0; i < num_workers; i++ {
		threads[i].wait()
	}
	unsafe { threads.free() }
	assert stdatomic.load_u64(&shared.total_success) > 0
	assert stdatomic.load_u64(&shared.unexpected_errors) == 0
	assert p.is_closed()
}

fn test_buffer_pool_config_and_errors() {
	if _ := new_buffer_pool(BufferPoolConfig{}) {
		assert false
	} else {
		expect_err_code(err, err_invalid_config)
	}
	c_dup := [SizeClass{ block_size: 64, count: 2 }, SizeClass{ block_size: 64, count: 2 }]
	if _ := new_buffer_pool(BufferPoolConfig{
		classes:   c_dup
		alignment: 16
		spill:     .exact_class
	})
	{
		assert false
	} else {
		expect_err_code(err, err_invalid_config)
	}
	unsafe { c_dup.free() }
	c_bad_align := [SizeClass{ block_size: 64, count: 2 }]
	if _ := new_buffer_pool(BufferPoolConfig{
		classes:   c_bad_align
		alignment: 12
		spill:     .exact_class
	})
	{
		assert false
	} else {
		expect_err_code(err, err_invalid_config)
	}
	unsafe { c_bad_align.free() }

	c_ok := [SizeClass{ block_size: 32, count: 1 }, SizeClass{ block_size: 128, count: 1 }]
	mut bp := new_buffer_pool(BufferPoolConfig{
		classes:         c_ok
		alignment:       64
		spill:           .exact_class
		zero_on_release: true
	}) or {
		unsafe { c_ok.free() }
		unsafe { err.free() }
		assert false
		return
	}
	unsafe { c_ok.free() }
	defer {
		bp.destroy()
	}

	assert bp.class_count() == 2
	assert (bp.class_size(0) or { u64(0) }) == 32
	assert (bp.class_size(1) or { u64(0) }) == 128
	assert bp.alignment() == 64

	if _ := bp.class_size(2) {
		assert false
	} else {
		expect_err_code(err, err_out_of_bounds)
	}
	if _ := bp.acquire(0) {
		assert false
	} else {
		expect_err_code(err, err_invalid_size)
	}
	if _, _ := bp.try_acquire(0) {
		assert false
	} else {
		expect_err_code(err, err_invalid_size)
	}
	if _ := bp.acquire(129) {
		assert false
	} else {
		expect_err_code(err, err_size_too_large)
	}

	mut l1 := bp.acquire(16) or {
		unsafe { err.free() }
		assert false
		return
	}
	assert l1.requested_len() == 16
	assert l1.class_size() == 32
	assert l1.alignment() == 64
	assert (bp.in_use_in_class(0) or { -1 }) == 1
	assert (bp.available_in_class(0) or { -1 }) == 0

	// .exact_class denies spill to 128-byte class.
	if _ := bp.acquire(16) {
		assert false
	} else {
		expect_err_code(err, err_exhausted)
	}
	_, ok_spill := bp.try_acquire(16) or {
		unsafe { err.free() }
		assert false
		return
	}
	assert !ok_spill

	l1.close()
	assert !l1.is_active()
	assert l1.requested_len() == 0
	assert l1.class_size() == 0
	assert l1.alignment() == 0
}

fn test_buffer_pool_spill_views_rw_and_zeroization() {
	c_spill := [SizeClass{ block_size: 16, count: 1 }, SizeClass{ block_size: 64, count: 2 }]
	mut bp := unsafe { &BufferPool(voidptr(vcalloc(int(sizeof(BufferPool))))) }
	if bp == unsafe { nil } {
		panic('test buffer pool allocation failed')
	}
	unsafe {
		*bp = new_buffer_pool(BufferPoolConfig{
			classes:         c_spill
			alignment:       64
			spill:           .allow_larger_class
			zero_on_release: true
		}) or {
			c_spill.free()
			free(bp)
			err.free()
			assert false
			return
		}
		c_spill.free()
	}

	mut l1 := unsafe { &BufferLease(voidptr(vcalloc(int(sizeof(BufferLease))))) }
	if l1 == unsafe { nil } {
		panic('test lease allocation failed')
	}
	unsafe {
		*l1 = bp.acquire(10) or {
			free(l1)
			bp.destroy()
			free(bp)
			err.free()
			assert false
			return
		}
	}
	mut l2 := unsafe { &BufferLease(voidptr(vcalloc(int(sizeof(BufferLease))))) }
	if l2 == unsafe { nil } {
		panic('test lease allocation failed')
	}
	unsafe {
		*l2 = bp.acquire(10) or {
			l1.close()
			free(l1)
			free(l2)
			bp.destroy()
			free(bp)
			err.free()
			assert false
			return
		}
	}
	// Spilled to class 1 (64 bytes).
	assert l2.class_size() == 64
	assert l2.requested_len() == 10

	src := [u8(0xAA), 0xBB, 0xCC, 0xDD]
	written := l2.write_from(2, src) or {
		unsafe { err.free() }
		assert false
		return
	}
	assert written == 4

	mut dst := []u8{len: 4, cap: 4}
	read_n := l2.read_into(2, mut dst) or {
		unsafe { err.free() }
		assert false
		return
	}
	assert read_n == 4
	assert dst == src

	// Bounds checks on read_into / write_from.
	if _ := l2.write_from(8, src) {
		assert false
	} else {
		expect_err_code(err, err_out_of_bounds)
	}
	if _ := l2.read_into(8, mut dst) {
		assert false
	} else {
		expect_err_code(err, err_out_of_bounds)
	}
	unsafe {
		dst.free()
		src.free()
	}

	// View alignment & mut view roundtrip (scoped before close!).
	mut mv := unsafe { &memory.MutView[u8](voidptr(vcalloc(int(sizeof(memory.MutView[u8]))))) }
	if mv == unsafe { nil } {
		panic('test view allocation failed')
	}
	unsafe {
		*mv = l2.as_mut_view() or {
			free(mv)
			err.free()
			assert false
			return
		}
	}
	assert mv.len() == 10
	assert mv.alignment() == 64
	mv_addr := mv.address() or {
		unsafe { free(mv) }
		unsafe { err.free() }
		assert false
		return
	}
	assert mv_addr % 64 == 0
	mv.set(0, 0x42) or {
		unsafe { err.free() }
		assert false
	}
	unsafe { free(mv) }
	ro := l2.as_view() or {
		unsafe { err.free() }
		assert false
		return
	}
	assert (ro.at(0) or { u8(0) }) == 0x42
	assert (ro.at(2) or { u8(0) }) == 0xAA

	l1.close()
	l2.close()
	l2.close()
	unsafe {
		free(l1)
		free(l2)
	}

	// Verify zero_on_release scrubbed the spilled 64-byte slot before reuse.
	mut l3 := unsafe { &BufferLease(voidptr(vcalloc(int(sizeof(BufferLease))))) }
	if l3 == unsafe { nil } {
		panic('test lease allocation failed')
	}
	unsafe {
		*l3 = bp.acquire(64) or {
			free(l3)
			bp.destroy()
			free(bp)
			err.free()
			assert false
			return
		}
	}
	mut check := []u8{len: 64, cap: 64}
	l3.read_into(0, mut check) or {
		unsafe { err.free() }
		assert false
	}
	for b in check {
		assert b == 0
	}
	unsafe { check.free() }

	// Safe release after destroy().
	bp.destroy()
	unsafe { free(bp) }
	assert l3.is_active()
	l3.close()
	unsafe { free(l3) }
}

fn test_buffer_pool_with_budget_and_rollback() {
	mut small_b := resources.new_budget(resources.BudgetOptions{
		limits:            resources.Limits{
			soft: resources.finite_limit(32)
			hard: resources.finite_limit(32)
		}
		max_active_leases: 2
	}) or {
		unsafe { err.free() }
		assert false
		return
	}
	defer {
		small_b.destroy()
	}

	c_b1 := [SizeClass{ block_size: 64, count: 2 }]
	if _ := new_buffer_pool_with_budget(BufferPoolConfig{
		classes:   c_b1
		alignment: 16
		spill:     .exact_class
	}, mut small_b)
	{
		assert false
	} else {
		expect_err_code(err, err_budget_exceeded)
	}
	unsafe { c_b1.free() }
	assert small_b.used() == 0

	mut big_b := resources.new_budget(resources.BudgetOptions{
		limits:            resources.Limits{
			soft: resources.finite_limit(4096)
			hard: resources.finite_limit(4096)
		}
		max_active_leases: 2
	}) or {
		unsafe { err.free() }
		assert false
		return
	}
	defer {
		big_b.destroy()
	}

	c_b2 := [SizeClass{ block_size: 64, count: 2 }]
	mut bp := new_buffer_pool_with_budget(BufferPoolConfig{
		classes:   c_b2
		alignment: 16
		spill:     .exact_class
	}, mut big_b) or {
		unsafe { c_b2.free() }
		unsafe { err.free() }
		assert false
		return
	}
	unsafe { c_b2.free() }
	assert big_b.used() > 0
	mut l := bp.acquire(32) or {
		unsafe { err.free() }
		assert false
		return
	}
	bp.destroy()
	assert big_b.used() > 0
	l.close()
	assert big_b.used() == 0
}

fn test_slab_multiword_bitmap_and_stale_cross_slab() {
	// Reject under-aligned SlabConfig (align_of[u64]() == 8).
	if _ := new_slab[u64](SlabConfig{
		capacity:       16
		alignment:      4
		zero_on_remove: true
	})
	{
		assert false
	} else {
		expect_err_code(err, err_invalid_config)
	}

	mut s := unsafe { &Slab[u64](voidptr(vcalloc(int(sizeof(Slab[u64]))))) }
	if s == unsafe { nil } {
		panic('test slab allocation failed')
	}
	unsafe {
		*s = new_slab[u64](SlabConfig{
			capacity:       130
			alignment:      64
			zero_on_remove: true
		}) or {
			free(s)
			err.free()
			assert false
			return
		}
	}
	assert s.is_valid()
	assert s.cap() == 130
	assert s.len() == 0
	assert s.alignment() == 64
	addr := s.address() or {
		unsafe { err.free() }
		assert false
		return
	}
	assert addr % 64 == 0

	mut tokens := []SlotToken{len: 130, cap: 130}
	for i := 0; i < 130; i++ {
		tok := s.insert(u64(1000 + i)) or {
			unsafe { err.free() }
			assert false
			return
		}
		assert tok.is_valid()
		assert tok.index() == i
		assert tok.generation() == 1
		tokens[i] = tok
	}
	assert s.len() == 130
	if _ := s.insert(9999) {
		assert false
	} else {
		expect_err_code(err, err_exhausted)
	}
	assert s.len() == 130

	// Remove across bitmap word boundaries (0, 63, 64, 65, 129).
	holes := [0, 63, 64, 65, 129]
	for idx in holes {
		removed := s.remove(tokens[idx]) or {
			unsafe { err.free() }
			assert false
			return
		}
		assert removed == u64(1000 + idx)
		assert !(s.is_occupied(idx) or { true })
		assert !s.contains(tokens[idx])
	}
	assert s.len() == 125

	// Re-insert into freed slots -> generation increments to 2; old tokens remain stale.
	for idx in holes {
		new_tok := s.insert(u64(2000 + idx)) or {
			unsafe { err.free() }
			assert false
			return
		}
		assert new_tok.index() == idx
		assert new_tok.generation() == 2
		assert s.contains(new_tok)
		assert !s.contains(tokens[idx])
		if _ := s.get(tokens[idx]) {
			assert false
		} else {
			expect_err_code(err, err_stale_handle)
		}
		if _ := s.set(tokens[idx], 77) {
			assert false
		} else {
			expect_err_code(err, err_stale_handle)
		}
		if _ := s.remove(tokens[idx]) {
			assert false
		} else {
			expect_err_code(err, err_stale_handle)
		}
		tokens[idx] = new_tok
	}

	if _ := s.is_occupied(-1) {
		assert false
	} else {
		expect_err_code(err, err_out_of_bounds)
	}
	if _ := s.is_occupied(130) {
		assert false
	} else {
		expect_err_code(err, err_out_of_bounds)
	}

	// Cross-slab token test including destroy + recreate.
	saved_tok := tokens[10]
	unsafe {
		tokens.free()
		holes.free()
	}
	s.destroy()
	s.destroy()
	assert !s.is_valid()
	unsafe { free(s) }

	mut s2 := unsafe { &Slab[u64](voidptr(vcalloc(int(sizeof(Slab[u64]))))) }
	if s2 == unsafe { nil } {
		panic('test slab allocation failed')
	}
	unsafe {
		*s2 = new_slab[u64](SlabConfig{
			capacity:       130
			alignment:      64
			zero_on_remove: false
		}) or {
			free(s2)
			err.free()
			assert false
			return
		}
	}
	_ := s2.insert(55) or {
		unsafe { err.free() }
		assert false
		return
	}
	assert !s2.contains(saved_tok)
	if _ := s2.get(saved_tok) {
		assert false
	} else {
		expect_err_code(err, err_stale_handle)
	}
	s2.destroy()
	unsafe { free(s2) }
}

fn test_oversized_counts_zero_alloc_overflow() {
	mut b := resources.new_budget(resources.BudgetOptions{
		limits:            resources.Limits{
			soft: resources.finite_limit(max_u64)
			hard: resources.finite_limit(max_u64)
		}
		max_active_leases: 4
	}) or {
		unsafe { err.free() }
		assert false
		return
	}
	defer {
		b.destroy()
	}

	// Pool[u8]: max_int and max_int / 2 must fail metadata preflight before any allocation/budget reservation.
	if _ := new_pool[u8](PoolConfig{ capacity: max_int, zero_on_release: false }) {
		assert false
	} else {
		expect_err_code(err, err_overflow)
	}
	if _ := new_pool[u8](PoolConfig{ capacity: max_int / 2, zero_on_release: false }) {
		assert false
	} else {
		expect_err_code(err, err_overflow)
	}
	if _ := new_pool_with_budget[u8](PoolConfig{ capacity: max_int / 2, zero_on_release: false }, mut
		b)
	{
		assert false
	} else {
		expect_err_code(err, err_overflow)
	}
	assert b.used() == 0

	// BufferPool: max_int and max_int / 2 must fail metadata preflight before any allocation/budget reservation.
	c_max := [SizeClass{ block_size: 8, count: max_int }]
	if _ := new_buffer_pool(BufferPoolConfig{
		classes:   c_max
		alignment: 8
		spill:     .exact_class
	})
	{
		assert false
	} else {
		expect_err_code(err, err_overflow)
	}
	unsafe { c_max.free() }

	c_half := [SizeClass{ block_size: 8, count: max_int / 2 }]
	if _ := new_buffer_pool(BufferPoolConfig{
		classes:   c_half
		alignment: 8
		spill:     .exact_class
	})
	{
		assert false
	} else {
		expect_err_code(err, err_overflow)
	}
	if _ := new_buffer_pool_with_budget(BufferPoolConfig{
		classes:   c_half
		alignment: 8
		spill:     .exact_class
	}, mut b)
	{
		assert false
	} else {
		expect_err_code(err, err_overflow)
	}
	unsafe { c_half.free() }
	assert b.used() == 0

	// Slab[u8]: max_int and max_int / 2 must fail bitmap/metadata preflight before AlignedBuffer allocation.
	if _ := new_slab[u8](SlabConfig{ capacity: max_int, alignment: 8, zero_on_remove: false }) {
		assert false
	} else {
		expect_err_code(err, err_overflow)
	}
	if _ := new_slab[u8](SlabConfig{ capacity: max_int / 2, alignment: 8, zero_on_remove: false }) {
		assert false
	} else {
		expect_err_code(err, err_overflow)
	}
}

fn buffer_pool_worker(bp_in &BufferPool, mut shared PoolConcurrencyShared, worker_id u64, num_workers u64, iterations int) {
	mut bp := BufferPool{
		state: bp_in.state
	}
	mut src := []u8{len: 24, cap: 24}
	mut dst := []u8{len: 24, cap: 24}
	for k := 0; k < 24; k++ {
		src[k] = u8((worker_id * 31 + u64(k)) & 0xff)
	}
	defer {
		unsafe {
			src.free()
			dst.free()
		}
	}

	// Phase 1: hold simultaneous active BufferLeases and verify per-lease bytes.
	mut hold_lease := bp.acquire(24) or {
		unsafe { err.free() }
		stdatomic.add_u64(&shared.unexpected_errors, 1)
		stdatomic.add_u64(&shared.barrier_hold, 1)
		stdatomic.add_u64(&shared.barrier_verified, 1)
		stdatomic.add_u64(&shared.barrier_destroy, 1)
		return
	}
	hold_lease.write_from(0, src) or {
		unsafe { err.free() }
		stdatomic.add_u64(&shared.unexpected_errors, 1)
	}
	stdatomic.add_u64(&shared.barrier_hold, 1)
	for stdatomic.load_u64(&shared.barrier_hold) < num_workers {
	}
	hold_lease.read_into(0, mut dst) or {
		unsafe { err.free() }
		stdatomic.add_u64(&shared.unexpected_errors, 1)
	}
	mut hold_match := true
	for k := 0; k < 24; k++ {
		if dst[k] != src[k] {
			hold_match = false
			break
		}
	}
	if !hold_match {
		stdatomic.add_u64(&shared.unexpected_errors, 1)
	} else {
		stdatomic.add_u64(&shared.total_success, 1)
	}
	stdatomic.add_u64(&shared.barrier_verified, 1)
	for stdatomic.load_u64(&shared.barrier_verified) < num_workers {
	}
	hold_lease.close()

	// Phase 2: concurrent try_acquire/acquire contention with write/verify/close.
	for i := 0; i < iterations; i++ {
		req_sz := if i % 2 == 0 { u64(24) } else { u64(64) }
		mut l := BufferLease{}
		mut ok := false
		if i % 4 == 0 {
			l = bp.acquire(req_sz) or {
				code := err.code()
				unsafe { err.free() }
				if code != err_exhausted {
					stdatomic.add_u64(&shared.unexpected_errors, 1)
				}
				continue
			}
			ok = true
		} else {
			l, ok = bp.try_acquire(req_sz) or {
				unsafe { err.free() }
				stdatomic.add_u64(&shared.unexpected_errors, 1)
				continue
			}
		}
		if ok {
			src[0] = u8((worker_id + u64(i)) & 0xff)
			mut rw_ok := true
			l.write_from(0, src) or {
				unsafe { err.free() }
				stdatomic.add_u64(&shared.unexpected_errors, 1)
				rw_ok = false
			}
			l.read_into(0, mut dst) or {
				unsafe { err.free() }
				stdatomic.add_u64(&shared.unexpected_errors, 1)
				rw_ok = false
			}
			if rw_ok {
				mut match_ok := true
				for k := 0; k < 24; k++ {
					if dst[k] != src[k] {
						match_ok = false
						break
					}
				}
				if !match_ok {
					stdatomic.add_u64(&shared.unexpected_errors, 1)
				} else {
					stdatomic.add_u64(&shared.total_success, 1)
				}
			}
			l.close()
		}
	}

	// Phase 3: hold active BufferLease across BufferPool.destroy(), then verify and close.
	mut late_lease := bp.acquire(24) or {
		unsafe { err.free() }
		stdatomic.add_u64(&shared.unexpected_errors, 1)
		stdatomic.add_u64(&shared.barrier_destroy, 1)
		return
	}
	src[0] = u8((worker_id ^ 0x5A) & 0xff)
	late_lease.write_from(0, src) or {
		unsafe { err.free() }
		stdatomic.add_u64(&shared.unexpected_errors, 1)
	}
	stdatomic.add_u64(&shared.barrier_destroy, 1)
	for stdatomic.load_u64(&shared.destroyed) == 0 {
	}
	late_lease.read_into(0, mut dst) or {
		unsafe { err.free() }
		stdatomic.add_u64(&shared.unexpected_errors, 1)
	}
	mut late_match := true
	for k := 0; k < 24; k++ {
		if dst[k] != src[k] {
			late_match = false
			break
		}
	}
	if !late_match {
		stdatomic.add_u64(&shared.unexpected_errors, 1)
	} else {
		stdatomic.add_u64(&shared.total_success, 1)
	}
	late_lease.close()
}

fn test_buffer_pool_concurrent_stress() ! {
	num_workers := 4
	classes := [
		SizeClass{ block_size: 32, count: num_workers },
		SizeClass{ block_size: 128, count: num_workers },
	]
	mut bp := unsafe { &BufferPool(voidptr(vcalloc(int(sizeof(BufferPool))))) }
	if bp == unsafe { nil } {
		panic('test buffer pool allocation failed')
	}
	unsafe {
		*bp = new_buffer_pool(BufferPoolConfig{
			classes:         classes
			alignment:       64
			spill:           .allow_larger_class
			zero_on_release: true
		}) or {
			classes.free()
			free(bp)
			return err
		}
		classes.free()
	}
	mut shared := unsafe { &PoolConcurrencyShared(voidptr(vcalloc(int(sizeof(PoolConcurrencyShared))))) }
	if shared == unsafe { nil } {
		panic('test shared state allocation failed')
	}
	defer {
		bp.destroy()
		unsafe {
			free(bp)
			free(shared)
		}
	}

	mut threads := []thread{len: num_workers, cap: num_workers}
	for i := 0; i < num_workers; i++ {
		threads[i] = spawn buffer_pool_worker(bp, mut shared, u64(i + 1), u64(num_workers), 100)
	}
	for stdatomic.load_u64(&shared.barrier_destroy) < u64(num_workers) {
	}
	// Destroy BufferPool while all worker leases are still active.
	bp.destroy()
	stdatomic.store_u64(&shared.destroyed, 1)

	for i := 0; i < num_workers; i++ {
		threads[i].wait()
	}
	unsafe { threads.free() }
	assert stdatomic.load_u64(&shared.total_success) > 0
	assert stdatomic.load_u64(&shared.unexpected_errors) == 0
	assert bp.is_closed()
}
