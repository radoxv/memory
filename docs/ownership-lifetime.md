# Ownership, Lifetime (`-gc none`), View Invalidation, and Error Atomicity

This document specifies the memory, ownership, view-lifetime, invalidation, concurrency, and error-atomicity contracts for `radoxv/memory` under both **V default GC** and **`-gc none`** (0 leaks and 0 ASan/UBSan findings verified locally on Linux x86-64 via `make lsan`).

V does not provide static affine/move-only borrow checking or automatic RAII destructors. `radoxv/memory` therefore never claims compile-time borrow checking; instead, it enforces deterministic lifecycle through single-owner contracts, non-owning `View[T]` / `MutView[T]` / `PageView` types without destructors, generation/identity checks (`Mark`, `SlotToken`, `Lease`, `Allocation`), ref-counted shared state where leases may outlive owner close, idempotent `close()`/`destroy()`, static-literal `StructuredError` returns, and sanitizer-verified tests.

---

## 1. Dual-Mode Ownership Matrix (GC Default & `-gc none`)

| Category | Public types | Cleanup under `-gc none` | Copy rule |
|---|---|---|---|
| **Value (0 heap)** | `AliasPolicy`, `FieldSpec`, `BlockLayout`, `ColumnSpec`, `Mark`, `FrontMark`, `BackMark`, `PoolMagazineConfig`, `SizeClass`, `SpillPolicy`, `SlotToken`, `TlsfConfig`, `TlsfHandle`, `TlsfReallocOutcome`, `TlsfStats`, `Access`, `FallbackMode`, `OpenOptions`, `PagePolicy`, `PageSizeClass`, `FallbackPolicy`, `Capabilities`, `ReserveOptions`, `NumaNode`, `OperationOutcome` | None | Freely copyable |
| **Non-owning view (0 heap, borrowed)** | `View[T]`, `MutView[T]`, `PageView` | **Never free/destroy** (no `destroy()` method) | Read views (`View[T]`, `PageView`) may be copied while owner lives; `MutView[T]` is **exclusive by contract** (do not alias mutable views concurrently; use `split_at_mut` for disjoint slices) |
| **Single-owner heap container** | `Buffer[T]`, `AlignedBuffer[T]`, `Layout`, `Padded[T]`, `PaddedArray[T]`, `Blocks[T]`, `SoaColumns[T]`, `SoaLayout`, `Arena`, `DoubleArena`, `Scratch`, `Region`, `Slab[T]`, `TlsfAllocator`, `Mapping`, `VirtualRegion` | Call `destroy()` (or `close()` on `Mapping` / `VirtualRegion`, which aliases `destroy()`; on `Region`, `close()` runs finalizers and `destroy()` frees backing memory — always call `destroy()` under `-gc none`) once owned use ends | **Single owner only:** do not destroy shallow copies; use `.clone()` / `.clone_buffer()` / `.clone_bytes()` for an independent owner |
| **Shared-state / ref-counted handle** | `Allocator` + `Allocation`, `Pool[T]` + `PoolMagazine[T]` + `Lease[T]`, `BufferPool` + `BufferLease` | Close/release every `Allocation` (`close()` or `Allocator.release`) / `Lease[T]` (`close()` or `PoolMagazine.release`) / `BufferLease` and call `destroy()` on every `PoolMagazine[T]` and owning handle (with exclusive access to that handle variable); internal state frees at `ref_count == 0` | **Single owner per handle:** semantic copying is forbidden by contract |

---

## 2. Explicit Lifetime & Invalidation Rules

