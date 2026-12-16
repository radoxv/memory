# memory

[![CI](https://img.shields.io/github/actions/workflow/status/radoxv/memory/ci.yml?branch=main&label=CI&style=flat-square)](https://github.com/radoxv/memory/actions/workflows/ci.yml)
![V 0.5.3](https://img.shields.io/badge/V-0.5.3-5D87BF?style=flat-square)
[![License: MIT](https://img.shields.io/badge/license-MIT-455A64?style=flat-square)](LICENSE)
[![Sponsor](https://img.shields.io/badge/sponsor-rad--ox-EA4AAA?style=flat-square&logo=githubsponsors)](https://github.com/sponsors/rad-ox)

Manual-lifetime memory primitives for V: aligned buffers, borrowed views,
bounded arenas and pools, data-oriented layouts, memory-mapped files, and
virtual memory adapters.

- **Clear ownership:** `destroy()` or `close()` releases memory; views borrow without owning.
- **No silent defaults:** invalid alignment, bounds, or unset fallback options return errors instead of guessing.
- **Minimal footprint:** builds with default GC or `-gc none`; [`radoxv/base`](https://github.com/radoxv/base) is the only external dependency.

## Installation

Add `memory` and `base` to your `v.mod` (pinned CI refs live in [`.github/workflows/ci.yml`](.github/workflows/ci.yml)):

```v
Module {
	name: 'my_app'
	version: '0.1.0'
	dependencies: ['https://github.com/radoxv/memory', 'https://github.com/radoxv/base']
}
```

Or install into `VMODULES`:

```sh
v install https://github.com/radoxv/base
v install https://github.com/radoxv/memory
```

For verified multi-module installation from pinned release tarballs, see the
[organization distribution guide](https://github.com/radoxv/.github/blob/main/README.md#ecosystem-bill-of-materials-bom-and-clean-room-smoke-test)
([`ecosystem/versions.json`](https://github.com/radoxv/.github/blob/main/ecosystem/versions.json)
and [`tools/bootstrap_vmodules.py`](https://github.com/radoxv/.github/blob/main/tools/bootstrap_vmodules.py)).

## Quick Start

Allocate an aligned buffer inside a resource budget. Destroy the buffer before
its budget; borrowed views stay valid only while the owning buffer is alive.

```v
module main

import base.errors
import base.resources
import memory

fn write_and_read(mut buffer memory.AlignedBuffer[u8]) ! {
	buffer.set(0, 42)!
	view := buffer.as_view()!
	assert view.at(0)! == 42
}

fn run() ! {
	mut budget := resources.new_budget(resources.BudgetOptions{
		limits:            resources.Limits{
			soft: resources.finite_limit(4096)
			hard: resources.finite_limit(4096)
		}
		max_active_leases: 4
	})!
	defer {
		budget.destroy()
	}

	mut buffer := memory.aligned_with_budget[u8](64, 64, mut budget)!
	defer {
		buffer.destroy()
	}
	write_and_read(mut buffer)!
}

fn main() {
	run() or {
		errors.destroy_error(err)
		eprintln('memory quick start failed')
		exit(1)
	}
}
```

See [`examples/basic/main.v`](examples/basic/main.v) for arena rollback, pool
leases, and padded layouts (verified leak-free with `make lsan`). Passing the
buffer to a helper also avoids [V 0.5.3 heap promotion under `-gc none`](docs/ownership-lifetime.md).

## Modules

| Module | Import | Summary |
| :--- | :--- | :--- |
| [Memory](docs/modules/memory.md) | `import memory` | Owning buffers, borrowed views, checked alignment/copies, and budgeted allocation |
| [Layout](docs/modules/layout.md) | `import memory.layout` | Alignment and padding audits, false-sharing isolation, and SoA/AoSoA layouts |
| [Arena](docs/modules/arena.md) | `import memory.arena` | Bounded bump allocation, double-ended shared arenas, mark rollback, scratch space, and region finalizers |
| [Pool](docs/modules/pool.md) | `import memory.pool` | Fixed-capacity object pools, per-worker batch magazines, size-classed buffer leases, generational slabs, and O(1) TLSF allocation |
| [Mapped](docs/modules/mapped.md) | `import memory.mapped` | File mappings with access and fallback modes (flushing is not a durable commit) |
| [Virtual](docs/modules/virtual.md) | `import memory.virtual` | Capability probes, anonymous regions, page advice/discard, and best-effort NUMA binding |

`memory.compact` is intentionally left out to avoid a cycle with downstream slot stores.

## Documentation

- [Architecture & Import DAG](docs/architecture.md) · [API Design](docs/api-design.md)
- [Ownership, Lifetime & View Invalidation](docs/ownership-lifetime.md) · [Mathematical Laws](docs/laws.md)
- [Behaviour Contracts (DRIFT)](docs/contract.md) · [Testing](docs/testing.md) · [Governance](docs/governance.md) · [Evidence](docs/evidence.md) · [Release Checklist](docs/release.md)

## Verification & Development

Toolchain and dependency pins live in [`.v-version`](.v-version),
[`tools/v-commit`](tools/v-commit), [`vlint.toml`](vlint.toml),
[`tools/drift/cli-version`](tools/drift/cli-version), and
[`.github/workflows/ci.yml`](.github/workflows/ci.yml) (6 contracts / 70 cases). Install `radoxv/base` in `~/.vmodules/base` or as a sibling
directory named `base`.

```sh
V_C_ERROR_BUG_REPORT_DISABLED=1 make check   # full local verification gate
make package                                  # source archive and SHA256SUMS in .build/dist
```

<details>
<summary>Individual verification targets</summary>

```sh
make check-imports     # enforce acyclic DAG and base + vlib allow-list
make check-docs        # version parity, Markdown links, DRIFT counts, Quick Start check
make ext-probe         # external VMODULES consumer build (GC default and -gc none)
make fmt               # check V formatting
make vet               # reject any v vet diagnostic
make test              # run all 12 unit/law suites + example (GC default)
make lsan              # run suites + example under -gc none + ASan/LSan/UBSan
make tsan              # run allocator and pool concurrency suites under ThreadSanitizer
make lint              # run vlint against vlint.toml
make drift-check       # validate .drift/ config, profile, and 6 contracts
make drift-gate        # run bridge suite + contract mutants + drift gate
make bridge-provenance # verify SHA-256 digests of vendored tools/drift/bridges/drift_v
```

</details>

Shared CI in [`radoxv/.github`](https://github.com/radoxv/.github) runs docs
checks, native Linux/Windows tests, Linux ASan/LSan/UBSan and TSan checks, and
`vlint`. The mutation-backed DRIFT gate runs locally and on protected releases.

## Community & Support

- [Contributing](https://github.com/radoxv/.github/blob/main/CONTRIBUTING.md) · [Code of Conduct](https://github.com/radoxv/.github/blob/main/CODE_OF_CONDUCT.md)
- [Support](https://github.com/radoxv/.github/blob/main/SUPPORT.md) · [Security reporting](.github/SECURITY.md) · [Changelog](CHANGELOG.md)
- Sponsor development on GitHub Sponsors: [rad-ox](https://github.com/sponsors/rad-ox)

## License

MIT — see [`LICENSE`](LICENSE).
