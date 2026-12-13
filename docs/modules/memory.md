# Module `memory` (P0 — Layer 0)

- **Import:** `import memory`
- **File:** `memory.v` (`module memory`)
- **Runtime imports:** `base.errors`, `base.resources`, `sync`, `sync.stdatomic` (vlib).
- **Canonical owner of:** `AliasPolicy`, `View[T]`, `MutView[T]`, `Buffer[T]`, `AlignedBuffer[T]`, `AllocatorConfig`, `AllocatorVTable`, `Allocator`, `Allocation`, plus checked alignment/overflow helpers and best-effort `zeroize_bytes`.

Provides explicit-lifetime contiguous and power-of-two aligned buffers, read-only default `View[T]` and exclusive-by-contract `MutView[T]`, explicit overlap-policy copying (`AliasPolicy`), and a bounded parametric `Allocator`. Does **not** claim compile-time borrow checking.

## Error Codes (`10000..10099`)

| Constant | Code | Category | Meaning |
|---|---|---|---|
| `err_invalid_size` | `10001` | `.invalid_input` | Zero/negative count, byte size, or invalid config capacity |
| `err_invalid_alignment` | `10002` | `.invalid_input` | Zero, non-power-of-two, or `> max_alignment` alignment |
| `err_out_of_bounds` | `10003` | `.invalid_input` | Index `< 0` or `>= len`, or invalid slice range `[start, end)` |
| `err_overlap_denied` | `10004` | `.conflict` | Overlapping source/destination rejected under `AliasPolicy.forbid_overlap` |
| `err_length_mismatch` | `10005` | `.invalid_input` | Destination view shorter than source view in `copy_into` |
| `err_overflow` | `10006` | `.invalid_input` | Checked `u64` / `int` size, offset, or alignment overflow |
| `err_uninitialized` | `10007` | `.invalid_input` | Operation on zero-value or destroyed buffer/view/allocator/allocation |
| `err_allocation_failed` | `10008` | `.unavailable` | Backing allocator or custom vtable returned null / failed |
| `err_limit_exceeded` | `10009` | `.limit_exceeded` | Allocation exceeds `AllocatorConfig.max_bytes` or `AllocatorConfig.max_allocations` (`buffer_with_budget`/`aligned_with_budget` propagate `base.resources` errors such as `4003`/`4004` verbatim) |
| `err_closed` | `10010` | `.closed` | Allocation attempted on a closed `Allocator` |
| `err_invalid_policy` | `10011` | `.invalid_input` | `.unset` `AliasPolicy` or invalid `AllocatorVTable` |
| `err_owner_mismatch` | `10012` | `.conflict` | `Allocator.release` called with an `Allocation` owned by a different allocator |

## Constants & Pure Arithmetic

- `pub const version = '0.1.1'` — module version matching `v.mod`.
- `pub const max_alignment = u64(1) << 20` (1 MiB upper ceiling for over-allocated aligned heap buffers).
- `pub fn align_of[T]() u64` — exact C-ABI natural alignment of `T` via `AlignProbe[T]` (`sizeof(AlignProbe[T]) - sizeof(T)`), O(1), 0 allocs.
- `pub fn is_power_of_two(n u64) bool` — O(1), 0 allocs.
- `pub fn is_aligned_addr(addr u64, align u64) !bool` — rejects non-power-of-two `align` with `err_invalid_alignment`.
- `pub fn align_up(value u64, align u64) !u64` — rejects non-power-of-two `align` and overflow (`err_overflow`).
- `pub fn align_down(value u64, align u64) !u64` — rejects non-power-of-two `align`.
- `pub fn padding_for(offset u64, align u64) !u64` — `align_up(offset, align)! - offset`.
- `pub fn checked_add_u64(a u64, b u64) !u64`, `pub fn checked_mul_u64(a u64, b u64) !u64`.
- `pub fn zeroize_bytes(mut dst []u8)` — best-effort byte zeroing hardened against compiler Dead-Store Elimination (DSE) under optimizing builds (`-prod` / `-O2` / `-O3`) via volatile byte stores (not a certified hardware/side-channel guarantee; CPU caches, register spills, and OS swap are external).

