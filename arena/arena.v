// Module arena provides bounded bump allocation, nested branch-safe checkpoint marks,
// reusable temporary scratchpads, and bulk regions with explicit LIFO non-memory finalization.
// Complements vlib/arena without hooking the thread-local global allocator.
module arena

import memory
import sync.stdatomic
import base.errors
import base.resources

// Local stable error codes for module arena (10200..10299).
pub const err_invalid_capacity = 10201
pub const err_invalid_size = 10202
pub const err_invalid_alignment = 10203
pub const err_out_of_memory = 10204
pub const err_invalid_mark = 10205
pub const err_uninitialized = 10206
pub const err_closed = 10207
pub const err_budget_exceeded = 10208
pub const err_overflow = 10209
pub const err_invalid_callback = 10210
pub const err_finalizers_full = 10211
pub const err_mark_depth_exceeded = 10212

struct ArenaIdCounter {
mut:
	next u64 = 1
}

const arena_id_counter = ArenaIdCounter{}

fn next_arena_id() !u64 {
	ptr := unsafe { &u64(&arena_id_counter.next) }
	for {
		cur := stdatomic.load_u64(ptr)
		if cur == max_u64 {
			return errors.new_literal(err_overflow, .invalid_input, 'arena id overflow')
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
// cannot eliminate reset scrubbing before Arena/Region teardown.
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

// ArenaConfig explicitly specifies bounded capacity, base alignment, mark stack ceiling,
// and reset scrubbing policy (no hidden defaults).
pub struct ArenaConfig {
pub:
	capacity       u64
	base_alignment u64
	max_mark_depth int
	zero_on_reset  bool
}

// validate verifies capacity > 0, max_mark_depth >= 0, and power-of-two base_alignment <= memory.max_alignment.
pub fn (c ArenaConfig) validate() ! {
	if c.capacity == 0 || c.max_mark_depth < 0 {
		return errors.new_literal(err_invalid_capacity, .invalid_input, 'invalid arena capacity or max_mark_depth')
	}
	if !memory.is_power_of_two(c.base_alignment) || c.base_alignment > memory.max_alignment {
		return errors.new_literal(err_invalid_alignment, .invalid_input, 'invalid arena base_alignment')
	}
	if !memory.check_array_metadata_cap(c.max_mark_depth, u64(sizeof(MarkSlot))) {
		return errors.new_literal(err_overflow, .invalid_input, 'max_mark_depth metadata footprint exceeds max_int')
	}
}

struct MarkSlot {
	offset u64
	seq    u64
}

// Mark is a zero-allocation checkpoint bound to a specific Arena, generation, stack depth, and sequence.
// Zero value Mark{} is invalid (is_valid() == false).
pub struct Mark {
	arena_id u64
	gen      u64
	depth    int
	seq      u64
	off      u64
	valid    bool
}

// offset returns the recorded byte offset of m (0 if invalid).
pub fn (m Mark) offset() u64 {
	return if m.valid { m.off } else { 0 }
}

// generation returns the arena reset generation at which m was created (0 if invalid).
pub fn (m Mark) generation() u64 {
	return if m.valid { m.gen } else { 0 }
}

// is_valid reports whether m was issued by Arena.mark().
pub fn (m Mark) is_valid() bool {
	return m.valid
}

// Arena is a thread-confined bounded bump allocator with explicit alignment and bounded mark-stack rollback.
// Zero value Arena{} is invalid (is_valid() == false).
// Views returned by alloc_bytes/alloc_slice are invalidated immediately on reset/reset_to/destroy.
// Single owner; call destroy() idempotently under -gc none.
pub struct Arena {
mut:
	id             u64
	buf            memory.AlignedBuffer[u8]
	cap_bytes      u64
	offset         u64
	gen            u64
	next_seq       u64
	mark_stack     []MarkSlot
	max_mark_depth int
	zero_on_reset  bool
	valid          bool
}

// new constructs a bounded Arena from explicit ArenaConfig.
pub fn new(cfg ArenaConfig) !Arena {
	cfg.validate()!
	if cfg.capacity > u64(max_int) - (cfg.base_alignment - 1) {
		return errors.new_literal(err_overflow, .invalid_input, 'arena capacity exceeds max_int')
	}
	id := next_arena_id()!
	buf := memory.aligned[u8](int(cfg.capacity), cfg.base_alignment)!
	mark_stack := if cfg.max_mark_depth > 0 {
		[]MarkSlot{cap: cfg.max_mark_depth}
	} else {
		[]MarkSlot{}
	}
	return Arena{
		id:             id
		buf:            buf
		cap_bytes:      cfg.capacity
		offset:         0
		gen:            0
		next_seq:       1
		mark_stack:     mark_stack
		max_mark_depth: cfg.max_mark_depth
		zero_on_reset:  cfg.zero_on_reset
		valid:          true
	}
}

// new_with_budget constructs a bounded Arena after reserving its backing bytes from budget.
pub fn new_with_budget(cfg ArenaConfig, mut budget resources.Budget) !Arena {
	cfg.validate()!
	if cfg.capacity > u64(max_int) - (cfg.base_alignment - 1) {
		return errors.new_literal(err_overflow, .invalid_input, 'arena capacity exceeds max_int')
	}
	id := next_arena_id()!
	buf := memory.aligned_with_budget[u8](int(cfg.capacity), cfg.base_alignment, mut budget) or {
		code := err.code()
		if code == resources.err_limit_exceeded {
			errors.destroy_error(err)
			return errors.new_literal(err_budget_exceeded, .limit_exceeded, 'budget denied arena allocation')
		}
		if code == resources.err_closed {
			errors.destroy_error(err)
			return errors.new_literal(err_closed, .closed, 'budget is closed')
		}
		if code == memory.err_overflow || code == resources.err_overflow {
			errors.destroy_error(err)
			return errors.new_literal(err_overflow, .invalid_input, 'arena backing size overflow')
		}
		return err
	}
	mark_stack := if cfg.max_mark_depth > 0 {
		[]MarkSlot{cap: cfg.max_mark_depth}
	} else {
		[]MarkSlot{}
	}
	return Arena{
		id:             id
		buf:            buf
		cap_bytes:      cfg.capacity
		offset:         0
		gen:            0
		next_seq:       1
		mark_stack:     mark_stack
		max_mark_depth: cfg.max_mark_depth
		zero_on_reset:  cfg.zero_on_reset
		valid:          true
	}
}

// alloc_bytes bump-allocates size > 0 zeroed bytes aligned to power-of-two align on the live cursor address.
// Error-atomic: offset is unchanged if capacity would be exceeded or arguments are invalid.
pub fn (mut a Arena) alloc_bytes(size u64, align u64) !memory.MutView[u8] {
	if !a.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized arena')
	}
	if size == 0 {
		return errors.new_literal(err_invalid_size, .invalid_input, 'allocation size must be positive')
	}
	if !memory.is_power_of_two(align) || align > memory.max_alignment {
		return errors.new_literal(err_invalid_alignment, .invalid_input, 'invalid allocation alignment')
	}
	if size > u64(max_int) {
		return errors.new_literal(err_overflow, .invalid_input, 'allocation size exceeds max_int')
	}
	base_addr := a.buf.address() or {
		unsafe { err.free() }
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized arena buffer')
	}
	cur_addr := memory.checked_add_u64(base_addr, a.offset) or {
		unsafe { err.free() }
		return errors.new_literal(err_overflow, .invalid_input, 'arena cursor address overflow')
	}
	aligned_addr := memory.align_up(cur_addr, align) or {
		unsafe { err.free() }
		return errors.new_literal(err_overflow, .invalid_input, 'arena aligned address overflow')
	}
	pad := aligned_addr - cur_addr
	rem := a.cap_bytes - a.offset
	if pad > rem || size > rem - pad {
		return errors.new_literal(err_out_of_memory, .limit_exceeded, 'arena capacity exhausted')
	}
	new_off := a.offset + pad + size
	view := unsafe { memory.unsafe_mut_view_from_ptr[u8](voidptr(aligned_addr), int(size), align)! }
	unsafe { vmemset(voidptr(aligned_addr), 0, int(size)) }
	a.offset = new_off
	return view
}

// alloc_slice bump-allocates count > 0 zeroed elements of T aligned to power-of-two align >= memory.align_of[T]().
// Error-atomic: offset is unchanged on failure.
pub fn (mut a Arena) alloc_slice[T](count int, align u64) !memory.MutView[T] {
	if !a.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized arena')
	}
	if count <= 0 {
		return errors.new_literal(err_invalid_size, .invalid_input, 'allocation count must be positive')
	}
	nat := memory.align_of[T]()
	if !memory.is_power_of_two(align) || align < nat || align > memory.max_alignment {
		return errors.new_literal(err_invalid_alignment, .invalid_input, 'invalid slice alignment')
	}
	byte_len := memory.checked_mul_u64(u64(count), u64(sizeof(T))) or {
		unsafe { err.free() }
		return errors.new_literal(err_overflow, .invalid_input, 'slice byte size overflow')
	}
	if byte_len > u64(max_int) {
		return errors.new_literal(err_overflow, .invalid_input, 'slice byte size exceeds max_int')
	}
	base_addr := a.buf.address() or {
		unsafe { err.free() }
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized arena buffer')
	}
	cur_addr := memory.checked_add_u64(base_addr, a.offset) or {
		unsafe { err.free() }
		return errors.new_literal(err_overflow, .invalid_input, 'arena cursor address overflow')
	}
	aligned_addr := memory.align_up(cur_addr, align) or {
		unsafe { err.free() }
		return errors.new_literal(err_overflow, .invalid_input, 'arena aligned address overflow')
	}
	pad := aligned_addr - cur_addr
	rem := a.cap_bytes - a.offset
	if pad > rem || byte_len > rem - pad {
		return errors.new_literal(err_out_of_memory, .limit_exceeded, 'arena capacity exhausted')
	}
	new_off := a.offset + pad + byte_len
	view := unsafe { memory.unsafe_mut_view_from_ptr[T](voidptr(aligned_addr), count, align)! }
	if byte_len > 0 {
		unsafe { vmemset(voidptr(aligned_addr), 0, int(byte_len)) }
	}
	a.offset = new_off
	return view
}

// mark pushes a zero-allocation checkpoint onto the bounded mark stack.
// Fails with err_mark_depth_exceeded if live mark depth equals cfg.max_mark_depth.
pub fn (mut a Arena) mark() !Mark {
	if !a.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized arena')
	}
	if a.mark_stack.len >= a.max_mark_depth {
		return errors.new_literal(err_mark_depth_exceeded, .limit_exceeded, 'arena mark depth exceeded')
	}
	if a.next_seq == max_u64 {
		return errors.new_literal(err_overflow, .invalid_input, 'arena mark sequence overflow')
	}
	seq := a.next_seq
	a.next_seq++
	depth := a.mark_stack.len
	a.mark_stack << MarkSlot{
		offset: a.offset
		seq:    seq
	}
	return Mark{
		arena_id: a.id
		gen:      a.gen
		depth:    depth
		seq:      seq
		off:      a.offset
		valid:    true
	}
}

