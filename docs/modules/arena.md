# Module `memory.arena` (P2 — Layer 1)

- **Import:** `import memory.arena`
- **Directory:** `arena/` (`module arena`)
- **Runtime imports:** `memory`, `base.errors`, `base.resources`, `sync.stdatomic` (vlib).
- **Canonical owner of:** `ArenaConfig`, `Arena`, `Mark`, `Scratch`, `RegionConfig`, `Region`.

Provides explicit bounded bump allocation, nested branch-safe checkpoint rollback (`Mark` / `reset_to`), reusable temporary scratchpads (`Scratch`), and bulk regions with explicit LIFO non-memory finalization (`Region`). Complements V's `vlib/arena` (which hooks the thread-local global allocator via `push()`/`pop()`) without hijacking global V allocations.

## Error Codes (`10200..10299`)

| Constant | Code | Category | Meaning |
|---|---|---|---|
| `err_invalid_capacity` | `10201` | `.invalid_input` | Capacity `== 0`, negative `max_finalizers`, or invalid alignment |
| `err_invalid_size` | `10202` | `.invalid_input` | Allocation size or element count `<= 0` |
| `err_invalid_alignment` | `10203` | `.invalid_input` | Alignment `== 0`, not power of two, or exceeds `memory.max_alignment` |
| `err_out_of_memory` | `10204` | `.limit_exceeded` | Bounded arena capacity exhausted (offset unchanged) |
| `err_invalid_mark` | `10205` | `.conflict` | Uninitialized, cross-arena, post-`reset()`, out-of-range, or rewound-branch stale `Mark` |
| `err_uninitialized` | `10206` | `.invalid_input` | Operation on zero-value or destroyed `Arena`, `Scratch`, or `Region` |
| `err_closed` | `10207` | `.closed` | Operation attempted on a closed `Region` |
| `err_budget_exceeded` | `10208` | `.limit_exceeded` | Optional `base.resources.Budget` denied reservation |
| `err_overflow` | `10209` | `.invalid_input` | Checked byte size or offset overflow |
| `err_invalid_callback` | `10210` | `.invalid_input` | Nil finalizer callback passed to `Region.defer_cleanup` |
| `err_finalizers_full` | `10211` | `.limit_exceeded` | `Region` finalizer table reached `max_finalizers` |
| `err_mark_depth_exceeded` | `10212` | `.limit_exceeded` | Live checkpoint count reached `ArenaConfig.max_mark_depth` |

## Public Types & Operations

### `ArenaConfig`, `Arena`, & `Mark`
- `ArenaConfig { capacity u64, base_alignment u64, max_mark_depth int, zero_on_reset bool }` — explicit positive `capacity`, non-negative `max_mark_depth`, and power-of-two `base_alignment <= memory.max_alignment` (no hidden defaults).
- `new(cfg ArenaConfig) !Arena`
- `new_with_budget(cfg ArenaConfig, mut budget resources.Budget) !Arena`
- Thread-confined by contract (not thread-safe). Unique process-wide `arena_id` assigned via `sync.stdatomic` counter (immune to heap-address reuse).
- Operations:
  - `alloc_bytes(size u64, align u64) !memory.MutView[u8]` — aligns the live cursor address (`u64(base_ptr) + offset`) to power-of-two `align`, checks `offset + pad + size <= capacity`, zeroes returned range, returns non-owning `MutView[u8]`. State unchanged on error.
  - `alloc_slice[T](count int, align u64) !memory.MutView[T]` — allocates `count > 0` zeroed trivially-copyable `T` elements at power-of-two `align >= memory.align_of[T]()`.
  - `mark() !Mark` — O(1), 0 allocations; pushes `(offset, seq)` onto the pre-allocated bounded `mark_stack` and captures `(arena_id, generation, depth, seq, offset)`. Fails closed with `err_mark_depth_exceeded` if `mark_depth() == max_mark_depth`.
  - `reset_to(m Mark) !` — O(1) validation checking `m.arena_id == id`, `m.gen == gen`, `0 <= m.depth < mark_stack.len`, `mark_stack[m.depth].seq == m.seq`, `mark_stack[m.depth].offset == m.off`, and `m.off <= offset`. Consumes `m` and pops all descendant marks (`mark_stack` truncated to `m.depth`) while keeping ancestor marks (`0 .. m.depth - 1`) valid, scrubs `[m.offset, old_offset)` if `zero_on_reset`, and restores `offset = m.offset`.
  - `reset() !` — restores `offset = 0`, clears `mark_stack`, increments `generation++` (invalidating all prior marks), scrubs `[0, old_offset)` if `zero_on_reset`.
  - `used_bytes() u64`, `capacity_bytes() u64`, `remaining_bytes() u64`, `mark_depth() int`, `generation() u64`, `owns_ptr(ptr voidptr) bool`, `is_valid() bool`, `destroy()`.
- `Mark`: `offset() u64`, `generation() u64`, `is_valid() bool` (value type; 0 heap allocations).

### `Scratch` (Reusable Temporary Scratchpad)
- `new_scratch(cfg ArenaConfig) !Scratch`, `new_scratch_with_budget(cfg ArenaConfig, mut budget resources.Budget) !Scratch`.
- `alloc_bytes(size u64, align u64) !memory.MutView[u8]`, `alloc_slice[T](count int, align u64) !memory.MutView[T]`.
- `clone_bytes(src memory.View[u8]) !memory.Buffer[u8]` — allocates an independent heap-owned `memory.Buffer[u8]` copied from `src` before `reset()` so no reference escapes the scratchpad.
- `reset() !`, `used_bytes() u64`, `peak_bytes() u64`, `capacity_bytes() u64`, `generation() u64`, `is_valid() bool`, `destroy()`.

### `Region` (Bulk Release + Explicit LIFO Finalization)
- `RegionConfig { arena ArenaConfig, max_finalizers int }` — `max_finalizers >= 0` (explicitly required).
- `new_region(cfg RegionConfig) !Region`, `new_region_with_budget(cfg RegionConfig, mut budget resources.Budget) !Region`.
- `alloc_bytes(size u64, align u64) !memory.MutView[u8]`, `alloc_slice[T](count int, align u64) !memory.MutView[T]` — reject `.closing` and `.closed` with `err_closed`.
- `defer_cleanup(cb fn (voidptr), user_data voidptr) !` — registers a non-memory resource cleanup callback (rejects nil `cb` with `err_invalid_callback`, closing/closed region with `err_closed`, or full table with `err_finalizers_full`, state unchanged).
- `close()` — transitions `.open -> .closing` **before** running callbacks (preventing reentrant `close`/`alloc`/`defer_cleanup`/`destroy`), executes registered finalizers in strict **reverse registration order (LIFO)** while pre-existing arena bytes remain readable, then resets the arena and transitions to `.closed`. Strictly idempotent.
- `destroy()` — calls `close()` if `.open`, no-op if `.closing` (reentrant safety), then frees arena and finalizer table idempotently. Always call `destroy()` under `-gc none` to free backing memory.
- `is_closed() bool`, `finalizer_count() int`, `used_bytes() u64`, `capacity_bytes() u64`.
