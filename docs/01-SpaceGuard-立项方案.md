# SpaceGuard：macOS 全磁盘洞察与可解释清理工具 — 产品与技术立项方案 v1.3

> **文档状态**：立项定稿版（v1.3）  
> **更新日期**：2026-12-08  
> **目标用户**：重度 AI Coding Agent 与软件工程开发者（个人自用优先，架构预留后续开源/分发合规边界）  
> **运行基线**：macOS 14.0+ (Sonoma) · Apple Silicon（M 系列芯片，arm64 原生优化）

---

## 第 1 章：立项背景、核心痛点与产品定位

### 1.1 AI 时代的磁盘失控痛点

在高频使用 **Codex、Claude Code、Antigravity、ChatGPT 桌面端（dot）、豆包、Qoder、dsh、WorkBuddy、Hermes** 等 AI Agent 与开发工具的日常工作流下，macOS 磁盘空间正面临与传统软件时代完全不同的失控模式：

1. **后台静默膨胀，不知文件落在哪里**：Agent 会在后台默默拉起编译任务、创建沙盒环境、安装依赖、写入日志或临时产物，目录分散在 `~/.codex/worktrees/`、`~/.claude/worktrees/`、`/private/var/folders/`、`/tmp`、各客户端的 `Application Support` / `Caches` 等隐藏路径中。刚清理出几十 GB，几天后空间又无声消失。
2. **并行 Git Worktree + Rust `target/` 等编译黑洞**：Git Worktree 虽然共享代码提交历史，但**绝不共享未跟踪的构建产物**。每次 Agent 并行开启新工作树并执行 `cargo build`、`npm install`、`swift build` 或创建 Python `venv`/`uv`，都会复制出动辄 10~30 GB 的独立 `target/`、`node_modules` 或虚拟环境。
3. **“看得见大目录，却不敢下手删”**：传统清理器只给一个模糊分类和“一键释放 XX GB”，既不说明文件属于谁、为什么存在，也不提示删除后是“重建耗时”还是“丢失登录态/未提交代码”。对开发者而言，盲目一键清理的风险远高于磁盘爆满本身。

### 1.2 产品定位与北极星指标

**产品定位**：**全磁盘文件账本 + AI/开发态空间雷达 + 可解释清理建议 + 事务式安全删除**。

**产品北极星**：
> **让硬盘上的每 1 GB 空间都能回答八个问题**：在哪里、是什么、属于谁、何时出现、是否仍被使用、为什么建议删、实际能释放多少、删错了如何恢复。

### 1.3 五条不可违背的安全铁律

1. **归属置信度 ≠ 可删除性**：确认某个目录属于微信或某个 AI 客户端，绝不代表可以删除其聊天数据库或认证凭证。
2. **很久没访问 ≠ 没用**：macOS 上 `atime` 可能缺失、被挂载选项关闭或被索引工具改写，不能把“久未访问”直接等同于垃圾。
3. **同名、同大小 ≠ 重复**：精确重复必须经过完整内容哈希验证，且硬链接必须先按 `inode` 去重。
4. **不存在对应 `.app` ≠ 一定是残留**：必须排除独立 CLI 工具（如 Homebrew/Rust 工具链）、共享组件、仍在运行的进程、启动项及其他应用的引用。
5. **文件大小之和 ≠ 实际释放空间**：APFS 克隆（Copy-on-Write）、硬链接、稀疏文件、云占位文件（Dataless）、APFS 本地快照和可清除空间（Purgeable Space）都会让逻辑叠加值与真实释放量产生巨大偏差。

---

## 第 2 章：竞品调研汇总与能力取舍

基于对商业软件（Nektony MacCleaner Pro 4、CleanDiskGo、CleanMyMac）与开源项目（腾讯柠檬清理等）的调研资料，现将核心机制与取舍决策汇总如下：

### 2.1 竞品核心能力与机制提炼

| 竞品 | 证据来源 | 核心可借鉴机制 | 不可照搬的局限 / 风险 |
| :--- | :--- | :--- | :--- |
| **Nektony MacCleaner Pro 4**<br>*(App Cleaner 10 / Disk Expert 6 / Duplicate File Finder 9)* | 安装包资源、二进制元数据与界面资源 | • **套件化共享索引**：把卸载、空间分析、重复文件做在统一底层索引之上。<br>• **完整服务文件覆盖**：覆盖 Caches、Support、Preferences/ByHost、Containers、Group Containers、LaunchAgents/Daemons、`/var/db/receipts`、`pkgutil`。<br>• **空间口径意识**：区分 logical size 与 physical size，结合目录树 + Sunburst 可视化。 | • 内存清理、通用“系统加速”偏离磁盘治理主线，收益难验证。<br>• 可视化只回答“空间在哪”，未充分回答“为什么能删、删了有什么后果”。 |
| **腾讯柠檬清理**<br>*(5.3.10 + 开源实现)* | 二进制/源码审计 | • **多信号应用身份识别**：Bundle ID + `SecStaticCodeCopySelf` 提取 Team ID + 容器 `MCMMetadataIdentifier` + PKG/BOM + 废纸篓监听。<br>• **规则驱动清理**：规则与扫描器分离，每条规则自带风险提示、默认勾选与动作类型（移废纸篓/截断等），对微信、Xcode 有专项拆分。<br>• **并发调度**：有界并发扫描 + 读写锁保护的体积缓存。 | • **时间口径混用**：源码中存在名义为“最近访问”但底层实际取 `st_mtimespec` 的情况，SpaceGuard 必须严格分离四个时间戳。<br>• **重复文件索引不严谨**：不能只靠路径/大小/时间戳索引，删除前必须完整内容哈希。<br>• **仅靠名称模糊匹配易误判**。 |
| **CleanDiskGo** | 官方功能与支持文档 | • 面向用户的清晰分类（应用缓存、卸载与残留、大/旧文件、开发垃圾、安装包），降低理解门槛。<br>• 明确区分“需要授权的目录”与“部分软件需走内置卸载器”。 | • 黑盒式“可清理”提示缺少归属证据链、再生代价与共享冲突说明。 |
| **CleanMyMac** | 官方功能文档 | • “Space Lens 空间透视 + 卸载 + 残留 + 大旧文件”的统一流畅交互体验。 | • 闭源商业黑盒逻辑，不适合直接作为可解释工程的逻辑范本。 |

### 2.2 SpaceGuard 能力取舍决策表

