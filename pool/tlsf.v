module pool

import memory
import sync.stdatomic
import base.errors
import base.resources

// Minimum block alignment and minimum total block size (including 16-byte header) for TlsfAllocator.
pub const tlsf_min_align = u64(16)
pub const tlsf_min_block_size = u64(32)

const tlsf_header_size = u64(16)
const tlsf_align_log2 = u32(4)
const tlsf_sl_log2 = u32(5)
const tlsf_sl_count = 32
const tlsf_fl_index_shift = u32(9)
const tlsf_small_block_size = u64(512)
const tlsf_fl_count = 32
const tlsf_max_capacity = (u64(1) << 40) - 16
const tlsf_nil = max_u64
const tlsf_flag_free = u64(1)
const tlsf_flag_prev_free = u64(2)
const tlsf_flag_last = u64(4)
const tlsf_size_mask = ~u64(15)
const tlsf_exact_scan_limit = 4

struct TlsfIdCounter {
mut:
	next u64 = 1
}

const tlsf_id_counter = TlsfIdCounter{}

fn next_tlsf_id() !u64 {
	ptr := unsafe { &u64(&tlsf_id_counter.next) }
	for {
		cur := stdatomic.load_u64(ptr)
		if cur == max_u64 {
			return errors.new_literal(err_overflow, .invalid_input, 'tlsf allocator id overflow')
		}
		if stdatomic.compare_and_swap_u64(ptr, cur, cur + 1) {
			return cur
		}
	}
	return 0
}

@[inline]
fn tlsf_ctz_u32(x_in u32) int {
	mut x := x_in
	mut n := 0
	if (x & 0x0000_FFFF) == 0 {
		n += 16
		x >>= 16
	}
	if (x & 0x0000_00FF) == 0 {
		n += 8
		x >>= 8
	}
	if (x & 0x0000_000F) == 0 {
		n += 4
		x >>= 4
	}
	if (x & 0x0000_0003) == 0 {
		n += 2
		x >>= 2
	}
	if (x & 0x0000_0001) == 0 {
		n += 1
	}
	return n
}

@[inline]
fn tlsf_fls_u64(x_in u64) u32 {
	mut x := x_in
	mut n := u32(0)
	if (x & 0xFFFF_FFFF_0000_0000) != 0 {
		n += 32
		x >>= 32
	}
	if (x & 0x0000_0000_FFFF_0000) != 0 {
		n += 16
		x >>= 16
	}
	if (x & 0x0000_0000_0000_FF00) != 0 {
		n += 8
		x >>= 8
	}
	if (x & 0x0000_0000_0000_00F0) != 0 {
		n += 4
		x >>= 4
	}
	if (x & 0x0000_0000_0000_000C) != 0 {
		n += 2
		x >>= 2
	}
	if (x & 0x0000_0000_0000_0002) != 0 {
		n += 1
	}
	return n
}

@[inline]
fn tlsf_mapping_insert(bsize u64) (int, int) {
	if bsize < tlsf_small_block_size {
		return 0, int(bsize >> tlsf_align_log2)
	}
	msb := tlsf_fls_u64(bsize)
	sl := int((bsize >> u64(msb - tlsf_sl_log2)) & u64(tlsf_sl_count - 1))
	fl := int(msb - tlsf_fl_index_shift + 1)
	return fl, sl
}

@[inline]
fn tlsf_mapping_search(need u64) (int, int, bool) {
	mut sz := need
	if sz >= tlsf_small_block_size {
		round := (u64(1) << u64(tlsf_fls_u64(sz) - tlsf_sl_log2)) - 1
		if sz > max_u64 - round {
			return 0, 0, false
		}
		sz += round
	}
	fl, sl := tlsf_mapping_insert(sz)
	if fl >= tlsf_fl_count {
		return 0, 0, false
	}
	return fl, sl, true
}

// TlsfConfig explicitly configures a fixed-backing-buffer Two-Level Segregated Fit allocator.
// Zero value fails closed. Requires capacity >= 32 and a multiple of 16, power-of-two
// base_alignment >= 16 and <= memory.max_alignment, and max_allocations > 0.
pub struct TlsfConfig {
pub:
	capacity        u64
	base_alignment  u64
	max_allocations int
	zero_on_release bool
}

// validate checks explicit capacity, alignment, and handle-table bounds.
pub fn (c TlsfConfig) validate() ! {
	if c.capacity < tlsf_min_block_size || (c.capacity % tlsf_min_align) != 0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'tlsf capacity must be >= 32 and a multiple of 16')
	}
	if c.capacity > u64(max_int) || c.capacity > tlsf_max_capacity {
		return errors.new_literal(err_overflow, .invalid_input, 'tlsf capacity exceeds supported bound')
	}
	if !memory.is_power_of_two(c.base_alignment) || c.base_alignment < tlsf_min_align
		|| c.base_alignment > memory.max_alignment {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid tlsf base_alignment')
	}
	if c.max_allocations <= 0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'tlsf max_allocations must be positive')
	}
	if !check_pool_meta_cap(c.max_allocations, u64(sizeof(TlsfSlot)))
		|| !check_pool_meta_cap(c.max_allocations, u64(sizeof(int))) {
		return errors.new_literal(err_overflow, .invalid_input, 'tlsf handle metadata exceeds max_int')
	}
}

