module arena

import memory
import base.errors
import base.resources

// FrontMark is a zero-allocation checkpoint bound to the front (growing-up) cursor of a DoubleArena.
// Zero value FrontMark{} is invalid (is_valid() == false).
pub struct FrontMark {
	arena_id u64
	gen      u64
	depth    int
	seq      u64
	off      u64
	valid    bool
}

// offset returns the recorded front byte offset in [0, capacity] (0 if invalid).
pub fn (m FrontMark) offset() u64 {
	return if m.valid { m.off } else { 0 }
}

// generation returns the front reset generation at which m was created (0 if invalid).
pub fn (m FrontMark) generation() u64 {
	return if m.valid { m.gen } else { 0 }
}

// is_valid reports whether m was issued by DoubleArena.mark_front().
pub fn (m FrontMark) is_valid() bool {
	return m.valid
}

// BackMark is a zero-allocation checkpoint bound to the back (growing-down) cursor of a DoubleArena.
// Zero value BackMark{} is invalid (is_valid() == false).
pub struct BackMark {
	arena_id u64
	gen      u64
	depth    int
	seq      u64
	off      u64
	valid    bool
}

// offset returns the recorded back cursor offset in [0, capacity] (0 if invalid).
pub fn (m BackMark) offset() u64 {
	return if m.valid { m.off } else { 0 }
}

// generation returns the back reset generation at which m was created (0 if invalid).
pub fn (m BackMark) generation() u64 {
	return if m.valid { m.gen } else { 0 }
}

// is_valid reports whether m was issued by DoubleArena.mark_back().
pub fn (m BackMark) is_valid() bool {
	return m.valid
}

// DoubleArena is a thread-confined bounded double-ended bump allocator over a single aligned buffer.
// Front allocations grow upward from offset 0 (align_up); back allocations grow downward from capacity
// (align_down). Both ends share one free interval [front, back) with strict collision detection and
// independent nested checkpoint stacks (FrontMark / BackMark).
// Single owner; call destroy() idempotently under -gc none.
pub struct DoubleArena {
mut:
	id             u64
	buf            memory.AlignedBuffer[u8]
	cap_bytes      u64
	front          u64
	back           u64
	peak_used      u64
	front_gen      u64
	back_gen       u64
	front_next_seq u64
	back_next_seq  u64
	front_marks    []MarkSlot
	back_marks     []MarkSlot
	max_mark_depth int
	zero_on_reset  bool
	valid          bool
}

// new_double_arena constructs a bounded DoubleArena from explicit ArenaConfig.
// max_mark_depth applies independently to each end (front and back).
pub fn new_double_arena(cfg ArenaConfig) !DoubleArena {
	cfg.validate()!
	if cfg.capacity > u64(max_int) - (cfg.base_alignment - 1) {
		return errors.new_literal(err_overflow, .invalid_input, 'double arena capacity exceeds max_int')
	}
	id := next_arena_id()!
	buf := memory.aligned[u8](int(cfg.capacity), cfg.base_alignment) or {
		code := err.code()
		if code == memory.err_overflow {
			errors.destroy_error(err)
			return errors.new_literal(err_overflow, .invalid_input, 'double arena backing size overflow')
		}
		return err
	}
	front_marks := if cfg.max_mark_depth > 0 {
		[]MarkSlot{cap: cfg.max_mark_depth}
	} else {
		[]MarkSlot{}
	}
	back_marks := if cfg.max_mark_depth > 0 {
		[]MarkSlot{cap: cfg.max_mark_depth}
	} else {
		[]MarkSlot{}
	}
	return DoubleArena{
		id:             id
		buf:            buf
		cap_bytes:      cfg.capacity
		front:          0
		back:           cfg.capacity
		peak_used:      0
		front_gen:      0
		back_gen:       0
		front_next_seq: 1
		back_next_seq:  1
		front_marks:    front_marks
		back_marks:     back_marks
		max_mark_depth: cfg.max_mark_depth
		zero_on_reset:  cfg.zero_on_reset
		valid:          true
	}
}

