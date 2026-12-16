// Module pool provides fixed-capacity homogeneous object pools with ref-counted opaque
// idempotent leases, size-classed aligned byte buffer pools with explicit
// spill and zeroization policies, and bitmap-indexed generation-checked slabs.
module pool

import memory
import sync
import sync.stdatomic
import base.errors
import base.resources

// Local stable error codes for module pool (10300..10399).
pub const err_invalid_config = 10301
pub const err_exhausted = 10302
pub const err_closed = 10303
pub const err_uninitialized = 10304
pub const err_stale_handle = 10305
pub const err_size_too_large = 10306
pub const err_out_of_bounds = 10307
pub const err_overflow = 10308
pub const err_budget_exceeded = 10309
pub const err_invalid_size = 10310
pub const err_allocation_failed = 10311

struct SlabIdCounter {
mut:
	next u64 = 1
}

const slab_id_counter = SlabIdCounter{}

fn next_slab_id() !u64 {
	ptr := unsafe { &u64(&slab_id_counter.next) }
	for {
		cur := stdatomic.load_u64(ptr)
		if cur == max_u64 {
			return errors.new_literal(err_overflow, .invalid_input, 'slab id overflow')
		}
		if stdatomic.compare_and_swap_u64(ptr, cur, cur + 1) {
			return cur
		}
	}
	return 0
}

struct VolatileByte {
mut:
	volatile value u8
}

// zeroize_raw_bytes writes 0x00 via volatile byte stores so optimizing compilers (-prod)
// cannot eliminate scrubbing stores before slot reuse or free().
@[noinline]
fn zeroize_raw_bytes(ptr &u8, byte_len u64) {
	if ptr == unsafe { nil } || byte_len == 0 {
		return
	}
	mut p := unsafe { &VolatileByte(ptr) }
	for i := u64(0); i < byte_len; i++ {
		unsafe {
			p[i].value = 0
		}
	}
}

// PoolConfig explicitly configures a homogeneous Pool[T] (no hidden defaults).
// T is treated as trivially copyable value storage; Pool does not close or destroy resources inside T.
// When zero_on_release is true, slot bytes are zeroed on Lease.close(); when false, prior bytes remain as-is.
pub struct PoolConfig {
pub:
	capacity        int
	zero_on_release bool
}

// validate verifies capacity > 0.
pub fn (c PoolConfig) validate() ! {
	if c.capacity <= 0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'pool capacity must be positive')
	}
}

const slot_lock_bit = u64(1) << 63
const slot_gen_mask = ~slot_lock_bit
const slot_gen_max = slot_gen_mask // odd: (1 << 63) - 1

// PoolStats is an atomic single-lock snapshot of Pool[T] occupancy and state.
// Conservation invariant: in_use + magazine_retained + available == capacity.
pub struct PoolStats {
pub:
	capacity          int
	in_use            int
	available         int
	magazine_retained int
	closed            bool
}

@[heap]
struct MagazineNode {
mut:
	pad_pre0    u64
	pad_pre1    u64
	pad_pre2    u64
	pad_pre3    u64
	pad_pre4    u64
	pad_pre5    u64
	pad_pre6    u64
	pad_pre7    u64
	lock_word   u64
	local_slots []int
	local_len   int
	batch_cap   int
	prev        &MagazineNode = unsafe { nil }
	next        &MagazineNode = unsafe { nil }
	pad_post0   u64
	pad_post1   u64
	pad_post2   u64
	pad_post3   u64
	pad_post4   u64
	pad_post5   u64
	pad_post6   u64
	pad_post7   u64
}

@[inline]
fn (mut n MagazineNode) lock() {
	for !stdatomic.compare_and_swap_u64(&n.lock_word, 0, 1) {
	}
}

@[inline]
fn (mut n MagazineNode) unlock() {
	stdatomic.store_u64(&n.lock_word, 0)
}

@[heap]
struct PoolState[T] {
mut:
	mtx              &sync.Mutex = unsafe { nil }
	raw_slots        &u8         = unsafe { nil }
	slots            &T          = unsafe { nil }
	capacity         int
	slot_meta        []u64
	free_stack       []int
	free_top         int
	zero_on_release  bool
	closed           bool
	closed_atomic    u64
	ref_count        u64
	mag_head         &MagazineNode = unsafe { nil }
	has_budget_lease bool
	budget_lease     resources.Lease
}

// Pool manages a fixed-capacity free list of homogeneous objects with thread-safe acquire/release.
// Single owner per Pool handle; outstanding Leases and PoolMagazines remain safely releasable
// after close()/destroy().
pub struct Pool[T] {
mut:
	state &PoolState[T] = unsafe { nil }
}

// Lease is an opaque single-owner token representing one checked-out Pool[T] slot.
// Semantic copying is forbidden by contract; repeated close() on the same variable is strictly idempotent.
// Zero per-lease heap allocation.
pub struct Lease[T] {
mut:
	state      &PoolState[T] = unsafe { nil }
	slot       int
	generation u64
}

fn destroy_pool_state_unlocked[T](st_in &PoolState[T]) {
	mut st := unsafe { st_in }
	st.mtx.destroy()
	unsafe { free(st.mtx) }
	if st.raw_slots != unsafe { nil } {
		unsafe { free(st.raw_slots) }
	}
	if st.slot_meta.cap > 0 {
		unsafe { st.slot_meta.free() }
	}
	if st.free_stack.cap > 0 {
		unsafe { st.free_stack.free() }
	}
	if st.has_budget_lease {
		st.budget_lease.close()
	}
	unsafe { free(st) }
}

fn release_pool_state[T](st_in &PoolState[T]) {
	if st_in == unsafe { nil } {
		return
	}
	mut st := unsafe { st_in }
	st.mtx.lock()
	st.ref_count--
	should_free := st.ref_count == 0
	st.mtx.unlock()
	if !should_free {
		return
	}
	destroy_pool_state_unlocked[T](st)
}

