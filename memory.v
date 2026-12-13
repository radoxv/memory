// Module memory is the canonical owner of explicit-lifetime buffers,
// non-owning views, power-of-two aligned allocations, overlap-policy copies,
// checked alignment arithmetic, and bounded parametric allocators.
// Single external runtime dependency: radoxv/base (base.errors, base.resources).
module memory

import sync
import sync.stdatomic
import base.errors
import base.resources

// version is the current library release version matching v.mod.
pub const version = '0.2.0'

// Local stable error codes for module memory (10000..10099).
pub const err_invalid_size = 10001
pub const err_invalid_alignment = 10002
pub const err_out_of_bounds = 10003
pub const err_overlap_denied = 10004
pub const err_length_mismatch = 10005
pub const err_overflow = 10006
pub const err_uninitialized = 10007
pub const err_allocation_failed = 10008
pub const err_limit_exceeded = 10009
pub const err_closed = 10010
pub const err_invalid_policy = 10011
pub const err_owner_mismatch = 10012

// Explicit upper ceiling (1 MiB) for over-allocated aligned heap buffers.
pub const max_alignment = u64(1) << 20

struct AlignProbe[T] {
	pad u8
	val T
}

// align_of returns the exact C-ABI natural alignment in bytes of type T.
// Time O(1); 0 allocations.
pub fn align_of[T]() u64 {
	diff := u64(sizeof(AlignProbe[T])) - u64(sizeof(T))
	return if diff > 0 { diff } else { u64(1) }
}

// AliasPolicy controls overlap behavior in copy_into / copy_from operations.
// Zero value .unset fails closed with err_invalid_policy.
pub enum AliasPolicy {
	unset
	forbid_overlap
	allow_overlap
}

// is_power_of_two reports whether n is a strictly positive power of two.
// Time O(1); 0 allocations.
pub fn is_power_of_two(n u64) bool {
	return n > 0 && (n & (n - 1)) == 0
}

// is_aligned_addr reports whether addr is a multiple of power-of-two align.
// Fails with err_invalid_alignment if align is not a power of two.
pub fn is_aligned_addr(addr u64, align u64) !bool {
	if !is_power_of_two(align) {
		return errors.new_literal(err_invalid_alignment, .invalid_input, 'alignment must be a power of two')
	}
	return (addr & (align - 1)) == 0
}

// align_up rounds value upward to the nearest multiple of power-of-two align.
// Rejects non-power-of-two align (err_invalid_alignment) and u64 overflow (err_overflow).
pub fn align_up(value u64, align u64) !u64 {
	if !is_power_of_two(align) {
		return errors.new_literal(err_invalid_alignment, .invalid_input, 'alignment must be a power of two')
	}
	mask := align - 1
	if value > max_u64 - mask {
		return errors.new_literal(err_overflow, .invalid_input, 'align_up overflow')
	}
	return (value + mask) & ~mask
}

// align_down rounds value downward to the nearest multiple of power-of-two align.
// Rejects non-power-of-two align with err_invalid_alignment.
pub fn align_down(value u64, align u64) !u64 {
	if !is_power_of_two(align) {
		return errors.new_literal(err_invalid_alignment, .invalid_input, 'alignment must be a power of two')
	}
	return value & ~(align - 1)
}

// padding_for returns the number of padding bytes required to advance offset to align.
// Rejects non-power-of-two align (err_invalid_alignment) and u64 overflow (err_overflow).
pub fn padding_for(offset u64, align u64) !u64 {
	aligned_val := align_up(offset, align)!
	return aligned_val - offset
}

// checked_add_u64 returns a + b, failing with err_overflow on u64 wraparound.
pub fn checked_add_u64(a u64, b u64) !u64 {
	if a > max_u64 - b {
		return errors.new_literal(err_overflow, .invalid_input, 'u64 addition overflow')
	}
	return a + b
}

// checked_mul_u64 returns a * b, failing with err_overflow on u64 wraparound.
pub fn checked_mul_u64(a u64, b u64) !u64 {
	if a == 0 || b == 0 {
		return 0
	}
	if a > max_u64 / b {
		return errors.new_literal(err_overflow, .invalid_input, 'u64 multiplication overflow')
	}
	return a * b
}

// check_array_metadata_cap reports whether count >= 0 elements of elem_size bytes fit within max_int - 64.
pub fn check_array_metadata_cap(count int, elem_size u64) bool {
	if count < 0 {
		return false
	}
	es := if elem_size == 0 { u64(1) } else { elem_size }
	return u64(count) <= (u64(max_int) - 64) / es
}

struct VolatileByte {
mut:
	volatile value u8
}

// zeroize_raw_bytes writes 0x00 to every byte in [ptr, ptr + byte_len) via volatile
// character-type stores so optimizing compilers (-prod / -O2 / -O3 / -flto) cannot
// eliminate the writes as dead stores before return or free().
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

// zeroize_bytes overwrites dst with 0x00 via volatile byte stores hardened against
// compiler Dead-Store Elimination (DSE) under optimizing builds (-prod / -O2 / -O3).
// Software zeroization remains best-effort: CPU caches, register spills, and OS swap are external.
pub fn zeroize_bytes(mut dst []u8) {
	if dst.len == 0 {
		return
	}
	zeroize_raw_bytes(unsafe { &u8(dst.data) }, u64(dst.len))
}

// View is a non-owning read-only slice view with explicit alignment metadata.
// Zero value View[T]{} is invalid (is_valid() == false).
// Valid empty views (count == 0, is_valid() == true) are explicitly supported.
// Has no destroy() method; invalidated immediately when the owning container is reset/closed/destroyed.
pub struct View[T] {
	ptr   &T = unsafe { nil }
	count int
	align u64
	valid bool
}

// MutView is a non-owning exclusive-by-contract mutable slice view.
// Zero value MutView[T]{} is invalid (is_valid() == false).
// Valid empty views (count == 0, is_valid() == true) are explicitly supported.
// Has no destroy() method; callers must not alias overlapping mutable views (except bounded
// copy_into/copy_from with AliasPolicy.allow_overlap) or outlive the owner.
pub struct MutView[T] {
mut:
	ptr   &T = unsafe { nil }
	count int
	align u64
	valid bool
}

fn compute_shifted_alignment(base_align u64, byte_offset u64, nat u64) u64 {
	if byte_offset == 0 {
		return base_align
	}
	lowbit := byte_offset & (~byte_offset + 1)
	mut shifted := if lowbit < base_align { lowbit } else { base_align }
	if shifted < nat {
		shifted = nat
	}
	return shifted
}

