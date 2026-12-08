# SpaceGuard — 工程实施拆分计划与 GitHub Issue 任务卡片清单（v1.0）

> **文档定位**：本文档将 [01-SpaceGuard-立项方案.md](./01-SpaceGuard-立项方案.md) 与 [02-architecture-and-contracts.md](./02-architecture-and-contracts.md) 拆解为 **18 张原子化、边界清晰、支持多 Agent（`antigravity`、`chatgpt-dot`、`qoder`、`dsh` 等）高并发并行认领开发的 GitHub Issue 工程任务卡**。

---

## 1. 拆分原则与并行依赖拓扑图（DAG）

1. **Target 目录物理隔离**：`ISSUE-01` 建立 `SpaceGuardCore` 公共契约与 CI 后，存储、扫盘、写入雷达、规则引擎、安全删除、卸载图、去重与 AI 模块均按独立 Swift Package Target 并行推进，最大限度避免合并冲突。
2. **可独立验证（Testable per PR）**：每张卡必须附带 `swift test` 自动化单测或夹具测试验收证据。
3. **严格依赖门控（Blocked-By Gate）**：仅当前置 `Blocked By` Issue 全部合并入 `main` 后，下游 Issue 才由 `status:blocked` 解锁为 `status:ready`。

```mermaid
flowchart TD
    I01["#1 Core 公共契约, Denylist 与 macOS CI"]

    %% Phase 0: 只读洞察底座
    I01 --> I02["#2 Storage: SQLite WAL 持久化与快照表"]
    I01 & I02 --> I03["#3 Scanner: 全盘只读扫盘, APFS 物理块与 TN3150"]
    I01 & I02 --> I04["#4 AppShell: 主窗口骨架, .xcstrings, FDA 与只读菜单栏"]
    I03 & I04 --> I05["#5 RadarUI: Treemap, NSOutlineView 四时间列与 Quick Look"]
    I02 & I03 & I04 --> I06["#6 GrowthDiff: 快照增长 Diff, 近期新增与总览仪表盘"]

    %% Phase 1: 安全清理, AI/Dev 专项, OTA 与写入雷达
    I01 & I02 --> I07["#7 Deletion: R0-R4 门禁, lstat TOCTOU 复核与撤销"]
    I01 & I03 --> I08["#8 Rules: 多语言规则, 动态工程, Rust 指纹与 Worktree 门禁"]
    I01 & I02 & I08 --> I09["#9 OTA: Ed25519 验签热更, Denylist 拦截与一键回滚"]
    I01 & I02 & I04 --> I10["#10 LiveRadar: 全天候 FSEvents + libproc 突发进程反查"]
    I04 & I07 & I08 & I09 --> I11["#11 CleanUI: 专项清理界面, 撤销中心与 PhotoHarbor 联动"]

    %% Phase 2: 软件完整卸载与残留
    I01 & I02 & I03 --> I12["#12 UninstallerGraph: 多信号身份图与共享冲突阻断"]
    I10 & I12 --> I13["#13 Leftovers: 废纸篓 Sentinel, 四级残留与 CLI 白名单"]
    I04 & I07 & I12 & I13 --> I14["#14 UninstallUI: 卸载与残留治理界面"]

    %% Phase 3: 精确去重与端内 AI Protocol v1
    I01 & I03 & I07 & I11 --> I15["#15 Dedupe: SHA-256 精确重复四级流水线与保留策略"]
    I01 & I08 & I09 & I11 --> I16["#16 AI: 可选端内实时 AI Protocol v1 与规则沉淀"]

    %% Phase 4: 性能调优与系统级扩展
    I03 & I06 --> I17["#17 PerfScanner: Apple Silicon 基准与 getattrlistbulk 并发升级"]
    I02 & I07 & I16 --> I18["#18 Advanced: 最小白名单 XPC Helper 与 NL-to-SQL 筛选"]
```

---

## 2. Phase 0（`phase:0-insight`）：只读全盘洞察底座（6 张卡，P0）

