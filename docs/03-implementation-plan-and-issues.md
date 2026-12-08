# SpaceGuard — 工程实施拆分计划与 GitHub Issue 任务卡片清单

> 本文将 [立项方案](./01-SpaceGuard-立项方案.md) 与 [架构契约](./02-architecture-and-contracts.md) 对齐到 GitHub 的 **23 张工程任务卡**（#1–#18、#20–#24）。#19 是 #1 的 PR，不是任务卡。实时状态以 [GitHub Issues](https://github.com/Lorwy/SpaceGuard/issues) 为准。

## 1. 并行开发与验收

- **按依赖解锁，不按整个 Phase 解锁**：仅当前置 Issue 的交付均合入主分支后，才将该卡解锁为 `status:ready`。#2 先交付扫描、文件节点、目录快照三张表；清理事务、规则版本、写入事件及应用归属账本由 #20 补齐。
- **最小共享文件接线串行**：按各卡的 `Owned Paths` 开发。仅卡面明确允许时，才可编辑 `Package.swift`，且只做对应 target、测试或资源的最小接线；其他模块无需触动。多个 Agent 同时需要接线时先协调串行，接线前基于最新主分支核对，不覆盖他人的接线。
- **只读能力先交付**：#7 做授权、清单与只读预检，不执行文件操作；#21 在确认、实时复核及受保护路径门禁通过后经系统废纸篓适配执行，并记录结果。测试仅用合成夹具 / 注入适配器，不清理真实个人数据，不扩大权限或改系统配置。#24 默认关闭，仅限白名单只读查询，不提供清理入口。
- **独立可验证**：每卡按验收标准实跑本地门禁；UI、权限与真实系统动作无法由安全夹具覆盖时单列人工验证，不把未验证项写成通过。

```mermaid
flowchart TD
    subgraph P0["Phase 0：只读全盘洞察底座"]
        I01["#1 Core 契约"]
        I02["#2 扫描存储"]
        I03["#3 只读扫描"]
        I04["#4 App 壳层"]
        I05["#5 空间地图"]
        I06["#6 增长 Diff"]
    end
    subgraph P1["Phase 1：安全清理、规则与写入雷达"]
        I07["#7 删除预检"]
        I08["#8 规则引擎"]
        I09["#9 OTA"]
        I10["#10 写入雷达"]
        I11["#11 清理界面"]
        I20["#20 功能账本"]
        I21["#21 废纸篓执行"]
        I22["#22 工程发现"]
        I23["#23 PhotoHarbor 联动"]
    end
    subgraph P2["Phase 2：软件完整卸载与残留扫描"]
        I12["#12 归属图"]
        I13["#13 残留扫描"]
        I14["#14 卸载界面"]
    end
    subgraph P3["Phase 3：精确重复与端内 AI"]
        I15["#15 只读去重"]
        I16["#16 AI 解释"]
    end
    subgraph P4["Phase 4：性能调优与系统级扩展"]
        I17["#17 扫描性能"]
        I18["#18 只读查询"]
        I24["#24 只读 XPC"]
    end
    I01 --> I02
    I01 & I02 --> I03
    I01 --> I04
    I03 & I04 --> I05
    I02 & I03 & I04 --> I06
    I01 --> I07
    I01 --> I08
    I01 & I08 & I20 --> I09
    I03 & I04 & I20 --> I10
    I04 & I07 & I08 & I09 & I21 --> I11
    I01 & I03 & I20 --> I12
    I10 & I12 --> I13
    I04 & I12 & I13 & I21 --> I14
    I03 & I04 --> I15
    I03 & I04 & I08 --> I16
    I03 --> I17
    I02 & I16 --> I18
    I02 --> I20
    I07 & I20 --> I21
    I03 & I08 --> I22
    I04 --> I23
    I01 & I02 --> I24
```

## 2. Phase 0（只读全盘洞察底座，6 张）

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

### ISSUE-02：[Storage] SQLite WAL、迁移骨架与扫描快照（三张核心表）
- **阶段 / 优先级**：`phase:0-insight` | `priority:P0`
- **关联能力**：立项方案 §5.3；架构契约 §1
- **前置依赖 (`Blocked By`)**：`ISSUE-01`
- **文件归属范围 (`Owned Paths`)**：`Sources/SpaceGuardStorage/**`、`Tests/SpaceGuardStorageTests/**`；共享 `Package.swift` 仅允许注册 `SpaceGuardStorageTests`，不动 Core 或 CI。