// reset_to rewinds the arena to mark m, consuming m and invalidating all marks taken after m
// (while preserving ancestor marks taken strictly before m).
// Rejects uninitialized, cross-arena, post-reset, already-consumed, or rewound-branch marks with err_invalid_mark.
pub fn (mut a Arena) reset_to(m Mark) ! {
	if !a.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized arena')
	}
	if !m.valid || m.arena_id != a.id || m.gen != a.gen || m.depth < 0 || m.depth >= a.mark_stack.len
		|| a.mark_stack[m.depth].seq != m.seq || a.mark_stack[m.depth].offset != m.off || m.off > a.offset {
		return errors.new_literal(err_invalid_mark, .conflict, 'invalid or stale arena mark')
	}
	if a.zero_on_reset && a.offset > m.off {
		base_addr := a.buf.address() or {
			unsafe { err.free() }
			return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized arena buffer')
		}
		scrub_ptr := unsafe { &u8(voidptr(base_addr + m.off)) }
		scrub_len := a.offset - m.off
		zeroize_raw_bytes(scrub_ptr, scrub_len)
	}
	unsafe { a.mark_stack.trim(m.depth) }
	a.offset = m.off
}

// reset rewinds offset to 0, clears the mark stack, increments generation (invalidating all marks),
// and scrubs [0, old_offset) if configured.
pub fn (mut a Arena) reset() ! {
	if !a.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized arena')
	}
	if a.gen == max_u64 {
		return errors.new_literal(err_overflow, .invalid_input, 'arena generation overflow')
	}
	if a.zero_on_reset && a.offset > 0 {
		base_addr := a.buf.address() or {
			unsafe { err.free() }
			return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized arena buffer')
		}
		zeroize_raw_bytes(unsafe { &u8(voidptr(base_addr)) }, a.offset)
	}
	a.offset = 0
	a.mark_stack.clear()
	a.gen++
}

