module memory

import sync
import sync.stdatomic
import time
import base.errors
import base.resources

struct AlignMixedStruct {
	a u8
	b u32
	c u8
}

struct Align16Struct {
	a u64
	b u64
}

fn expect_err_code(err IError, expected_code int) {
	assert err.code() == expected_code
	errors.destroy_error(err)
}

fn expect_err_code_and_cat(err IError, expected_code int, expected_cat errors.Code) {
	assert err.code() == expected_code
	assert errors.category_of(err) == expected_cat
	errors.destroy_error(err)
}

fn test_alignment_and_overflow_math() ! {
	assert is_power_of_two(0) == false
	assert is_power_of_two(1) == true
	assert is_power_of_two(2) == true
	assert is_power_of_two(3) == false
	assert is_power_of_two(6) == false
	assert is_power_of_two(48) == false
	assert is_power_of_two(u64(1) << 63) == true
	assert is_power_of_two(max_u64) == false

	assert is_aligned_addr(0, 16)!
	assert is_aligned_addr(32, 16)!
	assert !is_aligned_addr(19, 16)!

	if _ := is_aligned_addr(16, 0) {
		assert false
	} else {
		expect_err_code_and_cat(err, err_invalid_alignment, .invalid_input)
	}
	if _ := is_aligned_addr(16, 3) {
		assert false
	} else {
		expect_err_code(err, err_invalid_alignment)
	}

	up := align_up(19, 16)!
	assert up == 32
	pad := padding_for(19, 16)!
	assert pad == 13
	down := align_down(19, 16)!
	assert down == 16

	max_up := align_up(max_u64, 1)!
	assert max_up == max_u64

	if _ := align_up(max_u64, 2) {
		assert false
	} else {
		expect_err_code(err, err_overflow)
	}
	if _ := align_up((u64(1) << 63) + 1, u64(1) << 63) {
		assert false
	} else {
		expect_err_code(err, err_overflow)
	}
	if _ := align_down(10, 48) {
		assert false
	} else {
		expect_err_code(err, err_invalid_alignment)
	}

	sum := checked_add_u64(max_u64 - 5, 5)!
	assert sum == max_u64
	if _ := checked_add_u64(max_u64 - 5, 6) {
		assert false
	} else {
		expect_err_code(err, err_overflow)
	}

	prod0 := checked_mul_u64(0, max_u64)!
	assert prod0 == 0
	if _ := checked_mul_u64(2, (max_u64 / 2) + 1) {
		assert false
	} else {
		expect_err_code(err, err_overflow)
	}

	assert align_of[u8]() == 1
	assert align_of[u16]() == 2
	assert align_of[u32]() == 4
	assert align_of[u64]() == 8
	assert align_of[AlignMixedStruct]() == 4
	assert align_of[Align16Struct]() == 8

	mut empty_bytes := []u8{}
	zeroize_bytes(mut empty_bytes)
	mut data := []u8{len: 8, cap: 8, init: 0xAA}
	zeroize_bytes(mut data)
	for b in data {
		assert b == 0
	}
	unsafe {
		data.free()
	}
}

fn check_buffer_ops(mut buf Buffer[u8], mut cloned Buffer[u8]) ! {
	assert buf.is_valid()
	assert !buf.is_empty()
	assert buf.len() == 64
	assert buf.size_bytes() == 64
	assert buf.allocated_bytes() == 64
	assert buf.alignment() == 1
	for i := 0; i < 64; i++ {
		val := buf.at(i)!
		assert val == 0
	}
	buf.set(5, 42)!
	assert (buf.at(5)!) == 42
	if _ := buf.set(64, 1) {
		assert false
	} else {
		expect_err_code(err, err_out_of_bounds)
	}
	assert (cloned.at(5)!) == 0
	cloned.set(5, 42)!
	buf.zeroize()!
	assert (buf.at(5)!) == 0
	assert (cloned.at(5)!) == 42
}

fn check_aligned_buffer_ops(mut ab AlignedBuffer[u8]) ! {
	addr := ab.address()!
	assert addr % 64 == 0
	assert ab.len() == 100
	assert ab.alignment() == 64
	ab.fill(0x55)!
}

fn test_buffer_and_aligned_buffer() ! {
	// Zero-value Buffer fails closed.
	mut zero_buf := unsafe { &Buffer[u8](voidptr(vcalloc(int(sizeof(Buffer[u8]))))) }
	if zero_buf == unsafe { nil } {
		panic('test buffer allocation failed')
	}
	assert !zero_buf.is_valid()
	assert zero_buf.is_empty()
	assert zero_buf.len() == 0
	assert zero_buf.size_bytes() == 0
	assert zero_buf.allocated_bytes() == 0
	assert zero_buf.alignment() == 0
	if _ := zero_buf.at(0) {
		assert false
	} else {
		expect_err_code(err, err_uninitialized)
	}
	if _ := zero_buf.address() {
		assert false
	} else {
		expect_err_code(err, err_uninitialized)
	}
	if _ := zero_buf.zeroize() {
		assert false
	} else {
		expect_err_code(err, err_uninitialized)
	}
	zero_buf.destroy()
	unsafe { free(zero_buf) }

	if _ := buffer[u64](0) {
		assert false
	} else {
		expect_err_code(err, err_invalid_size)
	}
	if _ := buffer[u64](-3) {
		assert false
	} else {
		expect_err_code(err, err_invalid_size)
	}

	mut buf := unsafe { &Buffer[u8](voidptr(vcalloc(int(sizeof(Buffer[u8]))))) }
	if buf == unsafe { nil } {
		panic('test buffer allocation failed')
	}
	unsafe {
		*buf = buffer[u8](64)!
	}
	mut cloned := unsafe { &Buffer[u8](voidptr(vcalloc(int(sizeof(Buffer[u8]))))) }
	if cloned == unsafe { nil } {
		panic('test buffer allocation failed')
	}
	unsafe {
		*cloned = buf.clone()!
	}
	check_buffer_ops(mut buf, mut cloned)!
	cloned.destroy()
	buf.destroy()
	unsafe {
		free(cloned)
		free(buf)
	}

	// AlignedBuffer validation & into_buffer ownership transfer.
	if _ := aligned[u64](64, 48) {
		assert false
	} else {
		expect_err_code_and_cat(err, err_invalid_alignment, .invalid_input)
	}
	if _ := aligned[u64](64, 4) {
		assert false
	} else {
		expect_err_code(err, err_invalid_alignment)
	}
	if _ := aligned[u8](8, max_alignment * 2) {
		assert false
	} else {
		expect_err_code(err, err_invalid_alignment)
	}

	mut ab := unsafe { &AlignedBuffer[u8](voidptr(vcalloc(int(sizeof(AlignedBuffer[u8]))))) }
	if ab == unsafe { nil } {
		panic('test aligned buffer allocation failed')
	}
	unsafe {
		*ab = aligned[u8](100, 64)!
	}
	check_aligned_buffer_ops(mut ab)!

	mut ab_clone := unsafe { &AlignedBuffer[u8](voidptr(vcalloc(int(sizeof(AlignedBuffer[u8]))))) }
	if ab_clone == unsafe { nil } {
		panic('test aligned buffer allocation failed')
	}
	unsafe {
		*ab_clone = ab.clone()!
	}
	assert (ab_clone.address()!) % 64 == 0
	assert (ab_clone.at(99)!) == 0x55
	ab_clone.destroy()
	unsafe { free(ab_clone) }

	mut moved := unsafe { &Buffer[u8](voidptr(vcalloc(int(sizeof(Buffer[u8]))))) }
	if moved == unsafe { nil } {
		panic('test buffer allocation failed')
	}
	unsafe {
		*moved = ab.into_buffer()!
	}
	assert !ab.is_valid()
	ab.destroy()
	unsafe { free(ab) }
	assert moved.is_valid()
	assert moved.alignment() == 64
	assert (moved.at(0)!) == 0x55
	moved.destroy()
	moved.destroy()
	unsafe { free(moved) }
}

