import Darwin
import Foundation
import SpaceGuardCore
import SpaceGuardUninstaller

/// Git Worktree 安全清理执行器：
/// 1. 绝不硬删，所有真实目录先经 `SafeTrashPathVerifier` + `HardcodedDenylist` + 实时 Git TOCTOU 复核后移入系统废纸篓；
/// 2. 移入废纸篓成功后对所属主仓库执行 `git worktree prune` 清除 `.git/worktrees/<id>` 元数据；
/// 3. 可选清理对应已合入本地分支（常规合入 `branch -d`，已联网实锤 Squash 合入且经用户确认后允许 `branch -D`）；
/// 4. 远端分支删除完全独立于批量清理，默认绝不动。
struct GitWorktreeCleaner: Sendable {
    struct CleanupOptions: Sendable, Equatable {
        /// 是否在移除工作区后同步清理对应已合入本地分支（默认关闭）。
        let deleteMergedLocalBranches: Bool
        /// 是否允许对已联网核验为 `MERGED` 且 SHA 一致的 Squash 合入分支执行 `git branch -D`。
        let allowSquashForceDelete: Bool

        init(
            deleteMergedLocalBranches: Bool = false,
            allowSquashForceDelete: Bool = true
        ) {
            self.deleteMergedLocalBranches = deleteMergedLocalBranches
            self.allowSquashForceDelete = allowSquashForceDelete
        }
    }

    struct ItemOutcome: Identifiable, Sendable, Equatable {
        let id: String
        let itemID: String
        let path: String
        let branchName: String?
        let succeeded: Bool
        let reclaimedBytes: Int64
        let localBranchDeleted: Bool
        let message: LocalizedMessage
    }

    struct BatchOutcome: Sendable, Equatable {
        let outcomes: [ItemOutcome]

        var succeededIDs: Set<String> {
            Set(outcomes.filter(\.succeeded).map(\.itemID))
        }

        var succeededCount: Int {
            outcomes.filter(\.succeeded).count
        }

        var failedCount: Int {
            outcomes.count - succeededCount
        }

        var totalReclaimedBytes: Int64 {
            outcomes.filter(\.succeeded).reduce(0) { $0 + max(0, $1.reclaimedBytes) }
        }

        var deletedLocalBranchCount: Int {
            outcomes.filter(\.localBranchDeleted).count
        }
    }

    let denylist: HardcodedDenylist
    let trashMover: any AppTrashMoving
    let gitExecutableOverride: String?
    let activeProcessProvider: @Sendable () -> ActiveProcessDirectorySnapshot
    let subprocessTimeoutSeconds: TimeInterval

    init(
        denylist: HardcodedDenylist = HardcodedDenylist(),
        trashMover: any AppTrashMoving = SystemAppTrashMover(),
        gitExecutableOverride: String? = nil,
        activeProcessProvider: @escaping @Sendable () -> ActiveProcessDirectorySnapshot = {
            ActiveProcessDirectorySnapshot.captureCurrentUserProcesses()
        },
        subprocessTimeoutSeconds: TimeInterval = 20
    ) {
        self.denylist = denylist
        self.trashMover = trashMover
        self.gitExecutableOverride = gitExecutableOverride
        self.activeProcessProvider = activeProcessProvider
        self.subprocessTimeoutSeconds = max(1, subprocessTimeoutSeconds)
    }

    /// 批量清理用户确认选中的 Worktree（绝不触碰远端分支）。
    func cleanBatch(
        items: [GitWorktreeItem],
        options: CleanupOptions = CleanupOptions()
    ) -> BatchOutcome {
        let gitExecutable = gitExecutableOverride ?? BoundedSubprocessRunner.resolveRealGitExecutable()
        let activeProcesses = activeProcessProvider()

        var outcomes: [ItemOutcome] = []
        outcomes.reserveCapacity(items.count)
        var reposToPrune = Set<String>()

        for item in items {
            if Task.isCancelled {
                outcomes.append(
                    ItemOutcome(
                        id: item.id,
                        itemID: item.id,
                        path: item.path,
                        branchName: item.branchName,
                        succeeded: false,
                        reclaimedBytes: 0,
                        localBranchDeleted: false,
                        message: LocalizedMessage(key: "cleaner.error.cancelled", fallback: "清理已取消，未执行")
                    )
                )
                continue
            }

            let outcome = cleanSingle(
                item: item,
                options: options,
                gitExecutable: gitExecutable,
                activeProcesses: activeProcesses,
                reposToPrune: &reposToPrune
            )
            outcomes.append(outcome)
        }

        // 若有主仓库在逐项处理后仍有残余元数据，统一补跑一次幂等 prune
        if let gitExecutable {
            for repoPath in reposToPrune {
                _ = try? BoundedSubprocessRunner.run(
                    executable: gitExecutable,
                    arguments: ["-C", repoPath, "worktree", "prune"],
                    environmentOverrides: BoundedSubprocessRunner.nonInteractiveGitEnvironment,
                    timeoutSeconds: subprocessTimeoutSeconds
                )
            }
        }

        return BatchOutcome(outcomes: outcomes)
    }