// TlsfHandle is a generation-checked opaque value handle bound to one TlsfAllocator instance.
// Zero value TlsfHandle{} is invalid (is_valid() == false).
pub struct TlsfHandle {
	alloc_id u64
	slot     int
	gen      u64
	valid    bool
}

// is_valid reports whether h was issued by TlsfAllocator.alloc().
pub fn (h TlsfHandle) is_valid() bool {
	return h.valid
}

// slot_index returns the handle-table index carried by h (-1 if invalid).
pub fn (h TlsfHandle) slot_index() int {
	return if h.valid { h.slot } else { -1 }
}

// generation returns the monotonic slot generation carried by h (0 if invalid).
pub fn (h TlsfHandle) generation() u64 {
	return if h.valid { h.gen } else { 0 }
}

// TlsfReallocOutcome distinguishes an in-place resize from a non-error inability to grow in place.
pub enum TlsfReallocOutcome {
	resized
	insufficient_space
}

// TlsfStats is a point-in-time occupancy and fragmentation snapshot of TlsfAllocator.
// Conservation invariants: used_block_bytes + free_bytes == capacity_bytes,
// live_bytes <= used_block_bytes, largest_free_block <= free_bytes.
pub struct TlsfStats {
pub:
	capacity_bytes        u64
	live_bytes            u64
	used_block_bytes      u64
	free_bytes            u64
	peak_live_bytes       u64
	peak_used_block_bytes u64
	live_allocations      int
	max_allocations       int
	free_blocks           int
	largest_free_block    u64
}

// external_fragmentation_ppm returns external fragmentation in integer parts-per-million [0, 1_000_000].
// Returns 0 when free_bytes == 0 or all free memory is a single contiguous block.
pub fn (s TlsfStats) external_fragmentation_ppm() u64 {
	if s.free_bytes == 0 || s.largest_free_block >= s.free_bytes {
		return 0
	}
	if s.largest_free_block == 0 {
		return 1_000_000
	}
	diff := s.free_bytes - s.largest_free_block
	if diff <= max_u64 / 1_000_000 {
		return (diff * 1_000_000) / s.free_bytes
	}
	scale := u64(1_000_000)
	den := s.free_bytes
	mut q := u64(0)
	mut r := u64(0)
	for bit := 19; bit >= 0; bit-- {
		if r >= den - r {
			r = r - (den - r)
			q = (q << 1) | 1
		} else {
			r = r + r
			q <<= 1
		}
		if ((scale >> u64(bit)) & 1) != 0 {
			if r >= den - diff {
				r = r - (den - diff)
				q++
			} else {
				r += diff
			}
		}
	}
	return q
}

struct TlsfSlot {
mut:
	block_off   u64
	payload_off u64
	req_size    u64
	align       u64
	gen         u64
	live        bool
}

// TlsfAllocator is a single-owner, thread-confined O(1) Two-Level Segregated Fit variable-size
// allocator over a fixed aligned backing buffer.
// Supports arbitrary positive sizes and power-of-two alignments, immediate left+right physical
// coalescing via boundary tags, O(1) realloc_in_place, and unforgeable generation-checked handles.
// Call destroy() idempotently under -gc none.
pub struct TlsfAllocator {
mut:
	id                    u64
	buf                   memory.AlignedBuffer[u8]
	base_addr             u64
	pool_size             u64
	fl_bitmap             u32
	sl_bitmap             []u32
	free_heads            []u64
	slots                 []TlsfSlot
	free_slots            []int
	free_slot_top         int
	live_bytes            u64
	used_block_bytes      u64
	free_bytes            u64
	peak_live_bytes       u64
	peak_used_block_bytes u64
	live_count            int
	free_block_count      int
	zero_on_release       bool
	valid                 bool
}