fn test_buffer_with_budget_lifecycle_and_denial_rollback() ! {
	mut budget := resources.new_budget(resources.BudgetOptions{
		limits:            resources.Limits{
			soft: resources.finite_limit(80)
			hard: resources.finite_limit(80)
		}
		max_active_leases: 4
	})!

	mut b1 := buffer_with_budget[u8](64, mut budget)!
	assert budget.used() == 64
	assert budget.active_leases() == 1

	if mut b2 := buffer_with_budget[u8](32, mut budget) {
		b2.destroy()
		assert false
	} else {
		expect_err_code_and_cat(err, resources.err_limit_exceeded, .limit_exceeded)
	}
	assert budget.used() == 64
	assert budget.active_leases() == 1

	b1.destroy()
	assert budget.used() == 0
	assert budget.active_leases() == 0

	mut ab := aligned_with_budget[u8](16, 64, mut budget)!
	assert budget.used() == 16 + 63
	ab.destroy()
	assert budget.used() == 0
	budget.destroy()
}

fn check_split_pair(mut left MutView[u8], mut right MutView[u8]) ! {
	assert left.len() == 8 && left.alignment() == 64
	assert right.len() == 8 && right.alignment() == 8
	left.fill(1)!
	right.fill(2)!
}

fn check_aligned_views(mut ab AlignedBuffer[u8]) ! {
	if _ := ab.view(10, 20) {
		assert false
	} else {
		expect_err_code_and_cat(err, err_out_of_bounds, .invalid_input)
	}
	if _ := ab.view(5, 3) {
		assert false
	} else {
		expect_err_code(err, err_out_of_bounds)
	}
	sub := ab.view(4, 12)!
	assert sub.len() == 8
	assert sub.alignment() == 4

	mut mv := ab.as_mut_view()!
	mut left, right_val := mv.split_at_mut(8)!
	mut right := unsafe { &MutView[u8](voidptr(vcalloc(int(sizeof(MutView[u8]))))) }
	if right == unsafe { nil } {
		panic('test view allocation failed')
	}
	unsafe {
		*right = right_val
	}
	check_split_pair(mut left, mut right)!
	unsafe { free(right) }
	assert (ab.at(7)!) == 1
	assert (ab.at(8)!) == 2
}

fn check_copy_alias_policies(mut b Buffer[u8]) ! {
	samples := [u8(10), 20, 30, 40, 50, 60]!
	for i, s in samples {
		b.set(i, s)!
	}

	src_fwd := b.view(0, 4)!
	mut dst_fwd := b.mut_view(1, 5)!

	if _ := src_fwd.copy_into(mut dst_fwd, .unset) {
		assert false
	} else {
		expect_err_code(err, err_invalid_policy)
	}
	if _ := src_fwd.copy_into(mut dst_fwd, .forbid_overlap) {
		assert false
	} else {
		expect_err_code_and_cat(err, err_overlap_denied, .conflict)
	}
	for i, s in samples {
		assert (b.at(i)!) == s
	}

	copied := src_fwd.copy_into(mut dst_fwd, .allow_overlap)!
	assert copied == 4
	expected_fwd := [u8(10), 10, 20, 30, 40, 60]!
	for i, e in expected_fwd {
		assert (b.at(i)!) == e
	}

	for i, s in samples {
		b.set(i, s)!
	}
	src_rev := b.view(2, 6)!
	mut dst_rev := b.mut_view(1, 5)!
	_ = dst_rev.copy_from(src_rev, .allow_overlap)!
	expected_rev := [u8(10), 30, 40, 50, 60, 60]!
	for i, e in expected_rev {
		assert (b.at(i)!) == e
	}

	empty_sub := b.view(3, 3)!
	empty_copied := empty_sub.copy_into(mut dst_rev, .forbid_overlap)!
	assert empty_copied == 0
}

fn test_views_and_copy_alias_policies() ! {
	// Invalid view fails closed.
	zero_v := View[u8]{}
	assert !zero_v.is_valid()
	if _ := zero_v.at(0) {
		assert false
	} else {
		expect_err_code(err, err_uninitialized)
	}

	// Valid empty view from unsafe_view_from_ptr.
	empty_v := unsafe { unsafe_view_from_ptr[u32](unsafe { nil }, 0, 4)! }
	assert empty_v.is_valid()
	assert empty_v.is_empty()
	assert empty_v.len() == 0
	assert empty_v.alignment() == 4
	if _ := empty_v.clone_buffer() {
		assert false
	} else {
		expect_err_code(err, err_invalid_size)
	}

	mut ab := aligned[u8](16, 64)!
	check_aligned_views(mut ab)!
	ab.destroy()

	mut b := buffer[u8](6)!
	check_copy_alias_policies(mut b)!
	b.destroy()
}

