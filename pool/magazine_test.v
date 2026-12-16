module pool

import sync.stdatomic
import base.errors

fn mag_expect_err(err IError, expected int) {
	code := err.code()
	errors.destroy_error(err)
	assert code == expected
}

fn test_magazine_config_and_uninitialized() {
	mut p := new_pool[u64](PoolConfig{
		capacity:        8
		zero_on_release: true
	}) or {
		errors.destroy_error(err)
		assert false
		return
	}
	defer {
		p.destroy()
	}

	if _ := new_pool_magazine[u64](p, PoolMagazineConfig{}) {
		assert false
	} else {
		mag_expect_err(err, err_invalid_config)
	}
	if _ := new_pool_magazine[u64](p, PoolMagazineConfig{ batch_cap: -4 }) {
		assert false
	} else {
		mag_expect_err(err, err_invalid_config)
	}
	if _ := new_pool_magazine[u64](p, PoolMagazineConfig{ batch_cap: 9 }) {
		assert false
	} else {
		mag_expect_err(err, err_invalid_config)
	}
	if _ := new_pool_magazine[u64](p, PoolMagazineConfig{ batch_cap: int(u64(1) << 50) }) {
		assert false
	} else {
		mag_expect_err(err, err_invalid_config)
	}

	uninit_pool := Pool[u64]{}
	if _ := new_pool_magazine[u64](uninit_pool, PoolMagazineConfig{ batch_cap: 4 }) {
		assert false
	} else {
		mag_expect_err(err, err_uninitialized)
	}

	mut uninit_mag := PoolMagazine[u64]{}
	assert !uninit_mag.is_valid()
	assert uninit_mag.cached() == 0
	assert uninit_mag.batch_cap() == 0
	if _ := uninit_mag.acquire() {
		assert false
	} else {
		mag_expect_err(err, err_uninitialized)
	}
	if _, _ := uninit_mag.try_acquire() {
		assert false
	} else {
		mag_expect_err(err, err_uninitialized)
	}
	mut live_lease := p.acquire() or {
		errors.destroy_error(err)
		assert false
		return
	}
	// Error-atomic: releasing into uninitialized magazine must leave live_lease intact.
	if _ := uninit_mag.release(mut live_lease) {
		assert false
	} else {
		mag_expect_err(err, err_uninitialized)
	}
	assert live_lease.is_active()
	live_lease.close()
	uninit_mag.flush()
	uninit_mag.destroy()
	uninit_mag.destroy()
}

fn verify_magazine_overflow_drain(mut p Pool[u64], mag PoolMagazine[u64]) {
	mut all := []Lease[u64]{cap: 12}
	for _ in 0 .. 12 {
		l := p.acquire() or {
			errors.destroy_error(err)
			assert false
			return
		}
		all << l
	}
	assert p.in_use() == 12
	assert p.available() == 0
	for i := 0; i < 12; i++ {
		mag.release(mut all[i]) or {
			errors.destroy_error(err)
			assert false
		}
	}
	unsafe { all.free() }
}

