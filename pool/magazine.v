module pool

import sync.stdatomic
import base.errors

// PoolMagazineConfig explicitly configures a caller-owned per-worker PoolMagazine[T]
// (zero hidden global/TLS state).
pub struct PoolMagazineConfig {
pub:
	batch_cap int
}

// validate verifies batch_cap > 0 and fits within metadata bounds.
pub fn (c PoolMagazineConfig) validate() ! {
	if c.batch_cap <= 0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'magazine batch_cap must be positive')
	}
	if !check_pool_meta_cap(c.batch_cap, u64(sizeof(int))) {
		return errors.new_literal(err_overflow, .invalid_input, 'magazine batch_cap metadata size exceeds max_int')
	}
}

// PoolMagazine is an explicit caller-owned per-worker batch cache attached to a Pool[T].
// It amortizes central mutex contention by refilling and draining batches of up to batch_cap slots.
// Not thread-safe per handle (one owner/worker per magazine); safe across concurrent workers sharing
// the same Pool[T], including cross-thread Lease release. Call flush()/destroy() idempotently under -gc none.
pub struct PoolMagazine[T] {
mut:
	state &PoolState[T] = unsafe { nil }
	node  &MagazineNode = unsafe { nil }
}

// new_pool_magazine attaches a new caller-owned PoolMagazine[T] to pool p.
// Rejects uninitialized/closed pools and invalid batch_cap (<= 0 or > pool.cap()) atomically.
pub fn new_pool_magazine[T](p Pool[T], cfg PoolMagazineConfig) !PoolMagazine[T] {
	cfg.validate()!
	if p.state == unsafe { nil } {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized pool')
	}
	mut st := unsafe { p.state }
	if cfg.batch_cap > st.capacity {
		return errors.new_literal(err_invalid_config, .invalid_input, 'magazine batch_cap exceeds pool capacity')
	}
	mut local_slots := []int{len: cfg.batch_cap, cap: cfg.batch_cap}
	mut node := &MagazineNode{
		lock_word:   0
		local_slots: local_slots
		local_len:   0
		batch_cap:   cfg.batch_cap
		prev:        unsafe { nil }
		next:        unsafe { nil }
	}
	st.mtx.lock()
	if st.closed {
		st.mtx.unlock()
		unsafe {
			node.local_slots.free()
			free(node)
		}
		return errors.new_literal(err_closed, .closed, 'pool is closed')
	}
	node.next = st.mag_head
	if st.mag_head != unsafe { nil } {
		st.mag_head.prev = node
	}
	st.mag_head = node
	st.ref_count++
	st.mtx.unlock()
	return PoolMagazine[T]{
		state: st
		node:  node
	}
}