### A. Views (`View[T]`, `MutView[T]`, `PageView`) & Supported `T` Domain
1. **Supported `T` domain:** Generic containers (`Buffer[T]`, `AlignedBuffer[T]`, `Padded[T]`, `PaddedArray[T]`, `Blocks[T]`, `SoaColumns[T]`, `Arena.alloc_slice[T]`, `Pool[T]`, `Slab[T]`) treat `T` as trivially copyable value storage (POD / fixed-size structs). Raw teardown (`destroy()`), `zeroize()`, and `zero_on_release` never run element destructors on owned heap fields inside `T`; callers storing owned heap values inside `T` remain responsible for destroying them before releasing the container.
2. **Default read-only & natural alignment:** `View[T]` and `PageView` expose read-only indexed access (`at`), sub-slicing (`subview`), copying out (`copy_into`), and explicit heap cloning (`clone_buffer`). All typed views and containers enforce alignment `>= memory.align_of[T]()` (computed via `AlignProbe[T]`). `subview`/`subview_mut`/`split_at_mut` compute shifted alignment as `gcd(base_align, byte_displacement)`.
3. **Exclusive mutable view by contract:** `MutView[T]` allows in-place element writes (`set`, `fill`) and non-overlapping partitioning via `split_at_mut(mid)`. Callers must not hold overlapping `MutView[T]` and `View[T]` or two overlapping `MutView[T]` handles while mutating (with the explicit bounded exception of `copy_into`/`copy_from` under `AliasPolicy.allow_overlap`), and must never resize or destroy the owning container while any view is live.
4. **No raw `[]T.free()` on backing buffers:** `Buffer[T]` and `AlignedBuffer[T]` store `raw_base &u8` + `aligned_ptr &T` and release only `unsafe { free(raw_base) }`.
5. **Lifetime termination (contractual — views carry no runtime generation tag):**
   - Views derived from `Buffer[T]` / `AlignedBuffer[T]` / `Blocks[T]` / `SoaColumns[T]` must not be used after `destroy()`.
   - Views derived from `Arena` / `DoubleArena` / `Scratch` / `Region` must not be used after `reset()`, `reset_front()` / `reset_back()`, `reset_to(mark)` / `reset_front_to(m)` / `reset_back_to(m)` (if allocated on the rewound range), `close()`, or `destroy()`.
   - Views derived from `BufferLease` (`as_view()`, `as_mut_view()`) must not be held across `lease.close()`; views derived from `TlsfAllocator` (`view(h)`, `mut_view(h)`) must not be held across `release(mut h)`, `realloc_in_place(h, ...)`, or `destroy()`.
   - Views and `PageView` derived from `Mapping` or `VirtualRegion` must not be used after `close()` / `destroy()`.
   - Because `View[T]`, `MutView[T]`, and `PageView` are zero-overhead non-owning pointers without runtime generation tags, using any view after owner release is undefined behavior (not a fail-closed error) and violates `mem-view-owner-free-uaf`.

### B. Arena Use-After-Reset, Bounded Mark Stack & Region Reentrancy
1. `Arena` is thread-confined by contract (not thread-safe). Unique process-wide `arena_id` is assigned via `sync.stdatomic` (never reusing freed heap addresses).
2. `a.reset()` resets `offset = 0`, clears `mark_stack`, increments `generation++`, and (when `zero_on_reset: true`) scrubs `[0, old_offset)`. Every previously issued `Mark` becomes invalid (`err_invalid_mark`).
3. `a.mark()` pushes `(offset, seq)` onto the pre-allocated bounded `mark_stack` (`max_mark_depth`), failing closed with `err_mark_depth_exceeded` when full (0 heap allocations in `mark()`).
4. `a.reset_to(m)` validates in O(1): `m.is_valid()`, `m.arena_id == a.id`, `m.gen == a.gen`, `0 <= m.depth < mark_stack.len`, `mark_stack[m.depth].seq == m.seq`, `mark_stack[m.depth].offset == m.off`, and `m.off <= a.offset`. On success, it consumes `m` and pops all descendant marks (`mark_stack` truncated to `m.depth`), keeping ancestor marks (`0 .. m.depth - 1`) valid while permanently invalidating `m` and any rewound-branch descendant marks!
5. `Scratch.clone_bytes(view)` explicitly allocates an independent heap-owned `memory.Buffer[u8]` before `scratch.reset()`.
6. `Region.close()` transitions `.open -> .closing` **before** executing non-memory finalizers in strict **reverse registration order (LIFO)**. During `.closing`, reentrant `close()` and `destroy()` are safe no-ops, `alloc_*` and `defer_cleanup` fail with `err_closed`, and pre-existing arena bytes remain readable for finalizers. Once callbacks complete, `close()` resets the arena and transitions to `.closed`. Always call `Region.destroy()` under `-gc none` to release backing memory.
7. **`vlib/arena` interoperability:** `memory.arena.Arena` does not hook the thread-local V allocator and does not expose `push()`/`pop()`. Callers who combine `memory` with V's `vlib/arena` must still obey `mem-arena-protocol-hazard` and `mem-arena-reset-uaf`.