fn test_magazine_accounting_batch_flush_and_zeroization() {
	mut p := new_pool[u64](PoolConfig{
		capacity:        12
		zero_on_release: true
	}) or {
		errors.destroy_error(err)
		assert false
		return
	}
	defer {
		p.destroy()
	}

	mut mag := new_pool_magazine[u64](p, PoolMagazineConfig{ batch_cap: 8 }) or {
		errors.destroy_error(err)
		assert false
		return
	}
	assert mag.is_valid()
	assert mag.batch_cap() == 8
	assert mag.cached() == 0

	// First acquire refills ceil(8/2) = 4 slots: 1 handed out, 3 cached locally.
	mut l1 := mag.acquire() or {
		errors.destroy_error(err)
		assert false
		return
	}
	l1.set(0x123456789abcdef0) or {
		errors.destroy_error(err)
		assert false
	}
	st1 := p.stats()
	assert st1.capacity == 12
	assert st1.in_use == 1
	assert st1.magazine_retained == 3
	assert st1.available == 8
	assert st1.in_use + st1.magazine_retained + st1.available == st1.capacity
	assert mag.cached() == 3

	// Release back into magazine: local cache grows 3 -> 4, in_use -> 0, slot zeroed.
	mag.release(mut l1) or {
		errors.destroy_error(err)
		assert false
	}
	assert !l1.is_active()
	st2 := p.stats()
	assert st2.in_use == 0
	assert st2.magazine_retained == 4
	assert st2.available == 8
	assert mag.cached() == 4

	// Re-acquire reuses LIFO slot from local cache and observes zero_on_release.
	mut l2 := mag.acquire() or {
		errors.destroy_error(err)
		assert false
		return
	}
	got2 := l2.get() or {
		errors.destroy_error(err)
		assert false
		u64(1)
	}
	assert got2 == 0
	mag.release(mut l2) or {
		errors.destroy_error(err)
		assert false
	}

	// Explicit flush returns all cached slots to central pool while keeping magazine valid.
	mag.flush()
	assert mag.is_valid()
	assert mag.cached() == 0
	st3 := p.stats()
	assert st3.in_use == 0
	assert st3.magazine_retained == 0
	assert st3.available == 12

	// Overflow drain: acquire all 12 via Pool, release all 12 into magazine (batch_cap=8).
	verify_magazine_overflow_drain(mut p, mag)
	st4 := p.stats()
	assert st4.in_use == 0
	assert st4.magazine_retained == mag.cached()
	assert st4.magazine_retained <= 8
	assert st4.magazine_retained + st4.available == 12

	// Destroy flushes remaining cached slots and is idempotent.
	mag.destroy()
	mag.destroy()
	assert !mag.is_valid()
	assert p.magazine_retained() == 0
	assert p.available() == 12
}

fn test_magazine_foreign_stale_and_closed_pool_guards() {
	mut p1 := new_pool[u64](PoolConfig{
		capacity:        4
		zero_on_release: false
	}) or {
		errors.destroy_error(err)
		assert false
		return
	}
	mut p2 := new_pool[u64](PoolConfig{
		capacity:        4
		zero_on_release: false
	}) or {
		errors.destroy_error(err)
		p1.destroy()
		assert false
		return
	}
	defer {
		p2.destroy()
	}

	mut mag1 := new_pool_magazine[u64](p1, PoolMagazineConfig{ batch_cap: 4 }) or {
		errors.destroy_error(err)
		p1.destroy()
		assert false
		return
	}
	mut l2 := p2.acquire() or {
		errors.destroy_error(err)
		mag1.destroy()
		p1.destroy()
		assert false
		return
	}
	l2.set(777) or {
		errors.destroy_error(err)
		assert false
	}

	// Cross-pool release must fail closed without touching l2 or p2.
	if _ := mag1.release(mut l2) {
		assert false
	} else {
		mag_expect_err(err, err_stale_handle)
	}
	assert l2.is_active()
	assert (l2.get() or { u64(0) }) == 777
	assert p2.in_use() == 1
	l2.close()

	// Stale lease release fails closed.
	mut stale := Lease[u64]{}
	if _ := mag1.release(mut stale) {
		assert false
	} else {
		mag_expect_err(err, err_stale_handle)
	}

	// Acquire from mag1, keep cached slots + active lease across Pool.close() and Pool.destroy().
	mut l1 := mag1.acquire() or {
		errors.destroy_error(err)
		assert false
		return
	}
	l1.set(555) or {
		errors.destroy_error(err)
		assert false
	}
	assert mag1.cached() == 1
	p1.close()

	// New magazines on a closed pool fail closed.
	if _ := new_pool_magazine[u64](p1, PoolMagazineConfig{ batch_cap: 2 }) {
		assert false
	} else {
		mag_expect_err(err, err_closed)
	}
	// Acquiring from a magazine whose pool is closed fails closed even with cached slots!
	if _ := mag1.acquire() {
		assert false
	} else {
		mag_expect_err(err, err_closed)
	}
	if _, _ := mag1.try_acquire() {
		assert false
	} else {
		mag_expect_err(err, err_closed)
	}

	// Destroy pool while magazine AND lease are both still live.
	p1.destroy()
	assert l1.is_active()
	assert (l1.get() or { u64(0) }) == 555
	// Releasing lease into magazine after pool.destroy() is safe; mag1.destroy() frees PoolState.
	mag1.release(mut l1) or {
		errors.destroy_error(err)
		assert false
	}
	assert !l1.is_active()
	mag1.destroy()
}