// new_double_arena_with_budget constructs a bounded DoubleArena reserving its backing bytes from budget.
pub fn new_double_arena_with_budget(cfg ArenaConfig, mut budget resources.Budget) !DoubleArena {
	cfg.validate()!
	if cfg.capacity > u64(max_int) - (cfg.base_alignment - 1) {
		return errors.new_literal(err_overflow, .invalid_input, 'double arena capacity exceeds max_int')
	}
	id := next_arena_id()!
	buf := memory.aligned_with_budget[u8](int(cfg.capacity), cfg.base_alignment, mut budget) or {
		code := err.code()
		if code == resources.err_limit_exceeded {
			errors.destroy_error(err)
			return errors.new_literal(err_budget_exceeded, .limit_exceeded, 'budget denied double arena allocation')
		}
		if code == resources.err_closed {
			errors.destroy_error(err)
			return errors.new_literal(err_closed, .closed, 'budget is closed')
		}
		if code == memory.err_overflow || code == resources.err_overflow {
			errors.destroy_error(err)
			return errors.new_literal(err_overflow, .invalid_input, 'double arena backing size overflow')
		}
		return err
	}
	front_marks := if cfg.max_mark_depth > 0 {
		[]MarkSlot{cap: cfg.max_mark_depth}
	} else {
		[]MarkSlot{}
	}
	back_marks := if cfg.max_mark_depth > 0 {
		[]MarkSlot{cap: cfg.max_mark_depth}
	} else {
		[]MarkSlot{}
	}
	return DoubleArena{
		id:             id
		buf:            buf
		cap_bytes:      cfg.capacity
		front:          0
		back:           cfg.capacity
		peak_used:      0
		front_gen:      0
		back_gen:       0
		front_next_seq: 1
		back_next_seq:  1
		front_marks:    front_marks
		back_marks:     back_marks
		max_mark_depth: cfg.max_mark_depth
		zero_on_reset:  cfg.zero_on_reset
		valid:          true
	}
}

@[inline]
fn (mut a DoubleArena) record_peak() {
	used := a.front + (a.cap_bytes - a.back)
	if used > a.peak_used {
		a.peak_used = used
	}
}

// alloc_front_bytes bump-allocates size > 0 zeroed bytes upward from the front cursor aligned to align.
// Error-atomic: front and back cursors remain unchanged on collision (err_out_of_memory) or invalid arguments.
pub fn (mut a DoubleArena) alloc_front_bytes(size u64, align u64) !memory.MutView[u8] {
	if !a.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized double arena')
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
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized double arena buffer')
	}
	cur_addr := memory.checked_add_u64(base_addr, a.front) or {
		unsafe { err.free() }
		return errors.new_literal(err_overflow, .invalid_input, 'front cursor address overflow')
	}
	aligned_addr := memory.align_up(cur_addr, align) or {
		unsafe { err.free() }
		return errors.new_literal(err_overflow, .invalid_input, 'front aligned address overflow')
	}
	pad := aligned_addr - cur_addr
	rem := a.back - a.front
	if pad > rem || size > rem - pad {
		return errors.new_literal(err_out_of_memory, .limit_exceeded, 'double arena capacity exhausted')
	}
	new_front := a.front + pad + size
	view := unsafe { memory.unsafe_mut_view_from_ptr[u8](voidptr(aligned_addr), int(size), align)! }
	unsafe { vmemset(voidptr(aligned_addr), 0, int(size)) }
	a.front = new_front
	a.record_peak()
	return view
}

// alloc_front_slice bump-allocates count > 0 zeroed elements of T upward from the front cursor.
// Error-atomic: cursors remain unchanged on failure.
pub fn (mut a DoubleArena) alloc_front_slice[T](count int, align u64) !memory.MutView[T] {
	if !a.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized double arena')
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
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized double arena buffer')
	}
	cur_addr := memory.checked_add_u64(base_addr, a.front) or {
		unsafe { err.free() }
		return errors.new_literal(err_overflow, .invalid_input, 'front cursor address overflow')
	}
	aligned_addr := memory.align_up(cur_addr, align) or {
		unsafe { err.free() }
		return errors.new_literal(err_overflow, .invalid_input, 'front aligned address overflow')
	}
	pad := aligned_addr - cur_addr
	rem := a.back - a.front
	if pad > rem || byte_len > rem - pad {
		return errors.new_literal(err_out_of_memory, .limit_exceeded, 'double arena capacity exhausted')
	}
	new_front := a.front + pad + byte_len
	view := unsafe { memory.unsafe_mut_view_from_ptr[T](voidptr(aligned_addr), count, align)! }
	if byte_len > 0 {
		unsafe { vmemset(voidptr(aligned_addr), 0, int(byte_len)) }
	}
	a.front = new_front
	a.record_peak()
	return view
}

