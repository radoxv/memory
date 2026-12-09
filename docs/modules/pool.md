# Module `memory.pool` (P2 — Layer 1)

- **Import:** `import memory.pool`
- **Directory:** `pool/` (`module pool`)
- **Runtime imports:** `memory`, `base.errors`, `base.resources`, `sync`, `sync.stdatomic` (vlib).
- **Canonical owner of:** `PoolConfig`, `Pool[T]`, `Lease[T]`, `SizeClass`, `SpillPolicy`, `BufferPoolConfig`, `BufferPool`, `BufferLease`, `SlabConfig`, `Slab[T]`, `SlotToken`.

Provides fixed-capacity homogeneous object pools with opaque ref-counted idempotent leases, size-classed aligned byte buffer pools with explicit spill and zeroization policies, and bitmap-backed slabs with generation-checked slot tokens.

## Error Codes (`10300..10399`)

| Constant | Code | Category | Meaning |
|---|---|---|---|
| `err_invalid_config` | `10301` | `.invalid_input` | Non-positive capacity, invalid alignment, empty/unsorted/duplicate size classes, or `.unset` `SpillPolicy` |
| `err_exhausted` | `10302` | `.limit_exceeded` | Pool, size class, or slab has no free slots available |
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

### `Pool[T]`, `PoolStats`, & `Lease[T]` (Homogeneous Object Pool)
- `PoolConfig { capacity int, zero_on_release bool }` — explicit `capacity > 0` and zeroization policy. `T` is treated as trivially copyable value storage; `Pool` does not close or release resources stored inside `T`.
- `PoolStats { capacity int, in_use int, available int, closed bool }` — atomic single-lock telemetry snapshot via `stats()`.
- `new_pool[T](cfg PoolConfig) !Pool[T]`, `new_pool_with_budget[T](cfg PoolConfig, mut budget resources.Budget) !Pool[T]`.
- Thread-safe across concurrent `acquire`, `try_acquire`, `stats`, `Lease.get`, `Lease.set`, and `Lease.close` via internal `&sync.Mutex` and ref-counted heap `PoolState[T]`. Do not call `Pool.destroy()` concurrently with other calls on the same `Pool` variable.
- `Pool[T]`:
  - `acquire() !Lease[T]` — O(1) free-list pop, 0 heap allocation; fails with `err_exhausted` if full or `err_closed` if closed.
  - `try_acquire() !(Lease[T], bool)` — returns `(Lease[T]{}, false)` when exhausted; errors on closed/uninitialized.
  - `stats() PoolStats`, locked queries `cap() int`, `in_use() int`, `available() int`, `is_closed() bool`, `close()`, `destroy()`.
- `Lease[T]` (opaque single-owner token, 0 per-lease heap allocation):
  - `get() !T`, `set(value T) !` — generation-checked under lock; fail with `err_stale_handle`/`err_uninitialized` once closed (never expose slot after release).
  - `is_active() bool` (locked, generation-checked).
  - `close()` — strictly idempotent on same variable; when `zero_on_release: true`, overwrites slot bytes with `0x00` (best-effort) before returning slot to free list; when `zero_on_release: false`, leaves prior bytes untouched (caller re-initializes on next acquire). Increments slot generation, decrements `ref_count`, and frees `PoolState[T]` (and releases optional `Budget` lease) when `ref_count == 0`.
  - Safe to call after `pool.close()` or `pool.destroy()`.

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
