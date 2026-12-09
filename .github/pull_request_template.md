## Summary & linked issue

<!-- Explain what changed and why. Link related issues (e.g. Fixes #123) and call out any intentional behaviour changes. -->

## Affected surface

- [ ] `memory` (root module)
- [ ] `memory.layout`
- [ ] `memory.arena`
- [ ] `memory.pool`
- [ ] `memory.mapped`
- [ ] `memory.virtual`
- [ ] Build, Tools & CI (`Makefile`, `tools/`, `.github/`)
- [ ] DRIFT Contracts (`.drift/`, `tools/drift/tests/`)
- [ ] Documentation (`*.md`, `docs/`)

## Engineering & Compatibility Checklist

- [ ] `radoxv/base` remains the only external runtime dependency of `radoxv/memory` (`make check-imports`).
- [ ] Fail-closed defaults, alignment checks, and error atomicity preserved.
- [ ] Manual-memory safety under `-gc none` verified (`make lsan` passes with 0 leaks on Linux).
- [ ] `v fmt -verify`, `v vet`, and `vlint` produce no diagnostics.
- [ ] Docs and DRIFT contracts updated where behaviour changed (no weakened tests or unapproved contract edits).
- [ ] *(Recommended on green PRs)* Test-adequacy review considered with [Countergreen](https://github.com/rad-ox/countergreen) before merge.

Report suspected vulnerabilities privately per the [security policy](https://github.com/radoxv/memory/blob/main/.github/SECURITY.md).

## Local validation

```bash
make check-imports
make check-docs
make ext-probe
make fmt
make vet
make test
make lsan
make tsan
make bridge-provenance
# When DRIFT and vlint are available:
make check
```

## License

- [ ] I confirm that this contribution is submitted under the MIT License as set out in [`LICENSE`](https://github.com/radoxv/memory/blob/main/LICENSE) and the [organization contribution guide](https://github.com/radoxv/.github/blob/main/CONTRIBUTING.md).
