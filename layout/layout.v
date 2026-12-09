// Module layout provides explicit alignment/padding audits, false-sharing isolation
// with caller-supplied line sizes, AoSoA lane tiling with tail handling, and
// equal-length Structure-of-Arrays containers without depending on kernels or cpu.
module layout

import memory
import base.errors

// Local stable error codes for module layout (10100..10199).
pub const err_invalid_layout = 10101
pub const err_invalid_lanes = 10102
pub const err_invalid_line_size = 10103
pub const err_column_length_mismatch = 10104
pub const err_out_of_bounds = 10105
pub const err_overflow = 10106
pub const err_uninitialized = 10107
pub const err_limit_exceeded = 10108

fn map_aligned_alloc_code(code int) IError {
	if code == memory.err_overflow {
		return errors.new_literal(err_overflow, .invalid_input, 'allocation size overflow')
	}
	if code == memory.err_limit_exceeded {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'allocation limit exceeded')
	}
	return errors.new_literal(err_invalid_layout, .invalid_input, 'aligned allocation failed')
}

// FieldSpec declares a single field's explicit byte size (> 0) and power-of-two alignment.
pub struct FieldSpec {
pub:
	size  u64
	align u64
}

// Layout holds verified size, alignment, stride, padding, and per-field byte offsets.
// Zero value Layout{} is invalid (is_valid() == false).
// Single owner; call destroy() idempotently under -gc none.
pub struct Layout {
mut:
	size    u64
	align   u64
	stride  u64
	padding u64
	offsets []u64
	valid   bool
}

// from_size_align builds a single-element Layout from explicit size and power-of-two align.
pub fn from_size_align(size u64, align u64) !Layout {
	if size == 0 || !memory.is_power_of_two(align) {
		return errors.new_literal(err_invalid_layout, .invalid_input, 'invalid layout size or alignment')
	}
	stride := memory.align_up(size, align) or {
		unsafe {
			err.free()
		}
		return errors.new_literal(err_overflow, .invalid_input, 'layout stride overflow')
	}
	return Layout{
		size:    size
		align:   align
		stride:  stride
		padding: stride - size
		valid:   true
	}
}

// layout_of constructs a single-element Layout combining compile-time sizeof(T) with explicit align >= memory.align_of[T]().
pub fn layout_of[T](align u64) !Layout {
	if !memory.is_power_of_two(align) || align < memory.align_of[T]() {
		return errors.new_literal(err_invalid_layout, .invalid_input, 'invalid alignment for type')
	}
	return from_size_align(u64(sizeof(T)), align)
}

// compute_layout audits field offsets, internal padding, and trailing alignment padding.
pub fn compute_layout(fields []FieldSpec) !Layout {
	if fields.len == 0 {
		return errors.new_literal(err_invalid_layout, .invalid_input, 'fields must not be empty')
	}
	mut offsets := []u64{cap: fields.len}
	mut ok := false
	defer {
		if !ok {
			if offsets.cap > 0 {
				unsafe {
					offsets.free()
				}
			}
		}
	}
	mut cur := u64(0)
	mut max_align := u64(1)
	mut internal_pad := u64(0)
	for f in fields {
		if f.size == 0 || !memory.is_power_of_two(f.align) {
			return errors.new_literal(err_invalid_layout, .invalid_input, 'invalid field spec')
		}
		aligned_off := memory.align_up(cur, f.align) or {
			unsafe {
				err.free()
			}
			return errors.new_literal(err_overflow, .invalid_input, 'field offset overflow')
		}
		internal_pad += aligned_off - cur
		offsets << aligned_off
		cur = memory.checked_add_u64(aligned_off, f.size) or {
			unsafe {
				err.free()
			}
			return errors.new_literal(err_overflow, .invalid_input, 'layout size overflow')
		}
		if f.align > max_align {
			max_align = f.align
		}
	}
	total := memory.align_up(cur, max_align) or {
		unsafe {
			err.free()
		}
		return errors.new_literal(err_overflow, .invalid_input, 'layout total size overflow')
	}
	tail_pad := total - cur
	ok = true
	return Layout{
		size:    total
		align:   max_align
		stride:  total
		padding: internal_pad + tail_pad
		offsets: offsets
		valid:   true
	}
}

// size_bytes returns the aligned total struct/element byte size (0 if invalid).
pub fn (l &Layout) size_bytes() u64 {
	return if l.valid { l.size } else { 0 }
}