// alloc_back_bytes bump-allocates size > 0 zeroed bytes downward from the back cursor aligned via align_down.
// Checks remaining capacity before subtracting to guarantee zero u64 underflow.
// Error-atomic: front and back cursors remain unchanged on collision (err_out_of_memory) or invalid arguments.
pub fn (mut a DoubleArena) alloc_back_bytes(size u64, align u64) !memory.MutView[u8] {
	if !a.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized double arena')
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
	rem := a.back - a.front
	if size > rem {
		return errors.new_literal(err_out_of_memory, .limit_exceeded, 'double arena capacity exhausted')
	}
	base_addr := a.buf.address() or {
		unsafe { err.free() }
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized double arena buffer')
	}
	front_addr := memory.checked_add_u64(base_addr, a.front) or {
		unsafe { err.free() }
		return errors.new_literal(err_overflow, .invalid_input, 'front cursor address overflow')
	}
	back_addr := memory.checked_add_u64(base_addr, a.back) or {
		unsafe { err.free() }
		return errors.new_literal(err_overflow, .invalid_input, 'back cursor address overflow')
	}
	// Guaranteed size <= back_addr - front_addr <= back_addr, so raw_start cannot underflow.
	raw_start := back_addr - size
	aligned_addr := memory.align_down(raw_start, align) or {
		unsafe { err.free() }
		return errors.new_literal(err_invalid_alignment, .invalid_input, 'invalid allocation alignment')
	}
	if aligned_addr < front_addr {
		return errors.new_literal(err_out_of_memory, .limit_exceeded, 'double arena front/back collision')
	}
	new_back := aligned_addr - base_addr
	view := unsafe { memory.unsafe_mut_view_from_ptr[u8](voidptr(aligned_addr), int(size), align)! }
	unsafe { vmemset(voidptr(aligned_addr), 0, int(size)) }
	a.back = new_back
	a.record_peak()
	return view
}

// alloc_back_slice bump-allocates count > 0 zeroed elements of T downward from the back cursor.
// Error-atomic: cursors remain unchanged on failure.
pub fn (mut a DoubleArena) alloc_back_slice[T](count int, align u64) !memory.MutView[T] {
	if !a.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized double arena')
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
	rem := a.back - a.front
	if byte_len > rem {
		return errors.new_literal(err_out_of_memory, .limit_exceeded, 'double arena capacity exhausted')
	}
	base_addr := a.buf.address() or {
		unsafe { err.free() }
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized double arena buffer')
	}
	front_addr := memory.checked_add_u64(base_addr, a.front) or {
		unsafe { err.free() }
		return errors.new_literal(err_overflow, .invalid_input, 'front cursor address overflow')
	}
	back_addr := memory.checked_add_u64(base_addr, a.back) or {
		unsafe { err.free() }
		return errors.new_literal(err_overflow, .invalid_input, 'back cursor address overflow')
	}
	raw_start := back_addr - byte_len
	aligned_addr := memory.align_down(raw_start, align) or {
		unsafe { err.free() }
		return errors.new_literal(err_invalid_alignment, .invalid_input, 'invalid slice alignment')
	}
	if aligned_addr < front_addr {
		return errors.new_literal(err_out_of_memory, .limit_exceeded, 'double arena front/back collision')
	}
	new_back := aligned_addr - base_addr
	view := unsafe { memory.unsafe_mut_view_from_ptr[T](voidptr(aligned_addr), count, align)! }
	if byte_len > 0 {
		unsafe { vmemset(voidptr(aligned_addr), 0, int(byte_len)) }
	}
	a.back = new_back
	a.record_peak()
	return view
}

// mark_front pushes a zero-allocation checkpoint onto the bounded front mark stack.
pub fn (mut a DoubleArena) mark_front() !FrontMark {
	if !a.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized double arena')
	}
	if a.front_marks.len >= a.max_mark_depth {
		return errors.new_literal(err_mark_depth_exceeded, .limit_exceeded, 'double arena front mark depth exceeded')
	}
	if a.front_next_seq == max_u64 {
		return errors.new_literal(err_overflow, .invalid_input, 'double arena front mark sequence overflow')
	}
	seq := a.front_next_seq
	a.front_next_seq++
	depth := a.front_marks.len
	a.front_marks << MarkSlot{
		offset: a.front
		seq:    seq
	}
	return FrontMark{
		arena_id: a.id
		gen:      a.front_gen
		depth:    depth
		seq:      seq
		off:      a.front
		valid:    true
	}
}

