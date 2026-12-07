# ML-ADR-0003：子进程生命周期、IPC 握手与退出语义

## 状态与元信息
- **状态**：Accepted（已于 2026-12-07 冻结定稿；原提案见 [MakeDieOrz/MacOver-Lumine#3](https://github.com/MakeDieOrz/MacOver-Lumine/issues/3)）
- **归属仓库**：`MakeDieOrz/MacOver-Lumine`
- **里程碑**：M1: Remote Loop & Safe Execution
- **关联 ADR**：[ML-ADR-0002](0002-wire-contract-v1-and-sash-invariants.md)、[ML-ADR-0004](0004-adhoc-packaging-and-ed25519-trust.md)、`MO-ADR-0002`（[MacOver#135](https://github.com/MakeDieOrz/MacOver/issues/135)）
- **后续补充提案**：[ML-ADR-0009 (#9)](https://github.com/MakeDieOrz/MacOver-Lumine/issues/9)（stdin 缺失 Token 退出码 `2`、全端点 `401`、`POST /reset` 与在途取消语义、`kqueue` `ESRCH` 启动竞态与 macOS UDS `sun_path` 104 字节上限）

## 背景（Context）
本地运行时以独立子进程启动，承载 6–10 GB 统一内存与鉴权密钥。需要一套不依赖轮询、不泄露密钥、宿主崩溃时不留僵尸进程、且能在 M2 先用 `mock/` 验证的明确生命周期与 IPC 契约。

## 决策（Decision）
定义标准的子进程启动参数、stdin 密钥与 EOF 自杀机制、stdout 单行 JSON 握手、stderr 结构化日志、传输通道（`0700` Unix Domain Socket / 受隐藏回环端口）以及确定性状态机与退出码。

## 详细规范（Specification）
1. **密钥传递与防孤儿退出**：
   - Bearer Token **禁止**通过命令行参数或环境变量传递（防止 `ps` 暴露），统一由宿主机通过 **stdin 管道**写入首行后保持管道开启；严禁写入任何日志。
   - **stdin EOF 即触发服务端立即优雅退出（退出码 `0`）**（主防孤儿机制，优于 `--parent-pid` 轮询）；辅以 `kqueue EVFILT_PROC / NOTE_EXIT` 监听宿主机退出作为双保险。
2. **传输通道与端口隐匿**：
   - 首选在宿主私有 `0700` 目录下创建 **Unix Domain Socket**（`NWEndpoint.unix`，直接阻断沙箱内其他游戏进程扫描端口）；退出时清理 socket 文件。
   - 若因兼容需要走 TCP `127.0.0.1:0`，严禁绑定非回环地址，宿主机须在 `PlayTools` 中通过 `pt_register_hidden_loopback_port` 登记隐藏该端口（详见 `MO-ADR-0002`）。
3. **stdout 握手与 stderr 日志**：
   - 子进程监听就绪后，向 `stdout` 打印**严格单行 JSON**（`stdout` 不得输出任何其他内容）：
     `{"ready":true,"port":<int|null>,"unixSocket":"<path|null>","protocolVersion":"1.0","pid":<int>}`
   - 运行期日志以 JSON Lines（JSONL）写往 `stderr`（含 `ts`、`level`、`event`、`turn`、`latencyMs`），由宿主接入 Studio Diagnostics Console。
4. **生命周期状态机与恢复策略**：
   - 状态流转：`installing → verifying → starting → loadingModel(progress) → warming → ready ⇄ busy → degraded/crashed`；加载模型进度通过 `stderr` 结构化事件或 `/health` 上报。
   - 宿主可发送取消/中断信号或 `/reset` 终止当前推理并清空会话状态（`busy` 态下的具体两阶段取消协议由 [ML-ADR-0009 (#9)](https://github.com/MakeDieOrz/MacOver-Lumine/issues/9) 补充对齐上游 `409` 语义）。
   - 启动阶段执行统一内存水位与热状态预检，不足时返回明确退出码并拒绝启动。
   - 崩溃重启策略（宿主协调）：指数退避重启，5 分钟内最多 3 次，超过即熔断并提示用户检查资源或切换远程。
5. **标准退出码**（固化于 [contract/schemas/exit-codes.json](../../contract/schemas/exit-codes.json)，未经 ADR 严禁挪作他用）：
   - `0`：正常退出（含 stdin EOF、`kqueue` 宿主退出或 `SIGTERM`/`SIGINT`）
   - `2`：参数错误 / 契约版本不匹配（含缺失或畸形 stdin Token）
   - `3`：模型目录 / 权重分片哈希校验失败
   - `4`：`mlx.metallib` SHA-256 自校验失败
   - `5`：内存预检不足 / OOM
   - `6`：Metal / 推理引擎不可恢复异常

## 后果与权衡（Consequences）
- **正面**：无僵尸进程残留、Token 零暴露、本地与远程仅传输层不同而上层 Wire 协议完全复用。
- **代价**：`mock/` 与真实 Swift 服务端均须严格遵守同一套 stdin/stdout/stderr 协议。

## 实现与验证索引（Implementation & Verification）
- IPC 与退出码 Schema：
  - [contract/schemas/handshake-ready.schema.json](../../contract/schemas/handshake-ready.schema.json)
  - [contract/schemas/stderr-event.schema.json](../../contract/schemas/stderr-event.schema.json)
  - [contract/schemas/exit-codes.json](../../contract/schemas/exit-codes.json)
- IPC Fixtures：[contract/fixtures/handshake_tcp.json](../../contract/fixtures/handshake_tcp.json)、[contract/fixtures/handshake_unix.json](../../contract/fixtures/handshake_unix.json)、[contract/fixtures/stderr_lifecycle.jsonl](../../contract/fixtures/stderr_lifecycle.jsonl)。
- Mock 服务端 IPC 实现：[mock/Sources/LumineMockCore/LifecycleMonitor.swift](../../mock/Sources/LumineMockCore/LifecycleMonitor.swift)、[mock/Sources/LumineMockCore/MockServerRunner.swift](../../mock/Sources/LumineMockCore/MockServerRunner.swift)、[mock/Sources/LumineMockCore/SocketHTTPServer.swift](../../mock/Sources/LumineMockCore/SocketHTTPServer.swift)、[mock/Sources/LumineMockCore/StderrLogger.swift](../../mock/Sources/LumineMockCore/StderrLogger.swift)。
- 端到端测试：[mock/Tests/LumineMockCoreTests/SubprocessAndCodesignTests.swift](../../mock/Tests/LumineMockCoreTests/SubprocessAndCodesignTests.swift)、[contract/conformance/Sources/LumineConformanceCore/SubprocessRunner.swift](../../contract/conformance/Sources/LumineConformanceCore/SubprocessRunner.swift)。

## 验收标准（Acceptance Criteria）
- [x] `contract/schemas/` 补全握手 JSON Schema、stderr 日志事件 Schema 与退出码定义，并通过离线 Schema 校验。
- [x] `mock/` 服务端实现完整 stdin Token 注入 + EOF 退出 `0` + `kqueue EVFILT_PROC / NOTE_EXIT` + stdout 单行握手 + stderr JSONL + `0700` Unix Domain Socket / `127.0.0.1:0` loopback + 标准退出码 `0/2/3/4/5/6`（`mock/` 19/19 与 `lumine-conformance` 29/29 全部通过）。
- [ ] （M2 宿主机侧延后）`MakeDieOrz/MacOver` 宿主实现 `POSIX_SPAWN_START_SUSPENDED` 启动、`pt_register_hidden_loopback_port` 端口隐藏、Studio Diagnostics Console 接入与指数退避熔断策略（跟踪于 `MO-ADR-0002`）。