// alignment returns the effective power-of-two alignment (0 if invalid).
pub fn (l &Layout) alignment() u64 {
	return if l.valid { l.align } else { 0 }
}

// stride_bytes returns the array element stride (guaranteed divisible by alignment()).
pub fn (l &Layout) stride_bytes() u64 {
	return if l.valid { l.stride } else { 0 }
}

// padding_bytes returns total internal plus trailing padding bytes.
pub fn (l &Layout) padding_bytes() u64 {
	return if l.valid { l.padding } else { 0 }
}

// field_count returns the number of audited fields (0 for single-element or invalid layouts).
pub fn (l &Layout) field_count() int {
	return if l.valid { l.offsets.len } else { 0 }
}

// field_offset returns the verified aligned byte offset of field index.
pub fn (l &Layout) field_offset(index int) !u64 {
	if !l.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized layout')
	}
	if index < 0 || index >= l.offsets.len {
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'field index out of bounds')
	}
	return l.offsets[index]
}

// array_layout returns the checked contiguous layout for count elements of l.
pub fn (l &Layout) array_layout(count u64) !Layout {
	if !l.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized layout')
	}
	if count == 0 {
		return errors.new_literal(err_invalid_layout, .invalid_input, 'array count must be positive')
	}
	total := memory.checked_mul_u64(l.stride, count) or {
		unsafe {
			err.free()
		}
		return errors.new_literal(err_overflow, .invalid_input, 'array layout size overflow')
	}
	return Layout{
		size:    total
		align:   l.align
		stride:  total
		padding: 0
		valid:   true
	}
}

// is_valid reports whether l was validly constructed.
pub fn (l &Layout) is_valid() bool {
	return l.valid
}

// destroy releases owned offset metadata idempotently under -gc none.
pub fn (mut l Layout) destroy() {
	if l.offsets.cap > 0 {
		unsafe {
			l.offsets.free()
		}
	}
	l = Layout{}
}

// Padded isolates a single trivially-copyable value on dedicated cache lines of caller-supplied line_size.
// Zero value Padded[T]{} is invalid (is_valid() == false).
// Single owner; call destroy() idempotently under -gc none.
pub struct Padded[T] {
mut:
	buf     memory.AlignedBuffer[u8]
	line_sz u64
	stride  u64
	valid   bool
}

// padded allocates a cache-line-isolated slot storing value at power-of-two line_size >= memory.align_of[T]().
pub fn padded[T](value T, line_size u64) !Padded[T] {
	if !memory.is_power_of_two(line_size) || line_size > memory.max_alignment
		|| line_size < memory.align_of[T]() {
		return errors.new_literal(err_invalid_line_size, .invalid_input, 'invalid cache line size')
	}
	elem_sz := u64(sizeof(T))
	base_span := if elem_sz > line_size { elem_sz } else { line_size }
	stride := memory.align_up(base_span, line_size) or {
		unsafe {
			err.free()
		}
		return errors.new_literal(err_overflow, .invalid_input, 'padded stride overflow')
	}
	if stride > u64(max_int) {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'padded stride exceeds max_int')
	}
	mut buf := memory.aligned[u8](int(stride), line_size) or {
		code := err.code()
		unsafe {
			err.free()
		}
		return map_aligned_alloc_code(code)
	}
	mut mv := buf.as_mut_view() or {
		unsafe {
			err.free()
		}
		buf.destroy()
		return errors.new_literal(err_uninitialized, .invalid_input, 'failed to access padded storage')
	}
	unsafe {
		mut p := &T(mv.raw_mut_ptr())
		*p = value
	}
	return Padded[T]{
		buf:     buf
		line_sz: line_size
		stride:  stride
		valid:   true
	}
}

// get returns the stored value, failing with err_uninitialized if invalid.
pub fn (p &Padded[T]) get() !T {
	if !p.valid || !p.buf.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized padded slot')
	}
	v := p.buf.as_view() or {
		unsafe {
			err.free()
		}
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized padded slot')
	}
	return unsafe { *(&T(v.raw_ptr())) }
}

// set overwrites the stored value, failing with err_uninitialized if invalid.
pub fn (mut p Padded[T]) set(value T) ! {
	if !p.valid || !p.buf.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized padded slot')
	}
	mut mv := p.buf.as_mut_view() or {
		unsafe {
			err.free()
		}
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized padded slot')
	}
	unsafe {
		mut ptr := &T(mv.raw_mut_ptr())
		*ptr = value
	}
}

// line_size returns the configured isolation line size in bytes (0 if invalid).
pub fn (p &Padded[T]) line_size() u64 {
	return if p.valid { p.line_sz } else { 0 }
}