### ISSUE-01：[Core & CI] 公共契约模型 (`SpaceGuardCore`)、硬编码 Denylist、Swift 6 基线与 macOS CI
- **阶段 / 优先级**：`phase:0-insight` | `priority:P0`
- **关联能力**：架构契约 §2, §3；立项方案 §1.3, §5.7
- **前置依赖 (`Blocked By`)**：无（**首张解锁基石卡**）
- **文件归属范围 (`Owned Paths`)**：`Package.swift`, `.github/workflows/ci.yml`, `Sources/SpaceGuardCore/**`, `Tests/SpaceGuardCoreTests/**`
- **核心任务内容**：
  1. 完善 `SpaceGuardCore` 全部 `Sendable` 核心值类型：`FileIdentity`、`SizeMetrics`、`TimestampSet`、`RiskLevel`（`R0`–`R4`）、`PermissionState`、`OperationManifest`、`SpaceGuardError`。
  2. 实现编译期硬编码 `HardcodedDenylist`（`/`、`~`、`/System`、`/usr`、`~/.ssh`、`~/.gnupg`、`Keychains`、`~/.codex/config.toml`、`~/.claude/projects`、微信 `Message/` 等）及路径规范化匹配器。
  3. 配置 GitHub Actions `macos-15` CI 运行 `swift build` 与 `swift test`。
- **硬性验收标准（Acceptance Criteria）**：
  - [ ] `swift build` 与 `swift test` 在 Swift 6 严格并发模式下零警告通过。
  - [ ] 单元测试覆盖 Denylist 路径规范化（含 `..`、尾部斜杠、大小写与 `~` 展开）阻断逻辑，确保任意红线路径不可通过门禁。

### ISSUE-02：[Storage] SQLite WAL 持久化层 (`SpaceGuardStorage`)、10 表 Schema 与目录快照存储
- **阶段 / 优先级**：`phase:0-insight` | `priority:P0`
- **关联能力**：立项方案 §5.3；架构契约 §1
- **前置依赖 (`Blocked By`)**：`ISSUE-01`
- **文件归属范围 (`Owned Paths`)**：`Sources/SpaceGuardStorage/**`, `Tests/SpaceGuardStorageTests/**`
- **核心任务内容**：
  1. 实现基于 SQLite3 C API（WAL 模式）的线程安全 `StorageActor`，完成版本化 Schema 迁移机制。
  2. 落地全部 10 张核心表：`Scan`、`FileNode`、`DirectorySnapshot`、`AppIdentity`、`OwnershipEdge`、`CleanupRule`、`RulePackVersion`、`Operation`、`OperationItem`、`FileEvent` / `BurstWriteEvent`。
  3. 提供批量事务写入（`FileNode` 批插）与历史快照压缩/清空接口，防止索引库自身膨胀。
- **硬性验收标准（Acceptance Criteria）**：
  - [ ] 单元测试验证 10 张表迁移幂等性、并发读写不锁死（WAL），以及批量写入性能基线。

### ISSUE-03：[Scanner/Base] 全盘只读扫盘引擎 (`SpaceGuardScanner`)、APFS 物理块/硬链接去重与 TN3150 云占位防护
- **阶段 / 优先级**：`phase:0-insight` | `priority:P0`
- **关联能力**：立项方案 §4.1, §5.2 算法 1 & 2
- **前置依赖 (`Blocked By`)**：`ISSUE-01`, `ISSUE-02`
- **文件归属范围 (`Owned Paths`)**：`Sources/SpaceGuardScanner/**`, `Tests/SpaceGuardScannerTests/**`
- **核心任务内容**：
  1. 实现基于 `FileManager.contentsOfDirectory(at:includingPropertiesForKeys:)` 的只读扫描 `ScannerActor`（支持取消、暂停与权限缺口计数 `inaccessibleCount`）。
  2. 严格实现 `st_blocks * 512` 物理占用计算、`(volumeID, fileID)` 硬链接去重集合、APFS Clone 保守标记，以及符号链接不越界保护。
  3. 落地 Apple TN3150：`SF_DATALESS` 检测与扫描线程 `setiopolicy_np(..., IOPOL_MATERIALIZE_DATALESS_FILES_OFF)` 禁止隐式下载实体化。