    /// 独立操作：显式删除单条 Worktree 对应的远端分支（默认绝不自动触发，禁止删除默认主分支）。
    func deleteRemoteBranch(
        for item: GitWorktreeItem,
        defaultBranchName: String?
    ) -> ItemOutcome {
        guard let branch = item.branchName, !branch.isEmpty, !item.isDetachedHead,
              let remote = item.remoteDescriptor else {
            return ItemOutcome(
                id: item.id,
                itemID: item.id,
                path: item.path,
                branchName: item.branchName,
                succeeded: false,
                reclaimedBytes: 0,
                localBranchDeleted: false,
                message: LocalizedMessage(
                    key: "worktree.clean.error.no_remote_branch",
                    fallback: "当前条目无对应远端分支可删除"
                )
            )
        }

        let protectedDefaults = Set([defaultBranchName, "main", "master"].compactMap { $0?.lowercased() })
        if protectedDefaults.contains(branch.lowercased()) {
            return ItemOutcome(
                id: item.id,
                itemID: item.id,
                path: item.path,
                branchName: branch,
                succeeded: false,
                reclaimedBytes: 0,
                localBranchDeleted: false,
                message: LocalizedMessage(
                    key: "worktree.clean.error.protected_default_branch",
                    arguments: [branch],
                    fallback: "禁止删除受保护默认分支：\(branch)"
                )
            )
        }

        guard let gitExecutable = gitExecutableOverride ?? BoundedSubprocessRunner.resolveRealGitExecutable() else {
            return ItemOutcome(
                id: item.id,
                itemID: item.id,
                path: item.path,
                branchName: branch,
                succeeded: false,
                reclaimedBytes: 0,
                localBranchDeleted: false,
                message: LocalizedMessage(
                    key: "worktree.clean.error.git_missing",
                    fallback: "未检测到本机可用 git，无法执行远端分支删除"
                )
            )
        }

        do {
            let result = try BoundedSubprocessRunner.run(
                executable: gitExecutable,
                arguments: ["-C", item.mainRepoPath, "push", remote.remoteName, "--delete", branch],
                environmentOverrides: BoundedSubprocessRunner.nonInteractiveGitEnvironment,
                timeoutSeconds: subprocessTimeoutSeconds
            )
            if result.exitCode == 0 && !result.timedOut && !result.cancelled {
                return ItemOutcome(
                    id: item.id,
                    itemID: item.id,
                    path: item.path,
                    branchName: branch,
                    succeeded: true,
                    reclaimedBytes: 0,
                    localBranchDeleted: false,
                    message: LocalizedMessage(
                        key: "worktree.clean.success.remote_deleted",
                        arguments: ["\(remote.remoteName)/\(branch)"],
                        fallback: "已删除远端分支 \(remote.remoteName)/\(branch)"
                    )
                )
            }
            let detail = result.combinedOutput.split(separator: "\n").last.map(String.init) ?? "exit \(result.exitCode)"
            return ItemOutcome(
                id: item.id,
                itemID: item.id,
                path: item.path,
                branchName: branch,
                succeeded: false,
                reclaimedBytes: 0,
                localBranchDeleted: false,
                message: LocalizedMessage(
                    key: "worktree.clean.error.remote_delete_failed",
                    arguments: [detail],
                    fallback: "删除远端分支失败：\(detail)"
                )
            )
        } catch {
            return ItemOutcome(
                id: item.id,
                itemID: item.id,
                path: item.path,
                branchName: branch,
                succeeded: false,
                reclaimedBytes: 0,
                localBranchDeleted: false,
                message: LocalizedMessage(
                    key: "worktree.clean.error.remote_delete_failed",
                    arguments: [error.localizedDescription],
                    fallback: "删除远端分支失败：\(error.localizedDescription)"
                )
            )
        }
    }