| 能力模块 | 决策 | 在 SpaceGuard 中的定位与改造方向 |
| :--- | :--- | :--- |
| **全盘目录树与空间地图** | **必做（P0）** | 所有模块的统一事实底座，支持目录树 + 可缩放 Treemap/Sunburst 联动，明确权限缺口。 |
| **暴涨追踪与近期新增** | **必做（P0）** | 弥补竞品盲区：通过**历史目录快照 Diff** + **首次发现基线**，而非仅看易失真的 `birthtime`。 |
| **Agent 静默写入雷达** | **必做（P1）** | **核心差异化**：FSEvents 增量追踪 + 突发写入时 `libproc` 进程反查，抓出后台编译/写盘真凶。 |
| **缓存、开发与 AI Agent 专项** | **必做（P1）** | 显式 JSON 白名单规则，覆盖常规缓存、微信拆分、Rust `target/`、Git Worktree 状态检查与常见 Agent 隐藏目录。 |
| **软件完整卸载与残留扫描** | **必做（P2）** | 多信号身份图 + 共享冲突阻断 + 废纸篓 Sentinel；低置信度只展示不推荐勾选。 |
| **精确重复文件** | **迭代（P3）** | Size → 采样预哈希 → 完整 BLAKE3/SHA-256，硬链接去重 + 强制保留策略。 |
| **AI 陌生路径解释器** | **迭代（P3）** | **严格只读脱敏**：仅发送路径模式与元数据统计（本地 Ollama 优先），绝不读文件内容，绝不授权 AI 直接删除。 |
| **相似照片与视频** | **生态联动（交由 PhotoHarbor）** | SpaceGuard 聚焦全盘账本与精确字节级重复文件，不做视觉相似度比对；通过双向 URL Scheme 与 **PhotoHarbor** 组成轻量协同套件，实现场景化无缝跳转与双向引流。 |
| **内存清理 / 通用“系统加速”** | **明确不做** | macOS 内存压缩与页面缓存机制无需第三方“释放”，偏离核心问题且易误导用户。 |
| **AI 自动判断并静默删除** | **明确不做** | AI 幻觉绝不能直接触碰文件系统删除权限。 |

---

## 第 3 章：产品形态与系统架构

### 3.1 双端入口交互形态

1. **独立桌面主窗口（`NavigationSplitView` + AppKit 深度集成）**
   - 左侧导航固定 7 个视图，底部常驻“全盘空间状态条”与“Full Disk Access 权限指示器”：
     1. **总览仪表盘**：卷容量口径拆解、覆盖率与权限缺口、近期暴涨 Top 目录、低风险高收益建议（**不放无脑“一键清理”**，所有操作先预览）。
     2. **全盘空间地图**：Treemap / Sunburst 面积图 + AppKit `NSOutlineView` 高性能虚拟化目录树 + Quick Look 空格预览。
     3. **暴涨与新增（含写入雷达）**：快照增长 Diff、近期新增文件（今天 / 7 天 / 30 天 / 首次发现）、后台突发写入事件流（关联触发进程）。
     4. **缓存与 AI/开发专项**：规则引擎分类视图（系统日志、AI Agent 与 Worktree、Rust/Xcode/前端/Python 构建缓存、浏览器与通讯媒体）。
     5. **软件完整卸载**：已装软件清单、关联文件分组预览、共享冲突提示、运行进程与后台项处理。
     6. **软件残留扫描**：废纸篓删后残留 + 高/中置信度孤儿目录 + CLI 白名单屏蔽管理。
     7. **重复文件与操作中心**：精确重复组视图、事务式操作清单/撤销历史/导出、规则与 AI 设置。
2. **顶部菜单栏快捷面板（`MenuBarExtra` `.window` 样式）**
   - **状态栏常驻**：极简磁盘图标 + 剩余可用空间（如 `42.6 GB`），低于预警阈值自动变橙/红。
   - **下拉卡片**：
     - 空间分布微缩条（重要用途可用 / 可清除 / 已用）
     - **今日 / 近 1 小时暴涨 Top 3 目录**（点击直接唤起主窗口定位）
     - **后台写入脉冲指示**（检测到某目录短时暴涨 > 阈值时点亮，显示捕获到的进程名如 `cargo` / `codex`）
     - 快捷按钮：立即拍一次体积快照、打开主窗口、暂停/恢复后台雷达。
   - **系统通知哨兵**：单日净增长超过设定阈值（如 5 GB）或剩余空间低于阈值（如 20 GB）时发送原生通知。

### 3.2 系统整体架构图

```mermaid
flowchart TD
    subgraph UI["双端展示层 (SwiftUI + AppKit)"]
        MainWin["独立主窗口 (NavigationSplitView + NSOutlineView + Quick Look)"]
        MenuBar["顶部菜单栏面板 (MenuBarExtra 实时哨兵)"]
    end

    subgraph Engine["账本与分析层 (Swift 6 Actors)"]
        Scanner["极速扫盘引擎 (URLResourceKey / getattrlistbulk)"]
        Radar["FSEvents 增量追踪 + libproc 进程反查"]
        Graph["多信号应用归属关系图 (Bundle / TeamID / Container / PKG)"]
        RuleEng["显式白名单规则引擎 (JSON 规则 + Git Worktree 检查)"]
        OTA["线上签名策略热更 (Ed25519 + 多语言 JSON 规则包)"]
        Dedup["精确重复流水线 (Size + 预哈希 + BLAKE3/SHA-256)"]
        AIExp["只读脱敏 AI 解释器 (Ollama / OpenAI API)"]
    end

    subgraph Data["本地持久化层"]
        SQLite["SQLite WAL 数据库 (FileNode / Snapshot / Edge / Operation)"]
    end

    subgraph Safety["事务执行与安全层"]
        RiskGate["R0-R4 风险门禁与 Denylist 护栏"]
        Manifest["不可变操作清单 + lstat TOCTOU 复核"]
        TrashExec["FileManager.trashItem + 冲突安全撤销"]
    end

    Scanner --> SQLite
    OTA --> RuleEng
    Radar --> SQLite
    SQLite --> Graph
    SQLite --> RuleEng
    SQLite --> Dedup
    SQLite --> AIExp
    Graph --> MainWin
    RuleEng --> MainWin
    Dedup --> MainWin
    AIExp --> MainWin
    Radar --> MenuBar
    SQLite --> MenuBar
    MainWin --> RiskGate
    RiskGate --> Manifest
    Manifest --> TrashExec
    TrashExec --> SQLite
```

---

## 第 4 章：核心功能模块规格

### 4.1 全磁盘事实账本与空间地图

- **扫描范围透明**：默认扫描当前用户 Home、`/Applications`、`~/Applications` 及 `/private/var/folders` 等用户可读临时区；授权 Full Disk Access 或外接卷后扩展至选定卷。`/System`、SIP 保护区、APFS 快照及无权限目录**单独归类展示**，绝不把无权限读取静默伪装成 `0 B`。
- **四口径空间数字**：
  1. **逻辑大小（`logicalSize`）**：文件字节长度之和。
  2. **实际分配大小（`allocatedSize`）**：按物理块统计，接近真实磁盘占用。
  3. **预计可释放（`estimatedReclaimable`）**：保守估算（扣除硬链接重复，APFS Clone 无法精确估算时明确标注“未知”）。
  4. **实际释放（`actualFreed`）**：删除事务完成后通过卷可用容量前后差值实测。
