# MacOver-Lumine Offline Numerical Parity Evaluation (`eval/`)

Implements the offline numerical parity gates and 200-frame benchmark manifest schema defined in
**ML-ADR-0007** (and linked to **ML-ADR-0005** / **ML-ADR-0006**) as a **100% pure-Swift,
zero-external-dependency SwiftPM package** (`Foundation` only).

> [!NOTE]
> Real 9B Lumine 2 inference runs require a **≥36 GB Apple Silicon Mac** (cloud or self-hosted).
> The harness in `eval/` runs **100% offline with SwiftPM (`Foundation` only)** so all metric
> calculations, manifest checks, and unit tests execute cleanly on the 8 GB local dev box and
> ~7 GB GitHub macOS arm64 runner with zero Python dependencies.

## Layout

- `Package.swift` — SwiftPM package (`swift-tools-version: 6.0`, macOS 14+, zero external deps)
  exposing library `LumineEvalMetrics` and CLI executable `lumine-eval`.
- `dataset.schema.json` — JSON Schema (Draft 2020-12) for the deterministic 200-frame evaluation
  dataset manifest: **100 PC reference frames + 100 MacOver iOS capture frames** covering all 5
  required gameplay categories (`exploration`, `camera_combat`, `ui_click`, `loading_black`,
  `force_thinking`).
- `Sources/LumineEvalMetrics/Metrics.swift` — Implementation of all ML-ADR-0007 red-line gates and
  dataset manifest validation.
- `Sources/lumine-eval/main.swift` — CLI entrypoint (`evaluate`, `validate-dataset`, `thresholds`).
- `Tests/LumineEvalMetricsTests/` — Swift Testing suite verifying exact boundary pass/fail behavior
  for every metric and gate.

## ML-ADR-0007 Red-Line Thresholds

| Gate | Metric | Threshold | Notes |
|------|--------|-----------|-------|
| Preprocessing parity (`Swift CPU` vs reference) | `max_abs` (uint8) / float32 1-LSB | `== 0` (uint8) or `<= 1 LSB` (float32) | CPU uint8 Catmull-Rom (`a=-0.5`) per ML-ADR-0005 |
| Preprocessing parity | First-token `KL(P_ref \|\| Q_cand)` | `< 0.005` | Computed via log-softmax from logits |
| Swift BF16 vs PyTorch BF16 | First-action Top-1 agreement | `>= 0.99` (99.0%) | Exact argmax agreement over frames |
| Swift BF16 vs PyTorch BF16 | Mean `KL(P_ref \|\| Q_cand)` | `< 0.02` | Mean across evaluated frames |
| 150-step SASH drift (3 compressions + 30 evictions + FP32 `spinBack`) | Finite check + `KL` vs full recompute | Zero `NaN`/`Inf`, `KL < 0.03` | Every logit vector must be finite |
| Quantization (`AWQ mixed_4_6` vs BF16) | Action grammar validity | `100%` (`== 1.0`) | Every action must pass 6-slice grammar |
| Quantization (`AWQ mixed_4_6` vs BF16) | 6-slice key Jaccard | `>= 0.90` | Empty-empty slice Jaccard is `1.0` |
| Quantization (`AWQ mixed_4_6` vs BF16) | Mouse `dx/dy` MAE | `<= 8.0 px` | `maeDx`, `maeDy`, and `maeXY <= 8.0` |
| Quantization (`AWQ mixed_4_6` vs BF16) | Mouse direction cosine | `>= 0.96` | Stationary-stationary `(0,0)` cosine is `1.0` |
| Soak & thermal stability (15 min co-running 3D game) | Throughput decay | `<= 20%` (`<= 0.20`) | `(baseline - sustained) / baseline <= 0.20` |
| Soak stability (1000 steps) | Memory leak check | Zero monotonic leak | Steady-state RSS delta helper |

## Running Locally (SwiftPM, Offline)

```bash
swift test --package-path eval
swift run --package-path eval lumine-eval thresholds
swift run --package-path eval lumine-eval evaluate <report.json>
swift run --package-path eval lumine-eval validate-dataset <dataset-manifest.json>
```

## Storage & `.gitignore` Note

Commercial gameplay capture frames and `.jsonl` logs are **not** committed directly to Git
(`*.jsonl` is ignored globally by `.gitignore`, and upstream gameplay captures carry third-party
game IP constraints). Datasets are indexed by SHA-256 checksums via a manifest conforming to
`eval/dataset.schema.json` and stored in external secure storage.
