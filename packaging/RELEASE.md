# MacOver-Lumine Runtime Release & Ed25519 Signing Runbook

Governing ADRs:
- [ML-ADR-0004](../docs/adr/0004-adhoc-packaging-and-ed25519-trust.md) — Ad-hoc Hardened Runtime packaging & Ed25519 trust chain
- [ML-ADR-0010](../docs/adr/0010-manifest-weights-signature-envelope-and-prompt-contract.md) — Signature envelopes, dual-key trust set, and release channels

---

## 1. Protected `release-signing` GitHub Environment

Private Ed25519 signing keys are stored **only** inside the protected GitHub Environment `release-signing` (with required manual reviewer approval) and are never committed to Git or placed in GitHub Releases:

- `ED25519_PRIVATE_KEY_JSON` — Active `current` Ed25519 private key JSON (`{"keyId","algorithm":"ed25519","privateKeyBase64"}`).
- `ED25519_NEXT_PRIVATE_KEY_JSON` — Pre-generated `next` Ed25519 private key JSON reserved for scheduled key rotation.
- `ED25519_PUBLIC_KEYS_JSON` — Canonical `[current, next]` public key array matching [packaging/public-keys.json](public-keys.json) and [contract/schemas/public-keys.schema.json](../contract/schemas/public-keys.schema.json).

---

## 2. Host Integration (`MacOver` / `MO-ADR-0002`)

1. Pin the public key array from [packaging/public-keys.json](public-keys.json) inside `MacOver`.
2. Fetch `index.json` + `index.json.sig` from the target release (for M2 mock testing: `https://github.com/MakeDieOrz/MacOver-Lumine/releases/download/v0.2.0-mock.1/index.json`).
3. Verify `index.json.sig` against the pinned `[current, next]` public keys, confirm `notAfter > now`, `revoked` does not match `version` / `keyId` / `cdhash`, and `minHostVersion` / `protocolVersion` are compatible.
4. Download `manifest.json`, `manifest.json.sig`, and `macover-lumine-<version>-arm64.tar.gz`, verify `manifest.json.sig`, `O_NOFOLLOW` SHA-256 of every file in `versions/<version>/` (rejecting symlinks and extra files), and confirm `cdhash` before `POSIX_SPAWN_START_SUSPENDED` + `SIGCONT`.

---

## 3. Dual-Key `[current, next]` Rotation

1. Publish a `current`-signed `index.json` announcing the new `next` public key in `publicKeys[]` (keeping both `current` and `next` valid).
2. Update `MacOver` to pin `[current, next]` before retiring the old key.
3. Promote `next` to `ED25519_PRIVATE_KEY_JSON`, generate a fresh `next` keypair, update [packaging/public-keys.json](public-keys.json) and `ED25519_PUBLIC_KEYS_JSON`, and publish the next signed `index.json` (adding the old `keyId` to `revoked.keyIds` if compromised).

---

## 4. Standard CI Release & Local Signed Fallback

- **Standard CI Release**: push an annotated SemVer tag (`git tag -a vX.Y.Z -m ... && git push origin vX.Y.Z`) to trigger [`.github/workflows/release.yml`](../.github/workflows/release.yml), then approve the `release-signing` deployment in GitHub Actions.
- **Local Build + Protected CI Signing Fallback** (when GitHub hosted macOS arm64 runner capacity is congested, without exporting private keys):
  1. Build and locally self-verify on Apple Silicon (`bash packaging/build-server-swift.sh --out-dir /tmp/ml-rel/bin --with-bench`), then package unsigned staged files via `bash packaging/package-runtime.sh --binary ... --metallib ... --version <ver> --channel <beta|stable|mock> --public-keys packaging/public-keys.json --key-id key-2026-01 --out-dir /tmp/ml-rel/dist`.
  2. Upload `macover-lumine-<ver>-arm64.tar.gz`, `manifest.json`, and `index.json` to a **Draft Release** `v<ver>` via `gh release create v<ver> ... --draft [--prerelease]`.
  3. Trigger `gh workflow run release.yml --ref main -f version=<ver> -f channel=<ch> -f target=server-swift -f sign_draft_tag=v<ver>` and approve `release-signing`: `ubuntu-latest` downloads the draft assets, verifies archive/manifest/file integrity, stamps `keyId` + `manifestSha256` + `publicKeys`, computes OpenSSL Ed25519 `.sig` envelopes, uploads all 7 signed assets, and publishes the Release.
- **Local Offline-Signed Fallback** (only if GitHub Actions is entirely unavailable; requires temporary offline key access):
  1. Build `mock` (or `server-swift`) and `packaging/ed25519-tool` in `-c release` and pass `lumine-conformance`.
  2. Package & sign in a temporary `0700` directory with `packaging/package-runtime.sh --private-key ... --public-keys packaging/public-keys.json`, verify with `ed25519-tool verify-bundle`, immediately delete the temporary private key file, generate `SHA256SUMS`, and publish via `gh release create`.
