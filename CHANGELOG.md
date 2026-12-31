# Changelog

User-visible changes, newest release first.

## [Unreleased]

- Add a fail-closed Linux CI gate requiring 65% line coverage in each library source file.

## 0.4.0

- Reject final-component symlinks when opening or creating POSIX file mappings and probing Linux huge-page counts. Cover sparse mapping windows above 4 GiB and truncation inside the last page.
- Configure all 96 `gc-none-v053` lint rules, pin DRIFT CLI `0.19.0`, and update shared CI and release workflows to `v1.0.11` with `radoxv/base` pinned to `v0.4.1`.
- **`memory.mapped`:** add 64-bit page-aligned window mapping API (`WindowOptions`, `AlignedWindow`, `allocation_granularity`, `align_window`, `open_window`, `open_window_with_budget`, `open_window_portable`, `Mapping.file_offset`) supporting files larger than `max_int` (~2 GiB), `usize` 64-bit OS map lengths, window-aware `PageView.file_offset`, `verify_file_size`, and positioned portable `pread`/`pwrite` flush.
- **Tooling (`vlint.toml`):** enable `vlint 0.3.6` rules `mem-spawn-stack-addr-leak = "error"` (`vlang/v#35004`) and `mem-uninit-voidptr-hazard = "warn"` (76/76 rules).
- Bump `tools/drift/cli-version` to `0.16.2` and enable `vlint 0.3.5` (74 rules: `build-prod-lto-perf`, `mem-unsafe-mut-alias-hazard`).

## 0.3.2
- Harden `memory.mapped` path and I/O FFI boundaries (`open`, `open_with_options`, `open_with_budget`, `open_portable`, `create`, `create_with_budget`, `flush_range`): reject interior NUL bytes fail-closed with `err_invalid_options`, copy paths into a zero-allocation stack NUL-terminated buffer on POSIX so non-NUL-terminated string views never read out of bounds, capture Windows `GetLastError()` before freeing wide buffers, and cap portable `pread`/`pwrite`/`ReadFile`/`WriteFile` transfers to 1 GiB chunks for 64-bit macOS/Windows parity.
- Align `memory.arena.new` and `memory.arena.new_with_budget` overflow preflight with `DoubleArena` (`capacity > max_int - (base_alignment - 1)`) so alignment-slack overflows fail closed with `arena.err_overflow` before burning an arena ID or propagating `memory.err_overflow`.
- Fix `u64` multiplication wraparound in `memory.pool.TlsfStats.external_fragmentation_ppm()` for `free_bytes > max_u64 / 1_000_000` and map `memory.err_allocation_failed` to `pool.err_allocation_failed` in `new_slab`.
- Fix 64-bit `int` decimal truncation in `memory.virtual` Linux sysfs NUMA path formatting (`write_ascii_nonneg_int`) and ensure `VirtualRegion.discard_range` destroys fallback errors cleanly under `-gc none`.
- Eliminate scheduling flakes in `pool/magazine_test.v` (`run_shared_lease_tsan`) and `memory_test.v` (`test_allocator_concurrent_stats_invariants`) using explicit atomic readiness handshakes and post-condition loops, and make `magazine_stress_worker` handoff error cancellation symmetric.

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