// stride_bytes returns the aligned byte footprint occupied by the slot.
pub fn (p &Padded[T]) stride_bytes() u64 {
	return if p.valid { p.stride } else { 0 }
}

// address returns the aligned base address (guaranteed divisible by line_size()).
pub fn (p &Padded[T]) address() !u64 {
	if !p.valid || !p.buf.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized padded slot')
	}
	return p.buf.address() or {
		unsafe {
			err.free()
		}
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized padded slot')
	}
}

// is_valid reports whether p owns live storage.
pub fn (p &Padded[T]) is_valid() bool {
	return p.valid
}

// destroy releases backing storage idempotently under -gc none.
pub fn (mut p Padded[T]) destroy() {
	p.buf.destroy()
	p = Padded[T]{}
}

// PaddedArray stores count trivially-copyable values with every slot isolated on distinct cache lines.
// Zero value PaddedArray[T]{} is invalid (is_valid() == false).
// Single owner; call destroy() idempotently under -gc none.
pub struct PaddedArray[T] {
mut:
	buf     memory.AlignedBuffer[u8]
	count   int
	line_sz u64
	stride  u64
	valid   bool
}

// padded_array allocates count > 0 zero-initialized cache-line-isolated slots at power-of-two line_size >= memory.align_of[T]().
pub fn padded_array[T](count int, line_size u64) !PaddedArray[T] {
	if count <= 0 {
		return errors.new_literal(err_invalid_layout, .invalid_input, 'padded_array count must be positive')
	}
	if !memory.is_power_of_two(line_size) || line_size > memory.max_alignment
		|| line_size < memory.align_of[T]() {
		return errors.new_literal(err_invalid_line_size, .invalid_input, 'invalid cache line size')
	}
	elem_sz := u64(sizeof(T))
	base_span := if elem_sz > line_size { elem_sz } else { line_size }
	stride := memory.align_up(base_span, line_size) or {
		unsafe {
			err.free()
		}
		return errors.new_literal(err_overflow, .invalid_input, 'padded_array stride overflow')
	}
	total_bytes := memory.checked_mul_u64(u64(count), stride) or {
		unsafe {
			err.free()
		}
		return errors.new_literal(err_overflow, .invalid_input, 'padded_array size overflow')
	}
	if total_bytes > u64(max_int) {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'padded_array size exceeds max_int')
	}
	buf := memory.aligned[u8](int(total_bytes), line_size) or {
		code := err.code()
		unsafe {
			err.free()
		}
		return map_aligned_alloc_code(code)
	}
	return PaddedArray[T]{
		buf:     buf
		count:   count
		line_sz: line_size
		stride:  stride
		valid:   true
	}
}

// len returns the number of isolated slots (0 if invalid).
pub fn (a &PaddedArray[T]) len() int {
	return if a.valid { a.count } else { 0 }
}

// line_size returns the configured isolation line size in bytes.
pub fn (a &PaddedArray[T]) line_size() u64 {
	return if a.valid { a.line_sz } else { 0 }
}

// stride_bytes returns the exact byte distance between consecutive slots.
pub fn (a &PaddedArray[T]) stride_bytes() u64 {
	return if a.valid { a.stride } else { 0 }
}

// at reads slot index, failing with err_uninitialized or err_out_of_bounds.
pub fn (a &PaddedArray[T]) at(index int) !T {
	if !a.valid || !a.buf.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized padded_array')
	}
	if index < 0 || index >= a.count {
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'padded_array index out of bounds')
	}
	v := a.buf.as_view() or {
		unsafe {
			err.free()
		}
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized padded_array')
	}
	slot_addr := u64(unsafe { v.raw_ptr() }) + u64(index) * a.stride
	return unsafe { *(&T(voidptr(slot_addr))) }
}

// set writes value into slot index; unchanged on error.
pub fn (mut a PaddedArray[T]) set(index int, value T) ! {
	if !a.valid || !a.buf.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized padded_array')
	}
	if index < 0 || index >= a.count {
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'padded_array index out of bounds')
	}
	mut mv := a.buf.as_mut_view() or {
		unsafe {
			err.free()
		}
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized padded_array')
	}
	slot_addr := u64(unsafe { mv.raw_mut_ptr() }) + u64(index) * a.stride
	unsafe {
		mut ptr := &T(voidptr(slot_addr))
		*ptr = value
	}
}