struct MagazineStressShared {
mut:
	ops_completed     u64
	unexpected_errors u64
	stats_checks      u64
	done_workers      u64
	handoff_ready     u64
	handoff_done      u64
	handoff_lease     Lease[u64]
}

fn magazine_stress_worker(p_in &Pool[u64], mut shared MagazineStressShared, worker_id u64, num_workers int, batch_cap int, iterations int) {
	p := Pool[u64]{
		state: p_in.state
	}
	mut mag := new_pool_magazine[u64](p, PoolMagazineConfig{ batch_cap: batch_cap }) or {
		errors.destroy_error(err)
		stdatomic.add_u64(&shared.unexpected_errors, 1)
		if num_workers >= 2 {
			if worker_id == 1 {
				stdatomic.store_u64(&shared.handoff_ready, 2)
			} else if worker_id == 2 {
				stdatomic.store_u64(&shared.handoff_done, 2)
			}
		}
		stdatomic.add_u64(&shared.done_workers, 1)
		return
	}
	defer {
		mag.destroy()
	}

	// Phase 1: high-frequency local acquire/set/get/release + periodic bursty batch refill/drain.
	mut burst := []Lease[u64]{cap: 8}
	for i := 0; i < iterations; i++ {
		if i % 17 == 0 {
			for b := 0; b < 4; b++ {
				mut bl, ok := mag.try_acquire() or {
					errors.destroy_error(err)
					stdatomic.add_u64(&shared.unexpected_errors, 1)
					break
				}
				if ok {
					val := (worker_id << 32) | u64(i * 16 + b)
					bl.set(val) or {
						errors.destroy_error(err)
						stdatomic.add_u64(&shared.unexpected_errors, 1)
					}
					burst << bl
				}
			}
			for b := burst.len - 1; b >= 0; b-- {
				got := burst[b].get() or {
					errors.destroy_error(err)
					stdatomic.add_u64(&shared.unexpected_errors, 1)
					u64(0)
				}
				expected := (worker_id << 32) | u64(i * 16 + b)
				if got != expected {
					stdatomic.add_u64(&shared.unexpected_errors, 1)
				}
				if b % 2 == 0 {
					mag.release(mut burst[b]) or {
						errors.destroy_error(err)
						stdatomic.add_u64(&shared.unexpected_errors, 1)
					}
				} else {
					burst[b].close()
				}
			}
			burst.clear()
			stdatomic.add_u64(&shared.ops_completed, 1)
		} else {
			mut l, ok := mag.try_acquire() or {
				errors.destroy_error(err)
				stdatomic.add_u64(&shared.unexpected_errors, 1)
				continue
			}
			if ok {
				val := (worker_id << 32) | u64(i)
				l.set(val) or {
					errors.destroy_error(err)
					stdatomic.add_u64(&shared.unexpected_errors, 1)
				}
				got := l.get() or {
					errors.destroy_error(err)
					stdatomic.add_u64(&shared.unexpected_errors, 1)
					u64(0)
				}
				if got != val {
					stdatomic.add_u64(&shared.unexpected_errors, 1)
				}
				mag.release(mut l) or {
					errors.destroy_error(err)
					stdatomic.add_u64(&shared.unexpected_errors, 1)
				}
				stdatomic.add_u64(&shared.ops_completed, 1)
			}
		}
		if i % 64 == 0 {
			mag.flush()
		}
	}
	unsafe { burst.free() }

	// Phase 2: cross-thread Lease handoff (worker 1 acquires, worker 2 verifies & releases into its own magazine).
	if num_workers >= 2 && worker_id == 1 {
		mut hl := mag.acquire() or {
			errors.destroy_error(err)
			stdatomic.add_u64(&shared.unexpected_errors, 1)
			stdatomic.store_u64(&shared.handoff_ready, 2)
			stdatomic.add_u64(&shared.done_workers, 1)
			return
		}
		hl.set(0xC0FFEE123456789A) or {
			errors.destroy_error(err)
			stdatomic.add_u64(&shared.unexpected_errors, 1)
		}
		shared.handoff_lease = hl
		stdatomic.store_u64(&shared.handoff_ready, 1)
		for stdatomic.load_u64(&shared.handoff_done) == 0 {
		}
		if stdatomic.load_u64(&shared.handoff_done) == 2 {
			mag.release(mut hl) or {
				errors.destroy_error(err)
				hl.close()
			}
		}
	} else if num_workers >= 2 && worker_id == 2 {
		for stdatomic.load_u64(&shared.handoff_ready) == 0 {
		}
		if stdatomic.load_u64(&shared.handoff_ready) == 1 {
			mut hl := shared.handoff_lease
			got := hl.get() or {
				errors.destroy_error(err)
				stdatomic.add_u64(&shared.unexpected_errors, 1)
				u64(0)
			}
			if got != 0xC0FFEE123456789A {
				stdatomic.add_u64(&shared.unexpected_errors, 1)
			}
			mag.release(mut hl) or {
				errors.destroy_error(err)
				stdatomic.add_u64(&shared.unexpected_errors, 1)
			}
		}
		stdatomic.store_u64(&shared.handoff_done, 1)
	}

	stdatomic.add_u64(&shared.done_workers, 1)
}