struct CustomAllocHarness {
mut:
	fail_alloc bool
	allocs     int
	frees      int
}

fn custom_harness_alloc_fn(user_data voidptr, size u64) voidptr {
	mut h := unsafe { &CustomAllocHarness(user_data) }
	if h.fail_alloc {
		return unsafe { nil }
	}
	h.allocs++
	ptr := unsafe { malloc(int(size)) }
	if ptr != unsafe { nil } {
		unsafe { vmemset(ptr, 0xCC, int(size)) }
	}
	return ptr
}

fn custom_harness_free_fn(user_data voidptr, ptr voidptr) {
	mut h := unsafe { &CustomAllocHarness(user_data) }
	h.frees++
	unsafe { free(ptr) }
}

fn check_allocator_ceiling_and_owner(mut a Allocator, mut other Allocator) ! {
	mut b1 := a.alloc(64, 1)!
	assert a.live_bytes() == 64
	assert a.live_allocations() == 1

	if mut b2 := a.alloc(80, 1) {
		b2.close()
		assert false
	} else {
		expect_err_code_and_cat(err, err_limit_exceeded, .limit_exceeded)
	}
	assert a.live_bytes() == 64
	assert a.live_allocations() == 1

	if _ := other.release(mut b1) {
		assert false
	} else {
		expect_err_code_and_cat(err, err_owner_mismatch, .conflict)
	}
	assert b1.is_valid()
	assert a.live_allocations() == 1
	assert other.live_allocations() == 0

	a.destroy()
	assert a.is_closed()
	assert b1.is_valid()
	b1.close()
	assert !b1.is_valid()
	b1.close()
}

fn check_budgeted_allocator(mut parent resources.Budget, mut ba Allocator) ! {
	mut ba_blk := ba.alloc(32, 16)!
	assert parent.used() == 32 + 15
	parent.destroy()
	ba.destroy()
	ba_blk.close()
}

fn test_allocator_ceiling_cross_owner_late_close_budget_and_custom() ! {
	mut a := unsafe { &Allocator(voidptr(vcalloc(int(sizeof(Allocator))))) }
	if a == unsafe { nil } {
		panic('test allocator allocation failed')
	}
	unsafe {
		*a = new_heap_allocator(AllocatorConfig{
			max_bytes:       128
			max_alignment:   64
			max_allocations: 4
		})!
	}
	mut other := unsafe { &Allocator(voidptr(vcalloc(int(sizeof(Allocator))))) }
	if other == unsafe { nil } {
		panic('test allocator allocation failed')
	}
	unsafe {
		*other = new_heap_allocator(AllocatorConfig{
			max_bytes:       256
			max_alignment:   64
			max_allocations: 4
		})!
	}
	check_allocator_ceiling_and_owner(mut a, mut other)!
	other.destroy()
	unsafe {
		free(other)
		free(a)
	}

	// Budgeted allocator survives parent budget destroy().
	mut parent := unsafe { &resources.Budget(voidptr(vcalloc(int(sizeof(resources.Budget))))) }
	if parent == unsafe { nil } {
		panic('test budget allocation failed')
	}
	unsafe {
		*parent = resources.new_budget(resources.BudgetOptions{
			limits:            resources.Limits{
				soft: resources.finite_limit(256)
				hard: resources.finite_limit(256)
			}
			max_active_leases: 4
		})!
	}
	mut ba := unsafe { &Allocator(voidptr(vcalloc(int(sizeof(Allocator))))) }
	if ba == unsafe { nil } {
		panic('test allocator allocation failed')
	}
	unsafe {
		*ba = new_budgeted_allocator(AllocatorConfig{
			max_bytes:       128
			max_alignment:   64
			max_allocations: 2
		}, mut parent)!
	}
	check_budgeted_allocator(mut parent, mut ba)!
	unsafe {
		free(ba)
		free(parent)
	}

	// Custom allocator fault-injection & zero-initialization.
	mut harness := unsafe { &CustomAllocHarness(voidptr(vcalloc(int(sizeof(CustomAllocHarness))))) }
	if harness == unsafe { nil } {
		panic('test harness allocation failed')
	}
	mut ca := unsafe { &Allocator(voidptr(vcalloc(int(sizeof(Allocator))))) }
	if ca == unsafe { nil } {
		panic('test allocator allocation failed')
	}
	unsafe {
		*ca = new_custom_allocator(AllocatorConfig{
			max_bytes:       256
			max_alignment:   64
			max_allocations: 4
		}, AllocatorVTable{
			alloc_fn:  custom_harness_alloc_fn
			free_fn:   custom_harness_free_fn
			user_data: voidptr(harness)
		})!
	}

	mut c1 := unsafe { &Allocation(voidptr(vcalloc(int(sizeof(Allocation))))) }
	if c1 == unsafe { nil } {
		panic('test allocation handle allocation failed')
	}
	unsafe {
		*c1 = ca.alloc(32, 32)!
	}
	assert harness.allocs == 1
	assert (c1.address()!) % 32 == 0
	cv := c1.as_byte_view()!
	for i := 0; i < cv.len(); i++ {
		assert (cv.at(i)!) == 0
	}

	harness.fail_alloc = true
	if mut c_fail := ca.alloc(16, 1) {
		c_fail.close()
		assert false
	} else {
		expect_err_code(err, err_allocation_failed)
	}
	assert ca.live_allocations() == 1
	assert ca.live_bytes() == 32

	c1.close()
	unsafe { free(c1) }
	assert harness.frees == 1
	assert ca.live_allocations() == 0
	ca.destroy()
	unsafe {
		free(ca)
		free(harness)
	}
}

struct WorkerResult {
mut:
	successes         int
	unexpected_errors int
}

