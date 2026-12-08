# ML-ADR-0004：无 Developer ID 自签制品格式、Ed25519 信任链与防篡改校验

## 状态与元信息
- **状态**：Accepted（已于 2026-12-07 冻结定稿；原提案见 [MakeDieOrz/MacOver-Lumine#4](https://github.com/MakeDieOrz/MacOver-Lumine/issues/4)）
- **归属仓库**：`MakeDieOrz/MacOver-Lumine`
- **里程碑**：M2: Host Productization & ExternalRuntime
- **关联 ADR**：[ML-ADR-0003](0003-process-lifecycle-and-ipc.md)、`ML-ADR-0006`（[#6](https://github.com/MakeDieOrz/MacOver-Lumine/issues/6)）、`MO-ADR-0002`（[MacOver#135](https://github.com/MakeDieOrz/MacOver/issues/135)）、`MO-ADR-0008`（[MacOver#141](https://github.com/MakeDieOrz/MacOver/issues/141)）
- **后续补充**：[ML-ADR-0010](0010-manifest-weights-signature-envelope-and-prompt-contract.md)（Ed25519 `.sig` 信封 Schema、`bin/mlx.metallib` 路径与可空性、`index.json` vs `manifest.json` 权重归属与 `channel` 枚举对齐）

## 背景（Context）
`MacOver` 与 `MacOver-Lumine` 均**没有 Apple Developer ID**，Release 构建全部采用 **Ad-hoc 自签（`codesign -s -`）**，无法经过 Apple 公证（Notarization）与 Staple。因此不能套用依赖 Developer ID Team ID 固定和 Gatekeeper staple 的安全模型，必须重新梳理无 Developer ID 下的真实威胁边界并设计闭环校验链路。

## 决策（Decision）
1. **明确威胁模型**：宿主机自身目前是无 `--options runtime` 的 ad-hoc 签名，同用户态恶意进程本就可以注入或改写 `MacOver.app`；因此本信任链的保护目标是：**① 网络与供应链篡改（MITM、被劫持的 Release 资产或索引）；② 沙箱内被运行的 iOS 游戏进程窥探/篡改；③ 下载或磁盘损坏**（同用户本地高权限恶意软件不在防御范围内）。同时要求宿主为 Sparkle 更新补充 `SUPublicEDKey`（见 `MO-ADR-0008`），避免更新链成为短板。
2. **弃用 `.app` 包装，采用只增不改的普通版本目录**：无公证时 `.app` 无法 staple，反而会触发 macOS 13+ 的 App Management 权限拦截（ad-hoc 下无法判定“同一开发者”，更新/删除时可能弹窗报错）。因此直接分发普通目录归档 `versions/<ver>/`。
3. **代码可信 + 资源自校验 + Ed25519 签名分层**：
   - `macover-lumine-server` 编译为**单一静态链接 arm64 可执行文件**（SwiftPM 静态链接 `mlx-swift`，**不携带自定义 `.dylib`**，规避 Hardened Runtime 下 ad-hoc 二进制加载自签 dylib 的库验证冲突），执行 `codesign -s - --options runtime`（防 `DYLD_*` 注入；CI 冒烟验证 `--options runtime` 下执行与 M3 Metal JIT 可正常编译）。
   - **`mlx.metallib` 防 TOCTOU**：AMFI 不在运行时保护 `.metallib` 数据文件。构建期将 `mlx.metallib` 的 SHA-256 常量直接编入 `macover-lumine-server` 二进制（受自身 `cdhash` 覆盖），**server 加载 `mlx.metallib` 前先自行核对 SHA-256**，不通过即以退出码 `4` 中止（P2 可选 `-sectcreate` 内嵌并用 `newLibraryWithData` 加载）。
   - **Ed25519 签名非代码制品**：离线私钥存放于需人工审批的受保护 GitHub Environment，签发 `manifest.json.sig` 与 `index.json.sig`。

## 详细规范（Specification）
1. **`manifest.json` 结构**（完整 Draft 2020-12 定义见 [contract/schemas/manifest.schema.json](../../contract/schemas/manifest.schema.json)）：
   ```json
   {
     "schemaVersion": "1.0",
     "id": "lumine",
     "version": "0.2.0",
     "protocolVersion": "1.0",
     "minHostVersion": "1.2.2",
     "arch": "arm64",
     "keyId": "key-2026-01",
     "metallibSha256": "<64-hex-or-null-for-mock>",
     "executables": [{ "path": "bin/macover-lumine-server", "cdhash": "<40-lower-hex>" }],
     "files": [{ "path": "bin/macover-lumine-server", "sha256": "<64-lower-hex>", "size": 12345, "mode": "0755" }]
   }
   ```
2. **`index.json` 结构（含轮换与吊销）**（完整定义见 [contract/schemas/index.schema.json](../../contract/schemas/index.schema.json)）：
   - 列出可用版本元信息与下载地址、`revoked`（支持按 `versions`、`cdhashes`、`keyIds` 吊销）、`notAfter` 过期时间，并由当前有效密钥签名。
   - 宿主内置 `[current, next]` 两把 Ed25519 公钥（带 `keyId`）。轮换步骤：先用 `current` 签发宣告 `next` 的 `index.json`，过渡期后切换。
3. **M2 端到端链路首测**：在 M3 真实 Swift 推理服务完成前，于 **M2 阶段先将 `mock/` 服务端按本规范打包、自签、生成 `manifest.json`/`index.json` 并 Ed25519 签名**，供宿主 `ExternalRuntime` 完整跑通下载、quarantine 处理、验签、`POSIX_SPAWN_START_SUSPENDED` 与 `cdhash` 校验闭环。

## 后果与权衡（Consequences）
- **正面**：零 Developer ID 成本即可达成对供应链、网络传输与沙箱内游戏进程的强校验闭环；避免 macOS App Management 弹窗干扰；`mock/` 提前让整个分发链在 M2 就完成实弹验证。
- **代价**：宿主机与模块均为 ad-hoc 签名时，每次**宿主机版本升级**都会重置 macOS TCC（录屏/辅助功能）授权，需宿主机提供引导 UI（模块单独升级不会重置宿主 TCC）。

## 实现与验证索引（Implementation & Verification）
- 契约 Schema：[contract/schemas/manifest.schema.json](../../contract/schemas/manifest.schema.json)、[contract/schemas/index.schema.json](../../contract/schemas/index.schema.json)、[contract/schemas/signature-envelope.schema.json](../../contract/schemas/signature-envelope.schema.json)、[contract/schemas/public-keys.schema.json](../../contract/schemas/public-keys.schema.json)。
- Ed25519 签名与防篡改校验工具（零外部依赖 SwiftPM + `CryptoKit` + `O_NOFOLLOW`）：[packaging/ed25519-tool/Package.swift](../../packaging/ed25519-tool/Package.swift)、[packaging/ed25519-tool/Sources/Ed25519ToolCore/Ed25519Operations.swift](../../packaging/ed25519-tool/Sources/Ed25519ToolCore/Ed25519Operations.swift)、[packaging/ed25519-tool/Sources/Ed25519ToolCore/SecureFS.swift](../../packaging/ed25519-tool/Sources/Ed25519ToolCore/SecureFS.swift)、[packaging/ed25519-tool/Sources/Ed25519ToolCore/CodesignVerifier.swift](../../packaging/ed25519-tool/Sources/Ed25519ToolCore/CodesignVerifier.swift)。
- 打包与自测脚本：[packaging/package-runtime.sh](../../packaging/package-runtime.sh)、[packaging/test-packaging.sh](../../packaging/test-packaging.sh)。
- CI 与发布流水线：[`.github/workflows/ci.yml`](../../.github/workflows/ci.yml)、[`.github/workflows/release.yml`](../../.github/workflows/release.yml)（包含 `codesign -s - --options runtime` 实时握手冒烟、`test-packaging.sh --binary` 端到端测试及受保护 `release-signing` 签名发布）。

## 验收标准（Acceptance Criteria）
- [x] `packaging/` 完成 arm64 二进制打包（无自定义 `.dylib`）、`codesign -s - --options runtime`、提取 40 位十六进制 `cdhash`、生成与 `contract/schemas/` 一致的 `manifest.json` + `index.json` 与 Ed25519 签名/验签脚本（`ed25519-tool` 3/3 单测 + `packaging/test-packaging.sh --binary mock/.build/release/macover-lumine-mock-server` 11/11 全通过，含字节篡改/未跟踪文件/符号链接/过期 `notAfter`/吊销 `cdhash`+`keyId`+`version`/错误公钥全部拒绝）。
- [x] M3 `server-swift/` 已验证 `--options runtime` 下静态 arm64 二进制、Metal/MLX JIT 自检（`--self-test-metal`）及 `bin/mlx.metallib` SHA-256 防篡改退出码 `4`，并完成 `v0.3.0-beta.1` CDN 在线验签闭环（[packaging/build-server-swift.sh](../../packaging/build-server-swift.sh)、[packaging/test-packaging.sh](../../packaging/test-packaging.sh)）。
- [x] （M2 宿主机安装链首轮落地，真机运行时持续联调）`MakeDieOrz/MacOver` 已在 `v1.3.0-alpha1`（`9af864b`）接入 `[key-2026-01, key-2026-02]` 钉扎信任、`O_NOFOLLOW` SHA-256/`cdhash` 校验及 `POSIX_SPAWN_START_SUSPENDED` + `csops` 启动流程（`MO-ADR-0002`）。