fn init_pool_state[T](cfg PoolConfig, total u64, align u64, has_budget bool, budget_lease resources.Lease) !&PoolState[T] {
	raw_slots := unsafe { vcalloc(int(total)) }
	if raw_slots == unsafe { nil } {
		return errors.new_literal(err_allocation_failed, .unavailable, 'pool backing allocation failed')
	}
	aligned_addr := (u64(raw_slots) + align - 1) & ~(align - 1)
	slots := unsafe { &T(voidptr(aligned_addr)) }
	// Even slot_meta values represent free/cached slots; odd values represent active leases.
	slot_meta := []u64{len: cfg.capacity, cap: cfg.capacity, init: 2}
	mut free_stack := []int{len: cfg.capacity, cap: cfg.capacity}
	for i := 0; i < cfg.capacity; i++ {
		free_stack[i] = cfg.capacity - 1 - i
	}
	return &PoolState[T]{
		mtx:              sync.new_mutex()
		raw_slots:        raw_slots
		slots:            slots
		capacity:         cfg.capacity
		slot_meta:        slot_meta
		free_stack:       free_stack
		free_top:         cfg.capacity
		zero_on_release:  cfg.zero_on_release
		closed:           false
		closed_atomic:    0
		ref_count:        1
		mag_head:         unsafe { nil }
		has_budget_lease: has_budget
		budget_lease:     budget_lease
	}
}

fn check_pool_meta_cap(count int, elem_size u64) bool {
	if count <= 0 || elem_size == 0 {
		return false
	}
	return u64(count) <= (u64(max_int) - 64) / elem_size
}

fn compute_pool_footprint[T](capacity int) !(u64, u64) {
	if !check_pool_meta_cap(capacity, u64(sizeof(u64)))
		|| !check_pool_meta_cap(capacity, u64(sizeof(int))) {
		return errors.new_literal(err_overflow, .invalid_input, 'pool metadata size exceeds max_int')
	}
	elem_sz := u64(sizeof(T))
	align := memory.align_of[T]()
	payload := memory.checked_mul_u64(u64(capacity), elem_sz) or {
		unsafe { err.free() }
		return errors.new_literal(err_overflow, .invalid_input, 'pool byte size overflow')
	}
	total := memory.checked_add_u64(payload, align - 1) or {
		unsafe { err.free() }
		return errors.new_literal(err_overflow, .invalid_input, 'pool byte size overflow')
	}
	if total > u64(max_int) {
		return errors.new_literal(err_overflow, .invalid_input, 'pool allocation size exceeds max_int')
	}
	return total, align
}

// new_pool constructs a fixed-capacity homogeneous Pool[T] from explicit PoolConfig.
pub fn new_pool[T](cfg PoolConfig) !Pool[T] {
	cfg.validate()!
	total, align := compute_pool_footprint[T](cfg.capacity)!
	st := init_pool_state[T](cfg, total, align, false, resources.Lease{})!
	return Pool[T]{
		state: st
	}
}

// new_pool_with_budget constructs a Pool[T] after reserving its checked backing bytes from budget.
pub fn new_pool_with_budget[T](cfg PoolConfig, mut budget resources.Budget) !Pool[T] {
	cfg.validate()!
	total, align := compute_pool_footprint[T](cfg.capacity)!
	mut budget_lease := budget.acquire(total) or {
		code := err.code()
		unsafe { err.free() }
		if code == resources.err_limit_exceeded {
			return errors.new_literal(err_budget_exceeded, .limit_exceeded, 'budget limit exceeded')
		}
		if code == resources.err_overflow {
			return errors.new_literal(err_overflow, .invalid_input, 'budget overflow')
		}
		if code == resources.err_closed {
			return errors.new_literal(err_closed, .closed, 'budget is closed')
		}
		return errors.new_literal(err_invalid_config, .invalid_input, 'budget acquisition failed')
	}
	mut ok := false
	defer {
		if !ok {
			budget_lease.close()
		}
	}
	st := init_pool_state[T](cfg, total, align, true, budget_lease)!
	ok = true
	return Pool[T]{
		state: st
	}
}

fn (mut p Pool[T]) acquire_impl(fail_on_exhausted bool) !(Lease[T], bool) {
	if p.state == unsafe { nil } {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized pool')
	}
	p.state.mtx.lock()
	if p.state.closed {
		p.state.mtx.unlock()
		return errors.new_literal(err_closed, .closed, 'pool is closed')
	}
	if p.state.free_top == 0 {
		p.state.mtx.unlock()
		if fail_on_exhausted {
			return errors.new_literal(err_exhausted, .limit_exceeded, 'pool exhausted')
		}
		return Lease[T]{}, false
	}
	p.state.free_top--
	slot := p.state.free_stack[p.state.free_top]
	p.state.ref_count++
	p.state.mtx.unlock()
	meta_ptr := unsafe { &p.state.slot_meta[slot] }
	cur := stdatomic.load_u64(meta_ptr) & slot_gen_mask
	gen := cur + 1
	stdatomic.store_u64(meta_ptr, gen)
	return Lease[T]{
		state:      p.state
		slot:       slot
		generation: gen
	}, true
}

// acquire checks out one slot in O(1), failing with err_exhausted if full or err_closed if closed.
pub fn (mut p Pool[T]) acquire() !Lease[T] {
	lease, _ := p.acquire_impl(true)!
	return lease
}

// try_acquire attempts an immediate non-waiting checkout; returns (Lease[T]{}, false) if exhausted.
pub fn (mut p Pool[T]) try_acquire() !(Lease[T], bool) {
	return p.acquire_impl(false)
}

// stats returns an atomic linearizable snapshot of Pool occupancy (including magazine-retained slots) and closed state.
pub fn (p &Pool[T]) stats() PoolStats {
	if p.state == unsafe { nil } {
		return PoolStats{
			closed: true
		}
	}
	p.state.mtx.lock()
	mut mag_retained := 0
	mut cur := p.state.mag_head
	for cur != unsafe { nil } {
		cur.lock()
		mag_retained += cur.local_len
		cur = cur.next
	}
	avail := p.state.free_top
	cap_n := p.state.capacity
	closed := p.state.closed
	mut u := p.state.mag_head
	for u != unsafe { nil } {
		next := u.next
		u.unlock()
		u = next
	}
	p.state.mtx.unlock()
	return PoolStats{
		capacity:          cap_n
		in_use:            cap_n - avail - mag_retained
		available:         avail
		magazine_retained: mag_retained
		closed:            closed
	}
}