fn init_tlsf_from_buf(id u64, mut buf memory.AlignedBuffer[u8], cfg TlsfConfig) !TlsfAllocator {
	base_addr := buf.address()!
	sl_bitmap := []u32{len: tlsf_fl_count, cap: tlsf_fl_count}
	free_heads := []u64{len: tlsf_fl_count * tlsf_sl_count, cap: tlsf_fl_count * tlsf_sl_count, init: tlsf_nil}
	mut slots := []TlsfSlot{len: cfg.max_allocations, cap: cfg.max_allocations}
	for i := 0; i < cfg.max_allocations; i++ {
		slots[i].gen = 1
	}
	mut free_slots := []int{len: cfg.max_allocations, cap: cfg.max_allocations}
	for i := 0; i < cfg.max_allocations; i++ {
		free_slots[i] = cfg.max_allocations - 1 - i
	}
	mut alloc := TlsfAllocator{
		id:                    id
		buf:                   *buf
		base_addr:             base_addr
		pool_size:             cfg.capacity
		fl_bitmap:             0
		sl_bitmap:             sl_bitmap
		free_heads:            free_heads
		slots:                 slots
		free_slots:            free_slots
		free_slot_top:         cfg.max_allocations
		live_bytes:            0
		used_block_bytes:      0
		free_bytes:            cfg.capacity
		peak_live_bytes:       0
		peak_used_block_bytes: 0
		live_count:            0
		free_block_count:      0
		zero_on_release:       cfg.zero_on_release
		valid:                 true
	}
	// Ownership of buf transferred into alloc.
	buf = memory.AlignedBuffer[u8]{}
	alloc.insert_free_block(0, cfg.capacity, true)
	return alloc
}

// new_tlsf constructs a bounded TlsfAllocator from explicit TlsfConfig.
pub fn new_tlsf(cfg TlsfConfig) !TlsfAllocator {
	cfg.validate()!
	id := next_tlsf_id()!
	mut buf := memory.aligned[u8](int(cfg.capacity), cfg.base_alignment) or {
		code := err.code()
		errors.destroy_error(err)
		if code == memory.err_overflow {
			return errors.new_literal(err_overflow, .invalid_input, 'tlsf buffer overflow')
		}
		return errors.new_literal(err_allocation_failed, .unavailable, 'tlsf backing allocation failed')
	}
	mut ok := false
	defer {
		if !ok {
			buf.destroy()
		}
	}
	alloc := init_tlsf_from_buf(id, mut buf, cfg)!
	ok = true
	return alloc
}

// new_tlsf_with_budget constructs a bounded TlsfAllocator reserving its backing bytes from budget.
pub fn new_tlsf_with_budget(cfg TlsfConfig, mut budget resources.Budget) !TlsfAllocator {
	cfg.validate()!
	id := next_tlsf_id()!
	mut buf := memory.aligned_with_budget[u8](int(cfg.capacity), cfg.base_alignment, mut budget) or {
		code := err.code()
		errors.destroy_error(err)
		if code == resources.err_limit_exceeded {
			return errors.new_literal(err_budget_exceeded, .limit_exceeded, 'budget denied tlsf allocation')
		}
		if code == resources.err_closed {
			return errors.new_literal(err_closed, .closed, 'budget is closed')
		}
		if code == memory.err_overflow || code == resources.err_overflow {
			return errors.new_literal(err_overflow, .invalid_input, 'tlsf buffer overflow')
		}
		if code == memory.err_uninitialized || code == resources.err_uninitialized {
			return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized budget')
		}
		if code == memory.err_invalid_size || code == memory.err_invalid_alignment {
			return errors.new_literal(err_invalid_config, .invalid_input, 'invalid tlsf budget config')
		}
		return errors.new_literal(err_allocation_failed, .unavailable, 'tlsf backing allocation failed')
	}
	mut ok := false
	defer {
		if !ok {
			buf.destroy()
		}
	}
	alloc := init_tlsf_from_buf(id, mut buf, cfg)!
	ok = true
	return alloc
}

@[inline]
fn (t &TlsfAllocator) read_u64(off u64) u64 {
	return unsafe { *(&u64(voidptr(t.base_addr + off))) }
}

@[inline]
fn (mut t TlsfAllocator) write_u64(off u64, val u64) {
	unsafe {
		*(&u64(voidptr(t.base_addr + off))) = val
	}
}

@[inline]
fn (t &TlsfAllocator) sl_get(fl int) u32 {
	return unsafe { (&u32(t.sl_bitmap.data))[fl] }
}

@[inline]
fn (mut t TlsfAllocator) sl_set(fl int, val u32) {
	unsafe {
		mut p := &u32(t.sl_bitmap.data)
		p[fl] = val
	}
}

@[inline]
fn (t &TlsfAllocator) head_get(bin int) u64 {
	return unsafe { (&u64(t.free_heads.data))[bin] }
}

@[inline]
fn (mut t TlsfAllocator) head_set(bin int, val u64) {
	unsafe {
		mut p := &u64(t.free_heads.data)
		p[bin] = val
	}
}

@[inline]
fn (t &TlsfAllocator) slot_get(idx int) TlsfSlot {
	return unsafe { (&TlsfSlot(t.slots.data))[idx] }
}

@[inline]
fn (mut t TlsfAllocator) slot_ptr(idx int) &TlsfSlot {
	return unsafe { &(&TlsfSlot(t.slots.data))[idx] }
}

@[inline]
fn (t &TlsfAllocator) free_slot_get(idx int) int {
	return unsafe { (&int(t.free_slots.data))[idx] }
}

