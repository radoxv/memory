# Module `memory.layout` (P2 — Layer 1)

- **Import:** `import memory.layout`
- **Directory:** `layout/` (`module layout`)
- **Runtime imports:** `memory`, `base.errors` (**0 dependency on `kernels` or `cpu`**).
- **Canonical owner of:** `FieldSpec`, `Layout`, `Padded[T]`, `PaddedArray[T]`, `BlockLayout`, `Blocks[T]`, `ColumnSpec`, `SoaColumns[T]`, `SoaLayout`.

Provides explicit alignment and padding audits (no silent ABI assumptions), false-sharing isolation with caller-specified `line_size`, AoSoA lane tiling with explicit tail handling, and equal-length Structure-of-Arrays containers and planners. Tensor shape/rank belongs in downstream `tensor`.

## Error Codes (`10100..10199`)

| Constant | Code | Category | Meaning |
|---|---|---|---|
| `err_invalid_layout` | `10101` | `.invalid_input` | Invalid alignment, zero size where forbidden, or invalid field/column spec |
| `err_invalid_lanes` | `10102` | `.invalid_input` | `lanes <= 0` or invalid AoSoA lane configuration |
| `err_invalid_line_size` | `10103` | `.invalid_input` | `line_size == 0`, non-power-of-two, or exceeds `memory.max_alignment` |
| `err_column_length_mismatch` | `10104` | `.invalid_input` | SoA column or interleaved AoS buffer length does not match `column_count * row_count` |
| `err_out_of_bounds` | `10105` | `.invalid_input` | Field, slot, block, column, or row index out of bounds |
| `err_overflow` | `10106` | `.invalid_input` | Checked byte size, offset, or stride overflow |
| `err_uninitialized` | `10107` | `.invalid_input` | Operation on zero-value or destroyed layout container |
| `err_limit_exceeded` | `10108` | `.limit_exceeded` | Count/footprint exceeds representable bounds |

## Public Types & Operations

### `FieldSpec` & `Layout` (Alignment & Padding Audit)
- `FieldSpec { size u64, align u64 }` — explicit caller-supplied field byte size (`> 0`) and power-of-two alignment (no silent C-ABI guesses).
- `from_size_align(size u64, align u64) !Layout` — single-element layout (`stride_bytes = align_up(size, align)`).
- `layout_of[T](align u64) !Layout` — combines compile-time `u64(sizeof(T))` with explicit caller-provided power-of-two `align`.
- `compute_layout(fields []FieldSpec) !Layout` — packs fields in declaration order with exact alignment padding and trailing struct tail padding:
  - `size_bytes() u64`, `alignment() u64`, `stride_bytes() u64`, `padding_bytes() u64`, `field_count() int`, `field_offset(index int) !u64`, `array_layout(count u64) !Layout`, `is_valid() bool`, `destroy()`.
  - Law: `sum(field.size) + padding_bytes() == size_bytes()`; `field_offset(i) % fields[i].align == 0`; `stride_bytes() % alignment() == 0`.

### `Padded[T]` & `PaddedArray[T]` (False-Sharing Isolation)
- Never hard-codes 64 bytes: callers pass explicit power-of-two `line_size >= memory.align_of[T]()` (e.g. `64` on x86-64, `128` on Apple Silicon / ARM Neoverse). `T` must be trivially copyable value storage.
- `padded[T](value T, line_size u64) !Padded[T]`:
  - Allocates aligned backing storage with `stride = align_up(max(sizeof(T), line_size), line_size)` so `address()! % line_size == 0` and the slot occupies whole cache lines exclusively.
  - Methods: `get() !T`, `set(value T) !`, `line_size() u64`, `stride_bytes() u64`, `address() !u64`, `is_valid() bool`, `destroy()`.
- `padded_array[T](count int, line_size u64) !PaddedArray[T]`:
  - Allocates `count > 0` slots spaced at exact stride `align_up(max(sizeof(T), line_size), line_size)` inside one `line_size`-aligned block (overflow-checked before allocation).
  - Methods: `len() int`, `line_size() u64`, `stride_bytes() u64`, `at(index int) !T`, `set(index int, value T) !`, `slot_address(index int) !u64`, `is_valid() bool`, `destroy()`.
  - Alignment does not replace atomics/synchronization; padding increases working set size.

### `BlockLayout` & `Blocks[T]` (AoSoA Tiling with Tail Handling)
- `new_block_layout(total_len int, lanes int) !BlockLayout` — pure value metadata (`total_len >= 0`, `lanes >= 1`; rejects `block_count * lanes > max_int` with `err_overflow`): `total_len()`, `lanes()`, `block_count()`, `full_block_count()`, `tail_len()`, `padded_len()`, `block_valid_len(block_idx int) !int`, `is_valid()`.
- `block[T](items []T, lanes int, align u64) !Blocks[T]` — copies `items` into an aligned contiguous buffer (`align >= memory.align_of[T]()`) padded to `block_count * lanes` with zero-initialized tail lanes. Empty inputs (`items.len == 0`) construct a valid empty `Blocks[T]` with `block_count() == 0` and 0 heap allocations.
- Methods: `len() int`, `lanes() int`, `alignment() u64`, `block_count() int`, `full_block_count() int`, `tail_len() int`, `block_valid_len(block_idx int) !int`, `block_view(block_idx int) !memory.View[T]`, `block_valid_view(block_idx int) !memory.View[T]`, `at(index int) !T`, `set(index int, value T) !`, `flatten_into(mut dst memory.MutView[T]) !int`, `is_valid() bool`, `destroy()`.

### `SoaColumns[T]` & `SoaLayout` (Structure of Arrays)
- `new_soa_columns[T](column_count int, row_count int, align u64) !SoaColumns[T]` — allocates `column_count > 0` aligned columns (`align >= memory.align_of[T]()`) of identical length `row_count >= 0`. When `row_count == 0`, `SoaColumns[T]` is valid with 0 per-column buffer allocations and `column_view`/`column_mut_view` return valid empty views (`len() == 0, is_valid() == true`).
  - Methods: `column_count() int`, `row_count() int`, `alignment() u64`, `column_view(col int) !memory.View[T]`, `column_mut_view(col int) !memory.MutView[T]`, `at(col int, row int) !T`, `set(col int, row int, value T) !`, `verify_equal_lengths() bool`, `transpose_from_aos(aos memory.View[T]) !`, `transpose_into_aos(mut aos memory.MutView[T]) !`, `is_valid() bool`, `destroy()`.
- `ColumnSpec { elem_size u64, align u64 }` and `new_soa_layout(cols []ColumnSpec, row_count u64) !SoaLayout` — heterogeneous SoA byte-offset planner for a single contiguous aligned slab:
  - Methods: `column_count() int`, `row_count() u64`, `column_offset(col int) !u64`, `column_size_bytes(col int) !u64`, `total_bytes() u64`, `max_alignment() u64`, `is_valid() bool`, `destroy()`.
