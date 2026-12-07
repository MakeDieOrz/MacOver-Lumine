# ML-ADR-0001：仓库边界、独立进程隔离与许可证合规（Apache-2.0）

## 状态与元信息
- **状态**：Accepted（已于 2026-12-07 冻结定稿；原提案见 [MakeDieOrz/MacOver-Lumine#1](https://github.com/MakeDieOrz/MacOver-Lumine/issues/1)）
- **归属仓库**：`MakeDieOrz/MacOver-Lumine`
- **里程碑**：M1: Remote Loop & Safe Execution
- **关联 ADR**：[ML-ADR-0002](0002-wire-contract-v1-and-sash-invariants.md)、[ML-ADR-0004](0004-adhoc-packaging-and-ed25519-trust.md)、`MO-ADR-0001`（[MakeDieOrz/MacOver#134](https://github.com/MakeDieOrz/MacOver/issues/134)）
- **后续修订 / 补充提案**：[ML-ADR-0008 (#8)](https://github.com/MakeDieOrz/MacOver-Lumine/issues/8)（Swift 优先主线工具链）、[ML-ADR-0011 (#11)](https://github.com/MakeDieOrz/MacOver-Lumine/issues/11)（200 帧评测集版权治理）

## 背景（Context）
`MakeDieOrz/MacOver` 宿主机采用 **GPL-3.0**，注入运行时 `PlayTools` 采用 **AGPL-3.0**；而上游 `LumineResearch/Lumine2` 与 Apple `ml-explore/mlx-swift-lm` 均采用宽松协议（Apache-2.0 / MIT）。此外，推理引擎（MLX、Metal shader 编译、9B 模型运行时）依赖重、迭代快且占用 6–10 GB 统一内存，若直接静态编入 `MacOver.app` 或放进主仓 SwiftPM：
1. 会拖慢主仓 `./ci/fast_check.sh --full` 编译与测试，并使主程序发布包膨胀；
2. 推理崩溃或 Metal 缓存会直接拖垮游戏窗口，且卸载模块无法立即归还统一内存；
3. 混入 GPL/AGPL 主仓可能引发与上游 Apache-2.0 代码及衍生作品的许可证边界争议。

## 决策（Decision）
1. **单开仓库 `MakeDieOrz/MacOver-Lumine`，采用 Apache-2.0 协议**，并维护 [NOTICE](../../NOTICE) 清晰标注上游 `LumineResearch/Lumine2`（Apache-2.0）与 `ml-explore/mlx-swift-lm` / `ml-explore/mlx-swift`（MIT）署名。
2. **严格的进程边界（Arm's-Length Out-of-Process IPC）**：
   - 本地运行时仅以独立子进程可执行文件（`macover-lumine-server` / `macover-lumine-mock-server`）形态存在，**严禁**以 `.dylib` / `dlopen` 或 SwiftPM 源码依赖方式链接进 `MacOver.app` 进程。
   - **Clean-Room 隔离**：**严禁**从 `MakeDieOrz/MacOver` 或 `PlayTools` 复制任何 GPL/AGPL 源码进本仓库；跨仓集成仅通过 `contract/` 下发布的 OpenAPI + JSON Schema + CC0 fixtures 约定，宿主侧自行独立实现 Swift 消费类型。
3. **契约同步方式**：`contract/` 变更在本仓库合并并打 `contract-vX` tag 后，由 `MacOver` 将 CC0 fixtures vendor 进 `Tests/`（**不使用 git submodule**）。
4. **权重不入库**：Git 仓库与 GitHub Releases 不托管任何模型权重文件（也不托管签名私钥）。
5. **M1 阻塞项（许可证审计）**：M1 首要任务即逐项核查 `LumineResearch/Lumine2` 源码、`Lumine2` / `Lumine2-EN` HF 权重及 `client/prompts/games/` 模板的再分发、量化与商用条款。

## 详细规范（Specification）
- 仓库顶层结构：`docs/adr/`、`docs/compliance/`、`contract/`、`mock/`、`server-swift/`（M3）、`eval/`、`prompts/`、`packaging/`、`scripts/`、`.github/workflows/`（原规划的云端原型目录 `proto-python/` 拟由 [ML-ADR-0008 (#8)](https://github.com/MakeDieOrz/MacOver-Lumine/issues/8) 修订为纯 Swift M3 基准门禁 + 云端离线转换目录 `tools/offline-convert/`）。
- 单一真源规则：本仓仅存放 `ML-ADR-*`（契约/服务端/打包/评测）；宿主集成与 `PlayTools` 相关决策在 `MakeDieOrz/MacOver` 的 `MO-ADR-*` 维护，跨仓仅保留实现跟踪引用（详见 [docs/adr/README.md](README.md)）。

## 后果与权衡（Consequences）
- **正面**：许可证边界清晰、主仓 CI 零污染、子进程被杀即可 100% 瞬间归还统一内存、8–16GB Mac 用户无需下载本地模块即可直连远程服务。
- **代价**：需维护 `contract-vX` 跨仓版本兼容矩阵与子进程生命周期/校验逻辑（由 [ML-ADR-0002](0002-wire-contract-v1-and-sash-invariants.md)、[ML-ADR-0003](0003-process-lifecycle-and-ipc.md)、[ML-ADR-0004](0004-adhoc-packaging-and-ed25519-trust.md) 解决）。

## 实现与验证索引（Implementation & Verification）
- 许可证与合规审计：[LICENSE](../../LICENSE)、[NOTICE](../../NOTICE)、[docs/compliance/upstream-license-audit.md](../compliance/upstream-license-audit.md)（2026-12-07 UTC 审计完成 `LumineResearch/Lumine2` 源码/prompt、HF `Lumine2` & `Lumine2-EN`、基座 `Qwen/Qwen3.5-9B`、`Lumine2-data`、`mlx-swift(-lm)`）。
- CC0 契约 Fixture 与无 Submodule Vendor 导出：[contract/VENDORING.md](../../contract/VENDORING.md)、[contract/export_fixtures.sh](../../contract/export_fixtures.sh)、[contract/fixtures/LICENSE-CC0](../../contract/fixtures/LICENSE-CC0)、[contract/fixtures/manifest.json](../../contract/fixtures/manifest.json)。
- 自动化清洁室与禁入物守卫：[scripts/check-clean-room.sh](../../scripts/check-clean-room.sh)、[.github/workflows/ci.yml](../../.github/workflows/ci.yml)。
- Clean-Room Prompt 模板基线：[prompts/schema/game-prompt.schema.json](../../prompts/schema/game-prompt.schema.json)、[prompts/templates/generic-action-rpg.json](../../prompts/templates/generic-action-rpg.json)。

## 验收标准（Acceptance Criteria）
- [x] 完成 `LumineResearch/Lumine2` 源码、HF 权重、内置游戏 prompt 的许可证核查并写入 [NOTICE](../../NOTICE) / [docs/compliance/upstream-license-audit.md](../compliance/upstream-license-audit.md)。
- [x] `contract/` 目录建立并打通无 submodule 的 CC0 fixture vendor 导出机制（`bash contract/export_fixtures.sh` 导出 14 份 CC0 文件并通过 `shasum -a 256 -c SHA256SUMS` 校验；宿主机侧 `MacOver/Tests/` 消费接入在 `MakeDieOrz/MacOver` 跨仓跟踪）。
- [x] 确认本仓库内零 GPL/AGPL 代码混入、零 `.dylib`、零模型权重与私钥（`bash scripts/check-clean-room.sh` 扫描全部跟踪文件 0 违规）。
