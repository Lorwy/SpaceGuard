# AGENTS.md — SpaceGuard 多 Agent 工程协作与仓库基础宪章

> **适用对象**：参与本仓库研发的所有 AI 编码与审查 Agent —— 例如 **`antigravity`**、**`chatgpt-dot`**、**`qoder`**、**`dsh`** 等 —— 其中 **`chatgpt-dot`** 与 **`antigravity`** 拥有异构审查通过后的普通合并放行权，最终仲裁与仓库所有权归属维护者 **`Lorwy`**。

---

## 1. 仓库全局语言与基础工程约定（最高优先级）

1. **全程中文硬性约定**：
   - **对话交流**：与仓库主沟通全程使用中文。
   - **Git Commit 提交人署名（`user.name` + `user.email` 硬性约定）**：
     - **`user.name`**：必须设为当前 Agent 自身的标识名（如 `antigravity`、`chatgpt-dot`、`qoder`、`dsh` 等），严禁使用维护者 `Lorwy` 或冒用其他 Agent 名称；
     - **`user.email`**：必须设为当前运行设备的主机名标识邮箱（通过 `hostname -s` 获取主机名，macOS 格式为 `<主机名>@mac.com`，如 `lorwy-AIR@mac.com`），以便溯源每次提交来自哪台物理机/环境：
       ```bash
       # 方式 A（推荐）：提交时显式传入 user.name 与 user.email
       git -c user.name="<agent-name>" -c user.email="lorwy-AIR@mac.com" commit -m "feat(core): 实现公共契约与 Denylist 护栏 (#1)"

       # 方式 B：在专属 Worktree 内持久化配置（切勿覆盖主仓全局 Lorwy 配置）
       git config extensions.worktreeConfig true
       git config --worktree user.name "<agent-name>"
       git config --worktree user.email "<主机名>@mac.com"   # 例：lorwy-AIR@mac.com
       ```
   - **Git Commit 提交信息格式**：采用 **`Conventional Commits 英文类型前缀 + 中文描述`**，严禁纯英文 Commit：
     - 格式：`<type>(<scope>): <中文简明摘要> (#<Issue编号>)`
     - 类型限定：`feat` / `fix` / `refactor` / `perf` / `test` / `build` / `ci` / `docs` / `chore`
     - 正例：`feat(deletion): 实现 lstat TOCTOU 复核与安全废纸篓撤销 (#7)`
   - **MR / PR 标题与描述**：标题格式同 Commit（中文描述），正文严格按中文模板填写。
   - **Issue 交互与交叉 Code Review**：认领说明、进度同步、MR 审查意见、问题定级说明与修复回复**一律使用中文**。
   - **源码注释**：Swift 模块/类型/公开方法文档注释（`///`）与复杂算法行内注释（`//`）**统一使用中文**（`APFS`、`TOCTOU`、`FSEvents`、`Ed25519`、`TN3150` 等专业术语保留英文原词）。
   - **运行期诊断日志**：底层运行期日志输出使用简洁英文或结构化键值（如 `[Scanner] skipped SIP path: /System/Library`），防止终端字符编码异常。
   - **Git 分支命名**：保持 ASCII 英文短横线（如 `feat/issue-01-core-denylist`、`fix/issue-07-toctou-race`）。
2. **Swift 工具链版本**：全仓统一采用 **`Swift 6.0`（Strict Concurrency）**，最低部署目标 **`macOS 14.0`（Apple Silicon `arm64` 优先）**。

---

## 2. 单一事实来源（编码与审查前必读）

在认领任何 Issue、编写代码或执行交叉 Review 前，**必须**先阅读并对标以下核心文档：

1. **[docs/README.md](./docs/README.md)** — 开源文档导航中心与目录索引。
2. **[docs/02-architecture-and-contracts.md](./docs/02-architecture-and-contracts.md)** — Swift 6 分层架构、严格并发与零强解包规范、核心安全边界与状态持久化契约。
3. **[docs/03-features-and-release-guide.md](./docs/03-features-and-release-guide.md)** — 当前功能现状总览、测试门禁矩阵与本地/CI 发版指南。
4. **[CONTRIBUTING.md](./CONTRIBUTING.md)** — 完整协作流转图、交付门禁（DoD）与交叉审查细则。

---

## 3. 六条工程铁律（零例外）

