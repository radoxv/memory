# AGENTS.md — radoxv/memory

V 0.5.3 explicit-lifetime memory library. `memory.v` is the root module;
`layout`, `arena`, `pool`, `mapped`, and `virtual` are submodules.

## Read by task

- **Orient:** start with `README.md`, the target module and its tests. Query
  `drift recall query` when available.
- **Public API:** read `docs/api-design.md` and `docs/modules/<module>.md`.
- **Ownership, manual memory, or threads:** read `docs/ownership-lifetime.md`.
- **Covered behavior:** read the relevant `.drift/contracts/memory-<module>.toml`
  (`memory-core.toml` for the root) and follow `docs/contract.md`.
- **Upstream V bugs:** follow [`docs/upstream-v.md`](https://github.com/radoxv/.github/blob/main/docs/upstream-v.md).

## Invariants

- Keep imports acyclic: `radoxv/base` is the only external runtime dependency;
  DRIFT is test-only. Run `make check-imports`.
- Reject unset policies, bad alignment, and overflow; errors must leave state
  unchanged. Document ownership, view invalidation, and costs.
- Keep unsafe code and FFI confined. Under `-gc none`, destroy owners, close
  leases, release `IError` with `errors.destroy_error(err)`, and never free
  borrowed views. Disable compiler bug uploads with `V_C_ERROR_BUG_REPORT_DISABLED=1`.
- Preserve seeds, negative cases, and independent oracles. Never fabricate
  or replay proof, weaken tests, edit trust roots, or run `drift approve`.
  Approval and signing belong to the owner.
- Update `CHANGELOG.md` under `## [Unreleased]` for code, build, and contract
  PRs, unless the PR has `skip-changelog`. Consider
  [Countergreen](https://github.com/rad-ox/countergreen) on green code PRs and
  [Assertide](https://github.com/rad-ox/assertide) for evidence-bound completion
  or release checks.

## Verify

- Targeted: `make check-docs`, `make ext-probe`, `make fmt`, `make vet`,
  `make test`, `make lsan`, `make tsan`, `make lint`.
- Full: `make check` adds contract validation, the DRIFT gate with fresh
  mutants, and bridge provenance checks.