// unsafe_view_from_ptr creates a validated non-owning View[T] from a raw pointer.
// Requires align to be a power of two >= align_of[T](), count >= 0, and ptr aligned to align when count > 0.
// Safety: caller must guarantee ptr remains valid and immutable for the lifetime of the view.
@[unsafe]
pub fn unsafe_view_from_ptr[T](ptr voidptr, count int, align u64) !View[T] {
	if count < 0 {
		return errors.new_literal(err_invalid_size, .invalid_input, 'negative view count')
	}
	nat := align_of[T]()
	if !is_power_of_two(align) || align < nat || align > max_alignment {
		return errors.new_literal(err_invalid_alignment, .invalid_input, 'invalid view alignment')
	}
	span := checked_mul_u64(u64(count), u64(sizeof(T)))!
	if span > u64(max_int) {
		return errors.new_literal(err_overflow, .invalid_input, 'view byte span exceeds max_int')
	}
	if count == 0 {
		return View[T]{
			ptr:   unsafe { nil }
			count: 0
			align: align
			valid: true
		}
	}
	if ptr == unsafe { nil } {
		return errors.new_literal(err_uninitialized, .invalid_input, 'nil pointer for non-empty view')
	}
	if u64(ptr) % align != 0 {
		return errors.new_literal(err_invalid_alignment, .invalid_input, 'pointer is not aligned')
	}
	return View[T]{
		ptr:   unsafe { &T(ptr) }
		count: count
		align: align
		valid: true
	}
}

// unsafe_mut_view_from_ptr creates a validated non-owning MutView[T] from a raw pointer.
// Requires align to be a power of two >= align_of[T](), count >= 0, and ptr aligned to align when count > 0.
// Safety: caller must guarantee exclusive mutable access to [ptr, ptr + count * sizeof(T)) for the lifetime of the view.
@[unsafe]
pub fn unsafe_mut_view_from_ptr[T](ptr voidptr, count int, align u64) !MutView[T] {
	if count < 0 {
		return errors.new_literal(err_invalid_size, .invalid_input, 'negative mutable view count')
	}
	nat := align_of[T]()
	if !is_power_of_two(align) || align < nat || align > max_alignment {
		return errors.new_literal(err_invalid_alignment, .invalid_input, 'invalid mutable view alignment')
	}
	span := checked_mul_u64(u64(count), u64(sizeof(T)))!
	if span > u64(max_int) {
		return errors.new_literal(err_overflow, .invalid_input, 'mutable view byte span exceeds max_int')
	}
	if count == 0 {
		return MutView[T]{
			ptr:   unsafe { nil }
			count: 0
			align: align
			valid: true
		}
	}
	if ptr == unsafe { nil } {
		return errors.new_literal(err_uninitialized, .invalid_input, 'nil pointer for non-empty mutable view')
	}
	if u64(ptr) % align != 0 {
		return errors.new_literal(err_invalid_alignment, .invalid_input, 'pointer is not aligned')
	}
	return MutView[T]{
		ptr:   unsafe { &T(ptr) }
		count: count
		align: align
		valid: true
	}
}

// len returns the number of elements in the view (0 if invalid or empty).
pub fn (v View[T]) len() int {
	return if v.valid { v.count } else { 0 }
}

// size_bytes returns the byte span of the view (0 if invalid or empty).
pub fn (v View[T]) size_bytes() u64 {
	return if v.valid { u64(v.count) * u64(sizeof(T)) } else { 0 }
}

// alignment returns the guaranteed power-of-two alignment of the view base (0 if invalid).
pub fn (v View[T]) alignment() u64 {
	return if v.valid { v.align } else { 0 }
}

// is_empty reports whether the view holds zero elements (or is invalid).
pub fn (v View[T]) is_empty() bool {
	return !v.valid || v.count == 0
}

// is_valid reports whether v was constructed from a valid backing range.
pub fn (v View[T]) is_valid() bool {
	return v.valid
}

// address returns the numeric base address of the view, failing with err_uninitialized if invalid.
pub fn (v View[T]) address() !u64 {
	if !v.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized view')
	}
	return u64(v.ptr)
}

// at returns the element at index, failing with err_uninitialized or err_out_of_bounds.
pub fn (v View[T]) at(index int) !T {
	if !v.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized view')
	}
	if index < 0 || index >= v.count {
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'view index out of bounds')
	}
	return unsafe { v.ptr[index] }
}

// subview returns a zero-copy sub-range [start, end), computing shifted alignment gcd(align, byte_offset).
pub fn (v View[T]) subview(start int, end int) !View[T] {
	if !v.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized view')
	}
	if start < 0 || end < start || end > v.count {
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'subview range out of bounds')
	}
	shifted := compute_shifted_alignment(v.align, u64(start) * u64(sizeof(T)), align_of[T]())
	if end == start {
		return View[T]{
			ptr:   unsafe { nil }
			count: 0
			align: shifted
			valid: true
		}
	}
	sub_addr := u64(v.ptr) + u64(start) * u64(sizeof(T))
	return View[T]{
		ptr:   unsafe { &T(voidptr(sub_addr)) }
		count: end - start
		align: shifted
		valid: true
	}
}

// copy_into copies v.len() elements into dst enforcing AliasPolicy.
// Error-atomic: dst is unchanged on .unset policy, dst.len() < v.len(), or denied overlap.
pub fn (v View[T]) copy_into(mut dst MutView[T], policy AliasPolicy) !int {
	if !v.valid || !dst.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized view')
	}
	if policy == .unset {
		return errors.new_literal(err_invalid_policy, .invalid_input, 'alias policy must be set')
	}
	if dst.count < v.count {
		return errors.new_literal(err_length_mismatch, .invalid_input, 'destination view is shorter than source')
	}
	if v.count == 0 {
		return 0
	}
	byte_len := checked_mul_u64(u64(v.count), u64(sizeof(T)))!
	if byte_len > u64(max_int) {
		return errors.new_literal(err_overflow, .invalid_input, 'copy byte length exceeds max_int')
	}
	src_start := u64(v.ptr)
	dst_start := u64(dst.ptr)
	overlaps := (src_start <= dst_start && dst_start - src_start < byte_len)
		|| (dst_start < src_start && src_start - dst_start < byte_len)
	if overlaps {
		if policy == .forbid_overlap {
			return errors.new_literal(err_overlap_denied, .conflict, 'overlapping copy denied by policy')
		}
		unsafe { C.memmove(voidptr(dst.ptr), voidptr(v.ptr), uint(byte_len)) }
		return v.count
	}
	unsafe { vmemcpy(voidptr(dst.ptr), voidptr(v.ptr), int(byte_len)) }
	return v.count
}

// clone_buffer allocates an independent owned Buffer[T] copied from v.
// Fails with err_invalid_size on an empty view; caller must call destroy() under -gc none.
pub fn (v View[T]) clone_buffer() !Buffer[T] {
	if !v.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized view')
	}
	if v.count == 0 {
		return errors.new_literal(err_invalid_size, .invalid_input, 'cannot clone empty view')
	}
	mut buf := buffer[T](v.count)!
	byte_len := u64(v.count) * u64(sizeof(T))
	unsafe { vmemcpy(voidptr(buf.ptr), voidptr(v.ptr), int(byte_len)) }
	return buf
}

// raw_ptr returns the underlying raw pointer (nil if invalid or empty).
@[unsafe]
pub fn (v View[T]) raw_ptr() voidptr {
	return if v.valid { voidptr(v.ptr) } else { unsafe { nil } }
}

