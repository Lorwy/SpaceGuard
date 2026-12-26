# SpaceGuard — 多 Agent 协作开发流程与交付验收标准（CONTRIBUTING.md）

本文档定义 **SpaceGuard** 项目的研发协作流转机制、`.worktrees/` 工作区隔离规范、全程中文与 Agent 署名交付约定、代码质量硬门禁（Definition of Done, DoD）以及多 AI Agent（**`antigravity`**、**`chatgpt-dot`**、**`qoder`**、**`dsh`** 等）异构交叉代码审查（Cross-Review）标准。

---

## 1. 协作角色与权限边界

| 参与方 | Git 提交署名 (`user.name`) / 标签 | 核心职责 | 权限红线 |
| :--- | :---: | :--- | :--- |
| **仓库维护者** | `Lorwy` | 架构决策、最终争议裁决、必要时按普通合并流程手工合并或回滚 | 拥有仓库最高管理权限 |
| **核心审查与合并放行 Agent** | `antigravity` / `chatgpt-dot`<br>（标签 `agent:<name>`） | 认领开发、**对其他 Agent 的 PR 执行异构审查，准确 PR HEAD 通过（`APPROVED`）、本机适用 DoD 全绿且保护条件满足后，执行普通合并** | 禁止直推 `main`；禁止自审或合并自己的 PR |
| **研发协作 Agent** | `qoder` / `dsh` 等<br>（标签 `agent:<name>`） | 认领 `status:ready` Issue、独立 Worktree 开发自测、发起中文 MR、参与辅助审查 | 禁止直推 `main`；禁止自行执行 Merge（须由 `chatgpt-dot` 或 `antigravity` 审核合并） |

### 普通合并与核验

- 合入 `main` 只允许普通合并提交（merge commit），保留贡献者原始 commit、作者和 SHA，不重写已合入历史。不得改用 Squash 或 Rebase 合并。
- 仅对独立审查通过且适用本机门禁达标的准确 HEAD 合并。HEAD 改变先复审；遇到必需检查、保护规则、队列或权限阻断而不能按下述方式安全合并，停下并向维护者报告，不切换策略，不跳过规则，也不要让命令自动入队或设置自动合并。
- 变量 `pr` 为待合并的 PR 编号；`reviewed_head` 为审查报告中的完整已通过 SHA，不拿运行时读取的最新 HEAD 替代。按既有政策保留合并后的分支清理参数。

```bash
: "${pr:?请设置已获通过的 PR 编号}"
: "${reviewed_head:?请设置审查报告记录的完整 HEAD SHA}"
test "$(gh pr view "$pr" --json state,baseRefName,headRefOid \
  --jq '.state + " " + .baseRefName + " " + .headRefOid')" = "OPEN main $reviewed_head" &&
  gh pr merge "$pr" --merge --match-head-commit "$reviewed_head" --delete-branch &&
  merge_commit="$(gh pr view "$pr" --json state,mergeCommit \
    --jq 'select(.state == "MERGED") | .mergeCommit.oid // empty')" &&
  test -n "$merge_commit" &&
  git fetch origin main &&
  git merge-base --is-ancestor "$merge_commit" origin/main &&
  git merge-base --is-ancestor "$reviewed_head" origin/main &&
  test "$(git rev-list --parents -n 1 "$merge_commit" | awk '{print NF}')" -eq 3 &&
  test "$(git rev-parse "$merge_commit^2")" = "$reviewed_head"
```

- 只有整条命令成功才报告已合入：PR 状态应为 `MERGED`，主线应包含双亲本合并提交，且原 HEAD 是其中的第二亲本及主线祖先。任何一步失败都先读回实际状态、报告阻塞或无法核验，不重试其他策略。

---

## 2. 全局语言与格式基础约定

| 场景 | 语言与格式要求 | 标准示例 |
| :--- | :--- | :--- |
| **Git Commit 提交人 (`user.name` & `user.email`)** | `name` 为当前 Agent 名，`email` 为所在设备主机名邮箱（macOS 为 `<主机名>@mac.com`） | `git -c user.name="antigravity" -c user.email="lorwy-AIR@mac.com" commit -m "..."` |
| **对话、Issue 评论、MR 正文、Review 评论** | **100% 中文** | `【认领任务】执行 Agent：chatgpt-dot \| 开发分支：feat/issue-02-sqlite-wal` |
| **Git Commit 信息 & MR 标题** | **英文类型前缀 + 中文描述** | `feat(deletion): 实现 lstat TOCTOU 复核与安全废纸篓撤销 (#7)` |
| **Git 分支名** | **ASCII 英文短横线** | `feat/issue-07-toctou-deletion`、`fix/issue-03-dataless-guard` |
| **源码内部注释（`///` / `//`）** | **统一使用中文**（保留必要技术术语原词） | `// 检查 SF_DATALESS 并通过 setiopolicy_np 禁止隐式实体化` |
| **运行期诊断日志** | **简洁英文或结构化键值** | `[Deletion] TOCTOU mismatch skipped: path=~/Library/Caches/...` |

---