// slot_address returns the aligned address of slot index (divisible by line_size()).
pub fn (a &PaddedArray[T]) slot_address(index int) !u64 {
	if !a.valid || !a.buf.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized padded_array')
	}
	if index < 0 || index >= a.count {
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'padded_array index out of bounds')
	}
	base_addr := a.buf.address() or {
		unsafe {
			err.free()
		}
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized padded_array')
	}
	return base_addr + u64(index) * a.stride
}

// is_valid reports whether a owns live storage.
pub fn (a &PaddedArray[T]) is_valid() bool {
	return a.valid
}

// destroy releases backing storage idempotently under -gc none.
pub fn (mut a PaddedArray[T]) destroy() {
	a.buf.destroy()
	a = PaddedArray[T]{}
}

// BlockLayout describes AoSoA lane tiling and explicit tail geometry (0 heap allocations).
// Constructor rejects any configuration where block_count * lanes would exceed max_int.
pub struct BlockLayout {
	total      int
	lane_width int
	blocks     int
	full_cnt   int
	tail       int
	padded     int
	valid      bool
}

// new_block_layout computes AoSoA block geometry for total_len >= 0 and lanes >= 1.
// Rejects padded_len > max_int with err_overflow so padded_len() can never overflow int.
pub fn new_block_layout(total_len int, lanes int) !BlockLayout {
	if total_len < 0 {
		return errors.new_literal(err_invalid_layout, .invalid_input, 'total_len must be non-negative')
	}
	if lanes <= 0 {
		return errors.new_literal(err_invalid_lanes, .invalid_input, 'lanes must be positive')
	}
	if total_len == 0 {
		return BlockLayout{
			total:      0
			lane_width: lanes
			blocks:     0
			full_cnt:   0
			tail:       0
			padded:     0
			valid:      true
		}
	}
	full_cnt := total_len / lanes
	tail := total_len % lanes
	blocks := full_cnt + if tail > 0 { 1 } else { 0 }
	padded_u64 := memory.checked_mul_u64(u64(blocks), u64(lanes)) or {
		unsafe {
			err.free()
		}
		return errors.new_literal(err_overflow, .invalid_input, 'block padded length overflow')
	}
	if padded_u64 > u64(max_int) {
		return errors.new_literal(err_overflow, .invalid_input, 'block padded length exceeds max_int')
	}
	return BlockLayout{
		total:      total_len
		lane_width: lanes
		blocks:     blocks
		full_cnt:   full_cnt
		tail:       tail
		padded:     int(padded_u64)
		valid:      true
	}
}

// total_len returns the logical element count.
pub fn (b BlockLayout) total_len() int {
	return if b.valid { b.total } else { 0 }
}

// lanes returns the fixed lane count per block.
pub fn (b BlockLayout) lanes() int {
	return if b.valid { b.lane_width } else { 0 }
}

// block_count returns the total number of blocks (including any partial tail block).
pub fn (b BlockLayout) block_count() int {
	return if b.valid { b.blocks } else { 0 }
}

// full_block_count returns the number of completely populated blocks.
pub fn (b BlockLayout) full_block_count() int {
	return if b.valid { b.full_cnt } else { 0 }
}

// tail_len returns the number of valid elements in the partial tail block (0 if exact multiple).
pub fn (b BlockLayout) tail_len() int {
	return if b.valid { b.tail } else { 0 }
}

// padded_len returns verified block_count() * lanes() (guaranteed <= max_int).
pub fn (b BlockLayout) padded_len() int {
	return if b.valid { b.padded } else { 0 }
}

// block_valid_len returns the number of valid elements in block_idx.
pub fn (b BlockLayout) block_valid_len(block_idx int) !int {
	if !b.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized block layout')
	}
	if block_idx < 0 || block_idx >= b.blocks {
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'block index out of bounds')
	}
	if block_idx < b.full_cnt {
		return b.lane_width
	}
	return b.tail
}

// is_valid reports whether b was validly constructed.
pub fn (b BlockLayout) is_valid() bool {
	return b.valid
}

// Blocks stores trivially-copyable elements in aligned AoSoA lane-sized blocks with zero-filled tail padding.
// Empty inputs (items.len == 0) construct a valid empty Blocks[T] with block_count() == 0 and 0 heap allocations.
// Zero value Blocks[T]{} is invalid (is_valid() == false).
// Single owner; call destroy() idempotently under -gc none.
pub struct Blocks[T] {
mut:
	geom  BlockLayout
	align u64
	buf   memory.AlignedBuffer[T]
	valid bool
}