fn alloc_worker(a_in &Allocator, mut wg sync.WaitGroup, tid int, res_in &WorkerResult) {
	defer {
		wg.done()
	}
	mut a := unsafe { a_in }
	mut res := unsafe { res_in }
	mut blk := unsafe { &Allocation(voidptr(vcalloc(int(sizeof(Allocation))))) }
	if blk == unsafe { nil } {
		panic('test allocation handle allocation failed')
	}
	mut mv := unsafe { &MutView[u8](voidptr(vcalloc(int(sizeof(MutView[u8]))))) }
	if mv == unsafe { nil } {
		panic('test view allocation failed')
	}
	defer {
		unsafe {
			free(mv)
			free(blk)
		}
	}
	for i := 0; i < 40; i++ {
		unsafe {
			*blk = a.alloc(32, 16) or {
				if err.code() != err_limit_exceeded {
					res.unexpected_errors++
				}
				err.free()
				continue
			}
		}
		unsafe {
			*mv = blk.as_mut_byte_view() or {
				res.unexpected_errors++
				err.free()
				blk.close()
				continue
			}
		}
		pat := u8((tid * 41 + i) & 0xff)
		mut ok := true
		for j := 0; j < 32; j++ {
			mv.set(j, pat) or {
				res.unexpected_errors++
				unsafe { err.free() }
				ok = false
				break
			}
		}
		if ok {
			for j := 0; j < 32; j++ {
				got := mv.at(j) or {
					res.unexpected_errors++
					unsafe { err.free() }
					ok = false
					break
				}
				if got != pat {
					res.unexpected_errors++
					ok = false
					break
				}
			}
		}
		if ok {
			res.successes++
		}
		blk.close()
	}
}

fn test_allocator_concurrent_conservation() ! {
	mut a := unsafe { &Allocator(voidptr(vcalloc(int(sizeof(Allocator))))) }
	if a == unsafe { nil } {
		panic('test allocator allocation failed')
	}
	unsafe {
		*a = new_heap_allocator(AllocatorConfig{
			max_bytes:       4096
			max_alignment:   64
			max_allocations: 32
		})!
	}
	mut wg := sync.new_waitgroup()
	wg.add(4)
	mut results := []WorkerResult{len: 4, cap: 4}
	mut threads := []thread{cap: 4}
	for t := 0; t < 4; t++ {
		threads << spawn alloc_worker(a, mut wg, t, unsafe { &results[t] })
	}
	wg.wait()
	for th in threads {
		th.wait()
	}
	mut total_successes := 0
	mut total_unexpected := 0
	for r in results {
		total_successes += r.successes
		total_unexpected += r.unexpected_errors
	}
	unsafe {
		results.free()
		threads.free()
		free(wg)
	}
	assert total_successes > 0
	assert total_unexpected == 0
	st := a.stats()
	assert st.allocator_id > 0
	assert st.epoch == 1
	assert !st.counters_overflowed
	assert st.live_bytes == 0
	assert st.reserved_bytes == 0
	assert st.live_allocations == 0
	assert st.total_allocations == u64(total_successes)
	assert st.total_frees == u64(total_successes)
	assert st.total_payload_bytes_allocated == u64(total_successes) * 32
	assert st.total_payload_bytes_freed == u64(total_successes) * 32
	assert st.total_backing_bytes_allocated == u64(total_successes) * 47
	assert st.total_backing_bytes_freed == u64(total_successes) * 47
	assert st.peak_live_bytes >= 32
	assert st.peak_live_bytes <= st.max_bytes
	a.destroy()
	unsafe { free(a) }
}

struct PauseFreeHarness {
mut:
	in_free      u64
	release_free u64
	allocs       u64
	frees        u64
}

fn pause_alloc_cb(user_data voidptr, bytes u64) voidptr {
	mut h := unsafe { &PauseFreeHarness(user_data) }
	stdatomic.add_u64(&h.allocs, 1)
	return voidptr(unsafe { vcalloc(int(bytes)) })
}

fn pause_free_cb(user_data voidptr, ptr voidptr) {
	mut h := unsafe { &PauseFreeHarness(user_data) }
	stdatomic.store_u64(&h.in_free, 1)
	for stdatomic.load_u64(&h.release_free) == 0 {
		time.sleep(1 * time.millisecond)
	}
	stdatomic.add_u64(&h.frees, 1)
	unsafe { free(ptr) }
}

fn close_alloc_worker(blk_in &Allocation, mut wg sync.WaitGroup) {
	defer {
		wg.done()
	}
	mut blk := unsafe { blk_in }
	blk.close()
}

fn test_allocator_reserved_bytes_during_inflight_free() ! {
	mut h := unsafe { &PauseFreeHarness(voidptr(vcalloc(int(sizeof(PauseFreeHarness))))) }
	if h == unsafe { nil } {
		panic('test harness allocation failed')
	}
	mut ca := unsafe { &Allocator(voidptr(vcalloc(int(sizeof(Allocator))))) }
	if ca == unsafe { nil } {
		panic('test allocator allocation failed')
	}
	unsafe {
		*ca = new_custom_allocator(AllocatorConfig{
			max_bytes:       64
			max_alignment:   16
			max_allocations: 2
		}, AllocatorVTable{
			alloc_fn:  pause_alloc_cb
			free_fn:   pause_free_cb
			user_data: voidptr(h)
		})!
	}

	mut blk := unsafe { &Allocation(voidptr(vcalloc(int(sizeof(Allocation))))) }
	if blk == unsafe { nil } {
		panic('test allocation handle allocation failed')
	}
	unsafe {
		*blk = ca.alloc(48, 16)!
	}
	assert ca.reserved_bytes() == 63
	assert ca.live_bytes() == 48
	assert ca.live_allocations() == 1

	mut wg := sync.new_waitgroup()
	wg.add(1)
	th := spawn close_alloc_worker(blk, mut wg)

	for stdatomic.load_u64(&h.in_free) == 0 {
		time.sleep(1 * time.millisecond)
	}

	// While free_fn is in flight, live counts have dropped, frees are recorded, and reserved_bytes remains charged.
	st := ca.stats()
	assert st.live_bytes == 0
	assert st.live_allocations == 0
	assert st.reserved_bytes == 63
	assert st.total_allocations == 1
	assert st.total_frees == 1
	assert st.total_payload_bytes_allocated == 48
	assert st.total_payload_bytes_freed == 48
	assert st.total_backing_bytes_allocated == 63
	assert st.total_backing_bytes_freed == 63
	assert st.peak_live_bytes == 48
	assert !st.counters_overflowed
	assert st.total_allocations - st.total_frees == st.live_allocations
	assert st.total_payload_bytes_allocated - st.total_payload_bytes_freed == st.live_bytes

	if _ := ca.alloc(32, 16) {
		assert false
	} else {
		expect_err_code(err, err_limit_exceeded)
	}
	assert ca.reserved_bytes() == 63

	stdatomic.store_u64(&h.release_free, 1)
	wg.wait()
	th.wait()

	assert ca.reserved_bytes() == 0
	mut blk2 := ca.alloc(32, 16)!
	blk2.close()
	ca.destroy()
	unsafe {
		free(blk)
		free(wg)
		free(ca)
		free(h)
	}
}

