# MacOver-Lumine

面向 [MakeDieOrz/MacOver](https://github.com/MakeDieOrz/MacOver) 的独立进程（Out-of-Process）**Lumine 2** 运行时模块、Wire 契约（v1）、确定性回放 Mock 服务端与 Apple Silicon MLX 推理引擎仓库。

> Out-of-process Lumine 2 runtime module, wire contract v1, deterministic mock server, and Apple Silicon MLX inference server for **MacOver** (Apache-2.0).

---

## 核心定位与边界

- **独立仓库 & Apache-2.0 许可**：本仓库采用 **Apache-2.0** 协议，通过进程边界（HTTP / Unix Domain Socket + stdin/stdout/stderr 生命周期契约）与 GPL-3.0 / AGPL-3.0 的宿主机 `MakeDieOrz/MacOver` 严格隔离。**严禁从 `MacOver` 复制任何源码进入本仓库**；跨仓契约以 OpenAPI / JSON Schema / CC0 fixtures 形式发布在 `contract/`。
- **不托管、不分发任何模型与衍生权重**：客户端和 GitHub Releases 仅包含开源运行时代码；签名 `index.json.weights[]`（[packaging/upstream-weights.json](packaging/upstream-weights.json)）仅索引**上游官方 HuggingFace 原仓**（如 `LumineResearch/Lumine2` @ `64536d01`、`LumineResearch/Lumine2-EN` @ `6bad6ea5`）的固定 `revision` 与原始 SHA-256（支持 `HF_ENDPOINT` 镜像），**用户端全部在本机用纯 Swift 流式就地转换**，彻底规避任何衍生模型分发责任。
- **Endpoint-First，先通远程再落本地**：Wire 协议 v1 完全兼容上游 [LumineResearch/Lumine2](https://github.com/LumineResearch/Lumine2) 服务端接口（`GET /health`、`POST /reset`、`POST /v1/chat/completions`），确保 8–16GB 及所有 Mac 用户从 Day 1 起即可直连远程 GPU 服务端。
- **无 Developer ID 自签信任链**：不依赖 Apple Developer ID / 公证 / `.app` 包装。采用静态链接 arm64 二进制 `codesign -s - --options runtime` + 内嵌 `mlx.metallib` SHA-256 + Ed25519 签名 `manifest.json` / `index.json`（双公钥轮换 + 吊销表）+ `POSIX_SPAWN_START_SUSPENDED` 下的 `cdhash` 钉扎校验。

## 目录结构与工程指南

- 开发者与 Agent 规范：[AGENTS.md](AGENTS.md)（[中文对照版 AGENTS.zh-CN.md](AGENTS.zh-CN.md)）
- 上游许可证审计：[docs/compliance/upstream-license-audit.md](docs/compliance/upstream-license-audit.md)

```text
MacOver-Lumine/
├── docs/adr/            # 已定稿的架构决策记录（ML-ADR-NNNN）
├── docs/compliance/     # 上游许可证审计与合规清单
├── contract/            # 单一真源：openapi.yaml、JSON Schema、CC0 fixtures（contract-vX）、SwiftPM conformance 套件
├── mock/                # 零算力确定性回放 SwiftPM Mock Server（用于 8GB Mac 本地开发与端到端签名安装验证）
├── eval/                # 200 帧离线数值对齐 SwiftPM 评测套件（KL / MAE / Jaccard）与阈值校验
├── prompts/             # 游戏语义 System Prompt 模板 Schema 与清洁室示例
├── packaging/           # SwiftPM ed25519-tool、版本化目录打包、codesign、manifest/index 生成与防篡改自检
├── scripts/             # 纯 POSIX 清洁室与主线纯 Swift 守卫脚本
├── server-swift/        # [M3] SwiftPM：LumineSASHCore + macover-lumine-server + lumine-bench（基于 ml-explore/mlx-swift-lm）
└── tools/offline-convert/ # [M3] 仅限云端离线使用的 AWQ 转换、action_dfa.bin 导出与一次性 PyTorch 黄金参考脚本
```

## M3 构建、本机权重转换与验证命令

- **构建并打包含内嵌 SHA-256 的 `macover-lumine-server` + `mlx.metallib`（须使用 Xcode 编译 Metal shader）**：
  ```sh
  bash packaging/build-server-swift.sh --out-dir /tmp/ml-m3-build --with-bench
  ```
- **8 GB 本机微型同架构模型冒烟与基准（豁免 ≥24 GB 门槛仅用于微型测试）**：
  ```sh
  /tmp/ml-m3-build/macover-lumine-server --generate-tiny-model /tmp/ml-tiny-model
  /tmp/ml-m3-build/lumine-bench --model-dir /tmp/ml-tiny-model --allow-low-memory --steps 5 --resolution 448p
  ```
- **应用内原仓拉取 + 离线纯 Swift 子进程转换（`ML-ADR-0006` / `MO-ADR-0009`）**：
  - 统一由 `MacOver.app` 原生 `URLSession` 读取签名 `index.json.weights[]`（[packaging/upstream-weights.json](packaging/upstream-weights.json)）下载并校验官方原版 HF 分片（零衍生权重托管，不提供独立命令行下载脚本）；
  - 子进程保持零外网权限，供宿主编排或开发者对本地 HF 目录执行纯 Swift 流式转换与选档（遵循 [recommend-quant-response.schema.json](contract/schemas/recommend-quant-response.schema.json) 与 [convert-weights-summary.schema.json](contract/schemas/convert-weights-summary.schema.json)）：
  ```sh
  macover-lumine-server --recommend-quant
  macover-lumine-server --convert-weights \
    --src /path/to/hf/Lumine2 \
    --dst /path/to/ModelRoot/Lumine2-64536d01-q6 \
    --quant auto \
    --verify-source-manifest packaging/upstream-weights.json \
    --model-id LumineResearch/Lumine2 \
    --delete-source-shards
  ```
  > 内存分档建议：`64 GB` 实机推荐 `q8`（或直接 `bf16` 无损对比），`32–36 GB` 实机推荐 `q6`（免 AWQ 校准、精度稳），`24 GB` 实机使用纯 Swift 流式 `mixed_4_6`（ViT 保留 BF16，`lm_head` 与 `in_proj_qkv/z/a/b`、`out_proj` 保留 6-bit，其余 4-bit）。
- **≥32/36/64 GB 测试机基准对比（对比 `bf16` / `q8` / `q6` / `mixed_4_6`）**：
  ```sh
  /tmp/ml-m3-build/lumine-bench --model-dir /path/to/ModelRoot/Lumine2-64536d01-q6 --resolution 448p --steps 30 --json-out /tmp/bench-448p-q6.json
  ```

## 里程碑路线（跳过独立 M0，直接 M1 起步）

- **M1（远程闭环与安全执行）**：Contract v1 + Mock 回放服 + 上游许可证核查；`MacOver` 侧直接用远程原版服务端跑通闭环与域差距验证。
- **M2（宿主产品化与外部运行时安装链）**：以打包签名后的 `mock/` 服务端作为首个模块，完整验证下载、验签、隔离、spawn 与 `cdhash` 链路。
- **M3（Apple Silicon 本地 Swift MLX 服务端）**：先以 1–2 天云 Mac（M-Max ≥36GB）纯 Swift `mlx-swift-lm` 基准作为入口门槛（`ML-ADR-0008`），通过后落地纯 Swift SASH（BF16 可滑动 M-RoPE KV + `MambaCache` 物化快照 + `ActionDFA` 稀疏动作头 + `AWQ mixed_4_6`）。
- **M4（可选体验增强）**：Reasoning 帧 `VisionFeatureCache` 与低成本旁路优化。

## ADR 治理规范（ADR-as-Issue）

- 提案与讨论阶段在 GitHub Issues 进行（标签 `adr` + `adr:proposed`），本仓库使用 **`ML-ADR-NNNN`** 编号，宿主机侧决策位于 `MakeDieOrz/MacOver`（`MO-ADR-NNNN`）。
- 决策达成一致后，将内容冻结写入 `docs/adr/NNNN-*.md`（单一真源），Issue 标签切换为 `adr:accepted` 并链接到对应文档。详见 [docs/adr/README.md](docs/adr/README.md)。

## 上游致谢

- [LumineResearch/Lumine2](https://github.com/LumineResearch/Lumine2)（Apache-2.0）
- [ml-explore/mlx-swift-lm](https://github.com/ml-explore/mlx-swift-lm) / [ml-explore/mlx-swift](https://github.com/ml-explore/mlx-swift)
