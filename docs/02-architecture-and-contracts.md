# SpaceGuard — Swift 6 工程架构与模块契约规范（v1.0）

> **运行基线**：macOS 14.0+ (Sonoma) · Apple Silicon（M 系列芯片 `arm64` 原生优先）· Swift 6.0 Strict Concurrency  
> **定位**：本文档为全部模块编码与交叉 Review 的技术契约基石（Single Source of Truth）。

---

## 1. Monorepo 目录与 Swift Package 分层架构

采用 **9 个高内聚库 Target + 1 个 macOS 原生应用 Target** 的单向无环依赖设计（Zero Circular Dependencies），确保多 Agent 按目录物理隔离并行开发不冲突：

```text
SpaceGuard/
├── Package.swift                       # Swift 6.0 Package 清单 (macOS 14+)
├── Rules/
│   └── built-in-rules.json             # 出厂内置声明式多语言规则包 (v2026.12.08)
├── Sources/
│   ├── SpaceGuardCore/                 # 公共值类型、R0–R4 风险模型、Denylist、错误域、Protocol 契约
│   ├── SpaceGuardStorage/              # SQLite WAL 持久化 Actor 与 10 张核心表 Schema
│   ├── SpaceGuardScanner/              # 全盘只读扫盘引擎、APFS 物理块/硬链接去重、TN3150 防实体化
│   ├── SpaceGuardRadar/                # 全天候 FSEvents AsyncStream + libproc 突发写入进程链反查
│   ├── SpaceGuardRules/                # 多语言 JSON 规则引擎、动态工程发现、Ed25519 OTA 热更与回滚
│   ├── SpaceGuardDeletion/             # R0–R4 门禁、不可变 Manifest、lstat TOCTOU 复核、废纸篓与撤销
│   ├── SpaceGuardUninstaller/          # 多信号应用身份图、共享冲突阻断、废纸篓 Sentinel 与残留分级
│   ├── SpaceGuardDedupe/               # 精确重复四级流水线 (Size + 硬链接消重 + 预哈希 + SHA-256)
│   ├── SpaceGuardAI/                   # 可选自定义 AI 解释器 (Protocol v1, Local/Remote, Keychain)
│   └── SpaceGuardApp/                  # SwiftUI + AppKit (NSOutlineView / Quick Look / MenuBarExtra / .xcstrings)
├── Tests/
│   └── SpaceGuardCoreTests/            # 单元测试与文件系统夹具测试
├── docs/                               # 01 立项 / 02 架构契约 / 03 拆卡清单
├── prototype/                          # 高保真 HTML/JS 交互原型
└── scripts/                            # GitHub Issue 同步与代码重复率棘轮门禁
```

### 模块依赖拓扑（严格单向无环）

- `SpaceGuardCore`：零外部业务依赖，仅依赖 Apple 系统框架（`Foundation`）。
- `SpaceGuardStorage` → `SpaceGuardCore`
- `SpaceGuardScanner` → `SpaceGuardCore`, `SpaceGuardStorage`
- `SpaceGuardRadar` → `SpaceGuardCore`, `SpaceGuardStorage`
- `SpaceGuardRules` → `SpaceGuardCore`, `SpaceGuardStorage`（使用 `CryptoKit` 验签）
- `SpaceGuardDeletion` → `SpaceGuardCore`, `SpaceGuardStorage`
- `SpaceGuardUninstaller` → `SpaceGuardCore`, `SpaceGuardStorage`, `SpaceGuardScanner`
- `SpaceGuardDedupe` → `SpaceGuardCore`, `SpaceGuardScanner`（使用 `CryptoKit`）
- `SpaceGuardAI` → `SpaceGuardCore`, `SpaceGuardRules`（`Security` Keychain 托管密钥）
- `SpaceGuardApp` → 聚合上述全部 9 个库 Target。

---

## 2. Swift 6 并发与生产安全规范（硬门禁）

1. **Strict Concurrency**：全仓开启 Swift 6 严格并发检查。跨模块传递的数据模型必须严格遵守 `Sendable`；状态管理引擎（SQLite 写入、扫盘器、FSEvents 雷达、删除事务执行器）必须封装为 `actor`。
2. **零强制解包与零崩溃红线**：
   - 生产代码（`Sources/**`）**严禁**使用强制解包 `!`、`try!`、`as!`、`fatalError()`（单元测试 `Tests/**` 除外）。
   - 所有系统调用（`lstat`、`getattrlistbulk`、`proc_pidinfo`、`setiopolicy_np`）必须显式处理 `errno` 与权限拒绝，转化为结构化 `SpaceGuardError`。
3. **许可证隔离**：严禁复制 `GPL` 项目（如 `Tencent/lemon-cleaner`、`GrandPerspective`、`tw93/mole`）源码进入工程，仅允许洁净室机制借鉴。

---

## 3. 核心数据契约（`SpaceGuardCore`）

### 3.1 文件身份与四时间、四口径空间模型