// block packs items into aligned AoSoA blocks of lanes >= 1 with explicit power-of-two align >= memory.align_of[T]().
pub fn block[T](items []T, lanes int, align u64) !Blocks[T] {
	if !memory.is_power_of_two(align) || align < memory.align_of[T]() || align > memory.max_alignment {
		return errors.new_literal(err_invalid_layout, .invalid_input, 'invalid alignment for blocks')
	}
	geom := new_block_layout(items.len, lanes)!
	if items.len == 0 {
		return Blocks[T]{
			geom:  geom
			align: align
			valid: true
		}
	}
	mut buf := memory.aligned[T](geom.padded_len(), align) or {
		code := err.code()
		unsafe {
			err.free()
		}
		return map_aligned_alloc_code(code)
	}
	mut mv := buf.as_mut_view() or {
		unsafe {
			err.free()
		}
		buf.destroy()
		return errors.new_literal(err_uninitialized, .invalid_input, 'failed to access blocks storage')
	}
	unsafe {
		mut dst := &T(mv.raw_mut_ptr())
		for i := 0; i < items.len; i++ {
			dst[i] = items[i]
		}
	}
	return Blocks[T]{
		geom:  geom
		align: align
		buf:   buf
		valid: true
	}
}

// len returns the logical element count.
pub fn (b &Blocks[T]) len() int {
	return if b.valid { b.geom.total_len() } else { 0 }
}

// lanes returns the fixed lane count per block.
pub fn (b &Blocks[T]) lanes() int {
	return if b.valid { b.geom.lanes() } else { 0 }
}

// alignment returns the configured power-of-two buffer alignment.
pub fn (b &Blocks[T]) alignment() u64 {
	return if b.valid { b.align } else { 0 }
}

// block_count returns the number of blocks (0 if empty).
pub fn (b &Blocks[T]) block_count() int {
	return if b.valid { b.geom.block_count() } else { 0 }
}

// full_block_count returns the number of full blocks.
pub fn (b &Blocks[T]) full_block_count() int {
	return if b.valid { b.geom.full_block_count() } else { 0 }
}

// tail_len returns the valid element count in the trailing partial block (0 if exact multiple).
pub fn (b &Blocks[T]) tail_len() int {
	return if b.valid { b.geom.tail_len() } else { 0 }
}

// block_valid_len returns the valid element count in block_idx.
pub fn (b &Blocks[T]) block_valid_len(block_idx int) !int {
	if !b.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized blocks')
	}
	return b.geom.block_valid_len(block_idx)
}

// block_view returns the full lanes()-wide view for block_idx (tail lanes are zero-filled).
pub fn (b &Blocks[T]) block_view(block_idx int) !memory.View[T] {
	if !b.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized blocks')
	}
	if block_idx < 0 || block_idx >= b.geom.block_count() {
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'block index out of bounds')
	}
	start := block_idx * b.geom.lanes()
	end := start + b.geom.lanes()
	return b.buf.view(start, end) or {
		unsafe {
			err.free()
		}
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized blocks buffer')
	}
}

// block_valid_view returns only the valid elements [0, block_valid_len) of block_idx.
pub fn (b &Blocks[T]) block_valid_view(block_idx int) !memory.View[T] {
	if !b.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized blocks')
	}
	span := b.geom.block_valid_len(block_idx)!
	start := block_idx * b.geom.lanes()
	return b.buf.view(start, start + span) or {
		unsafe {
			err.free()
		}
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized blocks buffer')
	}
}

// at reads the logical element at index in [0, len()).
pub fn (b &Blocks[T]) at(index int) !T {
	if !b.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized blocks')
	}
	if index < 0 || index >= b.geom.total_len() {
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'blocks index out of bounds')
	}
	return b.buf.at(index) or {
		unsafe {
			err.free()
		}
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'blocks index out of bounds')
	}
}

// set writes the logical element at index in [0, len()); unchanged on error.
pub fn (mut b Blocks[T]) set(index int, value T) ! {
	if !b.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized blocks')
	}
	if index < 0 || index >= b.geom.total_len() {
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'blocks index out of bounds')
	}
	b.buf.set(index, value) or {
		unsafe {
			err.free()
		}
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'blocks index out of bounds')
	}
}

