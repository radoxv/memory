# Architecture — `radoxv/memory`

`radoxv/memory` is a V memory foundation library depending **exclusively** on `radoxv/base` (`base.errors`, `base.resources`) plus pinned V 0.5.3 `vlib` and platform C ABI, with a strictly acyclic import DAG.

## 1. Repository Layout

Root-level V module layout (`v.mod` with `name: 'memory'` at repo root alongside `memory.v` and 5 submodule directories) guarantees identical import paths (`import memory`, `import memory.layout`, `import memory.arena`, `import memory.pool`, `import memory.mapped`, `import memory.virtual`) both inside the repository and from external `VMODULES` consumers (verified by `make ext-probe`).

```text
memory.v                      # Layer 0: root module `memory` (Buffer, AlignedBuffer, View, MutView, Allocator, alignment math)
layout/                       # Layer 1: `memory.layout` (Layout, FieldSpec, Padded, PaddedArray, Blocks/AoSoA, SoaColumns/SoaLayout)
arena/                        # Layer 1: `memory.arena` (bounded bump Arena, bounded mark-stack Mark, Scratch, LIFO Region)
pool/                         # Layer 1: `memory.pool` (Pool/Lease, size-classed BufferPool/BufferLease, bitmap Slab/SlotToken)
mapped/                       # Layer 1: `memory.mapped` (cross-platform Mapping, Access, FallbackMode, PageView, flush, truncate check)
virtual/                      # Layer 2: `memory.virtual` (Capabilities, VirtualRegion, PagePolicy, discard, HugePage fallback, NumaNode)
docs/
  api-design.md               # API design conventions and checklist
  architecture.md             # This document
  ownership-lifetime.md       # GC default & -gc none ownership, view invalidation, use-after-reset, error atomicity, vlint rules
  laws.md                     # Mathematical laws and compliance suites per module
  contract.md                 # DRIFT 0.3 assurance boundary
  evidence.md                 # Evidence capture and reproducibility
  governance.md               # Owner-controlled DRIFT governance activation
  release.md                  # Release and packaging checklist
  testing.md                  # Verification strategy
  modules/                    # Per-module public API & invariant specifications (6 files)
.drift/
  config.toml                 # Area configuration
  profiles/memory-api@1.toml  # Typed domain profile
  contracts/memory-*.toml     # 6 owner-approved behavioural contracts
vlint.toml                    # Fail-closed vlint policy v2 (gc_none = true, v_version = "0.5.3")
examples/                     # Minimal compilable usage examples
tools/                        # Dev-only scripts, pinned tools/v-commit, and tools/drift/ (bridge, tests, runners)
```

## 2. Strictly Acyclic DAG (External & Internal)

Production runtime imports flow strictly downward and are enforced by an explicit allow-list and forbidden-prefix list (`collections`, `kernels`, `cpu`, `drift_v`) in `python3 tools/check_imports.py`:

```text
radoxv/memory:
  Layer 2:  memory.virtual ──► memory, memory.mapped, base.errors, base.resources, (vlib: os)
  Layer 1:  memory.layout  ──► memory, base.errors
            memory.arena   ──► memory, base.errors, base.resources, (vlib: sync.stdatomic)
            memory.pool    ──► memory, base.errors, base.resources, (vlib: sync, sync.stdatomic)
            memory.mapped  ──► memory, base.errors, base.resources, (vlib: os)
  Layer 0:  memory         ──► base.errors, base.resources, (vlib: sync, sync.stdatomic)

Sole external runtime dependency:
  radoxv/base             ──► (vlib only)
```

### Runtime vs Dev Import Separation

| Relation kind | Modules / artifacts | Enters runtime DAG? |
|---|---|---|
| `runtime_import` | Edges shown above (`memory.*`, `base.errors`, `base.resources`, `os`, `sync`, `sync.stdatomic`) | Yes |
| `test_import` | `*_test.v` files across repo root and submodules | No (test build only) |
| `tool` | `tools/*.py`, `vlint`, `drift` | No |
| `concept` | Design-level relations (`memory.layout -> cpu`, `memory.virtual -> cpu`, `memory.compact -> collections.slots`) | No |

## 3. Key Architectural Decisions

### A. Excluding `memory.compact` from Core to Preserve Acyclicity
Compact pointer/slot representations (`memory.compact`) depend on generational slot stores from downstream `collections`, while `collections` depends on `memory`. Packaging `memory.compact` inside `radoxv/memory` would either force a cyclic dependency or duplicate `collections.slots`. Therefore:
- `memory.compact` is **explicitly excluded** from `radoxv/memory` core and deferred to a downstream adapter package.
- Hardware/HAL-specific static memory regions belong in downstream embedded adapters; their fixed-capacity buffer and pool invariants are directly served by `memory.Buffer[T]`, `memory.AlignedBuffer[T]`, `memory.arena.Arena`, and `memory.pool.Pool[T]` / `Slab[T]`.