### C. Ref-Counted Handles (`Allocator`/`Allocation`, `Pool[T]`/`PoolMagazine[T]`/`Lease[T]`, `BufferPool`/`BufferLease`)
Mirroring `base.resources.Budget` / `Lease`:
1. `Allocator`, `Pool[T]`, and `BufferPool` allocate internal ref-counted heap states guarded by `&sync.Mutex`. On `Allocator` and `BufferPool`, `ref_count = (1 if owner alive) + active_leases` and telemetry queries lock the mutex. On `Pool[T]`, `ref_count = (1 if owner alive) + live_magazines + active_leases + magazine_retained_slots`: `Pool.stats()` locks `st.mtx` followed by each attached magazine node in strict list order (`st.mtx -> node`) to observe `in_use + magazine_retained + available == capacity` atomically (a slot briefly in flight between release-CAS scrubbing and free-list return remains counted in `in_use` while `is_active()` is already `false`), while `Lease.is_active()` reads atomic `slot_meta` and `Lease.get()`/`set()` synchronize via a per-slot lock bit in `slot_meta` without contending on `st.mtx`. Destroying a `PoolMagazine[T]` invalidates any shallow copy (copies never acquire independent references). `AllocatorStats` coverage is strictly **allocator-scoped**: it tracks only blocks issued through that `Allocator` instance and does not observe direct `memory.Buffer[T]`, `memory.AlignedBuffer[T]`, or `vcalloc` allocations bypassing `Allocator`.
2. `new_budgeted_allocator` owns an internal child `resources.Budget` derived from `parent` (never borrowing `&resources.Budget`), so destroying `parent` cannot dangle.
3. Each `Allocation`, `Lease[T]`, and `BufferLease` is a generation-checked opaque value token with **0 per-lease heap allocation** and a strictly idempotent `close()` method (zeroing the receiver before returning).
4. **Release after owner close/destroy:** Calling `allocation.close()`, `lease.close()`, or `buffer_lease.close()` after owner `close()` or `destroy()` is **100% safe** for the single logical owner because the active handle retains a reference count until `close()` runs. Calling owner `destroy()` or handle `close()` requires exclusive access to that handle variable (no concurrent calls on the same variable during teardown).
5. **No post-release exposure & honest aliasing boundary:** Once `close()` runs, `is_active()` / `is_valid()` is `false` and all read/write methods fail closed. Semantic copying is forbidden by contract: while internal state is still alive, closing an accidental alias copy is generation-checked and releases at most once; closing a stale alias *after* the last reference has freed the state is undefined.
6. **Best-effort zeroization & `zero_on_release: false`:** When `zero_on_release: true` (`zero_on_remove: true` on `Slab[T]`), volatile byte zeroization overwrites bytes before reuse, hardened against compiler Dead-Store Elimination (DSE) under `-prod` (`-O2`/`-O3`) while remaining best-effort with respect to CPU caches, register spills, and OS swap (not a certified side-channel guarantee). When `false`, prior slot bytes remain untouched for caller re-initialization.
7. **Recoverable failure boundary:** Bounded ceilings (`AllocatorConfig.max_bytes`, `resources.Budget`, custom `AllocatorVTable` returning `nil`, `ArenaConfig.capacity`, `PoolConfig.capacity`) fail recoverably and atomically with reverse-order rollback of multi-step constructors. Process-level OS OOM inside V's `vcalloc` follows V's runtime panic policy.

### D. Mapped Files (`memory.mapped`) & Virtual Regions (`memory.virtual`)
1. `Mapping.close()` / `destroy()` unmaps the OS mapping (or frees the `.portable_copy` aligned buffer), closes the retained OS file handle/descriptor, releases any optional `resources.Budget` lease, and zeroes all fields idempotently.
2. **Portable copy vs OS mmap:** `open_with_options(..., .portable_copy)` tries OS mmap first and falls back only on OS mmap failure; `open_portable` selects `.portable_copy` directly. Portable-copy mode retains the open fd/handle for positioned write-back on `flush()` (never reopening by path); closing without `flush()` discards unflushed writes. `create()` creates/truncates before mapping (not transactional rename).
3. **Concurrent truncation & SIGBUS honesty:** `Mapping.verify_file_size()` is a point-in-time check via `fstat`/`GetFileSizeEx` returning `err_truncated` if shrunk below mapped length; it cannot prevent subsequent external truncation or POSIX `SIGBUS`. On Windows, OS-mapped files refuse external truncation (`ERROR_USER_MAPPED_FILE`).
4. **Flush != durable commit:** `Mapping.flush()` / `flush_range()` synchronizes dirty pages via page-aligned `msync(MS_SYNC)` / `FlushViewOfFile`+`FlushFileBuffers` (or positioned write-back). It does **not** guarantee atomic crash-safe transaction commit.
5. **Windows `-gc none` cleanup:** `Mapping` frees any temporary UTF-16 `path.to_wide()` buffer immediately after `CreateFileW` on every branch.
6. **Virtual memory fallback & destructive discard honesty:** `PagePolicy` contains strictly non-destructive hints (`.normal`, `.sequential`, `.random`, `.will_need`). Destructive physical-page release is separated into exclusive-`mut` `VirtualRegion.discard` / `discard_range` (never exposed on `&mapped.Mapping`). Under `.allow_fallback`, `OperationOutcome` always satisfies `applied != fallback_used`.

---

## 3. Error Atomicity Matrix