// len returns the number of elements in the mutable view (0 if invalid or empty).
pub fn (v MutView[T]) len() int {
	return if v.valid { v.count } else { 0 }
}

// size_bytes returns the byte span of the mutable view (0 if invalid or empty).
pub fn (v MutView[T]) size_bytes() u64 {
	return if v.valid { u64(v.count) * u64(sizeof(T)) } else { 0 }
}

// alignment returns the guaranteed power-of-two alignment of the mutable view base (0 if invalid).
pub fn (v MutView[T]) alignment() u64 {
	return if v.valid { v.align } else { 0 }
}

// is_empty reports whether the mutable view holds zero elements (or is invalid).
pub fn (v MutView[T]) is_empty() bool {
	return !v.valid || v.count == 0
}

// is_valid reports whether v was constructed from a valid backing range.
pub fn (v MutView[T]) is_valid() bool {
	return v.valid
}

// address returns the numeric base address of the mutable view, failing if invalid.
pub fn (v MutView[T]) address() !u64 {
	if !v.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized mutable view')
	}
	return u64(v.ptr)
}

// at returns the element at index, failing with err_uninitialized or err_out_of_bounds.
pub fn (v MutView[T]) at(index int) !T {
	if !v.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized mutable view')
	}
	if index < 0 || index >= v.count {
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'mutable view index out of bounds')
	}
	return unsafe { v.ptr[index] }
}

// set writes value at index, failing with err_uninitialized or err_out_of_bounds without mutation.
pub fn (mut v MutView[T]) set(index int, value T) ! {
	if !v.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized mutable view')
	}
	if index < 0 || index >= v.count {
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'mutable view index out of bounds')
	}
	unsafe {
		v.ptr[index] = value
	}
}

// fill assigns value to every element in the view, failing with err_uninitialized if invalid.
pub fn (mut v MutView[T]) fill(value T) ! {
	if !v.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized mutable view')
	}
	for i := 0; i < v.count; i++ {
		unsafe {
			v.ptr[i] = value
		}
	}
}

// as_view converts the mutable view to a read-only View[T] over the same span.
pub fn (v MutView[T]) as_view() !View[T] {
	if !v.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized mutable view')
	}
	return View[T]{
		ptr:   v.ptr
		count: v.count
		align: v.align
		valid: true
	}
}

// subview returns a read-only zero-copy sub-range [start, end), computing shifted alignment.
pub fn (v MutView[T]) subview(start int, end int) !View[T] {
	ro := v.as_view()!
	return ro.subview(start, end)
}

// subview_mut returns a mutable zero-copy sub-range [start, end), computing shifted alignment.
pub fn (mut v MutView[T]) subview_mut(start int, end int) !MutView[T] {
	if !v.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized mutable view')
	}
	if start < 0 || end < start || end > v.count {
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'subview_mut range out of bounds')
	}
	shifted := compute_shifted_alignment(v.align, u64(start) * u64(sizeof(T)), align_of[T]())
	if end == start {
		return MutView[T]{
			ptr:   unsafe { nil }
			count: 0
			align: shifted
			valid: true
		}
	}
	sub_addr := u64(v.ptr) + u64(start) * u64(sizeof(T))
	return MutView[T]{
		ptr:   unsafe { &T(voidptr(sub_addr)) }
		count: end - start
		align: shifted
		valid: true
	}
}

// split_at_mut partitions v into two disjoint mutable views [0, mid) and [mid, len).
pub fn (mut v MutView[T]) split_at_mut(mid int) !(MutView[T], MutView[T]) {
	if !v.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized mutable view')
	}
	if mid < 0 || mid > v.count {
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'split_at_mut index out of bounds')
	}
	left := v.subview_mut(0, mid)!
	right := v.subview_mut(mid, v.count)!
	return left, right
}

// copy_from copies src into v enforcing AliasPolicy (error-atomic on failure).
pub fn (mut v MutView[T]) copy_from(src View[T], policy AliasPolicy) !int {
	return src.copy_into(mut v, policy)
}

// raw_mut_ptr returns the underlying mutable raw pointer (nil if invalid or empty).
@[unsafe]
pub fn (mut v MutView[T]) raw_mut_ptr() voidptr {
	return if v.valid { voidptr(v.ptr) } else { unsafe { nil } }
}

// Buffer is a single-owner contiguous heap buffer of zero-initialized trivially-copyable T elements.
// Zero value Buffer[T]{} is invalid (is_valid() == false).
// Call destroy() idempotently on the single owner under -gc none; destroy() frees raw backing
// storage only and does not invoke element destructors on owned heap fields inside T.
pub struct Buffer[T] {
mut:
	raw_base         &u8 = unsafe { nil }
	ptr              &T  = unsafe { nil }
	count            int
	align            u64
	alloc_bytes      u64
	has_budget_lease bool
	budget_lease     resources.Lease
}

// AlignedBuffer is a single-owner heap buffer guaranteed to start on an explicit
// power-of-two byte alignment >= align_of[T]() (address()! % alignment() == 0).
// Zero value AlignedBuffer[T]{} is invalid (is_valid() == false).
// Call destroy() idempotently on the single owner under -gc none.
pub struct AlignedBuffer[T] {
mut:
	raw_base         &u8 = unsafe { nil }
	ptr              &T  = unsafe { nil }
	count            int
	align            u64
	alloc_bytes      u64
	has_budget_lease bool
	budget_lease     resources.Lease
}

// buffer allocates a contiguous zero-initialized Buffer[T] of count > 0 elements at >= align_of[T]().
// Time O(n). Caller owns the returned buffer and must call destroy() under -gc none.
pub fn buffer[T](count int) !Buffer[T] {
	if count <= 0 {
		return errors.new_literal(err_invalid_size, .invalid_input, 'buffer count must be positive')
	}
	align := align_of[T]()
	payload := checked_mul_u64(u64(count), u64(sizeof(T)))!
	total := checked_add_u64(payload, align - 1)!
	if total > u64(max_int) {
		return errors.new_literal(err_overflow, .invalid_input, 'buffer allocation size exceeds max_int')
	}
	raw_base := unsafe { vcalloc(int(total)) }
	if raw_base == unsafe { nil } {
		return errors.new_literal(err_allocation_failed, .unavailable, 'buffer allocation failed')
	}
	mut ok := false
	defer {
		if !ok {
			unsafe { free(raw_base) }
		}
	}
	aligned_addr := align_up(u64(raw_base), align)!
	ok = true
	return Buffer[T]{
		raw_base:         raw_base
		ptr:              unsafe { &T(voidptr(aligned_addr)) }
		count:            count
		align:            align
		alloc_bytes:      total
		has_budget_lease: false
	}
}

