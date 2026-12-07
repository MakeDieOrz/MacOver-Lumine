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
- **Local Offline-Signed Fallback** (when GitHub hosted macOS arm64 runner capacity is congested):
  1. Build `mock` (or `server-swift`) and `packaging/ed25519-tool` in `-c release` and pass `lumine-conformance`.
  2. Package & sign in a temporary `0700` directory with `packaging/package-runtime.sh --private-key ... --public-keys packaging/public-keys.json`, verify with `ed25519-tool verify-bundle`, immediately delete the temporary private key file, generate `SHA256SUMS`, and publish via `gh release create`.