// cap returns the fixed slot capacity (0 if uninitialized).
pub fn (p &Pool[T]) cap() int {
	return p.stats().capacity
}

// in_use returns the number of currently checked-out slots (locked).
pub fn (p &Pool[T]) in_use() int {
	return p.stats().in_use
}

// available returns the number of slots currently free in the central pool (locked).
pub fn (p &Pool[T]) available() int {
	return p.stats().available
}

// magazine_retained returns the number of idle slots currently cached across live PoolMagazines (locked).
pub fn (p &Pool[T]) magazine_retained() int {
	return p.stats().magazine_retained
}

// is_closed reports whether p is closed or uninitialized (locked).
pub fn (p &Pool[T]) is_closed() bool {
	return p.stats().closed
}

// close marks p closed idempotently, rejecting future acquires while keeping leases releasable.
pub fn (mut p Pool[T]) close() {
	if p.state == unsafe { nil } {
		return
	}
	p.state.mtx.lock()
	p.state.closed = true
	stdatomic.store_u64(&p.state.closed_atomic, 1)
	p.state.mtx.unlock()
}

// destroy closes p and drops the owner handle reference idempotently.
// Must not run concurrently with other calls on the same Pool variable.
pub fn (mut p Pool[T]) destroy() {
	if p.state == unsafe { nil } {
		return
	}
	mut st := p.state
	p.state = unsafe { nil }
	st.mtx.lock()
	st.closed = true
	stdatomic.store_u64(&st.closed_atomic, 1)
	st.mtx.unlock()
	release_pool_state[T](st)
}

// get reads the slot value if this lease is active, failing with err_stale_handle after release.
// Synchronized via per-slot atomic lock bit (zero central mutex contention; safe against torn reads).
pub fn (l Lease[T]) get() !T {
	if l.state == unsafe { nil } || l.slot < 0 || l.slot >= l.state.slot_meta.len
		|| (l.generation & 1) == 0 || (l.generation & slot_lock_bit) != 0 {
		return errors.new_literal(err_stale_handle, .conflict, 'stale pool lease')
	}
	meta_ptr := unsafe { &l.state.slot_meta[l.slot] }
	locked_gen := l.generation | slot_lock_bit
	for {
		cur := stdatomic.load_u64(meta_ptr)
		if (cur & slot_gen_mask) != l.generation {
			return errors.new_literal(err_stale_handle, .conflict, 'stale pool lease')
		}
		if (cur & slot_lock_bit) == 0 {
			if stdatomic.compare_and_swap_u64(meta_ptr, l.generation, locked_gen) {
				break
			}
		}
	}
	slots := l.state.slots
	val := unsafe { slots[l.slot] }
	stdatomic.store_u64(meta_ptr, l.generation)
	return val
}

// set writes value to the leased slot if active, failing with err_stale_handle after release.
// Synchronized via per-slot atomic lock bit (zero central mutex contention; safe against torn writes).
pub fn (mut l Lease[T]) set(value T) ! {
	if l.state == unsafe { nil } || l.slot < 0 || l.slot >= l.state.slot_meta.len
		|| (l.generation & 1) == 0 || (l.generation & slot_lock_bit) != 0 {
		return errors.new_literal(err_stale_handle, .conflict, 'stale pool lease')
	}
	meta_ptr := unsafe { &l.state.slot_meta[l.slot] }
	locked_gen := l.generation | slot_lock_bit
	for {
		cur := stdatomic.load_u64(meta_ptr)
		if (cur & slot_gen_mask) != l.generation {
			return errors.new_literal(err_stale_handle, .conflict, 'stale pool lease')
		}
		if (cur & slot_lock_bit) == 0 {
			if stdatomic.compare_and_swap_u64(meta_ptr, l.generation, locked_gen) {
				break
			}
		}
	}
	mut slots := l.state.slots
	unsafe {
		slots[l.slot] = value
	}
	stdatomic.store_u64(meta_ptr, l.generation)
}

// is_active reports whether this lease currently holds an active slot (generation-checked atomically).
pub fn (l Lease[T]) is_active() bool {
	if l.state == unsafe { nil } || l.slot < 0 || l.slot >= l.state.slot_meta.len
		|| (l.generation & 1) == 0 || (l.generation & slot_lock_bit) != 0 {
		return false
	}
	meta_ptr := unsafe { &l.state.slot_meta[l.slot] }
	return (stdatomic.load_u64(meta_ptr) & slot_gen_mask) == l.generation
}

// close scrubs slot bytes when zero_on_release is true (else leaves bytes untouched) and returns
// the slot to the pool free list. Strictly idempotent on the same Lease variable; safe after pool.close()/destroy().
pub fn (mut l Lease[T]) close() {
	if l.state == unsafe { nil } {
		l = Lease[T]{}
		return
	}
	mut st := l.state
	slot := l.slot
	gen := l.generation
	l = Lease[T]{}
	if slot < 0 || slot >= st.slot_meta.len || (gen & 1) == 0 || (gen & slot_lock_bit) != 0 {
		return
	}
	meta_ptr := unsafe { &st.slot_meta[slot] }
	next_even := if gen >= slot_gen_max { u64(2) } else { gen + 1 }
	target_meta := if st.zero_on_release { u64(0) } else { next_even }
	for {
		cur := stdatomic.load_u64(meta_ptr)
		if (cur & slot_gen_mask) != gen {
			return
		}
		if (cur & slot_lock_bit) == 0 {
			if stdatomic.compare_and_swap_u64(meta_ptr, gen, target_meta) {
				break
			}
		}
	}
	if st.zero_on_release {
		slots := st.slots
		zeroize_raw_bytes(unsafe { &u8(&slots[slot]) }, u64(sizeof(T)))
		stdatomic.store_u64(meta_ptr, next_even)
	}
	st.mtx.lock()
	st.free_stack[st.free_top] = slot
	st.free_top++
	st.ref_count--
	should_free := st.ref_count == 0
	st.mtx.unlock()
	if should_free {
		destroy_pool_state_unlocked[T](st)
	}
}