// buffer_with_budget allocates a Buffer[T] after reserving its checked backing footprint from budget.
// Releases the budget lease on destroy(); if budget reservation fails, returns error with 0 allocation.
pub fn buffer_with_budget[T](count int, mut budget resources.Budget) !Buffer[T] {
	if count <= 0 {
		return errors.new_literal(err_invalid_size, .invalid_input, 'buffer count must be positive')
	}
	align := align_of[T]()
	payload := checked_mul_u64(u64(count), u64(sizeof(T)))!
	total := checked_add_u64(payload, align - 1)!
	if total > u64(max_int) {
		return errors.new_literal(err_overflow, .invalid_input, 'buffer allocation size exceeds max_int')
	}
	mut lease := budget.acquire(total)!
	mut ok := false
	defer {
		if !ok {
			lease.close()
		}
	}
	raw_base := unsafe { vcalloc(int(total)) }
	if raw_base == unsafe { nil } {
		return errors.new_literal(err_allocation_failed, .unavailable, 'buffer allocation failed')
	}
	defer {
		if !ok {
			unsafe { free(raw_base) }
		}
	}
	aligned_addr := align_up(u64(raw_base), align)!
	ok = true
	return Buffer[T]{
		raw_base:         raw_base
		ptr:              unsafe { &T(voidptr(aligned_addr)) }
		count:            count
		align:            align
		alloc_bytes:      total
		has_budget_lease: true
		budget_lease:     lease
	}
}

// aligned allocates a zero-initialized AlignedBuffer[T] of count > 0 elements aligned to power-of-two
// align >= align_of[T]() and <= max_alignment.
pub fn aligned[T](count int, align u64) !AlignedBuffer[T] {
	if count <= 0 {
		return errors.new_literal(err_invalid_size, .invalid_input, 'aligned buffer count must be positive')
	}
	nat := align_of[T]()
	if !is_power_of_two(align) || align < nat || align > max_alignment {
		return errors.new_literal(err_invalid_alignment, .invalid_input, 'invalid alignment')
	}
	payload := checked_mul_u64(u64(count), u64(sizeof(T)))!
	total := checked_add_u64(payload, align - 1)!
	if total > u64(max_int) {
		return errors.new_literal(err_overflow, .invalid_input, 'aligned buffer allocation size exceeds max_int')
	}
	raw_base := unsafe { vcalloc(int(total)) }
	if raw_base == unsafe { nil } {
		return errors.new_literal(err_allocation_failed, .unavailable, 'aligned buffer allocation failed')
	}
	mut ok := false
	defer {
		if !ok {
			unsafe { free(raw_base) }
		}
	}
	aligned_addr := align_up(u64(raw_base), align)!
	ok = true
	return AlignedBuffer[T]{
		raw_base:         raw_base
		ptr:              unsafe { &T(voidptr(aligned_addr)) }
		count:            count
		align:            align
		alloc_bytes:      total
		has_budget_lease: false
	}
}

// aligned_with_budget allocates an AlignedBuffer[T] after reserving its backing footprint from budget.
pub fn aligned_with_budget[T](count int, align u64, mut budget resources.Budget) !AlignedBuffer[T] {
	if count <= 0 {
		return errors.new_literal(err_invalid_size, .invalid_input, 'aligned buffer count must be positive')
	}
	nat := align_of[T]()
	if !is_power_of_two(align) || align < nat || align > max_alignment {
		return errors.new_literal(err_invalid_alignment, .invalid_input, 'invalid alignment')
	}
	payload := checked_mul_u64(u64(count), u64(sizeof(T)))!
	total := checked_add_u64(payload, align - 1)!
	if total > u64(max_int) {
		return errors.new_literal(err_overflow, .invalid_input, 'aligned buffer allocation size exceeds max_int')
	}
	mut lease := budget.acquire(total)!
	mut ok := false
	defer {
		if !ok {
			lease.close()
		}
	}
	raw_base := unsafe { vcalloc(int(total)) }
	if raw_base == unsafe { nil } {
		return errors.new_literal(err_allocation_failed, .unavailable, 'aligned buffer allocation failed')
	}
	defer {
		if !ok {
			unsafe { free(raw_base) }
		}
	}
	aligned_addr := align_up(u64(raw_base), align)!
	ok = true
	return AlignedBuffer[T]{
		raw_base:         raw_base
		ptr:              unsafe { &T(voidptr(aligned_addr)) }
		count:            count
		align:            align
		alloc_bytes:      total
		has_budget_lease: true
		budget_lease:     lease
	}
}

// len returns the element count (0 if uninitialized/destroyed).
pub fn (b &Buffer[T]) len() int {
	return if b.raw_base != unsafe { nil } { b.count } else { 0 }
}

// size_bytes returns the logical payload byte size (0 if uninitialized/destroyed).
pub fn (b &Buffer[T]) size_bytes() u64 {
	return if b.raw_base != unsafe { nil } { u64(b.count) * u64(sizeof(T)) } else { 0 }
}

// allocated_bytes returns the total backing byte footprint reserved/allocated (including alignment slack).
pub fn (b &Buffer[T]) allocated_bytes() u64 {
	return if b.raw_base != unsafe { nil } { b.alloc_bytes } else { 0 }
}

// alignment returns the guaranteed base alignment in bytes (0 if uninitialized/destroyed).
pub fn (b &Buffer[T]) alignment() u64 {
	return if b.raw_base != unsafe { nil } { b.align } else { 0 }
}

// is_valid reports whether b owns live backing memory.
pub fn (b &Buffer[T]) is_valid() bool {
	return b.raw_base != unsafe { nil } && b.count > 0
}

// is_empty reports whether b has zero elements or is invalid.
pub fn (b &Buffer[T]) is_empty() bool {
	return !b.is_valid()
}

// address returns the numeric base address of b's payload.
pub fn (b &Buffer[T]) address() !u64 {
	if !b.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized buffer')
	}
	return u64(b.ptr)
}

// at returns the element at index, failing with err_uninitialized or err_out_of_bounds.
pub fn (b &Buffer[T]) at(index int) !T {
	if !b.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized buffer')
	}
	if index < 0 || index >= b.count {
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'buffer index out of bounds')
	}
	return unsafe { b.ptr[index] }
}

// set updates the element at index; state unchanged on error.
pub fn (mut b Buffer[T]) set(index int, value T) ! {
	if !b.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized buffer')
	}
	if index < 0 || index >= b.count {
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'buffer index out of bounds')
	}
	unsafe {
		b.ptr[index] = value
	}
}

// fill assigns value to every element in b.
pub fn (mut b Buffer[T]) fill(value T) ! {
	if !b.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized buffer')
	}
	for i := 0; i < b.count; i++ {
		unsafe {
			b.ptr[i] = value
		}
	}
}

// as_view returns a non-owning read-only View[T] over the full buffer.
pub fn (b &Buffer[T]) as_view() !View[T] {
	if !b.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized buffer')
	}
	return View[T]{
		ptr:   b.ptr
		count: b.count
		align: b.align
		valid: true
	}
}

// as_mut_view returns a non-owning exclusive-by-contract MutView[T] over the full buffer.
pub fn (mut b Buffer[T]) as_mut_view() !MutView[T] {
	if !b.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized buffer')
	}
	return MutView[T]{
		ptr:   b.ptr
		count: b.count
		align: b.align
		valid: true
	}
}

// view returns a non-owning read-only View[T] over [start, end).
pub fn (b &Buffer[T]) view(start int, end int) !View[T] {
	v := b.as_view()!
	return v.subview(start, end)
}

