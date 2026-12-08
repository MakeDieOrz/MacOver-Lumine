# Architecture Decision Records (ADR)

本目录保存 **MacOver-Lumine** 已定稿（Accepted）的架构决策记录（`ML-ADR-NNNN`）。

## 已定稿（Accepted）ADR 索引

| 编号 | 文档 | 里程碑 | 状态 |
|---|---|---|---|
| `ML-ADR-0001` | [0001-repo-boundary-and-license.md](0001-repo-boundary-and-license.md) | M1 | Accepted |
| `ML-ADR-0002` | [0002-wire-contract-v1-and-sash-invariants.md](0002-wire-contract-v1-and-sash-invariants.md) | M1 | Accepted |
| `ML-ADR-0003` | [0003-process-lifecycle-and-ipc.md](0003-process-lifecycle-and-ipc.md) | M1 | Accepted |
| `ML-ADR-0004` | [0004-adhoc-packaging-and-ed25519-trust.md](0004-adhoc-packaging-and-ed25519-trust.md) | M2 | Accepted |
| `ML-ADR-0006` | [0006-model-weights-and-local-conversion.md](0006-model-weights-and-local-conversion.md) | M3 | Accepted |
| `ML-ADR-0007` | [0007-eval-parity-and-cross-repo-workflow.md](0007-eval-parity-and-cross-repo-workflow.md) | M1 | Accepted |
| `ML-ADR-0008` | [0008-swift-first-toolchain-and-m3-benchmark-gate.md](0008-swift-first-toolchain-and-m3-benchmark-gate.md) | M1 / M3 | Accepted |
| `ML-ADR-0009` | [0009-wire-ipc-edge-semantics.md](0009-wire-ipc-edge-semantics.md) | M1 | Accepted |
| `ML-ADR-0010` | [0010-manifest-weights-signature-envelope-and-prompt-contract.md](0010-manifest-weights-signature-envelope-and-prompt-contract.md) | M2 / M3 | Accepted |
| `ML-ADR-0011` | [0011-eval-dataset-governance-and-metric-semantics.md](0011-eval-dataset-governance-and-metric-semantics.md) | M1 / M3 | Accepted |

> 尚处 `adr:proposed`（等待 32G/64G 实机完成真实 9.65B 基准门禁与 SASH 剩余行为联调后冻结）：
> - `ML-ADR-0005`（[#5](https://github.com/MakeDieOrz/MacOver-Lumine/issues/5)）— Apple Silicon 本地推理引擎设计

## 双仓单一真源规则（Single Source of Truth）

1. **生产方 vs 消费方划分**：
   - **`MakeDieOrz/MacOver-Lumine`（`ML-ADR-0001` ~ `ML-ADR-0011`）**：负责仓库边界/许可证、Wire 契约 v1、子进程生命周期与 IPC、无 Developer ID 自签制品与 Ed25519 信任链、Apple Silicon MLX 本地引擎、权重分发策略、离线对齐评测、跨仓 CI/发布流程及 Swift 优先工具链边界规范。
   - **`MakeDieOrz/MacOver`（`MO-ADR-0001` ~ `MO-ADR-0009`）**：负责宿主机集成架构、ExternalRuntime 安装校验与沙盒加固、SCStream 观测与虚拟光标合成、输入执行安全护栏、PlayTools SHM 合成输入通道、游戏语义 Prompt、远程 TLS/隐私同意、Sparkle EdDSA 加固、应用内官方权重下载与本地纯 Swift 转换编排。
2. **禁止双仓重复拷贝**：每篇 ADR 仅在一个仓库存在；另一仓库若需跟踪实现工作，新建普通实现 Issue 并标注 `Implements MakeDieOrz/MacOver-Lumine#N`（或反向引用）。
3. **生命周期**：
   - `adr` + `adr:proposed`：在 GitHub Issue 中评审讨论；
   - `adr:accepted`：达成共识后，将最终文本冻结提交至 `docs/adr/NNNN-<slug>.md`，并在原 Issue 评论/更新正文指向冻结文件（后续以文件为准）；
   - `adr:superseded`：被后续 ADR 替代时更新双向引用与标签。