// SizeClass defines one fixed block size (> 0) and block count (> 0) for BufferPool.
pub struct SizeClass {
pub:
	block_size u64
	count      int
}

// SpillPolicy controls whether BufferPool.acquire may spill to a larger size class when the exact class is full.
// Zero value .unset fails closed with err_invalid_config.
pub enum SpillPolicy {
	unset
	exact_class
	allow_larger_class
}

// BufferPoolConfig explicitly configures size classes, alignment, spill policy, and zeroization.
pub struct BufferPoolConfig {
pub:
	classes         []SizeClass
	alignment       u64
	spill           SpillPolicy
	zero_on_release bool
}

// validate verifies non-empty strictly ascending classes, power-of-two alignment, and non-unset spill policy.
pub fn (c BufferPoolConfig) validate() ! {
	if c.classes.len == 0 || c.spill == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid buffer pool config')
	}
	if !memory.is_power_of_two(c.alignment) || c.alignment > memory.max_alignment {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid buffer pool alignment')
	}
	mut prev := u64(0)
	for cls in c.classes {
		if cls.block_size == 0 || cls.count <= 0 || cls.block_size <= prev {
			return errors.new_literal(err_invalid_config, .invalid_input, 'invalid size class')
		}
		prev = cls.block_size
	}
}

struct ClassBucket {
mut:
	block_size   u64
	stride       u64
	count        int
	raw_base     &u8 = unsafe { nil }
	aligned_base &u8 = unsafe { nil }
	generations  []u64
	in_use       []bool
	free_stack   []int
	free_top     int
	active_count int
}

@[heap]
struct BufferPoolState {
mut:
	mtx              &sync.Mutex = unsafe { nil }
	buckets          []ClassBucket
	alignment        u64
	spill            SpillPolicy
	zero_on_release  bool
	closed           bool
	ref_count        u64
	has_budget_lease bool
	budget_lease     resources.Lease
}

// BufferPool manages size-classed aligned byte buffers with thread-safe opaque leases.
// Single owner per handle; outstanding BufferLeases remain safely releasable after close()/destroy().
pub struct BufferPool {
mut:
	state &BufferPoolState = unsafe { nil }
}

// BufferLease is an opaque single-owner token for one checked-out byte buffer.
// Zero per-lease heap allocation; never exposes buffer bytes after close().
// Derived views (as_view/as_mut_view) must not be held across close().
pub struct BufferLease {
mut:
	state      &BufferPoolState = unsafe { nil }
	class_idx  int
	slot       int
	generation u64
	req_len    u64
}

fn free_class_bucket_contents(mut buckets []ClassBucket) {
	for i := 0; i < buckets.len; i++ {
		if buckets[i].raw_base != unsafe { nil } {
			unsafe { free(buckets[i].raw_base) }
			buckets[i].raw_base = unsafe { nil }
		}
		if buckets[i].generations.cap > 0 {
			unsafe { buckets[i].generations.free() }
		}
		if buckets[i].in_use.cap > 0 {
			unsafe { buckets[i].in_use.free() }
		}
		if buckets[i].free_stack.cap > 0 {
			unsafe { buckets[i].free_stack.free() }
		}
	}
}

fn release_buffer_pool_state(st_in &BufferPoolState) {
	if st_in == unsafe { nil } {
		return
	}
	mut st := unsafe { st_in }
	st.mtx.lock()
	st.ref_count--
	should_free := st.ref_count == 0
	st.mtx.unlock()
	if !should_free {
		return
	}
	st.mtx.destroy()
	unsafe { free(st.mtx) }
	free_class_bucket_contents(mut st.buckets)
	unsafe { st.buckets.free() }
	if st.has_budget_lease {
		st.budget_lease.close()
	}
	unsafe { free(st) }
}

fn compute_buffer_pool_footprint(cfg BufferPoolConfig) !u64 {
	if !check_pool_meta_cap(cfg.classes.len, u64(sizeof(ClassBucket))) {
		return errors.new_literal(err_overflow, .invalid_input, 'buffer pool bucket metadata exceeds max_int')
	}
	mut total_bytes := u64(0)
	for cls in cfg.classes {
		if !check_pool_meta_cap(cls.count, u64(sizeof(u64)))
			|| !check_pool_meta_cap(cls.count, u64(sizeof(bool)))
			|| !check_pool_meta_cap(cls.count, u64(sizeof(int))) {
			return errors.new_literal(err_overflow, .invalid_input, 'buffer pool class metadata exceeds max_int')
		}
		stride := memory.align_up(cls.block_size, cfg.alignment) or {
			unsafe { err.free() }
			return errors.new_literal(err_overflow, .invalid_input, 'buffer pool stride overflow')
		}
		payload := memory.checked_mul_u64(stride, u64(cls.count)) or {
			unsafe { err.free() }
			return errors.new_literal(err_overflow, .invalid_input, 'buffer pool bucket size overflow')
		}
		b_bytes := memory.checked_add_u64(payload, cfg.alignment - 1) or {
			unsafe { err.free() }
			return errors.new_literal(err_overflow, .invalid_input, 'buffer pool bucket size overflow')
		}
		if b_bytes > u64(max_int) {
			return errors.new_literal(err_overflow, .invalid_input, 'buffer pool bucket size exceeds max_int')
		}
		total_bytes = memory.checked_add_u64(total_bytes, b_bytes) or {
			unsafe { err.free() }
			return errors.new_literal(err_overflow, .invalid_input, 'buffer pool total size overflow')
		}
	}
	return total_bytes
}

