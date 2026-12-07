# ML-ADR-0008：Swift 优先主线工具链与 M3 纯 Swift 基准门禁（修订 ML-ADR-0005 / ML-ADR-0007）

## 状态与元信息
- **状态**：Accepted（已于 2026-12-07 冻结定稿；原提案见 [MakeDieOrz/MacOver-Lumine#8](https://github.com/MakeDieOrz/MacOver-Lumine/issues/8)）
- **归属仓库**：`MakeDieOrz/MacOver-Lumine`
- **里程碑**：M1: Remote Loop & Safe Execution（并约束 M3 入口门禁）
- **关联 / 修订 ADR**：修订 `ML-ADR-0005`（[#5](https://github.com/MakeDieOrz/MacOver-Lumine/issues/5) 决策 §1–§2）与 [ML-ADR-0007](0007-eval-parity-and-cross-repo-workflow.md)（详细规范 §1–§3）；关联 [ML-ADR-0001](0001-repo-boundary-and-license.md)、[ML-ADR-0004](0004-adhoc-packaging-and-ed25519-trust.md)、`ML-ADR-0006`（[#6](https://github.com/MakeDieOrz/MacOver-Lumine/issues/6)）

## 背景（Context）
`ML-ADR-0005` 原提案规划在 M3 启动前使用 `proto-python/`（基于 `mlx-vlm`）在云端 ≥36GB Mac 上运行 1–2 天基准门禁，`ML-ADR-0007` 亦允许日常开发与 CI 引入 Python 辅助脚本。但在实际推进 M1/M2 工程落地后，发现双语言主线带来显著摩擦与失真：
1. **维护双栈成本高且易漂移**：本仓交付物与宿主机 `MakeDieOrz/MacOver` 均为 Apple Silicon 原生 Swift 生态，在 `contract/conformance/`、`eval/`、`packaging/` 与 CI 中混用 Python 3.9 会引入环境差异、类型弱约束与重复实现。
2. **`proto-python/` 基准门禁存在保真度失真**：`mlx-vlm` 的 Prefill、KV/GDN 内存生命周期与 Metal cache 调度行为与最终交付的 `ml-explore/mlx-swift-lm` 并不等价，用 Python 原型判定 Go/No-Go 容易产生误判，且需要额外维护一份不面向用户分发的原型代码。
3. **Python 真正不可替代的环节仅限于云端离线转换与一次性黄金参考生成**：例如上游 PyTorch/HuggingFace 权重的 AWQ `mixed_4_6` 量化转换、从 `Lumine2/server/sash/protocol/action_grammar.py` 编译 `action_dfa.bin`，以及一次性运行 PyTorch `AutoProcessor`/BF16 生成 `eval/` 黄金参考张量与 logits。

## 决策（Decision）
确立 **Swift 优先主线（Swift-First Mainline）** 策略，并正式修订 `ML-ADR-0005` 与 [ML-ADR-0007](0007-eval-parity-and-cross-repo-workflow.md)：
1. **M1/M2 主线与 CI 100% 纯 SwiftPM + POSIX Shell**：
   - `mock/`、`contract/conformance/`、`eval/`、`packaging/`（含 `ed25519-tool/`）、`scripts/` 与 `.github/workflows/` 全部采用**零外部远程包依赖**的 SwiftPM（`swift-tools-version: 6.0+`、macOS 14+、仅 Apple SDK 模块 `Foundation`/`Darwin`/`CryptoKit`/`CommonCrypto`）与 macOS 原生 POSIX 工具（`shasum`、`codesign`、`jq` 等）。
   - 上述主线目录与 CI 中**严禁出现任何 `.py` 文件或 `python`/`python3` 调用**，确保 8GB M2 开发机与 ~7GB GitHub macOS arm64 Runner 均可在纯离线环境下构建与回归。
2. **修订 `ML-ADR-0005`（决策 §1–§2）：以极简纯 Swift `mlx-swift-lm` 基准程序取代 `proto-python/`**：
   - 废止新建或扩充 `proto-python/` 目录的计划；M3 首个 Issue 直接使用极简纯 Swift `mlx-swift-lm` 基准运行器在租用 ≥36GB M3/M4 Max 云 Mac 上跑 1–2 天入口门禁。
   - **Go/No-Go 客观红线保持不变**：同机共跑 30fps 3D 游戏，在 448p/540p 下 Action 步 **P50 ≤ 450 ms、P95 ≤ 600 ms**，游戏 1% Low **≥ 24 FPS**，24GB 模拟峰值内存 **≤ 11.5 GB 且零 Swap**；若 448p 仍 `> 700 ms`，本地模式明确限定为慢节奏/回合制场景。
3. **修订 [ML-ADR-0007](0007-eval-parity-and-cross-repo-workflow.md)（详细规范 §1–§3）：将 Python 严格隔离在云端离线工具目录 `tools/offline-convert/`**：
   - 仅允许在 `tools/offline-convert/` 下保留云端离线 Python 脚本，用途严格限定为三类：① AWQ `mixed_4_6` / 6-bit / 8-bit 权重转换；② `action_dfa.bin`（及可选 `draft_vocab.json`）导出；③ 一次性 PyTorch `AutoProcessor` / BF16 黄金参考输出生成（供纯 Swift `eval/` 套件离线比对）。
   - `tools/offline-convert/` **严禁**进入 GitHub Actions 日常 CI、**严禁**进入 8GB 本机开发环、**严禁**被打包或签名分发，且所有产出物严格遵守 [ML-ADR-0001](0001-repo-boundary-and-license.md) L4（权重不入 Git / GitHub Releases）。

## 详细规范（Specification）
1. **纯 Swift 主线 CI 流水线（[`.github/workflows/ci.yml`](../../.github/workflows/ci.yml)）**：
   - `bash scripts/check-clean-room.sh`（强制检查 `tools/offline-convert/` 之外零 `.py` 文件与零 `python`/`python3` 调用）
   - `swift test --package-path contract/conformance`
   - `swift run --package-path contract/conformance lumine-conformance --validate-schemas-only --contract-dir contract`
   - `swift build --package-path mock -c release && swift test --package-path mock`
   - `codesign -s - --options runtime` 冒烟与实时握手验证
   - `swift run --package-path contract/conformance lumine-conformance --server-bin mock/.build/release/macover-lumine-mock-server --fixtures-dir contract/fixtures`
   - `swift test --package-path packaging/ed25519-tool && bash packaging/test-packaging.sh --binary mock/.build/release/macover-lumine-mock-server`
   - `bash contract/export_fixtures.sh /tmp/ci-vendor-export`
   - `swift test --package-path eval`
2. **本机工具链约定**：
   - 若开发者本机 `xcode-select -p` 指向 `/Library/Developer/CommandLineTools`（不含 `XCTest` / `TestingMacros`），运行 `swift test` 时显式指定 `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer`；`swift build` 与 GitHub `macos-latest` Runner 均直接可用。

## 后果与权衡（Consequences）
- **正面**：彻底消除 M1/M2 与 CI 的 Python 依赖；M3 基准门禁直接实测目标 `mlx-swift-lm` 栈的真实性能与内存特征，零原型浪费；SwiftPM 类型系统与 `CryptoKit`/POSIX 原生能力统一全仓工程标准。
- **代价**：M3 云端基准门禁启动前需先编写极简 Swift `mlx-swift-lm` 载入与计时脚本（约 1 天工作量），且离线权重转换仍需在云端 GPU/大内存环境维护 `tools/offline-convert/`。

## 实现与验证索引（Implementation & Verification）
- 清洁室与主线纯 Swift 守卫：[scripts/check-clean-room.sh](../../scripts/check-clean-room.sh)。
- 纯 Swift 主线各 SwiftPM 包：[contract/conformance/Package.swift](../../contract/conformance/Package.swift)、[mock/Package.swift](../../mock/Package.swift)、[eval/Package.swift](../../eval/Package.swift)、[packaging/ed25519-tool/Package.swift](../../packaging/ed25519-tool/Package.swift)。
- 工作流与文档：[`.github/workflows/ci.yml`](../../.github/workflows/ci.yml)、[`.github/workflows/release.yml`](../../.github/workflows/release.yml)、[README.md](../../README.md)、[AGENTS.md](../../AGENTS.md)、[AGENTS.zh-CN.md](../../AGENTS.zh-CN.md)。

## 验收标准（Acceptance Criteria）
- [x] M1/M2 主线（`mock/`、`contract/conformance/`、`eval/`、`packaging/`、`scripts/`、`.github/workflows/`）实现 100% 纯 SwiftPM + POSIX Shell，主线零 `.py` 文件、零 `python3` 调用，并在 8GB M2 本机离线全部通过。
- [x] [scripts/check-clean-room.sh](../../scripts/check-clean-room.sh) 已增加主线目录零 `.py` 文件与脚本/CI 零 `python`/`python3` 守卫（仅豁免 `tools/offline-convert/`），且 [README.md](../../README.md) 与 [AGENTS.md](../../AGENTS.md) 已同步更新为纯 Swift 主线 + `tools/offline-convert/`。
- [ ] （M3 冻结前同步）待 `ML-ADR-0005`（[#5](https://github.com/MakeDieOrz/MacOver-Lumine/issues/5)）定稿冻结时，同步在正文将 `proto-python/` 更新为纯 Swift `mlx-swift-lm` 基准门禁 + `tools/offline-convert/`。
- [ ] （M3 延后）M3 首个 Issue 使用纯 Swift `mlx-swift-lm` 基准运行器在 ≥36GB 云 Mac 上完成 Go/No-Go 门禁实测。