## Public Types & Operations

### `AliasPolicy`
- `pub enum AliasPolicy { unset, forbid_overlap, allow_overlap }`
- Zero value `.unset` fails closed with `err_invalid_policy`.
- `.allow_overlap` is the explicit, bounded exception to the general non-overlapping `View`/`MutView` contract during `copy_into` / `copy_from`.

### `View[T]` & `MutView[T]` (non-owning, 0 heap allocations)
- Zero value `View[T]{}` / `MutView[T]{}` has `is_valid() == false` (distinct from valid empty slices `count == 0, is_valid() == true`).
- No `destroy()` / `free()` method; invalidated immediately when the owner is reset/closed/destroyed (`mem-view-owner-free-uaf`).
- `subview(start, end)` / `subview_mut(start, end)` / `split_at_mut(mid)` compute shifted alignment via `gcd(base_align, byte_displacement)` (never falsely inheriting stronger base alignment across a non-zero offset).
- `View[T]`: `len() int`, `size_bytes() u64`, `alignment() u64`, `is_empty() bool`, `is_valid() bool`, `address() !u64`, `at(index int) !T`, `subview(start int, end int) !View[T]`, `copy_into(mut dst MutView[T], policy AliasPolicy) !int`, `clone_buffer() !Buffer[T]`, `@[unsafe] raw_ptr() voidptr`.
- `MutView[T]`: all read queries + `as_view() !View[T]`, `subview(start int, end int) !View[T]`, `subview_mut(start int, end int) !MutView[T]`, `split_at_mut(mid int) !(MutView[T], MutView[T])`, `set(index int, value T) !`, `fill(value T) !`, `copy_from(src View[T], policy AliasPolicy) !int`, `@[unsafe] raw_mut_ptr() voidptr`.
- `@[unsafe] unsafe_view_from_ptr[T](ptr voidptr, count int, align u64) !View[T]` and `@[unsafe] unsafe_mut_view_from_ptr[T](ptr voidptr, count int, align u64) !MutView[T]` — require power-of-two `align >= align_of[T]()`, `count >= 0`, non-nil when `count > 0`, and `u64(ptr) % align == 0`.

### `Buffer[T]` & `AlignedBuffer[T]` (single-owner contiguous heap buffers)
- Supported `T` domain: trivially copyable value storage (POD / fixed-size structs). `destroy()` frees only `raw_base` via `unsafe { free(raw_base) }` and never calls element destructors (see `mem-typed-array-uaf`, `mem-borrowed-slice-uaf`, and `mem-elem-deep-free-uaf`).
- `buffer[T](count int) !Buffer[T]` — allocates `count > 0` zero-initialized elements at `>= align_of[T]()`; O(n).
- `buffer_with_budget[T](count int, mut budget resources.Budget) !Buffer[T]` — reserves checked backing footprint from `budget`, releasing the lease on `destroy()`.
- `aligned[T](count int, align u64) !AlignedBuffer[T]` — allocates `count > 0` zero-initialized elements at verified power-of-two `align >= align_of[T]()` and `<= max_alignment` (`address()! % align == 0`).
- `aligned_with_budget[T](count int, align u64, mut budget resources.Budget) !AlignedBuffer[T]` — reserves over-allocated backing footprint (`byte_size + align - 1`) from `budget`.
- `AlignedBuffer[T].into_buffer() !Buffer[T]` — O(1) zero-copy ownership transfer into `Buffer[T]`, zeroing the `AlignedBuffer` receiver.
- Methods on both: `len() int`, `size_bytes() u64`, `allocated_bytes() u64`, `alignment() u64`, `is_valid() bool`, `is_empty() bool`, `address() !u64`, `at(index int) !T`, `set(index int, value T) !`, `fill(value T) !`, `as_view() !View[T]`, `as_mut_view() !MutView[T]`, `view(start int, end int) !View[T]`, `mut_view(start int, end int) !MutView[T]`, `copy_into(mut dst MutView[T], policy AliasPolicy) !int`, `clone() !Buffer[T]` / `clone() !AlignedBuffer[T]`, `zeroize() !`, `destroy()`.