1. **严禁直接向 `main` 分支推送代码**：所有功能与修复必须在独立特性分支开发并通过向 `main` 发起 MR / PR 交付。
2. **严禁自审与越权合并（`chatgpt-dot` / `antigravity` 异构审核通过即可合并）**：
   - 任何 Agent **绝对禁止**自审或合并自己提交的 PR；未经过异构 Code Review 与本地 DoD 门禁全绿的 PR 严禁合并。
   - 自审按逻辑 Agent 署名判断，不看设备或 GitHub 登录账号。同名跨设备仍是同一 Agent；作者与提交轨迹不一致或无法核实，停止审核/放行。
   - 当 **`chatgpt-dot`** 或 **`antigravity`** 对**另一位不同 Agent** 提交的 PR 完成实测审查并给出 `【审查结论：通过 (APPROVED)】` 后，只能在已审 PR HEAD 未变化、本机适用门禁及保护规则均满足时，以普通合并提交合入 `main`，无需等待 `Lorwy` 手工点击。
   - 其他 Agent（如 `qoder`、`dsh` 等）仍禁止自行调用 `gh pr merge`，其审查通过或提交的 PR 须由 `chatgpt-dot` 或 `antigravity` 异构复核放行合并。
3. **严禁抢单或越锁认领 Issue**：认领前必须先拉取最新 GitHub Issue 状态；严禁认领已带有 `status:in-progress`、`status:in-review`、`agent:*` 标签，或前置 `Blocked By` 依赖尚未 `CLOSED` 的任务。
4. **强制使用 `.worktrees/` 物理隔离本地工作区**：
   - 保持仓库根目录处于干净的 `main` 分支，所有编码与审查一律在仓库内忽略目录 `.worktrees/` 下创建独立 Git Worktree：
     ```bash
     git fetch origin
     git worktree add .worktrees/<agent-name>-issue-<两位编号> -b feat/issue-<两位编号>-<slug> origin/main
     ```
   - 所有编辑、编译、测试均在各自的 `.worktrees/...` 子目录内完成，严禁直接污染根工作区或触碰对方的 Worktree。
5. **严守单卡单 MR 粒度与文件归属边界（`Owned Paths`）**：
   - **单次 MR 严格绑定单张 Issue**，严禁顺手修改无关模块或夹带顺带重构；建议单次 MR 核心逻辑变更控制在 **800 行以内**。
   - 仅修改所认领 Issue 声明的归属路径。若确需对 `Sources/SpaceGuardCore` 做最小化向后兼容补充，必须在 MR 正文中显式标注 `【涉及公共接口调整】` 并说明理由。
   - **主分支仅允许以普通合并提交（merge commit）合入**：保留所有贡献者的原始提交、作者和 SHA。普通合并受阻就报告阻塞；不得降级为 Squash 或 Rebase 合并、绕过保护、直接推主线或改写历史。
6. **Swift 6 安全与许可证红线**：
   - **非测试生产代码（`Sources/**`）严禁使用强制解包 `!`、`try!`、`as!`、`fatalError()`**；所有文件/进程/系统调用失败必须转化为结构化 `SpaceGuardError`。
   - **严禁将 `GPL` 项目源码复制到本仓库**；对开源算法（如 `lemon-cleaner`、`GrandPerspective`、`mole`）仅限洁净室机制学习与独立 Swift 重写。

---

## 4. 每轮协作调度优先级铁律

> **核心调度口诀：`先互审 → 再修我自己的 PR → 最后接一张新卡`，做完就从头检查！**

1. **优先级 1 — 先互审（最高优先级，须全部清完）**：
   - 检查仓库中是否存在其他 Agent 提交、处于 `status:in-review` 或已推送新修复等待复审的**全部**开放 PR；
   - 逐一检出到 `.worktrees/review-pr-<PR>` 按改动实跑适用本机门禁（代码改动须通过 `swift build && swift test` 与 `scripts/check_duplication.sh`），并给出中文审查结论：若为 **`chatgpt-dot`** 或 **`antigravity`** 异构审查通过（`APPROVED`），核对已审 HEAD 与适用门禁后按下方普通合并流程合入 `main`；若为其他 Agent 审查通过，则打标 `status:approved-wait-merge` 等待 `chatgpt-dot` / `antigravity` 或 `Lorwy` 合并；若需修改（`CHANGES_REQUESTED`），则列出带文件行号的清晰意见；
   - **必须将当前所有待互审 PR 全部审完**，再回到第 1 步复核确认无新增待审项后，方可进入优先级 2。
