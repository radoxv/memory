# API Design Guidelines — `radoxv/memory`

Concise design rules and review checklist for public APIs in `radoxv/memory`.
Approved behavioural guarantees live in `.drift/contracts/memory-*.toml`; this
document defines conventions for evolving the library consistently.

## 1. Core Principles

1. **Native first.** Prefer V and `vlib` primitives (`[]T`, `?T`, `!T`,
   `IError`) before introducing wrapper types. Only introduce a custom type
   where pinned V 0.5.3 `vlib` lacks required semantics or leaks under
   `-gc none`.
2. **Concrete types before interfaces.** Prefer concrete types and small
   non-boxed function-pointer seams (`AllocatorVTable`) over universal
   interfaces or dynamic dispatch.
3. **Mechanism over policy.** Never hide project defaults inside library code.
   Require explicit positive capacities, power-of-two alignments, cache-line
   sizes, spill policies, fallback modes, and zeroization choices; fail closed
   when unset or invalid.
4. **Fail-closed zero values.** Struct zero values (`Struct{}`) and `.unset`
   enum values must be detectable and rejected rather than silently treated as
   valid defaults.
5. **Visible costs and lifetimes.** Document allocations, copies, locking,
   blocking, alignment guarantees, and view invalidation boundaries. Every
   owning type or handle must have an explicit, idempotent cleanup path
   (`close()` / `destroy()`) verified leak-free under `-gc none` (`make lsan`).
6. **Error atomicity.** A failing mutating operation must leave observable
   state identical to pre-call state.
7. **Minimal acyclic dependencies.** Depend solely on `radoxv/base`, V 0.5.3
   `vlib`, and platform C ABI, with a strictly downward internal DAG enforced
   by `python3 tools/check_imports.py` (no `collections`, `kernels`, `cpu`, or
   `drift_v` production imports).

## 2. Public Naming Conventions

Use English identifiers: `snake_case` for functions/fields and `PascalCase` for
types. Avoid generic filler suffixes (`Manager`, `Helper`, `Service`, `Base`,
`Impl`) unless technically accurate.

| Verb / Name | Meaning | Avoid using for |
| --- | --- | --- |
| `new` / `new_x` | Construct a local value or object | Opening files or starting background threads |
| `open` / `create` | Acquire an OS-backed file mapping | Allocating a plain heap buffer |
| `reserve` | Acquire an anonymous OS virtual region | Resizing a local slice |
| `close` | End handle access (idempotent) | Implicit transaction commit |
| `destroy` | Release owned memory/resources (idempotent under `-gc none`) | Partial reset |
| `acquire` / `release` | Check out or return a pooled slot/allocation | Generic ownership transfer |
| `reset` / `reset_to` | Rewind an arena/scratchpad to an earlier offset | Destroying backing storage |
| `view` / `mut_view` | Borrowed non-owning slice view | Heap-allocating copy |
| `clone` / `clone_*` | Allocate an independent owned copy | Returning a borrowed alias |
| `copy_into` / `flatten_into` | Copy into caller-provided destination | Allocating an implicit output buffer |
| `len` / `cap` | Element count / slot capacity | Byte footprint (use `size_bytes` / `allocated_bytes`) |
| `try_x` | Non-waiting attempt returning `(T, bool)` | Any operation that blocks for availability |

## 3. Absence, Errors, and Codes

- Use `?T` for ordinary absence (e.g., `node_of(cpu_id)`) and `!T` for failure
  conditions.
- Define disjoint local integer error codes (`err_*`) paired with canonical
  `base.errors.Code` categories via `errors.new_literal(...)`. Tests and DRIFT
  contracts assert on stable numeric codes and categories rather than fragile
  diagnostic prose.
- Never overload one error code for unrelated failure causes when callers need
  to distinguish them.

## 4. API Review Checklist

Before adding or changing a public symbol:

- [ ] Native V/`vlib` option considered first; any new type justifies its gap.
- [ ] Zero value and `.unset` policies fail closed; alignment, bounds, and metadata/payload overflow are rejected cleanly.
- [ ] Mutation preserves observable state on error (error atomicity).
- [ ] Ownership, borrowing, view lifetime, and `-gc none` cleanup (`close`/`destroy`) are explicit and verified with `make lsan` (0 leaks) and `make lint` (`VL001`–`VL046`).
- [ ] External and internal import DAG stays acyclic (`make check-imports`) with `radoxv/base` as the sole external runtime dependency.
- [ ] Unit tests, law tests, module docs (`docs/modules/*.md`), and DRIFT contracts are updated consistently.