// used_bytes returns the current bump offset in bytes (0 if invalid).
pub fn (a &Arena) used_bytes() u64 {
	return if a.valid { a.offset } else { 0 }
}

// capacity_bytes returns the configured capacity ceiling in bytes (0 if invalid).
pub fn (a &Arena) capacity_bytes() u64 {
	return if a.valid { a.cap_bytes } else { 0 }
}

// remaining_bytes returns capacity_bytes() - used_bytes().
pub fn (a &Arena) remaining_bytes() u64 {
	return if a.valid && a.cap_bytes >= a.offset { a.cap_bytes - a.offset } else { 0 }
}

// mark_depth returns the number of currently active checkpoints on the mark stack.
pub fn (a &Arena) mark_depth() int {
	return if a.valid { a.mark_stack.len } else { 0 }
}

// generation returns the monotonic reset generation counter.
pub fn (a &Arena) generation() u64 {
	return if a.valid { a.gen } else { 0 }
}

// owns_ptr reports whether ptr lies within the currently live allocated range [base, base + offset).
pub fn (a &Arena) owns_ptr(ptr voidptr) bool {
	if !a.valid || ptr == unsafe { nil } || a.offset == 0 {
		return false
	}
	base := a.buf.address() or {
		unsafe { err.free() }
		return false
	}
	p := u64(ptr)
	return p >= base && p - base < a.offset
}