@[inline]
fn (mut t TlsfAllocator) free_slot_set(idx int, val int) {
	unsafe {
		mut p := &int(t.free_slots.data)
		p[idx] = val
	}
}

@[inline]
fn (mut t TlsfAllocator) insert_free_block(off u64, bsize u64, is_last bool) {
	mut flags := bsize | tlsf_flag_free
	if is_last {
		flags |= tlsf_flag_last
	}
	t.write_u64(off, flags)
	t.write_u64(off + bsize - 8, bsize)
	if !is_last {
		right_off := off + bsize
		t.write_u64(right_off, t.read_u64(right_off) | tlsf_flag_prev_free)
	}
	fl, sl := tlsf_mapping_insert(bsize)
	bin := fl * tlsf_sl_count + sl
	head := t.head_get(bin)
	t.write_u64(off + 8, head)
	t.write_u64(off + 16, tlsf_nil)
	if head != tlsf_nil {
		t.write_u64(head + 16, off)
	}
	t.head_set(bin, off)
	t.fl_bitmap |= u32(1) << u32(fl)
	t.sl_set(fl, t.sl_get(fl) | (u32(1) << u32(sl)))
	t.free_block_count++
}

@[inline]
fn (mut t TlsfAllocator) remove_free_block(off u64, bsize u64) {
	fl, sl := tlsf_mapping_insert(bsize)
	bin := fl * tlsf_sl_count + sl
	next := t.read_u64(off + 8)
	prev := t.read_u64(off + 16)
	if next != tlsf_nil {
		t.write_u64(next + 16, prev)
	}
	if prev != tlsf_nil {
		t.write_u64(prev + 8, next)
	} else {
		t.head_set(bin, next)
		if next == tlsf_nil {
			new_sl := t.sl_get(fl) & ~(u32(1) << u32(sl))
			t.sl_set(fl, new_sl)
			if new_sl == 0 {
				t.fl_bitmap &= ~(u32(1) << u32(fl))
			}
		}
	}
	t.free_block_count--
}

@[inline]
fn (mut t TlsfAllocator) write_used_header(off u64, bsize u64, is_last bool, prev_free bool) {
	mut flags := bsize
	if is_last {
		flags |= tlsf_flag_last
	}
	if prev_free {
		flags |= tlsf_flag_prev_free
	}
	t.write_u64(off, flags)
	t.write_u64(off + 8, 0)
	if !is_last {
		right_off := off + bsize
		t.write_u64(right_off, t.read_u64(right_off) & ~tlsf_flag_prev_free)
	}
}

@[inline]
fn (t &TlsfAllocator) find_free_block(need u64) (u64, u64, bool) {
	fl_s, sl_s, ok_map := tlsf_mapping_search(need)
	if ok_map {
		sl_map := t.sl_get(fl_s) & (~u32(0) << u32(sl_s))
		if sl_map != 0 {
			found_sl := tlsf_ctz_u32(sl_map)
			off := t.head_get(fl_s * tlsf_sl_count + found_sl)
			return off, t.read_u64(off) & tlsf_size_mask, true
		}
		if fl_s + 1 < tlsf_fl_count {
			fl_map := t.fl_bitmap & (~u32(0) << u32(fl_s + 1))
			if fl_map != 0 {
				found_fl := tlsf_ctz_u32(fl_map)
				found_sl := tlsf_ctz_u32(t.sl_get(found_fl))
				off := t.head_get(found_fl * tlsf_sl_count + found_sl)
				return off, t.read_u64(off) & tlsf_size_mask, true
			}
		}
	}
	// Bounded O(1) exact-bin fallback (at most tlsf_exact_scan_limit nodes) when higher classes are empty.
	fl_o, sl_o := tlsf_mapping_insert(need)
	if fl_o < tlsf_fl_count && (t.sl_get(fl_o) & (u32(1) << u32(sl_o))) != 0 {
		mut cur := t.head_get(fl_o * tlsf_sl_count + sl_o)
		for steps := 0; cur != tlsf_nil && steps < tlsf_exact_scan_limit; steps++ {
			csz := t.read_u64(cur) & tlsf_size_mask
			if csz >= need {
				return cur, csz, true
			}
			cur = t.read_u64(cur + 8)
		}
	}
	return tlsf_nil, 0, false
}