fn init_buffer_pool_state(cfg BufferPoolConfig, has_budget bool, mut budget_lease resources.Lease) !&BufferPoolState {
	mut ok := false
	mut buckets := []ClassBucket{len: cfg.classes.len, cap: cfg.classes.len}
	defer {
		if !ok {
			free_class_bucket_contents(mut buckets)
			unsafe { buckets.free() }
			if has_budget {
				budget_lease.close()
			}
		}
	}
	for i := 0; i < cfg.classes.len; i++ {
		cls := cfg.classes[i]
		stride := memory.align_up(cls.block_size, cfg.alignment)!
		b_bytes := stride * u64(cls.count) + (cfg.alignment - 1)
		raw_base := unsafe { vcalloc(int(b_bytes)) }
		if raw_base == unsafe { nil } {
			return errors.new_literal(err_allocation_failed, .unavailable, 'pool backing allocation failed')
		}
		aligned_addr := memory.align_up(u64(raw_base), cfg.alignment) or {
			unsafe { free(raw_base) }
			return err
		}
		mut free_stack := []int{len: cls.count, cap: cls.count}
		for j := 0; j < cls.count; j++ {
			free_stack[j] = cls.count - 1 - j
		}
		buckets[i] = ClassBucket{
			block_size:   cls.block_size
			stride:       stride
			count:        cls.count
			raw_base:     raw_base
			aligned_base: unsafe { &u8(voidptr(aligned_addr)) }
			generations:  []u64{len: cls.count, cap: cls.count, init: 1}
			in_use:       []bool{len: cls.count, cap: cls.count}
			free_stack:   free_stack
			free_top:     cls.count
			active_count: 0
		}
	}
	st := &BufferPoolState{
		mtx:              sync.new_mutex()
		buckets:          buckets
		alignment:        cfg.alignment
		spill:            cfg.spill
		zero_on_release:  cfg.zero_on_release
		closed:           false
		ref_count:        1
		has_budget_lease: has_budget
		budget_lease:     *budget_lease
	}
	ok = true
	return st
}

// new_buffer_pool creates a size-classed aligned BufferPool from explicit BufferPoolConfig.
pub fn new_buffer_pool(cfg BufferPoolConfig) !BufferPool {
	cfg.validate()!
	_ = compute_buffer_pool_footprint(cfg)!
	mut empty_lease := resources.Lease{}
	st := init_buffer_pool_state(cfg, false, mut empty_lease)!
	return BufferPool{
		state: st
	}
}

// new_buffer_pool_with_budget creates a BufferPool after reserving its backing bytes from budget.
pub fn new_buffer_pool_with_budget(cfg BufferPoolConfig, mut budget resources.Budget) !BufferPool {
	cfg.validate()!
	total_bytes := compute_buffer_pool_footprint(cfg)!
	mut budget_lease := budget.acquire(total_bytes) or {
		code := err.code()
		unsafe { err.free() }
		if code == resources.err_limit_exceeded {
			return errors.new_literal(err_budget_exceeded, .limit_exceeded, 'budget limit exceeded')
		}
		if code == resources.err_overflow {
			return errors.new_literal(err_overflow, .invalid_input, 'budget overflow')
		}
		if code == resources.err_closed {
			return errors.new_literal(err_closed, .closed, 'budget is closed')
		}
		return errors.new_literal(err_invalid_config, .invalid_input, 'budget acquisition failed')
	}
	st := init_buffer_pool_state(cfg, true, mut budget_lease)!
	return BufferPool{
		state: st
	}
}

fn (mut p BufferPool) acquire_impl(size u64, fail_on_exhausted bool) !(BufferLease, bool) {
	if p.state == unsafe { nil } {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized buffer pool')
	}
	if size == 0 {
		return errors.new_literal(err_invalid_size, .invalid_input, 'buffer size must be positive')
	}
	mut start_idx := -1
	for i := 0; i < p.state.buckets.len; i++ {
		if p.state.buckets[i].block_size >= size {
			start_idx = i
			break
		}
	}
	if start_idx < 0 {
		return errors.new_literal(err_size_too_large, .invalid_input, 'requested size exceeds largest size class')
	}
	p.state.mtx.lock()
	if p.state.closed {
		p.state.mtx.unlock()
		return errors.new_literal(err_closed, .closed, 'buffer pool is closed')
	}
	mut chosen := -1
	if p.state.spill == .allow_larger_class {
		for idx := start_idx; idx < p.state.buckets.len; idx++ {
			if p.state.buckets[idx].free_top > 0 {
				chosen = idx
				break
			}
		}
	} else if p.state.buckets[start_idx].free_top > 0 {
		chosen = start_idx
	}
	if chosen < 0 {
		p.state.mtx.unlock()
		if fail_on_exhausted {
			return errors.new_literal(err_exhausted, .limit_exceeded, 'buffer pool class exhausted')
		}
		return BufferLease{}, false
	}
	p.state.buckets[chosen].free_top--
	slot := p.state.buckets[chosen].free_stack[p.state.buckets[chosen].free_top]
	p.state.buckets[chosen].in_use[slot] = true
	gen := p.state.buckets[chosen].generations[slot]
	p.state.buckets[chosen].active_count++
	p.state.ref_count++
	p.state.mtx.unlock()
	return BufferLease{
		state:      p.state
		class_idx:  chosen
		slot:       slot
		generation: gen
		req_len:    size
	}, true
}

// acquire leases a buffer of at least size > 0 bytes obeying SpillPolicy.
// Rejects size == 0 with err_invalid_size and size > max_class with err_size_too_large.
pub fn (mut p BufferPool) acquire(size u64) !BufferLease {
	lease, _ := p.acquire_impl(size, true)!
	return lease
}

// try_acquire attempts an immediate lease; returns (BufferLease{}, false) when exhausted.
pub fn (mut p BufferPool) try_acquire(size u64) !(BufferLease, bool) {
	return p.acquire_impl(size, false)
}

// class_count returns the number of configured size classes (0 if uninitialized).
pub fn (p &BufferPool) class_count() int {
	return if p.state != unsafe { nil } { p.state.buckets.len } else { 0 }
}

// class_size returns block_size for class index.
pub fn (p &BufferPool) class_size(index int) !u64 {
	if p.state == unsafe { nil } {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized buffer pool')
	}
	p.state.mtx.lock()
	if index < 0 || index >= p.state.buckets.len {
		p.state.mtx.unlock()
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'class index out of bounds')
	}
	sz := p.state.buckets[index].block_size
	p.state.mtx.unlock()
	return sz
}

