# Security Policy

## Supported Versions

| Version | Supported |
| --- | --- |
| `0.1.x` | Yes |

## Reporting a Vulnerability

Do not disclose vulnerabilities in public issues, discussions, or pull requests.
Use one of these private channels:

1. [GitHub Private Vulnerability Reporting](https://github.com/radoxv/memory/security/advisories/new).
2. Email `rad-ox@users.noreply.github.com` with `[SECURITY] memory` in the subject.

Include the affected version, OS and architecture, V version (`v version`),
a minimal reproduction, and the impact and conditions needed to trigger it.

## Security Model and Verification

- **Minimal acyclic dependencies.** All 6 modules depend exclusively on
  `radoxv/base`, V 0.5.3 `vlib`, and platform C ABI, enforced by
  `python3 tools/check_imports.py`.
- **Fail-closed defaults and policy separation.** Zero values (`Struct{}`,
  `.unset`), invalid alignments, oversized metadata counts, cross-owner handles,
  and out-of-bounds ranges fail closed rather than falling back to hidden
  defaults.
- **Manual-memory safety.** `make lsan` compiles and runs every module test
  suite and the example under `-gc none` with ASan, LSan, and UBSan (`0` leaks),
  and `vlint` enforces `VL001`–`VL046` including arena/view/alignment safety
  rules.
- **Offline verification.** The Makefile exports
  `V_C_ERROR_BUG_REPORT_DISABLED=1` so V compiler checks do not send compile
  snippets externally. `make bridge-provenance` checks the vendored MIT DRIFT V
  bridge against `tools/drift/bridges/drift_v/PROVENANCE.sha256`.