    // MARK: - 单条 Worktree 安全移除流程

    private func cleanSingle(
        item: GitWorktreeItem,
        options: CleanupOptions,
        gitExecutable: String?,
        activeProcesses: ActiveProcessDirectorySnapshot,
        reposToPrune: inout Set<String>
    ) -> ItemOutcome {
        // 1. 主工作区与受保护/锁定项硬拦截
        if item.path == item.mainRepoPath {
            return failure(item, key: "worktree.clean.error.main_repo_protected", fallback: "主工作区本体受保护，禁止移除")
        }
        if item.isLocked || item.recommendation == .protectedActive {
            return failure(item, key: "worktree.clean.error.protected", fallback: "该工作区处于锁定、活跃占用或受保护状态，已跳过")
        }

        // 实时再次检查 .git/worktrees/<admin>/locked 锁文件
        let adminLockCandidates = [
            "\(item.mainRepoPath)/.git/worktrees/\(item.worktreeAdminName)/locked",
            "\(item.mainRepoPath)/worktrees/\(item.worktreeAdminName)/locked"
        ]
        if adminLockCandidates.contains(where: { FileManager.default.fileExists(atPath: $0) }) {
            return failure(item, key: "worktree.clean.error.locked_now", fallback: "工作区已被 git worktree lock 锁定，已跳过")
        }

        // 2. 失效元数据（目录已不存在）：仅运行 git worktree prune
        if item.isPrunable {
            guard let gitExecutable else {
                return failure(item, key: "worktree.clean.error.git_missing", fallback: "未检测到本机可用 git，无法清理失效元数据")
            }
            guard pruneRepository(repoPath: item.mainRepoPath, gitExecutable: gitExecutable) else {
                return failure(item, key: "worktree.clean.error.prune_failed", fallback: "执行 git worktree prune 失败")
            }
            let branchDeleted = deleteMergedLocalBranchIfRequested(item: item, options: options, gitExecutable: gitExecutable)
            return ItemOutcome(
                id: item.id,
                itemID: item.id,
                path: item.path,
                branchName: item.branchName,
                succeeded: true,
                reclaimedBytes: 0,
                localBranchDeleted: branchDeleted,
                message: LocalizedMessage(
                    key: "worktree.clean.success.pruned",
                    fallback: "已清理失效 Worktree 元数据"
                )
            )
        }

        // 3. 实时活跃进程复核
        if let activeProc = activeProcesses.activeProcess(inWorktreePath: item.path) {
            return ItemOutcome(
                id: item.id,
                itemID: item.id,
                path: item.path,
                branchName: item.branchName,
                succeeded: false,
                reclaimedBytes: 0,
                localBranchDeleted: false,
                message: LocalizedMessage(
                    key: "worktree.clean.error.active_process",
                    arguments: [activeProc],
                    fallback: "检测到进程 \(activeProc) 正在使用该工作区，已拦截跳过"
                )
            )
        }

        // 4. Git 级 TOCTOU 复核：扫描时判定为干净的工作区，若此刻出现未提交修改立即拦截
        if item.workingTree.isClean, let gitExecutable {
            if let liveStatus = try? BoundedSubprocessRunner.run(
                executable: gitExecutable,
                arguments: ["-C", item.path, "--no-optional-locks", "status", "--porcelain=v1", "--untracked-files=normal"],
                environmentOverrides: BoundedSubprocessRunner.nonInteractiveGitEnvironment,
                timeoutSeconds: 8
            ) {
                if liveStatus.exitCode != 0 || liveStatus.timedOut || !liveStatus.stdout.isEmpty {
                    return failure(
                        item,
                        key: "worktree.clean.error.toctou_dirty",
                        fallback: "清理前复核发现该工作区刚产生了新的未提交改动，已自动拦截"
                    )
                }
            }
        }

        // 5. 路径防逃逸、Denylist 与物理 FileIdentity 复核
        guard let expectedIdentity = item.identity else {
            return failure(
                item,
                key: "cleaner.error.missing_identity",
                fallback: "缺少扫描期物理身份快照，已按安全原则跳过"
            )
        }
        let verification = SafeTrashPathVerifier.verify(
            path: item.path,
            expectedIdentity: expectedIdentity,
            expectDirectory: true,
            denylist: denylist,
            allowLeafSymlink: false
        )
        let verifiedTarget: SafeTrashPathVerifier.VerifiedTarget
        switch verification {
        case let .verified(target):
            verifiedTarget = target
        case let .blocked(message):
            return ItemOutcome(
                id: item.id,
                itemID: item.id,
                path: item.path,
                branchName: item.branchName,
                succeeded: false,
                reclaimedBytes: 0,
                localBranchDeleted: false,
                message: message
            )
        }

        // 6. 移入系统废纸篓（绝不硬删）
        do {
            _ = try trashMover.moveToTrash(at: URL(fileURLWithPath: verifiedTarget.realPath, isDirectory: true))
        } catch {
            return ItemOutcome(
                id: item.id,
                itemID: item.id,
                path: item.path,
                branchName: item.branchName,
                succeeded: false,
                reclaimedBytes: 0,
                localBranchDeleted: false,
                message: LocalizedMessage(
                    key: "worktree.clean.error.trash_failed",
                    arguments: [error.localizedDescription],
                    fallback: "移入系统废纸篓失败：\(error.localizedDescription)"
                )
            )
        }

        // 7. 立即清理主仓库 `.git/worktrees/<id>` 元数据，释放分支占用
        var branchDeleted = false
        if let gitExecutable {
            if !pruneRepository(repoPath: item.mainRepoPath, gitExecutable: gitExecutable) {
                reposToPrune.insert(item.mainRepoPath)
            }
            branchDeleted = deleteMergedLocalBranchIfRequested(
                item: item,
                options: options,
                gitExecutable: gitExecutable
            )
        }

        let message: LocalizedMessage = branchDeleted
            ? LocalizedMessage(key: "worktree.clean.success.trashed_with_branch", fallback: "已移入废纸篓、清理元数据并删除已合入本地分支")
            : LocalizedMessage(key: "worktree.clean.success.trashed", fallback: "已移入系统废纸篓并同步清理 Git 元数据")

        return ItemOutcome(
            id: item.id,
            itemID: item.id,
            path: item.path,
            branchName: item.branchName,
            succeeded: true,
            reclaimedBytes: item.allocatedBytes ?? 0,
            localBranchDeleted: branchDeleted,
            message: message
        )
    }