// flatten_into copies all logical elements (excluding tail padding) into dst.
pub fn (b &Blocks[T]) flatten_into(mut dst memory.MutView[T]) !int {
	if !b.valid || !dst.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized blocks or destination view')
	}
	total := b.geom.total_len()
	if dst.len() < total {
		return errors.new_literal(err_column_length_mismatch, .invalid_input, 'destination view is shorter than blocks')
	}
	if total == 0 {
		return 0
	}
	src := b.buf.view(0, total) or {
		unsafe {
			err.free()
		}
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized blocks buffer')
	}
	return src.copy_into(mut dst, .forbid_overlap) or {
		code := err.code()
		unsafe {
			err.free()
		}
		if code == memory.err_length_mismatch {
			return errors.new_literal(err_column_length_mismatch, .invalid_input, 'destination view is shorter than blocks')
		}
		return errors.new_literal(err_invalid_layout, .invalid_input, 'flatten_into copy failed')
	}
}

// is_valid reports whether b was validly constructed.
pub fn (b &Blocks[T]) is_valid() bool {
	return b.valid
}

// destroy releases backing storage idempotently under -gc none.
pub fn (mut b Blocks[T]) destroy() {
	b.buf.destroy()
	b = Blocks[T]{}
}

// SoaColumns stores column_count homogeneous aligned columns guaranteed to have equal row_count.
// When row_count == 0, s is valid with 0 per-column buffer allocations and column_view/column_mut_view
// return valid empty views (len() == 0, is_valid() == true).
// Zero value SoaColumns[T]{} is invalid (is_valid() == false).
// Single owner; call destroy() idempotently under -gc none.
pub struct SoaColumns[T] {
mut:
	cols      []memory.AlignedBuffer[T]
	col_count int
	rows      int
	align     u64
	valid     bool
}

// new_soa_columns allocates column_count > 0 aligned columns of identical row_count >= 0 at align >= memory.align_of[T]().
pub fn new_soa_columns[T](column_count int, row_count int, align u64) !SoaColumns[T] {
	if column_count <= 0 || row_count < 0 {
		return errors.new_literal(err_invalid_layout, .invalid_input, 'invalid SoA dimensions')
	}
	if !memory.check_array_metadata_cap(column_count, u64(sizeof(memory.AlignedBuffer[T]))) {
		return errors.new_literal(err_overflow, .invalid_input, 'SoA column_count metadata footprint exceeds max_int')
	}
	if !memory.is_power_of_two(align) || align < memory.align_of[T]() || align > memory.max_alignment {
		return errors.new_literal(err_invalid_layout, .invalid_input, 'invalid SoA alignment')
	}
	if row_count == 0 {
		return SoaColumns[T]{
			col_count: column_count
			rows:      0
			align:     align
			valid:     true
		}
	}
	mut cols := []memory.AlignedBuffer[T]{cap: column_count}
	mut ok := false
	defer {
		if !ok {
			for mut c in cols {
				c.destroy()
			}
			unsafe {
				cols.free()
			}
		}
	}
	for _ in 0 .. column_count {
		col_buf := memory.aligned[T](row_count, align) or {
			code := err.code()
			unsafe {
				err.free()
			}
			return map_aligned_alloc_code(code)
		}
		cols << col_buf
	}
	ok = true
	return SoaColumns[T]{
		cols:      cols
		col_count: column_count
		rows:      row_count
		align:     align
		valid:     true
	}
}

// column_count returns the number of columns (0 if invalid).
pub fn (s &SoaColumns[T]) column_count() int {
	return if s.valid { s.col_count } else { 0 }
}

// row_count returns the common length of every column (0 if invalid or empty).
pub fn (s &SoaColumns[T]) row_count() int {
	return if s.valid { s.rows } else { 0 }
}

// alignment returns the configured power-of-two column alignment.
pub fn (s &SoaColumns[T]) alignment() u64 {
	return if s.valid { s.align } else { 0 }
}

// column_view returns a non-owning read-only View[T] of column col (valid empty view when row_count == 0).
pub fn (s &SoaColumns[T]) column_view(col int) !memory.View[T] {
	if !s.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized SoaColumns')
	}
	if col < 0 || col >= s.col_count {
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'column index out of bounds')
	}
	if s.rows == 0 {
		return unsafe {
			memory.unsafe_view_from_ptr[T](nil, 0, s.align) or {
				err.free()
				return errors.new_literal(err_invalid_layout, .invalid_input, 'invalid empty column view')
			}
		}
	}
	return s.cols[col].as_view() or {
		unsafe {
			err.free()
		}
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized SoA column')
	}
}