// find_overaligned_exact performs a strictly bounded O(1) probe across non-empty bins >= min_need
// to catch free blocks whose actual alignment padding fits even when block_size < payload + align.
fn (t &TlsfAllocator) find_overaligned_exact(min_need u64, aligned_payload u64, align u64) (u64, u64, bool) {
	mut fl, mut sl := tlsf_mapping_insert(min_need)
	mut probed := 0
	for fl < tlsf_fl_count && probed < tlsf_exact_scan_limit {
		sl_map := t.sl_get(fl) & (~u32(0) << u32(sl))
		if sl_map != 0 {
			found_sl := tlsf_ctz_u32(sl_map)
			mut cur := t.head_get(fl * tlsf_sl_count + found_sl)
			for cur != tlsf_nil && probed < tlsf_exact_scan_limit {
				probed++
				csz := t.read_u64(cur) & tlsf_size_mask
				if csz >= min_need {
					min_paddr := t.base_addr + cur + tlsf_header_size
					mask := align - 1
					if min_paddr <= max_u64 - mask {
						paddr := (min_paddr + mask) & ~mask
						lead_gap := paddr - min_paddr
						if tlsf_header_size + lead_gap + aligned_payload <= csz {
							return cur, csz, true
						}
					}
				}
				cur = t.read_u64(cur + 8)
			}
			if found_sl + 1 < tlsf_sl_count {
				sl = found_sl + 1
				continue
			}
		}
		if fl + 1 >= tlsf_fl_count {
			break
		}
		fl_map := t.fl_bitmap & (~u32(0) << u32(fl + 1))
		if fl_map == 0 {
			break
		}
		fl = tlsf_ctz_u32(fl_map)
		sl = 0
	}
	return tlsf_nil, 0, false
}

@[inline]
fn (t &TlsfAllocator) is_handle_live(h TlsfHandle) bool {
	if !t.valid || !h.valid || h.alloc_id != t.id || h.slot < 0 || h.slot >= t.slots.len {
		return false
	}
	sl := t.slot_get(h.slot)
	return sl.live && sl.gen == h.gen
}

// alloc reserves size > 0 bytes aligned to power-of-two align in O(1) via TLSF segregated bitmaps.
// Error-atomic: allocator state and stats are unchanged on invalid inputs or exhaustion.
pub fn (mut t TlsfAllocator) alloc(size u64, align u64) !TlsfHandle {
	if !t.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized tlsf allocator')
	}
	if size == 0 {
		return errors.new_literal(err_invalid_size, .invalid_input, 'allocation size must be positive')
	}
	if size > u64(max_int) {
		return errors.new_literal(err_overflow, .invalid_input, 'allocation size exceeds max_int')
	}
	if !memory.is_power_of_two(align) || align > memory.max_alignment {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid allocation alignment')
	}
	if t.free_slot_top == 0 {
		return errors.new_literal(err_exhausted, .limit_exceeded, 'tlsf handle capacity exhausted')
	}
	// Guaranteed overflow-free because 0 < size <= max_int and align <= max_alignment (1 MiB).
	aligned_payload := (size + (tlsf_min_align - 1)) & ~(tlsf_min_align - 1)
	min_need := tlsf_header_size + aligned_payload
	if min_need > t.pool_size {
		return errors.new_literal(err_exhausted, .limit_exceeded, 'tlsf allocator capacity exhausted')
	}
	search_need := if align <= tlsf_min_align {
		min_need
	} else {
		aligned_payload + align
	}

	mut raw_off, mut raw_size, mut found := if search_need <= t.pool_size {
		t.find_free_block(search_need)
	} else {
		tlsf_nil, u64(0), false
	}
	if !found && align > tlsf_min_align {
		raw_off, raw_size, found = t.find_overaligned_exact(min_need, aligned_payload, align)
	}
	if !found {
		return errors.new_literal(err_exhausted, .limit_exceeded, 'tlsf allocator capacity exhausted')
	}
	orig_hdr := t.read_u64(raw_off)
	orig_is_last := (orig_hdr & tlsf_flag_last) != 0
	t.remove_free_block(raw_off, raw_size)

	mut alloc_off := raw_off
	mut alloc_size := raw_size
	mut payload_off := raw_off + tlsf_header_size
	mut prev_free := false

	if align > tlsf_min_align {
		min_paddr := t.base_addr + raw_off + tlsf_header_size
		paddr := memory.align_up(min_paddr, align) or {
			errors.destroy_error(err)
			t.insert_free_block(raw_off, raw_size, orig_is_last)
			return errors.new_literal(err_overflow, .invalid_input, 'aligned address overflow')
		}
		lead_gap := paddr - min_paddr
		if lead_gap >= tlsf_min_block_size {
			// Split leading free block [raw_off, raw_off + lead_gap).
			t.insert_free_block(raw_off, lead_gap, false)
			alloc_off = raw_off + lead_gap
			alloc_size = raw_size - lead_gap
			payload_off = alloc_off + tlsf_header_size
			prev_free = true
		} else {
			// Small 16-byte gap stays absorbed inside the block; payload starts at exact aligned address.
			payload_off = paddr - t.base_addr
		}
	}

	used_need := (payload_off - alloc_off) + aligned_payload
	mut is_last := orig_is_last
	if alloc_size - used_need >= tlsf_min_block_size {
		rem_off := alloc_off + used_need
		rem_size := alloc_size - used_need
		alloc_size = used_need
		is_last = false
		t.write_used_header(alloc_off, alloc_size, false, prev_free)
		t.insert_free_block(rem_off, rem_size, orig_is_last)
	} else {
		t.write_used_header(alloc_off, alloc_size, is_last, prev_free)
	}

	if t.zero_on_release {
		unsafe { vmemset(voidptr(t.base_addr + payload_off), 0, int(size)) }
	}

	t.free_slot_top--
	slot_idx := t.free_slot_get(t.free_slot_top)
	mut sp := t.slot_ptr(slot_idx)
	gen := sp.gen
	sp.block_off = alloc_off
	sp.payload_off = payload_off
	sp.req_size = size
	sp.align = align
	sp.live = true
	t.live_bytes += size
	t.used_block_bytes += alloc_size
	t.free_bytes -= alloc_size
	t.live_count++
	if t.live_bytes > t.peak_live_bytes {
		t.peak_live_bytes = t.live_bytes
	}
	if t.used_block_bytes > t.peak_used_block_bytes {
		t.peak_used_block_bytes = t.used_block_bytes
	}
	return TlsfHandle{
		alloc_id: t.id
		slot:     slot_idx
		gen:      gen
		valid:    true
	}
}