// mark_back pushes a zero-allocation checkpoint onto the bounded back mark stack.
pub fn (mut a DoubleArena) mark_back() !BackMark {
	if !a.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized double arena')
	}
	if a.back_marks.len >= a.max_mark_depth {
		return errors.new_literal(err_mark_depth_exceeded, .limit_exceeded, 'double arena back mark depth exceeded')
	}
	if a.back_next_seq == max_u64 {
		return errors.new_literal(err_overflow, .invalid_input, 'double arena back mark sequence overflow')
	}
	seq := a.back_next_seq
	a.back_next_seq++
	depth := a.back_marks.len
	a.back_marks << MarkSlot{
		offset: a.back
		seq:    seq
	}
	return BackMark{
		arena_id: a.id
		gen:      a.back_gen
		depth:    depth
		seq:      seq
		off:      a.back
		valid:    true
	}
}

// reset_front_to rewinds only the front cursor to m, consuming m and descendant front marks while
// preserving ancestor front marks and leaving the back cursor and all BackMarks untouched.
pub fn (mut a DoubleArena) reset_front_to(m FrontMark) ! {
	if !a.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized double arena')
	}
	if !m.valid || m.arena_id != a.id || m.gen != a.front_gen || m.depth < 0
		|| m.depth >= a.front_marks.len || a.front_marks[m.depth].seq != m.seq
		|| a.front_marks[m.depth].offset != m.off || m.off > a.front {
		return errors.new_literal(err_invalid_mark, .conflict, 'invalid or stale front mark')
	}
	if a.zero_on_reset && a.front > m.off {
		base_addr := a.buf.address() or {
			unsafe { err.free() }
			return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized double arena buffer')
		}
		zeroize_raw_bytes(unsafe { &u8(voidptr(base_addr + m.off)) }, a.front - m.off)
	}
	unsafe { a.front_marks.trim(m.depth) }
	a.front = m.off
}

// reset_back_to rewinds only the back cursor to m, consuming m and descendant back marks while
// preserving ancestor back marks and leaving the front cursor and all FrontMarks untouched.
pub fn (mut a DoubleArena) reset_back_to(m BackMark) ! {
	if !a.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized double arena')
	}
	if !m.valid || m.arena_id != a.id || m.gen != a.back_gen || m.depth < 0
		|| m.depth >= a.back_marks.len || a.back_marks[m.depth].seq != m.seq
		|| a.back_marks[m.depth].offset != m.off || m.off < a.back || m.off > a.cap_bytes {
		return errors.new_literal(err_invalid_mark, .conflict, 'invalid or stale back mark')
	}
	if a.zero_on_reset && m.off > a.back {
		base_addr := a.buf.address() or {
			unsafe { err.free() }
			return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized double arena buffer')
		}
		zeroize_raw_bytes(unsafe { &u8(voidptr(base_addr + a.back)) }, m.off - a.back)
	}
	unsafe { a.back_marks.trim(m.depth) }
	a.back = m.off
}

// reset_front rewinds only the front cursor to 0, invalidating all FrontMarks while keeping
// back allocations and BackMarks intact.
pub fn (mut a DoubleArena) reset_front() ! {
	if !a.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized double arena')
	}
	if a.front_gen == max_u64 {
		return errors.new_literal(err_overflow, .invalid_input, 'double arena front generation overflow')
	}
	if a.zero_on_reset && a.front > 0 {
		base_addr := a.buf.address() or {
			unsafe { err.free() }
			return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized double arena buffer')
		}
		zeroize_raw_bytes(unsafe { &u8(voidptr(base_addr)) }, a.front)
	}
	a.front = 0
	a.front_marks.clear()
	a.front_gen++
}

// reset_back rewinds only the back cursor to capacity, invalidating all BackMarks while keeping
// front allocations and FrontMarks intact.
pub fn (mut a DoubleArena) reset_back() ! {
	if !a.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized double arena')
	}
	if a.back_gen == max_u64 {
		return errors.new_literal(err_overflow, .invalid_input, 'double arena back generation overflow')
	}
	if a.zero_on_reset && a.back < a.cap_bytes {
		base_addr := a.buf.address() or {
			unsafe { err.free() }
			return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized double arena buffer')
		}
		zeroize_raw_bytes(unsafe { &u8(voidptr(base_addr + a.back)) }, a.cap_bytes - a.back)
	}
	a.back = a.cap_bytes
	a.back_marks.clear()
	a.back_gen++
}