| Module | Operation | State on Error |
|---|---|---|
| `memory` | `buffer`, `aligned`, `buffer_with_budget`, `aligned_with_budget`, `clone` | No buffer leaked; budget lease rolled back if allocation fails |
| `memory` | `View.copy_into`, `Buffer.copy_into`, `AlignedBuffer.copy_into` | `dst` completely unchanged on `.unset` policy, length mismatch, or `.forbid_overlap` overlap |
| `memory` | `Buffer.set`, `AlignedBuffer.set`, `MutView.set` | Contents unchanged on out-of-bounds or uninitialized receiver |
| `memory` | `Allocator.alloc`, `Allocator.release` | `live_bytes`, `reserved_bytes`, `live_allocations`, `peak_live_bytes`, and cumulative `total_*` counters unchanged on invalid alignment/size, ceiling/OOM, budget/custom rollback, or owner mismatch |
| `memory.layout` | `compute_layout`, `padded`, `padded_array`, `block`, `new_soa_columns`, `new_soa_layout` | No partial allocations leaked; `set` / `transpose_*` fail atomically before mutating on shape/bounds mismatch |
| `memory.arena` | `Arena.alloc_bytes`, `Arena.alloc_slice`, `Arena.reset_to`, `DoubleArena.alloc_front_*`, `DoubleArena.alloc_back_*`, `DoubleArena.reset_*_to` | Cursors, generations, and mark stacks completely unchanged on OOM/collision, invalid alignment, or invalid/stale/cross-arena mark |
| `memory.arena` | `Region.defer_cleanup` | Finalizer list unchanged on nil callback, closed region, or full finalizer capacity |
| `memory.pool` | `Pool.acquire`, `try_acquire`, `PoolMagazine.acquire`, `PoolMagazine.release`, `BufferPool.acquire`, `try_acquire` | Free list, magazine caches, `in_use`, `magazine_retained`, `available`, and `ref_count` unchanged on closed/exhausted/oversized/foreign-lease error |
| `memory.pool` | `Slab.insert`, `Slab.set`, `Slab.remove`, `TlsfAllocator.alloc`, `release`, `realloc_in_place` | Bitmaps, free lists, generations, live/free bytes, and handles unchanged on exhaustion, invalid args, `.insufficient_space`, or stale/cross-owner handle |
| `memory.mapped` | `open`, `open_with_options`, `create`, `view`, `mut_view`, `flush`, `flush_range` | No leaked fd/handle/mapping on open failure; file/mapping state unchanged on rejected read-only write/flush or OOB |
| `memory.virtual` | `reserve`, `reserve_with_budget`, `advise`, `advise_mapping`, `bind` | No leaked mapping or budget lease on failure; region remains open and intact if `advise`/`bind` fails |

---

## 4. `vlint` Policy v2 Compliance Invariants

`vlint.toml` enforces `gc_none = true` and `v_version = "0.5.3"`. Error-level rules include:
- **`mem-loop-alloc`, `mem-append-uncapped-alloc`, `mem-loop-clone-alloc`:** Avoid hidden string/slice allocations and unbounded `<<` growth in loops; pre-size capacities.
- **`ffi-c-fn-vlib-conflict`, `ffi-int-ptr-abi`:** Never redeclare `vlib`-owned `C.*` symbols; use exact C ABI integer widths (`i32`/`u32`/`uint`/`i64`).
- **`mem-or-err-leak`:** Propagate an owned `IError` or release it according to its ownership, normally via `errors.destroy_error(err)`.
- **`mem-vcalloc-unchecked`, `mem-error-return-leak`:** Check allocation results for nil and roll back owned allocations and leases if initialization fails.
- **`mem-typed-array-uaf`, `mem-push-free-uaf`, `mem-borrowed-slice-uaf`, `mem-elem-deep-free-uaf`:** Free raw backing storage without deep-freeing borrowed elements.
- **`mem-arena-protocol-hazard`, `mem-arena-reset-uaf`:** Avoid unbalanced global hooks and consume arena views before `reset()` or `destroy()`.
- **`mem-direct-array-oob`:** Do not rely on `assert` for bounds safety; public indexing checks bounds at runtime.
- **`ffi-const-align-abi`:** Pass positive powers of two at constant alignment call sites; validate runtime alignment with `memory.is_power_of_two`.
- **`mem-view-owner-free-uaf`:** Do not use or return a borrowed view or raw slice after the owner is destroyed or closed.

### Pinned V 0.5.3 `-gc none` Escape-Analysis Note
In V 0.5.3 (`vlib/v/transform/call_provenance_borrow.v`), unwrapping a narrow-scalar Result (`!u8`, `!u16`, `!i32`, `!bool`) inside the same function body that owns stack-allocated resource structs (`AlignedBuffer`, `Arena`, `Pool`, `Padded`) can activate `preserve_call_provenance` and cause the compiler to heap-promote (`memdup`) those local struct wrappers without freeing them under `-gc none`. To keep `-gc none` builds strictly 0-leak under LSan, isolate narrow-scalar `!u8`/`!bool` Result checks in helper functions taking `mut T` / `&T` parameters (as demonstrated in `examples/basic/main.v` and `memory_test.v`).