// is_valid reports whether a owns live backing memory.
pub fn (a &Arena) is_valid() bool {
	return a.valid
}

// destroy releases the backing buffer, mark stack, and optional budget lease idempotently under -gc none.
pub fn (mut a Arena) destroy() {
	a.buf.destroy()
	if a.mark_stack.cap > 0 {
		unsafe { a.mark_stack.free() }
	}
	a = Arena{}
}

// Scratch is a reusable temporary arena tracking peak high-water usage with explicit clone-out promotion.
// Zero value Scratch{} is invalid (is_valid() == false).
// Single owner; call destroy() idempotently under -gc none.
pub struct Scratch {
mut:
	inner Arena
	peak  u64
	valid bool
}

// new_scratch creates a bounded Scratch from explicit ArenaConfig.
pub fn new_scratch(cfg ArenaConfig) !Scratch {
	inner := new(cfg)!
	return Scratch{
		inner: inner
		peak:  0
		valid: true
	}
}

// new_scratch_with_budget creates a bounded Scratch backed by a resources.Budget lease.
pub fn new_scratch_with_budget(cfg ArenaConfig, mut budget resources.Budget) !Scratch {
	inner := new_with_budget(cfg, mut budget)!
	return Scratch{
		inner: inner
		peak:  0
		valid: true
	}
}

// alloc_bytes allocates size > 0 zeroed temporary bytes aligned to align and updates peak usage.
pub fn (mut s Scratch) alloc_bytes(size u64, align u64) !memory.MutView[u8] {
	if !s.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized scratch')
	}
	v := s.inner.alloc_bytes(size, align)!
	used := s.inner.used_bytes()
	if used > s.peak {
		s.peak = used
	}
	return v
}

