# SpaceGuard

面向 AI Coding Agent 与软件工程时代的 **macOS 磁盘洞察与可解释清理台**（Apple Silicon `arm64` · macOS 14.0+ · Swift 6 + SwiftUI/AppKit）。

项目坚持先回答“**空间在哪里、文件属于谁、为什么出现、能不能删、删了怎么恢复**”，再在门禁、实时身份复核与可撤销事务的前提下推进安全操作。

> [!NOTE]
> 当前主线提供的是面向内部验收的**只读能力与预演链路**，尚未开放对真实用户文件的清理、卸载、撤销、常驻后台全盘监控或线上规则热更。各阶段规划与实时状态见 [GitHub Issues](https://github.com/Lorwy/SpaceGuard/issues)。

---

## 当前主线内部验收包已可验证能力（只读）

以下能力可在用户显式选择目录或单个应用后，在当前主线内部验收包中进行只读验证：

- **手选目录空间地图**：显式选择本地目录后执行只读扫描、空间地图（Treemap）与目录树查看，支持 `(volumeID, fileID)` 硬链接物理块去重与 Apple TN3150 防云占位实体化（不自动全盘扫描）。
- **手选目录历史快照与变化（含总览「已存目录摘要」）**：将显式采集的快照仅写入应用自身的本机私有历史库（不修改用户源目录）；其中**增长页历史模式**支持跨时间窗口只读回看净变化、目录排行与存在变化，**总览页「已存目录摘要」**支持手选目录后只读查看已存用量、观测时间与可比较目录增长前五（不含存在变化）。
- **手选目录只读查重**：在用户显式选择的目录内执行精确重复文件只读分析与保留策略预览（不删除、不改写文件）。
- **单 App 元数据预览与受限缓存名称检查**：对单个用户确认的 `.app` 执行只读元数据查看，并在用户显式限定的缓存目录内进行只读名称线索预览。**该功能仅展示名称线索，不构成应用归属证明，也不执行卸载或清理。**
- **只读示例与预演页面**：主窗口中总览/增长的示例模式、清理预演与离线事务示例均基于合成示例或纯预演状态运行，不对真实用户文件产生副作用。

---

## 尚未开放为生产能力 / 内部实现与规划说明

以下能力目前仅在内部模块、离线/合成夹具或规划阶段存在，**尚未**在主窗口向真实用户数据开放，也不应被视为正式生产功能：

| 能力方向 | 关联任务 | 当前边界说明 |
| :--- | :--- | :--- |
| **后台全盘写入雷达（`FSEvents` + `libproc`）** | `#10` | 已有内部模块与合成夹具测试，主窗口尚未开启常驻后台全盘监控。 |
| **真实清理、废纸篓执行与不覆盖撤销** | `#11` / `#21` | 预检、执行器与撤销逻辑仅在离线/合成夹具及预演链路验证，默认适配器关闭，主窗口未开放对真实文件的删除或恢复。 |
| **软件完整卸载、应用归属图与残留治理** | `#12` / `#13` / `#14` | 归属图与残留分类为内部实现与受限夹具验证，未开放真实卸载、全盘残留扫描或归属清理；受限缓存名称检查仅展示名称线索，不等同于归属判定。 |
| **线上签名策略 OTA 热更与切换** | `#9` | 离线 Ed25519 验签、冲突拦截、回滚与传输门禁已在内部及离线夹具验收，线上生产规则分发与热更切换尚未开放。 |
| **PhotoHarbor 双向联动** | `#23` | 编解码与只读提示在内部模块和注入测试中验证，未注册系统 URL Scheme，未开放生产双向跳转。 |
| **可选端内 AI 解释 / 自然语言只读查询与只读 XPC** | `#16` / `#18` / `#24` | 内部模块与离线/脱敏夹具验证，不自动联网、不默认开启后台辅助服务。 |

---

## 本机内部离线验收包

仓库提供本地离线打包脚本（Refs `#125`），仅用于构建面向 **Apple Silicon、macOS 14+** 的**内部离线验收包**：

- 不安装、不上传、不公证、不对外发布，也不注册系统 URL Scheme；
- 临时 ad-hoc 签名仅作本机验收使用，不作为对外分发签名；
- 详细步骤与限制见 **[本机离线验收包说明 (`scripts/acceptance_build.md`)](./scripts/acceptance_build.md)**。

---

## 核心工程文档导航（Single Source of Truth）

- **[文档总览索引 (`docs/README.md`)](./docs/README.md)**
  1. **[01 — 产品与技术立项方案 (`01-SpaceGuard-立项方案.md`)](./docs/01-SpaceGuard-立项方案.md)**：痛点分析、竞品取舍、双端交互、七大核心算法、PhotoHarbor 联动、OTA 热更与 AI Protocol v1。
  2. **[02 — Swift 6 工程架构与模块契约 (`02-architecture-and-contracts.md`)](./docs/02-architecture-and-contracts.md)**：模块依赖拓扑、严格并发与零强解包规范、核心数据结构与安全契约。
  3. **[03 — 工程拆分计划与 GitHub Issue 清单 (`03-implementation-plan-and-issues.md`)](./docs/03-implementation-plan-and-issues.md)**：工程任务卡片、依赖 DAG、`Owned Paths` 与硬性验收标准。
- **高保真交互原型**：**[prototype/index.html](./prototype/index.html)**（零后端、`file://` 直开体验）
- **研发协作规范**：**[AGENTS.md](./AGENTS.md)** ｜ **[CONTRIBUTING.md](./CONTRIBUTING.md)**
- **离线验收打包说明**：**[scripts/acceptance_build.md](./scripts/acceptance_build.md)**

---

## 仓库目录结构（Monorepo Layout）

```text
SpaceGuard/
├── Package.swift                       # Swift 6.0 Package 清单 (macOS 14+)
├── Rules/                              # 出厂内置声明式多语言规则包 (built-in-rules.json)
├── Sources/
│   ├── SpaceGuardCore/                 # 公共契约模型、R0–R4 风险分级、HardcodedDenylist
│   ├── SpaceGuardStorage/              # SQLite WAL 持久化 Actor 与扫描/功能账本
│   ├── SpaceGuardScanner/              # 只读扫盘、APFS 物理块/硬链接去重、TN3150 防护
│   ├── SpaceGuardRadar/                # FSEvents / 增长窗口与恢复日志（内部模块，未开常驻监控）
│   ├── SpaceGuardRules/                # 声明式规则引擎、工程发现与离线 OTA 验签/回滚（内部模块）
│   ├── SpaceGuardDeletion/             # 预检、废纸篓执行与不覆盖撤销契约（默认适配器关闭）
│   ├── SpaceGuardUninstaller/          # 归属图与受限缓存名称线索观察（内部模块，未开卸载）
│   ├── SpaceGuardDedupe/               # 精确重复四级只读流水线与保留策略预览
│   ├── SpaceGuardAI/                   # 可选端内 AI Protocol v1 与只读筛选（内部模块）
│   ├── SpaceGuardXPC/                  # 默认关闭的最小只读辅助入口与权限模型（内部模块）
│   └── SpaceGuardApp/                  # SwiftUI + AppKit 主窗口与菜单栏界面
├── Tests/                              # 单元测试与合成文件系统安全夹具
├── docs/                               # 立项、架构契约与拆卡规范
├── prototype/                          # 零依赖交互原型
└── scripts/                            # 离线验收打包脚本与代码重复率棘轮门禁
```

---

## 研发进度

各阶段（Phase 0 – Phase 4）拆卡规划与依赖关系见 **[工程拆分计划 (`docs/03-implementation-plan-and-issues.md`)](./docs/03-implementation-plan-and-issues.md)**；**实时认领、审查与合入进度一律以 [GitHub Issues](https://github.com/Lorwy/SpaceGuard/issues) 为准**。

---

## 快速验证（Development Quick Check）

在 macOS 14.0+（Xcode 16 / Swift 6.0+）环境下运行本地门禁：

```bash
swift build
swift test
scripts/check_duplication.sh
```

---

## 参与贡献

本仓库采用 **多 AI Agent 并行研发 + 异构交叉审查** 协作模式：所有改动须在 `.worktrees/` 独立工作区的特性分支完成，禁止直推 `main` 与自审；经 **`chatgpt-dot`** 或 **`antigravity`** 独立异构审查通过（`APPROVED`）、本机适用门禁全绿且仓库保护条件满足后，仅以**普通合并提交（merge commit）**合入 `main`（保留贡献者原始提交、作者与 SHA，不得改用 Squash 或 Rebase 改写历史）。Commit 采用「Conventional Commits 英文类型前缀 + 中文描述」，完整规则见 [AGENTS.md](./AGENTS.md) 与 [CONTRIBUTING.md](./CONTRIBUTING.md#普通合并与核验)。