// mut_view returns a non-owning mutable MutView[T] over [start, end).
pub fn (mut b Buffer[T]) mut_view(start int, end int) !MutView[T] {
	mut mv := b.as_mut_view()!
	return mv.subview_mut(start, end)
}

// copy_into copies all elements of b into dst enforcing AliasPolicy.
pub fn (b &Buffer[T]) copy_into(mut dst MutView[T], policy AliasPolicy) !int {
	v := b.as_view()!
	return v.copy_into(mut dst, policy)
}

// clone allocates an independent owned copy of b.
pub fn (b &Buffer[T]) clone() !Buffer[T] {
	v := b.as_view()!
	return v.clone_buffer()
}

// zeroize overwrites b's backing payload bytes with 0x00 via DSE-hardened volatile byte stores
// (best-effort; CPU caches, register spills, and OS swap are external).
pub fn (mut b Buffer[T]) zeroize() ! {
	if !b.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized buffer')
	}
	zeroize_raw_bytes(unsafe { &u8(b.ptr) }, u64(b.count) * u64(sizeof(T)))
}

// destroy releases b's raw backing memory and optional budget lease idempotently.
pub fn (mut b Buffer[T]) destroy() {
	if b.raw_base != unsafe { nil } {
		unsafe { free(b.raw_base) }
	}
	if b.has_budget_lease {
		b.budget_lease.close()
	}
	b = Buffer[T]{}
}

// len returns the element count (0 if uninitialized/destroyed).
pub fn (b &AlignedBuffer[T]) len() int {
	return if b.raw_base != unsafe { nil } { b.count } else { 0 }
}

// size_bytes returns the logical payload byte size (0 if uninitialized/destroyed).
pub fn (b &AlignedBuffer[T]) size_bytes() u64 {
	return if b.raw_base != unsafe { nil } { u64(b.count) * u64(sizeof(T)) } else { 0 }
}

// allocated_bytes returns the total backing byte footprint reserved/allocated (including alignment slack).
pub fn (b &AlignedBuffer[T]) allocated_bytes() u64 {
	return if b.raw_base != unsafe { nil } { b.alloc_bytes } else { 0 }
}

// alignment returns the guaranteed power-of-two base alignment in bytes (0 if invalid).
pub fn (b &AlignedBuffer[T]) alignment() u64 {
	return if b.raw_base != unsafe { nil } { b.align } else { 0 }
}

// is_valid reports whether b owns live aligned backing memory.
pub fn (b &AlignedBuffer[T]) is_valid() bool {
	return b.raw_base != unsafe { nil } && b.count > 0
}

// is_empty reports whether b has zero elements or is invalid.
pub fn (b &AlignedBuffer[T]) is_empty() bool {
	return !b.is_valid()
}

// address returns the numeric aligned payload address (guaranteed divisible by alignment()).
pub fn (b &AlignedBuffer[T]) address() !u64 {
	if !b.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized aligned buffer')
	}
	return u64(b.ptr)
}

// into_buffer transfers ownership of b into a Buffer[T] in O(1) without copying,
// zeroing b so double-destroy cannot occur.
pub fn (mut b AlignedBuffer[T]) into_buffer() !Buffer[T] {
	if !b.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized aligned buffer')
	}
	res := Buffer[T]{
		raw_base:         b.raw_base
		ptr:              b.ptr
		count:            b.count
		align:            b.align
		alloc_bytes:      b.alloc_bytes
		has_budget_lease: b.has_budget_lease
		budget_lease:     b.budget_lease
	}
	b = AlignedBuffer[T]{}
	return res
}

// at returns the element at index, failing with err_uninitialized or err_out_of_bounds.
pub fn (b &AlignedBuffer[T]) at(index int) !T {
	if !b.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized aligned buffer')
	}
	if index < 0 || index >= b.count {
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'aligned buffer index out of bounds')
	}
	return unsafe { b.ptr[index] }
}

// set updates the element at index; state unchanged on error.
pub fn (mut b AlignedBuffer[T]) set(index int, value T) ! {
	if !b.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized aligned buffer')
	}
	if index < 0 || index >= b.count {
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'aligned buffer index out of bounds')
	}
	unsafe {
		b.ptr[index] = value
	}
}

// fill assigns value to every element in b.
pub fn (mut b AlignedBuffer[T]) fill(value T) ! {
	if !b.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized aligned buffer')
	}
	for i := 0; i < b.count; i++ {
		unsafe {
			b.ptr[i] = value
		}
	}
}

// as_view returns a non-owning read-only View[T] over the full aligned buffer.
pub fn (b &AlignedBuffer[T]) as_view() !View[T] {
	if !b.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized aligned buffer')
	}
	return View[T]{
		ptr:   b.ptr
		count: b.count
		align: b.align
		valid: true
	}
}

// as_mut_view returns a non-owning mutable MutView[T] over the full aligned buffer.
pub fn (mut b AlignedBuffer[T]) as_mut_view() !MutView[T] {
	if !b.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized aligned buffer')
	}
	return MutView[T]{
		ptr:   b.ptr
		count: b.count
		align: b.align
		valid: true
	}
}

// view returns a non-owning read-only View[T] over [start, end).
pub fn (b &AlignedBuffer[T]) view(start int, end int) !View[T] {
	v := b.as_view()!
	return v.subview(start, end)
}

// mut_view returns a non-owning mutable MutView[T] over [start, end).
pub fn (mut b AlignedBuffer[T]) mut_view(start int, end int) !MutView[T] {
	mut mv := b.as_mut_view()!
	return mv.subview_mut(start, end)
}

// copy_into copies all elements of b into dst enforcing AliasPolicy.
pub fn (b &AlignedBuffer[T]) copy_into(mut dst MutView[T], policy AliasPolicy) !int {
	v := b.as_view()!
	return v.copy_into(mut dst, policy)
}

// clone allocates an independent owned AlignedBuffer[T] preserving alignment.
pub fn (b &AlignedBuffer[T]) clone() !AlignedBuffer[T] {
	if !b.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized aligned buffer')
	}
	mut copy := aligned[T](b.count, b.align)!
	byte_len := u64(b.count) * u64(sizeof(T))
	unsafe { vmemcpy(voidptr(copy.ptr), voidptr(b.ptr), int(byte_len)) }
	return copy
}

// zeroize overwrites b's backing payload bytes with 0x00 via DSE-hardened volatile byte stores
// (best-effort; CPU caches, register spills, and OS swap are external).
pub fn (mut b AlignedBuffer[T]) zeroize() ! {
	if !b.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized aligned buffer')
	}
	zeroize_raw_bytes(unsafe { &u8(b.ptr) }, u64(b.count) * u64(sizeof(T)))
}

// destroy releases b's raw backing memory and optional budget lease idempotently.
pub fn (mut b AlignedBuffer[T]) destroy() {
	if b.raw_base != unsafe { nil } {
		unsafe { free(b.raw_base) }
	}
	if b.has_budget_lease {
		b.budget_lease.close()
	}
	b = AlignedBuffer[T]{}
}