// in_use_in_class returns active leased blocks in class index (locked).
pub fn (p &BufferPool) in_use_in_class(index int) !int {
	if p.state == unsafe { nil } {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized buffer pool')
	}
	p.state.mtx.lock()
	if index < 0 || index >= p.state.buckets.len {
		p.state.mtx.unlock()
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'class index out of bounds')
	}
	cnt := p.state.buckets[index].active_count
	p.state.mtx.unlock()
	return cnt
}

// available_in_class returns free blocks in class index (locked).
pub fn (p &BufferPool) available_in_class(index int) !int {
	if p.state == unsafe { nil } {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized buffer pool')
	}
	p.state.mtx.lock()
	if index < 0 || index >= p.state.buckets.len {
		p.state.mtx.unlock()
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'class index out of bounds')
	}
	avail := p.state.buckets[index].count - p.state.buckets[index].active_count
	p.state.mtx.unlock()
	return avail
}

// alignment returns the configured power-of-two buffer alignment.
pub fn (p &BufferPool) alignment() u64 {
	return if p.state != unsafe { nil } { p.state.alignment } else { 0 }
}

// is_closed reports whether p is closed or uninitialized (locked).
pub fn (p &BufferPool) is_closed() bool {
	if p.state == unsafe { nil } {
		return true
	}
	p.state.mtx.lock()
	c := p.state.closed
	p.state.mtx.unlock()
	return c
}

// close stops future acquires idempotently while keeping active leases releasable.
pub fn (mut p BufferPool) close() {
	if p.state == unsafe { nil } {
		return
	}
	p.state.mtx.lock()
	p.state.closed = true
	p.state.mtx.unlock()
}

// destroy closes p and releases the owner handle reference idempotently.
pub fn (mut p BufferPool) destroy() {
	if p.state == unsafe { nil } {
		return
	}
	mut st := p.state
	p.state = unsafe { nil }
	st.mtx.lock()
	st.closed = true
	st.mtx.unlock()
	release_buffer_pool_state(st)
}

fn is_buffer_lease_live_locked(st &BufferPoolState, class_idx int, slot int, gen u64) bool {
	return class_idx >= 0 && class_idx < st.buckets.len && slot >= 0
		&& slot < st.buckets[class_idx].count && st.buckets[class_idx].in_use[slot]
		&& st.buckets[class_idx].generations[slot] == gen
}

// is_active reports whether this buffer lease is still live (generation-checked under lock).
pub fn (l BufferLease) is_active() bool {
	if l.state == unsafe { nil } {
		return false
	}
	l.state.mtx.lock()
	active := l.class_idx >= 0 && l.class_idx < l.state.buckets.len && l.slot >= 0
		&& l.slot < l.state.buckets[l.class_idx].count
		&& l.state.buckets[l.class_idx].in_use[l.slot]
		&& l.state.buckets[l.class_idx].generations[l.slot] == l.generation
	l.state.mtx.unlock()
	return active
}

// requested_len returns the caller-requested byte length (0 if inactive/closed; generation-checked).
pub fn (l BufferLease) requested_len() u64 {
	return if l.is_active() { l.req_len } else { 0 }
}

// class_size returns the underlying size-class block capacity in bytes (0 if inactive/closed; generation-checked).
pub fn (l BufferLease) class_size() u64 {
	if l.state == unsafe { nil } {
		return 0
	}
	l.state.mtx.lock()
	mut sz := u64(0)
	if l.class_idx >= 0 && l.class_idx < l.state.buckets.len && l.slot >= 0
		&& l.slot < l.state.buckets[l.class_idx].count
		&& l.state.buckets[l.class_idx].in_use[l.slot]
		&& l.state.buckets[l.class_idx].generations[l.slot] == l.generation {
		sz = l.state.buckets[l.class_idx].block_size
	}
	l.state.mtx.unlock()
	return sz
}

// alignment returns the guaranteed alignment of the leased buffer (0 if inactive/closed; generation-checked).
pub fn (l BufferLease) alignment() u64 {
	return if l.is_active() { l.state.alignment } else { 0 }
}

// read_into copies bytes from [offset, offset + dst.len) of the leased buffer into dst.
// Generation-checked under lock; fails with err_stale_handle after release.
pub fn (l BufferLease) read_into(offset u64, mut dst []u8) !int {
	if l.state == unsafe { nil } {
		return errors.new_literal(err_stale_handle, .conflict, 'stale buffer lease')
	}
	l.state.mtx.lock()
	if !is_buffer_lease_live_locked(l.state, l.class_idx, l.slot, l.generation) {
		l.state.mtx.unlock()
		return errors.new_literal(err_stale_handle, .conflict, 'stale buffer lease')
	}
	if offset > l.req_len || u64(dst.len) > l.req_len - offset {
		l.state.mtx.unlock()
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'read_into range out of bounds')
	}
	if dst.len > 0 {
		slot_addr := u64(l.state.buckets[l.class_idx].aligned_base) +
			u64(l.slot) * l.state.buckets[l.class_idx].stride + offset
		unsafe { vmemcpy(voidptr(dst.data), voidptr(slot_addr), dst.len) }
	}
	l.state.mtx.unlock()
	return dst.len
}

// write_from copies src into [offset, offset + src.len) of the leased buffer.
// Generation-checked under lock; fails with err_stale_handle after release.
pub fn (mut l BufferLease) write_from(offset u64, src []u8) !int {
	if l.state == unsafe { nil } {
		return errors.new_literal(err_stale_handle, .conflict, 'stale buffer lease')
	}
	l.state.mtx.lock()
	if !is_buffer_lease_live_locked(l.state, l.class_idx, l.slot, l.generation) {
		l.state.mtx.unlock()
		return errors.new_literal(err_stale_handle, .conflict, 'stale buffer lease')
	}
	if offset > l.req_len || u64(src.len) > l.req_len - offset {
		l.state.mtx.unlock()
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'write_from range out of bounds')
	}
	if src.len > 0 {
		slot_addr := u64(l.state.buckets[l.class_idx].aligned_base) +
			u64(l.slot) * l.state.buckets[l.class_idx].stride + offset
		unsafe { vmemcpy(voidptr(slot_addr), voidptr(src.data), src.len) }
	}
	l.state.mtx.unlock()
	return src.len
}