#### 交付
- SQLite3 C API + Swift 6 `StorageActor`；建立版本迁移和真实磁盘 WAL。首卡只交付 `Scan`、`FileNode`、`DirectorySnapshot`，不要等待应用归属或操作账本。[ISSUE-20](https://github.com/Lorwy/SpaceGuard/issues/20) 接续其余七张表。SQLite3 直接使用系统模块，不新增第三方依赖。
- 批量写入须在事务内完成；索引生命周期、DirectorySnapshot 的定向压缩/清空不误删扫描记录；量纲与 Core 保持一致。

#### 验收
- 临时磁盘 DB 验证初次创建、重复打开、失败完整回滚和未知未来版本拒启；多连接验证 WAL 并发读写；验证批插原子性、64 位身份无损和快照清理只影响目标范围，记录可复现的批写基线。不得扫描真实个人目录。

### ISSUE-03：[Scanner/Base] 全盘只读扫盘引擎 (`SpaceGuardScanner`)、APFS 物理块/硬链接去重与 TN3150 云占位防护
- **阶段 / 优先级**：`phase:0-insight` | `priority:P0`
- **关联能力**：立项方案 §4.1, §5.2 算法 1 & 2
- **前置依赖 (`Blocked By`)**：`ISSUE-01`, `ISSUE-02`
- **文件归属范围 (`Owned Paths`)**：`Sources/SpaceGuardScanner/**`、`Tests/SpaceGuardScannerTests/**`；如 target 不存在，`Package.swift` 只注册 ScannerTests。
- **核心任务内容**：
  1. 实现基于 `FileManager.contentsOfDirectory(at:includingPropertiesForKeys:)` 的只读扫描 `ScannerActor`（支持取消、暂停与权限缺口计数 `inaccessibleCount`）。
  2. 严格实现 `st_blocks * 512` 物理占用计算、`(volumeID, fileID)` 硬链接去重集合、APFS Clone 保守标记，以及符号链接不越界保护。
  3. 落地 Apple TN3150：`SF_DATALESS` 检测与扫描线程 `setiopolicy_np(..., IOPOL_MATERIALIZE_DATALESS_FILES_OFF)` 禁止隐式下载实体化。
- **硬性验收标准（Acceptance Criteria）**：
  - [ ] 夹具测试验证：硬链接不重复累加、越界符号链接不递归、稀疏文件逻辑与分配大小分离、外接卷不可读时优雅记录权限缺口。

#### 只读验收补边界
- 扫描输出区分权限缺口、云占位状态未知、外接卷边界与真实零占用；不跟随符号链接，不默认跨卷。流式中止、暂停、继续及局部重扫输出明确覆盖范围，不把丢失记录当作目录删除。
- 不打开未经确认已本地驻留的文件内容；Dataless 禁止实体化的线程策略覆盖整个同步 I/O 区间，不能跨 `await` 假定线程继承。只在合成目录或明确预备的测试卷验收。

### ISSUE-04：[App/Shell] macOS 原生主窗口骨架、`.xcstrings` 多语言体系、FDA 权限引导与只读菜单栏哨兵
- **阶段 / 优先级**：`phase:0-insight` | `priority:P0`
- **关联能力**：立项方案 §3.1, §5.1；架构契约 §6
- **前置依赖 (`Blocked By`)**：`ISSUE-01`
- **文件归属范围 (`Owned Paths`)**：`Sources/SpaceGuardApp/SpaceGuardApp.swift`、`Sources/SpaceGuardApp/App/**`、`Sources/SpaceGuardApp/Resources/**`、`Sources/SpaceGuardApp/MenuBar/**`、`Tests/SpaceGuardAppTests/ShellTests.swift`；`Package.swift` 仅登记 App 资源和缺失的 AppTests。
- **核心任务内容**：
  1. 搭建 `NavigationSplitView` 7 视图主窗口框架与 `MenuBarExtra(.window)` 顶部菜单栏快捷面板。
  2. 建立 `Localizable.xcstrings` 多语言词典（完整支持 `zh-Hans` / `en`）及设置内三态切换控制器。
  3. 实现启动时 **Full Disk Access (FDA)** 探测与一步直达系统设置的透明引导卡片。
- **硬性验收标准（Acceptance Criteria）**：
  - [ ] `swift build` 编译通过；中英文切换可即时驱动界面文案刷新，未授权 FDA 时明确提示覆盖范围缺口。

#### 解耦与验收
- 外壳、导航、菜单栏空态、语言和权限引导以注入状态验收，不依赖完整 SQLite 或扫描结果。未授权时展示不可用范围而非自动申请、自动改变安全设置或执行删除。

### ISSUE-05：[App/RadarUI] 全盘空间地图（Canvas Treemap + AppKit `NSOutlineView` 四时间列 + Quick Look）
- **阶段 / 优先级**：`phase:0-insight` | `priority:P0`
- **关联能力**：立项方案 §4.1；原型全盘空间地图
- **前置依赖 (`Blocked By`)**：`ISSUE-03`, `ISSUE-04`
- **文件归属范围 (`Owned Paths`)**：`Sources/SpaceGuardApp/Views/Radar/**`、`Tests/SpaceGuardAppTests/RadarLayoutTests.swift`；不新增另一个 App 测试 target。
- **核心任务内容**：
  1. 洁净室实现 SwiftUI `Canvas` 交互式 Treemap 面积图（支持点击选中、双击下钻与面包屑回退）。
  2. 桥接 AppKit `NSOutlineView` 展示虚拟化目录树与四时间分列（`created` / `modified` / `accessed` / `firstSeen`）+ 双口径大小列。
  3. 集成右侧证据检视器与 `QLPreviewPanel` Quick Look 只读预览。
- **硬性验收标准（Acceptance Criteria）**：
  - [ ] Treemap 布局计算具完整单测覆盖；`NSOutlineView` 桥接支持大目录树流畅展开与 Quick Look 触发。

#### 预览安全门禁
- Quick Look 只对 #3 已确认可访问且已本地驻留的文件开放；未知权限、云占位或解析未确认时只显示原因，不触发读取或下载。布局/选择/下钻由合成数据测试；实际可见性和大目录交互单列 MBP 验收，不宣称自动测试已验证窗口手感。

### ISSUE-06：[Growth/Diff] 历史目录快照 Diff、近期新增文件与总览仪表盘（只读洞察闭环验收）
- **阶段 / 优先级**：`phase:0-insight` | `priority:P0`
- **关联能力**：立项方案 §3.2, §4.2
- **前置依赖 (`Blocked By`)**：`ISSUE-02`, `ISSUE-03`, `ISSUE-04`
- **文件归属范围 (`Owned Paths`)**：`Sources/SpaceGuardApp/Views/Overview/**`、`Sources/SpaceGuardApp/Views/Growth/**`、`Tests/SpaceGuardAppTests/GrowthDiffTests.swift`。
- **核心任务内容**：
  1. 实现 `DirectorySnapshot` 跨时间窗口（`1h` / `24h` / `7d` / `30d`）净增长 `Delta` 计算与排行。
  2. 实现「近期新增文件」视图（区分 `firstSeenAt`、`birthtime` 与 Spotlight `kMDItemDateAdded`）。
  3. 完成总览仪表盘（四口径容量拆解、近期暴涨 Top 5、禁止放置无脑“一键清理”）。
- **硬性验收标准（Acceptance Criteria）**：
  - [ ] 单元测试验证快照 Diff 准确识别新增、膨胀与已移除目录，且总览无任何直接删除入口。

#### 数据口径验收
- 比较同卷且覆盖相同根目录的快照；权限缺口、未扫描或事件丢失标为未知，不误报目录被删除、空间降至零。时间边界与首见/创建明确区分，总览不提供直接执行清理的入口。

## 3. Phase 1（安全清理、规则与写入雷达，9 张）

### ISSUE-07：[Deletion/Preflight] 不可变清单、风险确认与只读执行前校验
- **阶段 / 优先级**：`phase:1-clean` | `priority:P0`
- **关联能力**：立项方案 §5.2 算法 7, §5.6
- **前置依赖 (`Blocked By`)**：`ISSUE-01`
- **文件归属范围 (`Owned Paths`)**：`Sources/SpaceGuardDeletion/Preflight/**`、`Sources/SpaceGuardDeletion/Authorization/**`、`Tests/SpaceGuardDeletionTests/PreflightTests.swift`；仅缺失时在 `Package.swift` 注册 DeletionTests。

#### 交付
- 将候选转为不可变清单，仅绑定已选条目的身份和观测快照，按 R0–R4 与硬红线拒绝。R2 明确确认、R3 额外确认，授权须绑定清单与条目；默认不选不确定项。
- 区分静态预检、可由执行器提供的实时核验以及实际副作用。条目不在清单、标识重复、受保护子树相交、卷或真实路径和身份不能确认时应拒绝。清单发生变化后重新确认。
- 本卡不调用废纸篓、不改磁盘内容、不提权；真实适配器与撤销由 [ISSUE-21](https://github.com/Lorwy/SpaceGuard/issues/21) 负责。

#### 验收
- 仅用合成夹具验证风险门禁、清单身份绑定、不可确认路径、观测变化、取消/过期和拒绝副作用；保留完备单测证据。

### ISSUE-08：[Rules/Engine] 声明式规则解析、候选分类与保护合并
- **阶段 / 优先级**：`phase:1-clean` | `priority:P0`
- **关联能力**：立项方案 §4.3, §5.2 算法 5
- **前置依赖 (`Blocked By`)**：`ISSUE-01`
- **文件归属范围 (`Owned Paths`)**：`Sources/SpaceGuardRules/Engine/**`（不含 `Discovery/**`）、`Rules/built-in-rules.json`、`Tests/SpaceGuardRulesTests/RuleEngineTests.swift`；仅必要时在 `Package.swift` 注册 RulesTests。

#### 交付
- 完成受限的规则解析、声明式匹配、风险/证据输出；接收扫描器的结构化路径与覆盖记录，不通过规则执行命令、访问外部 URL 或触发删除。
- 命中硬红线不降级；规则覆盖范围、权限或文件驻留无法确认时不自动选中。内置规则须严格分开缓存与用户数据，不以名字相像作为安全证明。
- 动态工程发现、Rust 候选、活跃进程避让与 Worktree 证据拆到 [ISSUE-22](https://github.com/Lorwy/SpaceGuard/issues/22)。本卡的规则契约先供 #9 OTA 使用。

#### 验收
- 合成目录与规则夹具验证合法配置、无效配置拒绝、保护优先级、同名路径/独立分类、范围不确定和缓存/用户数据区分；不得扫描真实用户内容。

### ISSUE-09：[Rules/OTA] 线上签名策略热更链路（Ed25519 验签、Denylist 冲突拦截、免重启生效与一键回滚）
- **阶段 / 优先级**：`phase:1-clean` | `priority:P0`
- **关联能力**：立项方案 §4.3 线上策略热更新机制
- **前置依赖 (`Blocked By`)**：`ISSUE-01`, `ISSUE-08`, `ISSUE-20`
- **文件归属范围 (`Owned Paths`)**：`Sources/SpaceGuardRules/OTA/**`、`Tests/SpaceGuardRulesTests/OTATests.swift`；复用 #8 的 RulesTests target。
- **核心任务内容**：
  1. 实现 `OTAManagerActor`：拉取 `manifest.json` + `rules.json` + `.sig`，使用 `CryptoKit` 校验 Ed25519 公钥签名。
  2. 实现 Denylist 静态冲突扫描（越界规则整包拒收）与强制 `defaultSelected = false` 覆写。
  3. 实现四层优先级合并（Denylist > 本地沉淀 > 签名 OTA > 出厂内置）、原子免重启替换及一键回滚至上一版本。
- **硬性验收标准（Acceptance Criteria）**：
  - [ ] 单元测试验证：篡改签名字节被拒收、含 `/System` 或 `~/.ssh` 规则包被拒收、热更后回滚状态完整还原。

#### 恢复与安全验收
- 签名应绑定实际分发的版本与规则内容；无效、过期或无法验证的下载不覆盖当前配置。静态不确定规则应拒绝，实际匹配时仍再执行硬红线检查；OTA 不执行命令。
- 依赖 #8 的规则解析和 #20 的版本账本，不等 #22 工程发现。验证真实回滚恢复上一版有效配置。

### ISSUE-10：[Radar/Live] 全天候 `FSEvents` 增量追踪与 `libproc` 突发写入进程链反查
- **阶段 / 优先级**：`phase:1-clean` | `priority:P0`
- **关联能力**：立项方案 §4.2, §5.2 算法 3
- **前置依赖 (`Blocked By`)**：`ISSUE-03`, `ISSUE-04`, `ISSUE-20`
- **文件归属范围 (`Owned Paths`)**：`Sources/SpaceGuardRadar/**`、`Tests/SpaceGuardRadarTests/**`、`Sources/SpaceGuardApp/MenuBar/RadarPulse.swift`（菜单栏连接只限雷达适配）；`Package.swift` 只登记 RadarTests。现有菜单入口若需额外联动先报备。
- **核心任务内容**：
  1. 将 CoreServices `FSEventStreamCreate` 封装为 Swift 6 `AsyncStream`，持久化 `lastEventID`，事件溢出时自动降级局部重扫。
  2. 实现滑动窗口目录增量聚合，超过突发阈值（默认 200 MB）时调用 Darwin `libproc`（`proc_listallpids` + `PROC_PIDFDVNODEPATHINFO`）匹配持柄进程并回溯 `ppid` 父进程链。
  3. 联动菜单栏脉冲指示与原生系统通知（支持一键暂停/恢复）。
- **硬性验收标准（Acceptance Criteria）**：
  - [ ] 集成测试验证在临时目录快速写入测试文件可触发 `FSEvents` 滑动窗口聚合与 `BurstWriteEvent` 落盘，且无进程泄露。

#### 增量一致性
- 按 #3 的局部重扫契约处理事件丢失/溢出、重启和卷中断；未核实的变化标为未知，不能从间隔推断已删除文件。归因保留证据级别或未知，不因探测不足提权或上传进程数据。

### ISSUE-11：[App/CleanUI] 候选清理、事务预览与撤销中心
- **阶段 / 优先级**：`phase:1-clean` | `priority:P0`
- **关联能力**：立项方案 §4.3, §4.8
- **前置依赖 (`Blocked By`)**：`ISSUE-04`, `ISSUE-07`, `ISSUE-08`, `ISSUE-09`, `ISSUE-21`
- **文件归属范围 (`Owned Paths`)**：`Sources/SpaceGuardApp/Views/Clean/**`、`Sources/SpaceGuardApp/Views/Ops/**`、`Tests/SpaceGuardAppTests/CleanFlowTests.swift`。

#### 交付
- 清理视图提供规则类别、风险状态、禁选原因、OTA 版本显示及回滚入口；开发工程/Worktree 候选在 #22 就绪后通过已约定接口接入，缺失时显示未启用，不阻塞通用清理视图。
- 事务中心从候选→预览不可变清单→明确确认→执行结果→撤销；只消费 #7 和 #21 的安全接口，不自行访问文件系统。估算空间和实测卷容量变化分别展示，未知不显示为 0。
- PhotoHarbor 协同独立在 [ISSUE-23](https://github.com/Lorwy/SpaceGuard/issues/23)，不挡本卡。

#### 验收
- 注入数据从风险禁选、用户取消、部分失败至不覆盖撤销跑完整 UI 状态；不对真实个人文件执行删除。

### ISSUE-20：[Storage/FeatureSchema] 功能账本迁移：清理事务、规则版本、文件事件与应用归属
- **阶段 / 优先级**：`phase:1-clean` | `priority:P0`
- **前置依赖 (`Blocked By`)**：`ISSUE-02`
- **文件归属范围 (`Owned Paths`)**：`Sources/SpaceGuardStorage/Migrations/**`、`Sources/SpaceGuardStorage/Repositories/**`、`Tests/SpaceGuardStorageTests/FeatureSchemaTests.swift`

#### 交付与验收
- 以 #2 的迁移骨架为基础，补 `AppIdentity`、`OwnershipEdge`、`CleanupRule`、`RulePackVersion`、`Operation`、`OperationItem`、`FileEvent` 这七张核心表；`BurstWriteEvent` 是 `FileEvent` 内可区分的事件类型，不再另建核心表。两张卡合计十张核心表，索引不计为表。
- 交付类型化持久化接口和必要索引、唯一约束。不写卸载判断、风险分级、事件采集或真正执行清理。
- 安全验收：临时磁盘数据库从 #2 版本升级，旧扫描和快照数据不变；重复打开幂等；故障事务完整回滚；事件类型、时间窗口和真实写入进程的未知值可区分；操作清单与明细原子持久化。

### ISSUE-21：[Deletion/Execution] 废纸篓执行、部分失败记账与不覆盖撤销
- **阶段 / 优先级**：`phase:1-clean` | `priority:P0`
- **前置依赖 (`Blocked By`)**：`ISSUE-07`, `ISSUE-20`
- **文件归属范围 (`Owned Paths`)**：`Sources/SpaceGuardDeletion/Execution/**`、`Sources/SpaceGuardDeletion/Undo/**`、`Tests/SpaceGuardDeletionTests/ExecutionTests.swift`

#### 交付与验收
- 在 #7 的已确认清单下实现非提权的废纸篓执行与撤销适配器。每项提交前独立复核实际路径、卷、身份、类型、大小及修改时间；身份或安全边界不可证明则跳过，不执行。
- 持久记录已执行、跳过和失败的明细，单项失败不掩盖其它结果；撤销前确认目的位置，冲突不覆盖。估算释放量与实测卷变化分开，不能测量时记未知。
- 默认测试用临时合成目录和注入适配器，覆盖同一清单重试、取消、部分失败、撤销冲突及断点恢复；真实系统废纸篓的人工验证另列，禁止上来操作个人文件、自动清空废纸篓、提权或绕过 TCC。

### ISSUE-22：[Rules/DevDiscovery] 工程发现、Rust 候选与 Git Worktree 安全证据
- **阶段 / 优先级**：`phase:1-clean` | `priority:P0`
- **前置依赖 (`Blocked By`)**：`ISSUE-03`, `ISSUE-08`
- **文件归属范围 (`Owned Paths`)**：`Sources/SpaceGuardRules/Engine/Discovery/**`、`Tests/SpaceGuardRulesTests/DevDiscoveryTests.swift`

#### 交付与验收
- 只读以 `Cargo.toml`、`package.json`、`.git` 等标志发现工程与工作树，范围以扫描覆盖证据为准；避免固定业务路径。老旧 Rust 指纹仅是候选信号，不把时间或指纹目录大小当作整个构建产物可回收证明。
- 活跃构建不操作；工作区有改动至少 R3 且不得默认选中；状态未知、权限缺失或检测失败时保守处理，不直接操作工作树或文件。
- 临时夹具验证过期候选、活跃构建、脏工作树、无法探测、多个根目录，以及不读取或上传真实工程内容。独立于 OTA 实现。

### ISSUE-23：[App/Companion] SpaceGuard 与 PhotoHarbor 双向跳转和未安装降级
- **阶段 / 优先级**：`phase:1-clean` | `priority:P1`
- **前置依赖 (`Blocked By`)**：`ISSUE-04`
- **文件归属范围 (`Owned Paths`)**：`Sources/SpaceGuardApp/Companion/**`、`Tests/SpaceGuardAppTests/CompanionTests.swift`；共享打包配置只限注册 SpaceGuard URL Scheme，实际路径确认后先报备

#### 交付与验收
- 单独实现双方 URL Scheme 的解析和构建、已安装状态和未安装降级；不作为清理界面、规则或撤销中心的前置条件。
- 接收跳转参数只用于导航与明确授权后的只读查看，不把路径参数当成操作授权，不自动开其他 App 或外部链接。
- 使用伪造但无真实数据的本地 fixture 验证合法入口、未知动作/格式、无授权时不处理、未安装降级。不覆盖真实用户配置。

## 4. Phase 2（软件完整卸载与残留扫描，3 张）

### ISSUE-12：[Uninstaller/Graph] 多信号应用身份建模与反向共享冲突阻断图
- **阶段 / 优先级**：`phase:2-uninstall` | `priority:P1`
- **关联能力**：立项方案 §4.4, §5.2 算法 4
- **前置依赖 (`Blocked By`)**：`ISSUE-01`, `ISSUE-03`, `ISSUE-20`
- **文件归属范围 (`Owned Paths`)**：`Sources/SpaceGuardUninstaller/Graph/**`、`Tests/SpaceGuardUninstallerTests/OwnershipGraphTests.swift`；缺失时 `Package.swift` 仅加 UninstallerTests。
- **核心任务内容**：
  1. 解析 `.app/Contents/Info.plist`、Security 代码签名（Team ID / Entitlements）、容器 `MCMMetadataIdentifier` 与 `/var/db/receipts` / `pkgutil`。
  2. 构建有向归属图 `OwnershipEdge` 与 `GroupID/TeamID -> [AppIdentity]` 反向共享索引，检测到第二个已安装独立应用共用时强制阻断勾选。
- **硬性验收标准（Acceptance Criteria）**：
  - [ ] 夹具测试构造“同 Bundle ID 第二副本”与“共享 App Group 应用”，验证共享目录被自动阻断清理。

#### 安全边界
- 本阶段只输出归属证据、共享冲突及未知态，不触发卸载、关闭真实进程或提权。夹具验证弱归属信号不当作独占，证据缺口不允许默认选中。

### ISSUE-13：[Uninstaller/Leftovers] 废纸篓 Sentinel 实时捕获、残留四级置信度判定与 CLI 工具链白名单保护
- **阶段 / 优先级**：`phase:2-uninstall` | `priority:P1`
- **关联能力**：立项方案 §4.5
- **前置依赖 (`Blocked By`)**：`ISSUE-10`, `ISSUE-12`
- **文件归属范围 (`Owned Paths`)**：`Sources/SpaceGuardUninstaller/Leftovers/**`、`Tests/SpaceGuardUninstallerTests/LeftoversTests.swift`；复用 #12 的目标。
- **核心任务内容**：
  1. 监听 `~/.Trash` 捕获用户手动删除的 `.app` 身份并写入历史账本。
  2. 实现负向证据校验（排除运行进程、Spotlight 同 Bundle 应用及内置 Homebrew/Rustup/Node 等 CLI 白名单），输出高置信/可能/无法判断/受保护四级分类。
- **硬性验收标准（Acceptance Criteria）**：
  - [ ] 单元测试验证 `~/.cargo`、`~/.rustup` 等 CLI 目录不会被误判为软件残留。

#### 安全边界
- 仅用临时或注入的废纸篓事件和 App 证据测试。无法识别或状态未知时不自动选中；不触碰真实废纸篓、工具链目录或用户运行进程。

### ISSUE-14：[App/UninstallUI] 软件完整卸载界面与残留治理界面
- **阶段 / 优先级**：`phase:2-uninstall` | `priority:P1`
- **关联能力**：立项方案 §4.4, §4.5
- **前置依赖 (`Blocked By`)**：`ISSUE-04`, `ISSUE-12`, `ISSUE-13`, `ISSUE-21`
- **文件归属范围 (`Owned Paths`)**：`Sources/SpaceGuardApp/Views/Uninstall/**`、`Sources/SpaceGuardApp/Views/Leftovers/**`、`Tests/SpaceGuardAppTests/UninstallUITests.swift`。
- **核心任务内容**：
  1. 实现「软件完整卸载」双栏视图（分组展示服务文件、共享冲突横幅、运行进程退出与 `launchctl bootout` 提示、官方卸载器签名校验入口）。
  2. 实现「软件残留扫描」视图与一键加入忽略白名单功能。
- **硬性验收标准（Acceptance Criteria）**：
  - [ ] UI 与状态绑定编译通过；共享冲突项禁用勾选，所有卸载动作均走 `SpaceGuardDeletion` Manifest 事务。

#### 安全门禁
- 持有共享冲突或归属未知的项禁选；退出进程、服务操作与官方卸载器只做明确提示和独立许可，回归用注入替身，禁止在自动测试里退出用户进程或启动外部卸载器。真正移入废纸篓必须经 #21。

## 5. Phase 3（精确重复与端内 AI，2 张）

### ISSUE-15：[Dedupe] 精确重复文件四级流水线 (`SpaceGuardDedupe`) 与保留策略界面
- **阶段 / 优先级**：`phase:3-dedupe-ai` | `priority:P1`
- **关联能力**：立项方案 §4.6, §5.2 算法 6
- **前置依赖 (`Blocked By`)**：`ISSUE-03`, `ISSUE-04`
- **文件归属范围 (`Owned Paths`)**：`Sources/SpaceGuardDedupe/**`、`Sources/SpaceGuardApp/Views/Duplicates/**`、`Tests/SpaceGuardDedupeTests/**`；缺失时 `Package.swift` 只登记 DedupeTests。
- **核心任务内容**：
  1. 实现四级去重流水线：特殊项/Dataless 排除 → Size 分桶 → `(volumeID, fileID)` 硬链接消重 → 首尾采样预哈希 → 完整 SHA-256（`CryptoKit`）。
  2. 实现重复组 UI（强制每组保留至少一项、支持目录优先级策略、上下文引导 PhotoHarbor 处理相似媒体）。
- **硬性验收标准（Acceptance Criteria）**：
  - [ ] 测试验证：硬链接不误报为重复、同名同大小不同内容文件被预哈希/完整哈希淘汰、每组必留一项。

#### 依赖与边界
- 本卡交付只读精确重复识别和保留策略界面，不等 #11 或 PhotoHarbor 联动；外链联动由 #23。任何后续真实移除必须接 #21，不以本卡筛选结果直接删除。
- 没有确认本地驻留、身份变化或权限未知的项不打开内容也不强制实体化。每组至少保留一项；夹具验证硬链接不误报、不同内容不合组、读取中身份变化则失效。

### ISSUE-16：[AI/ProtocolV1] 可选自定义端内 AI 解释器 (`SpaceGuardAI`) 与规则自沉淀
- **阶段 / 优先级**：`phase:3-dedupe-ai` | `priority:P1`
- **关联能力**：立项方案 §4.7 Protocol v1
- **前置依赖 (`Blocked By`)**：`ISSUE-03`, `ISSUE-04`, `ISSUE-08`
- **文件归属范围 (`Owned Paths`)**：`Sources/SpaceGuardAI/**`（不含 `NLQuery/**`）、`Sources/SpaceGuardApp/Views/AI/**`、`Tests/SpaceGuardAITests/**`；缺失时 `Package.swift` 只登记 AITests。
- **核心任务内容**：
  1. 实现 Protocol v1 Request Envelope 构建器（`~` 脱敏、`fileContentsRead = false`、`locale` 同步）与 `Codable` 强校验 Response Schema 解析器。
  2. 支持 `off | local (Ollama/LM Studio) | remote (OpenAI 兼容 + macOS Keychain)` 配置页与连通性测试。
  3. 落地**风险只升不降**客户端覆写门禁，及一键将分析结果沉淀为 `Layer 1` 本地 JSON 规则（`defaultSelected = false`）。
- **硬性验收标准（Acceptance Criteria）**：
  - [ ] 单元测试验证：Mock AI 返回 R0 时若命中 Denylist/脏 Worktree 仍被客户端强制升为 R4/R3；非法 JSON 响应安全报错不崩溃。

#### 验收边界
- 默认为关闭；可先用本地替身验字段脱敏和风险只升不降，不等 OTA 或主清理页。未经本人许可不读取文件内容、联网、发送用户路径或消耗真实 API；配置、诊断和回退把无配置、异常 JSON、超时分开。只读自然语言查询由 #18。

## 6. Phase 4（性能调优与系统级扩展，3 张）

### ISSUE-17：[Scanner/Perf] Apple Silicon 实机基准测试与 Darwin `getattrlistbulk` 多线程并发扫盘升级
- **阶段 / 优先级**：`phase:4-advanced` | `priority:P2`
- **关联能力**：立项方案 §5.2 算法 1
- **前置依赖 (`Blocked By`)**：`ISSUE-03`
- **文件归属范围 (`Owned Paths`)**：`Sources/SpaceGuardScanner/Bulk/**`, `Tests/SpaceGuardScannerTests/BenchmarkTests.swift`
- **核心任务内容**：
  1. 在真实 M 系列 Mac 上建立 `URLResourceKey` 扫盘基线，对比实现基于 Darwin `getattrlistbulk` + 有界 `TaskGroup` 并发引擎。
  2. 保持与 P0 扫描结果（物理块、硬链接、Dataless、权限缺口）100% 口径一致。
- **硬性验收标准（Acceptance Criteria）**：
  - [ ] 同一夹具目录树下，`getattrlistbulk` 引擎产出与 P0 引擎的节点数、物理占用总额完全一致，附带实机基准对比记录。

#### 依赖与验收目标
- 只依赖 #3 的基线口径，不待总览 UI。与同一台 MBP、同一合成夹具的 P0 扫描比较，不用真实个人文件；记录 OS/工具链、冷热条件、覆盖/头尾耗时及合成权限缺口，性能提升不改变安全边界。

### ISSUE-18：[AI/NLQuery] 可选的自然语言转只读筛选
- **阶段 / 优先级**：`phase:4-advanced` | `priority:P2`
- **关联能力**：立项方案 §7 P4
- **前置依赖 (`Blocked By`)**：`ISSUE-02`, `ISSUE-16`
- **文件归属范围 (`Owned Paths`)**：`Sources/SpaceGuardAI/NLQuery/**`、`Tests/SpaceGuardAITests/NLQueryTests.swift`；复用 #16 测试 target。

#### 交付
- 将自然语言经 Protocol v1 映射成结构化、限定字段/排序/行数的本地只读筛选；实际 DB 只能执行应用构造的受限参数化查询，不直接运行模型文本。默认关闭、未知请求报告不支持，不降级为任意 SQL。
- 不需要或请求 XPC、root 或 Full Disk Access，XPC 拆到 [ISSUE-24](https://github.com/Lorwy/SpaceGuard/issues/24)。

#### 验收
- 临时只读数据库验证合法筛选、非法/未知字段拒绝、有界分页/取消、权限缺口、无存储数据时安全空态；不联网、不访问实际用户目录或执行任何写语句。

### ISSUE-24：[System/XPC] 默认关闭的最小只读辅助入口和权限模型
- **阶段 / 优先级**：`phase:4-advanced` | `priority:P2`
- **前置依赖 (`Blocked By`)**：`ISSUE-01`, `ISSUE-02`
- **文件归属范围 (`Owned Paths`)**：`Sources/SpaceGuardXPC/**`、`Tests/SpaceGuardXPCTests/**`；SwiftPM 注册测试或产品须单独确认，不自动装载助手

#### 交付与验收
- 单独评审 XPC 服务及客户端签名身份、最小允许操作和权限/安装/撤销模型。第一步只开放有穷、明确白名单的只读状态接口（如本地快照列表）；无任意路径、命令、写入或 root 删除接口。
- 默认关闭。先注入替身验证未知客户端/操作、超时与缺失权限，不能因助手不可用影响只读扫盘和本地过滤。发布前另需批准和真实签名环境验收；官方系统清理入口另行立项，不包含在本卡。