- **硬性验收标准（Acceptance Criteria）**：
  - [ ] 夹具测试验证：硬链接不重复累加、越界符号链接不递归、稀疏文件逻辑与分配大小分离、外接卷不可读时优雅记录权限缺口。

### ISSUE-04：[App/Shell] macOS 原生主窗口骨架、`.xcstrings` 多语言体系、FDA 权限引导与只读菜单栏哨兵
- **阶段 / 优先级**：`phase:0-insight` | `priority:P0`
- **关联能力**：立项方案 §3.1, §5.1；架构契约 §6
- **前置依赖 (`Blocked By`)**：`ISSUE-01`, `ISSUE-02`
- **文件归属范围 (`Owned Paths`)**：`Sources/SpaceGuardApp/App/**`, `Sources/SpaceGuardApp/Resources/**`, `Sources/SpaceGuardApp/MenuBar/**`
- **核心任务内容**：
  1. 搭建 `NavigationSplitView` 7 视图主窗口框架与 `MenuBarExtra(.window)` 顶部菜单栏快捷面板。
  2. 建立 `Localizable.xcstrings` 多语言词典（完整支持 `zh-Hans` / `en`）及设置内三态切换控制器。
  3. 实现启动时 **Full Disk Access (FDA)** 探测与一步直达系统设置的透明引导卡片。
- **硬性验收标准（Acceptance Criteria）**：
  - [ ] `swift build` 编译通过；中英文切换可即时驱动界面文案刷新，未授权 FDA 时明确提示覆盖范围缺口。

### ISSUE-05：[App/RadarUI] 全盘空间地图（Canvas Treemap + AppKit `NSOutlineView` 四时间列 + Quick Look）
- **阶段 / 优先级**：`phase:0-insight` | `priority:P0`
- **关联能力**：立项方案 §4.1；原型全盘空间地图
- **前置依赖 (`Blocked By`)**：`ISSUE-03`, `ISSUE-04`
- **文件归属范围 (`Owned Paths`)**：`Sources/SpaceGuardApp/Views/Radar/**`
- **核心任务内容**：
  1. 洁净室实现 SwiftUI `Canvas` 交互式 Treemap 面积图（支持点击选中、双击下钻与面包屑回退）。
  2. 桥接 AppKit `NSOutlineView` 展示虚拟化目录树与四时间分列（`created` / `modified` / `accessed` / `firstSeen`）+ 双口径大小列。
  3. 集成右侧证据检视器与 `QLPreviewPanel` Quick Look 只读预览。
- **硬性验收标准（Acceptance Criteria）**：
  - [ ] Treemap 布局计算具完整单测覆盖；`NSOutlineView` 桥接支持大目录树流畅展开与 Quick Look 触发。

### ISSUE-06：[Growth/Diff] 历史目录快照 Diff、近期新增文件与总览仪表盘（只读洞察闭环验收）
- **阶段 / 优先级**：`phase:0-insight` | `priority:P0`
- **关联能力**：立项方案 §3.2, §4.2
- **前置依赖 (`Blocked By`)**：`ISSUE-02`, `ISSUE-03`, `ISSUE-04`
- **文件归属范围 (`Owned Paths`)**：`Sources/SpaceGuardApp/Views/Overview/**`, `Sources/SpaceGuardApp/Views/Growth/**`
- **核心任务内容**：
  1. 实现 `DirectorySnapshot` 跨时间窗口（`1h` / `24h` / `7d` / `30d`）净增长 `Delta` 计算与排行。
  2. 实现「近期新增文件」视图（区分 `firstSeenAt`、`birthtime` 与 Spotlight `kMDItemDateAdded`）。
  3. 完成总览仪表盘（四口径容量拆解、近期暴涨 Top 5、禁止放置无脑“一键清理”）。