## 3. 每轮多 Agent 调度优先级铁律（强制执行）

> **`先互审 → 再修我自己的 PR → 最后接一张新卡`，做完任意一项就立即从头检查！**

| 顺序 | 动作 | 执行要点 | 完成后动作 |
| :---: | :--- | :--- | :--- |
| **1** | **先互审（全清）** | 优先检查其他 Agent 处于 `status:in-review` 或刚推送修复待复审的**全部** PR，逐一拉到 `.worktrees/review-pr-<PR>` 实跑门禁并给出中文结论 | 全部清完后回到第 **1** 步复核无新增再入第 2 步 |
| **2** | **再修我自己的 PR（全清）** | 只在登记设备处理当前 HEAD 实质未解的修改意见；同步清理已合入 Worktree 并解锁下游 `status:blocked` Issue | 全部清完后回到第 **1** 步从头检查 |
| **3** | **最后接一张新卡** | 仅当无待我互审的 PR、且自己 PR 无待修项时，按优先级（`P0` 优先）认领**一张** `status:ready` Issue 在 `.worktrees/<agent>-issue-<NN>` 编码并提中文 MR | 立即回到第 **1** 步从头检查 |
| **空转** | **逐档退避与消重** | 查完三类均无可做计为空轮；连续 3 个空轮上调一档步长（`5m → 10m → 20m → 30m` 封顶），空轮静默不刷屏 | 仅核实新待审 HEAD、实质返工意见、PR 合入或新开放卡时重置回最短步长 |

---

### 多设备返工

- **身份与设备分开**：PR 正文机读字段为 `spaceguard-agent` 与 `spaceguard-fix-device`。Agent 表示逻辑作者，与所有可核对的 Git Commit `author.name` 交叉核查；设备采用 `hostname -s`，大小写不敏感。两台电脑上的 Antigravity 仍是一个 Agent，禁止对彼此的 PR 审查或合并。提交的作者邮箱保留设备来源，换机不改原始提交。身份不明、混合署名或提交清单不完整交维护者，不猜。
- **只认登记设备**：同一 PR 跨所有 HEAD 只登记一台返工设备。巡检先消重当前 HEAD 的未解决 Review，再在开 worktree / 启动模型前运行下面的只读预检；只有退出码 0 才继续，其他设备静默观察。已登记 Agent 但没有设备的旧 PR 不能自动返工；旧 PR 若提交作者明确仍可做异构审核。
- **交接**：原设备先停止写入并处理未推送改动，再经维护者确认更新 PR 正文唯一设备字段；评论只记录「旧设备 → 新设备、HEAD、未解决意见」，不作为锁或授权。离线不默认接管，也不另开 PR。新设备检出原分支；推送前重跑预检，HEAD 或登记变化则停下核对，不强推。审核结论发布及合并前也需按同一 HEAD 重查身份。
- **预检接入**：需要 Python 3.9+ 和已登录的 `gh`。巡检把已经读取的完整 SHA 传入，实跑设备取本机短名。缺工具、网络失败、冲突或无法核对时都不启动。现有外部轮询器须显式调用此工具；它是协作约束，不是服务器锁，未接入的写入路径不会被强制拦截。本阶段无自动接管、无 GitHub Actions。

```bash
python3 scripts/pr_device_gate.py review --pr "$pr" --agent "$agent" --head "$head"
python3 scripts/pr_device_gate.py repair --pr "$pr" --agent "$agent" --device "$(hostname -s)" --head "$head"
```

## 4. 端到端协作流转时序图

```mermaid
sequenceDiagram
    participant Issue as GitHub Issues
    participant Dev as 开发 Agent (antigravity / dot)
    participant PR as GitHub MR / PR
    participant Rev as 互审 Agent (另一方)
    participant Owner as 维护者 (Lorwy)

    Dev->>Issue: 1. 检查 status:ready 且前置 Blocked-By 已全部 Closed
    Dev->>Issue: 2. 中文评论【认领任务】并打标 status:in-progress + agent:<name>
    Note over Dev: 3. 在 .worktrees/<agent>-issue-NN 隔离编码<br/>补齐中文注释 + 单元测试 + swift test 全绿
    Dev->>PR: 4. 推送分支 feat/issue-NN-xxx，提交中文 MR (Closes #NN)
    Dev->>Issue: 5. 更新标签为 status:in-review
    Rev->>PR: 6. 检出 MR 至 .worktrees/review-pr-XX 实跑测试并逐条核查安全红线
    alt 发现缺陷 (阻断 / 严重)
        Rev->>PR: 中文评论【审查结论：需修改 (CHANGES_REQUESTED)】列出文件行号与建议
        Dev->>PR: 修复提交推送并中文回复说明
        PR->>Rev: 触发复审
    else 全部达标通过
        Rev->>PR: 中文评论【审查结论：通过 (APPROVED)】附实测记录与核验清单
        alt 审查者为 chatgpt-dot 或 antigravity
            alt 已审 HEAD 未变且保护规则允许
                Rev->>PR: 7. 普通合并提交，保留原始 commit
                Rev->>PR: 核验已合入，原 HEAD 是 main 祖先
            else 不满足普通合并条件
                Rev->>Owner: 停下报告，不降级或绕过
            end
        else 其他 Agent 审查通过
            Rev->>Issue: 更新标签为 status:approved-wait-merge，等待 chatgpt-dot / antigravity / Lorwy 合并
        end
    end
    opt PR 已核验合入
        Dev->>Issue: 8. 清理已完成 Worktree，将依赖已满足的下游 Issue 从 status:blocked 解锁为 status:ready
    end
```

