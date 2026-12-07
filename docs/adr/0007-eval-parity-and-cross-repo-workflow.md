# ML-ADR-0007：200 帧离线数值对齐评测体系与跨仓 CI/发布流程

## 状态与元信息
- **状态**：Accepted（已于 2026-12-07 冻结定稿；原提案见 [MakeDieOrz/MacOver-Lumine#7](https://github.com/MakeDieOrz/MacOver-Lumine/issues/7)）
- **归属仓库**：`MakeDieOrz/MacOver-Lumine`
- **里程碑**：M1: Remote Loop & Safe Execution
- **关联 ADR**：[ML-ADR-0001](0001-repo-boundary-and-license.md)、[ML-ADR-0004](0004-adhoc-packaging-and-ed25519-trust.md)、`ML-ADR-0005`（[#5](https://github.com/MakeDieOrz/MacOver-Lumine/issues/5)）
- **后续修订 / 补充**：[ML-ADR-0008](0008-swift-first-toolchain-and-m3-benchmark-gate.md)（确立 M1/M2 与 CI 100% 纯 Swift 主线，将 Python 黄金参考/量化转换脚本隔离至云端 `tools/offline-convert/`）、[ML-ADR-0011](0011-eval-dataset-governance-and-metric-semantics.md)（200 帧商业游戏画面版权治理、外部 SHA-256 索引与指标边界数学定义）

## 背景（Context）
开发主环境为 **Apple M2 8GB**（无法本机运行 9B 模型），而 GitHub macOS arm64 免费 Runner 同样内存有限（~7GB）；同时必须确保 Swift SASH 实现、预处理与量化不发生隐性精度坍塌，且双仓演进不会互相卡死。

## 决策（Decision）
建立「200 帧确定性离线评测套件 + 微型随机权重 CI + 8GB 本机 Mock/远程联调工作流 + 人工审批 Ed25519 发布流水线」的完整工程体系。

## 详细规范（Specification）
1. **200 帧离线数值对齐套件（`eval/`）**：
   - **数据集构成**：100 帧 PC 基准序列 + 100 帧 MacOver iOS 实机录制序列（涵盖跑图 `exploration`、转视角战斗 `camera_combat`、UI 点击 `ui_click`、Loading 黑屏 `loading_black`、强制思考轮 `force_thinking`）。商业游戏实录帧不直接提交至 Git，采用外部存储 + SHA-256 清单索引（详见 [ML-ADR-0011](0011-eval-dataset-governance-and-metric-semantics.md)）。
   - **预处理对齐**：Swift CPU 抗锯齿 Bicubic 输出 vs 离线生成的 Python `AutoProcessor` 黄金参考：最大绝对误差 `max_abs == 0`（`uint8` 像素阶段）及 `≤ 1 LSB` float（归一化张量阶段），首 token **KL < 0.005**。
   - **Swift BF16 vs PyTorch BF16**（黄金参考离线生成）：首动作 Top-1 一致率 **≥ 99.0%**，平均 **KL < 0.02**；跑完 150 步（含 3 次锯齿压缩 + 30 次滑动驱逐与 FP32 `spinBack`）后零 `NaN/Inf` 且与全量重算 **KL < 0.03**。
   - **量化对齐（`AWQ mixed_4_6` vs BF16）**：动作语法合法率 **100%**，6 切片按键 Jaccard **≥ 0.90**，鼠标 `dx/dy` **MAE ≤ 8 px** 且方向余弦 **≥ 0.96**。
   - **长稳与热降频**：1000 步压测零内存泄漏；Max 芯片 MBP 连续共跑游戏 15 分钟吞吐衰减 **≤ 20%**。
2. **双仓开发与 CI 分层**：
   - 两仓均采用 `main` trunk + 短寿命特性分支 + Conventional Commits + 独立 SemVer。
   - 契约变更流程：先在 `MacOver-Lumine` 合并并打 **`contract-vX`** tag → `MacOver` 固定该版本并将 CC0 fixtures vendor 进 `Tests/`（更新 `MacOver/ci/fast_check.sh` 中的纯离线 `URLProtocol` mock 契约回放单测）。
   - **本仓 CI（GitHub `macos-latest` arm64 Runner，纯 SwiftPM + POSIX Shell，零 Python）**：运行清洁室检查、`contract/conformance/`、`mock/`、`packaging/ed25519-tool/`、`eval/` 全部 SwiftPM 编译与单测、`codesign -s - --options runtime` 冒烟、实时 `lumine-conformance`、`packaging/test-packaging.sh`、CC0 fixture 导出校验；M3 增加同架构**微型随机权重模型**的 SASH 锯齿压缩/驱逐逻辑单元测试。
   - **真 9B 模型评测**：在云端/自托管 ≥36GB Mac 上按需手动或夜间触发。
3. **8GB M2 本机日常开发工作流**：
   - `MacOver` 宿主 UI、状态机、执行安全层与 SHM 链路全部使用 `mock/` 回放服开发调试；
   - 真实游戏闭环联调直连远程租用 GPU 上运行的原版 Lumine 2 服务端；
   - MLX SASH 逻辑先用微型权重本地开发，9B 真实对齐上云 Mac 跑 `eval/`（离线 PyTorch 黄金参考与量化转换由云端 `tools/offline-convert/` 产出，见 [ML-ADR-0008](0008-swift-first-toolchain-and-m3-benchmark-gate.md)）。
4. **发布流水线**：
   `git tag vX.Y.Z` → CI 编译静态 arm64 二进制（内嵌 `mlx.metallib` SHA-256）→ `codesign -s - --options runtime` → 打包版本目录归档 → 生成 `manifest.json` & `index.json` → **受保护 GH Environment 人工审批触发离线 Ed25519 签名** → 发布 GitHub Release。

## 后果与权衡（Consequences）
- **正面**：8GB M2 开发机即可高质量推进 90% 的工程开发与 CI 守护；真模型精度与热稳态有客观红线把关。
- **代价**：M3 期间需要短期按需租用云 Mac 运行 `eval/` 基准门禁与全量回归。

## 实现与验证索引（Implementation & Verification）
- 纯 Swift 离线数值对齐评测套件：[eval/Package.swift](../../eval/Package.swift)、[eval/README.md](../../eval/README.md)、[eval/dataset.schema.json](../../eval/dataset.schema.json)、[eval/Sources/LumineEvalMetrics/Metrics.swift](../../eval/Sources/LumineEvalMetrics/Metrics.swift)、[eval/Sources/lumine-eval/main.swift](../../eval/Sources/lumine-eval/main.swift)、[eval/Tests/LumineEvalMetricsTests/LumineEvalMetricsTests.swift](../../eval/Tests/LumineEvalMetricsTests/LumineEvalMetricsTests.swift)。
- 清洁室守卫与流水线：[scripts/check-clean-room.sh](../../scripts/check-clean-room.sh)、[`.github/workflows/ci.yml`](../../.github/workflows/ci.yml)、[`.github/workflows/release.yml`](../../.github/workflows/release.yml)。
- 跨仓 CC0 Vendoring：[contract/VENDORING.md](../../contract/VENDORING.md)、[contract/export_fixtures.sh](../../contract/export_fixtures.sh)。

## 验收标准（Acceptance Criteria）
- [ ] （框架已就绪，真实录制延后至 M1 末期）`eval/dataset.schema.json` 与纯 Swift `LumineEvalMetrics` / `lumine-eval` 已完成并通过全部红线单测（7/7）；真实 200 帧（100 PC + 100 MacOver iOS）外部安全存储录制集采集与 SHA-256 索引生成待 M1 末期实机闭环跑通后完成。
- [ ] （M1/M2 CI 已落地，微型模型 SASH 单测延后至 M3）已搭建纯 Swift GitHub Actions 流水线（[`.github/workflows/ci.yml`](../../.github/workflows/ci.yml)），覆盖清洁室检查、Schema/Fixture 校验、Mock 构建与单测、`codesign -s - --options runtime` 冒烟、实时 conformance、打包防篡改测试、CC0 导出与 `eval/` 单测；同架构微型随机权重 SASH 压缩/驱逐单测待 M3 `server-swift/`（`LumineSASHCore`）建立后合入。
- [ ] （M3 延后）M3 发布前在 ≥36GB 云 Mac 上完整跑通 200 帧全部硬门槛与 15 分钟热稳态压测。
