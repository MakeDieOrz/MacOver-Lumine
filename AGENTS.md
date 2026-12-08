# AGENTS.md — MacOver-Lumine Engineering Guide

This file is the working constitution for **every contributor, human or coding agent**, in
`MakeDieOrz/MacOver-Lumine`. Read it fully before changing anything.

> [!IMPORTANT]
> **Normative source order:** frozen `docs/adr/NNNN-<slug>.md` files (`0001–0004`, `0006–0011`) → ADR Issue
> [#5](https://github.com/MakeDieOrz/MacOver-Lumine/issues/5) (while `adr:proposed`) → this file. AGENTS.md is a
> digest. If it disagrees with an ADR, the ADR wins and this file must be fixed in the same PR. Never
> "fix" an ADR invariant in code without an ADR change.

---

## 1. Mission, Clean-Room & License Rules (ML-ADR-0001)

**Mission:** ship an out-of-process **Lumine 2** runtime for
[MakeDieOrz/MacOver](https://github.com/MakeDieOrz/MacOver): wire contract v1, a zero-compute
deterministic mock server, and (M3) a pure-Swift Apple Silicon MLX inference server
(`macover-lumine-server`). Milestones: **M1** remote loop + contract + mock → **M2** packaged,
signed mock through the host install chain → **M3** local Swift MLX server (behind a benchmark
gate) → **M4** optional enhancements. See [README.md](README.md).

Hard rules — a violation is a release blocker:

| # | Rule |
|---|------|
| L1 | **Apache-2.0 only.** Every file you add must be Apache-2.0-compatible. Keep [NOTICE](NOTICE) attributions (LumineResearch/Lumine2 Apache-2.0; ml-explore/mlx-swift(-lm) MIT) current when adding third-party material. |
| L2 | **Strict process boundary.** Code here runs only as a separate child process. **Never** ship a `.dylib`, a `dlopen` target, or a SwiftPM source dependency intended to load inside `MacOver.app`. |
| L3 | **Zero GPL/AGPL copy.** Never read-to-copy, paste, port, or paraphrase source from `MakeDieOrz/MacOver` (GPL-3.0) or `PlayTools` (AGPL-3.0) — including any local checkout such as `../maCover`. Agents must not open those source files at all. Integration is defined **only** by `contract/` (OpenAPI + JSON Schema + CC0 fixtures); the host writes its own consumer types. |
| L4 | **No weights, no keys.** No model weights (`*.safetensors`, `*.gguf`, `*.npz`, `*.mlpackage`, …) in Git **or** GitHub Releases. No signing private keys, tokens, or `.pem`/`.key` files anywhere in history. Weights are fetched by the host from HuggingFace at a pinned revision (ML-ADR-0006). |
| L5 | **Contract sync by vendoring, not submodules.** `contract/` changes merge here and are tagged `contract-vX`; MacOver vendors the CC0 fixtures into its `Tests/`. **No git submodules** in either direction. |
| L6 | **Upstream license audit is an M1 blocker.** Lumine2 source, `Lumine2`/`Lumine2-EN` HF weights, and `client/prompts/games/` templates must be audited for redistribution/quantization/commercial terms and recorded in `docs/compliance/` + [NOTICE](NOTICE) before redistributing derived assets. |

---

## 2. Repository Layout & Ownership

Most directories are **planned**; create them only when the owning ADR work starts.

| Path | Owns | Governing ADR | Notes |
|------|------|---------------|-------|
| `docs/adr/` | Frozen accepted ADRs `NNNN-<slug>.md` | all | Process: [docs/adr/README.md](docs/adr/README.md) |
| `docs/compliance/` | Upstream license audit, third-party inventory | 0001 | Feeds [NOTICE](NOTICE) |
| `contract/` | **Single source of truth:** `openapi.yaml`, JSON Schemas in `contract/schemas/` (`health`, `chat-completions`, `handshake`, `stderr`, `exit-codes`, `manifest`/`index`, `signature-envelope`, `public-keys`, weight shards), CC0 `fixtures/`, `conformance/` SwiftPM suite (`lumine-conformance`) | 0002, 0003, 0004, 0006, 0009, 0010 | Fixtures are CC0; everything else Apache-2.0 |
| `mock/` | SwiftPM zero-compute deterministic replay server (`macover-lumine-mock-server`) built from `contract/fixtures/` | 0002, 0003, 0004, 0009 | Must pass the full conformance suite; is the **first packaged module in M2** |
| `server-swift/` | SwiftPM: `LumineSASHCore` + `macover-lumine-server` on `ml-explore/mlx-swift-lm` | 0005, 0008 | The only end-user inference artifact; includes minimal M3 Swift benchmark gate |
| `tools/offline-convert/` | Cloud-only Python: AWQ `mixed_4_6` weight conversion, `action_dfa.bin` export, one-time PyTorch golden-reference generation | 0005, 0006, 0007, 0008 | **Planned for M3 offline use only.** Never run in CI or the 8 GB dev loop, never packaged; outputs obey L4 (`proto-python/` retired by `ML-ADR-0008`) |
| `eval/` | SwiftPM `LumineEvalMetrics` + `lumine-eval`: 200-frame parity red lines (KL / MAE / Jaccard), throughput & thermal gates | 0007, 0008, 0011 | Metric logic unit-tested in CI; real 9B runs only on ≥36 GB Macs (no commercial screenshots in Git) |
| `prompts/` | Game-semantic system prompt templates & SHA-256 freeze schema | 0001, 0002, 0010 | Host-side prompt policy lives in MO-ADR-0006 |
| `packaging/` | `ed25519-tool/` (SwiftPM + CryptoKit) and POSIX-shell scripts: static build, `codesign`, cdhash extraction, `manifest.json`/`index.json` generation, Ed25519 signing/verification | 0004, 0006, 0010 | Never contains private keys |
| `scripts/` | Dev/CI helper scripts (`check-clean-room.sh` incl. Swift-first `.py` guard) | 0001, 0007, 0008 | POSIX shell, offline, no Python |
| `.github/workflows/` | CI + protected `release-signing` pipeline | 0004, 0007, 0008, 0010 | Signing job gated by protected Environment |

---

## 3. Non-Negotiable Protocol & Runtime Invariants

### 3.1 Wire v1 & SASH (ML-ADR-0002, ML-ADR-0009) — applies to `mock/`, `server-swift/`, `contract/`

**Endpoints** (HTTP-compatible with upstream LumineResearch/Lumine2 — Endpoint-First):

- `GET /health` → required `reasoning` (bool), `force_thinking_steps` (int), `action_window_frames` (int),
  `max_len` (int), `reasoning_history_rounds` (int, required when `reasoning=true`); optional
  `modelId`, `revision`, `quant`, `protocolVersion`, `capabilities`. Local subprocess enforces Bearer auth
  (`401`) across `/health`, `/reset`, and `/v1/chat/completions` (`ML-ADR-0009`).
- `POST /reset` → clears session KV/GDN caches and reasoning history (returns `409 Conflict` while busy;
  hosts cancel/wait for slot release before calling `/reset` — `ML-ADR-0009`).
- `POST /v1/chat/completions` → **single concurrency slot; a concurrent request gets HTTP `409 Conflict`**.
  Supports `action_only` (returns `decoder_policy`; returns `409 ActionOnlyViolation` if called over
  non-empty reasoning history without `/reset` — `ML-ADR-0009`) and `include_reasoning_context`. In
  reasoning mode the response **must** include `reasoning_context.history`, with images as `image_ref`
  placeholders. Error responses use `{"detail": "..."}` (compatible with OpenAI `{"error": ...}`).
- `protocolVersion` is SemVer (`MAJOR.MINOR` normalized to `MAJOR.MINOR.0`): major must match, minor is
  backward compatible (`ML-ADR-0009`).

**SASH invariants** (breaking any of these collapses model quality or wipes the cache):

1. **Exactly two messages per turn: `[system, user_image_only]`.** The user message is one frame image and
   **zero text**. The task `<instruction>` lives at the end of the system message.
2. **System prompt is byte-immutable for the whole session.** Any byte change triggers
   `system_prompt_changed` and a full KV/GDN wipe. **Never** inject dynamic control modes (e.g. camera-lock
   state) or OCR text into system *or* user text. Control state reaches the model only through pixels
   (host-side virtual cursor compositing).
3. **Generation prompt:** `add_generation_prompt=False` + manually append `"<|im_start|>assistant\n"`.
   **Never** emit Qwen3.5's native `"<think>\n"` (it drops `<|action_start|>` from p≈0.9998 to rank 2159+).
4. **`STOP_IDS = [248078, 248046]`** (`<|action_end|>`, `<|im_end|>`). Do **not** use `config.json`'s
   `eos_token_id=248044`. Maintain the `pending_close` / `pending_tail` ledger.
5. **Timing:** `OBS_FPS = 5` (200 ms frame cadence), `ACTION_FPS = 30` — each turn outputs `dx dy wheel`
   plus 6 key slices of 33.3 ms. When running slower locally, **never stretch slice duration**.
6. **Idle reset:** servers run with `--idle-reset-secs 3600` (upstream default 10 s would forget during
   frozen Loading frames); the client owns lifecycle via explicit `/reset`.

### 3.2 Subprocess IPC & Lifecycle (ML-ADR-0003, ML-ADR-0009) — applies to `mock/` and `server-swift/` identically

- **Secrets:** the Bearer token arrives on **stdin line 1 only** (≤ 4096 bytes, non-blank); missing,
  empty, or EOF before line 1 exits **`2`** with nothing on stdout and no token logged (`ML-ADR-0009`).
  The host keeps stdin open. **Never** accept tokens via argv or environment variables, and never log them.
- **Orphan prevention:** **stdin EOF ⇒ immediate graceful exit (code 0)** — primary mechanism. Add
  `kqueue` `EVFILT_PROC` / `NOTE_EXIT` on the host PID as the second safeguard (handling `ESRCH` /
  `getppid() == 1` startup race by exiting `0` cleanly — `ML-ADR-0009`). Do not rely on `--parent-pid`
  polling.
- **Transport:** prefer a **Unix Domain Socket inside a host-private `0700` directory** (`sun_path ≤ 103`
  UTF-8 bytes; longer paths fail fast with exit `2` — `ML-ADR-0009`); fallback TCP `127.0.0.1:0` (host
  hides the port via PlayTools — MO-ADR-0002). Never bind non-loopback (exit `2`).
- **Ready handshake:** once listening, print **exactly one line** of JSON to stdout, nothing else on stdout:
  `{"ready":true,"port":<int|null>,"unixSocket":"<path|null>","protocolVersion":"1.0","pid":<int>}`
- **Logs:** JSON Lines on **stderr** with `ts`, `level`, `event`, `turn`, `latencyMs`; model-loading
  progress via stderr events or `/health`.
- **States:** `installing → verifying → starting → loadingModel(progress) → warming → ready ⇄ busy → degraded/crashed`.
  Startup performs a unified-memory + thermal precheck and refuses with an exit code. Restart policy
  (exp. backoff, ≤3 per 5 min, then circuit-break) is the host's job.
- **Exit codes** (keep in `contract/`, never repurpose):

| Code | Meaning |
|------|---------|
| `0` | Normal exit, including stdin EOF |
| `2` | Bad arguments / contract version mismatch |
| `3` | Model dir or weight shard hash verification failed |
| `4` | `mlx.metallib` SHA-256 self-check failed |
| `5` | Memory precheck failed / OOM |
| `6` | Unrecoverable Metal / inference engine error |

### 3.3 Ad-hoc + Ed25519 Trust Model (ML-ADR-0004, ML-ADR-0006, ML-ADR-0010) — applies to `packaging/`, release CI

- **No Developer ID, no notarization, no `.app` wrapper.** Ship a plain, append-only versioned directory
  `versions/<ver>/`; never mutate a published version in place.
- `macover-lumine-server` is a **single statically linked arm64 executable** (static `mlx-swift`, **no
  bundled custom `.dylib`**), signed with **`codesign -s - --options runtime`**. CI must smoke-test Metal JIT
  under hardened runtime.
- **`mlx.metallib` TOCTOU guard:** stored at `bin/mlx.metallib` in `versions/<ver>/` (`0644`); its
  SHA-256 is a compile-time constant inside the binary (covered by cdhash); the server verifies the file
  **before loading** and exits **`4`** on mismatch (`metallibSha256` may be `null` in M2 mock manifests —
  `ML-ADR-0010`).
- **Ed25519-signed `manifest.json` / `index.json`** (`.sig` JSON envelopes `{algorithm:"ed25519",keyId,signature}`
  over exact raw JSON bytes — `ML-ADR-0010`). All schemas live under `contract/schemas/`. `manifest.json`
  carries `id`, `version`, `protocolVersion`, `minHostVersion`, `arch`, `keyId`, `metallibSha256`,
  `executables[{path,cdhash}]`, `files[{path,sha256,size,mode}]`. `index.json` carries `versions`
  (`channel` in `["stable","beta","mock"]`), `revoked` (by `versions`/`cdhashes`/`keyIds`), `notAfter`,
  `publicKeys`, and primary `weights[]` (`ML-ADR-0010`). The host pins **`[current, next]`** public keys;
  rotate by publishing a `current`-signed index announcing `next`, then switch after a grace period.
- Private signing keys live **only** in a protected GitHub Environment with manual approval.
- Threat model covers network/supply-chain tampering, the sandboxed game process, and corruption — **not**
  same-user local malware. Don't add complexity aimed at the latter without an ADR.
- **Zero derivative weights — decoupled & locally converted (`ML-ADR-0006`):** never host or redistribute
  converted/quantized weights in Git, Releases, or derivative HF repos. Signed `index.json.weights[]`
  (`packaging/upstream-weights.json`) pins ONLY official Apache-2.0 upstream HF repos
  (`LumineResearch/Lumine2` @ `64536d01`, `LumineResearch/Lumine2-EN` @ `6bad6ea5`) with per-shard
  SHA-256 + `ActionDFA` hash (`manifest.json.weights[]` optional pinning). The host app downloads and
  verifies upstream shards in-app (`MO-ADR-0009`), queries `macover-lumine-server --recommend-quant`
  (`contract/schemas/recommend-quant-response.schema.json`), and converts offline via
  `macover-lumine-server --convert-weights --quant auto --delete-source-shards` (`>=48 GiB -> q8`,
  `>=30 GiB -> q6`, `<30 GiB -> mixed_4_6`; `contract/schemas/convert-weights-summary.schema.json`),
  never maintaining standalone shell download scripts. The inference server reads only from host-injected
  `--model-dir <ModelRoot>/<modelSlug>-<shortRevision8>-<quant>/` (hash failure ⇒ exit `3`).

### 3.4 Apple Silicon MLX Engine Guardrails (ML-ADR-0005, amended by ML-ADR-0008) — applies to `server-swift/` and the M3 benchmark gate

- **Gate first:** before any Swift engine rewrite, the first M3 Issue runs a 1–2 day minimal pure-Swift
  `mlx-swift-lm` benchmark on a rented M3/M4 Max ≥36 GB Mac (`ML-ADR-0008` supersedes `proto-python/`).
  **Go** thresholds: with a 30 fps 3D game co-running, at 448p/540p: action step **P50 ≤ 450 ms,
  P95 ≤ 600 ms**, game 1% low **≥ 24 FPS**, peak memory **≤ 11.5 GB, zero swap** (24 GB simulated). If
  448p > 700 ms, local mode is scoped to slow-paced play.
- **KV:** the 8 full-attention layers stay **BF16** in a custom **`SlideableMRoPEKVCache`** (range slicing +
  **FP32 `spinBack`** of the first 64 dims). **No KV quantization** (`QuantizedKVCache` is forbidden).
- **GDN:** the 24 GDN layers stay `MambaCache` subclasses (keep `CompiledDecodeSegment` fast path); reasoning
  checkpoints **materialize** `convState`/`recState` (`take`/`contiguous` + `MLX.eval()`), never lazy slices.
- **Decode:** v1 does **not** use the stock `Qwen35MTP`. Use **chunked prefill, `chunk = 256`**, an offline
  compiled **`ActionDFA` sparse action head**, and two-stage sampling (`REASONING_TOP_P=0.95`,
  `ACTION_TOP_P=0.99`). MTP only with `draft_vocab.json` (K=4096) and >15% net speedup, via ADR.
- **Quantization:** ViT stays BF16; 24 GB tier = **AWQ `mixed_4_6`** (6/8-bit for action rows of `lm_head`
  and key GDN projections, calibrated on real game frames), `action_window_frames = 32–45`,
  `MLX.GPU.set(cacheLimit: 512MB)`; ≥36 GB may use 6/8-bit. Default input tiers 448p (`800×448`) and
  540p (`960×544`).
- **Preprocessing:** CPU **uint8 anti-aliased Catmull-Rom (`a=-0.5`)** bicubic, bit-aligned with
  `Qwen2VLImageProcessorFast`. No CoreImage / `Qwen3VLProcessor` resize path.
- **Rejected:** Core ML / ANE ViT conversion. Do not reopen without a new ADR.
- Host refuses local mode below 24 GB physical RAM (host UI, ML-ADR-0006); the server must still fail fast
  with exit `5` if its own precheck fails.

---

## 4. Environment & CI Constraints (ML-ADR-0007)

- **Local dev box: Apple M2, 8 GB RAM, Swift 6.4+.** **GitHub macOS arm64 runner: ~7 GB RAM.**
  Neither can run the 9B model. Design every M1/M2 artifact to build and test there.

> [!IMPORTANT]
> **Swift-First Mainline (`ML-ADR-0008`).** The M1/M2 mainline — `mock/`, `contract/conformance/`, `eval/`,
> `packaging/` (incl. `ed25519-tool/`), `scripts/`, and `.github/workflows/` — is **100% SwiftPM + POSIX
> shell**. No Python in daily dev or CI, and **no `.py` files** outside `tools/offline-convert/` (enforced
> by `scripts/check-clean-room.sh`). Python is confined to cloud-only offline work under
> `tools/offline-convert/`.

- **Zero external dependencies, offline-runnable:** every mainline SwiftPM package uses swift-tools 6.0+,
  macOS 14+, Apple SDK modules only (`Foundation`, `Darwin`, `CryptoKit`), **no remote package
  dependencies**; shell scripts use only stock macOS tools (`shasum`, `codesign`, `jq`, …). Nothing may need
  the network.
- The **distributable mock** goes through the same codesign/cdhash chain as the real server (ML-ADR-0004 M2
  test), so it is a native arm64 SwiftPM executable.
- **Repo CI** (pure Swift, no `python3`): clean-room check; SwiftPM build + `swift test` for `mock/`,
  `contract/conformance/`, `eval/`, `packaging/ed25519-tool/`; `codesign -s - --options runtime` smoke;
  `lumine-conformance` against the built mock; packaging tamper tests; fixture export. M3 adds SASH
  compression/eviction unit tests on a **tiny random-weight model** of the same architecture.

  ```sh
  bash scripts/check-clean-room.sh
  swift test --package-path contract/conformance
  swift run  --package-path contract/conformance lumine-conformance --validate-schemas-only --contract-dir contract
  swift build --package-path mock -c release && swift test --package-path mock
  swift run  --package-path contract/conformance lumine-conformance \
    --server-bin mock/.build/release/macover-lumine-mock-server --fixtures-dir contract/fixtures
  swift test --package-path packaging/ed25519-tool
  bash packaging/test-packaging.sh --binary mock/.build/release/macover-lumine-mock-server
  bash contract/export_fixtures.sh /tmp/ci-vendor-export
  swift test --package-path eval
  ```
- **9B benchmarks / 200-frame parity:** only on cloud/self-hosted **≥36 GB** Macs, manual or nightly.
- **Parity red lines** (`eval/`, must pass before an M3 release):

| Check | Threshold |
|-------|-----------|
| Swift CPU preprocessing vs Python `AutoProcessor` (golden refs generated offline) | `max_abs == 0` (or ≤ 1 LSB float); first-token KL < 0.005 |
| Swift BF16 vs PyTorch BF16 (golden refs generated offline) | first-action Top-1 ≥ 99.0%; mean KL < 0.02; after 150 steps (3 compressions + 30 evictions w/ FP32 `spinBack`) zero NaN/Inf and KL < 0.03 vs full recompute |
| AWQ `mixed_4_6` vs BF16 | 100% grammar-valid actions; 6-slice key Jaccard ≥ 0.90; mouse `dx/dy` MAE ≤ 8 px, cosine ≥ 0.96 |
| Soak / thermal | 1000 steps zero leaks; 15 min co-running a game, throughput decay ≤ 20% on Max MBP |

- **Release pipeline:** `git tag vX.Y.Z` → static arm64 build (embedded metallib SHA-256) →
  `codesign -s - --options runtime` → version-dir archive → `manifest.json` + `index.json` →
  **manual approval in a protected GH Environment** → offline Ed25519 signing → GitHub Release.

> [!WARNING]
> **[.gitignore](.gitignore) pitfalls:** `*.jsonl` is ignored globally, so JSONL fixtures/eval indexes are
> silently dropped — add a scoped negation (e.g. `!contract/fixtures/**/*.jsonl`) in a separate
> `chore:` commit, or `git add -f` deliberately. Also ignored: any directory named **`models/`** (don't use
> that name for source folders), `dist/`, `.staging/`, `*.metallib`, `*.key`, `*.pem`. Never negate the
> weight or key patterns.

---

## 5. ADR Governance & Git Workflow

**ADR-as-Issue lifecycle** ([docs/adr/README.md](docs/adr/README.md)):
Issue labelled `adr` + `adr:proposed` (review) → `adr:accepted` → freeze final text to
`docs/adr/NNNN-<slug>.md` (slug already named in each Issue's status line) → update the Issue to point at
the file (the file is then authoritative) → `adr:superseded` with bidirectional links when replaced.

- **Dual-repo single source of truth:** `ML-ADR-*` (contract, server, packaging, weights, eval, CI) live
  **here**; `MO-ADR-*` (host integration, ExternalRuntime install/sandbox, SCStream observation, input safety,
  PlayTools SHM, prompt policy, remote TLS/privacy, Sparkle EdDSA) live in
  [MakeDieOrz/MacOver](https://github.com/MakeDieOrz/MacOver/issues?q=label%3Aadr). Never duplicate an ADR;
  track cross-repo work with an ordinary Issue saying `Implements MakeDieOrz/MacOver-Lumine#N`.
- Any change to a §3 invariant, the exit-code table, the handshake, or `contract/` semantics **requires an
  ADR change first**; contract changes also bump `contract-vX` and `protocolVersion` per SemVer.
- **Conventional Commits** (`feat:`, `fix:`, `docs:`, `chore:`, `test:`, `refactor:`, `ci:`, `build:`,
  `legal:`; scopes like `docs(adr):`, `feat(mock):`). Independent SemVer per artifact.
- **Trunk-based:** `main` + short-lived feature branches; small, focused commits.
- **Agents never `git push`, tag, publish releases, or edit GitHub Issues/labels unless explicitly asked.**
  Commit locally only when your task says so.

### Pre-completion verification checklist (mandatory)

Before declaring any task done, confirm each item and report what you ran:

1. **Scope:** only files you own/were asked to change are modified (`git status`, `git diff --stat`).
2. **Clean room:** no code from MacOver/PlayTools; new third-party material is Apache-2.0-compatible and
   reflected in [NOTICE](NOTICE) / `docs/compliance/`.
3. **No secrets or weights staged:** `git diff --cached --name-only` has no weights, keys, tokens, or large
   binaries; no token ever appears in argv, env, or logs.
4. **Invariants intact:** §3 rules unchanged unless an ADR changed them; exit codes and handshake match `contract/`.
5. **Builds & tests offline on 8 GB:** where present, `swift build` / `swift test --package-path` for `mock/`,
   `contract/conformance/`, `eval/`, `packaging/ed25519-tool/`, plus `lumine-conformance` against `mock/` and
   the shell self-tests, all pass without network; no `.py` file or `python3` call entered the mainline.
6. **Files actually tracked:** new fixtures are not swallowed by [.gitignore](.gitignore) (`git status --ignored`).
7. **Docs consistent:** relative links resolve; README / AGENTS.md / ADRs do not contradict each other.
8. **Commit hygiene:** Conventional Commit message; nothing pushed.

---

## 6. Known Open Points (M3 Proposed ADRs)

All M1/M2/weight-conversion contract, IPC, packaging, toolchain, and eval metric ambiguities have been
resolved and frozen in `ML-ADR-0006`, `ML-ADR-0008`–`0011`. The sole remaining `adr:proposed` decision
waits on real 9.65B ≥32/36/64 GB Mac execution:

- **#5 (`ML-ADR-0005`)**: Pure-Swift `mlx-swift-lm` ≥32/36/64 GB real-9.65B Go/No-Go benchmark gate,
  `bf16`/`q8`/`q6`/`mixed_4_6` 200-frame parity check (`ML-ADR-0007`), and `SASHEngine` reasoning-history
  compression / `force_thinking_steps` completion (updated per `ML-ADR-0008` & `ML-ADR-0006` before freezing).