// release frees h in O(1), immediately coalescing with free left and/or right physical neighbors.
// Fail-closed: rejects uninitialized allocator (err_uninitialized) and stale, double-freed, or
// cross-allocator handles (err_stale_handle) without mutating allocator state.
pub fn (mut t TlsfAllocator) release(mut h TlsfHandle) ! {
	if !t.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized tlsf allocator')
	}
	if !t.is_handle_live(h) {
		return errors.new_literal(err_stale_handle, .conflict, 'stale or foreign tlsf handle')
	}
	slot_idx := h.slot
	mut sp := t.slot_ptr(slot_idx)
	block_off := sp.block_off
	payload_off := sp.payload_off
	req_size := sp.req_size
	h = TlsfHandle{}

	sp.live = false
	// Permanently retire a handle slot if its u64 generation reaches max_u64 so a stale
	// TlsfHandle can never be resurrected even after 2^64-1 release cycles.
	if sp.gen < max_u64 {
		sp.gen++
		t.free_slot_set(t.free_slot_top, slot_idx)
		t.free_slot_top++
	}

	mut off := block_off
	hdr := t.read_u64(off)
	mut bsize := hdr & tlsf_size_mask
	mut is_last := (hdr & tlsf_flag_last) != 0
	prev_free := (hdr & tlsf_flag_prev_free) != 0

	t.live_bytes -= req_size
	t.used_block_bytes -= bsize
	t.free_bytes += bsize
	t.live_count--

	if t.zero_on_release {
		zeroize_raw_bytes(unsafe { &u8(voidptr(t.base_addr + payload_off)) }, req_size)
	}

	// Coalesce with left free physical neighbor via boundary tag footer.
	if prev_free {
		left_size := t.read_u64(off - 8)
		left_off := off - left_size
		t.remove_free_block(left_off, left_size)
		off = left_off
		bsize += left_size
	}

	// Coalesce with right free physical neighbor.
	if !is_last {
		right_off := off + bsize
		right_hdr := t.read_u64(right_off)
		if (right_hdr & tlsf_flag_free) != 0 {
			right_size := right_hdr & tlsf_size_mask
			right_last := (right_hdr & tlsf_flag_last) != 0
			t.remove_free_block(right_off, right_size)
			bsize += right_size
			is_last = right_last
		}
	}

	t.insert_free_block(off, bsize, is_last)
}

