# Module `memory.virtual` (P2 — Layer 2)

- **Import:** `import memory.virtual`
- **Directory:** `virtual/` (`module virtual`)
- **Runtime imports:** `memory`, `memory.mapped`, `base.errors`, `base.resources`, `os` (vlib; **0 dependency on `kernels` or `cpu`**).
- **Canonical owner of:** `PagePolicy`, `PageSizeClass`, `FallbackPolicy`, `Capabilities`, `ReserveOptions`, `OperationOutcome`, `NumaNode`, `VirtualRegion`, `probe_capabilities`, `reserve`, `reserve_with_budget`, `advise_mapping`, `advise_mapping_range`, `node_of`.

Provides an optional, portable OS virtual memory adapter for page access hints (`madvise`), anonymous virtual regions with huge-page capability probing and explicit fallback, and best-effort NUMA topology/placement queries without silent downgrades or false locality guarantees.

## Error Codes (`10500..10599`)

| Constant | Code | Category | Meaning |
|---|---|---|---|
| `err_invalid_options` | `10501` | `.invalid_input` | `.unset` policy/class/fallback, `byte_len == 0`, or invalid `NumaNode` id (`< 0`) |
| `err_unsupported` | `10502` | `.unsupported` | Requested huge pages, `madvise`, or NUMA binding unsupported/unprivileged under `.fail_closed` |
| `err_os_failed` | `10503` | `.unavailable` | OS `mmap`, `VirtualAlloc`, or `madvise` failed unexpectedly |
| `err_out_of_bounds` | `10504` | `.invalid_input` | Range `[offset, offset + byte_len)` exceeds region/mapping bounds |
| `err_closed` | `10505` | `.closed` | Operation attempted on a closed `VirtualRegion` or closed `mapped.Mapping` |
| `err_uninitialized` | `10506` | `.invalid_input` | Operation on zero-value `VirtualRegion{}` (`NumaNode{}` fails `bind` with `err_invalid_options`) |
| `err_overflow` | `10507` | `.invalid_input` | Page-rounding or byte-range overflow |
| `err_budget_exceeded` | `10508` | `.limit_exceeded` | Optional `base.resources.Budget` denied reservation |

## Public Types & Operations

### Policy Enums, Capabilities & Outcomes
- `PagePolicy { unset, normal, sequential, random, will_need }` — strictly **non-destructive** access-pattern hints; zero value `.unset` fails closed. Destructive page discard is separated into `VirtualRegion.discard` / `discard_range`.
- `PageSizeClass { unset, standard, huge_2m, huge_1g }` — zero value `.unset` fails closed.
- `FallbackPolicy { unset, fail_closed, allow_fallback }` — zero value `.unset` fails closed.
- `Capabilities`:
  - `page_size u64`
  - `supports_madvise bool`
  - `supports_huge_2m bool`
  - `supports_huge_1g bool`
  - `supports_numa_query bool`
  - `supports_numa_bind bool`
- `pub fn probe_capabilities() Capabilities` — pure OS capability probe (0 heap allocations; honest `false` whenever OS support or privileges are absent).
- `OperationOutcome { applied bool, fallback_used bool }` — explicit result of `advise`, `discard`, `advise_mapping`, and `bind`:
  - When the OS call succeeded directly: `{ applied: true, fallback_used: false }`.
  - When unsupported/unprivileged and `fallback == .allow_fallback`: `{ applied: false, fallback_used: true }`.
  - When unsupported/unprivileged and `fallback == .fail_closed`: returns `err_unsupported`!
  - Invariant under `.allow_fallback` success: `applied != fallback_used` (exactly one is true).

