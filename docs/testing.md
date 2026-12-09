# Verification Strategy — `radoxv/memory`

Verification separates native tests, Linux `-gc none` sanitizer checks, static policy linting, documentation and import audits, external consumer probes, and owner-controlled DRIFT gates.

## Verification Gates

| Command | Scope | Pass criterion |
|---|---|---|
| `make check-imports` (`python3 tools/check_imports.py`) | All production `.v` files across root, 5 submodules, and `examples/` | 0 import cycles, 0 `collections`/`kernels`/`cpu`/`drift_v` production imports, strictly allow-listed `base` + `vlib` |
| `make check-docs` | Version parity, Markdown links, DRIFT counts, and the README Quick Start | Documentation checks pass and Quick Start compiles with `-W -gc none -check` |
| `make ext-probe` | External `VMODULES` consumer importing `memory` and all 5 submodules | Compiles with `-W` under both default GC and `-gc none` |
| `make fmt` | `memory.v`, `*_test.v`, 5 submodules, `examples/` | 0 formatting diffs (`v fmt -verify`) |
| `make vet` | `memory.v`, `*_test.v`, 5 submodules, `examples/` | 0 diagnostics (empty stdout/stderr) |
| `make test` (`python3 tools/test.py`) | Every `*_test.v` + `examples/**/main.v` (GC default) | All unit, boundary, negative, model, and law tests pass; examples exit 0 |
| `make lsan` | Every module `*_test.v` and `examples/*/main.v` compiled under `-gc none` with GCC ASan/LSan/UBSan | **0 leaks** (`LSAN_OPTIONS=exitcode=23`), 0 ASan/UBSan/UAF/OOB findings |
| `make tsan` | `memory_test.v` and `pool/pool_test.v` under `-gc none` with GCC ThreadSanitizer and `setarch -R` | 0 data races reported |
| `make lint` | `vlint` 0.2.1 config and policy checks (`gc_none = true`, `v_version = "0.5.3"`, `VL040`–`VL044 = "error"`) | 0 errors and 0 warnings |
| `make drift-check` | `.drift/` config, profile, and 6 module contracts | `drift check .drift` passes with 0 findings |
| `make drift-gate` | `tools/drift/tests/` bridge suite + contract mutants (after owner approval) | All 6 contracts `verified` and mutants `killed` |
| `make bridge-provenance` | `tools/drift/bridges/drift_v/PROVENANCE.sha256` | All vendored bridge SHA-256 digests match |

## Test Categories Required per Module

Every module ships both focused unit/boundary/negative tests (`<module>_test.v`) and mathematical law / stateful model tests (`<module>_laws_test.v`):

1. **Boundary & negative inputs:** zero values (`Struct{}`), zero/negative counts, non-power-of-two alignments (`0`, `3`, `6`, `48`), `u64`/`int` overflow boundaries, out-of-bounds indices/ranges, `start > end`, `.unset` policy enums, closed handles, empty/missing files, negative CPU IDs.
2. **Error atomicity:** every mutating operation that fails leaves observable state completely untouched (including `.forbid_overlap` overlap rejection, arena OOM, invalid mark, full pool/slab, failed budget reservation).
3. **Independent oracles & state-aware model testing:** fixed-seed deterministic sequences with independent reference models (plain `[]u8` byte array, mark stack, slot occupancy model) covering empty, interior, boundary, and rejected transitions, printing the seed on failure.
4. **Mathematical laws (`docs/laws.md`):** alignment algebra, cache-line separation (`slot_address(i) / line_size != slot_address(j) / line_size`), AoSoA & SoA transpose round-trips, nested mark branch invalidation, region LIFO teardown order, pool conservation & zeroization, slab bitmap-generation consistency, mapped multi-page partition & concurrent truncate detection, and virtual fallback honesty.
5. **Concurrency & aliasing:** multi-threaded contention on `Allocator`, `Pool[T]`, and `BufferPool`; double `close()`; `Lease.close()` after `Pool.close()` and `Pool.destroy()`; stale alias `get`/`set` rejection while pool state is alive.
6. **Memory safety & lifecycle under `-gc none`:** every test releases all owned containers, views, mappings, regions, and `IError` values so `make lsan` proves 0 leaked bytes, 0 UAF, and 0 OOB across both success and error paths.

## Claim Boundaries

- Native tests with fixed seeds are fast falsification, not exhaustive formal proof.
- Best-effort zeroization (`zeroize_bytes`, `zero_on_release`) is not a certified hardware/side-channel guarantee.
- `Mapping.flush()` is not an atomic crash-safe transaction commit; concurrent POSIX `mmap` truncation can still fault (`SIGBUS`) if accessed without external locking or `.portable_copy`.
- Ordinary CI is not the protected DRIFT release gate; see `docs/governance.md` and `docs/evidence.md`.
