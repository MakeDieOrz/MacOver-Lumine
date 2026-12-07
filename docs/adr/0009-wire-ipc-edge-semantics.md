# ML-ADR-0009：Wire v1 与子进程 IPC 边界语义补充（鉴权、/reset 取消、action_only 与 kqueue 竞态）

## 状态与元信息
- **状态**：Accepted（已于 2026-12-07 冻结定稿；原提案见 [MakeDieOrz/MacOver-Lumine#9](https://github.com/MakeDieOrz/MacOver-Lumine/issues/9)）
- **归属仓库**：`MakeDieOrz/MacOver-Lumine`
- **里程碑**：M1: Remote Loop & Safe Execution
- **关联 ADR**：补充澄清 [ML-ADR-0002](0002-wire-contract-v1-and-sash-invariants.md)、[ML-ADR-0003](0003-process-lifecycle-and-ipc.md)；关联 `MO-ADR-0001`（[MacOver#134](https://github.com/MakeDieOrz/MacOver/issues/134)）、`MO-ADR-0002`（[MacOver#135](https://github.com/MakeDieOrz/MacOver/issues/135)）

## 背景（Context）
在落地 `contract/`（OpenAPI 3.1 / JSON Schema / `lumine-conformance`）与 `mock/`（`macover-lumine-mock-server`）并逐行对照上游 `LumineResearch/Lumine2` `server/sash/server.py` 时，暴露出 6 项 `ML-ADR-0002` 与 `ML-ADR-0003` 尚未明确写死的边界语义。若不在跨仓契约阶段统一，宿主机 `MakeDieOrz/MacOver`、Mock 与未来 M3 `server-swift/` 之间将出现实现分歧：
1. **stdin 第 1 行 Token 缺失/为空/提前 EOF 的退出码未定义**：`ML-ADR-0003` 定义了退出码 `0/2/3/4/5/6`，但未规定缺少或畸形 stdin Token 时应返回哪一退出码（`exit 1` 亦未归档）。
2. **`GET /health` 是否强制 Bearer 鉴权未明确**：本地子进程是否应对 `/health` 与 `/reset`、`/v1/chat/completions` 一视同仁执行 `401` 鉴权。
3. **`POST /reset` 在 `busy` 态的冲突语义矛盾**：`ML-ADR-0003` 提及“宿主可发送取消/中断信号或 `/reset` 终止当前推理”，但上游 `Lumine2` `sash/server.py`（L2290）在单并发槽位被占用时对 `POST /reset` 返回 `HTTP 409 Conflict`。
4. **`action_only: true` 前置条件与 `decoder_policy` 响应结构缺失**：上游在 Reasoning 模式下若已存在历史推理轮而未先 `/reset`，传 `action_only: true` 会返回 `409 ActionOnlyViolation`，同时返回 `decoder_policy` 字段；`ML-ADR-0002` 未写明二者契约。
5. **`kqueue EVFILT_PROC / NOTE_EXIT` 启动竞态与 macOS UDS 路径长度上限**：若宿主进程在子进程注册 `kevent()` 前已退出（`ESRCH` / `getppid() == 1`），子进程行为未规范；macOS `sockaddr_un.sun_path` 硬限 104 字节（103 字符 + NUL）未写入 IPC 契约。
6. **错误响应体格式与 `protocolVersion` SemVer 表达**：上游 FastAPI 返回 `{"detail": "..."}`，而部分 OpenAI 客户端期望 `{"error": {...}}`；`ML-ADR-0003` 握手示例写 `"1.0"`（两段式），而 `ML-ADR-0002` 声明 SemVer（三段式）。

## 决策（Decision）
在不破坏上游 `LumineResearch/Lumine2` Endpoint-First 兼容性的前提下，统一补齐上述 6 项 Wire v1 与 IPC 边界语义，供 `contract/`、`mock/`、`server-swift/` 与宿主机 `MacOver` 共同遵守。

## 详细规范（Specification）
1. **stdin 第 1 行 Bearer Token 帧规范与退出码**：
   - 除非在开发/测试期对 `mock/` 显式传入 `--insecure-no-auth`（**生产 `macover-lumine-server` 禁止支持该参数**），子进程启动后必须从 stdin 读取第 1 行（以 `\n` 结尾，允许剥离尾部 `\r`），长度上限 `4096` 字节且非空白。
   - 若 stdin 第 1 行为空、超过长度限制或在收到合法 Token 前即触发 EOF，子进程**不得向 stdout 输出任何内容**，向 stderr 输出结构化 JSONL `error` 事件（**严禁打印任何 Token 字节**），并以标准退出码 **`2`**（`INVALID_ARGUMENTS_OR_CONTRACT_MISMATCH`）立即退出。
   - 退出码 `1` 保留为未捕获的通用崩溃/异常（宿主按崩溃退避策略处理，详见 [contract/schemas/exit-codes.json](../../contract/schemas/exit-codes.json) `reserved`）。
2. **全端点强制 Bearer 鉴权（本地模式）**：
   - 本地子进程对 **`GET /health`、`POST /reset`、`POST /v1/chat/completions`** 全部强制校验 `Authorization: Bearer <token>`（常数时间比较），缺失或不匹配一律返回 `HTTP 401 Unauthorized`。
   - 宿主机直连远程上游 `Lumine2`（如经 SSH 隧道或无代理部署）时，允许按 Endpoint 配置决定是否附带 Bearer 头（`MO-ADR-0007`）。
3. **`POST /reset` 并发语义与在途推理取消**：
   - 为保持与上游 `sash/server.py` 100% 兼容，**单并发槽位被占用时 `POST /reset` 与并发 `POST /v1/chat/completions` 均返回 `HTTP 409 Conflict`**。
   - 若需中断正在执行的本地推理，宿主采用两阶段取消：① 断开当前请求连接或向本地子进程发送取消信号（或当 `GET /health` 的 `capabilities.cancel_in_flight == true` 时调用可选 `POST /cancel`）；② 待槽位释放（或等待一个极短取消宽限期）后再发 `POST /reset` 清空 KV/GDN 缓存；若超时仍卡死，宿主关闭 stdin 管道（或发 `SIGTERM`/`SIGKILL`）强制回收子进程。
4. **`action_only` 与 `decoder_policy` 响应规范**：
   - 当请求携带 `action_only: true` 时，响应必须返回 `decoder_policy`：
     `{"protocol_version":"action_only_v1","action_only_requested":true,"action_only_effective":true,"opening_marker":"<|action_start|>","reasoning_tokens_generated":0}`，且 `choices[0].message.content` 禁止包含 `<|thought_start|>`/`<|thought_end|>`。
   - **Reasoning 模式下中途切换约束**：在 `reasoning: true` 且当前会话已累计非空 `reasoning_context.history` 时，宿主若需切换为 `action_only: true`，**必须先调用 `POST /reset`**；服务端在检测到非空推理历史下收到 `action_only: true` 时返回 `HTTP 409`（`ActionOnlyViolation`，`error.code = "action_only_violation"`），与上游 `sash/server.py` 一致。
5. **防孤儿 `kqueue` 竞态与 macOS UDS 路径约束**：
   - 服务端使用 `kqueue` `EVFILT_PROC` / `NOTE_EXIT` 监听 `--parent-pid <pid>`（或 `getppid()`）时：注册前与注册失败返回 `ESRCH` 时均须检查宿主是否已退出（含被 `launchd` 收养 `getppid() == 1` 且目标 PID != 1 的场景），若宿主已不存在则立即执行优雅退出（退出码 **`0`**）并清理 socket 文件。
   - Unix Domain Socket 路径受 macOS `sockaddr_un.sun_path` **104 字节（103 字节有效路径 + NUL）** 硬限制：宿主机与 conformance 套件必须在短 `0700` 目录创建 socket（例如 `/tmp/ml-sock-XXXX/s.sock` 或宿主短路径缓存目录）；若传入路径超过 103 UTF-8 字节（或绑定非回环 TCP 地址），服务端拒绝启动并以退出码 **`2`** 退出。
6. **错误体格式与 `protocolVersion` 版本协商**：
   - 服务端 `400/401/409/500` 错误响应体采用上游 FastAPI 规范 `{"detail": "<message>"}`（`mock/` 同步附带 `"error"` 兼容对象）；客户端与 conformance 套件同时兼容 `{"detail": "..."}` 与 OpenAI `{"error": {"message", "type", "code"}}` 两种形态。
   - `protocolVersion` 允许 `"MAJOR.MINOR"`（如 `"1.0"`）或 `"MAJOR.MINOR.PATCH"`（如 `"1.0.0"`），比较时将两段式规范化为 `MAJOR.MINOR.0`：主版本必须相等，次版本向后兼容。

## 后果与权衡（Consequences）
- **正面**：消除 [ML-ADR-0002](0002-wire-contract-v1-and-sash-invariants.md)/[ML-ADR-0003](0003-process-lifecycle-and-ipc.md) 与上游 `sash/server.py` 的全部细粒度歧义；让 `mock/`、`lumine-conformance`、`server-swift/` 与宿主机 `MacOver` 对异常边界、取消流程与鉴权行为完全一致。
- **代价**：宿主机取消在途推理时不能假设单次 `POST /reset` 可无条件抢占正在运行的推理，须实现“取消/等待槽位释放 → `/reset` → 兜底关闭 stdin”状态机。

## 实现与验证索引（Implementation & Verification）
- 契约规范与 Schema：[contract/openapi.yaml](../../contract/openapi.yaml)、[contract/schemas/exit-codes.json](../../contract/schemas/exit-codes.json)、[contract/schemas/chat-completions-response.schema.json](../../contract/schemas/chat-completions-response.schema.json)。
- Mock 服务端实现：[mock/Sources/LumineMockCore/MockSessionEngine.swift](../../mock/Sources/LumineMockCore/MockSessionEngine.swift)（全端点 401、`ActionOnlyViolation` 409、`decoder_policy`、`detail`+`error` 错误体）、[mock/Sources/LumineMockCore/MockServerRunner.swift](../../mock/Sources/LumineMockCore/MockServerRunner.swift)（missing token 与非法传输参数退出码 `2`）、[mock/Sources/LumineMockCore/CLIOptions.swift](../../mock/Sources/LumineMockCore/CLIOptions.swift)（`sun_path ≤ 103` 校验）、[mock/Sources/LumineMockCore/LifecycleMonitor.swift](../../mock/Sources/LumineMockCore/LifecycleMonitor.swift)（`kqueue` `ESRCH` 竞态处理）。
- 验证测试：[mock/Tests/LumineMockCoreTests/SessionAndSASHTests.swift](../../mock/Tests/LumineMockCoreTests/SessionAndSASHTests.swift)（19/19 通过）、[contract/conformance/Sources/LumineConformanceCore/ConformanceSuite.swift](../../contract/conformance/Sources/LumineConformanceCore/ConformanceSuite.swift)（`lumine-conformance --server-bin` 31/31 全通过）。

## 验收标准（Acceptance Criteria）
- [x] `contract/openapi.yaml`、`contract/schemas/`（含 `exit-codes.json`、`chat-completions-response.schema.json`）及 `mock/` 已对齐全端点 `401`、`{"detail":...}`、missing stdin token 与 `sun_path > 103` 退出码 `2`、`kqueue` `ESRCH` 竞态与 `decoder_policy`。
- [x] `mock/` 与 `contract/conformance/` 已补齐 Reasoning 模式下非空历史传 `action_only: true` 返回 `409 ActionOnlyViolation` 的一致性实现与断言（`lumine-conformance --server-bin` 31/31 全通过）。
- [ ] （M1 宿主机侧延后）在 `MakeDieOrz/MacOver` 宿主客户端实现取消 → `/reset` → stdin EOF 兜底回收与 `sun_path ≤ 103` 字节校验。