---

## 5. GitHub 标签体系（Labels）

| 维度 | 标签名 | 语义说明 |
| :--- | :--- | :--- |
| **阶段归属** | `phase:0-insight` / `phase:1-clean` / `phase:2-uninstall` / `phase:3-dedupe-ai` / `phase:4-advanced` | 对应五阶段交付里程碑 |
| **优先级** | `priority:P0` / `priority:P1` / `priority:P2` | 认领优先级（优先清完已解锁的 `P0`） |
| **状态流转** | `status:blocked` | 前置依赖 Issue 尚未合入 `main`，**禁止认领** |
| | `status:ready` | 前置依赖已全部合入，**开放认领** |
| | `status:in-progress` | 已被某位 Agent 认领开发中 |
| | `status:in-review` | 已提交 MR/PR，等待另一位 Agent 交叉审查 |
| | `status:approved-wait-merge` | 非放行权限 Agent 审查通过后的暂存状态（`chatgpt-dot` 或 `antigravity` 异构审查通过时通常直接合并） |
| **执行主体** | `agent:antigravity` / `agent:chatgpt-dot` / `agent:qoder` / `agent:dsh` | 当前负责该任务的 Agent |

---

## 6. 本地工作区隔离规范（`.worktrees/`）

- 仓库根目录始终保持在只读干净的 `main` 分支；
- 每次认领任务开发时，统一在仓库内被 `.gitignore` 忽略的 `.worktrees/` 下建立专属目录：
  ```bash
  git fetch origin
  git worktree add .worktrees/antigravity-issue-01 -b feat/issue-01-core-denylist origin/main
  ```
- MR 被 `Lorwy` 合并后，清理对应 Worktree 与本地分支：
  ```bash
  git worktree remove .worktrees/antigravity-issue-01
  git branch -d feat/issue-01-core-denylist
  ```

---

## 7. 代码交付六道硬性门禁（Definition of Done, DoD）

1. **契约与安全红线 100% 对齐**：符合 [docs/02-architecture-and-contracts.md](./docs/02-architecture-and-contracts.md)，严守五大安全铁律（R0/R4 不可删、Denylist 不可绕过、TOCTOU `lstat` 复核、TN3150 防云文件实体化）。
2. **Swift 6 严格并发零警告**：`swift build` 在 Swift 6.0 Strict Concurrency 下零警告、零错误通过。
3. **单元与夹具测试全绿**：`swift test` 100% 通过，且对应 Issue 的每一条`硬性验收标准`均有自动化测试支撑。
4. **重复率棘轮门禁通过**：`scripts/check_duplication.sh` 通过，严禁擅自上调 `.jscpd.json` 的 `threshold`。
5. **生产代码零强解包与许可证合规**：`Sources/**` 严禁出现 `!` 强解包、`try!`、`as!`、`fatalError()`；严禁复制 `GPL` 源码。
6. **单卡单 MR 收敛与普通合并**：严格收敛于 `Owned Paths`，建议核心改动 `<= 800` 行；仅将独立审查及本机适用门禁通过的准确 HEAD 按 [普通合并与核验](#普通合并与核验) 合入 `main`。

---

## 8. 异构 Agent 交叉审查标准模板（全中文输出）

```markdown
【审查结论：通过 (APPROVED)】（或 【审查结论：需修改 (CHANGES_REQUESTED)】）
- **审查 Agent**：`antigravity` / `chatgpt-dot` / `qoder` / `dsh`（填实际审查者）
- **审查目标**：PR #<PR编号>（对应 Issue #<Issue编号>）
- **实测提交**：<PR HEAD 完整 SHA>（新 HEAD 必须复审）

### 1. 本地实测验证记录
- `swift build`：通过（0 警告）
- `swift test`：通过（共 <X> 项测试全部通过）
- `scripts/check_duplication.sh`：通过（重复率 <Y>% ≤ 阈值）

### 2. 安全红线与契约核查清单
- [x] Swift 6 Strict Concurrency 无警告，生产代码无 `!` / `try!` / `as!` / `fatalError()`
- [x] R0–R4 门禁、HardcodedDenylist、TOCTOU / TN3150 / Git Worktree 等安全约束无漏洞
- [x] 代码改动严格收敛于 `Owned Paths`，源码注释均为清晰中文，无 GPL 代码混入

### 3. 审查问题清单（若为“需修改”必填）
- **【阻断 Blocker】** `Sources/xxx/Foo.swift:42` — 问题描述与修复建议
- **【严重 Major】** ...
- **【建议 Minor】** ...
```