// alloc_slice allocates count > 0 zeroed temporary elements of T aligned to align >= memory.align_of[T]().
pub fn (mut s Scratch) alloc_slice[T](count int, align u64) !memory.MutView[T] {
	if !s.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized scratch')
	}
	v := s.inner.alloc_slice[T](count, align)!
	used := s.inner.used_bytes()
	if used > s.peak {
		s.peak = used
	}
	return v
}

// clone_bytes allocates an independent owned memory.Buffer[u8] copied from src before reset().
pub fn (s &Scratch) clone_bytes(src memory.View[u8]) !memory.Buffer[u8] {
	if !s.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized scratch')
	}
	if !src.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized source view')
	}
	if src.len() <= 0 {
		return errors.new_literal(err_invalid_size, .invalid_input, 'cannot clone empty view')
	}
	return src.clone_buffer()
}

// reset rewinds temporary storage to 0 while preserving peak_bytes() telemetry.
pub fn (mut s Scratch) reset() ! {
	if !s.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized scratch')
	}
	s.inner.reset()!
}

// used_bytes returns currently allocated temporary bytes.
pub fn (s &Scratch) used_bytes() u64 {
	return if s.valid { s.inner.used_bytes() } else { 0 }
}

// peak_bytes returns the maximum used_bytes() observed across all reset cycles.
pub fn (s &Scratch) peak_bytes() u64 {
	return if s.valid { s.peak } else { 0 }
}

// capacity_bytes returns the configured capacity ceiling in bytes.
pub fn (s &Scratch) capacity_bytes() u64 {
	return if s.valid { s.inner.capacity_bytes() } else { 0 }
}

// generation returns the underlying arena generation counter.
pub fn (s &Scratch) generation() u64 {
	return if s.valid { s.inner.generation() } else { 0 }
}

// is_valid reports whether s owns live storage.
pub fn (s &Scratch) is_valid() bool {
	return s.valid
}

// destroy releases backing storage idempotently under -gc none.
pub fn (mut s Scratch) destroy() {
	s.inner.destroy()
	s = Scratch{}
}

// RegionConfig configures a bulk Region with bounded arena storage and explicit finalizer capacity.
pub struct RegionConfig {
pub:
	arena          ArenaConfig
	max_finalizers int
}

// validate verifies arena config and max_finalizers >= 0.
pub fn (c RegionConfig) validate() ! {
	c.arena.validate()!
	if c.max_finalizers < 0 {
		return errors.new_literal(err_invalid_capacity, .invalid_input, 'max_finalizers must be non-negative')
	}
	if !memory.check_array_metadata_cap(c.max_finalizers, u64(sizeof(FinalizerEntry))) {
		return errors.new_literal(err_overflow, .invalid_input, 'max_finalizers metadata footprint exceeds max_int')
	}
}

enum RegionState {
	uninitialized
	open
	closing
	closed
}

struct FinalizerEntry {
	cb        fn (voidptr) = unsafe { nil }
	user_data voidptr      = unsafe { nil }
}

// Region combines bulk arena storage with explicit LIFO finalization of non-memory resources.
// Zero value Region{} is uninitialized/closed.
// Single owner; close() executes LIFO finalizers reentrancy-safely while pre-existing arena bytes
// remain readable; always call destroy() under -gc none to free backing storage.
pub struct Region {
mut:
	inner          Arena
	finalizers     []FinalizerEntry
	max_finalizers int
	state          RegionState
}

// new_region creates a bulk Region with explicit RegionConfig.
pub fn new_region(cfg RegionConfig) !Region {
	cfg.validate()!
	inner := new(cfg.arena)!
	finalizers := if cfg.max_finalizers > 0 {
		[]FinalizerEntry{cap: cfg.max_finalizers}
	} else {
		[]FinalizerEntry{}
	}
	return Region{
		inner:          inner
		finalizers:     finalizers
		max_finalizers: cfg.max_finalizers
		state:          .open
	}
}

