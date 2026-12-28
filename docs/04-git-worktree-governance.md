# SpaceGuard — Git Worktree 治理与定期守护设计方案

> **适用版本**：`feat/git-worktree-governance` 起
> **技术基线**：macOS 14.0+ · Swift 6.0 Strict Concurrency · 零外部 SwiftPM 依赖 · 只进废纸篓绝不硬删 · 纯只读守护绝不自动删除

---

## 1. 背景与产品定位

在多分支并行审查与 AI Coding Agent（Codex、Claude Code、Cursor、Antigravity 等）工作流下，开发者本地往往积累大量已完成却未及时清理的 Git Worktree。每个 Worktree 除了源码副本，通常还包含独立的构建产物与依赖缓存（如 `.build`、`node_modules`、`target`、`.venv`、`DerivedData`），容易占据数十 GB 空间；而普通的目录清理工具无法判断代码是否已合入、是否仍有未提交修改，且直接删除会破坏主仓库 `.git/worktrees/` 元数据。

本能力内置于 **SpaceGuard App**，挂接在 **「开发环境」页（`DevEnvironmentManagerPage`）** 顶部并列子页切换（`开发工具与环境` ｜ `Git Worktree`），并与 **空间总览**、**暴增雷达**、**顶部状态栏哨兵** 及 **设置页** 形成温和联动守护闭环。

---

## 2. 核心架构与数据流

完全沿用 SpaceGuard 现有 4-Target 单向无环架构（`SpaceGuardCore` ← `SpaceGuardScanner` ← `SpaceGuardUninstaller` ← `SpaceGuardApp`）：

```mermaid
flowchart LR
    subgraph Uninstaller["SpaceGuardUninstaller (发现、只读探测与推荐引擎)"]
        Subproc["BoundedSubprocessRunner (安全子进程与真实 git 探测)"]
        Discovery["GitWorktreeScanner (POSIX 发现 + 共享 .git 去重计量)"]
        LocalGit["LocalGitWorktreeInspector (分支 / 脏状态 / 独有提交 / 活跃进程)"]
        RemoteCR["RemoteChangeRequestVerifier (GitHub + GitLab 双通道 PR/MR 核验)"]
        Recommender["WorktreeRecommendationEngine (智能推荐门禁)"]
        Discovery --> LocalGit --> RemoteCR --> Recommender
        Subproc --> LocalGit
        Subproc --> RemoteCR
    end

    subgraph App["SpaceGuardApp (清理执行、守护调度与 UI)"]
        Prefs["WorktreePreferences + KeychainTokenStore"]
        Cleaner["GitWorktreeCleaner (TOCTOU + 废纸篓 + prune + 分支策略)"]
        Monitor["WorktreeMonitorController (挂载于 AppShellState)"]
        DevUI["开发环境 → Git Worktree 子页"]
        Reminders["三端温和提醒 (总览 / 暴增雷达 / 状态栏哨兵)"]
        Settings["设置页 (授权目录 / 闲置天数 / 守护周期 / Token)"]
        Prefs --> Monitor
        Recommender --> Monitor
        Monitor --> DevUI
        Monitor --> Reminders
        DevUI --> Cleaner
        Cleaner --> Monitor
        Settings --> Prefs
    end
```

---

## 3. 核心设计契约

### 3.1 自动发现与不重复统计空间

- **授权开发目录**：
  - 默认自动扫描实际存在且可读的常见项目根目录（`~/Code`、`~/Projects`、`~/Developer`、`~/Workspace`、`~/Repos`、`~/git`）与常见 AI Agent Worktree 根目录（`~/.codex/worktrees`、`~/.claude/worktrees`、`~/.cursor/worktrees`、`~/.conductor/workspaces`）。
  - 支持用户在 **Git Worktree 子页** 与 **设置页** 通过目录选择器随时增删自定义授权目录，或独立开关默认目录；无权限目录温和记录跳过数量，不触发阻塞弹窗。