fn (m PoolMagazine[T]) acquire_impl(fail_on_exhausted bool) !(Lease[T], bool) {
	if m.state == unsafe { nil } || m.node == unsafe { nil } {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized pool magazine')
	}
	mut st := unsafe { m.state }
	mut node := unsafe { m.node }

	// Fast path: thread-private magazine lock only (zero central mutex contention).
	node.lock()
	if stdatomic.load_u64(&st.closed_atomic) != 0 {
		node.unlock()
		return errors.new_literal(err_closed, .closed, 'pool is closed')
	}
	if node.local_len > 0 {
		node.local_len--
		slot := node.local_slots[node.local_len]
		node.unlock()
		meta_ptr := unsafe { &st.slot_meta[slot] }
		cur := stdatomic.load_u64(meta_ptr) & slot_gen_mask
		gen := cur + 1
		stdatomic.store_u64(meta_ptr, gen)
		return Lease[T]{
			state:      st
			slot:       slot
			generation: gen
		}, true
	}
	node.unlock()

	// Slow path: acquire central lock first, then magazine lock (strict lock order st.mtx -> node).
	st.mtx.lock()
	if st.closed {
		st.mtx.unlock()
		return errors.new_literal(err_closed, .closed, 'pool is closed')
	}
	node.lock()
	if node.local_len > 0 {
		node.local_len--
		slot := node.local_slots[node.local_len]
		node.unlock()
		st.mtx.unlock()
		meta_ptr := unsafe { &st.slot_meta[slot] }
		cur := stdatomic.load_u64(meta_ptr) & slot_gen_mask
		gen := cur + 1
		stdatomic.store_u64(meta_ptr, gen)
		return Lease[T]{
			state:      st
			slot:       slot
			generation: gen
		}, true
	}
	if st.free_top == 0 {
		node.unlock()
		st.mtx.unlock()
		if fail_on_exhausted {
			return errors.new_literal(err_exhausted, .limit_exceeded, 'pool exhausted')
		}
		return Lease[T]{}, false
	}
	// Half-batch refill with hysteresis: refill up to ceil(batch_cap / 2), giving 1 directly to caller.
	mut want := (node.batch_cap + 1) / 2
	if want < 1 {
		want = 1
	}
	if want > st.free_top {
		want = st.free_top
	}
	// First slot goes directly to caller; remaining (want - 1) populate local cache.
	st.free_top--
	slot := st.free_stack[st.free_top]
	for i := 1; i < want; i++ {
		st.free_top--
		node.local_slots[node.local_len] = st.free_stack[st.free_top]
		node.local_len++
	}
	st.ref_count += u64(want)
	node.unlock()
	st.mtx.unlock()

	meta_ptr := unsafe { &st.slot_meta[slot] }
	cur := stdatomic.load_u64(meta_ptr) & slot_gen_mask
	gen := cur + 1
	stdatomic.store_u64(meta_ptr, gen)
	return Lease[T]{
		state:      st
		slot:       slot
		generation: gen
	}, true
}

// acquire checks out one slot from the local magazine cache, refilling in batches from Pool[T] when empty.
// Fails with err_uninitialized, err_closed, or err_exhausted without mutating state.
pub fn (m PoolMagazine[T]) acquire() !Lease[T] {
	lease, _ := m.acquire_impl(true)!
	return lease
}

// try_acquire attempts an immediate checkout via the magazine; returns (Lease[T]{}, false) if exhausted.
pub fn (m PoolMagazine[T]) try_acquire() !(Lease[T], bool) {
	return m.acquire_impl(false)
}

// release returns an active Lease[T] belonging to the same Pool[T] into this magazine's local cache,
// draining a half-batch back to the central pool when full. Safe for cross-thread releases.
// Error-atomic: rejects uninitialized magazine (err_uninitialized) or stale/cross-pool lease
// (err_stale_handle) without altering foreign leases or pool state.
pub fn (m PoolMagazine[T]) release(mut l Lease[T]) ! {
	if m.state == unsafe { nil } || m.node == unsafe { nil } {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized pool magazine')
	}
	if l.state == unsafe { nil } || voidptr(l.state) != voidptr(m.state) || l.slot < 0
		|| l.slot >= m.state.slot_meta.len || (l.generation & 1) == 0
		|| (l.generation & slot_lock_bit) != 0 {
		return errors.new_literal(err_stale_handle, .conflict, 'stale or foreign pool lease')
	}
	mut st := unsafe { m.state }
	mut node := unsafe { m.node }
	slot := l.slot
	gen := l.generation
	meta_ptr := unsafe { &st.slot_meta[slot] }
	next_even := if gen >= slot_gen_max { u64(2) } else { gen + 1 }
	target_meta := if st.zero_on_release { u64(0) } else { next_even }
	for {
		cur := stdatomic.load_u64(meta_ptr)
		if (cur & slot_gen_mask) != gen {
			l = Lease[T]{}
			return errors.new_literal(err_stale_handle, .conflict, 'stale pool lease')
		}
		if (cur & slot_lock_bit) == 0 {
			if stdatomic.compare_and_swap_u64(meta_ptr, gen, target_meta) {
				break
			}
		}
	}
	l = Lease[T]{}
	if st.zero_on_release {
		slots := st.slots
		zeroize_raw_bytes(unsafe { &u8(&slots[slot]) }, u64(sizeof(T)))
		stdatomic.store_u64(meta_ptr, next_even)
	}

	// Fast path: cache slot locally without touching central mutex.
	node.lock()
	if node.local_len < node.batch_cap {
		node.local_slots[node.local_len] = slot
		node.local_len++
		node.unlock()
		return
	}
	node.unlock()

	// Slow path: drain half-batch to central pool under strict lock order st.mtx -> node.
	st.mtx.lock()
	node.lock()
	if node.local_len >= node.batch_cap {
		mut drain := (node.batch_cap + 1) / 2
		if drain < 1 {
			drain = 1
		}
		if drain > node.local_len {
			drain = node.local_len
		}
		for i := 0; i < drain; i++ {
			node.local_len--
			st.free_stack[st.free_top] = node.local_slots[node.local_len]
			st.free_top++
		}
		st.ref_count -= u64(drain)
	}
	node.local_slots[node.local_len] = slot
	node.local_len++
	node.unlock()
	st.mtx.unlock()
}