- **四时间严格分离**：`createdAt`（`birthtime`）、`modifiedAt`（`mtime`）、`accessedAt`（`atime`）、`firstSeenAt`（SpaceGuard 首次观测时间），界面分列展示，互不替代。

### 4.2 暴涨追踪、近期新增与「Agent 静默写入雷达」

- **历史快照 Diff**：本地 SQLite 定期保存轻量级目录体积快照（例如仅记录深度合理或体积 $\ge$ 50 MB 的目录聚合节点），支持任意对比“当前 vs 1 小时前 / 昨天 / 7 天前 / 30 天前”，直接输出 **Net Growth Top 目录榜**。
- **近期新增视图**：结合 `firstSeenAt` + `birthtime` + Spotlight `kMDItemDateAdded`，拆分“今天新增”“近 7 天新增”“首次发现但文件创建时间较早（如解压/克隆产物）”。
- **Agent 静默写入雷达（默认全天候常驻）**：以低功耗事件驱动方式全天候监听（菜单栏提供手动暂停/恢复开关）。当 FSEvents 监测到某目录在滑动时间窗内体积骤增超过阈值（如 2 分钟内写入 $> 200\text{ MB}$），自动记录**突发写入事件（BurstWriteEvent）**，并瞬时快照当前持有该目录文件句柄的进程与父进程链，明确告诉用户：“14:22 `cargo`（父进程 `codex`）向 `~/.codex/worktrees/proj-a/target` 写入了 3.8 GB”。

### 4.3 缓存清理、开发者黑洞与「AI Agent 专项猎手」

采用**显式 JSON 白名单规则**驱动，每条规则自带归属、中文解释、再生代价、前置条件与风险等级：

```json
{
  "id": "dev.rust.target.stale",
  "schemaVersion": 1,
  "packVersion": "v2026.12.09",
  "title_i18n": {
    "zh-Hans": "过期 Rust target 构建产物",
    "en": "Stale Rust target/ Build Artifacts"
  },
  "match": { "dirName": "target", "requiresSibling": "Cargo.toml" },
  "owner": "org.rust-lang.cargo",
  "regenerable": true,
  "risk": "R1",
  "preconditions": ["no_active_cargo_process", "stale_days >= 14"],
  "action": "cargo_sweep_or_trash",
  "defaultSelected": false,
  "evidence": ["Cargo.toml sibling", ".fingerprint mtime"],
  "notes_i18n": {
    "zh-Hans": "仅清理超过 14 天未命中的旧构建指纹或移入废纸篓，保留热编译缓存",
    "en": "Only sweeps stale fingerprints >14 days or moves to Trash, preserving hot build cache"
  }
}
```

#### 线上策略热更新机制（应对新软件与新 AI Agent 习性变化）

由于 AI 客户端与开发工具迭代极快，新软件不断出现且缓存/沙盒落盘习性各异，SpaceGuard 支持**不发版、免重启的声明式规则库线上热更**：

1. **可热更范围（纯声明式 JSON，严禁下发可执行脚本或二进制）**：
   - 新增软件、AI Agent（如新客户端的隐藏目录、沙盒路径、Worktree 约定）的扫描特征规则；
   - 软件卸载关联路径特征补充与 CLI 误报白名单；
   - 多语言规则文案补全（`title_i18n` / `notes_i18n` 同步覆盖 `zh-Hans`、`en` 等）。
2. **四层安全热更链路**：
   - **静态分发**：通过 CDN / GitHub Releases 拉取轻量 `manifest.json`、`rules-vX.Y.Z.json` 与 `.sig` 签名文件；
   - **Ed25519 验签**：使用 Apple CryptoKit 对规则包字节流进行公钥 **Ed25519 数字签名校验**，验签失败直接丢弃；
   - **Denylist 静态冲突扫描**：加载前本地校验器逐条检查规则路径，任何试图触碰 `/System`、`~/.ssh`、`Keychains`、聊天数据库等红线路径的规则整包拒收；
   - **原子切换与一键回滚**：校验通过后原子替换激活版本、**无需重启立即生效**，并保留上一版本与内置出厂包支持**一键回滚**。
3. **四层优先级合并与防误删约束**：
   - 合并优先级：`Layer 0 硬编码 Denylist / R4 红线（最高，不可覆写）` > `Layer 1 用户本地沉淀/白名单` > `Layer 2 线上签名热更规则包` > `Layer 3 App 内置出厂规则包`；
   - 所有线上新下发的规则在本地首次加载时**强制 `defaultSelected = false`**，必须经用户预览确认。

- **动态工程发现原则（不硬编码代码目录）**：不同电脑代码存放习惯不同，**绝不写死固定工程根路径**；SpaceGuard 依托全盘扫描账本，按工程特征标志文件（如 `Cargo.toml`、`package.json`、`.git`、`Package.swift`、`pyproject.toml` 等）动态发现任意位置（含自定义目录及已授权外接盘）的工程构建产物与 Agent Worktrees。

专项覆盖清单：

1. **AI Coding Agent 隐藏目录与 Worktree 巡检**：
   - 自动扫描 `~/.codex`（及 `$CODEX_HOME`）、`~/.claude`（及 `$CLAUDE_CONFIG_DIR`）、`~/.gemini`、各桌面客户端（ChatGPT/dot、豆包、Qoder、dsh、WorkBuddy、Hermes、Cursor）的日志/缓存/沙盒目录，以及仓库内 `.claude/worktrees/`、`.codex/worktrees/`。
   - **Worktree 安全门禁**：对识别出的 Agent Git Worktree，强制调用 `git -C <path> status --porcelain` 检查是否存在未提交更改或未推送分支——**有未提交更改的 Worktree 自动升级为 R3 强警告并禁止默认勾选**；同时严禁一键清空 `~/.codex` 或 `~/.claude` 根目录，保护认证状态、配置与会话历史（R4/R3）。
2. **本地大模型与推理缓存**：HuggingFace（`~/.cache/huggingface/hub`）、Ollama（`~/.ollama/models`）、LM Studio、ModelScope、PyTorch/Whisper——**按单个模型文件夹颗粒度列出**，标为 R2（可重新下载但耗流量/时间），绝不打包一刀切。
3. **开发者黑洞**：Rust `target/`、Xcode `DerivedData` / `iOS DeviceSupport`（Archives 与 CoreSimulator 标 R3）、`node_modules`、npm/pnpm/yarn/bun、pip/uv/conda、Homebrew（优先生成官方 `brew cleanup` 命令预览）、Gradle/Maven/CocoaPods、Docker/OrbStack 虚拟磁盘（只读展示或调用官方 CLI，不直接物理删块文件）。
4. **通讯与浏览器软件**：微信、飞书、钉钉、Telegram 等必须**严格拆分**“可重下图片/视频缓存（R1/R2）”与“聊天记录数据库/账号目录（R4 禁止）”。