fn close_slice_worker(allocs_in &Allocation, start int, count int, mut wg sync.WaitGroup) {
	defer {
		wg.done()
	}
	for i := start; i < start + count; i++ {
		mut blk := unsafe { &Allocation(&u8(allocs_in) + u64(i) * u64(sizeof(Allocation))) }
		blk.close()
	}
}

fn test_allocator_destroy_races_with_active_release() ! {
	mut a := unsafe { &Allocator(voidptr(vcalloc(int(sizeof(Allocator))))) }
	if a == unsafe { nil } {
		panic('test allocator allocation failed')
	}
	defer {
		a.destroy()
		unsafe { free(a) }
	}
	unsafe {
		*a = new_heap_allocator(AllocatorConfig{
			max_bytes:       4096
			max_alignment:   16
			max_allocations: 16
		})!
	}
	mut allocs := []Allocation{cap: 8}
	defer {
		for i := 0; i < allocs.len; i++ {
			allocs[i].close()
		}
		unsafe { allocs.free() }
	}
	for _ in 0 .. 8 {
		allocs << a.alloc(64, 16)!
	}

	mut wg := sync.new_waitgroup()
	wg.add(2)
	th1 := spawn close_slice_worker(unsafe { &allocs[0] }, 0, 4, mut wg)
	th2 := spawn close_slice_worker(unsafe { &allocs[0] }, 4, 4, mut wg)

	// Destroy allocator concurrently while active allocations are closing.
	a.destroy()

	wg.wait()
	th1.wait()
	th2.wait()
	unsafe {
		free(wg)
	}
}

fn test_allocator_metadata_overflow_preflight() ! {
	bad_counts := [max_int, max_int / 2]!
	for bad_count in bad_counts {
		bad_cfg := AllocatorConfig{
			max_bytes:       4096
			max_alignment:   16
			max_allocations: bad_count
		}
		if _ := bad_cfg.validate() {
			assert false
		} else {
			expect_err_code_and_cat(err, err_overflow, .invalid_input)
		}
		if _ := new_heap_allocator(bad_cfg) {
			assert false
		} else {
			expect_err_code_and_cat(err, err_overflow, .invalid_input)
		}
	}
}

fn assert_stats_conservation(st AllocatorStats) {
	assert st.peak_live_bytes >= st.live_bytes
	if !st.counters_overflowed {
		assert st.total_allocations >= st.total_frees
		assert st.total_allocations - st.total_frees == st.live_allocations
		assert st.total_payload_bytes_allocated >= st.total_payload_bytes_freed
		assert st.total_payload_bytes_allocated - st.total_payload_bytes_freed == st.live_bytes
		assert st.total_backing_bytes_allocated >= st.total_backing_bytes_freed
	}
}

fn check_overflow_block_rw(mut blk Allocation) ! {
	mut mv := blk.as_mut_byte_view()!
	mv.set(0, 0xAB)!
	mv.set(31, 0xCD)!
	assert (mv.at(0)!) == 0xAB
	assert (mv.at(31)!) == 0xCD
}