- **硬性验收标准（Acceptance Criteria）**：
  - [ ] 单元测试验证快照 Diff 准确识别新增、膨胀与已移除目录，且总览无任何直接删除入口。

---

## 3. Phase 1（`phase:1-clean`）：安全清理、AI/开发专项、OTA 与写入雷达（5 张卡，P0）

### ISSUE-07：[Deletion] 事务式安全删除引擎 (`SpaceGuardDeletion`)：R0–R4 门禁、`lstat` TOCTOU 复核与废纸篓撤销
- **阶段 / 优先级**：`phase:1-clean` | `priority:P0`
- **关联能力**：立项方案 §5.2 算法 7, §5.6
- **前置依赖 (`Blocked By`)**：`ISSUE-01`, `ISSUE-02`
- **文件归属范围 (`Owned Paths`)**：`Sources/SpaceGuardDeletion/**`, `Tests/SpaceGuardDeletionTests/**`
- **核心任务内容**：
  1. 实现 `DeletionActor`：底层强制拒收 `R0`/`R4` 及命中 `HardcodedDenylist` 的目标。
  2. 执行前逐项调用 `lstat` 复核 `(volumeID, fileID, fileType, logicalSize, modifiedAt)`，防止扫描后被替换为符号链接或新文件（TOCTOU）。
  3. 调用 `FileManager.trashItem` 移入废纸篓，记录 `Operation` / `OperationItem`，实测卷容量前后差值并实现**冲突安全撤销**（原路径已有新文件时不覆盖）。
- **硬性验收标准（Acceptance Criteria）**：
  - [ ] 集成测试 100% 覆盖：R0/R4 拒收、TOCTOU 文件/符号链接替换跳过、单项失败不影响事务状态、撤销冲突不覆盖原文件。

### ISSUE-08：[Rules/DevAI] 声明式多语言规则引擎、动态工程发现、Rust 指纹清理与 Agent Git Worktree 状态门禁
- **阶段 / 优先级**：`phase:1-clean` | `priority:P0`
- **关联能力**：立项方案 §4.3, §5.2 算法 5
- **前置依赖 (`Blocked By`)**：`ISSUE-01`, `ISSUE-03`
- **文件归属范围 (`Owned Paths`)**：`Sources/SpaceGuardRules/Engine/**`, `Rules/built-in-rules.json`, `Tests/SpaceGuardRulesTests/**`
- **核心任务内容**：
  1. 实现 JSON 多语言规则解析与动态工程发现（按 `Cargo.toml`、`package.json`、`.git` 等标志文件发现任意位置工程，不写死路径）。
  2. 实现 Rust `target/` `.fingerprint` 按天数（默认 14 天）精细清理策略与活跃 `cargo`/`rustc` 进程避让。
  3. 实现 Agent Git Worktree 巡检（`git worktree list` + `git -C <path> status --porcelain`），**含未提交修改强制升为 R3 警告并禁止默认选中**。
- **硬性验收标准（Acceptance Criteria）**：
  - [ ] 构造临时 Git Worktree 与 Rust `target/` 夹具测试通过：脏 Worktree 自动升 R3、过期指纹精确筛选、微信目录严格拆分缓存与数据库。

### ISSUE-09：[Rules/OTA] 线上签名策略热更链路（Ed25519 验签、Denylist 冲突拦截、免重启生效与一键回滚）
- **阶段 / 优先级**：`phase:1-clean` | `priority:P0`
- **关联能力**：立项方案 §4.3 线上策略热更新机制
- **前置依赖 (`Blocked By`)**：`ISSUE-01`, `ISSUE-02`, `ISSUE-08`
- **文件归属范围 (`Owned Paths`)**：`Sources/SpaceGuardRules/OTA/**`, `Tests/SpaceGuardRulesTests/OTATests.swift`
- **核心任务内容**：
  1. 实现 `OTAManagerActor`：拉取 `manifest.json` + `rules.json` + `.sig`，使用 `CryptoKit` 校验 Ed25519 公钥签名。
  2. 实现 Denylist 静态冲突扫描（越界规则整包拒收）与强制 `defaultSelected = false` 覆写。
  3. 实现四层优先级合并（Denylist > 本地沉淀 > 签名 OTA > 出厂内置）、原子免重启替换及一键回滚至上一版本。
