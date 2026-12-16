# Module `memory.pool` (P2 — Layer 1)

- **Import:** `import memory.pool`
- **Directory:** `pool/` (`module pool`)
- **Runtime imports:** `memory`, `base.errors`, `base.resources`, `sync`, `sync.stdatomic` (vlib).
- **Canonical owner of:** `PoolConfig`, `PoolStats`, `Pool[T]`, `Lease[T]`, `PoolMagazineConfig`, `PoolMagazine[T]`, `SizeClass`, `SpillPolicy`, `BufferPoolConfig`, `BufferPool`, `BufferLease`, `SlabConfig`, `Slab[T]`, `SlotToken`, `TlsfConfig`, `TlsfHandle`, `TlsfReallocOutcome`, `TlsfStats`, `TlsfAllocator`.

Provides fixed-capacity homogeneous object pools with opaque ref-counted idempotent leases, caller-owned per-worker batch-transfer magazines, size-classed aligned byte buffer pools with explicit spill and zeroization policies, bitmap-backed slabs with generation-checked slot tokens, and an O(1) Two-Level Segregated Fit (TLSF) fixed-buffer variable-size allocator.

## Error Codes (`10300..10399`)

| Constant | Code | Category | Meaning |
|---|---|---|---|
| `err_invalid_config` | `10301` | `.invalid_input` | Non-positive capacity, invalid alignment, empty/unsorted/duplicate size classes, or `.unset` `SpillPolicy` |
| `err_exhausted` | `10302` | `.limit_exceeded` | Central pool, size class, slab, or TLSF backing/handle capacity has no free slots available (note: slots cached inside live `PoolMagazine[T]` handles remain in `magazine_retained` until drained/flushed) |
| `err_closed` | `10303` | `.closed` | Acquire attempted on a closed `Pool[T]` or `BufferPool` |
| `err_uninitialized` | `10304` | `.invalid_input` | Operation on zero-value or destroyed pool, lease, or slab |
| `err_stale_handle` | `10305` | `.conflict` | Released/stale lease or stale/cross-slab `SlotToken` |
| `err_size_too_large` | `10306` | `.invalid_input` | Requested buffer size exceeds largest configured `SizeClass` |
| `err_out_of_bounds` | `10307` | `.invalid_input` | Offset/range or class/slot index out of bounds |
| `err_overflow` | `10308` | `.invalid_input` | Checked byte footprint overflow |
| `err_budget_exceeded` | `10309` | `.limit_exceeded` | Optional `base.resources.Budget` denied reservation |
| `err_invalid_size` | `10310` | `.invalid_input` | `BufferPool.acquire(0)` / `try_acquire(0)` rejected |
| `err_allocation_failed` | `10311` | `.unavailable` | Backing heap allocation returned null |

## Public Types & Operations

### `Pool[T]`, `PoolStats`, `Lease[T]`, & `PoolMagazine[T]` (Homogeneous Object Pool + Per-Worker Magazine)
- `PoolConfig { capacity int, zero_on_release bool }` — explicit `capacity > 0` and zeroization policy. `T` is treated as trivially copyable value storage; `Pool` does not close or release resources stored inside `T`.
- `PoolStats { capacity int, in_use int, available int, magazine_retained int, closed bool }` — atomic linearizable telemetry snapshot via `stats()`, satisfying exact global conservation `in_use + magazine_retained + available == capacity`.
- `new_pool[T](cfg PoolConfig) !Pool[T]`, `new_pool_with_budget[T](cfg PoolConfig, mut budget resources.Budget) !Pool[T]`.
- Thread-safe across concurrent `acquire`, `try_acquire`, `stats`, `Lease.get`, `Lease.set`, `Lease.close`, and attached `PoolMagazine[T]` instances via central `&sync.Mutex`, per-slot atomic generation metadata (`slot_meta`), and ref-counted heap `PoolState[T]`. Do not call `Pool.destroy()` concurrently with other calls on the same `Pool` variable.
- `Pool[T]`:
  - `acquire() !Lease[T]` — O(1) free-list pop, 0 heap allocation; fails with `err_exhausted` if full or `err_closed` if closed.
  - `try_acquire() !(Lease[T], bool)` — returns `(Lease[T]{}, false)` when exhausted; errors on closed/uninitialized.
  - `stats() PoolStats`, locked queries `cap() int`, `in_use() int`, `available() int`, `magazine_retained() int`, `is_closed() bool`, `close()`, `destroy()`.