fn test_allocator_stats_identity_epoch_peak_and_lifecycle() ! {
	// Zero-value Allocator reports fail-closed zero identity/epoch.
	zero_a := Allocator{}
	zst := zero_a.stats()
	assert zst.allocator_id == 0
	assert zst.epoch == 0
	assert zst.closed
	assert zst.total_allocations == 0
	assert zst.total_frees == 0
	assert zst.peak_live_bytes == 0
	assert !zst.counters_overflowed

	mut parent := resources.new_budget(resources.BudgetOptions{
		limits:            resources.Limits{
			soft: resources.finite_limit(512)
			hard: resources.finite_limit(512)
		}
		max_active_leases: 8
	})!
	defer {
		parent.destroy()
	}

	mut harness := unsafe { &CustomAllocHarness(voidptr(vcalloc(int(sizeof(CustomAllocHarness))))) }
	if harness == unsafe { nil } {
		panic('test harness allocation failed')
	}
	defer {
		unsafe { free(harness) }
	}

	cfg := AllocatorConfig{
		max_bytes:       512
		max_alignment:   64
		max_allocations: 4
	}
	mut a1 := new_heap_allocator(cfg)!
	mut a2 := new_budgeted_allocator(cfg, mut parent)!
	mut a3 := new_custom_allocator(cfg, AllocatorVTable{
		alloc_fn:  custom_harness_alloc_fn
		free_fn:   custom_harness_free_fn
		user_data: voidptr(harness)
	})!
	defer {
		a1.destroy()
		a2.destroy()
		a3.destroy()
	}

	s1 := a1.stats()
	s2 := a2.stats()
	s3 := a3.stats()
	assert s1.allocator_id > 0 && s2.allocator_id > 0 && s3.allocator_id > 0
	assert s1.allocator_id != s2.allocator_id
	assert s2.allocator_id != s3.allocator_id
	assert s1.allocator_id != s3.allocator_id
	assert s1.epoch == 1 && s2.epoch == 1 && s3.epoch == 1
	assert !s1.closed && !s1.counters_overflowed
	assert s1.total_allocations == 0 && s1.total_frees == 0 && s1.peak_live_bytes == 0

	mut b1 := a1.alloc(32, 16)! // backing = 47
	mut b2 := a1.alloc(64, 32)! // backing = 95
	st_live := a1.stats()
	assert st_live.allocator_id == s1.allocator_id
	assert st_live.epoch == 1
	assert st_live.live_bytes == 96
	assert st_live.reserved_bytes == 142
	assert st_live.live_allocations == 2
	assert st_live.total_allocations == 2
	assert st_live.total_frees == 0
	assert st_live.total_payload_bytes_allocated == 96
	assert st_live.total_payload_bytes_freed == 0
	assert st_live.total_backing_bytes_allocated == 142
	assert st_live.total_backing_bytes_freed == 0
	assert st_live.peak_live_bytes == 96
	assert !st_live.counters_overflowed
	assert_stats_conservation(st_live)

	a1.release(mut b1)!
	// Idempotent double-release must not alter cumulative free counters.
	b1.close()
	a1.release(mut b1)!

	st_after_free := a1.stats()
	assert st_after_free.live_bytes == 64
	assert st_after_free.reserved_bytes == 95
	assert st_after_free.live_allocations == 1
	assert st_after_free.total_allocations == 2
	assert st_after_free.total_frees == 1
	assert st_after_free.total_payload_bytes_allocated == 96
	assert st_after_free.total_payload_bytes_freed == 32
	assert st_after_free.total_backing_bytes_allocated == 142
	assert st_after_free.total_backing_bytes_freed == 47
	assert st_after_free.peak_live_bytes == 96
	assert_stats_conservation(st_after_free)

	mut b3 := a1.alloc(100, 1)! // backing = 100, live = 164 -> new peak
	st_peak := a1.stats()
	assert st_peak.live_bytes == 164
	assert st_peak.peak_live_bytes == 164
	assert st_peak.total_allocations == 3
	assert st_peak.total_frees == 1
	assert st_peak.total_payload_bytes_allocated == 196
	assert st_peak.total_backing_bytes_allocated == 242
	assert_stats_conservation(st_peak)

	// Closing keeps state observable and late frees still account cleanly.
	a1.close()
	st_closed := a1.stats()
	assert st_closed.closed
	assert st_closed.allocator_id == s1.allocator_id
	assert st_closed.epoch == 1
	assert st_closed.live_allocations == 2

	b2.close()
	b3.close()
	st_drained := a1.stats()
	assert st_drained.closed
	assert st_drained.live_bytes == 0
	assert st_drained.reserved_bytes == 0
	assert st_drained.live_allocations == 0
	assert st_drained.total_allocations == 3
	assert st_drained.total_frees == 3
	assert st_drained.total_payload_bytes_allocated == 196
	assert st_drained.total_payload_bytes_freed == 196
	assert st_drained.total_backing_bytes_allocated == 242
	assert st_drained.total_backing_bytes_freed == 242
	assert st_drained.peak_live_bytes == 164
	assert_stats_conservation(st_drained)

	a1.destroy()
	st_destroyed := a1.stats()
	assert st_destroyed.closed
	assert st_destroyed.allocator_id == 0
	assert st_destroyed.epoch == 0
}

fn test_allocator_stats_failures_and_rollbacks_do_not_increment() ! {
	mut harness := unsafe { &CustomAllocHarness(voidptr(vcalloc(int(sizeof(CustomAllocHarness))))) }
	if harness == unsafe { nil } {
		panic('test harness allocation failed')
	}
	defer {
		unsafe { free(harness) }
	}

	mut ca := new_custom_allocator(AllocatorConfig{
		max_bytes:       128
		max_alignment:   32
		max_allocations: 2
	}, AllocatorVTable{
		alloc_fn:  custom_harness_alloc_fn
		free_fn:   custom_harness_free_fn
		user_data: voidptr(harness)
	})!
	mut other := new_heap_allocator(AllocatorConfig{
		max_bytes:       128
		max_alignment:   32
		max_allocations: 2
	})!
	defer {
		ca.destroy()
		other.destroy()
	}

	mut b1 := ca.alloc(40, 16)! // backing = 55
	defer {
		b1.close()
	}
	before := ca.stats()
	other_before := other.stats()

	// Pre-lock validation failures.
	if mut x := ca.alloc(0, 1) {
		x.close()
		assert false
	} else {
		expect_err_code(err, err_invalid_size)
	}
	if mut x := ca.alloc(8, 3) {
		x.close()
		assert false
	} else {
		expect_err_code(err, err_invalid_alignment)
	}
	if mut x := ca.alloc(8, 64) {
		x.close()
		assert false
	} else {
		expect_err_code(err, err_invalid_alignment)
	}
	if mut x := ca.alloc(max_u64, 2) {
		x.close()
		assert false
	} else {
		expect_err_code(err, err_overflow)
	}

	// Ceiling max_bytes rejection.
	if mut x := ca.alloc(80, 1) {
		x.close()
		assert false
	} else {
		expect_err_code(err, err_limit_exceeded)
	}

	// Custom backing failure -> pending slot rollback must NOT touch cumulative counters or peak.
	harness.fail_alloc = true
	if mut x := ca.alloc(16, 1) {
		x.close()
		assert false
	} else {
		expect_err_code(err, err_allocation_failed)
	}
	harness.fail_alloc = false

	// Cross-owner release rejection must NOT increment total_frees on either allocator.
	if _ := other.release(mut b1) {
		assert false
	} else {
		expect_err_code(err, err_owner_mismatch)
	}

	after := ca.stats()
	other_after := other.stats()
	assert after == before
	assert other_after == other_before

	// Fill remaining slot and trigger max_allocations rejection.
	mut b2 := ca.alloc(16, 1)!
	defer {
		b2.close()
	}
	before_slots_full := ca.stats()
	if mut x := ca.alloc(1, 1) {
		x.close()
		assert false
	} else {
		expect_err_code(err, err_limit_exceeded)
	}
	assert ca.stats() == before_slots_full

	// Closed allocator rejection.
	ca.close()
	before_closed_err := ca.stats()
	if mut x := ca.alloc(1, 1) {
		x.close()
		assert false
	} else {
		expect_err_code(err, err_closed)
	}
	assert ca.stats() == before_closed_err

	// Budget child denial -> pending slot rollback must NOT touch cumulative counters or peak.
	mut tight_parent := resources.new_budget(resources.BudgetOptions{
		limits:            resources.Limits{
			soft: resources.finite_limit(32)
			hard: resources.finite_limit(32)
		}
		max_active_leases: 2
	})!
	defer {
		tight_parent.destroy()
	}
	mut ba := new_budgeted_allocator(AllocatorConfig{
		max_bytes:       128
		max_alignment:   16
		max_allocations: 2
	}, mut tight_parent)!
	defer {
		ba.destroy()
	}
	ba_before := ba.stats()
	if mut x := ba.alloc(64, 1) {
		x.close()
		assert false
	} else {
		expect_err_code_and_cat(err, resources.err_limit_exceeded, .limit_exceeded)
	}
	assert ba.stats() == ba_before
}

