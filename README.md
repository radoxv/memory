# memory

[![CI](https://github.com/radoxv/memory/actions/workflows/ci.yml/badge.svg)](https://github.com/radoxv/memory/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)
![V 0.5.3](https://img.shields.io/badge/V-0.5.3-5d87bf.svg)
[![6 modules](https://img.shields.io/badge/modules-6-2ea44f.svg)](#modules)
[![GitHub Sponsors](https://img.shields.io/badge/Sponsor-rad--ox-ea4aaa?logo=githubsponsors)](https://github.com/sponsors/rad-ox)

Explicit-lifetime memory primitives for **V**: aligned buffers, borrowed views,
bounded arenas and pools, data-oriented layouts, and OS-backed memory.

- Own memory explicitly: `destroy()` or `close()` releases it; views borrow it.
- Choose limits, alignment, and fallback policies explicitly. Invalid or unset
  options fail rather than silently selecting defaults.
- Use default GC or `-gc none`. [`radoxv/base`](https://github.com/radoxv/base)
  supplies structured errors and resource budgets and is the only external runtime dependency.

## Installation

Add both libraries to your `v.mod`:

```v
Module {
	name: 'my_app'
	version: '0.1.0'
	dependencies: ['https://github.com/radoxv/memory', 'https://github.com/radoxv/base']
}
```

Or install directly into `VMODULES`:

```sh
v install https://github.com/radoxv/base
v install https://github.com/radoxv/memory
```

## Quick Start

Allocate an aligned buffer within an explicit budget. Destroy the buffer
before its budget; the borrowed view is valid only while the buffer is alive.

```v
module main

import base.errors
import base.resources
import memory

fn write_and_read(mut buffer memory.AlignedBuffer[u8]) ! {
	buffer.set(0, 42)!
	view := buffer.as_view()!
	first := view.at(0)!
	assert first == 42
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

See the [runnable example](examples/basic/main.v) for arena rollback, pool
leases, and padded layouts. The helper also avoids
[V 0.5.3 heap promotion under `-gc none`](docs/ownership-lifetime.md).

## Modules

| Module | Import | Use it for |
|---|---|---|
| [Memory](docs/modules/memory.md) | `import memory` | Owning buffers, borrowed views, checked alignment and copies, and bounded allocation |
| [Layout](docs/modules/layout.md) | `import memory.layout` | Alignment and padding audits, false-sharing isolation, and SoA/AoSoA layouts |
| [Arena](docs/modules/arena.md) | `import memory.arena` | Bounded bump allocation, mark rollback, reusable scratch space, and region finalizers |
| [Pool](docs/modules/pool.md) | `import memory.pool` | Fixed-capacity object pools, size-classed buffer leases, and generation-checked slab slots |
| [Mapped](docs/modules/mapped.md) | `import memory.mapped` | File mappings with explicit access and fallback modes; flushing is not a durable commit |
| [Virtual](docs/modules/virtual.md) | `import memory.virtual` | Capability probes, anonymous regions, page advice and discard, and best-effort NUMA binding |

`memory.compact` is intentionally out of scope; depending on a downstream
slot store would create a cycle.

## Documentation

- [Architecture and import DAG](docs/architecture.md) · [API design](docs/api-design.md)
- [Ownership, lifetime, and view invalidation](docs/ownership-lifetime.md) · [Mathematical laws](docs/laws.md)
- [DRIFT contracts](docs/contract.md) · [Testing](docs/testing.md) · [Governance](docs/governance.md) · [Evidence](docs/evidence.md)
- [Release checklist](docs/release.md)

## Verification & Development

Toolchain: **V 0.5.3**, **`vlint` 0.3.1 or later (policy v2)**, and **DRIFT 0.14.1**
(6 contracts / 55 cases). Install `radoxv/base` 0.2.2 in `~/.vmodules/base`
or check it out as a sibling named `base`.

```sh
export V_C_ERROR_BUG_REPORT_DISABLED=1
make check   # imports, docs and Quick Start, external probe, fmt, vet, tests,
             # ASan/LSan/UBSan, TSan, lint, DRIFT with mutants, bridge provenance
make package # source archive and SHA256SUMS in .build/dist
```

<details>
<summary>Individual verification targets</summary>

```sh
make check-imports     # enforce acyclic DAG and strict base + vlib allow-list
make check-docs        # verify version parity, Markdown links, DRIFT counts, and Quick Start V snippet
make ext-probe         # verify external VMODULES consumer imports (GC default and -gc none)
make fmt               # verify V formatting
make vet               # reject any v vet diagnostic
make test              # run all 12 unit/law suites + example (GC default)
make lsan              # run all test suites + example under -gc none + ASan/LSan/UBSan (0 leaks)
make tsan              # run allocator and pool concurrency suites under -gc none + ThreadSanitizer (0 races)
make lint              # run vlint policy check (gc_none = true, v_version = 0.5.3)
make drift-check       # validate .drift/ config, profile, and 6 approved contracts
make drift-gate        # execute tools/drift/tests/ bridge suite + contract mutants and run drift gate
make bridge-provenance # verify SHA-256 digests of vendored tools/drift/bridges/drift_v
```

</details>

[Organization CI](https://github.com/radoxv/.github) runs documentation checks,
native Linux and Windows tests, and Linux sanitizer and lint checks.
`make lsan` tests modules and examples under `-gc none`; `make tsan` tests
the allocator and pool concurrency suites. The local DRIFT gate is separate
from ordinary CI.

## Community & Support

- [Contributing](https://github.com/radoxv/.github/blob/main/CONTRIBUTING.md) · [Code of Conduct](https://github.com/radoxv/.github/blob/main/CODE_OF_CONDUCT.md)
- [Support](https://github.com/radoxv/.github/blob/main/SUPPORT.md) · [Security reporting](.github/SECURITY.md) · [Changelog](CHANGELOG.md)
- Sponsor development on GitHub Sponsors: [rad-ox](https://github.com/sponsors/rad-ox)

## License

MIT License ([`LICENSE`](LICENSE)).