### `VirtualRegion` (Anonymous Virtual Memory Reservation)
- `ReserveOptions { byte_len u64, page_class PageSizeClass, fallback FallbackPolicy }`.
- `reserve(opts ReserveOptions) !VirtualRegion` — allocates and commits (`MAP_ANONYMOUS` / `MEM_COMMIT | MEM_RESERVE`) an anonymous OS region.
- `reserve_with_budget(opts ReserveOptions, mut budget resources.Budget) !VirtualRegion` — performs OS reservation first so exact `reserved_len()` (after any huge-page fallback) is known, then acquires a `resources.Lease` for `reserved_len()`; if the budget denies the lease, immediately unmaps the OS region with 0 leaks.
- Behavior:
  - Rounds `byte_len` up to effective page size (`page_size`, `2 MiB`, or `1 GiB`), checking overflow.
  - On Linux/POSIX uses anonymous `mmap` (`MAP_PRIVATE | MAP_ANONYMOUS [| MAP_HUGETLB]`); on Windows uses `VirtualAlloc` (`MEM_COMMIT | MEM_RESERVE, PAGE_READWRITE`).
  - If `.huge_2m` or `.huge_1g` cannot be allocated by the OS: returns `err_unsupported` under `.fail_closed`, or allocates standard anonymous pages with `actual_page_class() == .standard` and `used_fallback() == true` under `.allow_fallback`.
- Methods:
  - `requested_len() u64`, `reserved_len() u64`, `page_size() u64`, `requested_page_class() PageSizeClass`, `actual_page_class() PageSizeClass`, `used_fallback() bool`, `is_open() bool`.
  - `view(offset u64, byte_len u64) !memory.View[u8]`, `mut_view(offset u64, byte_len u64) !memory.MutView[u8]` — bounded by `requested_len()` (never exposing rounded slack past `requested_len()`).
  - `advise(policy PagePolicy, fallback FallbackPolicy) !OperationOutcome` — non-destructive access hint.
  - `advise_range(offset u64, byte_len u64, policy PagePolicy, fallback FallbackPolicy) !OperationOutcome` — non-destructive access hint.
  - `discard(fallback FallbackPolicy) !OperationOutcome`, `discard_range(offset u64, byte_len u64, fallback FallbackPolicy) !OperationOutcome` — **DESTRUCTIVE** explicit physical-page release (e.g. Linux `MADV_DONTNEED`); contents in affected pages become undefined/zeroed when applied; requires exclusive `mut` access and is never exposed on `&mapped.Mapping`.
  - `bind(node NumaNode, fallback FallbackPolicy) !OperationOutcome` — explicit NUMA placement adapter; returns `err_unsupported` under `.fail_closed` when kernel NUMA binding is unavailable/unpermitted, or `{ applied: false, fallback_used: true }` under `.allow_fallback`. Never claims guaranteed physical locality.
  - `close()` / `destroy()` — strictly idempotent (`munmap` / `VirtualFree`, releases optional `Budget` lease, zeroes fields).

### `mapped.Mapping` Interoperability
- `advise_mapping(m &mapped.Mapping, policy PagePolicy, fallback FallbackPolicy) !OperationOutcome`
- `advise_mapping_range(m &mapped.Mapping, offset u64, byte_len u64, policy PagePolicy, fallback FallbackPolicy) !OperationOutcome`
- Fails with `err_closed` if `m` is closed, `err_out_of_bounds` on invalid range; for `.portable_copy` mappings (`!m.is_os_mapped()`), fails with `err_unsupported` under `.fail_closed` or returns `{ applied: false, fallback_used: true }` under `.allow_fallback`.

### `NumaNode` & Topology Query
- `NumaNode` (private `node_id int`, `valid bool`): `new_numa_node(id int) !NumaNode` (rejects `id < 0`), `id() int`, `is_valid() bool`.
- `pub fn node_of(cpu_id int) ?NumaNode` — returns `none` for `cpu_id < 0` or when OS NUMA topology is unavailable; on Linux probes `/sys/devices/system/node/node<k>/cpu<cpu_id>` using a stack buffer (0 heap allocations). Does not guarantee memory locality.
