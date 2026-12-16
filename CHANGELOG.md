# Changelog

User-visible changes, newest release first.

## [Unreleased]

## 0.3.1

- Add explicit caller-owned per-worker `PoolMagazine[T]` (`PoolMagazineConfig`, `new_pool_magazine`, `acquire`, `try_acquire`, `release`, `flush`, `cached`, `batch_cap`, `destroy`) in `memory.pool` with batch refill/drain hysteresis, per-slot atomic lock-bit synchronization on `Lease[T]` (preserving concurrent `get`/`set` safety without central mutex contention), exact `PoolStats.magazine_retained` / `Pool.magazine_retained()` accounting (`in_use + magazine_retained + available == capacity`), safe cross-thread lease release, and TSan-verified multi-worker concurrency.
- Add `DoubleArena` (`FrontMark`, `BackMark`, `new_double_arena`, `new_double_arena_with_budget`) in `memory.arena` with converging `align_up` front and overflow/underflow-safe `align_down` back allocation over a single backing buffer, strict collision detection, independent per-end mark rollback and generations, and optional `zero_on_reset`.
- Add fixed-buffer `TlsfAllocator` (`TlsfConfig`, `TlsfHandle`, `TlsfReallocOutcome`, `TlsfStats`, `new_tlsf`, `new_tlsf_with_budget`) in `memory.pool` with two-level segregated bitmaps (`fl_bitmap u32`, `sl_bitmap []u32`), strict O(1) metadata `alloc`/`release`/`realloc_in_place` (including bounded constant-depth exact-bin and over-aligned probing), immediate left+right boundary-tag coalescing, non-resurrecting generation-guarded handles (permanent retirement at `max_u64`), optional release-time volatile scrubbing, and fragmentation telemetry (`external_fragmentation_ppm`).
- Enable `attach_drift_evidence: true` in `.github/workflows/release.yml`, add `pool/magazine_test.v` to `make tsan`, extend `make ext-probe` and DRIFT behaviour contracts (`memory-arena`, `memory-pool`) for `0.3.0`.

## 0.2.0

- Harden `zeroize_raw_bytes` in `memory`, `memory.pool`, and `memory.arena` (`zero_on_reset`) against compiler Dead-Store Elimination (DSE) under `-prod` (`-O2`/`-O3`/`-flto`) using Pure-V `volatile` byte stores and `@[noinline]`, keeping software zeroization honestly documented as best-effort with respect to CPU caches, register spills, and OS swap.
- Extend `memory.AllocatorStats` additively with `allocator_id`, `epoch`, `peak_live_bytes`, saturating cumulative allocation/free counters (`total_allocations`, `total_frees`, `total_payload_bytes_allocated`, `total_payload_bytes_freed`, `total_backing_bytes_allocated`, `total_backing_bytes_freed`), and `counters_overflowed`, with allocator-scoped telemetry docs, unit/law/TSan/overflow coverage, and `memory-core` DRIFT contract cases.

## 0.1.1 — 2026-12-11

- Enable `vlint` 0.3.2 rules (`ffi-win-proto-conflict`, `mem-vlib-log-leak`) in `vlint.toml` and link Assertide in `AGENTS.md`.
- Adopt vlint policy v2 and make buffer and pool initialization roll back allocations and budget leases on error.
- Align CI with `radoxv/base` 0.2.2 and enable five new `vlint` 0.3.1 rules.

## 0.1.0 — 2026-12-09

Initial open-source release under the MIT License.

- `memory`: explicit-lifetime `Buffer[T]`, `AlignedBuffer[T]` (with `into_buffer`), non-owning `View[T]` / `MutView[T]` with shifted alignment, `AliasPolicy` overlap-checked copies, `align_of[T]`, checked alignment/overflow helpers, best-effort `zeroize_bytes`, and bounded thread-safe `Allocator` / `Allocation` with owned child `resources.Budget` support.
- `memory.layout`: explicit alignment and padding audits (`Layout`, `FieldSpec`), false-sharing isolation (`Padded[T]`, `PaddedArray[T]` with caller-supplied `line_size`), AoSoA tiling (`BlockLayout`, `Blocks[T]` with zeroed tail lanes), and equal-length SoA (`SoaColumns[T]`, `SoaLayout`).
- `memory.arena`: bounded bump `Arena` with explicit alignment and bounded mark-stack rollback (`Mark` / `reset_to`), reusable `Scratch` with `clone_bytes`, and bulk `Region` with reentrancy-safe LIFO non-memory finalization.
- `memory.pool`: fixed-capacity thread-safe `Pool[T]` with opaque ref-counted idempotent `Lease[T]`, size-classed aligned `BufferPool` / `BufferLease` with explicit `SpillPolicy` and best-effort zeroization, and bitmap-indexed generation-checked `Slab[T]` / `SlotToken`.
- `memory.mapped`: cross-platform file-backed `Mapping` (`.read_only`, `.read_write`, `.copy_on_write`), explicit `FallbackMode` (`.fail_closed` vs `.portable_copy`), range-checked views and `PageView`, point-in-time `verify_file_size`, and page-aligned `flush` / `flush_range`.
- `memory.virtual`: capability probing (`probe_capabilities`), anonymous `VirtualRegion` with explicit huge-page fallback reporting, non-destructive `PagePolicy` (`advise` / `advise_mapping`), explicit `mut` `discard` / `discard_range`, and best-effort `NumaNode` / `node_of` / `bind`.
- Uses `radoxv/base` for structured errors and resource budgets. Verification covers V 0.5.3 (default GC and `-gc none`), `vlint` 0.2.1 policy checks, and 6 owner-approved DRIFT behaviour contracts (55 cases).
