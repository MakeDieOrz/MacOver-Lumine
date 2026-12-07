# Upstream License Audit & Third-Party Compliance Inventory

- **Audit Date:** 2026-12-07 (UTC)
- **Governing ADR:** ML-ADR-0001 (`MakeDieOrz/MacOver-Lumine#1`)
- **Repository License:** Apache License 2.0 (see [LICENSE](../../LICENSE) and [NOTICE](../../NOTICE))
- **Status:** Completed — M1 license-audit blocker resolved for source, weights, and prompt templates.

---

## 1. Executive Summary

All upstream code, base/fine-tuned model weights, and inference framework dependencies required for `MakeDieOrz/MacOver-Lumine` are distributed under permissive OSI-approved licenses (**Apache-2.0** and **MIT**) that permit redistribution, quantization/derivative weight conversion, and commercial use subject to standard notice and attribution obligations.

| Asset | Upstream Source | Audited Revision / SHA | License | Redistribution | Quantization / Derivatives | Commercial Use | Action / Caveats |
|---|---|---|---|---|---|---|---|
| Lumine 2 source (`server/`, `client/`) | `github.com/LumineResearch/Lumine2` | `7132939a518057f395e9ddc58a70b0a3c06b433b` | Apache-2.0 | Permitted | Permitted | Permitted | Retain Apache-2.0 notice + `Copyright (c) 2026 Lumine 2 contributors`; mark modifications (Apache-2.0 §4). |
| Prompt templates (`client/prompts/games/`, `client/prompts/modes/`, `server/sash/assets/default_prompt.txt`) | `github.com/LumineResearch/Lumine2` | `7132939a518057f395e9ddc58a70b0a3c06b433b` | Apache-2.0 | Permitted | Permitted | Permitted | Apache-2.0 §4 modification notice required if adapted; commercial game titles are nominative text references only — never bundle game artwork/trademarks. |
| Model weights (`Lumine2`) | `huggingface.co/LumineResearch/Lumine2` | `64536d015fde3c5b519b05b314ada4c64beb646f` | Apache-2.0 | Permitted | Permitted | Permitted | Public, non-gated. Never commit weights to Git or GH Releases (ML-ADR-0001 / ML-ADR-0006). Derived quantized HF repos must include Apache-2.0 `LICENSE` and modification notice. |
| Model weights (`Lumine2-EN`) | `huggingface.co/LumineResearch/Lumine2-EN` | `6bad6ea536dd9464fdc27b0953f494fe3b519bbb` | Apache-2.0 | Permitted | Permitted | Permitted | Same terms and obligations as `LumineResearch/Lumine2`. |
| Base model (`Qwen3.5-9B`) | `huggingface.co/Qwen/Qwen3.5-9B` | `c202236235762e1c871ad0ccb60c8ee5ba337b9a` | Apache-2.0 | Permitted | Permitted | Permitted | Public, non-gated. Preserve upstream Apache-2.0 attribution when publishing converted/quantized weights. |
| Gameplay dataset (`Lumine2-data`) | `huggingface.co/datasets/LumineResearch/Lumine2-data` | `935e1050bd11cf45415c475a9ce89f73c232ef46` | CC BY 4.0 | Permitted w/ attribution | Permitted w/ attribution | Permitted | **Caveat:** CC BY 4.0 covers annotations/materials created by Lumine 2 authors; commercial game footage remains IP of respective game publishers. Do **not** commit gameplay screenshots/frames into this repo without clearance. |
| `mlx-swift-lm` (planned M3) | `github.com/ml-explore/mlx-swift-lm` | `main` (`LICENSE` blob `a8d1c45d4083afe381c7c28e8ebb063b4f9cfc72`) | MIT | Permitted | Permitted | Permitted | Include MIT copyright notice (`Copyright (c) 2024 ml-explore`) in `NOTICE` and binary distribution notices. |
| `mlx-swift` (planned M3) | `github.com/ml-explore/mlx-swift` | `main` (`LICENSE` blob `bb7f03109713c4d9298a4c9e4e24f0f163e4be5e`) | MIT | Permitted | Permitted | Permitted | Include MIT copyright notice (`Copyright (c) 2023 ml-explore`) in `NOTICE` and binary distribution notices. |
| Wire fixtures (`contract/fixtures/`) | `MakeDieOrz/MacOver-Lumine` (original) | Local | CC0 1.0 | Unrestricted | Unrestricted | Unrestricted | Dedicated to public domain so GPL-3.0 `MakeDieOrz/MacOver` can vendor fixtures cleanly without license friction. |

---

## 2. Detailed Primary-Source Findings

### 2.1 `LumineResearch/Lumine2` GitHub Repository

- **Inspected URLs:**
  - `https://api.github.com/repos/LumineResearch/Lumine2`
  - `https://raw.githubusercontent.com/LumineResearch/Lumine2/main/LICENSE`
  - `https://raw.githubusercontent.com/LumineResearch/Lumine2/main/server/LICENSE`
  - `https://raw.githubusercontent.com/LumineResearch/Lumine2/main/client/LICENSE`
  - `https://raw.githubusercontent.com/LumineResearch/Lumine2/main/README.md`
  - `https://api.github.com/repos/LumineResearch/Lumine2/contents/client/prompts/games`
  - `https://api.github.com/repos/LumineResearch/Lumine2/contents/client/prompts/modes`