fn test_allocator_stats_cumulative_overflow_saturates_without_failing() ! {
	mut a := new_heap_allocator(AllocatorConfig{
		max_bytes:       256
		max_alignment:   32
		max_allocations: 4
	})!
	defer {
		a.destroy()
	}

	// Exact max_u64 boundary without overflow must NOT latch counters_overflowed.
	a.state.mtx.lock()
	a.state.total_allocations = max_u64 - 1
	a.state.total_payload_bytes_allocated = max_u64 - 32
	a.state.total_backing_bytes_allocated = max_u64 - 47
	a.state.total_frees = max_u64 - 1
	a.state.total_payload_bytes_freed = max_u64 - 32
	a.state.total_backing_bytes_freed = max_u64 - 47
	a.state.mtx.unlock()

	mut exact_blk := a.alloc(32, 16)!
	st_exact := a.stats()
	assert !st_exact.counters_overflowed
	assert st_exact.total_allocations == max_u64
	assert st_exact.total_payload_bytes_allocated == max_u64
	assert st_exact.total_backing_bytes_allocated == max_u64
	assert st_exact.live_bytes == 32
	assert st_exact.live_allocations == 1
	assert st_exact.peak_live_bytes == 32

	exact_blk.close()
	st_exact_freed := a.stats()
	assert !st_exact_freed.counters_overflowed
	assert st_exact_freed.total_frees == max_u64
	assert st_exact_freed.total_payload_bytes_freed == max_u64
	assert st_exact_freed.total_backing_bytes_freed == max_u64
	assert st_exact_freed.live_bytes == 0
	assert st_exact_freed.live_allocations == 0

	// Next valid alloc/free overflows cumulative counters: MUST succeed and saturate at max_u64.
	mut sat_blk := a.alloc(32, 16)!
	assert (sat_blk.address()!) % 16 == 0
	check_overflow_block_rw(mut sat_blk)!

	st_sat := a.stats()
	assert st_sat.counters_overflowed
	assert st_sat.total_allocations == max_u64
	assert st_sat.total_payload_bytes_allocated == max_u64
	assert st_sat.total_backing_bytes_allocated == max_u64
	assert st_sat.live_bytes == 32
	assert st_sat.live_allocations == 1
	assert st_sat.peak_live_bytes == 32

	// Live peak still tracks accurately even after cumulative counters overflowed.
	mut sat_blk2 := a.alloc(48, 1)!
	st_sat2 := a.stats()
	assert st_sat2.counters_overflowed
	assert st_sat2.live_bytes == 80
	assert st_sat2.live_allocations == 2
	assert st_sat2.peak_live_bytes == 80

	sat_blk.close()
	sat_blk2.close()
	st_final := a.stats()
	assert st_final.counters_overflowed
	assert st_final.total_frees == max_u64
	assert st_final.total_payload_bytes_freed == max_u64
	assert st_final.total_backing_bytes_freed == max_u64
	assert st_final.live_bytes == 0
	assert st_final.reserved_bytes == 0
	assert st_final.live_allocations == 0
	assert st_final.peak_live_bytes == 80
}

struct StatsObserverResult {
mut:
	snapshots  u64
	violations u64
}

fn stats_observer_worker(a_in &Allocator, expected_id u64, ready_observers &u64, done_flag &u64, mut wg sync.WaitGroup, res_in &StatsObserverResult) {
	defer {
		wg.done()
	}
	mut res := unsafe { res_in }
	mut prev_peak := u64(0)
	mut prev_allocs := u64(0)
	mut prev_frees := u64(0)
	stdatomic.add_u64(ready_observers, 1)
	for {
		st := a_in.stats()
		res.snapshots++
		if st.allocator_id != expected_id || st.epoch != 1 || st.counters_overflowed {
			res.violations++
		}
		if st.total_allocations < st.total_frees
			|| st.total_allocations - st.total_frees != st.live_allocations {
			res.violations++
		}
		if st.total_payload_bytes_allocated < st.total_payload_bytes_freed
			|| st.total_payload_bytes_allocated - st.total_payload_bytes_freed != st.live_bytes {
			res.violations++
		}
		if st.total_backing_bytes_allocated < st.total_backing_bytes_freed {
			res.violations++
		}
		if st.peak_live_bytes < st.live_bytes || st.peak_live_bytes < prev_peak {
			res.violations++
		}
		if st.total_allocations < prev_allocs || st.total_frees < prev_frees {
			res.violations++
		}
		prev_peak = st.peak_live_bytes
		prev_allocs = st.total_allocations
		prev_frees = st.total_frees
		if stdatomic.load_u64(done_flag) != 0 {
			break
		}
	}
}