// realloc_in_place attempts to shrink or grow h to new_size > 0 without moving payload bytes.
// Returns .resized if resized in place, or .insufficient_space if adjacent free space is
// insufficient (leaving allocation and bytes completely unchanged).
pub fn (mut t TlsfAllocator) realloc_in_place(h TlsfHandle, new_size u64) !TlsfReallocOutcome {
	if !t.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized tlsf allocator')
	}
	if new_size == 0 {
		return errors.new_literal(err_invalid_size, .invalid_input, 'reallocation size must be positive')
	}
	if new_size > u64(max_int) {
		return errors.new_literal(err_overflow, .invalid_input, 'reallocation size exceeds max_int')
	}
	if !t.is_handle_live(h) {
		return errors.new_literal(err_stale_handle, .conflict, 'stale or foreign tlsf handle')
	}
	slot := t.slots[h.slot]
	off := slot.block_off
	hdr := t.read_u64(off)
	bsize := hdr & tlsf_size_mask
	is_last := (hdr & tlsf_flag_last) != 0
	prev_free := (hdr & tlsf_flag_prev_free) != 0

	head_off := slot.payload_off - off
	// Guaranteed overflow-free because 0 < new_size <= max_int and head_off <= 32.
	aligned_new := (new_size + (tlsf_min_align - 1)) & ~(tlsf_min_align - 1)
	new_need := head_off + aligned_new

	if new_need <= bsize {
		// Shrink or grow within current block footprint.
		if t.zero_on_release {
			if new_size < slot.req_size {
				zeroize_raw_bytes(unsafe { &u8(voidptr(t.base_addr + slot.payload_off + new_size)) },
					slot.req_size - new_size)
			} else if new_size > slot.req_size {
				unsafe {
					vmemset(voidptr(t.base_addr + slot.payload_off + slot.req_size), 0,
						int(new_size - slot.req_size))
				}
			}
		}
		if bsize - new_need >= tlsf_min_block_size {
			rem_off := off + new_need
			mut rem_size := bsize - new_need
			mut rem_last := is_last
			if !is_last {
				right_off := off + bsize
				right_hdr := t.read_u64(right_off)
				if (right_hdr & tlsf_flag_free) != 0 {
					right_size := right_hdr & tlsf_size_mask
					right_last := (right_hdr & tlsf_flag_last) != 0
					t.remove_free_block(right_off, right_size)
					rem_size += right_size
					rem_last = right_last
				}
			}
			split_freed := bsize - new_need
			t.write_used_header(off, new_need, false, prev_free)
			t.insert_free_block(rem_off, rem_size, rem_last)
			t.used_block_bytes -= split_freed
			t.free_bytes += split_freed
		}
		t.live_bytes = t.live_bytes - slot.req_size + new_size
		t.slots[h.slot].req_size = new_size
		if t.live_bytes > t.peak_live_bytes {
			t.peak_live_bytes = t.live_bytes
		}
		return .resized
	}

	// Attempt to grow in place into an immediately following free block.
	if is_last {
		return .insufficient_space
	}
	right_off := off + bsize
	right_hdr := t.read_u64(right_off)
	if (right_hdr & tlsf_flag_free) == 0 {
		return .insufficient_space
	}
	right_size := right_hdr & tlsf_size_mask
	combined := bsize + right_size
	if combined < new_need {
		return .insufficient_space
	}
	right_last := (right_hdr & tlsf_flag_last) != 0
	t.remove_free_block(right_off, right_size)
	mut new_bsize := combined
	if combined - new_need >= tlsf_min_block_size {
		rem_off := off + new_need
		rem_size := combined - new_need
		new_bsize = new_need
		t.write_used_header(off, new_bsize, false, prev_free)
		t.insert_free_block(rem_off, rem_size, right_last)
	} else {
		t.write_used_header(off, new_bsize, right_last, prev_free)
	}
	delta_block := new_bsize - bsize
	t.used_block_bytes += delta_block
	t.free_bytes -= delta_block
	if t.zero_on_release && new_size > slot.req_size {
		unsafe {
			vmemset(voidptr(t.base_addr + slot.payload_off + slot.req_size), 0, int(new_size - slot.req_size))
		}
	}
	t.live_bytes = t.live_bytes - slot.req_size + new_size
	t.slots[h.slot].req_size = new_size
	if t.live_bytes > t.peak_live_bytes {
		t.peak_live_bytes = t.live_bytes
	}
	if t.used_block_bytes > t.peak_used_block_bytes {
		t.peak_used_block_bytes = t.used_block_bytes
	}
	return .resized
}

// view returns a borrowed non-owning read-only View[u8] over [0, req_size) for live handle h.
// Invalidated immediately when h is freed, reallocated, or the allocator is destroyed.
pub fn (t &TlsfAllocator) view(h TlsfHandle) !memory.View[u8] {
	if !t.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized tlsf allocator')
	}
	if !t.is_handle_live(h) {
		return errors.new_literal(err_stale_handle, .conflict, 'stale or foreign tlsf handle')
	}
	slot := t.slots[h.slot]
	return unsafe {
		memory.unsafe_view_from_ptr[u8](voidptr(t.base_addr + slot.payload_off), int(slot.req_size),
			slot.align)!
	}
}

// mut_view returns a borrowed exclusive MutView[u8] over [0, req_size) for live handle h.
// Invalidated immediately when h is freed, reallocated, or the allocator is destroyed.
pub fn (mut t TlsfAllocator) mut_view(h TlsfHandle) !memory.MutView[u8] {
	if !t.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized tlsf allocator')
	}
	if !t.is_handle_live(h) {
		return errors.new_literal(err_stale_handle, .conflict, 'stale or foreign tlsf handle')
	}
	slot := t.slots[h.slot]
	return unsafe {
		memory.unsafe_mut_view_from_ptr[u8](voidptr(t.base_addr + slot.payload_off), int(slot.req_size),
			slot.align)!
	}
}

// read_into copies bytes from [offset, offset + dst.len) of live allocation h into dst.
pub fn (t &TlsfAllocator) read_into(h TlsfHandle, offset u64, mut dst []u8) !int {
	if !t.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized tlsf allocator')
	}
	if !t.is_handle_live(h) {
		return errors.new_literal(err_stale_handle, .conflict, 'stale or foreign tlsf handle')
	}
	slot := t.slots[h.slot]
	if offset > slot.req_size || u64(dst.len) > slot.req_size - offset {
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'tlsf read_into out of bounds')
	}
	if dst.len > 0 {
		unsafe {
			vmemcpy(voidptr(dst.data), voidptr(t.base_addr + slot.payload_off + offset), dst.len)
		}
	}
	return dst.len
}