// column_mut_view returns a non-owning mutable MutView[T] of column col (valid empty view when row_count == 0).
pub fn (mut s SoaColumns[T]) column_mut_view(col int) !memory.MutView[T] {
	if !s.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized SoaColumns')
	}
	if col < 0 || col >= s.col_count {
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'column index out of bounds')
	}
	if s.rows == 0 {
		return unsafe {
			memory.unsafe_mut_view_from_ptr[T](nil, 0, s.align) or {
				err.free()
				return errors.new_literal(err_invalid_layout, .invalid_input, 'invalid empty column mut view')
			}
		}
	}
	return s.cols[col].as_mut_view() or {
		unsafe {
			err.free()
		}
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized SoA column')
	}
}

// at reads element (col, row), failing on invalid container or out-of-bounds indices.
pub fn (s &SoaColumns[T]) at(col int, row int) !T {
	if !s.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized SoaColumns')
	}
	if col < 0 || col >= s.col_count || row < 0 || row >= s.rows {
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'SoA index out of bounds')
	}
	return s.cols[col].at(row) or {
		unsafe {
			err.free()
		}
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'SoA index out of bounds')
	}
}

// set writes element (col, row); state unchanged on error.
pub fn (mut s SoaColumns[T]) set(col int, row int, value T) ! {
	if !s.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized SoaColumns')
	}
	if col < 0 || col >= s.col_count || row < 0 || row >= s.rows {
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'SoA index out of bounds')
	}
	s.cols[col].set(row, value) or {
		unsafe {
			err.free()
		}
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'SoA index out of bounds')
	}
}

// verify_equal_lengths checks that s is valid and every column matches row_count().
pub fn (s &SoaColumns[T]) verify_equal_lengths() bool {
	if !s.valid {
		return false
	}
	if s.rows == 0 {
		return s.cols.len == 0
	}
	if s.cols.len != s.col_count {
		return false
	}
	for c in s.cols {
		if !c.is_valid() || c.len() != s.rows {
			return false
		}
	}
	return true
}

// transpose_from_aos populates columns from an interleaved AoS view of length column_count * row_count.
// Error-atomic: columns are unchanged on length mismatch or uninitialized inputs.
pub fn (mut s SoaColumns[T]) transpose_from_aos(aos memory.View[T]) ! {
	if !s.valid || !aos.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized SoaColumns or AoS view')
	}
	expected := u64(s.col_count) * u64(s.rows)
	if u64(aos.len()) != expected {
		return errors.new_literal(err_column_length_mismatch, .invalid_input, 'AoS view length does not match column_count * row_count')
	}
	if s.rows == 0 {
		return
	}
	for r := 0; r < s.rows; r++ {
		for c := 0; c < s.col_count; c++ {
			val := aos.at(r * s.col_count + c) or {
				unsafe {
					err.free()
				}
				return errors.new_literal(err_out_of_bounds, .invalid_input, 'AoS read out of bounds')
			}
			s.cols[c].set(r, val) or {
				unsafe {
					err.free()
				}
				return errors.new_literal(err_out_of_bounds, .invalid_input, 'SoA write out of bounds')
			}
		}
	}
}

// transpose_into_aos writes planar columns into an interleaved AoS destination of length column_count * row_count.
pub fn (s &SoaColumns[T]) transpose_into_aos(mut aos memory.MutView[T]) ! {
	if !s.valid || !aos.is_valid() {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized SoaColumns or AoS view')
	}
	expected := u64(s.col_count) * u64(s.rows)
	if u64(aos.len()) != expected {
		return errors.new_literal(err_column_length_mismatch, .invalid_input, 'AoS destination length does not match column_count * row_count')
	}
	if s.rows == 0 {
		return
	}
	for r := 0; r < s.rows; r++ {
		for c := 0; c < s.col_count; c++ {
			val := s.cols[c].at(r) or {
				unsafe {
					err.free()
				}
				return errors.new_literal(err_out_of_bounds, .invalid_input, 'SoA read out of bounds')
			}
			aos.set(r * s.col_count + c, val) or {
				unsafe {
					err.free()
				}
				return errors.new_literal(err_out_of_bounds, .invalid_input, 'AoS write out of bounds')
			}
		}
	}
}

// is_valid reports whether s was validly constructed.
pub fn (s &SoaColumns[T]) is_valid() bool {
	return s.valid
}

// destroy frees every column buffer and the column table idempotently under -gc none.
pub fn (mut s SoaColumns[T]) destroy() {
	for i in 0 .. s.cols.len {
		s.cols[i].destroy()
	}
	if s.cols.cap > 0 {
		unsafe {
			s.cols.free()
		}
	}
	s = SoaColumns[T]{}
}

