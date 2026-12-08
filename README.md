# SpaceGuard

面向 AI Coding Agent 与软件工程时代的 **macOS 全磁盘洞察与可解释清理台**（Apple Silicon `arm64` · macOS 14.0+ · Swift 6 + SwiftUI/AppKit）。  
先完整回答“**空间在哪里、文件属于谁、为什么出现、能不能删、删了怎么恢复**”，再以 **R0–R4 风险门禁 + `lstat` TOCTOU 复核 + 废纸篓事务** 安全执行；支持 **FSEvents + `libproc` 全天候后台写入雷达**、**动态工程与 Rust `target/`/Agent Git Worktree 专项治理**、**Ed25519 签名多语言规则库 OTA 热更**、**可选端内 AI Protocol v1**，并与 **PhotoHarbor** 通过双向 URL Scheme 协同联动。

> [!NOTE]
> 项目处于 **Phase 0 工程初始化阶段**：立项定稿（v1.3）、高保真交互原型、Swift 6.0 Monorepo 骨架与 18 张 GitHub Issue 任务卡已就绪。最新进度见 [GitHub Issues](https://github.com/Lorwy/SpaceGuard/issues)。

---

## 核心工程文档导航（Single Source of Truth）

- **[文档总览索引 (`docs/README.md`)](./docs/README.md)**
  1. **[01 — 产品与技术立项方案 (`01-SpaceGuard-立项方案.md`)](./docs/01-SpaceGuard-立项方案.md)**：痛点分析、竞品取舍、双端交互、七大核心算法、PhotoHarbor 联动、OTA 热更与 AI Protocol v1。
  2. **[02 — Swift 6 工程架构与模块契约 (`02-architecture-and-contracts.md`)](./docs/02-architecture-and-contracts.md)**：9 个库 Target + 1 个 App Target 无环拓扑、严格并发与零强解包规范、核心数据结构与安全契约。
  3. **[03 — 工程拆分计划与 GitHub Issue 清单 (`03-implementation-plan-and-issues.md`)](./docs/03-implementation-plan-and-issues.md)**：全量 18 张原子化工程 Issue 卡片、依赖 DAG、`Owned Paths` 与硬性验收标准。
- **高保真交互原型**：**[prototype/index.html](./prototype/index.html)**（零后端、`file://` 直开体验）
- **研发协作规范**：**[AGENTS.md](./AGENTS.md)** ｜ **[CONTRIBUTING.md](./CONTRIBUTING.md)**

---

## 仓库目录结构（Monorepo Layout）

```text
SpaceGuard/
├── Package.swift                       # Swift 6.0 Package 清单 (macOS 14+)
├── Rules/                              # 出厂内置声明式多语言规则包 (built-in-rules.json)
├── Sources/
│   ├── SpaceGuardCore/                 # 公共契约模型、R0–R4 风险分级、HardcodedDenylist
│   ├── SpaceGuardStorage/              # SQLite WAL 持久化 Actor 与 10 张核心表
│   ├── SpaceGuardScanner/              # 全盘只读扫盘、APFS 物理块/硬链接去重、TN3150 防护
│   ├── SpaceGuardRadar/                # 全天候 FSEvents AsyncStream + libproc 突发进程反查
│   ├── SpaceGuardRules/                # 多语言 JSON 规则引擎、动态工程发现与 Ed25519 OTA 热更
│   ├── SpaceGuardDeletion/             # lstat TOCTOU 复核、废纸篓事务执行与冲突安全撤销
│   ├── SpaceGuardUninstaller/          # 多信号应用身份图、共享冲突阻断与废纸篓 Sentinel
│   ├── SpaceGuardDedupe/               # 精确重复四级流水线 (Size + 硬链接消重 + SHA-256)
│   ├── SpaceGuardAI/                   # 可选端内实时 AI (Protocol v1, Local/Remote, Keychain)
│   └── SpaceGuardApp/                  # SwiftUI + AppKit (NSOutlineView / Quick Look / MenuBarExtra)
├── Tests/                              # 单元测试与文件系统安全夹具
├── docs/                               # 立项、架构契约与 18 张拆卡规范
├── prototype/                          # 零依赖交互原型
└── scripts/                            # GitHub Issue 同步脚本与代码重复率棘轮门禁
```

---

## 研发进度（Phase 0 – Phase 4）

| 阶段 | 范围 | 状态 |
| :--- | :--- | :--- |
| **Phase 0（只读洞察底座）** | Core/Denylist（#1）、SQLite WAL（#2）、只读扫盘与 TN3150（#3）、App 壳层与菜单栏（#4）、Treemap/NSOutlineView（#5）、快照 Diff（#6） | `ISSUE-01` 开放认领，其余待解锁 |
| **Phase 1（安全清理与雷达）** | 事务删除（#7）、动态规则/Rust/Worktree（#8）、Ed25519 OTA 热更（#9）、FSEvents+libproc 雷达（#10）、CleanUI 与 PhotoHarbor 联动（#11） | 待 Phase 0 解锁 |
| **Phase 2（卸载与残留）** | 多信号身份图（#12）、废纸篓 Sentinel 与残留（#13）、卸载治理界面（#14） | 待解锁 |
| **Phase 3（精确去重与 AI）** | SHA-256 精确去重（#15）、端内 AI Protocol v1（#16） | 待解锁 |
| **Phase 4（性能与系统扩展）** | Apple Silicon `getattrlistbulk` 并发升级（#17）、最小白名单 XPC Helper 与 NL-to-SQL（#18） | 待解锁 |

---

## 快速验证（Development Quick Check）

在 macOS 14.0+ (Xcode 16 / Swift 6.0+) 环境下运行本地门禁：

```bash
swift build
swift test
scripts/check_duplication.sh
```

---

## 参与贡献

本仓库工作流程对齐 `RsPlayer` 并针对提效做放行优化，采用 **多 AI Agent 并行研发 + 异构交叉审查** 协作模式：所有改动须在 `.worktrees/` 独立工作区的特性分支完成，经 **`chatgpt-dot`** 或 **`antigravity`**（异构审查、禁止自审）审核通过且本地门禁全绿后，即可直接以 Squash 方式合入 `main`。Commit 采用「Conventional Commits 英文类型前缀 + 中文描述」，详见 [AGENTS.md](./AGENTS.md) 与 [CONTRIBUTING.md](./CONTRIBUTING.md)。