// write_from copies src into [offset, offset + src.len) of live allocation h.
pub fn (mut t TlsfAllocator) write_from(h TlsfHandle, offset u64, src []u8) !int {
	if !t.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized tlsf allocator')
	}
	if !t.is_handle_live(h) {
		return errors.new_literal(err_stale_handle, .conflict, 'stale or foreign tlsf handle')
	}
	slot := t.slots[h.slot]
	if offset > slot.req_size || u64(src.len) > slot.req_size - offset {
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'tlsf write_from out of bounds')
	}
	if src.len > 0 {
		unsafe {
			vmemcpy(voidptr(t.base_addr + slot.payload_off + offset), voidptr(src.data), src.len)
		}
	}
	return src.len
}

// requested_len returns the caller-requested byte size of live handle h.
pub fn (t &TlsfAllocator) requested_len(h TlsfHandle) !u64 {
	if !t.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized tlsf allocator')
	}
	if !t.is_handle_live(h) {
		return errors.new_literal(err_stale_handle, .conflict, 'stale or foreign tlsf handle')
	}
	return t.slots[h.slot].req_size
}

// block_size returns the physical backing block size (including header/padding) of live handle h.
pub fn (t &TlsfAllocator) block_size(h TlsfHandle) !u64 {
	if !t.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized tlsf allocator')
	}
	if !t.is_handle_live(h) {
		return errors.new_literal(err_stale_handle, .conflict, 'stale or foreign tlsf handle')
	}
	return t.read_u64(t.slots[h.slot].block_off) & tlsf_size_mask
}

// alignment_of returns the guaranteed alignment of live handle h.
pub fn (t &TlsfAllocator) alignment_of(h TlsfHandle) !u64 {
	if !t.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized tlsf allocator')
	}
	if !t.is_handle_live(h) {
		return errors.new_literal(err_stale_handle, .conflict, 'stale or foreign tlsf handle')
	}
	return t.slots[h.slot].align
}

// address_of returns the aligned payload address of live handle h.
pub fn (t &TlsfAllocator) address_of(h TlsfHandle) !u64 {
	if !t.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized tlsf allocator')
	}
	if !t.is_handle_live(h) {
		return errors.new_literal(err_stale_handle, .conflict, 'stale or foreign tlsf handle')
	}
	return t.base_addr + t.slot_get(h.slot).payload_off
}

// contains reports whether h currently resolves to a live allocation in t.
pub fn (t &TlsfAllocator) contains(h TlsfHandle) bool {
	return t.is_handle_live(h)
}

fn (t &TlsfAllocator) compute_largest_free_block() u64 {
	if !t.valid || t.fl_bitmap == 0 {
		return 0
	}
	max_fl := int(tlsf_fls_u64(u64(t.fl_bitmap)))
	max_sl := int(tlsf_fls_u64(u64(t.sl_get(max_fl))))
	mut best := u64(0)
	mut cur := t.head_get(max_fl * tlsf_sl_count + max_sl)
	for cur != tlsf_nil {
		csz := t.read_u64(cur) & tlsf_size_mask
		if csz > best {
			best = csz
		}
		cur = t.read_u64(cur + 8)
	}
	return best
}

// stats returns an exact snapshot of occupancy, peak usage, free block count, and largest free block.
pub fn (t &TlsfAllocator) stats() TlsfStats {
	if !t.valid {
		return TlsfStats{}
	}
	return TlsfStats{
		capacity_bytes:        t.pool_size
		live_bytes:            t.live_bytes
		used_block_bytes:      t.used_block_bytes
		free_bytes:            t.free_bytes
		peak_live_bytes:       t.peak_live_bytes
		peak_used_block_bytes: t.peak_used_block_bytes
		live_allocations:      t.live_count
		max_allocations:       t.slots.len
		free_blocks:           t.free_block_count
		largest_free_block:    t.compute_largest_free_block()
	}
}

// is_valid reports whether t owns live backing memory.
pub fn (t &TlsfAllocator) is_valid() bool {
	return t.valid
}

// destroy frees the backing buffer and all metadata tables idempotently under -gc none.
pub fn (mut t TlsfAllocator) destroy() {
	if t.valid {
		t.buf.destroy()
		if t.sl_bitmap.cap > 0 {
			unsafe { t.sl_bitmap.free() }
		}
		if t.free_heads.cap > 0 {
			unsafe { t.free_heads.free() }
		}
		if t.slots.cap > 0 {
			unsafe { t.slots.free() }
		}
		if t.free_slots.cap > 0 {
			unsafe { t.free_slots.free() }
		}
	}
	t = TlsfAllocator{}
}