- **主仓库锚定与分组**：
  - 沿用 `getattrlistbulk` + `DatalessPolicyGuard`（Apple TN3150 防云实体化）高速遍历，遇到 `node_modules`、`.build`、`target`、`DerivedData`、`Pods`、`.venv` 等重型子目录立即剪枝。
  - 发现主仓库 `.git/worktrees/*`（同时兼容 bare repo 的 `worktrees/*`）即读取 `gitdir` 反向关联全部 Worktree，按**主仓库（项目）折叠分组**展示；主工作区本体永不可选删。
  - **严格排除 Git Submodule**：核验工作区 `.git` 文件的 `gitdir:` 指向 `.../.git/worktrees/<id>`，绝不把 `.../.git/modules/<name>` 误判为 Worktree。
- **不重复统计主仓共享 `.git` 数据**：
  - 每个关联 Worktree 的本地占用仅统计其自身工作目录内的独立文件占用（基于 `FileIdentity` 硬链接去重，并单独拆分构建产物占用），**绝不把主仓库共享的 `.git/objects` 计入任何 Worktree**。
  - 当 Worktree 嵌套在主仓库目录内（如 `<repo>/.worktrees/*`）时，主仓与各 Worktree 路径互不重复累计。

---

### 3.2 单条 Worktree 的 7 项核心指标

| 指标 | 展示内容 | 采集方式 |
| :--- | :--- | :--- |
| **分支** | 本地分支名或 `Detached @ <short-sha>` | 解析 `.git/worktrees/<id>/HEAD` |
| **最后活动时间** | 距今相对时间；超过闲置阈值（默认 **7 天**，可配置）标记「闲置」 | 取 `index`、`HEAD`、最近提交时间与目录修改时间的最大值 |
| **已合入状态** | `已合入` / `PR/MR 进行中` / `关闭未合入` / `未合入` / `无法联网核验` | 本地 `merge-base --is-ancestor` + 远端 `[gone]` + 联网 PR/MR 状态与 SHA 一致性比对 |
| **未提交修改** | `M 已修改` / `A 已暂存` / `? 未跟踪` 精确计数，或「工作区干净」 | `git --no-optional-locks status --porcelain` |
| **独有提交** | 相对默认主分支未合入提交数 + 未推送提交数 | `git rev-list --count <base>..HEAD` 与 `@{upstream}..HEAD` |
| **关联 PR / MR** | `PR #123`（GitHub）或 `MR !123`（GitLab）+ 状态 + 标题（可浏览器打开） | 按仓库单次批量查询 + 内存 TTL 缓存防限流 |
| **本地占用大小** | 独立可释放空间（不含共享 `.git` 对象库），附注构建产物占比 | 后台并发 `getattrlistbulk` 计量，列表先行秒出 |

> **只读子进程安全红线**：调用前先探测本机真实 `git` 路径（Homebrew / Xcode CLT / Xcode.app），未安装时优雅降级且绝不触发 macOS Xcode CLT 安装弹窗；所有只读命令固定注入 `--no-optional-locks`、`GIT_TERMINAL_PROMPT=0`、`GCM_INTERACTIVE=never`，带超时中止与 64 KiB 输出截断，绝不争抢 IDE/Agent 的 `.git/index.lock`。

---

### 3.3 GitHub + GitLab（含自建实例）双通道核验

- **平台与自建域名识别**：
  - 解析 `origin` SSH / HTTPS URL，完整支持 GitLab 多级子组路径（`group/subgroup/.../repo`）与自定义 SSH 端口；
  - 优先匹配 `github.com` / `gitlab.com`；自动读取 `~/.config/gh/hosts.yml`（GitHub Enterprise）与 `~/.config/glab-cli/config.yml`（自建 GitLab）；同时支持设置页手工配置自建主机平台映射。
- **双通道认证策略**：
  1. **通道 1（零配置优先）**：本地已登录的 `gh`（GitHub）或 `glab`（GitLab）CLI 按仓批量查询；
  2. **通道 2（免装 CLI 兜底）**：Swift 原生 `URLSession` 直连 GitHub REST API / GitLab REST API v4，使用用户按域名存于 **macOS Keychain** 的只读 Token（GitLab 仅需 `read_api`），绝不落盘明文、不写日志；
  3. **离线 / 无凭据降级**：标为「无法联网核验」，绝不默认勾选。
- **防分支复用与合入后追加提交**：
  - PR/MR 为 `MERGED` 时，必须核验本地 `HEAD` 与 PR/MR 的 `headSHA` 一致（或已是 `merge_commit_sha` / 默认主分支祖先）；若存在合入后新增提交或同名分支复用，立即阻断默认勾选并显式标注。