// AllocatorConfig explicitly bounds a parametric Allocator (no hidden defaults).
// max_bytes bounds actual backing footprint (byte_len + align - 1); max_allocations bounds live blocks.
pub struct AllocatorConfig {
pub:
	max_bytes       u64
	max_alignment   u64
	max_allocations int
}

// validate verifies max_bytes > 0, max_allocations > 0, and power-of-two max_alignment <= max_alignment.
pub fn (c AllocatorConfig) validate() ! {
	if c.max_bytes == 0 || c.max_allocations <= 0 {
		return errors.new_literal(err_invalid_size, .invalid_input, 'allocator bounds must be positive')
	}
	if !is_power_of_two(c.max_alignment) || c.max_alignment > max_alignment {
		return errors.new_literal(err_invalid_alignment, .invalid_input, 'invalid max_alignment')
	}
	if !check_array_metadata_cap(c.max_allocations, u64(sizeof(AllocSlot))) {
		return errors.new_literal(err_overflow, .invalid_input, 'max_allocations metadata footprint exceeds max_int')
	}
}

// AllocatorVTable supplies non-boxed function pointers for a custom backing allocator.
// Caller must keep user_data alive until every Allocation issued by the Allocator has closed.
// Callbacks are invoked outside the allocator mutex and must not destroy the calling Allocator reentrantly.
pub struct AllocatorVTable {
pub:
	alloc_fn  fn (voidptr, u64) voidptr = unsafe { nil }
	free_fn   fn (voidptr, voidptr)     = unsafe { nil }
	user_data voidptr                   = unsafe { nil }
}

// AllocatorStats is an atomic one-lock snapshot of Allocator telemetry.
// Coverage is allocator-scoped: it tracks only allocations issued through this Allocator
// and does not observe direct Buffer[T], AlignedBuffer[T], or vcalloc allocations.
pub struct AllocatorStats {
pub:
	allocator_id                  u64
	epoch                         u64
	max_bytes                     u64
	live_bytes                    u64
	reserved_bytes                u64
	live_allocations              u64
	total_allocations             u64
	total_frees                   u64
	total_payload_bytes_allocated u64
	total_payload_bytes_freed     u64
	total_backing_bytes_allocated u64
	total_backing_bytes_freed     u64
	peak_live_bytes               u64
	counters_overflowed           bool
	closed                        bool
}

enum AllocSlotState {
	free
	pending
	live
	releasing
}

struct AllocSlot {
mut:
	state            AllocSlotState
	generation       u64
	raw_base         voidptr = unsafe { nil }
	byte_len         u64
	total_bytes      u64
	has_budget_lease bool
	budget_lease     resources.Lease
}

@[heap]
struct AllocatorState {
mut:
	mtx                           &sync.Mutex = unsafe { nil }
	id                            u64
	epoch                         u64
	cfg                           AllocatorConfig
	custom                        bool
	vtable                        AllocatorVTable
	live_bytes                    u64
	reserved_bytes                u64
	live_allocs                   u64
	total_allocations             u64
	total_frees                   u64
	total_payload_bytes_allocated u64
	total_payload_bytes_freed     u64
	total_backing_bytes_allocated u64
	total_backing_bytes_freed     u64
	peak_live_bytes               u64
	counters_overflowed           bool
	next_gen                      u64
	slots                         []AllocSlot
	closed                        bool
	ref_count                     u64
	has_budget                    bool
	child_budget                  resources.Budget
}

// add_counter saturates cumulative u64 telemetry counters via checked_add_u64
// so counter saturation latches counters_overflowed without failing alloc or free.
fn (mut st AllocatorState) add_counter(cur u64, delta u64) u64 {
	sum := checked_add_u64(cur, delta) or {
		errors.destroy_error(err)
		st.counters_overflowed = true
		return max_u64
	}
	return sum
}

// Allocator is a bounded, thread-safe parametric allocator handle.
// Single owner per handle; do not call destroy() concurrently with other calls on the same variable.
// Outstanding Allocations remain safely releasable via Allocation.close() even after close()/destroy().
pub struct Allocator {
mut:
	state &AllocatorState = unsafe { nil }
}

// Allocation is an opaque single-owner token for one live aligned byte block issued by an Allocator.
// Semantic copying is forbidden by contract. Release via Allocator.release(mut b)! (owner-verified)
// or directly via b.close() (idempotent late-release, safe after Allocator.close()/destroy()).
pub struct Allocation {
mut:
	state       &AllocatorState = unsafe { nil }
	owner_id    u64
	slot        int
	generation  u64
	aligned_ptr &u8 = unsafe { nil }
	byte_len    u64
	align       u64
	valid       bool
}

struct AllocatorIdCounter {
mut:
	next u64 = 1
}

const allocator_id_counter = AllocatorIdCounter{}

fn next_allocator_id() !u64 {
	ptr := unsafe { &u64(&allocator_id_counter.next) }
	for {
		cur := stdatomic.load_u64(ptr)
		if cur == max_u64 {
			return errors.new_literal(err_overflow, .invalid_input, 'allocator id overflow')
		}
		if stdatomic.compare_and_swap_u64(ptr, cur, cur + 1) {
			return cur
		}
	}
	return 0
}

fn release_allocator_state(st_in &AllocatorState) {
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
	if st.has_budget {
		st.child_budget.destroy()
	}
	st.mtx.destroy()
	unsafe { free(st.mtx) }
	if st.slots.cap > 0 {
		unsafe { st.slots.free() }
	}
	unsafe { free(st) }
}

fn rollback_alloc_slot(st_in &AllocatorState, slot int, gen u64, total u64) {
	mut st := unsafe { st_in }
	st.mtx.lock()
	if slot >= 0 && slot < st.slots.len && st.slots[slot].state == .pending
		&& st.slots[slot].generation == gen {
		st.slots[slot] = AllocSlot{}
		st.reserved_bytes -= total
	}
	st.mtx.unlock()
	release_allocator_state(st)
}

// new_heap_allocator creates a bounded heap Allocator with explicit AllocatorConfig.
pub fn new_heap_allocator(cfg AllocatorConfig) !Allocator {
	cfg.validate()!
	id := next_allocator_id()!
	st := &AllocatorState{
		mtx:       sync.new_mutex()
		id:        id
		epoch:     1
		cfg:       cfg
		next_gen:  1
		slots:     []AllocSlot{len: cfg.max_allocations, cap: cfg.max_allocations}
		ref_count: 1
	}
	return Allocator{
		state: st
	}
}

