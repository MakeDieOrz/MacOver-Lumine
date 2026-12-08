# ML-ADR-0010：发布清单、权重目录归属、Ed25519 签名信封与 Prompt 冻结契约

## 状态与元信息
- **状态**：Accepted（已于 2026-12-07 冻结定稿；原提案见 [MakeDieOrz/MacOver-Lumine#10](https://github.com/MakeDieOrz/MacOver-Lumine/issues/10)）
- **归属仓库**：`MakeDieOrz/MacOver-Lumine`
- **里程碑**：M2: Host Productization & ExternalRuntime
- **关联 ADR**：补充澄清 [ML-ADR-0002](0002-wire-contract-v1-and-sash-invariants.md)、[ML-ADR-0004](0004-adhoc-packaging-and-ed25519-trust.md)、`ML-ADR-0006`（[#6](https://github.com/MakeDieOrz/MacOver-Lumine/issues/6)）；关联 `MO-ADR-0002`（[MacOver#135](https://github.com/MakeDieOrz/MacOver/issues/135)）、`MO-ADR-0006`（[MacOver#139](https://github.com/MakeDieOrz/MacOver/issues/139)）

## 背景（Context）
在联合实现 `contract/schemas/`、`packaging/`（`ed25519-tool` + `package-runtime.sh`）与 `prompts/` 时，发现 `ML-ADR-0002`、`ML-ADR-0004` 与 `ML-ADR-0006` 之间存在多处结构性空缺或表述不一致：
1. **Schema 路径不一致**：`ML-ADR-0002` 正文写 `contract/manifest.schema.json`，其验收标准写 `contract/schemas/`；同时 `ML-ADR-0004` 未规定 `.sig` 签名信封与宿主内置公钥集合 `public-keys.json` 的 JSON Schema。
2. **Ed25519 `.sig` 文件格式与 `keyId` 绑定未写死**：`ML-ADR-0004` 仅声明生成 `manifest.json.sig` / `index.json.sig` 并内置 `[current, next]` 公钥，但未明确 `.sig` 是原始 64 字节、Base64 文本还是带 `keyId`/`algorithm` 的 JSON 信封，也未规定签名对象是原始字节还是规范化 JSON。
3. **`mlx.metallib` 包内路径与 M2 Mock 可空性未定义**：`ML-ADR-0004` 示例中 `metallibSha256` 为必填十六进制字符串，但 M2 打包验证用的 `mock/` 不含 Metal Shader，须明确 `metallibSha256: null` 语义与 M3 真实包内相对路径（`bin/mlx.metallib`）。
4. **`index.json` 与 `manifest.json` 的权重清单归属及目录命名冲突**：`ML-ADR-0006` 规定权重清单随签名 `manifest.json`/`index.json` 下发，且目录模式为 `<ModelRoot>/<modelId>-<revision>-<quant>/`，但同篇示例又写成省略 `<revision>` 的 `Lumine2-mlx-mixed4_6/`，且量化标识拼写混用 `mixed_4_6` 与 `mixed4_6`。
5. **Release Channel 枚举与 Prompt 模板冻结契约**：[contract/schemas/index.schema.json](../../contract/schemas/index.schema.json) 将 `channel` 限制为 `["stable", "beta", "mock"]`，而 `packaging/package-runtime.sh` 初始帮助文本写了 `stable|beta|nightly`；此外 `prompts/schema/game-prompt.schema.json` 已落地 `canonicalSystemPromptSha256` 校验机制，需正式确立与宿主机 `MO-ADR-0006` 联动的跨仓消费契约。

## 决策（Decision）
冻结 `contract/schemas/` 目录作为全部跨仓 JSON Schema 的唯一规范位置，正式定义 Ed25519 签名信封、双公钥格式、`mlx.metallib` 可空规则、权重目录归属与命名规范、`channel` 枚举以及 `prompts/` 模板 SHA-256 冻结契约。

## 详细规范（Specification）
1. **规范 Schema 目录布局（`contract/schemas/`）**：
   - 统一收敛至 `contract/schemas/`（废止根目录 `contract/manifest.schema.json` 写法）：包含 `health-response.schema.json`、`chat-completions-request.schema.json`、`chat-completions-response.schema.json`、`handshake-ready.schema.json`、`stderr-event.schema.json`、`exit-codes.json`、`manifest.schema.json`、`index.schema.json`、`signature-envelope.schema.json` 与 `public-keys.schema.json`。
2. **Ed25519 签名信封与双公钥数组格式**：
   - 签名对象为目标文件（`manifest.json` / `index.json`）的**原始精确字节**（不做二次 JSON 重排，彻底消除跨语言规范化差异）。
   - `.sig` 文件采用 JSON 信封格式（详见 [signature-envelope.schema.json](../../contract/schemas/signature-envelope.schema.json)）：
     ```json
     {
       "algorithm": "ed25519",
       "keyId": "key-2026-01",
       "signature": "<base64-encoded-64-byte-Ed25519-signature>"
     }
     ```
   - 验签器（`ed25519-tool` 与宿主机 `MO-ADR-0002`）必须校验：① `.sig.keyId` 命中宿主内置信任集 `[current, next]`；② `.sig.keyId` 与被签 JSON 内声明的 `keyId` **严格相等**；③ `index.json` 的 `notAfter` 严格大于当前 UTC 时间（默认不允许过期宽限）；④ `index.json.revoked.{versions,cdhashes,keyIds}` 同时过滤 `index` 签名密钥、`manifest` 签名密钥、版本号及所有可执行文件 `cdhash`（40 位小写十六进制）。
   - 宿主内置信任公钥集格式与 `index.json.publicKeys` 保持字段一致（详见 [public-keys.schema.json](../../contract/schemas/public-keys.schema.json)）：`[{ "keyId", "algorithm": "Ed25519", "role": "current"|"next"|"retired", "publicKeyBase64": "<base64-32B>", "notAfter"?: "<ISO-8601>" }]`。
3. **`mlx.metallib` 包内路径、`channel` 枚举与 M2 Mock 兼容**：
   - `manifest.json.metallibSha256` 在 M2 Mock 制品中允许为 `null`（或省略）；在 M3 真实 MLX 制品中为必填 64 位小写 hex，对应只增不改版本目录中的 **`bin/mlx.metallib`**（权限 `0644`，列入 `manifest.files[]` 且与二进制内编译期常量比对，不符即退出码 `4`）。
   - `index.json` 中 `versions[].channel` 枚举统一为 **`["stable", "beta", "mock"]`**，[packaging/package-runtime.sh](../../packaging/package-runtime.sh) 在参数解析阶段校验 `--channel`（非法值退出码 `2`）。
4. **权重清单归属（`index.json` vs `manifest.json`）与目录/量化命名冻结**：
   - **主真源归属 `index.json.weights[]`**：允许在不重新编译/发版 `macover-lumine-server` 代码包的情况下独立更新量化权重 revision 或新增模型变体，完全落实 `ML-ADR-0006`“代码与权重解耦”目标。
   - **`manifest.json.weights[]` 为可选兼容钉扎字段**：仅当某版运行时二进制对特定 `action_dfa.bin` 或量化格式有强版本绑定时填写；若同时存在，`manifest.weights[]` 中的项须与 `index.weights[]` 哈希一致。
   - **冻结量化标识拼写**：统一使用下划线规范 **`mixed_4_6`**（以及 `bf16`、`q6`、`q8`），废弃 `mixed4_6` 拼写。
   - **冻结权重目录命名**：`<ModelRoot>/<modelSlug>-<shortRevision8>-<quant>/`（例如 `Lumine2-64536d01-mixed_4_6/`、`Lumine2-EN-6bad6ea5-mixed_4_6/`），其中 `<shortRevision8>` 为 40 位 HF commit SHA 的前 8 位小写十六进制，并显式写入 `weights[].dirName` 供宿主直接使用，确保同模型多 revision 共存不冲突。
5. **`prompts/` 模板 Schema 与 SHA-256 冻结交接（联动 `MO-ADR-0006`）**：
   - [prompts/schema/game-prompt.schema.json](../../prompts/schema/game-prompt.schema.json) 随 `contract-vX` 协同版本化；每份模板须声明 `canonicalSystemPromptSha256`（`canonicalSystemPrompt` 精确 UTF-8 LF 字节的 SHA-256）、`keymapSlots`（`{{KEY_*}}`）与末尾 `instructionFooter`（`<instruction>{{TASK_INSTRUCTION}}</instruction>`）。
   - 宿主机（`MO-ADR-0006`）加载模板时先核对 `canonicalSystemPromptSha256`，会话开始时一次性渲染静态键位与任务指令并冻结字节，直到显式调用 `POST /reset` 前严禁修改任何字节。

## 后果与权衡（Consequences）
- **正面**：消除 M2 打包链路与 M3 权重分发在字段归属、签名信封、目录命名上的全部二义性；`packaging/ed25519-tool` 与未来 `MacOver` 宿主验签器可基于同一组 JSON Schema 100% 互通。
- **代价**：`manifest.json` / `index.json` 必须保留原始精确字节签名规则，任何改写需同步更新 `.sig`。

## 实现与验证索引（Implementation & Verification）
- 规范 Schemas：[contract/schemas/manifest.schema.json](../../contract/schemas/manifest.schema.json)、[contract/schemas/index.schema.json](../../contract/schemas/index.schema.json)、[contract/schemas/signature-envelope.schema.json](../../contract/schemas/signature-envelope.schema.json)、[contract/schemas/public-keys.schema.json](../../contract/schemas/public-keys.schema.json)。
- 打包、签名与发布流水线：[packaging/package-runtime.sh](../../packaging/package-runtime.sh)、[packaging/test-packaging.sh](../../packaging/test-packaging.sh)、[packaging/ed25519-tool/Package.swift](../../packaging/ed25519-tool/Package.swift)、[`.github/workflows/release.yml`](../../.github/workflows/release.yml)。
- Prompt 契约：[prompts/schema/game-prompt.schema.json](../../prompts/schema/game-prompt.schema.json)、[prompts/templates/generic-action-rpg.json](../../prompts/templates/generic-action-rpg.json)。

## 验收标准（Acceptance Criteria）
- [x] `contract/schemas/manifest.schema.json` 与 `index.schema.json` 已落地统一字段，且 `packaging/package-runtime.sh` 实际产出的 `manifest.json` / `index.json` 已通过 Draft 2020-12 交叉校验。
- [x] 已在 `contract/schemas/` 新增 [signature-envelope.schema.json](../../contract/schemas/signature-envelope.schema.json) 与 [public-keys.schema.json](../../contract/schemas/public-keys.schema.json)，并纳入 `lumine-conformance --validate-schemas-only` 校验（10/10 通过）。
- [x] 已修正 `packaging/package-runtime.sh` 的 `--channel` 帮助说明与参数白名单校验（严格匹配 `stable|beta|mock`，`test-packaging.sh` 11/11 通过），并建立受保护 `release-signing` 发布工作流 [`.github/workflows/release.yml`](../../.github/workflows/release.yml)。
- [x] `ML-ADR-0006` 已冻结至 [docs/adr/0006-model-weights-and-local-conversion.md](0006-model-weights-and-local-conversion.md)，并完成 `packaging/upstream-weights.json` 与 `package-runtime.sh --weights-json` 集成验证，严格采用 `mixed_4_6` / `q6` / `q8` / `bf16` 与 `<modelSlug>-<shortRevision8>-<quant>` 命名（零衍生权重托管）。
