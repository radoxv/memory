# Behaviour Contracts and DRIFT Assurance

DRIFT schema `0.3` is the sole authoritative source for approved behavioural contracts (CLI version in `tools/drift/cli-version`, pinned source revision in `tools/drift/revision`). `README.md` and `docs/modules/*.md` explain the API; they never override approved contracts.

## Contract Plan (6 Modules)

All 6 contracts use the typed `memory-api@1` profile (`.drift/profiles/memory-api@1.toml`), where:
- `when.operation`, `when.int_input`, `when.int_arg`, `when.int_limit`, `when.int_extra`, `when.text_arg`, `when.flag`, `when.samples` describe the deterministic scenario and parameters;
- `then.ok`, `then.int_output`, `then.int_secondary`, `then.int_tertiary`, `then.bool_output`, `then.bool_secondary`, `then.text_output`, `then.items` record the concrete expected projection;
- `then.error_code` records the stable local decimal error code as text (`""` on success) — never fragile diagnostic prose.

| Contract file | Module | Code binding | Core verified properties |
|---|---|---|---|
| `.drift/contracts/memory-core.toml` | `memory` | `memory.v`, `memory_test.v`, `memory_laws_test.v` | Alignment arithmetic, aligned allocation address divisibility, view bounds, `.forbid_overlap` error atomicity & `.allow_overlap` forward/reverse/empty copies, separate allocator ceiling & cross-owner rejection, late `Allocation.close()` after `Allocator.destroy()`, budget lifecycle & denial rollback, `AllocatorStats` identity/epoch/cumulative counters/peak tracking, failure rollback invariance, and `max_u64` counter overflow saturation |
| `.drift/contracts/memory-layout.toml` | `memory.layout` | `layout/**` | Alignment/padding audit, false-sharing `PaddedArray` 128-byte cache-line separation, AoSoA `Blocks` tail zeroing & round-trip, `SoaColumns` intermediate-column equal-length & atomic mismatch preservation |
| `.drift/contracts/memory-arena.toml` | `memory.arena` | `arena/**` | Bounded OOM atomicity (fixed align), nested LIFO marks, rewound-branch stale mark rejection, cross-arena mark rejection, `max_mark_depth` limit, `Scratch.clone_bytes` surviving reset, `Region` LIFO finalizers, idempotent close & `max_finalizers` limit, and `DoubleArena` front/back collision, independent `FrontMark`/`BackMark` rollback, stale/cross-arena mark rejection, and selective `reset_back` zeroization |
| `.drift/contracts/memory-pool.toml` | `memory.pool` | `pool/**` | Pool exhaustion & conservation, single-owner idempotent `Lease.close()`, release after owner destroy, `zero_on_release` true vs false observability, `PoolMagazine` batch accounting/flush, foreign-lease rejection & closed-pool teardown safety, `BufferPool` zero-size rejection & `.exact_class` vs `.allow_larger_class`, separate `Slab` stale-token & cross-slab rejection, and `TlsfAllocator` coalescing, stale/cross-allocator handle guards, `realloc_in_place` grow/shrink, and `zero_on_release` scrubbing |
| `.drift/contracts/memory-mapped.toml` | `memory.mapped` | `mapped/**` | `.read_only` `mut_view` & `flush` rejections, `.read_write` flush persistence, `.copy_on_write` file isolation, dynamic-page-size multi-page `PageView` partition, portable unflushed-close discard, cross-platform `verify_file_size` truncate detection & post-close rejection |
| `.drift/contracts/memory-virtual.toml` | `memory.virtual` | `virtual/**` | Fail-closed `.unset` options, standard `VirtualRegion` page-rounded reserve + `requested_len` boundary, host-independent XOR `applied != fallback_used` on `advise`/`discard`/`bind`, `advise_mapping` on portable mapping (`.fail_closed` vs `.allow_fallback`), separate `node_of(-1)` & `new_numa_node(-1)` |

## Governance Rules

- All 6 contracts in `.drift/contracts/memory-*.toml` and `.drift/config.toml` require owner approval and are verified via `make drift-check` and `make drift-gate`.
- **Owner-only approval:** agents never execute `drift approve` on behalf of the owner, never fabricate `tools/drift/cli.sha256`, and never emit fake event shards or receipts.
- **No production dependency on DRIFT:** `tools/check_imports.py` fails if any production source imports `drift_v`.
- `verified` covers only declared predicates under the pinned bridge protocol; `killed` measures contract-mutant sensitivity, not implementation mutation score. See `docs/governance.md` and `docs/evidence.md`.