---

### 3.4 智能推荐与默认勾选规则

- **默认勾选（满足全部条件）**：
  1. 非主工作区；
  2. 工作区干净（0 修改、0 暂存、0 未跟踪）；
  3. 无活跃任务（无 `git worktree lock` 锁、Darwin `proc_pidinfo` 未检测到活跃进程 CWD 占用、非近 15 分钟刚活跃）；
  4. **失效元数据（目录已缺失）**，或 **已确认合入**（绑定远端的仓库必须联网核验 PR/MR `MERGED` 且 SHA 一致；纯本地无远端仓库需已合入本地主分支）。
- **绝不默认勾选（均明确标注原因）**：
  - 绑定远端但**无法联网核验**（即使本地 `merge-base` 显示已合入本地 `main`，仍坚持宁漏不误，交由用户确认）
  - 关联 PR/MR 为 `OPEN` 或 `CLOSED` 未合入
  - 存在未提交修改 / 未跟踪文件 / 未合入独有提交
  - 合入后存在新提交 / 活跃任务占用 / 已锁定
  - 长期闲置（默认 ≥ 7 天，可配置）但未合入

---

### 3.5 一键安全清理与分支处理

1. **确认清单**：展示选中 Worktree、预计可释放总空间；若包含用户手动勾选的未核验/脏/未合入项，高亮二次风险提示。
2. **清理前实时 Fail-Closed 复核**：重跑完整 `git status --porcelain=v1 -z --untracked-files=all --ignored=matching`（SHA-256 证据比对）、完整无剪枝嵌套 `.git` 复核、双端授权根校验、活跃进程与锁校验，以及 `SafeTrashPathVerifier` + `HardcodedDenylist` + `FileIdentity` 防符号链接逃逸；任何变化、截断或读取失败立即拦截跳过。
3. **废纸篓移走 + 单条目元数据移入废纸篓**：绝不执行全仓 `git worktree prune`（防止波及未选缺失工作区），先将工作区目录移入废纸篓，再将确切单条 `.git/worktrees/<adminName>` 元数据目录移入废纸篓；缺失目录在复核 `HEAD`/`index`/`logs/HEAD` 未变化后仅移走对应单条元数据目录。
4. **可选清理已合入本地分支**（默认关闭）：实时核验所有剩余 Worktree 未检出该分支、非真实默认分支且 ref SHA 与冻结快照一致后，仅执行标准安全 `git -C <mainRepo> branch -d <branch>`（绝不调用绕过检出保护的 `update-ref -d` 或 `-D`）。
5. **远端分支默认不动（首版不提供远端删除）**：首版彻底禁用远端分支删除操作，绝不修改任何远端引用；后续若需开放，须建立独立的远端目标 URL、实时远端 ref 与期望 SHA 条件保护协议。

---

### 3.6 定期守护与三端温和提醒

- **纯只读低耗调度**：默认每 **6 小时**巡检（启动后延迟 30 秒首巡，支持 `关闭 / 每 6 小时 / 每天 / 每周`），闲置阈值默认 **7 天**（可配置）；复用 `SystemLoadMonitor` 在 CPU ≥ 55% 或热节流时自动推迟，后台线程使用 `.background` QoS + `IOPOL_THROTTLE`。
- **增量发现与快照持久化**：通过 `LocalStatePersistence` LZFSE 原子落盘上次守护摘要与已见指纹，准确标记「新增可清理工作区」并在重启后秒恢复摘要。
- **三端克制露出（无可清理项或处于暂缓期时完全隐身）**：
  - **空间总览（`OverviewPage`）**：展示「Git Worktree 定期守护」卡片（可清理数、新增数、预计可释放 GB、「前往清理」直达按钮、「暂缓 7 天」）。
  - **状态栏哨兵（`MenuBarSentinelView`）**：紧凑一行提示 `发现 N 个可清理 Worktree · 可释放 X.X GB`，点击唤起主窗口直达 Git Worktree 子页。
  - **暴增雷达（`BurstRadarView`）**：顶部温和提示条 + 暴增条目路径若命中已知 Worktree，自动贴 `Worktree` 胶囊标签并支持一键跳转定位。