- **Audited commit:** `7132939a518057f395e9ddc58a70b0a3c06b433b` (2026-12-07T07:48:52Z).
- **License files:** All three license files (`LICENSE`, `server/LICENSE`, `client/LICENSE`) contain the verbatim **Apache License, Version 2.0** text. Root `LICENSE` ends with `Copyright (c) 2026 Lumine 2 contributors`. No `NOTICE` file is present upstream.
- **README license terms:**
  - Code, documentation, and model weights: **Apache License 2.0**.
  - Dataset & annotations (`Lumine2-data`): **CC BY 4.0**.
  - Explicit third-party disclaimer: licenses apply only to materials authored by Lumine 2 contributors; commercial video games depicted in gameplay recordings and third-party dependencies remain the intellectual property of their respective owners.
- **Prompt templates inspected:**
  - `client/prompts/games/`: `cyberpunk_2077_cn.txt`, `cyberpunk_2077_en.txt`, `genshin_impact_cn.txt`, `genshin_impact_en.txt`, `spider_man_2_cn.txt`, `spider_man_2_en.txt`.
  - `client/prompts/modes/`: `instant.txt`, `instant.en.txt`, `reasoning.txt`, `reasoning.en.txt`.
  - `server/sash/assets/default_prompt.txt`.
  - All reside inside the Apache-2.0 repository with no conflicting per-file license headers or non-commercial clauses.

### 2.2 HuggingFace Model Repositories (`Lumine2`, `Lumine2-EN`, and Base `Qwen3.5-9B`)

- **`LumineResearch/Lumine2`** (`sha: 64536d015fde3c5b519b05b314ada4c64beb646f`, `gated: false`):
  - Hub API tags include `license:apache-2.0` and `base_model:finetune:Qwen/Qwen3.5-9B`.
  - Model card YAML frontmatter specifies `license: apache-2.0`.
  - Model card `## License` section states: *"The model weights are released under the **Apache License 2.0**. Games and game content shown in this card belong to their respective owners."*
  - Weight shards: 4 safetensors files (`model-00001-of-00004.safetensors` through `model-00004-of-00004.safetensors`), `config.json`, `tokenizer.json`, `tokenizer_config.json`, `preprocessor_config.json`, `processor_config.json`, `chat_template.jinja`.
- **`LumineResearch/Lumine2-EN`** (`sha: 6bad6ea536dd9464fdc27b0953f494fe3b519bbb`, `gated: false`):
  - Identical `license: apache-2.0` metadata and model card license section.
- **`Qwen/Qwen3.5-9B`** (`sha: c202236235762e1c871ad0ccb60c8ee5ba337b9a`, `gated: false`):
  - Hub API tags include `license:apache-2.0`; repository `LICENSE` file is verbatim **Apache License 2.0**.
- **Quantization & Redistribution Assessment (ML-ADR-0006):**
  - Apache-2.0 grants a perpetual, worldwide, royalty-free copyright and patent license to reproduce, prepare Derivative Works (including AWQ `mixed_4_6`, 6-bit, and 8-bit MLX quantizations and offline-compiled `action_dfa.bin` tables), publicly distribute, and use commercially.
  - Required compliance steps when publishing converted MLX weights on HuggingFace in M3:
    1. Include verbatim Apache-2.0 `LICENSE` in the derived HuggingFace repository.
    2. State in the model card that the repository contains MLX-quantized derivative weights converted from `LumineResearch/Lumine2` (or `Lumine2-EN`) at its pinned commit SHA, derived from `Qwen/Qwen3.5-9B`.
    3. Preserve upstream copyright attribution (`Lumine 2 contributors` and `Qwen`).
    4. Never commit `.safetensors`, `.gguf`, `.npz`, or `.mlpackage` files into `MakeDieOrz/MacOver-Lumine` Git or GitHub Releases.

### 2.3 MLX Swift Dependencies (Planned M3)

- **`ml-explore/mlx-swift-lm`**: MIT License (`Copyright (c) 2024 ml-explore`).
- **`ml-explore/mlx-swift`**: MIT License (`Copyright (c) 2023 ml-explore`).
- Both are fully compatible with Apache-2.0 static linking inside the standalone `macover-lumine-server` binary.

---

## 3. Clean-Room Boundary & Copyleft Isolation Checklist (ML-ADR-0001)

1. **Zero GPL/AGPL code in `MakeDieOrz/MacOver-Lumine`:** No source files, headers, or paraphrased implementations from `MakeDieOrz/MacOver` (GPL-3.0) or `PlayTools` (AGPL-3.0) may enter this repository.
2. **Strict out-of-process boundary:** Runtime integration occurs exclusively via HTTP/1.1 over Unix Domain Socket or loopback TCP plus stdin/stdout/stderr IPC (`ML-ADR-0003`). No `.dylib`, `dlopen` target, or SwiftPM library dependency targeting `MacOver.app` is permitted.
3. **CC0 fixture vendoring:** `contract/fixtures/` contains exclusively original synthetic payloads (no commercial game screenshots, no copied third-party assets) released under CC0 1.0 Universal, exported via `contract/export_fixtures.sh` without git submodules.
4. **200-frame evaluation dataset (M1/M3 note):** When assembling the `eval/` 200-frame parity benchmark (`ML-ADR-0007`), recorded commercial gameplay frames must **not** be committed directly into this Apache-2.0 Git repository; store only metadata/hash manifests in Git and keep raw frames in external/private storage or user-recorded local directories.
5. **Responsible-use alignment:** Upstream `Lumine2` warns against OS-level input escaping the target game window and prohibits online multiplayer cheating or ToS violations. `MacOver-Lumine` operates strictly as an inference/wire-protocol backend; input confinement and user safety controls are enforced by the host (`MO-ADR-0003`/`MO-ADR-0004`).