// reset rewinds both front and back cursors, invalidating all FrontMarks and BackMarks.
pub fn (mut a DoubleArena) reset() ! {
	if !a.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized double arena')
	}
	if a.front_gen == max_u64 || a.back_gen == max_u64 {
		return errors.new_literal(err_overflow, .invalid_input, 'double arena generation overflow')
	}
	if a.zero_on_reset {
		base_addr := a.buf.address() or {
			unsafe { err.free() }
			return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized double arena buffer')
		}
		if a.front > 0 {
			zeroize_raw_bytes(unsafe { &u8(voidptr(base_addr)) }, a.front)
		}
		if a.back < a.cap_bytes {
			zeroize_raw_bytes(unsafe { &u8(voidptr(base_addr + a.back)) }, a.cap_bytes - a.back)
		}
	}
	a.front = 0
	a.back = a.cap_bytes
	a.front_marks.clear()
	a.back_marks.clear()
	a.front_gen++
	a.back_gen++
}

// front_used_bytes returns bytes currently committed from the front end (0 if invalid).
pub fn (a &DoubleArena) front_used_bytes() u64 {
	return if a.valid { a.front } else { 0 }
}

// back_used_bytes returns bytes currently committed from the back end (0 if invalid).
pub fn (a &DoubleArena) back_used_bytes() u64 {
	return if a.valid && a.cap_bytes >= a.back { a.cap_bytes - a.back } else { 0 }
}

// used_bytes returns front_used_bytes() + back_used_bytes() (0 if invalid).
pub fn (a &DoubleArena) used_bytes() u64 {
	return if a.valid && a.cap_bytes >= a.back { a.front + (a.cap_bytes - a.back) } else { 0 }
}

// peak_used_bytes returns the high-water total used bytes observed across all reset cycles.
pub fn (a &DoubleArena) peak_used_bytes() u64 {
	return if a.valid { a.peak_used } else { 0 }
}

// capacity_bytes returns the total backing capacity ceiling in bytes (0 if invalid).
pub fn (a &DoubleArena) capacity_bytes() u64 {
	return if a.valid { a.cap_bytes } else { 0 }
}

// remaining_bytes returns the free interval size back - front (0 if invalid).
pub fn (a &DoubleArena) remaining_bytes() u64 {
	return if a.valid && a.back >= a.front { a.back - a.front } else { 0 }
}

// front_mark_depth returns the number of active checkpoints on the front mark stack.
pub fn (a &DoubleArena) front_mark_depth() int {
	return if a.valid { a.front_marks.len } else { 0 }
}

// back_mark_depth returns the number of active checkpoints on the back mark stack.
pub fn (a &DoubleArena) back_mark_depth() int {
	return if a.valid { a.back_marks.len } else { 0 }
}

// front_generation returns the monotonic front reset generation counter.
pub fn (a &DoubleArena) front_generation() u64 {
	return if a.valid { a.front_gen } else { 0 }
}

// back_generation returns the monotonic back reset generation counter.
pub fn (a &DoubleArena) back_generation() u64 {
	return if a.valid { a.back_gen } else { 0 }
}

// owns_front_ptr reports whether ptr lies within the live front range [base, base + front).
pub fn (a &DoubleArena) owns_front_ptr(ptr voidptr) bool {
	if !a.valid || ptr == unsafe { nil } || a.front == 0 {
		return false
	}
	base := a.buf.address() or {
		unsafe { err.free() }
		return false
	}
	p := u64(ptr)
	return p >= base && p - base < a.front
}

// owns_back_ptr reports whether ptr lies within the live back range [base + back, base + capacity).
pub fn (a &DoubleArena) owns_back_ptr(ptr voidptr) bool {
	if !a.valid || ptr == unsafe { nil } || a.back >= a.cap_bytes {
		return false
	}
	base := a.buf.address() or {
		unsafe { err.free() }
		return false
	}
	p := u64(ptr)
	if p < base {
		return false
	}
	off := p - base
	return off >= a.back && off < a.cap_bytes
}

// owns_ptr reports whether ptr lies within either the live front or live back range.
pub fn (a &DoubleArena) owns_ptr(ptr voidptr) bool {
	return a.owns_front_ptr(ptr) || a.owns_back_ptr(ptr)
}

// is_valid reports whether a owns live backing memory.
pub fn (a &DoubleArena) is_valid() bool {
	return a.valid
}

// destroy releases the backing buffer, both mark stacks, and optional budget lease idempotently under -gc none.
pub fn (mut a DoubleArena) destroy() {
	a.buf.destroy()
	if a.front_marks.cap > 0 {
		unsafe { a.front_marks.free() }
	}
	if a.back_marks.cap > 0 {
		unsafe { a.back_marks.free() }
	}
	a = DoubleArena{}
}