// as_view returns a non-owning read-only View[u8] over [0, requested_len()) (invalidated on close()).
pub fn (l BufferLease) as_view() !memory.View[u8] {
	if l.state == unsafe { nil } {
		return errors.new_literal(err_stale_handle, .conflict, 'stale buffer lease')
	}
	l.state.mtx.lock()
	if !is_buffer_lease_live_locked(l.state, l.class_idx, l.slot, l.generation) {
		l.state.mtx.unlock()
		return errors.new_literal(err_stale_handle, .conflict, 'stale buffer lease')
	}
	if l.req_len > u64(max_int) {
		l.state.mtx.unlock()
		return errors.new_literal(err_overflow, .invalid_input, 'lease view length exceeds max_int')
	}
	base_ptr := u64(l.state.buckets[l.class_idx].aligned_base) +
		u64(l.slot) * l.state.buckets[l.class_idx].stride
	align := l.state.alignment
	req := int(l.req_len)
	l.state.mtx.unlock()
	return unsafe { memory.unsafe_view_from_ptr[u8](voidptr(base_ptr), req, align)! }
}

// as_mut_view returns a non-owning mutable MutView[u8] over [0, requested_len()) (invalidated on close()).
pub fn (mut l BufferLease) as_mut_view() !memory.MutView[u8] {
	if l.state == unsafe { nil } {
		return errors.new_literal(err_stale_handle, .conflict, 'stale buffer lease')
	}
	l.state.mtx.lock()
	if !is_buffer_lease_live_locked(l.state, l.class_idx, l.slot, l.generation) {
		l.state.mtx.unlock()
		return errors.new_literal(err_stale_handle, .conflict, 'stale buffer lease')
	}
	if l.req_len > u64(max_int) {
		l.state.mtx.unlock()
		return errors.new_literal(err_overflow, .invalid_input, 'lease view length exceeds max_int')
	}
	base_ptr := u64(l.state.buckets[l.class_idx].aligned_base) +
		u64(l.slot) * l.state.buckets[l.class_idx].stride
	align := l.state.alignment
	req := int(l.req_len)
	l.state.mtx.unlock()
	return unsafe { memory.unsafe_mut_view_from_ptr[u8](voidptr(base_ptr), req, align)! }
}

// close scrubs (if configured) and returns the leased buffer to its size-class free list idempotently.
pub fn (mut l BufferLease) close() {
	if l.state == unsafe { nil } {
		l = BufferLease{}
		return
	}
	mut st := l.state
	cidx := l.class_idx
	slot := l.slot
	gen := l.generation
	l = BufferLease{}
	st.mtx.lock()
	mut released := false
	if is_buffer_lease_live_locked(st, cidx, slot, gen) {
		if st.zero_on_release {
			slot_addr := u64(st.buckets[cidx].aligned_base) + u64(slot) * st.buckets[cidx].stride
			zeroize_raw_bytes(unsafe { &u8(voidptr(slot_addr)) }, st.buckets[cidx].block_size)
		}
		if st.buckets[cidx].generations[slot] == max_u64 {
			st.buckets[cidx].generations[slot] = 1
		} else {
			st.buckets[cidx].generations[slot]++
		}
		st.buckets[cidx].in_use[slot] = false
		st.buckets[cidx].free_stack[st.buckets[cidx].free_top] = slot
		st.buckets[cidx].free_top++
		st.buckets[cidx].active_count--
		released = true
	}
	st.mtx.unlock()
	if released {
		release_buffer_pool_state(st)
	}
}

// SlabConfig explicitly configures a bitmap-indexed aligned Slab[T].
// Requires alignment >= memory.align_of[T]().
pub struct SlabConfig {
pub:
	capacity       int
	alignment      u64
	zero_on_remove bool
}

// validate verifies capacity > 0 and power-of-two alignment <= memory.max_alignment.
pub fn (c SlabConfig) validate() ! {
	if c.capacity <= 0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'slab capacity must be positive')
	}
	if !memory.is_power_of_two(c.alignment) || c.alignment > memory.max_alignment {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid slab alignment')
	}
}

// SlotToken is a generation-checked value handle bound to one Slab[T] instance.
// Zero value SlotToken{} is invalid (is_valid() == false).
pub struct SlotToken {
	slab_id u64
	idx     int
	gen     u64
	valid   bool
}

// is_valid reports whether t was issued by Slab.insert().
pub fn (t SlotToken) is_valid() bool {
	return t.valid
}

// index returns the slot index carried by t (-1 if invalid).
pub fn (t SlotToken) index() int {
	return if t.valid { t.idx } else { -1 }
}

// generation returns the slot generation carried by t (0 if invalid).
pub fn (t SlotToken) generation() u64 {
	return if t.valid { t.gen } else { 0 }
}

// Slab is a single-owner bitmap-indexed aligned fixed-capacity store of trivially-copyable T.
// Not thread-safe; call destroy() idempotently under -gc none.
pub struct Slab[T] {
mut:
	id             u64
	buf            memory.AlignedBuffer[T]
	bitmap         []u64
	generations    []u64
	capacity       int
	count          int
	align          u64
	zero_on_remove bool
	valid          bool
}