// new_budgeted_allocator creates a bounded heap Allocator backed by an owned child resources.Budget
// derived from parent (limits = cfg.max_bytes, max_active_leases = cfg.max_allocations).
// Safe even if parent is later closed or destroyed while allocations remain active.
pub fn new_budgeted_allocator(cfg AllocatorConfig, mut parent resources.Budget) !Allocator {
	cfg.validate()!
	id := next_allocator_id()!
	opts := resources.BudgetOptions{
		limits:            resources.Limits{
			soft: resources.finite_limit(cfg.max_bytes)
			hard: resources.finite_limit(cfg.max_bytes)
		}
		max_active_leases: cfg.max_allocations
	}
	child := resources.new_child_budget(mut parent, opts)!
	st := &AllocatorState{
		mtx:          sync.new_mutex()
		id:           id
		epoch:        1
		cfg:          cfg
		next_gen:     1
		slots:        []AllocSlot{len: cfg.max_allocations, cap: cfg.max_allocations}
		ref_count:    1
		has_budget:   true
		child_budget: child
	}
	return Allocator{
		state: st
	}
}

// new_custom_allocator creates a bounded Allocator delegating raw memory calls to vtable.
pub fn new_custom_allocator(cfg AllocatorConfig, vtable AllocatorVTable) !Allocator {
	cfg.validate()!
	if vtable.alloc_fn == unsafe { nil } || vtable.free_fn == unsafe { nil } {
		return errors.new_literal(err_invalid_policy, .invalid_input, 'custom allocator vtable requires non-nil alloc_fn and free_fn')
	}
	id := next_allocator_id()!
	st := &AllocatorState{
		mtx:       sync.new_mutex()
		id:        id
		epoch:     1
		cfg:       cfg
		custom:    true
		vtable:    vtable
		next_gen:  1
		slots:     []AllocSlot{len: cfg.max_allocations, cap: cfg.max_allocations}
		ref_count: 1
	}
	return Allocator{
		state: st
	}
}

// alloc allocates size > 0 zeroed bytes aligned to power-of-two align <= cfg.max_alignment.
// Error-atomic: live_bytes, reserved_bytes, and live_allocations are unchanged on failure.
pub fn (mut a Allocator) alloc(size u64, align u64) !Allocation {
	if a.state == unsafe { nil } {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized allocator')
	}
	if size == 0 {
		return errors.new_literal(err_invalid_size, .invalid_input, 'allocation size must be positive')
	}
	if !is_power_of_two(align) || align > a.state.cfg.max_alignment {
		return errors.new_literal(err_invalid_alignment, .invalid_input, 'invalid allocation alignment')
	}
	total := checked_add_u64(size, align - 1)!
	if total > u64(max_int) {
		return errors.new_literal(err_overflow, .invalid_input, 'allocation size exceeds max_int')
	}
	a.state.mtx.lock()
	if a.state.closed {
		a.state.mtx.unlock()
		return errors.new_literal(err_closed, .closed, 'allocator is closed')
	}
	if a.state.reserved_bytes > a.state.cfg.max_bytes
		|| total > a.state.cfg.max_bytes - a.state.reserved_bytes {
		a.state.mtx.unlock()
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'allocator max_bytes exceeded')
	}
	mut slot := -1
	for i := 0; i < a.state.slots.len; i++ {
		if a.state.slots[i].state == .free {
			slot = i
			break
		}
	}
	if slot < 0 {
		a.state.mtx.unlock()
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'allocator max_allocations exceeded')
	}
	if a.state.next_gen == max_u64 {
		a.state.mtx.unlock()
		return errors.new_literal(err_overflow, .invalid_input, 'allocation generation overflow')
	}
	gen := a.state.next_gen
	a.state.next_gen++
	a.state.slots[slot] = AllocSlot{
		state:       .pending
		generation:  gen
		byte_len:    size
		total_bytes: total
	}
	a.state.reserved_bytes += total
	a.state.ref_count++
	has_budget := a.state.has_budget
	is_custom := a.state.custom
	vt := a.state.vtable
	owner_id := a.state.id
	a.state.mtx.unlock()

	mut lease := resources.Lease{}
	if has_budget {
		lease = a.state.child_budget.acquire(total) or {
			rollback_alloc_slot(a.state, slot, gen, total)
			return err
		}
	}

	raw_base := if is_custom {
		vt.alloc_fn(vt.user_data, total)
	} else {
		voidptr(unsafe { vcalloc(int(total)) })
	}
	if raw_base == unsafe { nil } {
		if has_budget {
			lease.close()
		}
		rollback_alloc_slot(a.state, slot, gen, total)
		return errors.new_literal(err_allocation_failed, .unavailable, 'backing allocation failed')
	}
	aligned_addr := align_up(u64(raw_base), align) or {
		if is_custom {
			vt.free_fn(vt.user_data, raw_base)
		} else {
			unsafe { free(raw_base) }
		}
		if has_budget {
			lease.close()
		}
		rollback_alloc_slot(a.state, slot, gen, total)
		return err
	}
	if is_custom {
		zeroize_raw_bytes(unsafe { &u8(voidptr(aligned_addr)) }, size)
	}

	a.state.mtx.lock()
	a.state.slots[slot].state = .live
	a.state.slots[slot].raw_base = raw_base
	a.state.slots[slot].byte_len = size
	a.state.slots[slot].total_bytes = total
	a.state.slots[slot].has_budget_lease = has_budget
	a.state.slots[slot].budget_lease = lease
	a.state.live_bytes += size
	a.state.live_allocs++
	if a.state.live_bytes > a.state.peak_live_bytes {
		a.state.peak_live_bytes = a.state.live_bytes
	}
	a.state.total_allocations = a.state.add_counter(a.state.total_allocations, 1)
	a.state.total_payload_bytes_allocated = a.state.add_counter(a.state.total_payload_bytes_allocated,
		size)
	a.state.total_backing_bytes_allocated = a.state.add_counter(a.state.total_backing_bytes_allocated,
		total)
	a.state.mtx.unlock()

	return Allocation{
		state:       a.state
		owner_id:    owner_id
		slot:        slot
		generation:  gen
		aligned_ptr: unsafe { &u8(voidptr(aligned_addr)) }
		byte_len:    size
		align:       align
		valid:       true
	}
}

// release verifies block belongs to a (rejecting foreign blocks with err_owner_mismatch)
// and releases it via block.close(). Idempotent on an already-closed Allocation while a is open.
pub fn (mut a Allocator) release(mut block Allocation) ! {
	if a.state == unsafe { nil } {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized allocator')
	}
	if !block.valid && block.state == unsafe { nil } && block.owner_id == 0 {
		return
	}
	if block.owner_id != a.state.id {
		return errors.new_literal(err_owner_mismatch, .conflict, 'allocation belongs to a different allocator')
	}
	block.close()
}

// stats returns an atomic single-lock snapshot of Allocator telemetry.
// Coverage is allocator-scoped: direct Buffer[T], AlignedBuffer[T], or vcalloc allocations are not observed.
pub fn (a &Allocator) stats() AllocatorStats {
	if a.state == unsafe { nil } {
		return AllocatorStats{
			closed: true
		}
	}
	a.state.mtx.lock()
	st := AllocatorStats{
		allocator_id:                  a.state.id
		epoch:                         a.state.epoch
		max_bytes:                     a.state.cfg.max_bytes
		live_bytes:                    a.state.live_bytes
		reserved_bytes:                a.state.reserved_bytes
		live_allocations:              a.state.live_allocs
		total_allocations:             a.state.total_allocations
		total_frees:                   a.state.total_frees
		total_payload_bytes_allocated: a.state.total_payload_bytes_allocated
		total_payload_bytes_freed:     a.state.total_payload_bytes_freed
		total_backing_bytes_allocated: a.state.total_backing_bytes_allocated
		total_backing_bytes_freed:     a.state.total_backing_bytes_freed
		peak_live_bytes:               a.state.peak_live_bytes
		counters_overflowed:           a.state.counters_overflowed
		closed:                        a.state.closed
	}
	a.state.mtx.unlock()
	return st
}