### B. Zero `kernels`/`cpu` Coupling in `memory.layout` and `memory.virtual`
- `memory.layout` never hard-codes a universal cache-line size (64 bytes is common on x86-64, 128 bytes on Apple Silicon / ARM Neoverse). Callers supply explicit power-of-two `line_size`, `lanes`, and `align` parameters (mechanism separated from policy).
- `memory.virtual` queries OS page size and Linux sysfs NUMA/hugepage capabilities directly via bounded POSIX/Windows OS calls with zero heap allocations and zero dependency on `kernels` or `cpu`.

### C. Portable Over-Allocated Alignment Under Both GC Default and `-gc none`
In V 0.5.3, `C.aligned_alloc` enforces C11 `size % align == 0` (failing on macOS/glibc for arbitrary sizes), `C._aligned_malloc` on Windows requires matching `_aligned_free`, and raw `posix_memalign` bypasses Boehm GC scanning.
`memory` allocates `checked_add(byte_size, align - 1)` via `vcalloc` (zero-initialized, Boehm-GC scanned, and freed with V's `free(raw_base)` identically on Linux, macOS, and Windows), stores **both** `raw_base &u8` and `aligned_ptr &T`, and computes:
```text
aligned_addr = (u64(raw_base) + align - 1) & ~(align - 1)
```
This guarantees exact `aligned_addr % align == 0`, matching `free(raw_base)`, 0 platform `#flag` divergence, and 0 leaks under both default GC and `-gc none` + ASan/LSan/UBSan.

### D. Measured `vlib` Gaps Justifying New APIs
1. **`memory.arena` vs `vlib/arena`:** `vlib/arena` installs a thread-local global allocator hook (`push()`/`pop()`) with unbounded chunk growth up to 4 MiB, no bounded ceiling, no `Mark` checkpoint rollback, no explicit per-allocation arbitrary alignment, and no non-memory finalizer `Region`. `memory.arena` provides explicit bounded bump allocation without hijacking the thread-local allocator, complements `vlib/arena`, and honors `mem-arena-protocol-hazard` and `mem-arena-reset-uaf`.
2. **`memory.mapped` vs `vlib/os/mmap`:** `vlib/os.mmap_open` performs a TOCTOU `exists` + `file_size` + `open` sequence, returns a heap-allocated `&os.Mmap` whose `close()` does not free the struct under `-gc none`, leaks interpolated error strings and Windows `path.to_wide()` buffers under `-gc none`, lacks `.copy_on_write`, lacks range-checked read-only `View[u8]` and `PageView`, lacks `flush_range` and concurrent truncation verification (`verify_file_size`), and offers no explicit portable fallback mode.
3. **`base.resources` integration:** Primary resource-owning surfaces (`Buffer`, `AlignedBuffer`, `Allocator`, `Arena`, `Scratch`, `Region`, `Pool`, `BufferPool`, `Mapping`, `VirtualRegion`) offer optional `*_with_budget(..., mut budget resources.Budget)` constructors that charge actual backing footprints and release leases on `destroy()`. Lightweight layout/slab containers (`memory.layout`, `Slab[T]`) stay directly composable without mandatory budget coupling.

### E. Strict Separation of Mechanism from Policy
No module embeds hidden policy defaults:
- `AliasPolicy` (`.unset`), `SpillPolicy` (`.unset`), `mapped.Access` (`.unset`), `mapped.FallbackMode` (`.unset`), `virtual.PagePolicy` (`.unset`), `virtual.PageSizeClass` (`.unset`), and `virtual.FallbackPolicy` (`.unset`) all fail closed on zero value.
- `AllocatorConfig`, `ArenaConfig`, `RegionConfig`, `PoolConfig`, `BufferPoolConfig`, `SlabConfig`, `OpenOptions`, and `ReserveOptions` require explicit positive capacities, alignments, size classes, and zeroization/fallback choices.

### F. Stable Disjoint Error Code Ranges + `base.errors.Code` Categories
Every error across all 6 modules is built with `base.errors.new_literal(local_code, category, 'static literal')` — guaranteeing stable local codes, canonical `errors.category_of(err)` classification, and 0 heap string leaks under `-gc none`:

| Module | Local code range |
|---|---|
| `memory` | `10000..10099` |
| `memory.layout` | `10100..10199` |
| `memory.arena` | `10200..10299` |
| `memory.pool` | `10300..10399` |
| `memory.mapped` | `10400..10499` |
| `memory.virtual` | `10500..10599` |

## 4. Module Specifications
- [memory](modules/memory.md) · [layout](modules/layout.md) · [arena](modules/arena.md) · [pool](modules/pool.md) · [mapped](modules/mapped.md) · [virtual](modules/virtual.md)
- [Ownership & Lifetime](ownership-lifetime.md) · [Mathematical Laws](laws.md) · [API Design Guidelines](api-design.md)
