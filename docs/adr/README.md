# Architecture Decision Records (ADR)

本目录保存 **MacOver-Lumine** 已定稿（Accepted）的架构决策记录（`ML-ADR-NNNN`）。

## 双仓单一真源规则（Single Source of Truth）

1. **生产方 vs 消费方划分**：
   - **`MakeDieOrz/MacOver-Lumine`（`ML-ADR-0001` ~ `ML-ADR-0007`）**：负责仓库边界/许可证、Wire 契约 v1、子进程生命周期与 IPC、无 Developer ID 自签制品与 Ed25519 信任链、Apple Silicon MLX 本地引擎、权重分发策略、离线对齐评测与跨仓 CI/发布流程。
   - **`MakeDieOrz/MacOver`（`MO-ADR-0001` ~ `MO-ADR-0008`）**：负责宿主机集成架构、ExternalRuntime 安装校验与沙盒加固、SCStream 观测与虚拟光标合成、输入执行安全护栏、PlayTools SHM 合成输入通道、游戏语义 Prompt、远程 TLS/隐私同意、Sparkle EdDSA 加固。
2. **禁止双仓重复拷贝**：每篇 ADR 仅在一个仓库存在；另一仓库若需跟踪实现工作，新建普通实现 Issue 并标注 `Implements MakeDieOrz/MacOver-Lumine#N`（或反向引用）。
3. **生命周期**：
   - `adr` + `adr:proposed`：在 GitHub Issue 中评审讨论；
   - `adr:accepted`：达成共识后，将最终文本冻结提交至 `docs/adr/NNNN-<slug>.md`，并在原 Issue 评论/更新正文指向冻结文件（后续以文件为准）；
   - `adr:superseded`：被后续 ADR 替代时更新双向引用与标签。