struct LeasePair {
	lo u64
	hi u64
}

struct SharedLeaseTestCtx {
mut:
	lease        Lease[LeasePair]
	reader_ready u64
	done         u64
	torn_reads   u64
	reads        u64
	errs         u64
}

fn shared_lease_writer(mut ctx SharedLeaseTestCtx, iters int) {
	for stdatomic.load_u64(&ctx.reader_ready) == 0 {
	}
	mut l := ctx.lease
	for i := 1; i <= iters; i++ {
		v := u64(i)
		l.set(LeasePair{
			lo: v
			hi: ~v
		}) or {
			errors.destroy_error(err)
			stdatomic.add_u64(&ctx.errs, 1)
			break
		}
	}
	stdatomic.store_u64(&ctx.done, 1)
}

fn shared_lease_reader(mut ctx SharedLeaseTestCtx) {
	l := ctx.lease
	stdatomic.store_u64(&ctx.reader_ready, 1)
	for {
		got := l.get() or {
			errors.destroy_error(err)
			stdatomic.add_u64(&ctx.errs, 1)
			break
		}
		if got.hi != ~got.lo {
			stdatomic.add_u64(&ctx.torn_reads, 1)
		}
		stdatomic.add_u64(&ctx.reads, 1)
		if stdatomic.load_u64(&ctx.done) != 0 {
			break
		}
	}
}

fn run_shared_lease_tsan(mut p Pool[LeasePair]) ! {
	mut l := p.acquire()!
	l.set(LeasePair{
		lo: 0
		hi: ~u64(0)
	})!
	mut ctx := unsafe { &SharedLeaseTestCtx(voidptr(vcalloc(int(sizeof(SharedLeaseTestCtx))))) }
	if ctx == unsafe { nil } {
		l.close()
		panic('test ctx alloc failed')
	}
	ctx.lease = l
	tw := spawn shared_lease_writer(mut ctx, 50_000)
	tr := spawn shared_lease_reader(mut ctx)
	tw.wait()
	tr.wait()
	assert stdatomic.load_u64(&ctx.errs) == 0
	assert stdatomic.load_u64(&ctx.torn_reads) == 0
	assert stdatomic.load_u64(&ctx.reads) > 0
	l.close()
	unsafe { free(ctx) }
}

fn test_lease_concurrent_get_set_no_torn_reads_tsan() ! {
	mut p := new_pool[LeasePair](PoolConfig{
		capacity:        2
		zero_on_release: true
	})!
	defer {
		p.destroy()
	}
	run_shared_lease_tsan(mut p)!
}

fn count_active_slot_meta[T](p &Pool[T]) int {
	if p.state == unsafe { nil } {
		return 0
	}
	mut active := 0
	for i := 0; i < p.state.slot_meta.len; i++ {
		meta := stdatomic.load_u64(unsafe { &p.state.slot_meta[i] }) & slot_gen_mask
		if (meta & 1) == 1 {
			active++
		}
	}
	return active
}