- **硬性验收标准（Acceptance Criteria）**：
  - [ ] 单元测试验证：篡改签名字节被拒收、含 `/System` 或 `~/.ssh` 规则包被拒收、热更后回滚状态完整还原。

### ISSUE-10：[Radar/Live] 全天候 `FSEvents` 增量追踪与 `libproc` 突发写入进程链反查
- **阶段 / 优先级**：`phase:1-clean` | `priority:P0`
- **关联能力**：立项方案 §4.2, §5.2 算法 3
- **前置依赖 (`Blocked By`)**：`ISSUE-01`, `ISSUE-02`, `ISSUE-04`
- **文件归属范围 (`Owned Paths`)**：`Sources/SpaceGuardRadar/**`, `Tests/SpaceGuardRadarTests/**`
- **核心任务内容**：
  1. 将 CoreServices `FSEventStreamCreate` 封装为 Swift 6 `AsyncStream`，持久化 `lastEventID`，事件溢出时自动降级局部重扫。
  2. 实现滑动窗口目录增量聚合，超过突发阈值（默认 200 MB）时调用 Darwin `libproc`（`proc_listallpids` + `PROC_PIDFDVNODEPATHINFO`）匹配持柄进程并回溯 `ppid` 父进程链。
  3. 联动菜单栏脉冲指示与原生系统通知（支持一键暂停/恢复）。
- **硬性验收标准（Acceptance Criteria）**：
  - [ ] 集成测试验证在临时目录快速写入测试文件可触发 `FSEvents` 滑动窗口聚合与 `BurstWriteEvent` 落盘，且无进程泄露。

### ISSUE-11：[App/CleanUI & Companion] 缓存/AI 专项清理界面、事务撤销中心与 SpaceGuard ↔ PhotoHarbor 双向联动
- **阶段 / 优先级**：`phase:1-clean` | `priority:P0`
- **关联能力**：立项方案 §4.3, §4.8
- **前置依赖 (`Blocked By`)**：`ISSUE-04`, `ISSUE-07`, `ISSUE-08`, `ISSUE-09`
- **文件归属范围 (`Owned Paths`)**：`Sources/SpaceGuardApp/Views/Clean/**`, `Sources/SpaceGuardApp/Views/Ops/**`, `Sources/SpaceGuardApp/Companion/**`
- **核心任务内容**：
  1. 实现「缓存与 AI/开发」视图（分类筛选、Rust 模式切换、OTA 状态条与热更管理/回滚 UI、底部浮动选择条与 Manifest 抽屉）。
  2. 实现「操作日志与撤销中心」界面，展示预估 vs 实测释放空间及一键撤销。
  3. 注册 `spaceguard://` URL Scheme 并实现 `photoharbor://` 跳转、`NSWorkspace` 安装态探测与未安装引导卡片降级。
- **硬性验收标准（Acceptance Criteria）**：
  - [ ] URL Scheme 解析与构建具备完整单元测试；UI 可完成从勾选 → Manifest 预览 → 移入废纸篓 → 撤销全链路。

---

## 4. Phase 2（`phase:2-uninstall`）：软件完整卸载与残留扫描（3 张卡，P1）

### ISSUE-12：[Uninstaller/Graph] 多信号应用身份建模与反向共享冲突阻断图
- **阶段 / 优先级**：`phase:2-uninstall` | `priority:P1`
- **关联能力**：立项方案 §4.4, §5.2 算法 4
- **前置依赖 (`Blocked By`)**：`ISSUE-01`, `ISSUE-02`, `ISSUE-03`
- **文件归属范围 (`Owned Paths`)**：`Sources/SpaceGuardUninstaller/Graph/**`, `Tests/SpaceGuardUninstallerTests/**`
- **核心任务内容**：
  1. 解析 `.app/Contents/Info.plist`、Security 代码签名（Team ID / Entitlements）、容器 `MCMMetadataIdentifier` 与 `/var/db/receipts` / `pkgutil`。
  2. 构建有向归属图 `OwnershipEdge` 与 `GroupID/TeamID -> [AppIdentity]` 反向共享索引，检测到第二个已安装独立应用共用时强制阻断勾选。