- **`FileIdentity`**：`volumeID: UInt64` + `fileID: UInt64`（跨重命名与硬链接去重的主身份，路径仅作为当前观测位置）。
- **`SizeMetrics`**：
  - `logicalBytes: Int64`（逻辑长度）
  - `allocatedBytes: Int64`（实际物理块占用 `st_blocks * 512`）
  - `estimatedReclaimableBytes: Int64?`（若含 APFS Clone/Snapshot 无法精确估算则为 `nil`，UI 展示保守值或“未知”）
  - `actualFreedBytes: Int64?`（仅删除事务完成后由卷容量前后差值写入）
- **`TimestampSet`**：`createdAt`、`modifiedAt`、`accessedAt`、`firstSeenAt` 四者严格分离，严禁混用。

### 3.2 五级风险门禁与硬编码 Denylist

- **`RiskLevel`**：`R0`（只读事实）、`R1`（高置信可再生缓存）、`R2`（需用户确认）、`R3`（高影响数据，强警告且默认不选）、`R4`（系统保护/核心数据/共享冲突，**底层接口直接拒收删除**）。
- **`HardcodedDenylist`**：编译期固化的不可删路径/模式（`/`、`~`、`/System`、`/usr`、`/bin`、`/sbin`、`~/.ssh`、`~/.gnupg`、`~/Library/Keychains`、`~/.codex/config.toml`、`~/.claude/projects`、微信 `Message/` 数据库等）。任何规则、AI 建议或 OTA 包试图触碰 Denylist 均在校验层被硬拦截。

### 3.3 事务式删除 Manifest 与 TOCTOU 复核

- **单 App 手选缓存（#408）**：仅正式安装列表精确匹配的一个用户缓存目录，归属未证实、默认不选。下发规则不授予删除权限，也不是用户主动选择的前提。仅在覆盖、身份、父目录和有界后代元数据复核均通过且无已知共享与保护冲突时提供 R3 手选；再次确认两项路径、本体成功记账后才发独立单项卸载清单。缓存失败不回滚、不自动重试，不提供应用内撤销。系统废纸篓 URL 操作不是源身份的原子比较与移动。

- **`OperationManifest`**：不可变值对象，记录每项待删目标的 `(volumeID, fileID, canonicalPath, fileType, logicalBytes, modifiedAt, riskLevel)`。
- **执行前复核**：执行器逐项调用 `lstat`，比对 `(volumeID, fileID, fileType, logicalBytes, modifiedAt)`，并确认未被替换为符号链接；任一不匹配立即跳过并标记 `toctouMismatch`。普通移除统一调用 `FileManager.default.trashItem(at:resultingItemURL:)`。

---

## 4. 声明式多语言规则包与 Ed25519 OTA 热更契约

1. **纯声明式 Schema v1**：严禁下发可执行脚本或二进制。每条规则必须包含 `id`、`schemaVersion`、`packVersion`、`title_i18n`（`zh-Hans`、`en`）、`notes_i18n`、`match`、`risk`、`defaultSelected`（OTA 新规则强制 `false`）。
2. **四层安全热更链路**：拉取 `manifest.json` + `rules.json` + `.sig` → `CryptoKit.Curve25519.Signing.PublicKey.isValidSignature` 验签 → `HardcodedDenylist` 静态冲突扫描 → SQLite 记录 `RulePackVersion` 并原子热替换，支持一键回滚至上一版本或出厂包。
3. **合并优先级**：`Layer 0 硬编码 Denylist (R4)` > `Layer 1 用户本地规则/白名单` > `Layer 2 线上签名 OTA 包` > `Layer 3 出厂内置规则包`。

---

## 5. 端内实时 AI（Protocol v1）与 PhotoHarbor 联动契约

1. **AI 交互标准（Protocol v1）**：
   - 作为**可选自定义扩展入口**，支持 `off | local (Ollama/LM Studio) | remote (OpenAI 兼容 + Keychain)`。
   - **Request Envelope v1**：`protocolVersion ("1.0")`、`locale`、`maskedPath`（`~` 脱敏）、`allocatedBytes`、`fileCount`、`extensionHistogram`、`sampleEntries`（最多 20 项）、`fileContentsRead: false`。
   - **Response Schema v1**：Swift `Codable` 强校验（`ownerApp`、`category`、`purpose`、`deleteConsequence`、`suggestedRisk`、`confidence`、`recommendedAction`），执行**风险只升不降**原则。
2. **PhotoHarbor 双向联动**：
   - 唤起 PhotoHarbor：`photoharbor://scan?path=<url-encoded-path>&mode=similar&source=spaceguard`
   - 唤起 SpaceGuard：`spaceguard://open?tab=<overview|radar|growth|clean|uninstall>&path=<optional-path>&source=photoharbor`
   - 通过 `NSWorkspace.shared.urlForApplication(toOpen:)` 探测安装态，未安装时降级展示配置项 `companionLandingURL` 介绍卡片。

---

## 6. 多语言国际化规范（`.xcstrings`）

- 应用内全部用户可见文本统一托管于 `Sources/SpaceGuardApp/Resources/Localizable.xcstrings`（首发完整覆盖 `zh-Hans` 与 `en`）。
- 设置页提供三态切换（`跟随系统 / 简体中文 / English`），切换后同步刷新 UI、JSON 规则 `*_i18n` 文案及 AI Request Envelope 的 `locale` 字段。