### 4.4 软件完整卸载（App Uninstaller）

1. **多信号身份建模**：读取 `.app/Contents/Info.plist`（Bundle ID、显示名、可执行名、`SMPrivilegedExecutables`）、Security 代码签名（Team ID、Entitlements、`application-groups`）、沙盒容器 `.com.apple.containermanagerd.metadata.plist`（`MCMMetadataIdentifier`）及 `/var/db/receipts` / `pkgutil` 收据。
2. **使用状态与共享冲突检测**：检测运行中进程、`LaunchAgents`/`LaunchDaemons` 的 `ProgramArguments` 引用，以及同 Bundle ID 副本或共享框架/App Group。**发现共享冲突或同 Bundle ID 仍在其他路径安装时，自动阻断勾选**。
3. **官方卸载器优先**：若检测到厂商签名卸载器，优先提供入口并校验签名。
4. **分组预览与执行**：按“程序本体 / 缓存 / 偏好设置 / 用户数据 / 后台项”分组，默认仅预选本体与高置信 R1 缓存；执行卸载前先提示退出进程并卸载 `launchctl` 服务，全部通过安全事务移入废纸篓。

### 4.5 软件残留扫描（Leftover Scanner）

- **双向发现**：① 通过**废纸篓 Sentinel** 监听用户手动把 `.app` 拖入废纸篓的事件，提前捕获其 Bundle ID、Team ID 与名称存入本地账本；② 反向扫描 `~/Library` 与 `/Library` 标准目录，结合历史账本和容器元数据生成候选。
- **负向证据校验**：排除常见位置与 Spotlight 中仍存在的同 Bundle ID 应用、运行中进程引用的目录、共享组件、以及内置的**常见 CLI 工具白名单**（防止把 Homebrew、Rustup、Node 等无 `.app` 的命令行工具目录误判为残留）。
- **四级输出**：高置信残留（可建议清理，仍需预览）、可能残留（默认不选）、无法判断（不计入可释放推荐额）、受保护/共享（锁定）。

### 4.6 精确重复文件

- 仅处理**精确字节一致**的文件（相似照片与视频交由独立的 PhotoHarbor 项目处理，SpaceGuard 不做视觉相似度比对）。
- 当精确重复结果或媒体目录中存在大量图片/视频时，界面提供上下文入口「寻找相似照片/连拍/转码视频 → 交给 PhotoHarbor」。
- 每组必须显式指定**保留项**（支持按目录优先级如“保留 `~/Projects` 中的版本”），其余副本经不可变清单移入废纸篓。

### 4.7 端内实时 AI 解释器（可选自定义入口与交互标准 v1）

- **产品定位边界**：SpaceGuard 的主路径 100% 由「内置规则库 + 线上签名 OTA 热更」零配置覆盖。端内实时 AI 仅作为**可选的自定义扩展入口**——未配置时零打扰、不影响任何核心功能；用户点击「✨ AI 解释」且未启用时，弹出简洁的引导入口。
- **双模式自定义接入**：
  - **本地模式（Local）**：支持 Ollama（`/api/chat` 或 `/v1/chat/completions`）、LM Studio 及任意本地 OpenAI 兼容端点，无需 API Key，数据零出本机。
  - **远端模式（Remote）**：支持自定义 Base URL + Model + API Key（兼容 OpenAI / DeepSeek / Claude 网关或自建服务），API Key 严格存入 macOS Keychain，绝不明文落盘。
- **SpaceGuard AI 交互标准（Protocol v1）**：
  1. **传输协议与连通性校验**：统一采用 OpenAI Chat Completions JSON Mode（自动兼容 Ollama `/api/chat`），设置页内置「测试连通性」与超时保护（本地 30s / 远端 15s）。
  2. **标准请求信封（Request Envelope v1）**：将用户主目录替换为 `~`，**绝不读取任何文件内容**，仅发送脱敏元数据 JSON，并在发送前提供折叠预览：
     - `protocolVersion`（`"1.0"`）、`locale`（跟随当前界面语言 `"zh-Hans"` / `"en"`）
     - `maskedPath`、`nodeType`、`allocatedBytes`、`logicalBytes`、`fileCount`
     - `extensionHistogram`（扩展名分布）、`sampleEntries`（前 20 个子项名称）、`timestamps`、`gitStatusSummary`
     - 显式声明 `fileContentsRead: false`
  3. **标准响应结构（Response Schema v1，Swift `Codable` 强校验）**：
     ```json
     {
       "schemaVersion": "1.0",
       "ownerApp": "string",
       "category": "cache | dev_build | agent_sandbox | model_weights | user_data | unknown",
       "purpose": "string",
       "deleteConsequence": "string",
       "suggestedRisk": "R0 | R1 | R2 | R3 | R4",
       "confidence": "high | medium | low",
       "evidenceBasis": ["string"],
       "recommendedAction": "keep | trash_candidate | inspect_manually | use_official_tool"
     }
     ```
  4. **客户端硬性安全降级**：AI 永远不拥有文件系统写/删权限；**风险只升不降**（若路径命中 Denylist 或脏 Worktree，客户端强行覆写为 R4/R3，忽略模型低估）；用户点击「一键沉淀为本地规则」时强制 `defaultSelected = false`。

### 4.8 生态联动与双向引流：SpaceGuard ↔ PhotoHarbor

- **产品协同定位**：由两个独立原生 App 组成互补清理套件——**SpaceGuard** 专攻全盘空间账本、AI/开发编译产物、软件卸载与精确重复；**PhotoHarbor** 专攻相似照片、连拍与相似视频治理。职责边界清晰、各自保持轻量，并能在真实清理场景下自然相互引流。
- **双向引流场景**：
  1. **SpaceGuard → PhotoHarbor**：
     - **全盘空间地图 / 大目录详情**：识别到大体积媒体目录（如 `~/Pictures`、`Photos Library.photoslibrary` 或图片/视频占比高的文件夹）时，展示「用 PhotoHarbor 清理相似照片/视频」按钮，携带当前目录路径一键直达。
     - **精确重复文件页**：在页首或结果底部提供自然延伸入口——「已清理完全一致的副本，想进一步清理连拍/相似照片或转码重复视频？交给 PhotoHarbor」。
     - **总览与暴涨榜单**：当媒体目录进入空间占用或近期暴涨 Top 时，附带轻量直达卡片。
  2. **PhotoHarbor → SpaceGuard**：
     - **清理完成 / 磁盘预警反向引导**：在 PhotoHarbor 完成照片清理后，或检测到系统盘剩余可用空间依然紧张（如 `< 20 GB`）时，提示「图片/视频已整理，仍需释放更多空间？用 SpaceGuard 透视系统缓存、AI/开发编译产物与软件残留」，一键带参唤起 SpaceGuard 总览或空间地图。