- **硬性验收标准（Acceptance Criteria）**：
  - [ ] 夹具测试构造“同 Bundle ID 第二副本”与“共享 App Group 应用”，验证共享目录被自动阻断清理。

### ISSUE-13：[Uninstaller/Leftovers] 废纸篓 Sentinel 实时捕获、残留四级置信度判定与 CLI 工具链白名单保护
- **阶段 / 优先级**：`phase:2-uninstall` | `priority:P1`
- **关联能力**：立项方案 §4.5
- **前置依赖 (`Blocked By`)**：`ISSUE-10`, `ISSUE-12`
- **文件归属范围 (`Owned Paths`)**：`Sources/SpaceGuardUninstaller/Leftovers/**`
- **核心任务内容**：
  1. 监听 `~/.Trash` 捕获用户手动删除的 `.app` 身份并写入历史账本。
  2. 实现负向证据校验（排除运行进程、Spotlight 同 Bundle 应用及内置 Homebrew/Rustup/Node 等 CLI 白名单），输出高置信/可能/无法判断/受保护四级分类。
- **硬性验收标准（Acceptance Criteria）**：
  - [ ] 单元测试验证 `~/.cargo`、`~/.rustup` 等 CLI 目录不会被误判为软件残留。

### ISSUE-14：[App/UninstallUI] 软件完整卸载界面与残留治理界面
- **阶段 / 优先级**：`phase:2-uninstall` | `priority:P1`
- **关联能力**：立项方案 §4.4, §4.5
- **前置依赖 (`Blocked By`)**：`ISSUE-04`, `ISSUE-07`, `ISSUE-12`, `ISSUE-13`
- **文件归属范围 (`Owned Paths`)**：`Sources/SpaceGuardApp/Views/Uninstall/**`, `Sources/SpaceGuardApp/Views/Leftovers/**`
- **核心任务内容**：
  1. 实现「软件完整卸载」双栏视图（分组展示服务文件、共享冲突横幅、运行进程退出与 `launchctl bootout` 提示、官方卸载器签名校验入口）。
  2. 实现「软件残留扫描」视图与一键加入忽略白名单功能。
- **硬性验收标准（Acceptance Criteria）**：
  - [ ] UI 与状态绑定编译通过；共享冲突项禁用勾选，所有卸载动作均走 `SpaceGuardDeletion` Manifest 事务。

---

## 5. Phase 3（`phase:3-dedupe-ai`）：精确重复与端内 AI Protocol v1（2 张卡，P1）

### ISSUE-15：[Dedupe] 精确重复文件四级流水线 (`SpaceGuardDedupe`) 与保留策略界面
- **阶段 / 优先级**：`phase:3-dedupe-ai` | `priority:P1`
- **关联能力**：立项方案 §4.6, §5.2 算法 6
- **前置依赖 (`Blocked By`)**：`ISSUE-01`, `ISSUE-03`, `ISSUE-07`, `ISSUE-11`
- **文件归属范围 (`Owned Paths`)**：`Sources/SpaceGuardDedupe/**`, `Sources/SpaceGuardApp/Views/Duplicates/**`, `Tests/SpaceGuardDedupeTests/**`
- **核心任务内容**：
  1. 实现四级去重流水线：特殊项/Dataless 排除 → Size 分桶 → `(volumeID, fileID)` 硬链接消重 → 首尾采样预哈希 → 完整 SHA-256（`CryptoKit`）。
  2. 实现重复组 UI（强制每组保留至少一项、支持目录优先级策略、上下文引导 PhotoHarbor 处理相似媒体）。
- **硬性验收标准（Acceptance Criteria）**：
  - [ ] 测试验证：硬链接不误报为重复、同名同大小不同内容文件被预哈希/完整哈希淘汰、每组必留一项。

