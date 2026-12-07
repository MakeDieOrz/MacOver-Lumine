# ML-ADR-0011：200 帧评测集版权治理、外部存储索引与数值对齐指标边界定义

## 状态与元信息
- **状态**：Accepted（已于 2026-12-07 冻结定稿；原提案见 [MakeDieOrz/MacOver-Lumine#11](https://github.com/MakeDieOrz/MacOver-Lumine/issues/11)）
- **归属仓库**：`MakeDieOrz/MacOver-Lumine`
- **里程碑**：M1: Remote Loop & Safe Execution（并作为 M3 数值门禁的精确验收口径）
- **关联 ADR**：补充澄清 [ML-ADR-0001](0001-repo-boundary-and-license.md)、`ML-ADR-0005`（[#5](https://github.com/MakeDieOrz/MacOver-Lumine/issues/5)）、[ML-ADR-0007](0007-eval-parity-and-cross-repo-workflow.md)

## 背景（Context）
在完成 M1 上游许可证审计（[docs/compliance/upstream-license-audit.md](../compliance/upstream-license-audit.md)）并实现纯 Swift 评测套件 `eval/`（`LumineEvalMetrics` + `lumine-eval` + [eval/dataset.schema.json](../../eval/dataset.schema.json)）后，发现 [ML-ADR-0007](0007-eval-parity-and-cross-repo-workflow.md) 在数据合规与指标边界上存在 3 项未决规格：
1. **200 帧商业游戏截图的版权与存储方式未拍板**：`ML-ADR-0007` 验收标准写“完成 200 帧录制集采集并入库（或外部安全存储索引）”。经 2026-12-07 审计确认，上游 `LumineResearch/Lumine2-data`（CC BY 4.0）与模型卡均明确声明：**商业游戏画面与美术素材归原游戏发行商所有**。若将原神/鸣潮/iOS 游戏实录帧直接提交至 Apache-2.0 公开仓库，将引发第三方游戏 IP 版权风险并污染 Git 历史体积。
2. **预处理对齐容差混用 `uint8` 与 `float` 语义**：`ML-ADR-0005` 规定预处理为 CPU `uint8` 抗锯齿 Catmull-Rom（`a=-0.5`），而 `ML-ADR-0007` 写“最大绝对误差 `max_abs == 0`（或 `≤ 1 LSB` float）”，未区分“缩放后 `uint8` 像素”与“归一化后 FP32/BF16 张量”两个阶段。
3. **量化与长稳指标边界情况未定式**：`AWQ mixed_4_6` 鼠标 `dx/dy` `MAE ≤ 8 px` 是按单轴还是合成向量计算、静止帧 `(0, 0)` 的方向余弦与双空按键切片的 Jaccard 如何定义、以及 1000 步长稳“零内存泄漏”在 macOS 统一内存分配器下的量化判据，均需在 M3 云端跑数前冻结，避免评审口径争议。

## 决策（Decision）
1. **禁止商业游戏截图入库，确立“Git 存 SHA-256 索引 + 外部/本地私密存帧”治理模型**。
2. **将预处理对齐拆分为两阶段严格门槛（`uint8` 像素精确零误差 + 归一化浮点 `≤ 1 LSB`）**。
3. **冻结 `LumineEvalMetrics` 全部边界数学定义，作为 M3 发布红线的唯一判据**。

## 详细规范（Specification）
1. **200 帧评测集版权治理与存储规范**：
   - **严禁**将任何商业游戏录屏截图、音频或受版权保护的 UI 资产提交至 `MakeDieOrz/MacOver-Lumine` Git 仓库或公开 GitHub Releases。
   - Git 仓库仅允许存放：① [eval/dataset.schema.json](../../eval/dataset.schema.json)；② 符合该 Schema 的**纯文本元数据索引**（含每帧逻辑 `imagePath`、`imageSha256`、`width`/`height`、`category`、`systemPromptSha256`）；③ 纯程序合成的 CC0 冒烟测试样本（不得含第三方游戏画面）。
   - 真实 200 帧（100 帧 PC 基准 + 100 帧 MacOver iOS 实机录制，覆盖 `exploration`、`camera_combat`、`ui_click`、`loading_black`、`force_thinking` 五类）存放在受控外部私密存储或开发者本地录制目录，评测时通过 `--dataset-root <dir>` 注入并按 `imageSha256` 逐帧核验。
   - **[`.gitignore`](../../.gitignore) 作用域规则**：保留全局 `*.jsonl` 忽略以防误提交大体积日志/评测记录；仅对经过清洁室审查的 CC0 fixtures 使用精确放行规则（如 `!contract/fixtures/**/*.jsonl`），严禁全局取消 `*.jsonl` 忽略。
2. **预处理两阶段对齐门槛（调和 `ML-ADR-0005` 与 [ML-ADR-0007](0007-eval-parity-and-cross-repo-workflow.md)）**：
   - **阶段 A（缩放后 RGB `uint8` 像素，`mode = "uint8"`）**：Swift CPU 抗锯齿 Catmull-Rom（`a=-0.5`）输出与离线 Python `Qwen2VLImageProcessorFast` 黄金参考逐像素对比，必须满足 **`max_abs == 0`**（精确比特一致）。
   - **阶段 B（归一化 `(x / 255.0 - mean) / std` 后输入 ViT 的 FP32 张量，`mode = "float"`）**：与离线黄金参考逐元素对比，最大绝对误差必须 **`≤ 1 ULP (1 LSB)`**（相对参考值 `nextafter` 步长）且零 `NaN`/`Inf`。
   - **端到端分布验证**：首 token 分布满足 **`KL(P_ref || Q_cand) < 0.005`**。
3. **量化与长稳指标边界数学定义（与 [eval/Sources/LumineEvalMetrics/Metrics.swift](../../eval/Sources/LumineEvalMetrics/Metrics.swift) 对齐）**：
   - **KL 散度方向**：统一采用 **`KL(P_ref || Q_cand)`**（以 PyTorch/BF16 黄金参考为 `P_ref`，待测 Swift/量化输出为 `Q_cand`），使用数值稳定 `log-softmax` 计算，任何 `NaN`/`Inf` 直接判失败。
   - **鼠标 `dx/dy` `MAE ≤ 8.0 px`**：要求 **`maeDx <= 8.0`**、**`maeDy <= 8.0`** 且联合平均 **`maeXY = (maeDx + maeDy) / 2 <= 8.0`** 三项同时达标。
   - **鼠标方向余弦 `≥ 0.96`**：对每帧 `(dx, dy)` 向量计算余弦相似度；当参考与待测均为静止 `(0, 0)` 时约定余弦为 **`1.0`**；仅一侧为 `(0, 0)` 另一侧非零时约定为 **`0.0`**；对所有帧取算术平均。
   - **6 切片按键 Jaccard `≥ 0.90`**：每轮按 6 组 `33.3 ms` 按键集合逐切片计算 `|A ∩ B| / |A ∪ B|`；当双侧切片均为空集 `∅` 时约定 Jaccard 为 **`1.0`**；全轮取切片算术平均。
   - **1000 步长稳内存判据（`SoakMemoryResult`）**：至少运行 `1000` 步推理，跳过前段预热窗口后比较稳态基线 RSS 与尾部窗口 RSS，除禁止单调泄漏趋势外，净增长须低于显式上限（默认 `≤ 64 MiB`，且全程零 `NaN`/`Inf`、零 Swap 飙升）。
   - **15 分钟热稳态吞吐衰减**：`(baselineThroughput - sustainedThroughput) / baselineThroughput <= 0.20`（连续共跑 3D 游戏 ≥ 15 分钟）。

## 后果与权衡（Consequences）
- **正面**：彻底规避商业游戏截图的版权合规隐患；消除 `ML-ADR-0005` 与 `ML-ADR-0007` 在预处理容差上的表述冲突；为 M3 云 Mac 评测门禁提供无歧义、可机器自动判定的红线口径。
- **代价**：运行完整 200 帧评测的贡献者需自行获取或通过 `MacOver` 录制受控评测集，并通过 SHA-256 索引核验一致性。

## 实现与验证索引（Implementation & Verification）
- 合规审计与忽略规则：[docs/compliance/upstream-license-audit.md](../compliance/upstream-license-audit.md)、[`.gitignore`](../../.gitignore)。
- 纯 Swift 评测套件：[eval/dataset.schema.json](../../eval/dataset.schema.json)、[eval/Sources/LumineEvalMetrics/Metrics.swift](../../eval/Sources/LumineEvalMetrics/Metrics.swift)、[eval/Sources/lumine-eval/main.swift](../../eval/Sources/lumine-eval/main.swift)、[eval/Tests/LumineEvalMetricsTests/LumineEvalMetricsTests.swift](../../eval/Tests/LumineEvalMetricsTests/LumineEvalMetricsTests.swift)。

## 验收标准（Acceptance Criteria）
- [x] `eval/dataset.schema.json`、`eval/Sources/LumineEvalMetrics/Metrics.swift` 与 `eval/Tests/LumineEvalMetricsTests/` 已按两阶段预处理与全部边界数学定义实现并离线通过 `swift test --package-path eval`（7/7 通过）。
- [ ] （M1 末期延后）M1 末期产出首份真实 200 帧（100 PC + 100 MacOver iOS）外部加密存储数据集对应的纯 SHA-256 索引清单，并通过 `lumine-eval validate-dataset` 校验（确认零游戏图片文件进入 Git）。
- [ ] （M3 延后）M3 云 Mac 首次运行 `tools/offline-convert/` 生成的离线 PyTorch 黄金参考与纯 Swift 评测报告，完整校验全部红线并留档结果。