- **低耦合联动技术协议**：
  - **双向 Custom URL Scheme**：
    - 唤起 PhotoHarbor：`photoharbor://scan?path=<url-encoded-path>&mode=similar&source=spaceguard`
    - 唤起 SpaceGuard：`spaceguard://open?tab=<overview|radar|growth|clean|uninstall>&path=<optional-path>&source=photoharbor`
  - **安装态智能探测与优雅降级**：调用 `NSWorkspace.shared.urlForApplication(toOpen:)` / `urlForApplication(withBundleIdentifier:)` 实时判断对方是否已安装——**已安装**则带参直达目标视图（无缝套件体验）；**未安装**则弹出轻量介绍卡片并引导前往官网/下载页（实现纯正产品引流，不干扰主流程）。
  - **可选共享轻量状态（同 Team ID App Group）**：后续若两款软件采用同一 Apple Developer Team ID 签名，可通过只读 App Group 同步极轻量摘要（如双方累计释放空间、当前磁盘低空间预警状态），同时 SpaceGuard 在残留与缓存规则中自动将 PhotoHarbor 的特征索引数据库纳入保护白名单，避免误删。
- **联动契约预设标准（供 PhotoHarbor 同步对齐）**：
  - **SpaceGuard**：Bundle ID 预设 `com.<your-domain>.spaceguard` ｜ URL Scheme：`spaceguard://`
  - **PhotoHarbor**：Bundle ID 预设 `com.<your-domain>.photoharbor` ｜ URL Scheme：`photoharbor://`
  - **共享 App Group（可选 P4）**：`group.<your-domain>.disksuite`
  - **未安装引导落地页**：通过配置项 `companionLandingURL` 维护，待 PhotoHarbor 正式发布后回填即可生效，无需改动跳转逻辑。

---

## 第 5 章：技术大方向设定与核心算法详述

### 5.1 技术栈与系统边界

- **语言与 UI**：**Swift 6 + SwiftUI**；百万级文件列表与目录树采用 AppKit **`NSOutlineView`** 桥接保证滚动流畅度，文件快速预览使用 **Quick Look**（`QLPreviewPanel`）。
- **本地存储**：**SQLite WAL 模式**，通过 Swift `actor` 隔离写入与并发查询。
- **最低系统版本与架构**：**macOS 14.0+ (Sonoma)**，针对 **Apple Silicon（M 系列芯片，arm64 原生架构）** 优先优化（原生支持 `@Observable`、`MenuBarExtra`、现代 Swift Concurrency）。
- **签名与分发**：个人使用优先 **本地签名 / Developer ID + Hardened Runtime**，透明引导授予 **Full Disk Access**（避免早期被 App Store Sandbox 过度限制核心扫盘与容器读取能力）。
- **多语言国际化（i18n）**：Day 1 原生采用 Xcode String Catalogs（`.xcstrings`）支持 **简体中文 / English**（支持设置内切换“跟随系统 / 中文 / English”，后续可平滑扩展日文/繁中等）；JSON 规则库采用多语言字段（`title_i18n` / `notes_i18n`），AI 解释器 Prompt 自动注入当前界面语言，确保解释结果语言一致。

### 5.2 七大核心算法设计

#### 算法 1：极速全盘扫描与 APFS 物理体积核算算法
- **分阶段演进**：
  - **P0 正确性基线**：使用 `FileManager.contentsOfDirectory(at:includingPropertiesForKeys:options:)` 一次性批量预取 `fileSizeKey`、`totalFileAllocatedSizeKey`、`fileResourceIdentifierKey`、`volumeIdentifierKey`、`creationDateKey`、`contentModificationDateKey`、`contentAccessDateKey`、`isPackageKey`、`isSymbolicLinkKey`。
  - **P1/P2 基准测试后优化**：在真实 Mac 上建立基线后，对本地 APFS 卷引入 Darwin C API **`getattrlistbulk`**（通过 `TaskGroup` 按物理设备做有界并发，避免线程爆炸），一次系统调用批量拉取目录内所有条目的 `st_blocks`、`inode`、时间戳与标志位。
- **物理体积与去重口径**：
  - 单文件物理占用优先取 `st_blocks * 512`（或 `totalFileAllocatedSizeKey`），天然兼容稀疏文件（如虚拟机磁盘、Docker 镜像）。
  - 维护以 `(volumeID, fileID/inode)` 为键的去重集合，防止硬链接被重复累加。
  - 遇到 APFS Clone（`clonefile`）或本地快照共享块时，公开 API 无法精确得出单目录净释放量，算法标记 `sharedOrCloneHint = true`，UI 诚实显示保守区间或“无法精确估算”。

#### 算法 2：云占位文件（Dataless / iCloud）防实体化算法（Apple TN3150）
- 扫描或遍历任何用户目录时，绝不读取文件内容或触发缩略图生成。
- 检查文件 `SF_DATALESS` 标志位；在扫描线程中通过 `setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD, IOPOL_MATERIALIZE_DATALESS_FILES_OFF)` 显式禁止隐式下载实体化，并妥善处理 `EDEADLK` 异常。
- 将“云端逻辑大小”与“本地实际占用”分离，R4 门禁禁止将未下载的云占位文件误判为本地可释放空间。

#### 算法 3：FSEvents 增量追踪 + 突发写入进程反查算法
- **为什么不用 `EndpointSecurity`**：`EndpointSecurity` 虽能从内核态直接拿到写入进程 PID，但需要苹果审批受限的 `com.apple.developer.endpoint-security.client` Entitlement，个人自用签名极难获取。
- **SpaceGuard 折中精准方案**：
  1. 使用 CoreServices `FSEventStreamCreate` 封装为 Swift `AsyncStream`（监听 `~`、`/private/var/folders`、`/tmp`），持久化最后处理的 `lastEventID`；若发生事件溢出、历史 ID 过期或卷重新挂载，自动降级为局部目录重扫。
  2. 在滑动时间窗（如 60s / 300s）内对发生变更的目录做轻量 `stat` 聚合，计算目录净增量 $\Delta S$。
  3. 当 $\Delta S > \text{BurstThreshold}$（默认 200 MB）时，立即触发 **`libproc` 进程快照**：遍历 `proc_listallpids()`，通过 `proc_pidinfo(..., PROC_PIDLISTFDS, ...)` 与 `proc_pidfdinfo(..., PROC_PIDFDVNODEPATHINFO, ...)` 匹配当前正持有该目标目录或子文件打开句柄的进程，并沿 `ppid` 向上回溯父进程链（例如识别出 `rustc` ← `cargo` ← `codex`），生成 `BurstWriteEvent` 持久化并推送至菜单栏雷达。