// flush returns all locally cached slots in this magazine back to the central Pool[T].
// Keeps the magazine open and reusable; strictly idempotent.
pub fn (m PoolMagazine[T]) flush() {
	if m.state == unsafe { nil } || m.node == unsafe { nil } {
		return
	}
	mut st := unsafe { m.state }
	mut node := unsafe { m.node }
	st.mtx.lock()
	node.lock()
	drained := node.local_len
	for node.local_len > 0 {
		node.local_len--
		st.free_stack[st.free_top] = node.local_slots[node.local_len]
		st.free_top++
	}
	st.ref_count -= u64(drained)
	node.unlock()
	st.mtx.unlock()
}

// cached returns the number of idle slots currently cached in this magazine (0 if invalid).
pub fn (m PoolMagazine[T]) cached() int {
	if m.state == unsafe { nil } || m.node == unsafe { nil } {
		return 0
	}
	mut node := unsafe { m.node }
	node.lock()
	c := node.local_len
	node.unlock()
	return c
}

// batch_cap returns the configured local cache capacity (0 if invalid).
pub fn (m PoolMagazine[T]) batch_cap() int {
	if m.state == unsafe { nil } || m.node == unsafe { nil } {
		return 0
	}
	return m.node.batch_cap
}

// is_valid reports whether m owns a live magazine handle.
pub fn (m PoolMagazine[T]) is_valid() bool {
	return m.state != unsafe { nil } && m.node != unsafe { nil }
}

// destroy flushes all cached slots back to the central Pool[T], unlinks this magazine,
// releases its PoolState reference, and zeroes the handle idempotently under -gc none.
pub fn (mut m PoolMagazine[T]) destroy() {
	if m.state == unsafe { nil } || m.node == unsafe { nil } {
		m = PoolMagazine[T]{}
		return
	}
	mut st := m.state
	mut node := m.node
	m = PoolMagazine[T]{}

	st.mtx.lock()
	node.lock()
	drained := node.local_len
	for node.local_len > 0 {
		node.local_len--
		st.free_stack[st.free_top] = node.local_slots[node.local_len]
		st.free_top++
	}
	node.unlock()

	// Unlink node from doubly-linked list under st.mtx.
	if node.prev != unsafe { nil } {
		node.prev.next = node.next
	} else {
		st.mag_head = node.next
	}
	if node.next != unsafe { nil } {
		node.next.prev = node.prev
	}
	node.prev = unsafe { nil }
	node.next = unsafe { nil }

	// Drop drained slot refs + 1 magazine handle ref atomically under st.mtx.
	st.ref_count -= u64(drained) + 1
	should_free := st.ref_count == 0
	st.mtx.unlock()

	unsafe {
		if node.local_slots.cap > 0 {
			node.local_slots.free()
		}
		free(node)
	}
	if should_free {
		destroy_pool_state_unlocked[T](st)
	}
}
