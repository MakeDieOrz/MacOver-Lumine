# Cross-Repository Contract & CC0 Fixture Vendoring Guide

- **Governing ADRs:** `ML-ADR-0001` (clean-room & license boundary), `ML-ADR-0002` (wire contract v1), `ML-ADR-0007` (cross-repo workflow)
- **Fixtures License:** CC0 1.0 Universal ([fixtures/LICENSE-CC0](fixtures/LICENSE-CC0))
- **Contract Specs & Tooling License:** Apache-2.0

## Why Vendoring Instead of Git Submodules?

Per `ML-ADR-0001` (Rule L3 & L5):
1. `MakeDieOrz/MacOver` (GPL-3.0 / AGPL-3.0) and `MakeDieOrz/MacOver-Lumine` (Apache-2.0) maintain a **strict clean-room and process boundary**.
2. Git submodules are **prohibited** in both directions so neither repository's CI, build graph, or license tree depends on fetching the other repository at build time.
3. All wire fixtures in `contract/fixtures/` are original synthetic payloads dedicated to the public domain under **CC0 1.0**, allowing `MakeDieOrz/MacOver` to vendor them directly into `Tests/` for pure-offline `URLProtocol` unit tests without license friction.

## Contract Release & Sync Workflow

1. **Freeze contract changes in `MakeDieOrz/MacOver-Lumine`:**
   - Update `contract/openapi.yaml`, `contract/schemas/`, and `contract/fixtures/`.
   - Regenerate `contract/fixtures/manifest.json` if any fixture changed.
   - Run the offline validation suite:
     ```bash
     swift run --package-path contract/conformance lumine-conformance --validate-schemas-only --contract-dir contract
     ```
   - Merge to `main` and tag `contract-vX` (or `contract-vX.Y` for backward-compatible minor additions).

2. **Export verified CC0 fixtures to a target directory:**
   ```bash
   bash contract/export_fixtures.sh /path/to/MacOver/Tests/LumineContractFixtures
   ```
   Optionally pin a human-readable tag label:
   ```bash
   bash contract/export_fixtures.sh /path/to/MacOver/Tests/LumineContractFixtures --contract-version contract-v1
   ```

3. **What `export_fixtures.sh` guarantees:**
   - Verifies **every** source file in `contract/fixtures/` against `contract/fixtures/manifest.json` (both SHA-256 digest and byte size) before copying, and fails if any unindexed or missing file exists.
   - Exports **only** CC0 files (`LICENSE-CC0`, `manifest.json`, and all indexed fixtures) — never exports Apache-2.0 source code or schemas into GPL-3.0 test bundles.
   - Generates `SHA256SUMS` and `VENDOR_INFO.json` (recording source repo, commit SHA, contract version, and `CC0-1.0` license).
   - Re-verifies all exported files via `shasum -a 256 -c SHA256SUMS` before returning exit code `0`.

4. **Host-side consumption (`MakeDieOrz/MacOver`):**
   - Implement Swift consumer types independently against `contract/openapi.yaml` and `contract/schemas/` (clean-room; never link or copy Swift source across repos).
   - Commit the vendored `Tests/` fixture directory together with `LICENSE-CC0`, `manifest.json`, `SHA256SUMS`, and `VENDOR_INFO.json`.
   - Verify offline in host CI with `shasum -a 256 -c SHA256SUMS` and `URLProtocol` replay unit tests.