fn test_magazine_independent_accounting_oracle_both_zero_policies() ! {
	zero_policies := [true, false]!
	for z in zero_policies {
		mut p := new_pool[u64](PoolConfig{
			capacity:        16
			zero_on_release: z
		})!
		mut m1 := new_pool_magazine[u64](p, PoolMagazineConfig{ batch_cap: 6 })!
		mut m2 := new_pool_magazine[u64](p, PoolMagazineConfig{ batch_cap: 6 })!

		mut a1 := m1.acquire()!
		mut a2 := m1.acquire()!
		mut b1 := m2.acquire()!
		a1.set(0x1111)!
		a2.set(0x2222)!
		b1.set(0x3333)!

		// Independent quiescent audit: odd slot_meta count == stats.in_use == 3,
		// m1.cached() + m2.cached() == stats.magazine_retained == 3.
		st := p.stats()
		assert st.in_use == 3
		assert count_active_slot_meta(&p) == 3
		assert st.magazine_retained == m1.cached() + m2.cached()
		assert st.available == p.state.free_top
		assert st.in_use + st.magazine_retained + st.available == 16

		// Cross-magazine release: a1 acquired from m1 released into m2.
		m2.release(mut a1)!
		st2 := p.stats()
		assert st2.in_use == 2
		assert count_active_slot_meta(&p) == 2
		assert st2.magazine_retained == m1.cached() + m2.cached()

		// Re-acquire from m2 observes zero_on_release policy on LIFO slot.
		mut b2 := m2.acquire()!
		got := b2.get()!
		if z {
			assert got == 0
		} else {
			assert got == 0x1111
		}
		m2.release(mut b2)!
		m1.release(mut a2)!
		m2.release(mut b1)!
		assert count_active_slot_meta(&p) == 0
		assert p.in_use() == 0

		m1.destroy()
		m2.destroy()
		assert count_active_slot_meta(&p) == 0
		assert p.magazine_retained() == 0
		assert p.available() == 16
		p.destroy()
	}
}

fn test_magazine_concurrent_workers_tsan_and_exact_stats() ! {
	worker_counts := [1, 2, 4, 8]!
	for num_workers in worker_counts {
		cap_n := num_workers * 16
		mut p := unsafe { &Pool[u64](voidptr(vcalloc(int(sizeof(Pool[u64]))))) }
		if p == unsafe { nil } {
			panic('test pool alloc failed')
		}
		unsafe {
			*p = new_pool[u64](PoolConfig{
				capacity:        cap_n
				zero_on_release: true
			})!
		}
		mut shared := unsafe { &MagazineStressShared(voidptr(vcalloc(int(sizeof(MagazineStressShared))))) }
		if shared == unsafe { nil } {
			p.destroy()
			unsafe { free(p) }
			panic('test shared alloc failed')
		}

		mut threads := []thread{len: num_workers, cap: num_workers}
		for w := 0; w < num_workers; w++ {
			threads[w] = spawn magazine_stress_worker(p, mut shared, u64(w + 1), num_workers, 8,
				250)
		}

		// Concurrently poll stats() while workers run and verify strict bounds & conservation.
		// Each worker holds at most 4 burst leases (plus 1 handoff lease for worker 1).
		max_possible_live := num_workers * 4 + 1
		for {
			st := p.stats()
			assert st.capacity == cap_n
			assert st.in_use >= 0 && st.in_use <= max_possible_live
			assert st.magazine_retained >= 0 && st.magazine_retained <= num_workers * 8
			assert st.available >= 0 && st.available <= cap_n
			assert st.in_use + st.magazine_retained + st.available == st.capacity
			stdatomic.add_u64(&shared.stats_checks, 1)
			if stdatomic.load_u64(&shared.done_workers) >= u64(num_workers) {
				break
			}
		}

		for w := 0; w < num_workers; w++ {
			threads[w].wait()
		}
		unsafe { threads.free() }

		assert stdatomic.load_u64(&shared.stats_checks) > 0
		assert stdatomic.load_u64(&shared.unexpected_errors) == 0
		assert stdatomic.load_u64(&shared.ops_completed) > 0
		assert count_active_slot_meta(p) == 0
		final_st := p.stats()
		assert final_st.in_use == 0
		assert final_st.magazine_retained == 0
		assert final_st.available == cap_n

		p.destroy()
		unsafe {
			free(p)
			free(shared)
		}
	}
}