- `Lease[T]` (opaque single-owner token, 0 per-lease heap allocation):
  - `get() !T`, `set(value T) !` — synchronized via a per-slot atomic lock bit in `slot_meta` (zero central mutex contention; prevents torn multi-word reads/writes and TOCTOU against release); fail with `err_stale_handle` once closed. Generation wraps after `2^62 - 1` checkout cycles per slot.
  - `is_active() bool` — atomic generation check.
  - `close()` — strictly idempotent on same variable; waits for any in-flight per-slot `get`/`set`, zeroes slot bytes with `0x00` (best-effort) when `zero_on_release: true`, returns slot to central free list, increments slot generation, decrements `ref_count`, and frees `PoolState[T]` (and releases optional `Budget` lease) when `ref_count == 0`.
  - Safe to call after `pool.close()` or `pool.destroy()`.
- `PoolMagazineConfig { batch_cap int }` — explicit positive `batch_cap` with `1 <= batch_cap <= pool.cap()` (no hidden defaults, zero global/TLS state). Magazine index arrays are separate from the pool's optional payload `Budget`.
- `new_pool_magazine[T](p Pool[T], cfg PoolMagazineConfig) !PoolMagazine[T]` — attaches an explicit caller-owned per-worker batch cache to `p`; rejects uninitialized (`err_uninitialized`), closed (`err_closed`), or invalid `batch_cap` (`<= 0` or `> p.cap()`, `err_invalid_config`/`err_overflow`) atomically.
- `PoolMagazine[T]` (one owning worker per handle; shallow copies do not acquire independent references; safe across concurrent workers sharing the same `Pool[T]`):
  - `acquire() !Lease[T]`, `try_acquire() !(Lease[T], bool)` — O(1) local cache pop without central mutex contention; refills half-batches (`ceil(batch_cap / 2)`) under central mutex when empty; immediately rejects closed pools with `err_closed`. Note: idle slots retained in other workers' magazines are not stolen automatically (`err_exhausted` occurs when central `available == 0`; size `capacity >= workers * batch_cap + peak_in_use` or call `flush()` when workers go idle).
  - `release(mut l Lease[T]) !` — returns an active `Lease[T]` from the same `Pool[T]` into the local cache (draining a half-batch to the central pool on overflow); safe for cross-thread and cross-source leases; rejects uninitialized magazine (`err_uninitialized`) or stale/cross-pool leases (`err_stale_handle`) atomically without mutating foreign leases.
  - `flush()` — returns all locally cached slots back to the central pool (keeps magazine open and reusable; idempotent).
  - `cached() int`, `batch_cap() int`, `is_valid() bool`, `destroy()` (flushes cached slots, unlinks from `PoolState`, drops handle ref idempotently; safe before or after `pool.destroy()`). Note: a slot briefly in flight between release-CAS scrubbing and push back to a cache/free list is still counted in `PoolStats.in_use` while `is_active()` is already `false`.

### `BufferPool` & `BufferLease` (Size-Classed Aligned Byte Buffer Pool)
- `SizeClass { block_size u64, count int }` — explicit positive `block_size` and positive `count`.
- `SpillPolicy { unset, exact_class, allow_larger_class }` — zero value `.unset` fails closed.
- `BufferPoolConfig { classes []SizeClass, alignment u64, spill SpillPolicy, zero_on_release bool }` — requires `classes.len > 0`, strictly ascending `block_size` values, power-of-two `alignment <= memory.max_alignment`, and non-`.unset` `spill`.
- `new_buffer_pool(cfg BufferPoolConfig) !BufferPool`, `new_buffer_pool_with_budget(cfg BufferPoolConfig, mut budget resources.Budget) !BufferPool`.
- `BufferPool`:
  - `acquire(size u64) !BufferLease`, `try_acquire(size u64) !(BufferLease, bool)` — rejects `size == 0` with `err_invalid_size` and `size > max_class` with `err_size_too_large`; selects smallest class with `block_size >= size` and applies `SpillPolicy` if exhausted.
  - `class_count() int`, `class_size(index int) !u64`, locked queries `in_use_in_class(index int) !int`, `available_in_class(index int) !int`, `alignment() u64`, `is_closed() bool`, `close()`, `destroy()`.
- `BufferLease` (opaque single-owner token, 0 per-lease heap allocation):
  - Locked, generation-checked queries: `is_active() bool`, `requested_len() u64`, `class_size() u64`, `alignment() u64` (all return `0` / `false` once released).
  - `read_into(offset u64, mut dst []u8) !int`, `write_from(offset u64, src []u8) !int` — lock- and generation-checked (never access released memory).
  - `as_view() !memory.View[u8]`, `as_mut_view() !memory.MutView[u8]` — checked active view over `[0, requested_len)`; callers must not hold views across `close()`.
  - `close()` — strictly idempotent; scrubs `[0, class_size)` via `memory.zeroize_bytes` when `zero_on_release: true` before returning block to free list; safe after `pool.close()`/`destroy()`.

