# MacOver-Lumine

面向 [MakeDieOrz/MacOver](https://github.com/MakeDieOrz/MacOver) 的独立进程（Out-of-Process）**Lumine 2** 运行时模块、Wire 契约（v1）、确定性回放 Mock 服务端与 Apple Silicon MLX 推理引擎仓库。

> Out-of-process Lumine 2 runtime module, wire contract v1, deterministic mock server, and Apple Silicon MLX inference server for **MacOver** (Apache-2.0).

---

## 核心定位与边界

- **独立仓库 & Apache-2.0 许可**：本仓库采用 **Apache-2.0** 协议，通过进程边界（HTTP / Unix Domain Socket + stdin/stdout/stderr 生命周期契约）与 GPL-3.0 / AGPL-3.0 的宿主机 `MakeDieOrz/MacOver` 严格隔离。**严禁从 `MacOver` 复制任何源码进入本仓库**；跨仓契约以 OpenAPI / JSON Schema / CC0 fixtures 形式发布在 `contract/`。
- **不包含模型权重**：模型权重不进入 Git 仓库或 GitHub Releases，运行时从 HuggingFace（支持自定义镜像 `HF_ENDPOINT`）按固定 `revision` 与分片 SHA-256 校验拉取。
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
- **用户下载 HuggingFace 原版权重后在本机纯 Swift 逐分片转 MLX（无 Python，单分片流式低内存峰值）**：
  ```sh
  macover-lumine-server --convert-weights \
    --src /path/to/hf/Lumine2 \
    --dst /path/to/Lumine2-64536d01-mixed_4_6 \
    --quant mixed_4_6
  ```
  > 注：本机流式转换采用标准 RTN group-64 `mixed_4_6`（ViT 保留 BF16）；追求 24 GB Mac 最高战斗精度仍建议使用云端 `tools/offline-convert/convert_awq_mixed_4_6.py` 产出的 AWQ 校准权重。
- **≥36 GB 云端 Mac Go/No-Go 门禁基准**：
  ```sh
  /tmp/ml-m3-build/lumine-bench --model-dir /path/to/Lumine2-64536d01-mixed_4_6 --resolution 448p --steps 30 --json-out /tmp/bench-448p.json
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