// ColumnSpec describes one heterogeneous SoA column's element size (> 0) and power-of-two alignment.
pub struct ColumnSpec {
pub:
	elem_size u64
	align     u64
}

// SoaLayout plans aligned non-overlapping column offsets for heterogeneous SoA in a single slab.
// Zero value SoaLayout{} is invalid (is_valid() == false).
// Single owner; call destroy() idempotently under -gc none.
pub struct SoaLayout {
mut:
	rows      u64
	offsets   []u64
	col_sizes []u64
	total     u64
	max_align u64
	valid     bool
}

// new_soa_layout computes aligned byte offsets and total slab size for cols across row_count rows.
pub fn new_soa_layout(cols []ColumnSpec, row_count u64) !SoaLayout {
	if cols.len == 0 {
		return errors.new_literal(err_invalid_layout, .invalid_input, 'columns must not be empty')
	}
	mut offsets := []u64{cap: cols.len}
	mut col_sizes := []u64{cap: cols.len}
	mut ok := false
	defer {
		if !ok {
			if offsets.cap > 0 {
				unsafe {
					offsets.free()
				}
			}
			if col_sizes.cap > 0 {
				unsafe {
					col_sizes.free()
				}
			}
		}
	}
	mut cur := u64(0)
	mut max_align := u64(1)
	for c in cols {
		if c.elem_size == 0 || !memory.is_power_of_two(c.align) {
			return errors.new_literal(err_invalid_layout, .invalid_input, 'invalid SoA column spec')
		}
		col_bytes := memory.checked_mul_u64(c.elem_size, row_count) or {
			unsafe {
				err.free()
			}
			return errors.new_literal(err_overflow, .invalid_input, 'SoA column size overflow')
		}
		aligned_off := memory.align_up(cur, c.align) or {
			unsafe {
				err.free()
			}
			return errors.new_literal(err_overflow, .invalid_input, 'SoA column offset overflow')
		}
		offsets << aligned_off
		col_sizes << col_bytes
		cur = memory.checked_add_u64(aligned_off, col_bytes) or {
			unsafe {
				err.free()
			}
			return errors.new_literal(err_overflow, .invalid_input, 'SoA layout size overflow')
		}
		if c.align > max_align {
			max_align = c.align
		}
	}
	total := memory.align_up(cur, max_align) or {
		unsafe {
			err.free()
		}
		return errors.new_literal(err_overflow, .invalid_input, 'SoA total size overflow')
	}
	ok = true
	return SoaLayout{
		rows:      row_count
		offsets:   offsets
		col_sizes: col_sizes
		total:     total
		max_align: max_align
		valid:     true
	}
}

// column_count returns the number of planned columns (0 if invalid).
pub fn (l &SoaLayout) column_count() int {
	return if l.valid { l.offsets.len } else { 0 }
}

// row_count returns the planned row count shared by all columns.
pub fn (l &SoaLayout) row_count() u64 {
	return if l.valid { l.rows } else { 0 }
}

// column_offset returns the aligned byte offset of column col within the slab.
pub fn (l &SoaLayout) column_offset(col int) !u64 {
	if !l.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized SoaLayout')
	}
	if col < 0 || col >= l.offsets.len {
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'column index out of bounds')
	}
	return l.offsets[col]
}

// column_size_bytes returns the byte span of column col (elem_size * row_count).
pub fn (l &SoaLayout) column_size_bytes(col int) !u64 {
	if !l.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized SoaLayout')
	}
	if col < 0 || col >= l.col_sizes.len {
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'column index out of bounds')
	}
	return l.col_sizes[col]
}

// total_bytes returns the total aligned slab size in bytes.
pub fn (l &SoaLayout) total_bytes() u64 {
	return if l.valid { l.total } else { 0 }
}

// max_alignment returns the maximum alignment required by any column.
pub fn (l &SoaLayout) max_alignment() u64 {
	return if l.valid { l.max_align } else { 0 }
}

// is_valid reports whether l was validly constructed.
pub fn (l &SoaLayout) is_valid() bool {
	return l.valid
}

// destroy frees owned offset/size tables idempotently under -gc none.
pub fn (mut l SoaLayout) destroy() {
	if l.offsets.cap > 0 {
		unsafe {
			l.offsets.free()
		}
	}
	if l.col_sizes.cap > 0 {
		unsafe {
			l.col_sizes.free()
		}
	}
	l = SoaLayout{}
}