### `Slab[T]` & `SlotToken` (Bitmap-Indexed Slab)
- `SlabConfig { capacity int, alignment u64, zero_on_remove bool }` — single-owner (not thread-safe), explicit positive `capacity`, power-of-two `alignment >= memory.align_of[T]()` and `<= memory.max_alignment`, and zeroization policy. Unique process-wide `slab_id` assigned via `sync.stdatomic` counter.
- `new_slab[T](cfg SlabConfig) !Slab[T]`.
- `SlotToken`: opaque value token (`is_valid() bool`, `index() int`, `generation() u64`) carrying `slab_id`, `index`, and `generation`.
- `Slab[T]`:
  - `insert(value T) !SlotToken` — scans `u64` occupancy bitmap for first free slot, writes value, returns `SlotToken` (or `err_exhausted` with state unchanged).
  - `get(tok SlotToken) !T`, `set(tok SlotToken, value T) !`, `remove(tok SlotToken) !T` — reject wrong `slab_id`, out-of-range, unoccupied bit, or mismatched generation with `err_stale_handle`.
  - `contains(tok SlotToken) bool`, `is_occupied(index int) !bool`, `len() int`, `cap() int`, `alignment() u64`, `address() !u64`, `is_valid() bool`, `destroy()`.

### `TlsfAllocator`, `TlsfHandle`, & `TlsfStats` (Two-Level Segregated Fit Variable-Size Allocator)
- `tlsf_min_align = u64(16)`, `tlsf_min_block_size = u64(32)` — 16-byte granularity, 16-byte used-block header, 32 second-level classes per first-level class (`fl_bitmap u32`, `sl_bitmap []u32`, exact 16-byte linear bins for blocks `< 512 B`, `< 3.125%` good-fit slack above `512 B`).
- `TlsfConfig { capacity u64, base_alignment u64, max_allocations int, zero_on_release bool }` — single-owner (not thread-safe); requires `capacity >= 32` and a multiple of `16`, power-of-two `base_alignment >= 16` and `<= memory.max_alignment`, and `max_allocations > 0`.
- `new_tlsf(cfg TlsfConfig) !TlsfAllocator`, `new_tlsf_with_budget(cfg TlsfConfig, mut budget resources.Budget) !TlsfAllocator`.
- `TlsfHandle`: unforgeable generation-checked value handle (`is_valid() bool`, `slot_index() int`, `generation() u64`) backed by a pre-allocated handle table so coalesced/overwritten payload bytes can never forge a stale handle; handle slots reaching `max_u64` generation are permanently retired rather than wrapped.
- `TlsfReallocOutcome`: `.resized` or `.insufficient_space` (non-error inability to grow in place).
- `TlsfStats`: `capacity_bytes`, `live_bytes`, `used_block_bytes`, `free_bytes`, `peak_live_bytes`, `peak_used_block_bytes`, `live_allocations`, `max_allocations`, `free_blocks`, `largest_free_block`, plus `external_fragmentation_ppm() u64` (`0..1_000_000`).
- `TlsfAllocator`:
  - `alloc(size u64, align u64) !TlsfHandle` — strict O(1) metadata search (two-level bitmap lookup plus bounded constant-depth exact-bin / over-aligned probe of at most 4 nodes, zero heap allocation after init; O(size) zero-fill when `zero_on_release: true`); supports arbitrary power-of-two `align <= memory.max_alignment`, splitting excess leading/trailing blocks `>= 32 B`; error-atomic on invalid args or exhaustion.
  - `release(mut h TlsfHandle) !` — O(1) metadata release with immediate left+right physical boundary-tag coalescing and optional O(size) volatile zeroization (`zero_on_release`); fails closed with `err_stale_handle` on double-free, stale, or cross-allocator handles without mutating state.
  - `realloc_in_place(h TlsfHandle, new_size u64) !TlsfReallocOutcome` — O(1) metadata shrink (splitting, coalescing, and scrubbing shrunk tail when `zero_on_release: true`) or in-place grow into an adjacent free right block without moving payload bytes.
  - `view(h TlsfHandle) !memory.View[u8]`, `mut_view(h TlsfHandle) !memory.MutView[u8]` — generation-checked borrowed views invalidated on `release`, `realloc_in_place`, or `destroy`.
  - `read_into(h, offset, mut dst) !int`, `write_from(h, offset, src) !int`, `requested_len(h) !u64`, `block_size(h) !u64`, `alignment_of(h) !u64`, `address_of(h) !u64`, `contains(h) bool`, `stats() TlsfStats` (scans the highest non-empty bin, `O(top-bin length)`, to report exact `largest_free_block`), `is_valid() bool`, `destroy()`.