// seed_stats_counters_for_test initializes cumulative telemetry counters exclusively
// in `v test` builds so external DRIFT bridge tests can verify max_u64 saturation
// without allocating exabytes; elided in non-test builds.
@[if test]
pub fn (mut a Allocator) seed_stats_counters_for_test(total_allocations u64, total_frees u64, total_payload_allocated u64, total_payload_freed u64, total_backing_allocated u64, total_backing_freed u64) {
	if a.state == unsafe { nil } {
		return
	}
	a.state.mtx.lock()
	a.state.total_allocations = total_allocations
	a.state.total_frees = total_frees
	a.state.total_payload_bytes_allocated = total_payload_allocated
	a.state.total_payload_bytes_freed = total_payload_freed
	a.state.total_backing_bytes_allocated = total_backing_allocated
	a.state.total_backing_bytes_freed = total_backing_freed
	a.state.mtx.unlock()
}

// live_bytes returns total currently allocated logical bytes tracked by a (locked).
pub fn (a &Allocator) live_bytes() u64 {
	return a.stats().live_bytes
}

// reserved_bytes returns total backing bytes (including alignment slack) charged against max_bytes (locked).
pub fn (a &Allocator) reserved_bytes() u64 {
	return a.stats().reserved_bytes
}

// live_allocations returns the number of outstanding live Allocations (locked).
pub fn (a &Allocator) live_allocations() u64 {
	return a.stats().live_allocations
}

// max_bytes returns the configured backing byte ceiling (0 if uninitialized).
pub fn (a &Allocator) max_bytes() u64 {
	return a.stats().max_bytes
}

// is_closed reports whether a is closed or uninitialized (locked).
pub fn (a &Allocator) is_closed() bool {
	return a.stats().closed
}

// close stops future allocations idempotently while keeping outstanding Allocations releasable.
pub fn (mut a Allocator) close() {
	if a.state == unsafe { nil } {
		return
	}
	a.state.mtx.lock()
	a.state.closed = true
	a.state.mtx.unlock()
}

// destroy closes a and releases the owner handle reference idempotently.
// Must not run concurrently with other calls on the same Allocator variable.
pub fn (mut a Allocator) destroy() {
	if a.state == unsafe { nil } {
		return
	}
	mut st := a.state
	a.state = unsafe { nil }
	st.mtx.lock()
	st.closed = true
	st.mtx.unlock()
	release_allocator_state(st)
}

// close releases this Allocation directly using its retained allocator state.
// Strictly idempotent on the same Allocation variable; safe after Allocator.close()/destroy().
pub fn (mut b Allocation) close() {
	if !b.valid || b.state == unsafe { nil } {
		b = Allocation{}
		return
	}
	mut st := b.state
	slot := b.slot
	gen := b.generation
	b = Allocation{}

	mut released := false
	mut raw_base := unsafe { nil }
	mut total_bytes := u64(0)
	mut has_lease := false
	mut lease := resources.Lease{}
	mut is_custom := false
	mut vt := AllocatorVTable{}

	st.mtx.lock()
	if slot >= 0 && slot < st.slots.len && st.slots[slot].state == .live
		&& st.slots[slot].generation == gen {
		st.slots[slot].state = .releasing
		raw_base = st.slots[slot].raw_base
		byte_len := st.slots[slot].byte_len
		total_bytes = st.slots[slot].total_bytes
		has_lease = st.slots[slot].has_budget_lease
		lease = st.slots[slot].budget_lease
		is_custom = st.custom
		vt = st.vtable
		st.live_bytes -= byte_len
		st.live_allocs--
		st.total_frees = st.add_counter(st.total_frees, 1)
		st.total_payload_bytes_freed = st.add_counter(st.total_payload_bytes_freed, byte_len)
		st.total_backing_bytes_freed = st.add_counter(st.total_backing_bytes_freed, total_bytes)
		released = true
	}
	st.mtx.unlock()

	if released {
		if raw_base != unsafe { nil } {
			if is_custom {
				vt.free_fn(vt.user_data, raw_base)
			} else {
				unsafe { free(raw_base) }
			}
		}
		if has_lease {
			lease.close()
		}
		st.mtx.lock()
		st.reserved_bytes -= total_bytes
		st.slots[slot] = AllocSlot{}
		st.mtx.unlock()
		release_allocator_state(st)
	}
}

// len returns the logical byte size of the allocation (0 if invalid/released).
pub fn (b Allocation) len() u64 {
	return if b.is_valid() { b.byte_len } else { 0 }
}

// alignment returns the guaranteed power-of-two alignment of the allocation (0 if invalid/released).
pub fn (b Allocation) alignment() u64 {
	return if b.is_valid() { b.align } else { 0 }
}

// is_valid reports whether b currently holds a live allocation (generation-checked under lock).
pub fn (b Allocation) is_valid() bool {
	if !b.valid || b.state == unsafe { nil } || b.aligned_ptr == unsafe { nil } {
		return false
	}
	b.state.mtx.lock()
	active := b.slot >= 0 && b.slot < b.state.slots.len
		&& b.state.slots[b.slot].state == .live && b.state.slots[b.slot].generation == b.generation
	b.state.mtx.unlock()
	return active
}

// address returns the aligned base address of b.
pub fn (b Allocation) address() !u64 {
	if !b.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized allocation')
	}
	return u64(b.aligned_ptr)
}

// as_byte_view returns a non-owning read-only View[u8] over b (invalidated on close/release).
pub fn (b Allocation) as_byte_view() !View[u8] {
	if !b.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized allocation')
	}
	if b.byte_len > u64(max_int) {
		return errors.new_literal(err_overflow, .invalid_input, 'allocation size exceeds max_int')
	}
	return View[u8]{
		ptr:   b.aligned_ptr
		count: int(b.byte_len)
		align: b.align
		valid: true
	}
}

// as_mut_byte_view returns a non-owning mutable MutView[u8] over b (invalidated on close/release).
pub fn (mut b Allocation) as_mut_byte_view() !MutView[u8] {
	if !b.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized allocation')
	}
	if b.byte_len > u64(max_int) {
		return errors.new_literal(err_overflow, .invalid_input, 'allocation size exceeds max_int')
	}
	return MutView[u8]{
		ptr:   b.aligned_ptr
		count: int(b.byte_len)
		align: b.align
		valid: true
	}
}

// raw_ptr returns the aligned raw pointer (nil if invalid).
@[unsafe]
pub fn (b Allocation) raw_ptr() voidptr {
	return if b.is_valid() { voidptr(b.aligned_ptr) } else { unsafe { nil } }
}