### `Allocator`, `AllocatorStats`, & `Allocation` (bounded parametric allocator)
- `AllocatorConfig { max_bytes u64, max_alignment u64, max_allocations int }` — all strictly positive, `max_alignment` power of two `<= max_alignment`; `max_bytes` bounds physical backing footprint (`reserved_bytes`, i.e. `byte_len + align - 1`).
- `AllocatorVTable { alloc_fn fn (voidptr, u64) voidptr, free_fn fn (voidptr, voidptr), user_data voidptr }` — zero-boxing custom backend / fault-injection seam. Callbacks execute **outside** `AllocatorState.mtx`; `user_data` must outlive every live `Allocation`.
- `AllocatorStats { allocator_id u64, epoch u64, max_bytes u64, live_bytes u64, reserved_bytes u64, live_allocations u64, total_allocations u64, total_frees u64, total_payload_bytes_allocated u64, total_payload_bytes_freed u64, total_backing_bytes_allocated u64, total_backing_bytes_freed u64, peak_live_bytes u64, counters_overflowed bool, closed bool }` — atomic single-lock telemetry snapshot via `stats()`:
  - **Allocator-scoped coverage:** `AllocatorStats` observes **only** allocations issued through that specific `Allocator` instance; it does **not** observe direct `memory.Buffer[T]`, `memory.AlignedBuffer[T]`, or raw `vcalloc` allocations that do not go through `Allocator`.
  - `allocator_id` carries the unique non-zero `AllocatorState.id` (`0` for zero-value/destroyed handles); `epoch` is initialized to `1` (`0` for zero-value/destroyed handles) for future rotation compatibility.
  - Cumulative allocation counters (`total_allocations`, `total_payload_bytes_allocated`, `total_backing_bytes_allocated`) and `peak_live_bytes` update only when a slot transitions to `.live` (never on failed reservations or rollbacks). Cumulative free counters (`total_frees`, `total_payload_bytes_freed`, `total_backing_bytes_freed`) update when a slot is removed from the live set.
  - While `!counters_overflowed`, snapshots strictly satisfy `total_allocations - total_frees == live_allocations`, `total_payload_bytes_allocated - total_payload_bytes_freed == live_bytes`, and `peak_live_bytes >= live_bytes`. Cumulative `u64` additions use `checked_add_u64` and saturate at `max_u64` while latching `counters_overflowed = true`, never failing a valid `alloc()` or `close()`/`release()`.
- `new_heap_allocator(cfg AllocatorConfig) !Allocator`
- `new_budgeted_allocator(cfg AllocatorConfig, mut parent resources.Budget) !Allocator` — owns an internal `resources.new_child_budget(mut parent, ...)` with limits `cfg.max_bytes` and `max_active_leases = cfg.max_allocations` (never stores a raw `&resources.Budget` pointer, so destroying `parent` cannot dangle!).
- `new_custom_allocator(cfg AllocatorConfig, vtable AllocatorVTable) !Allocator`
- `Allocator`: `alloc(size u64, align u64) !Allocation`, `release(mut block Allocation) !` (owner-verified wrapper rejecting foreign blocks with `err_owner_mismatch`, delegating to `block.close()`), `stats() AllocatorStats`, locked getters `live_bytes() u64`, `reserved_bytes() u64`, `live_allocations() u64`, `max_bytes() u64`, `is_closed() bool`, `close()`, `destroy()`.
- `Allocation`: generation-checked opaque single-owner handle (`slot`, `generation`, `owner_id`, retained `state`):
  - `close()` — strictly idempotent late-release route; safe even **after** `allocator.close()` or `allocator.destroy()`!
  - `len() u64`, `alignment() u64`, `is_valid() bool` (generation-checked under lock), `address() !u64`, `as_byte_view() !View[u8]`, `as_mut_byte_view() !MutView[u8]`, `@[unsafe] raw_ptr() voidptr`.