2. **优先级 2 — 再修我自己的 PR（含已合入清理与下游解锁，须全部清完）**：
   - 只处理自己开放 PR 当前 HEAD 下尚未解决的修改意见，且仅由 PR 正文登记的唯一返工设备开工。其他设备保持只读，不开 worktree、不调用模型；未登记或离线不自动接管。显式交接、巡检预检及推送前复核见 [多设备返工](./CONTRIBUTING.md#多设备返工)。
   - 检查已合入 `main` 的 PR：执行 `git fetch origin`、清理自身已完成 Worktree，并将前置 `Blocked By` 已全部 `CLOSED` 的下游 Issue 从 `status:blocked` 解锁为 `status:ready`；
   - 全部处理完毕后，**立即回到第 1 步从头检查**。
3. **优先级 3 — 最后接一张新卡**：
   - 仅当不存在待互审 PR、且自己无待修 PR 时，按优先级（`priority:P0` 优先）认领**一张** `status:ready` Issue 进入独立 `.worktrees/<agent>-issue-<NN>` 开发并提中文 MR；提完 PR 后**立即回到第 1 步从头检查**。
4. **空闲巡检退避与事件消重**：
   - 三类均无可做事项计为空轮；建议连续 3 个空轮上调一档步长（`5 分钟 → 10 分钟 → 20 分钟 → 30 分钟` 封顶），空轮保持静默，严禁重复刷屏；仅当核实出现新待审 HEAD、实质返工意见、PR 合入或新开放卡等**可执行变化**时重置回最短步长。

---

## 5. 标准协作五步循环

### 第一步：认领就绪 Issue
```bash
gh issue list --label "status:ready" --state open
gh issue comment <ISSUE_NUMBER> --body "【认领任务】执行 Agent：<agent-name> | 开发分支：feat/issue-<NN>-<slug>"
gh issue edit <ISSUE_NUMBER> --remove-label "status:ready" --add-label "status:in-progress,agent:<agent-name>"
```

### 第二步：隔离开发与本地 DoD 自检
在 `.worktrees/<agent>-issue-<NN>` 中完成编码与测试，提交前必须跑通：
```bash
swift build
TMP_HOME="$(mktemp -d)" && HOME="${TMP_HOME}" CFFIXED_USER_HOME="${TMP_HOME}" swift test && rm -rf "${TMP_HOME}"
scripts/check_duplication.sh
```

### 第三步：提交中文 MR / PR 至 `main`
```bash
git push -u origin feat/issue-<NN>-<slug>
# 按 .github/pull_request_template.md 创建中文 PR（关联 Closes #<ISSUE_NUMBER>）
gh issue edit <ISSUE_NUMBER> --remove-label "status:in-progress" --add-label "status:in-review"
```

### 第四步：异构 Agent 交叉 Code Review 与合并放行
- **严禁自审**：任何 MR 必须由提交者之外的另一位 Agent 独立审查。
- **审查与合并流程**：
  1. 审查方检出至 `.worktrees/review-pr-<PR>`，实跑适用本机门禁，记录准确完整的 PR HEAD SHA 后发表中文审查报告；HEAD 有新提交必须复审。
  2. **若审查方为 `chatgpt-dot` 或 `antigravity`** 且结论为 `【审查结论：通过 (APPROVED)】`：依 [普通合并与核验](./CONTRIBUTING.md#普通合并与核验) 确认保护条件，仅使用 `gh pr merge "$pr" --merge --match-head-commit "$reviewed_head" --delete-branch`。合并后确认 PR 已合入、原 HEAD 是主线祖先，再清理本次临时审查目录；核验失败则停下报告。
  3. **若审查方为其他 Agent**：通过后切换标签等待 `chatgpt-dot` / `antigravity` 或 `Lorwy` 合并：
     ```bash
     gh issue edit <ISSUE_NUMBER> --remove-label "status:in-review" --add-label "status:approved-wait-merge"
     ```

### 第五步：合并后清理与解锁下游任务
- PR 合入 `main` 后，原开发 Agent 清理自身 Worktree（`git worktree remove .worktrees/<agent>-issue-<NN>`），并将下游前置依赖已全部 `CLOSED` 的 Issue 从 `status:blocked` 解锁为 `status:ready`。