// new_slab constructs a bitmap-indexed aligned Slab[T] from explicit SlabConfig (alignment >= memory.align_of[T]()).
pub fn new_slab[T](cfg SlabConfig) !Slab[T] {
	cfg.validate()!
	if cfg.alignment < memory.align_of[T]() {
		return errors.new_literal(err_invalid_config, .invalid_input, 'slab alignment below natural alignment of T')
	}
	word_count_u64 := u64(cfg.capacity) / 64 + u64(if u64(cfg.capacity) % 64 != 0 { 1 } else { 0 })
	if word_count_u64 > (u64(max_int) - 64) / u64(sizeof(u64))
		|| !check_pool_meta_cap(cfg.capacity, u64(sizeof(u64))) {
		return errors.new_literal(err_overflow, .invalid_input, 'slab metadata size exceeds max_int')
	}
	mut buf := memory.aligned[T](cfg.capacity, cfg.alignment) or {
		code := err.code()
		errors.destroy_error(err)
		if code == memory.err_overflow {
			return errors.new_literal(err_overflow, .invalid_input, 'slab allocation size overflow')
		}
		if code == memory.err_allocation_failed {
			return errors.new_literal(err_allocation_failed, .unavailable, 'slab backing allocation failed')
		}
		return errors.new_literal(err_invalid_config, .invalid_input, 'slab allocation failed')
	}
	mut ok := false
	defer {
		if !ok {
			buf.destroy()
		}
	}
	id := next_slab_id()!
	word_count := int(word_count_u64)
	bitmap := []u64{len: word_count, cap: word_count}
	generations := []u64{len: cfg.capacity, cap: cfg.capacity, init: 1}
	ok = true
	return Slab[T]{
		id:             id
		buf:            buf
		bitmap:         bitmap
		generations:    generations
		capacity:       cfg.capacity
		count:          0
		align:          cfg.alignment
		zero_on_remove: cfg.zero_on_remove
		valid:          true
	}
}

fn (s &Slab[T]) is_token_live(tok SlotToken) bool {
	if !s.valid || !tok.valid || tok.slab_id != s.id || tok.idx < 0 || tok.idx >= s.capacity {
		return false
	}
	w := tok.idx / 64
	b := tok.idx % 64
	if (s.bitmap[w] & (u64(1) << u64(b))) == 0 {
		return false
	}
	return s.generations[tok.idx] == tok.gen
}

// insert stores value in the first free bitmap slot and returns its generation-checked SlotToken.
pub fn (mut s Slab[T]) insert(value T) !SlotToken {
	if !s.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized slab')
	}
	mut found := -1
	for w := 0; w < s.bitmap.len; w++ {
		word := s.bitmap[w]
		if word == max_u64 {
			continue
		}
		for b := 0; b < 64; b++ {
			idx := w * 64 + b
			if idx >= s.capacity {
				break
			}
			if (word & (u64(1) << u64(b))) == 0 {
				found = idx
				break
			}
		}
		if found >= 0 {
			break
		}
	}
	if found < 0 {
		return errors.new_literal(err_exhausted, .limit_exceeded, 'slab exhausted')
	}
	s.buf.set(found, value)!
	w := found / 64
	b := found % 64
	s.bitmap[w] |= (u64(1) << u64(b))
	s.count++
	return SlotToken{
		slab_id: s.id
		idx:     found
		gen:     s.generations[found]
		valid:   true
	}
}

// get reads the slot identified by tok, rejecting stale or cross-slab tokens with err_stale_handle.
pub fn (s &Slab[T]) get(tok SlotToken) !T {
	if !s.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized slab')
	}
	if !s.is_token_live(tok) {
		return errors.new_literal(err_stale_handle, .conflict, 'stale or foreign slab token')
	}
	return s.buf.at(tok.idx)!
}

// set overwrites the slot identified by tok; unchanged on error.
pub fn (mut s Slab[T]) set(tok SlotToken, value T) ! {
	if !s.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized slab')
	}
	if !s.is_token_live(tok) {
		return errors.new_literal(err_stale_handle, .conflict, 'stale or foreign slab token')
	}
	s.buf.set(tok.idx, value)!
}

// remove extracts value, clears the occupancy bit, bumps generation, and zeroes slot if configured.
pub fn (mut s Slab[T]) remove(tok SlotToken) !T {
	if !s.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized slab')
	}
	if !s.is_token_live(tok) {
		return errors.new_literal(err_stale_handle, .conflict, 'stale or foreign slab token')
	}
	val := s.buf.at(tok.idx)!
	if s.zero_on_remove {
		addr := s.buf.address()! + u64(tok.idx) * u64(sizeof(T))
		zeroize_raw_bytes(unsafe { &u8(voidptr(addr)) }, u64(sizeof(T)))
	}
	w := tok.idx / 64
	b := tok.idx % 64
	s.bitmap[w] &= ~(u64(1) << u64(b))
	if s.generations[tok.idx] == max_u64 {
		s.generations[tok.idx] = 1
	} else {
		s.generations[tok.idx]++
	}
	s.count--
	return val
}

// contains reports whether tok currently resolves to a live slot in s.
pub fn (s &Slab[T]) contains(tok SlotToken) bool {
	return s.is_token_live(tok)
}

// is_occupied directly audits the occupancy bitmap for slot index.
pub fn (s &Slab[T]) is_occupied(index int) !bool {
	if !s.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized slab')
	}
	if index < 0 || index >= s.capacity {
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'slab index out of bounds')
	}
	return (s.bitmap[index / 64] & (u64(1) << u64(index % 64))) != 0
}

// len returns the number of occupied slots.
pub fn (s &Slab[T]) len() int {
	return if s.valid { s.count } else { 0 }
}

// cap returns the fixed slot capacity.
pub fn (s &Slab[T]) cap() int {
	return if s.valid { s.capacity } else { 0 }
}

// alignment returns the configured power-of-two base alignment.
pub fn (s &Slab[T]) alignment() u64 {
	return if s.valid { s.align } else { 0 }
}

// address returns the aligned base address of the slab backing buffer.
pub fn (s &Slab[T]) address() !u64 {
	if !s.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized slab')
	}
	return s.buf.address()
}

// is_valid reports whether s owns live storage.
pub fn (s &Slab[T]) is_valid() bool {
	return s.valid
}

// destroy frees backing buffer, bitmap, and generation table idempotently under -gc none.
pub fn (mut s Slab[T]) destroy() {
	if s.valid {
		s.buf.destroy()
		if s.bitmap.cap > 0 {
			unsafe { s.bitmap.free() }
		}
		if s.generations.cap > 0 {
			unsafe { s.generations.free() }
		}
	}
	s = Slab[T]{}
}