#### 算法 4：多信号应用归属关系图与冲突阻断算法
- 将“应用—文件”关系建模为带证据权重的有向图 $G = (V, E)$：
  - **节点 $V$**：`AppIdentity`、`FileNode`、`CodeSignature(TeamID)`、`PkgReceipt`、`LaunchItem`、`AppGroup`。
  - **边 $E$**：`installed-by`、`owned-by`、`references`、`shared-by`、`observed-with`，每条边记录 `evidenceType`、`confidence`、`lastVerifiedAt`。
- **证据强度梯度**：
  - **强证据**：容器元数据 `MCMMetadataIdentifier` 精确匹配 + Bundle ID 一致；或 PKG/BOM 明确记录且无共享冲突；或标准路径下 Bundle ID 精确目录匹配。
  - **中强证据**：Team ID + 开发者目录 + 应用名一致。
  - **中/弱证据**：仅应用名或开发者名模糊匹配（仅展示，默认不勾选）。
- **反向共享阻断**：构建 `GroupID / TeamID / Path -> [AppIdentity]` 反向索引，只要目标节点出度或入度关联到**第二个仍已安装的独立应用**，立即标记为共享组件并阻断自动选中。

#### 算法 5：Rust `target/` 与 Agent Worktree 精细清理算法
- **Rust `target/` 分级清理**（借鉴 `cargo-sweep` 与 `dev-clean`）：
  1. 定位包含 `Cargo.toml` 的工程根目录下的 `target/`，优先检查是否存在活跃 `cargo`/`rustc` 进程（存在则跳过）。
  2. 读取 `target/<profile>/.fingerprint/` 及构建产物目录的最近修改/访问时间，按“保留最近 $N$ 天（默认 14 天）热构建产物，仅清理过期工件”或“整目录移入废纸篓”两种模式提供选项，避免每次清完都要全量重编半小时。
  3. 遵循 Fail-Closed 原则（`UNKNOWN = KEEP`）：未明确识别的目录绝不默认选中。
- **Agent Worktree 安全巡检**：
  - 扫描 `~/.codex/worktrees/*`、`~/.claude/worktrees/*` 及各仓库 `.claude/worktrees/*` 时，先执行 `git worktree list` 验证注册状态，再对每个 worktree 执行 `git -C <path> status --porcelain` 与未推送分支检查。
  - 仅当工作区完全干净（或关联主仓库已不存在的孤儿 worktree）时才允许标记为可清理；存在未提交变更时强制锁定为 R3 警告并展示变更文件数。

#### 算法 6：精确重复文件四级流水线算法
1. **预过滤**：排除目录、符号链接、零字节文件、云占位文件（`SF_DATALESS`）及 R4 保护路径。
2. **Size 分桶 + 硬链接消重**：按 `logicalSize` 分组，淘汰唯一大小；同组内按 `(volumeID, fileID)` 去重，避免把同一个文件的多个硬链接误报为“可省双倍空间”。
3. **首尾采样预哈希**：读取文件头、中、尾各固定块（如各 4 KB）计算快速摘要，淘汰绝大部分伪碰撞。
4. **完整内容哈希**：对通过预哈希的候选计算完整 **BLAKE3 或 SHA-256**（Swift CryptoKit），仅大小与完整哈希均一致才成组，并强制用户指定保留项。

#### 算法 7：事务式安全删除与 TOCTOU 防护算法
- **R0–R4 五级门禁**：
  - `R0`（只读事实：用户文档/代码/媒体）与 `R4`（系统保护/SIP/Keychain/`.ssh`/聊天库/云占位/共享组件）**从底层接口禁止传入删除事务**。
  - `R1`（高置信可再生缓存）、`R2`（需用户判断：旧安装包/重复文件/大模型）、`R3`（高影响：偏好设置/Archives/Simulator/含未提交代码的 Worktree/后台项，强警告且默认不选）。
- **执行事务四步走**：
  1. **不可变 Manifest**：锁定待删列表，校验路径规范化并阻断 `/`、Home 根、卷根与硬编码 Denylist。
  2. **TOCTOU 复核**：实际执行前对每个目标重新调用 `lstat`，核对 `(volumeID, fileID, fileType, logicalSize, modifiedAt)` 是否与扫描时一致，且目标未被替换为符号链接——**任一不一致立即跳过并记入异常**。
  3. **安全移除**：普通文件统一调用 `FileManager.default.trashItem(at:resultingItemURL:)`，记录原路径与废纸篓路径以支持撤销（撤销时若原路径已有新文件则重命名或提示，绝不覆盖）。
  4. **实测释放**：事务结束后读取目标卷的 `volumeAvailableCapacityForImportantUsageKey`（及原始可用容量）前后差值，报告真实释放空间。

### 5.3 SQLite WAL 核心数据模型

```sql
-- 扫描批次与权限覆盖报告
Scan(id, root_path, volume_uuid, started_at, finished_at, inaccessible_count, status)

-- 全盘文件事实节点
FileNode(id, scan_id, volume_id, file_id, parent_id, name, path,
         logical_size, allocated_size, created_at, modified_at, accessed_at,
         first_seen_at, last_seen_at, flags, permission_state)

-- 历史目录体积快照（用于暴涨 Diff，仅存核心目录聚合节点）
DirectorySnapshot(id, captured_at, volume_id, file_id, path, allocated_size, file_count)

-- 应用身份与归属图
AppIdentity(id, bundle_id, team_id, app_name, version, signature_state)
OwnershipEdge(file_node_id, app_identity_id, evidence_type, confidence, first_seen_at, last_verified_at)

-- 清理规则与热更规则包版本（含用户由 AI 解释沉淀的自定义规则与 OTA 版本回滚记录）
CleanupRule(id, pack_version, source, definition_json, enabled)
RulePackVersion(version, source, signature_ed25519, installed_at, is_active, rollback_eligible)

-- 事务式操作与可撤销日志
Operation(id, created_at, type, status, estimated_freed_bytes, actual_freed_bytes)
OperationItem(id, operation_id, volume_id, file_id, original_path, trash_path, size, modified_at, status, error)

-- FSEvents 增量事件与突发写入进程追踪
FileEvent(id, event_id, volume_id, path, observed_at, resolution_state)
BurstWriteEvent(id, detected_at, target_path, delta_bytes, window_seconds, process_name, process_pid, parent_chain)
```