// new_region_with_budget creates a bulk Region reserving backing bytes from budget.
pub fn new_region_with_budget(cfg RegionConfig, mut budget resources.Budget) !Region {
	cfg.validate()!
	inner := new_with_budget(cfg.arena, mut budget)!
	finalizers := if cfg.max_finalizers > 0 {
		[]FinalizerEntry{cap: cfg.max_finalizers}
	} else {
		[]FinalizerEntry{}
	}
	return Region{
		inner:          inner
		finalizers:     finalizers
		max_finalizers: cfg.max_finalizers
		state:          .open
	}
}

// alloc_bytes allocates size > 0 zeroed bytes in the region; fails with err_closed when closing/closed.
pub fn (mut r Region) alloc_bytes(size u64, align u64) !memory.MutView[u8] {
	if r.state == .uninitialized {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized region')
	}
	if r.state != .open {
		return errors.new_literal(err_closed, .closed, 'region is closed')
	}
	return r.inner.alloc_bytes(size, align)
}

// alloc_slice allocates count > 0 zeroed elements of T in the region; fails with err_closed when closing/closed.
pub fn (mut r Region) alloc_slice[T](count int, align u64) !memory.MutView[T] {
	if r.state == .uninitialized {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized region')
	}
	if r.state != .open {
		return errors.new_literal(err_closed, .closed, 'region is closed')
	}
	return r.inner.alloc_slice[T](count, align)
}

// defer_cleanup registers a non-memory resource cleanup callback executed in LIFO order on close().
// Error-atomic: rejects nil callback (err_invalid_callback), closing/closed region (err_closed),
// or full finalizer table (err_finalizers_full) without mutation.
pub fn (mut r Region) defer_cleanup(cb fn (voidptr), user_data voidptr) ! {
	if r.state == .uninitialized {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized region')
	}
	if r.state != .open {
		return errors.new_literal(err_closed, .closed, 'region is closed')
	}
	if cb == unsafe { nil } {
		return errors.new_literal(err_invalid_callback, .invalid_input, 'finalizer callback must not be nil')
	}
	if r.finalizers.len >= r.max_finalizers {
		return errors.new_literal(err_finalizers_full, .limit_exceeded, 'region finalizer table is full')
	}
	r.finalizers << FinalizerEntry{
		cb:        cb
		user_data: user_data
	}
}

// close transitions .open -> .closing (blocking reentrant close/alloc/defer/destroy), executes
// registered finalizers in strict LIFO order while arena bytes remain readable, then resets the arena
// and transitions to .closed. Strictly idempotent on the same owner.
pub fn (mut r Region) close() {
	if r.state != .open {
		return
	}
	r.state = .closing
	for i := r.finalizers.len - 1; i >= 0; i-- {
		entry := r.finalizers[i]
		entry.cb(entry.user_data)
	}
	r.finalizers.clear()
	r.inner.reset() or { unsafe { err.free() } }
	r.state = .closed
}

// destroy closes r (if .open) and releases backing arena and finalizer storage idempotently.
// No-op if invoked reentrantly while r is .closing inside a finalizer callback.
pub fn (mut r Region) destroy() {
	if r.state == .closing {
		return
	}
	if r.state == .open {
		r.close()
	}
	r.inner.destroy()
	if r.finalizers.cap > 0 {
		unsafe { r.finalizers.free() }
	}
	r = Region{}
}

// is_closed reports whether r is not open (.uninitialized, .closing, or .closed).
pub fn (r &Region) is_closed() bool {
	return r.state != .open
}

// finalizer_count returns the number of pending registered finalizers.
pub fn (r &Region) finalizer_count() int {
	return if r.state == .open { r.finalizers.len } else { 0 }
}

// used_bytes returns currently allocated bytes (0 if closed/uninitialized).
pub fn (r &Region) used_bytes() u64 {
	return if r.state == .open || r.state == .closing { r.inner.used_bytes() } else { 0 }
}

// capacity_bytes returns the configured capacity ceiling in bytes.
pub fn (r &Region) capacity_bytes() u64 {
	return if r.state != .uninitialized { r.inner.capacity_bytes() } else { 0 }
}
