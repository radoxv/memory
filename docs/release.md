# Release checklist

1. Verify the pinned V version (`.v-version`, `tools/v-commit`), `radoxv/base` tag (CI `v_deps`), and DRIFT revision (`tools/drift/revision`). Run `make check` and confirm native CI passes on Linux and Windows.
2. Verify all 6 DRIFT contracts are current and green (`make drift-check`, `make drift-gate`) and bridge checksums pass (`make bridge-provenance`).
3. Review API compatibility, `v.mod` version parity, and `CHANGELOG.md`. Never claim hard real-time, functional safety, or certified hardware zeroization from test results.
4. Run `make package` and verify the archive with `sha256sum -c SHA256SUMS` from `.build/dist` before tagging and publishing release artifacts.