    private func pruneRepository(repoPath: String, gitExecutable: String) -> Bool {
        guard let result = try? BoundedSubprocessRunner.run(
            executable: gitExecutable,
            arguments: ["-C", repoPath, "worktree", "prune"],
            environmentOverrides: BoundedSubprocessRunner.nonInteractiveGitEnvironment,
            timeoutSeconds: subprocessTimeoutSeconds
        ) else {
            return false
        }
        return result.exitCode == 0 && !result.timedOut && !result.cancelled
    }

    private func deleteMergedLocalBranchIfRequested(
        item: GitWorktreeItem,
        options: CleanupOptions,
        gitExecutable: String
    ) -> Bool {
        guard options.deleteMergedLocalBranches,
              item.canCleanMergedLocalBranch,
              let branch = item.branchName,
              !branch.isEmpty else {
            return false
        }

        let flag: String
        if item.commitStatus.isAncestorOfBase {
            flag = "-d"
        } else if item.isSquashMergedBranch && options.allowSquashForceDelete {
            flag = "-D"
        } else {
            return false
        }

        guard let result = try? BoundedSubprocessRunner.run(
            executable: gitExecutable,
            arguments: ["-C", item.mainRepoPath, "branch", flag, branch],
            environmentOverrides: BoundedSubprocessRunner.nonInteractiveGitEnvironment,
            timeoutSeconds: subprocessTimeoutSeconds
        ) else {
            return false
        }
        return result.exitCode == 0 && !result.timedOut && !result.cancelled
    }

    private func failure(_ item: GitWorktreeItem, key: String, fallback: String) -> ItemOutcome {
        ItemOutcome(
            id: item.id,
            itemID: item.id,
            path: item.path,
            branchName: item.branchName,
            succeeded: false,
            reclaimedBytes: 0,
            localBranchDeleted: false,
            message: LocalizedMessage(key: key, fallback: fallback)
        )
    }
}
