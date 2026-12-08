# ML-ADR-0006：零衍生权重托管、官方原仓校验与本机纯 Swift 转换架构

## 状态与元信息
- **状态**：Accepted（已于 2026-12-08 冻结定稿；原提案见 [MakeDieOrz/MacOver-Lumine#6](https://github.com/MakeDieOrz/MacOver-Lumine/issues/6)）
- **归属仓库**：`MakeDieOrz/MacOver-Lumine`
- **里程碑**：M3: Local Swift MLX Server
- **关联 ADR**：[ML-ADR-0001](0001-repo-boundary-and-license.md)、[ML-ADR-0004](0004-adhoc-packaging-and-ed25519-trust.md)、`ML-ADR-0005`（[#5](https://github.com/MakeDieOrz/MacOver-Lumine/issues/5)）、[ML-ADR-0008](0008-swift-first-toolchain-and-m3-benchmark-gate.md)、[ML-ADR-0010](0010-manifest-weights-signature-envelope-and-prompt-contract.md)
- **宿主机配套 ADR**：`MO-ADR-0002`（[MacOver#135](https://github.com/MakeDieOrz/MacOver/issues/135)）、`MO-ADR-0009`（应用内官方权重拉取与本机转换编排）

## 背景（Context）
早期草案曾设想由项目方在云端预先量化并另建 HuggingFace 仓库分发 AWQ `mixed_4_6` 衍生权重，但这带来两项现实负担：
1. **衍生品分发与维护成本**：即便上游权重同为 Apache-2.0，另行托管分发量化模型仍需持续承担衍生模型仓库的 `LICENSE`/署名维护与同步更新成本（且若使用真实游戏帧做云端 AWQ 校准还须额外隔离商业游戏版权数据）。
2. **多档位内存机型并存**：实际硬件跨度覆盖 24 GB（最小本地门槛）、32–36 GB 与 64 GB Apple Silicon Mac，单一量化档位要么牺牲高内存机型的精度，要么拖慢下载体积与双份磁盘占用。

同时，[LocalMLXConverter.swift](../../server-swift/Sources/LumineSASHCore/LocalMLXConverter.swift) 已基于 `ml-explore/mlx-swift` 的 Metal GPU / C++20 内核实现纯 Swift 逐分片流式量化与 `action_dfa.bin` 本地编译，无需任何 Python 环境即可在终端用户本机完成原版权重到 MLX 的就地转换。

## 决策（Decision）
确立 **「零衍生权重托管 + 宿主机应用内直连官方原仓下载 + 离线纯 Swift 子进程流式就地转换」** 为生产与测试统一架构：

1. **零衍生权重托管原则（Zero Derivative Distribution）**：
   - 本仓库 Git、GitHub Releases 以及关联第三方存储**永远不托管、不再分发任何原版或量化衍生模型权重**。
   - Ed25519 签名的 `index.json.weights[]`（真源模板见 [packaging/upstream-weights.json](../../packaging/upstream-weights.json)）**仅索引上游官方 Apache-2.0 HuggingFace 仓库**：
     - `LumineResearch/Lumine2` @ `64536d015fde3c5b519b05b314ada4c64beb646f`
     - `LumineResearch/Lumine2-EN` @ `6bad6ea536dd9464fdc27b0953f494fe3b519bbb`
   - 每条索引项固定 `revision` commit SHA、全部原始分片与配置 JSON 的精确字节 `size` 与 `sha256`，以及预编译 `action_dfa.bin` 的目标摘要 `actionDfaSha256`（`ce6ba3f6b9f8d36eeaa7d8fb1a1f1cb790b9bdc00ea3393236677782a3c73d89`）。

2. **统一的应用内闭环分工（禁止维护独立终端下载脚本）**：
   - **网络层完全留在 `MacOver.app` 宿主机（`MO-ADR-0009`）**：宿主机使用原生 `URLSession`（复用系统代理、`HF_ENDPOINT` 镜像、断点续传、UI 进度条与盘符空间检查）下载签名 `index.json.weights[]` 列出的官方文件并校验原始 SHA-256。
   - **转换与校验完全落在 `macover-lumine-server` 独立子进程**：子进程保持零外网权限，仅通过本地 `--recommend-quant` 与 `--convert-weights` 对已落盘原仓目录做离线流式转换与完整性自检，禁止在仓库内分发独立于宿主 UI 的壳脚本下载工具。

3. **按物理内存自动选档（`--recommend-quant` & `--quant auto`）**：
   - **`>= 48 GiB`（64 GB Mac）**：默认推荐 **`q8`**（可选手动切换 `bf16` 无损对照）；
   - **`>= 30 GiB`（32–36 GB Mac）**：默认推荐 **`q6`**（高精度且完全无需激活校准）；
   - **`< 30 GiB`（24 GB 门槛机型）**：默认推荐 **`mixed_4_6`**（`vision_tower` 保持 BF16，`language_model.lm_head` 与 `linear_attn.{in_proj_qkv,in_proj_z,in_proj_a,in_proj_b,out_proj}` 保持 6-bit，其余 2D 线性投影 4-bit group-64）。
   - `tools/offline-convert/convert_awq_mixed_4_6.py` 降级为可选研究对比脚本；若 32G/64G 与 24G 本机 `LocalMLXConverter` 产物通过 `ML-ADR-0007` 对齐门槛，生产流程全程零 Python、零衍生模型分发。

4. **流式内存上限与安全空间回收**：
   - 预扫描（`detectCheckpointConventions`）仅读取 `.safetensors` 文件头 8 字节长度与 JSON header（`< 100 KB` 内存），随后逐分片读取、Metal 量化写盘并 `Memory.clearCache()`，将 9.65B 转换期峰值内存控制在 ~2–4 GB。
   - `--verify-source-manifest <path> [--model-id <id>]` 在转换前通过 `lstat`/`O_NOFOLLOW` 全量校验源分片大小与 SHA-256，在转换后比对生成的 `action_dfa.bin` 与期望 `actionDfaSha256` 并写入/复核 `weights.sha256`。
   - 支持 `--delete-source-shards`（每写出一个输出分片立即删除对应源 `.safetensors`，其余文件在整包 `WeightDirectoryVerifier.verify()` 通过后删除）与 `--delete-source`；强制校验源目录与目标目录既不相同也不存在父子嵌套，否则以退出码 `2` 拒绝执行。

5. **跨仓 CLI + JSON Schema 契约**：
   - `macover-lumine-server --recommend-quant` 输出单行 JSON，规范见 [contract/schemas/recommend-quant-response.schema.json](../../contract/schemas/recommend-quant-response.schema.json)；
   - `macover-lumine-server --convert-weights ...` 在 `stderr` 按分片输出 [stderr-event.schema.json](../../contract/schemas/stderr-event.schema.json) `loadingModel` 事件（`progress` ∈ `[0.0, 1.0]`），完成后在 `stdout` 输出单行 JSON 汇总，规范见 [contract/schemas/convert-weights-summary.schema.json](../../contract/schemas/convert-weights-summary.schema.json)；
   - 启动推理服务仍仅通过宿主机注入 `--model-dir <ModelRoot>/<modelSlug>-<shortRevision8>-<quant>` 加载（不与 `versions/<ver>/` 混放），每次加载经 `WeightDirectoryVerifier` 校验 `weights.sha256`，失败退出码 `3`。

## 后果与权衡（Consequences）
- **正面**：彻底消除第三方衍生模型合规与托管负担；用户本机端到端仅依赖上游官方仓库与 Apache-2.0 纯 Swift 运行时；64 GB / 32 GB 机型可开箱获得 `q8` / `q6` 高精度。
- **代价**：首次配置本地推理时本机需下载官方 BF16 分片（~19.3 GB）再就地转换（启用 `--delete-source-shards` 后额外瞬时磁盘峰值降至约 1–2 GB）；网络体验完全取决于 `MacOver.app`（`MO-ADR-0009`）断点续传实现。

## 实现与验证索引（Implementation & Verification）
- 纯 Swift 流式转换器与 CLI：[server-swift/Sources/LumineSASHCore/LocalMLXConverter.swift](../../server-swift/Sources/LumineSASHCore/LocalMLXConverter.swift)、[server-swift/Sources/LumineSASHCore/ServerRunner.swift](../../server-swift/Sources/LumineSASHCore/ServerRunner.swift)、[server-swift/Sources/LumineSASHCore/WeightDirectoryVerifier.swift](../../server-swift/Sources/LumineSASHCore/WeightDirectoryVerifier.swift)。
- 官方原仓清单与签名集成：[packaging/upstream-weights.json](../../packaging/upstream-weights.json)、[packaging/package-runtime.sh](../../packaging/package-runtime.sh)、[packaging/test-packaging.sh](../../packaging/test-packaging.sh)、[`.github/workflows/release.yml`](../../.github/workflows/release.yml)。
- 跨仓 Schema 契约：[contract/schemas/index.schema.json](../../contract/schemas/index.schema.json)、[contract/schemas/recommend-quant-response.schema.json](../../contract/schemas/recommend-quant-response.schema.json)、[contract/schemas/convert-weights-summary.schema.json](../../contract/schemas/convert-weights-summary.schema.json)。
- 单测与集成验证：[server-swift/Tests/LumineSASHCoreTests/SASHEngineIntegrationTests.swift](../../server-swift/Tests/LumineSASHCoreTests/SASHEngineIntegrationTests.swift)、[server-swift/Tests/LumineSASHCoreTests/SecurityAndLifecycleTests.swift](../../server-swift/Tests/LumineSASHCoreTests/SecurityAndLifecycleTests.swift)、[contract/conformance/Tests/LumineConformanceTests/ConformanceTests.swift](../../contract/conformance/Tests/LumineConformanceTests/ConformanceTests.swift)。

## 验收标准（Acceptance Criteria）
- [x] `packaging/upstream-weights.json` 固定 `LumineResearch/Lumine2`（`64536d01`）与 `LumineResearch/Lumine2-EN`（`6bad6ea5`）真实 SHA-256 及 `actionDfaSha256`，并通过 `index.schema.json` Draft 2020-12 与 Ed25519 `verify-bundle` 签名验证。
- [x] `LocalMLXConverter` 实现 header-only 预扫描、内存自动选档（`q8`/`q6`/`mixed_4_6`）、源分片 SHA-256 校验、安全清理（`--delete-source` / `--delete-source-shards`）与目标目录复核，并通过 Metal 真实模型集成单测（14/14）及 `--recommend-quant` / `--convert-weights` JSON Schema 校验。
- [x] 宿主机应用内下载与转换编排规范拆分并对接 `MakeDieOrz/MacOver` `MO-ADR-0009`。
