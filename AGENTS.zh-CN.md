# AGENTS.zh-CN.md — MacOver-Lumine 工程指南（中文对照版）

> 本文为 [AGENTS.md](AGENTS.md) 的完整中文对照版，适用于 `MakeDieOrz/MacOver-Lumine` 的**每一位人类贡献者与编码 Agent**。在修改任何内容前，请先完整阅读。

> [!IMPORTANT]
> **规范真源优先级：** 已冻结的 `docs/adr/NNNN-<slug>.md` 文件（`0001–0004`、`0006–0011`）→ 处于 `adr:proposed` 阶段的 ADR Issue（[#5](https://github.com/MakeDieOrz/MacOver-Lumine/issues/5)）→ `AGENTS.md` / 本对照版。`AGENTS.md` 属于摘要；若其与 ADR 冲突，以 ADR 为准，且必须在同一 PR 中同步修正 `AGENTS.md`（及本中文对照版）。严禁在未修改 ADR 的前提下直接在代码里“修正”某条 ADR 不变量。

---

## 1. 使命、清洁室与许可证规则（ML-ADR-0001）

**使命：** 为 [MakeDieOrz/MacOver](https://github.com/MakeDieOrz/MacOver) 交付独立进程（Out-of-Process）的 **Lumine 2** 运行时：包含 Wire 契约 v1、零算力确定性 Mock 服务端，以及（M3）纯 Swift 的 Apple Silicon MLX 推理服务端（`macover-lumine-server`）。里程碑路线：**M1** 远程闭环 + 契约 + Mock → **M2** 将打包自签的 Mock 跑通宿主安装校验链 → **M3** 本地 Swift MLX 服务端（受基准门禁把关）→ **M4** 可选增强。详见 [README.md](README.md)。

硬性规则——违反即阻塞发布：

| # | 规则 |
|---|------|
| L1 | **仅限 Apache-2.0。** 你新增的每一个文件都必须与 Apache-2.0 兼容。引入第三方素材时须同步更新 [NOTICE](NOTICE) 署名（`LumineResearch/Lumine2` Apache-2.0；`ml-explore/mlx-swift(-lm)` MIT）。 |
| L2 | **严格的进程边界。** 本仓库代码只允许作为独立子进程运行。**严禁**产出 `.dylib`、`dlopen` 目标，或意图直接加载进 `MacOver.app` 进程的 SwiftPM 源码依赖。 |
| L3 | **零 GPL/AGPL 拷贝。** 严禁从 `MakeDieOrz/MacOver`（GPL-3.0）或 `PlayTools`（AGPL-3.0）——包括本地检出目录如 `../maCover`——阅读照抄、粘贴、移植或改写任何源码。Agent 根本不得打开那些源文件。跨仓集成**仅**通过 `contract/`（OpenAPI + JSON Schema + CC0 fixtures）定义，宿主侧自行编写消费类型。 |
| L4 | **不存权重、不存密钥。** 严禁将任何模型权重（`*.safetensors`、`*.gguf`、`*.npz`、`*.mlpackage` 等）放入 Git **或** GitHub Releases；历史记录中不得出现任何签名私钥、Token 或 `.pem`/`.key` 文件。权重由宿主按固定 revision 从 HuggingFace 拉取（ML-ADR-0006）。 |
| L5 | **契约同步用 Vendor，不用 Submodule。** `contract/` 的变更先在本仓合并并打 `contract-vX` tag；`MacOver` 将 CC0 fixtures vendor 进自己的 `Tests/`。双向**均禁用 git submodule**。 |
| L6 | **上游许可证审计是 M1 阻塞项。** 必须在再分发任何衍生资产前，审计 Lumine2 源码、`Lumine2`/`Lumine2-EN` HF 权重及 `client/prompts/games/` 模板的再分发/量化/商用条款，并记入 `docs/compliance/` 与 [NOTICE](NOTICE)。 |

---

## 2. 仓库目录布局与权责

多数目录为**规划结构**，仅在对应 ADR 启动实施时创建。

| 路径 | 归属内容 | 对应 ADR | 说明 |
|------|----------|----------|------|
| `docs/adr/` | 已定稿冻结的 ADR `NNNN-<slug>.md` | 全部 | 流程：[docs/adr/README.md](docs/adr/README.md) |
| `docs/compliance/` | 上游许可证审计、第三方清单 | 0001 | 为 [NOTICE](NOTICE) 提供依据 |
| `contract/` | **单一真源：** `openapi.yaml`、`contract/schemas/` 下的 JSON Schemas（`health`、`chat-completions`、握手、stderr、退出码、`manifest`/`index`、`signature-envelope`、`public-keys`、权重分片）、CC0 `fixtures/`、`conformance/` SwiftPM 套件（`lumine-conformance`） | 0002, 0003, 0004, 0006, 0009, 0010 | Fixtures 为 CC0；其余为 Apache-2.0 |
| `mock/` | 基于 `contract/fixtures/` 的 SwiftPM 零算力确定性回放服务端（`macover-lumine-mock-server`） | 0002, 0003, 0004, 0009 | 须通过全量 conformance 套件；是 **M2 首个打包验证模块** |
| `server-swift/` | SwiftPM：`LumineSASHCore` + `macover-lumine-server`（基于 `ml-explore/mlx-swift-lm`） | 0005, 0008 | 唯一面向终端用户的本地推理制品；含 M3 极简 Swift 基准门禁 |
| `tools/offline-convert/` | 仅限云端的 Python：AWQ `mixed_4_6` 权重转换、`action_dfa.bin` 导出、一次性 PyTorch 黄金参考生成 | 0005, 0006, 0007, 0008 | **规划用于 M3 离线转换。** 绝不进入 CI 或 8 GB 日常开发循环，绝不打包；产物遵守 L4（`ML-ADR-0008` 已废止 `proto-python/`） |
| `eval/` | SwiftPM `LumineEvalMetrics` + `lumine-eval`：200 帧数值对齐红线（KL / MAE / Jaccard）、吞吐与热稳态门槛 | 0007, 0008, 0011 | 指标逻辑在 CI 中单测；真 9B 运行仅在 ≥36 GB Mac 执行（严禁商业游戏截图入库） |
| `prompts/` | 游戏语义 System Prompt 模板与 SHA-256 冻结 Schema | 0001, 0002, 0010 | 宿主侧 Prompt 策略归 MO-ADR-0006 |
| `packaging/` | `ed25519-tool/`（SwiftPM + CryptoKit）与 POSIX shell 脚本：静态编译、`codesign`、`cdhash` 提取、`manifest.json`/`index.json` 生成、Ed25519 签名/验签 | 0004, 0006, 0010 | 严禁包含私钥 |
| `scripts/` | 开发/CI 辅助脚本（`check-clean-room.sh`，含主线纯 Swift `.py` 守卫） | 0001, 0007, 0008 | POSIX shell、离线可运行、不用 Python |
| `.github/workflows/` | CI 与受保护 `release-signing` 发布流水线 | 0004, 0007, 0008, 0010 | 签名作业由受保护 Environment 门禁保护 |

---

## 3. 不可妥协的协议与运行时不变量

### 3.1 Wire v1 与 SASH（ML-ADR-0002、ML-ADR-0009）— 适用于 `mock/`、`server-swift/`、`contract/`

**端点**（与上游 `LumineResearch/Lumine2` HTTP 兼容 — Endpoint-First）：

- `GET /health` → 必填 `reasoning` (bool)、`force_thinking_steps` (int)、`action_window_frames` (int)、`max_len` (int)、`reasoning_history_rounds` (int，当 `reasoning=true` 时必填)；可选 `modelId`、`revision`、`quant`、`protocolVersion`、`capabilities`。本地子进程对 `/health`、`/reset`、`/v1/chat/completions` 全部强制 Bearer 鉴权（`401`）（`ML-ADR-0009`）。
- `POST /reset` → 清空会话 KV/GDN 缓存与推理历史（`busy` 时返回 `409 Conflict`；宿主先取消并等待槽位释放再调用 `/reset` — `ML-ADR-0009`）。
- `POST /v1/chat/completions` → **单并发槽位；并发请求返回 HTTP `409 Conflict`**。支持 `action_only`（返回 `decoder_policy`；Reasoning 模式下非空历史未 `/reset` 时返回 `409 ActionOnlyViolation` — `ML-ADR-0009`）与 `include_reasoning_context`。在 Reasoning 模式下响应**必须**包含 `reasoning_context.history`，其中图像以 `image_ref` 占位。错误响应体采用 `{"detail": "..."}`（兼容 OpenAI `{"error": ...}`）。
- `protocolVersion` 遵循 SemVer（两段式 `MAJOR.MINOR` 规范化为 `MAJOR.MINOR.0`）：主版本必须一致，次版本向后兼容（`ML-ADR-0009`）。

**SASH 不变量**（破坏任意一条都会导致模型质量崩塌或缓存被清空）：

1. **每轮严格两条消息：`[system, user_image_only]`。** `user` 消息只含单帧图片且**零文本**；任务 `<instruction>` 放在 `system` 消息末尾。
2. **整个会话内 System Prompt 字节级不可变。** 任何 1 字节变化都会触发 `system_prompt_changed` 并全量清空 KV/GDN。**严禁**将动态控制模式（如视角锁定状态）或 OCR 文本注入 `system` 或 `user` 文本。控制状态只通过像素画面传达给模型（宿主侧虚拟光标合成）。
3. **生成前缀（Generation prompt）：** 必须 `add_generation_prompt=False` 并手动拼接 `"<|im_start|>assistant\n"`。**严禁**输出 Qwen3.5 原生的 `"<think>\n"`（否则 `<|action_start|>` 概率会从 p≈0.9998 跌至第 2159+ 名）。
4. **`STOP_IDS = [248078, 248046]`**（`<|action_end|>`、`<|im_end|>`）。**不要**使用 `config.json` 的 `eos_token_id=248044`，且须维护 `pending_close` / `pending_tail` 账本。
5. **时序契约：** `OBS_FPS = 5`（200 ms 帧节拍），`ACTION_FPS = 30` — 每轮输出 `dx dy wheel` 与 6 组 33.3 ms 按键切片。本地跑得更慢时，**严禁拉长单个切片时长**。
6. **空闲重置：** 服务端运行须带 `--idle-reset-secs 3600`（上游默认 10 s 会在冻结 Loading 帧期间遗忘上下文）；会话生命周期由客户端通过显式 `/reset` 管理。

### 3.2 子进程 IPC 与生命周期（ML-ADR-0003、ML-ADR-0009）— 同等适用于 `mock/` 与 `server-swift/`

- **密钥：** Bearer Token **仅通过 stdin 第 1 行传入**（≤ 4096 字节、非空白）；缺失、为空或首行前触发 EOF 时，不输出 stdout、不记录 Token，以退出码 **`2`** 退出（`ML-ADR-0009`）。宿主保持 stdin 打开。**严禁**通过命令行参数或环境变量接收 Token，也严禁将其写入日志。
- **防孤儿进程：** **stdin EOF ⇒ 立即优雅退出（退出码 0）** — 主机制。辅以针对宿主 PID 的 `kqueue` `EVFILT_PROC` / `NOTE_EXIT` 作为第二重保障（处理 `ESRCH` / `getppid() == 1` 启动竞态时优雅退出 `0` — `ML-ADR-0009`）。不要依赖 `--parent-pid` 轮询。
- **传输通道：** 首选宿主私有 `0700` 目录下的 **Unix Domain Socket**（`sun_path ≤ 103` UTF-8 字节，超限以退出码 `2` 拒绝启动 — `ML-ADR-0009`）；回退方案为 TCP `127.0.0.1:0`（宿主通过 PlayTools 隐藏端口 — MO-ADR-0002）。严禁绑定非回环地址（退出码 `2`）。
- **就绪握手：** 开始监听后，向 stdout 打印**严格单行** JSON，stdout 不得输出其他任何内容：
  `{"ready":true,"port":<int|null>,"unixSocket":"<path|null>","protocolVersion":"1.0","pid":<int>}`
- **日志：** 向 **stderr** 输出 JSON Lines，包含 `ts`、`level`、`event`、`turn`、`latencyMs`；模型加载进度通过 stderr 事件或 `/health` 上报。
- **状态：** `installing → verifying → starting → loadingModel(progress) → warming → ready ⇄ busy → degraded/crashed`。启动阶段须执行统一内存与热状态预检，不满足时以对应退出码拒绝启动。重启策略（指数退避、5 分钟内 ≤3 次后熔断）由宿主负责。
- **退出码**（固化在 `contract/` 中，严禁挪作他用）：

| 退出码 | 含义 |
|--------|------|
| `0` | 正常退出，包括 stdin EOF |
| `2` | 参数错误 / 契约版本不匹配 |
| `3` | 模型目录或权重分片哈希校验失败 |
| `4` | `mlx.metallib` SHA-256 自校验失败 |
| `5` | 内存预检失败 / OOM |
| `6` | 不可恢复的 Metal / 推理引擎错误 |

### 3.3 自签（Ad-hoc）+ Ed25519 信任模型（ML-ADR-0004、ML-ADR-0006、ML-ADR-0010）— 适用于 `packaging/`、发布 CI

- **无 Developer ID、无公证、无 `.app` 包装。** 直接发布只增不改的版本化目录 `versions/<ver>/`；严禁原地修改已发布版本。
- `macover-lumine-server` 是**单一静态链接 arm64 可执行文件**（静态链接 `mlx-swift`，**不携带自定义 `.dylib`**），使用 **`codesign -s - --options runtime`** 签名。CI 必须在 Hardened Runtime 下冒烟测试 Metal JIT。
- **`mlx.metallib` 防 TOCTOU 保护：** 存放于 `versions/<ver>/bin/mlx.metallib`（`0644`），其 SHA-256 作为编译期常量打入二进制内部（受 `cdhash` 覆盖）；服务端加载该文件**前自行校验**，不匹配则以退出码 **`4`** 退出（M2 Mock 中 `metallibSha256` 可为 `null` — `ML-ADR-0010`）。
- **Ed25519 签名的 `manifest.json` / `index.json`**（`.sig` 为针对原始字节的 JSON 信封 `{algorithm:"ed25519",keyId,signature}` — `ML-ADR-0010`）。全部 Schema 统一位于 `contract/schemas/`。`manifest.json` 包含 `id`、`version`、`protocolVersion`、`minHostVersion`、`arch`、`keyId`、`metallibSha256`、`executables[{path,cdhash}]`、`files[{path,sha256,size,mode}]`。`index.json` 包含 `versions`（`channel` 限定 `["stable","beta","mock"]`）、`revoked`（按 `versions` / `cdhashes` / `keyIds`）、`notAfter`、`publicKeys` 及主真源 `weights[]`（`ML-ADR-0010`）。宿主固定 **`[current, next]`** 双公钥；轮换时先发布由 `current` 签名、宣告 `next` 的索引，过渡期后再切换。
- 签名私钥**仅存放在**需要人工审批的受保护 GitHub Environment 中。
- 威胁模型覆盖网络/供应链篡改、沙箱内游戏进程窥探/篡改与文件损坏 — **不包含**同用户本地恶意软件。未经新 ADR 不得为此引入额外复杂度。
- **零衍生权重托管——彻底解耦与本机转换（`ML-ADR-0006`）：** 严禁在 Git、Releases 或派生 HF 仓库中托管或再分发任何转换/量化权重。已签名的 `index.json.weights[]`（[packaging/upstream-weights.json](packaging/upstream-weights.json)）**仅索引上游官方 Apache-2.0 HuggingFace 仓库**（`LumineResearch/Lumine2` @ `64536d01`、`LumineResearch/Lumine2-EN` @ `6bad6ea5`）的分片 SHA-256 与 `ActionDFA` 表哈希（`manifest.json.weights[]` 为可选钉扎字段）。由宿主机在应用内下载并校验官方原仓分片（`MO-ADR-0009`），再调用 `macover-lumine-server --recommend-quant`（[recommend-quant-response.schema.json](contract/schemas/recommend-quant-response.schema.json)）与 `--convert-weights --quant auto --delete-source-shards`（`>=48 GiB -> q8`、`>=30 GiB -> q6`、`<30 GiB -> mixed_4_6`，汇总遵守 [convert-weights-summary.schema.json](contract/schemas/convert-weights-summary.schema.json)）离线纯 Swift 就地转换，不另行维护独立终端下载脚本。服务端推理仅从宿主注入的 `--model-dir <ModelRoot>/<modelSlug>-<shortRevision8>-<quant>/` 读取（哈希失败 ⇒ 退出码 `3`）。

### 3.4 Apple Silicon MLX 引擎护栏（ML-ADR-0005，由 ML-ADR-0008 修订）— 适用于 `server-swift/` 与 M3 基准门禁

- **基准门禁先行：** 在重写任何 Swift 引擎之前，首个 M3 Issue 须在租用的 ≥36 GB M3/M4 Max Mac 上用极简纯 Swift `mlx-swift-lm` 基准运行器跑 1–2 天基准测试（`ML-ADR-0008` 已取代 `proto-python/`）。**Go 标准**不变：与 30 fps 3D 游戏同机共跑，在 448p/540p 下：动作步 **P50 ≤ 450 ms、P95 ≤ 600 ms**，游戏 1% low **≥ 24 FPS**，峰值内存 **≤ 11.5 GB 且零 Swap**（24 GB 模拟）。若 448p > 700 ms，本地模式则限定为慢节奏游戏。
- **KV：** 8 层全注意力保持 **BF16**，放入自定义 **`SlideableMRoPEKVCache`**（区间切片 + 前 64 维 **FP32 `spinBack`**）。**禁止 KV 量化**（禁用 `QuantizedKVCache`）。
- **GDN：** 24 层 GDN 保持 `MambaCache` 子类（确保命中 `CompiledDecodeSegment` 快路径）；推理 Checkpoint 必须**物化** `convState`/`recState`（`take`/`contiguous` + `MLX.eval()`），严禁保留懒切片。
- **解码：** v1 **不使用**现成 `Qwen35MTP`。采用**分块预填充（`chunk = 256`）**、离线编译的 **`ActionDFA` 稀疏动作头**以及双阶段采样（`REASONING_TOP_P=0.95`、`ACTION_TOP_P=0.99`）。仅当接入 `draft_vocab.json`（K=4096）且净加速 >15% 时才通过 ADR 引入 MTP。
- **量化：** ViT 保持 BF16；24 GB 档位 = **AWQ `mixed_4_6`**（对 `lm_head` 动作行与关键 GDN 投影保 6/8-bit，基于真实游戏帧校准），`action_window_frames = 32–45`，`MLX.GPU.set(cacheLimit: 512MB)`；≥36 GB 可使用 6/8-bit。默认输入档位为 448p（`800×448`）与 540p（`960×544`）。
- **预处理：** CPU **uint8 抗锯齿 Catmull-Rom（`a=-0.5`）**双三次缩放，与 `Qwen2VLImageProcessorFast` 比特级对齐。禁止使用 CoreImage / `Qwen3VLProcessor` 缩放路径。
- **已否决项：** Core ML / ANE ViT 转换。未经新 ADR 不得重开。
- 物理内存低于 24 GB 时宿主 UI 拒绝本地模式（宿主 UI，ML-ADR-0006）；若服务端自身预检失败，仍须以退出码 `5` 快速失败。

---

## 4. 环境与 CI 约束（ML-ADR-0007）

- **本地开发机：Apple M2、8 GB 内存、Swift 6.4+。GitHub macOS arm64 Runner：约 7 GB 内存。** 两者都无法运行 9B 模型，因此所有 M1/M2 制品都必须能在这套环境下构建和测试。

> [!IMPORTANT]
> **Swift 优先主线（`ML-ADR-0008`）。** M1/M2 主线——`mock/`、`contract/conformance/`、`eval/`、`packaging/`（含 `ed25519-tool/`）、`scripts/` 与 `.github/workflows/`——**100% 使用 SwiftPM + POSIX shell**。日常开发与 CI 不使用 Python，`tools/offline-convert/` 之外**不得出现 `.py` 文件**（由 `scripts/check-clean-room.sh` 强制守卫）。Python 仅限云端离线 `tools/offline-convert/`。

- **零外部依赖、可离线运行：** 每个主线 SwiftPM 包均使用 swift-tools 6.0+、macOS 14+、仅 Apple SDK 模块（`Foundation`、`Darwin`、`CryptoKit`），**无任何远程包依赖**；shell 脚本只用 macOS 自带工具（`shasum`、`codesign`、`jq` 等）。任何环节都不得依赖网络。
- **可分发 Mock** 需要走完与真实服务端相同的 `codesign`/`cdhash` 链路（ML-ADR-0004 M2 验证），因此是原生 arm64 SwiftPM 可执行文件。
- **仓库 CI**（纯 Swift，不调用 `python3`）：清洁室检查；`mock/`、`contract/conformance/`、`eval/`、`packaging/ed25519-tool/` 的 SwiftPM 构建 + `swift test`；`codesign -s - --options runtime` 冒烟；用 `lumine-conformance` 测试构建出的 Mock；打包防篡改测试；fixtures 导出。M3 再加入基于同架构**微型随机权重模型**的 SASH 压缩/驱逐单元测试。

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
- **9B 基准 / 200 帧对齐评测：** 仅在云端/自托管 **≥36 GB** Mac 上手动或夜间触发。
- **数值对齐红线**（`eval/`，M3 发布前必须全部通过）：

| 检查项 | 门槛 |
|--------|------|
| Swift CPU 预处理 vs Python `AutoProcessor`（黄金参考离线生成） | `max_abs == 0`（或 ≤ 1 LSB float）；首 token KL < 0.005 |
| Swift BF16 vs PyTorch BF16（黄金参考离线生成） | 首动作 Top-1 ≥ 99.0%；平均 KL < 0.02；150 步（含 3 次压缩 + 30 次带 FP32 `spinBack` 驱逐）后零 NaN/Inf 且与全量重算 KL < 0.03 |
| AWQ `mixed_4_6` vs BF16 | 100% 动作语法合法；6 切片按键 Jaccard ≥ 0.90；鼠标 `dx/dy` MAE ≤ 8 px、方向余弦 ≥ 0.96 |
| 长稳 / 热降频 | 1000 步零泄漏；Max MBP 共跑游戏 15 分钟吞吐衰减 ≤ 20% |

- **发布流水线：** `git tag vX.Y.Z` → 静态 arm64 编译（内嵌 metallib SHA-256）→ `codesign -s - --options runtime` → 版本目录归档 → 生成 `manifest.json` + `index.json` → **受保护 GH Environment 人工审批** → 离线 Ed25519 签名 → GitHub Release。

> [!WARNING]
> **[.gitignore](.gitignore) 避坑提示：** `*.jsonl` 被全局忽略，因此 JSONL fixtures/评测索引会被静默丢弃——请通过单独的 `chore:` 提交添加作用域放行规则（如 `!contract/fixtures/**/*.jsonl`），或明确执行 `git add -f`。同时被忽略的还有：任何名为 **`models/`** 的目录（源码目录不要使用该名称）、`dist/`、`.staging/`、`*.metallib`、`*.key`、`*.pem`。严禁放行权重或密钥规则。

---

## 5. ADR 治理与 Git 工作流

**ADR-as-Issue 生命周期**（[docs/adr/README.md](docs/adr/README.md)）：
Issue 打上 `adr` + `adr:proposed`（评审）→ `adr:accepted` → 将最终正文冻结写入 `docs/adr/NNNN-<slug>.md`（各 Issue 状态行已给出 slug）→ 更新 Issue 指向该文件（此后以文件为权威）→ 被替代时标为 `adr:superseded` 并建立双向链接。

- **双仓单一真源：** `ML-ADR-*`（契约、服务端、打包、权重、评测、CI）归**本仓**；`MO-ADR-*`（宿主集成、ExternalRuntime 安装/沙盒、SCStream 观测、输入安全、PlayTools SHM、Prompt 策略、远程 TLS/隐私、Sparkle EdDSA）归 [MakeDieOrz/MacOver](https://github.com/MakeDieOrz/MacOver/issues?q=label%3Aadr)。严禁跨仓复制 ADR；跨仓工作用普通 Issue 跟踪并注明 `Implements MakeDieOrz/MacOver-Lumine#N`。
- 任何对第 3 节不变量、退出码表、握手协议或 `contract/` 语义的变更都**必须先更改 ADR**；契约变更同时按 SemVer 递增 `contract-vX` 与 `protocolVersion`。
- **Conventional Commits**（`feat:`、`fix:`、`docs:`、`chore:`、`test:`、`refactor:`、`ci:`、`build:`、`legal:`；带 scope 如 `docs(adr):`、`feat(mock):`）。各制品独立 SemVer。
- **主干开发：** `main` + 短寿命特性分支；小而聚焦的提交。
- **除非明确要求，Agent 严禁执行 `git push`、打 tag、发布 Release 或修改 GitHub Issues/标签。** 仅在任务要求时做本地提交。

### 完工前强制自检清单

宣布任何任务完成前，必须逐项核实并汇报实际执行结果：

1. **变更范围：** 仅修改了自己负责/被要求改动的文件（`git status`、`git diff --stat`）。
2. **清洁室合规：** 无 MacOver/PlayTools 代码；新增第三方素材兼容 Apache-2.0 并记录在 [NOTICE](NOTICE) / `docs/compliance/`。
3. **无密钥或权重暂存：** `git diff --cached --name-only` 无权重、密钥、Token 或大二进制；Token 绝不出现在 argv、环境变量或日志中。
4. **不变量完好：** 未经 ADR 变更未改动第 3 节规则；退出码与握手格式符合 `contract/`。
5. **在 8 GB 上离线构建测试通过：** 对应模块（`mock/`、`contract/conformance/`、`eval/`、`packaging/ed25519-tool/`）离线通过 `swift build` / `swift test --package-path`，`lumine-conformance` 针对 `mock/` 通过，shell 自测通过；主线中没有引入任何 `.py` 文件或 `python3` 调用。
6. **文件确实被跟踪：** 新 fixtures 未被 [.gitignore](.gitignore) 吞掉（`git status --ignored`）。
7. **文档一致：** 相对链接有效；README / AGENTS.md / ADR 互不矛盾。
8. **提交规范：** Conventional Commit 提交信息；未执行 push。

---

## 6. 待定项（M3 Proposed ADR）

所有 M1/M2/权重转换契约、IPC、打包、工具链与评测口径待定项均已在 `ML-ADR-0006`、`ML-ADR-0008`–`0011` 中解决并冻结。当前仅剩与真实 9.65B 实机（≥32/36/64 GB Mac）测试强绑定的 1 条 `adr:proposed` 决策：

- **#5（`ML-ADR-0005`）**：≥32/36/64 GB Mac 真实 9.65B 纯 Swift `mlx-swift-lm` Go/No-Go 基准门禁、`bf16`/`q8`/`q6`/`mixed_4_6` 200 帧数值对齐评估（`ML-ADR-0007`），以及 `SASHEngine` Reasoning 历史压缩回放 / `force_thinking_steps` 触发完善（冻结前按 `ML-ADR-0008` 与 `ML-ADR-0006` 更新正文）。
