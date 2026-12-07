# ML-ADR-0002：Wire 契约 v1：上游 Lumine 2 协议兼容与 SASH 不变量

## 状态与元信息
- **状态**：Accepted（已于 2026-12-07 冻结定稿；原提案见 [MakeDieOrz/MacOver-Lumine#2](https://github.com/MakeDieOrz/MacOver-Lumine/issues/2)）
- **归属仓库**：`MakeDieOrz/MacOver-Lumine`
- **里程碑**：M1: Remote Loop & Safe Execution
- **关联 ADR**：[ML-ADR-0001](0001-repo-boundary-and-license.md)、[ML-ADR-0003](0003-process-lifecycle-and-ipc.md)、`ML-ADR-0005`（[#5](https://github.com/MakeDieOrz/MacOver-Lumine/issues/5)）、`MO-ADR-0001`（[MacOver#134](https://github.com/MakeDieOrz/MacOver/issues/134)）、`MO-ADR-0006`（[MacOver#139](https://github.com/MakeDieOrz/MacOver/issues/139)）
- **后续补充提案**：[ML-ADR-0009 (#9)](https://github.com/MakeDieOrz/MacOver-Lumine/issues/9)（`action_only`/`decoder_policy`、`/reset` 冲突语义与错误体规范）、[ML-ADR-0010 (#10)](https://github.com/MakeDieOrz/MacOver-Lumine/issues/10)（`contract/schemas/` 规范路径与 Prompt SHA-256 冻结契约）

## 背景（Context）
项目跳过独立 M0 阶段、直接从 M1 起步，要求 `MacOver` 从 Day 1 起就能同时连接「远端原版 Lumine 2 服务端」与「后续本地 MLX 服务端 / Mock 回放服务端」。同时，源码审计 `LumineResearch/Lumine2`（`server/sash/server.py`、`client/lumine2_client/model/client.py`）发现多个若违反就会导致模型直接崩溃或能力雪崩的隐性不变量。

## 决策（Decision）
采用 **Endpoint-First** 原则：Wire 契约 v1 在 HTTP 层面完全兼容上游 `LumineResearch/Lumine2` API，并将 SASH 协议不变量正式固化为 [contract/openapi.yaml](../../contract/openapi.yaml)、`contract/schemas/`（含 [manifest.schema.json](../../contract/schemas/manifest.schema.json) 等全部 JSON Schema）与 [contract/fixtures/](../../contract/fixtures/manifest.json)。

## 详细规范（Specification）
1. **核心端点（兼容上游）**：
   - `GET /health`：必须返回 `reasoning` (bool)、`force_thinking_steps` (int)、`action_window_frames` (int)、`max_len` (int)、`reasoning_history_rounds` (int，`reasoning=true` 时必选)，以及可选扩展元数据 `modelId`、`revision`、`quant`、`protocolVersion`、`capabilities`。
   - `POST /reset`：清空服务端会话 KV/GDN 缓存与推理历史。
   - `POST /v1/chat/completions`：单并发槽位（并发请求返回 HTTP `409 Conflict`）；支持 `action_only` 与 `include_reasoning_context`。Reasoning 模式下响应体**必须包含 `reasoning_context.history`**（图片以 `image_ref` 占位）。
2. **SASH 强制不变量**：
   - **两消息格式**：每轮请求仅发送 `[system_message, user_image_only]`；User 消息仅包含单帧图片、**零文本**；任务指令 `<instruction>` 嵌入在 `system` 末尾。
   - **`system prompt` 会话内字节级不可变**：任何字节变化都会触发 `sash/server.py` 的 `system_prompt_changed` 并全量清空 KV/GDN。**严禁**将动态控制模式（如当前是否锁视角）或 OCR 文本写入 `system` 或 `user` 文本。
   - **禁止注入 Qwen3.5 原生 `<think>\n`**：必须使用 `add_generation_prompt=False` 并手动拼接 `"<|im_start|>assistant\n"`；实测若混入 `<think>\n`，`<|action_start|>` 概率会从 `0.9998` 跌至第 `2159+` 名。
   - **特殊 Token 与停止符**：`STOP_IDS = [248078 (<|action_end|>), 248046 (<|im_end|>)]`（不可直接沿用 `config.json` 的 `eos_token_id=248044`）；服务端需维护 `pending_close`/`pending_tail` 账本对齐。
   - **时序契约**：`OBS_FPS = 5`（200ms 帧节拍），`ACTION_FPS = 30`（每轮输出 `dx dy wheel` 与 6 组 `33.3ms` 按键切片；本地降频时**严禁拉伸切片时长**）。
   - **Loading 防失忆参数**：原版服务端默认 `--idle-reset-secs 10`；客户端冻结 Loading 帧可能超过 10–25 秒，因此对接原版或本地服务端均要求 `--idle-reset-secs 3600`（由客户端显式 `/reset` 接管生命周期）。
3. **版本协商**：`protocolVersion` 遵循 SemVer，主版本必须一致、次版本向后兼容（两段式 `"1.0"` 与三段式 `"1.0.0"` 规范化规则由 [ML-ADR-0009 (#9)](https://github.com/MakeDieOrz/MacOver-Lumine/issues/9) 进一步细化）。
4. **Mock 回放服（`mock/`）**：基于 `contract/fixtures/` 提供零算力确定性回放服务端（原生 arm64 SwiftPM 可执行文件 `macover-lumine-mock-server`），供 8GB M2 开发机与宿主 CI 使用。

## 后果与权衡（Consequences）
- **正面**：`MacOver` 无需等待本地 9B 引擎即可在 M1 接入远端原版服务端验证真实游戏闭环；所有服务端实现共用同一套 conformance 测试套件。
- **代价**：`system prompt` 不可变约束意味着控制模式只能通过屏幕画面（虚拟光标合成）传达给模型，不能靠文本提示词切换。

## 实现与验证索引（Implementation & Verification）
- OpenAPI 3.1 规范：[contract/openapi.yaml](../../contract/openapi.yaml)。
- JSON Schemas（Draft 2020-12）：
  - [contract/schemas/health-response.schema.json](../../contract/schemas/health-response.schema.json)
  - [contract/schemas/chat-completions-request.schema.json](../../contract/schemas/chat-completions-request.schema.json)
  - [contract/schemas/chat-completions-response.schema.json](../../contract/schemas/chat-completions-response.schema.json)
- CC0 确定性回放 Fixtures：[contract/fixtures/manifest.json](../../contract/fixtures/manifest.json)（14 份 CC0 文件，覆盖 Instant/Reasoning 轮次、`image_ref`、6 切片 30Hz 动作、`STOP_IDS`、`409` 忙槽位与非法 SASH 负例）。
- 纯 Swift 契约一致性套件：[contract/conformance/Package.swift](../../contract/conformance/Package.swift)（`lumine-conformance`、`LumineConformanceCore`）。
- 纯 Swift Mock 回放服务端与 Prompt 规范：[mock/Package.swift](../../mock/Package.swift)（`macover-lumine-mock-server`）、[prompts/schema/game-prompt.schema.json](../../prompts/schema/game-prompt.schema.json)、[prompts/templates/generic-action-rpg.json](../../prompts/templates/generic-action-rpg.json)。

## 验收标准（Acceptance Criteria）
- [x] 输出 [contract/openapi.yaml](../../contract/openapi.yaml)、`contract/schemas/` 与首批 14 份 CC0 回放 fixtures（`lumine-conformance --validate-schemas-only` 9/9 通过）。
- [x] `mock/` 服务器通过 `contract/conformance/` 全量契约测试（含 `/health`、`/reset`、`reasoning_context` + `image_ref`、`action_only`、`409` 并发槽位、`system_prompt_changed`、非法 SASH `400` 与 `STOP_IDS`，`lumine-conformance --server-bin` 29/29 通过；`mock/` 单元/集成测试 19/19 通过）。
- [ ] （M1 远端联调补充验证）待远端 GPU 原版 `LumineResearch/Lumine2` 服务端部署后，使用 `lumine-conformance --base-url <url>` 完成线上实机互操作复核。