---

## 第 6 章：GitHub 开源轮子参考与许可证隔离策略

> **合规铁律**：个人自用阶段同样保持严格的许可证边界，**GPL 项目绝不直接复制源码进入主体工程**，仅做“洁净室（Clean-Room）”机制与算法学习；Apache-2.0 / MIT 组件若后续复用须保留版权声明。V1 主体坚持纯 Swift 实现，避免过早引入跨语言大型运行时。

| 开源项目 | 语言 | 核心可借鉴模块 / 算法 | 许可证 | SpaceGuard 复用策略 |
| :--- | :--- | :--- | :--- | :--- |
| **[137137137/OpenDisk](https://github.com/137137137/OpenDisk)** | Swift | `getattrlistbulk` 多线程并发扫盘、APFS Volume Group/Firmlink/Purgeable 处理 | 开源（以仓库为准） | **重点参考**：P1/P2 扫盘引擎性能调优与 APFS 口径对齐 |
| **[urtti/szt](https://github.com/urtti/szt)** | Swift | 极简 Darwin `getattrlistbulk` Swift 封装 | 开源 | **直接学习**：Swift 底层批量 `stat` 调用范式 |
| **[henrydennis/petal](https://github.com/henrydennis/petal)** | Rust | APFS Clone、硬链接、快照净释放空间精确核算模型 | 开源 | **算法参考**：移植其 APFS 空间账本与诚实标注逻辑至 Swift |
| **[biliboss/disky](https://github.com/biliboss/disky)** | Rust | 物理块统计 + 扫描历史持久化对比思路 | 开源 | **思路参考**：辅助设计 `DirectorySnapshot` 增量 Diff |
| **[Tencent/lemon-cleaner](https://github.com/Tencent/lemon-cleaner)** | Obj-C | 规则引擎结构、多信号身份归属、废纸篓监听、微信/Xcode 专项规则 | GPL-2.0 / GPL-3.0 | **洁净室学习**：只提取规则结构与系统路径经验，独立用 Swift 重写 |
| **[alienator88/Pearcleaner](https://github.com/alienator88/Pearcleaner)** | Swift | `Info.plist`/TeamID/BOM 关联图、共享反向索引、废纸篓 Sentinel、撤销历史 | Apache-2.0（部分版本含 Commons Clause） | **架构参考**：按许可证要求保留声明或独立参考实现 |
| **[iliyami/MacSai](https://github.com/iliyami/MacSai)** | Swift 6 | Swift 6 并发与 SwiftUI 模块化组织方式 | BSD-3 | **工程参考**：参考现代 Swift 6 Actor 隔离与 UI 结构 |
| **[tw93/mole](https://github.com/tw93/mole)** | CLI/脚本 | 开发者与系统维护清理项清单 | GPL-3.0 | **清单参考**：仅借鉴清理目录清单，不复制代码 |
| **[dipeshwalia/dev-clean](https://github.com/dipeshwalia/dev-clean)** | Rust | Agent Worktree / `target/` / `node_modules` 扫描、`UNKNOWN = KEEP` 安全模型 | 开源 | **核心安全参考**：直接采纳其 Fail-Closed 与开发产物分类思路 |
| **[rust-adaptive/cargo-sweep](https://github.com/rust-adaptive/cargo-sweep)** | Rust | 解析 `.fingerprint` 时间戳按天清理过期 Cargo 产物 | MIT / Apache-2.0 | **算法参考**：移植其按指纹时间保留热缓存的 Rust 清理逻辑 |
| **[qarmin/czkawka](https://github.com/qarmin/czkawka)** | Rust | Size → 预哈希 → 完整 BLAKE3 流水线、硬链接过滤、保留目录 | `czkawka_core` 为 MIT | **算法参考**：P3 用 Swift CryptoKit 实现同款四级流水线 |
| **[GrandPerspective](https://grandperspectiv.sourceforge.net/)** | Obj-C | Treemap 矩形树图布局算法、前后重扫对比 | GPL | **洁净室学习**：独立用 SwiftUI Canvas/Metal 实现 Treemap |
| **[CleanCocoa/AsyncFileMonitor](https://github.com/CleanCocoa/AsyncFileMonitor)** / **[njdehoog/Witness](https://github.com/njdehoog/Witness)** | Swift | `FSEventStreamCreate` 现代 Swift `AsyncStream` 封装 | MIT | **直接借鉴/集成**：构建低耗电后台目录变动监听器 |

---

## 第 7 章：分阶段里程碑路线（P0 – P4）

- **P0：只读空间账本与透视底座（最先交付，零删改风险）**
  - 完成 Home、`/Applications` 与选定卷全量扫描，SQLite WAL 落盘与权限缺口透明报告。
  - 完成 `NSOutlineView` 目录树 + Treemap 空间地图 + 四时间列 + 大文件视图 + Quick Look。
  - 完成 `DirectorySnapshot` 基线快照、近期新增/暴涨排行，以及**只读版顶部菜单栏面板**。
  - *完成标准*：不提供任何删除按钮，即可完全回答“空间在哪、最近涨在哪、什么文件占的”。

- **P1：事务式安全清理 + AI/开发专项 + 静默写入雷达**
  - 落地 R0–R4 风险门禁、Denylist、不可变 Manifest、`lstat` TOCTOU 复核、`trashItem` 与撤销中心。
  - 落地 JSON 白名单规则引擎，首批支持：常规缓存、微信拆分、Rust `target/`（按天保留热缓存）、AI Agent 隐藏目录与 Git Worktree 状态门禁。
  - 上线声明式多语言规则包线上热更链路（Ed25519 验签 + Denylist 冲突拦截 + 一键回滚），免发版适配新软件与新 AI Agent 习性。
  - 上线 `FSEvents` 增量索引 + `libproc` 突发写入进程反查雷达及菜单栏异常通知。
  - 注册 `spaceguard://` URL Scheme，并在媒体目录详情中上线 `photoharbor://` 联动跳转与安装态探测降级卡片。

- **P2：完整软件卸载与残留扫描**
  - 落地多信号应用归属关系图（Bundle ID + Team ID + 容器元数据 + PKG/BOM + `LaunchAgents`）。
  - 落地共享冲突阻断、进程退出与 `launchctl` 处理、厂商官方卸载器入口。
  - 上线废纸篓 Sentinel 实时捕获删后孤儿 + 残留置信度分级 + CLI 白名单屏蔽。

- **P3：精确重复文件 + 只读 AI 陌生路径解释器**
  - 落地四级流水线精确重复文件清理（硬链接去重 + 保留目录策略）。
  - 落地隐私脱敏 AI 解释器（本地 Ollama 优先 + OpenAI 兼容可选 + Payload 预览 + 一键沉淀本地规则）。

- **P4：特权扩展与进阶体验**
  - 最小化白名单 XPC Helper（系统域 `/Library` 缓存与 `tmutil` APFS 本地快照管理入口）。
  - 本地 AI 自然语言转只读 SQL 筛选器（相似照片/视频不纳入，交由 PhotoHarbor 处理）；可选通过同 Team ID App Group 与 PhotoHarbor 同步累计释放空间摘要。

---

## 第 8 章：必须通过的测试夹具、验收标准与风险清单

### 8.1 核心测试夹具与验收门槛

1. **文件系统边界测试**：
   - 符号链接指向扫描根外部：严禁越界扫描或跟随删除。
   - 硬链接：体积不重复累加；重复文件扫描不误报两份可释放空间。
   - APFS Clone 与稀疏文件：逻辑大小与分配大小分离，无法精确估算 Clone 释放量时标“未知”。
   - Dataless / iCloud 文件：扫描后 `dataless` 文件仍保持云端未下载状态（未触发实体化）。
   - 外接卷中途拔出：优雅停止该卷任务，不把所有历史节点误标为已删除。
2. **卸载与残留测试夹具**：
   - 构造含 Bundle ID、Team ID、App Group、LaunchAgent、PKG 收据的测试应用；同时放置**同 Bundle ID 第二副本**与**共享目录应用**——验收必须阻断共享文件和未卸载副本的清理勾选。
3. **TOCTOU 与删除安全测试**：
   - 扫描后、执行前将目标替换为新文件或符号链接：执行引擎必须跳过并报错。
   - 撤销时原路径已有新文件：不得覆盖现有文件。
4. **质量红线**：
   - 无 Full Disk Access 时必须明确提示覆盖缺口，绝不显示虚假 100%。
   - R2/R3 默认不勾选，R4 绝无删除动作，Git Worktree 含未提交修改时自动升为 R3。
   - 性能指标须在真实 Mac 设备上建立基线后再做针对性优化，不在立项阶段编造“百万文件 X 秒”的虚假承诺。

### 8.2 主要风险与应对矩阵

| 风险 | 应对策略 |
| :--- | :--- |
| 未授 Full Disk Access 导致“全盘”失真 | 启动探测权限状态，界面显式列出被拒绝目录数与引导入口，不伪造完整度 |
| AI Agent Worktree 含未提交代码被误删 | 清理前强制 `git status` 检查，有变更即锁定为 R3 警告并禁止默认选中 |
| 误删共享组件或通讯软件聊天库 | 应用关系图反向共享阻断 + 硬编码 Denylist + 废纸篓可撤销 |
| 突发写入雷达误触发或漏抓短生命周期进程 | 设置合理滑动窗口与体积阈值（如 200 MB），`libproc` 抓不到时保留目录变更事实，不编造进程名 |
| 索引数据库自身膨胀 | 快照仅存核心目录聚合节点，提供定期压缩与一键清空历史入口 |
| AI 解释产生幻觉误导删除 | AI 仅输出解释与建议等级，沉淀规则需用户确认，且永远不拥有写/删权限 |

---

## 第 9 章：首批手工验证规则附录与立项待决事项

### 9.1 首批手工验证目录规则清单

| 类别 | 路径 / 特征示例 | 默认风险 | 清理策略与说明 |
| :--- | :--- | :--- | :--- |
| 普通应用缓存 | `~/Library/Caches/<明确 Bundle ID>` | **R1** | 确认应用未运行后移入废纸篓 |
| Rust `target/` | `<工程根>/target/`（含 `Cargo.toml`） | **R1** | 确认无活跃 `cargo` 进程；优先按 `.fingerprint` 清理过期构建产物保留热缓存 |
| Agent Worktree | `~/.codex/worktrees/*`、`~/.claude/worktrees/*` | **R1 / R3** | 强制 `git status` 检查：干净且可弃用为 R1/R2；含未提交修改强制升 R3 |
| Agent 认证与历史 | `~/.codex/config.toml`、`~/.claude/projects/` 等 | **R4 / R3** | 严禁一键清空根目录，保护凭据与会话历史 |
| 本地大模型权重 | `~/.cache/huggingface/hub/*`、`~/.ollama/models/*` | **R2** | 按单个模型文件夹列出，需用户主动确认 |
| Xcode DerivedData | `~/Library/Developer/Xcode/DerivedData/*` | **R1** | 可再生，提示首次重开项目需重新索引 |
| Xcode Archives / 模拟器 | `~/Library/Developer/Xcode/Archives`、`CoreSimulator/Devices` | **R3** | 含发布符号或应用数据，默认不选 |
| 聊天数据库 / 密钥 | 微信数据库、`~/.ssh`、`~/.gnupg`、`Keychains` | **R4** | 硬编码红线禁止任何清理动作 |
| 用户文档 / 代码 / 媒体 | `~/Documents`、`~/Desktop`、`~/Projects` | **R0** | 只做空间事实展示与 Finder/Quick Look 跳转 |

### 9.2 立项已拍板基线清单（已定稿）

1. **最终应用命名**：确定使用 **SpaceGuard**。
2. **后台写入雷达策略**：`FSEvents` + `libproc` 进程反查**默认全天候常驻**（低功耗事件驱动，菜单栏保留一键暂停/恢复开关）。
3. **本机环境基线**：锁定 **macOS 14.0+ (Sonoma)** 与 **Apple Silicon（M 系列芯片）** 作为首要运行与调优基线。
4. **开发工程路径策略**：**不写死代码目录**，通过全盘账本扫描 + 标志文件（`Cargo.toml`、`package.json`、`.git` 等）跨任意自定义目录与授权外接盘动态发现。
5. **PhotoHarbor 联动契约**：按第 4.8 节预设的 `spaceguard://` ↔ `photoharbor://` 双向协议、Bundle ID 规范及可配置落地页先行固化，后续直接复用到 PhotoHarbor 打包配置中。
6. **多语言支持**：原生 `.xcstrings` + 多语言规则库，首发支持简体中文与 English，支持应用内切换语言并同步透传至 AI 解释器。
7. **线上策略安全热更新**：采用 Ed25519 签名的纯声明式多语言 JSON 规则包热更（严禁下发可执行代码、新规则默认不勾选、不可覆写硬编码 Denylist、支持一键回滚），快速适配新增软件与 AI Agent 的独特写盘习性。
8. **端内 AI 自定义入口与交互标准**：主流程完全依赖“规则库 + OTA 热更”零配置运行；端内实时 AI 作为可选自定义入口，统一遵循 Protocol v1（支持本地 Ollama/LM Studio 与远端 OpenAI 兼容接口、Keychain 托管密钥、强校验 JSON Schema、风险只升不降）。