fn test_allocator_concurrent_stats_invariants() ! {
	mut a := unsafe { &Allocator(voidptr(vcalloc(int(sizeof(Allocator))))) }
	if a == unsafe { nil } {
		panic('test allocator allocation failed')
	}
	unsafe {
		*a = new_heap_allocator(AllocatorConfig{
			max_bytes:       256
			max_alignment:   32
			max_allocations: 4
		})!
	}
	expected_id := a.stats().allocator_id
	assert expected_id > 0

	mut ready_observers := unsafe { &u64(voidptr(vcalloc(int(sizeof(u64))))) }
	if ready_observers == unsafe { nil } {
		a.destroy()
		unsafe { free(a) }
		panic('test ready_observers allocation failed')
	}
	mut done_flag := unsafe { &u64(voidptr(vcalloc(int(sizeof(u64))))) }
	if done_flag == unsafe { nil } {
		a.destroy()
		unsafe {
			free(ready_observers)
			free(a)
		}
		panic('test flag allocation failed')
	}

	mut worker_wg := sync.new_waitgroup()
	mut observer_wg := sync.new_waitgroup()
	worker_wg.add(4)
	observer_wg.add(2)

	mut w_results := []WorkerResult{len: 4, cap: 4}
	mut o_results := []StatsObserverResult{len: 2, cap: 2}
	mut w_threads := []thread{cap: 4}
	mut o_threads := []thread{cap: 2}

	for o := 0; o < 2; o++ {
		o_threads << spawn stats_observer_worker(a, expected_id, ready_observers, done_flag, mut
			observer_wg, unsafe { &o_results[o] })
	}
	for stdatomic.load_u64(ready_observers) < 2 {
	}
	for t := 0; t < 4; t++ {
		w_threads << spawn alloc_worker(a, mut worker_wg, t, unsafe { &w_results[t] })
	}

	worker_wg.wait()
	for th in w_threads {
		th.wait()
	}
	stdatomic.store_u64(done_flag, 1)
	observer_wg.wait()
	for th in o_threads {
		th.wait()
	}

	mut total_successes := 0
	mut total_unexpected := 0
	for r in w_results {
		total_successes += r.successes
		total_unexpected += r.unexpected_errors
	}
	mut total_snapshots := u64(0)
	mut total_violations := u64(0)
	for r in o_results {
		total_snapshots += r.snapshots
		total_violations += r.violations
	}
	unsafe {
		w_results.free()
		o_results.free()
		w_threads.free()
		o_threads.free()
		free(worker_wg)
		free(observer_wg)
		free(ready_observers)
		free(done_flag)
	}

	assert total_successes > 0
	assert total_unexpected == 0
	assert total_snapshots > 0
	assert total_violations == 0

	final_st := a.stats()
	assert final_st.allocator_id == expected_id
	assert final_st.epoch == 1
	assert !final_st.counters_overflowed
	assert final_st.live_bytes == 0
	assert final_st.reserved_bytes == 0
	assert final_st.live_allocations == 0
	assert final_st.total_allocations == u64(total_successes)
	assert final_st.total_frees == u64(total_successes)
	assert final_st.total_payload_bytes_allocated == u64(total_successes) * 32
	assert final_st.total_payload_bytes_freed == u64(total_successes) * 32
	assert final_st.total_backing_bytes_allocated == u64(total_successes) * 47
	assert final_st.total_backing_bytes_freed == u64(total_successes) * 47
	assert final_st.peak_live_bytes >= 32
	assert final_st.peak_live_bytes <= final_st.max_bytes
	a.destroy()
	unsafe { free(a) }
}

fn check_aligned_buffer_zeroize_u8(mut buf AlignedBuffer[u8], n int) ! {
	for i := 0; i < n; i++ {
		buf.set(i, u8((i * 37 + 11) & 0xff) | 1)!
	}
	buf.zeroize()!
	for i := 0; i < n; i++ {
		assert (buf.at(i)!) == 0
	}
}

fn check_buffer_zeroize_u64(mut buf Buffer[u64], n int) ! {
	for i := 0; i < n; i++ {
		buf.set(i, u64(0xCAFEBABE00000001) + u64(i))!
	}
	buf.zeroize()!
	for i := 0; i < n; i++ {
		assert (buf.at(i)!) == 0
	}
}

fn check_aligned_buffer_zeroize_u64(mut buf AlignedBuffer[u64], n int) ! {
	for i := 0; i < n; i++ {
		buf.set(i, u64(0xDEADBEEF12345678) ^ u64(i))!
	}
	buf.zeroize()!
	for i := 0; i < n; i++ {
		assert (buf.at(i)!) == 0
	}
}

fn check_unaligned_raw_zeroize(mut backing AlignedBuffer[u8], total int) ! {
	offsets := [1, 3, 7, 15, 16, 33]!
	lengths := [0, 1, 2, 7, 13, 32]!
	base := backing.address()!
	for off in offsets {
		for span in lengths {
			if off + span >= total {
				continue
			}
			for i := 0; i < total; i++ {
				backing.set(i, if i < off { u8(0xA5) } else { u8(0x5A) })!
			}
			ptr := unsafe { &u8(voidptr(base + u64(off))) }
			zeroize_raw_bytes(ptr, u64(span))
			for i := 0; i < total; i++ {
				got := backing.at(i)!
				if i >= off && i < off + span {
					assert got == 0
				} else if i < off {
					assert got == 0xA5
				} else {
					assert got == 0x5A
				}
			}
		}
	}
}

fn test_zeroize_raw_and_bytes_edge_cases() ! {
	assert sizeof(VolatileByte) == 1
	assert align_of[VolatileByte]() == 1

	// Nil pointer and zero length are safe no-ops.
	zeroize_raw_bytes(unsafe { nil }, 0)
	zeroize_raw_bytes(unsafe { nil }, 32)
	mut empty := []u8{}
	zeroize_bytes(mut empty)

	// Various lengths: 1, odd, word-aligned, cacheline-sized, multi-cacheline.
	sizes := [1, 3, 7, 8, 15, 17, 63, 64, 129]!
	for sz in sizes {
		mut data := []u8{len: sz, cap: sz, init: 0xCC}
		zeroize_bytes(mut data)
		for b in data {
			assert b == 0
		}
		unsafe { data.free() }
	}

	// Unaligned sub-ranges inside an aligned buffer preserve surrounding sentinels.
	mut backing := aligned[u8](96, 64)!
	defer {
		backing.destroy()
	}
	check_unaligned_raw_zeroize(mut backing, 96)!

	// Buffer[T].zeroize() and AlignedBuffer[T].zeroize() scrub full payload.
	mut b_u64 := buffer[u64](11)!
	defer {
		b_u64.destroy()
	}
	check_buffer_zeroize_u64(mut b_u64, 11)!

	mut ab_u8 := aligned[u8](73, 64)!
	defer {
		ab_u8.destroy()
	}
	check_aligned_buffer_zeroize_u8(mut ab_u8, 73)!

	mut ab_u64 := aligned[u64](9, 64)!
	defer {
		ab_u64.destroy()
	}
	check_aligned_buffer_zeroize_u64(mut ab_u64, 9)!
}