### ISSUE-16：[AI/ProtocolV1] 可选自定义端内 AI 解释器 (`SpaceGuardAI`) 与规则自沉淀
- **阶段 / 优先级**：`phase:3-dedupe-ai` | `priority:P1`
- **关联能力**：立项方案 §4.7 Protocol v1
- **前置依赖 (`Blocked By`)**：`ISSUE-01`, `ISSUE-08`, `ISSUE-09`, `ISSUE-11`
- **文件归属范围 (`Owned Paths`)**：`Sources/SpaceGuardAI/**`, `Sources/SpaceGuardApp/Views/AI/**`, `Tests/SpaceGuardAITests/**`
- **核心任务内容**：
  1. 实现 Protocol v1 Request Envelope 构建器（`~` 脱敏、`fileContentsRead = false`、`locale` 同步）与 `Codable` 强校验 Response Schema 解析器。
  2. 支持 `off | local (Ollama/LM Studio) | remote (OpenAI 兼容 + macOS Keychain)` 配置页与连通性测试。
  3. 落地**风险只升不降**客户端覆写门禁，及一键将分析结果沉淀为 `Layer 1` 本地 JSON 规则（`defaultSelected = false`）。
- **硬性验收标准（Acceptance Criteria）**：
  - [ ] 单元测试验证：Mock AI 返回 R0 时若命中 Denylist/脏 Worktree 仍被客户端强制升为 R4/R3；非法 JSON 响应安全报错不崩溃。

---

## 6. Phase 4（`phase:4-advanced`）：性能调优与系统级扩展（2 张卡，P2）

### ISSUE-17：[Scanner/Perf] Apple Silicon 实机基准测试与 Darwin `getattrlistbulk` 多线程并发扫盘升级
- **阶段 / 优先级**：`phase:4-advanced` | `priority:P2`
- **关联能力**：立项方案 §5.2 算法 1
- **前置依赖 (`Blocked By`)**：`ISSUE-03`, `ISSUE-06`
- **文件归属范围 (`Owned Paths`)**：`Sources/SpaceGuardScanner/Bulk/**`, `Tests/SpaceGuardScannerTests/BenchmarkTests.swift`
- **核心任务内容**：
  1. 在真实 M 系列 Mac 上建立 `URLResourceKey` 扫盘基线，对比实现基于 Darwin `getattrlistbulk` + 有界 `TaskGroup` 并发引擎。
  2. 保持与 P0 扫描结果（物理块、硬链接、Dataless、权限缺口）100% 口径一致。
- **硬性验收标准（Acceptance Criteria）**：
  - [ ] 同一夹具目录树下，`getattrlistbulk` 引擎产出与 P0 引擎的节点数、物理占用总额完全一致，附带实机基准对比记录。

### ISSUE-18：[System/XPC & NLSQL] 最小白名单 XPC Helper 与自然语言转只读 SQL 筛选
- **阶段 / 优先级**：`phase:4-advanced` | `priority:P2`
- **关联能力**：立项方案 §7 P4
- **前置依赖 (`Blocked By`)**：`ISSUE-02`, `ISSUE-07`, `ISSUE-16`
- **文件归属范围 (`Owned Paths`)**：`Sources/SpaceGuardXPC/**`, `Sources/SpaceGuardAI/NLQuery/**`
- **核心任务内容**：
  1. 实现签名校验的最小白名单 `SMAppService` XPC Helper，仅开放受限系统域缓存与 `tmutil listlocalsnapshots` 只读/官方清理入口，严禁暴露任意 root 删除接口。
  2. 基于 Protocol v1 实现自然语言转**只读** SQL `SELECT` 筛选器（AST/关键字白名单校验，禁止写语句）。
- **硬性验收标准（Acceptance Criteria）**：
  - [ ] 安全单测验证 XPC 拒绝未授权调用与非白名单路径；NL-to-SQL 校验器拦截所有 `DELETE`/`DROP`/`UPDATE` 注入。
