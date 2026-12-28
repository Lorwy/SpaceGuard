import Darwin
import Foundation
import SpaceGuardCore
import SpaceGuardUninstaller

/// Git Worktree 安全清理执行器（Fail-Closed 契约）：
/// 1. 强依赖本机真实 `git`，缺失或任一前置复核失败一律中止跳过；
/// 2. 清理前重新闭合校验：授权目录范围、双向 `.git`/`commondir` 归属、`adminDirIdentity`/`mainGitDirIdentity`/`dotGitPointerIdentity`、无嵌套 `.git`、无锁与无活跃进程、实时 `HEAD`/分支 ref 与完整 `status --ignored=matching`（TOCTOU 防篡改）；
/// 3. 绝不执行全仓 `git worktree prune`（防止误清其他未选注册）：先将工作区目录移入系统废纸篓，再将确切 `.git/worktrees/<adminName>` 单条元数据目录安全移入废纸篓，确保零波及且双方均保留于废纸篓；
/// 4. 可选清理对应已合入本地分支严格使用 Git 原子 CAS `update-ref -d refs/heads/<branch> <expectedHeadSHA>`；
/// 5. 首版彻底禁用远端分支删除，并提供「仅清理可重建构建缓存」安全独立通道。
struct GitWorktreeCleaner: Sendable {
    struct CleanupOptions: Sendable, Equatable {
        /// 是否在移除工作区后同步清理对应已合入本地分支（默认关闭）。
        let deleteMergedLocalBranches: Bool
        /// 是否允许对已联网核验为 `MERGED` 且 SHA 一致的 Squash 合入分支执行原子 SHA 删除。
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
        let estimatedTrashBytes: Int64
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

        var totalEstimatedTrashBytes: Int64 {
            outcomes.filter(\.succeeded).reduce(0) { $0 + max(0, $1.estimatedTrashBytes) }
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

    /// 批量清理冻结确认清单中的 Worktree（绝不执行全仓 prune，绝不触碰远端分支）。
    func cleanBatch(
        items: [GitWorktreeItem],
        options: CleanupOptions = CleanupOptions()
    ) -> BatchOutcome {
        let gitExecutable = gitExecutableOverride ?? BoundedSubprocessRunner.resolveRealGitExecutable()
        let activeProcesses = activeProcessProvider()

        var outcomes: [ItemOutcome] = []
        outcomes.reserveCapacity(items.count)

        for item in items {
            if Task.isCancelled {
                outcomes.append(
                    ItemOutcome(
                        id: item.id,
                        itemID: item.id,
                        path: item.path,
                        branchName: item.branchName,
                        succeeded: false,
                        estimatedTrashBytes: 0,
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
                activeProcesses: activeProcesses
            )
            outcomes.append(outcome)
        }

        return BatchOutcome(outcomes: outcomes)
    }

    /// 安全通道：仅将指定 Worktree 内已识别的可重建构建缓存目录（如 `.build`、`node_modules`、`target`）移入废纸篓，
    /// 保留工作区源码、`.env` 等本地文件及全部 Git 注册元数据。
    func cleanBuildCachesOnly(for item: GitWorktreeItem) -> ItemOutcome {
        guard item.canCleanBuildCachesOnly else {
            return failure(item, key: "worktree.clean.error.no_build_cache", fallback: "当前工作区无可安全单独清理的可重建构建缓存")
        }
        guard let authorizedRoot = item.authorizedRootPath,
              FileManager.default.fileExists(atPath: authorizedRoot),
              GitWorktreeScanner.matchingAuthorizedRoot(forPath: item.path, authorizedRoots: [authorizedRoot]) != nil else {
            return failure(item, key: "worktree.clean.error.outside_authorized", fallback: "工作区超出已授权扫描目录，已拒绝清理")
        }
        guard let expectedWTIdentity = item.identity else {
            return failure(item, key: "cleaner.error.missing_identity", fallback: "缺少扫描期物理身份快照，已按安全原则跳过")
        }
        if case let .blocked(msg) = SafeTrashPathVerifier.verify(
            path: item.path,
            expectedIdentity: expectedWTIdentity,
            expectDirectory: true,
            denylist: denylist,
            allowLeafSymlink: false
        ) {
            return ItemOutcome(
                id: item.id, itemID: item.id, path: item.path, branchName: item.branchName,
                succeeded: false, estimatedTrashBytes: 0, localBranchDeleted: false, message: msg
            )
        }

        var trashedCount = 0
        var totalEstimated: Int64 = 0
        var firstError: LocalizedMessage?

        for relPath in item.workingTree.rebuildableCacheRelativePaths {
            let components = relPath.split(separator: "/").map(String.init)
            guard !components.isEmpty,
                  !components.contains(".."),
                  let last = components.last,
                  GitWorktreeScanner.rebuildableBuildArtifactNames.contains(last) else {
                continue
            }
            let fullCachePath = (item.path as NSString).appendingPathComponent(relPath)
            guard let liveID = GitWorktreeScanner.readFileIdentity(atPath: fullCachePath) else { continue }
            let verification = SafeTrashPathVerifier.verify(
                path: fullCachePath,
                expectedIdentity: liveID,
                expectDirectory: true,
                denylist: denylist,
                allowLeafSymlink: false
            )
            switch verification {
            case let .verified(target):
                let measured = GitWorktreeScanner.measureWorktreeFootprint(atPath: target.realPath).allocated ?? 0
                do {
                    _ = try trashMover.moveToTrash(at: URL(fileURLWithPath: target.realPath, isDirectory: true))
                    trashedCount += 1
                    totalEstimated += max(0, measured)
                } catch {
                    if firstError == nil {
                        firstError = LocalizedMessage(
                            key: "worktree.clean.error.trash_failed",
                            arguments: [error.localizedDescription],
                            fallback: "移入系统废纸篓失败：\(error.localizedDescription)"
                        )
                    }
                }
            case let .blocked(msg):
                if firstError == nil { firstError = msg }
            }
        }

        guard trashedCount > 0 else {
            return ItemOutcome(
                id: item.id,
                itemID: item.id,
                path: item.path,
                branchName: item.branchName,
                succeeded: false,
                estimatedTrashBytes: 0,
                localBranchDeleted: false,
                message: firstError ?? LocalizedMessage(
                    key: "worktree.clean.error.no_build_cache",
                    fallback: "当前工作区无可安全单独清理的可重建构建缓存"
                )
            )
        }

        return ItemOutcome(
            id: item.id,
            itemID: item.id,
            path: item.path,
            branchName: item.branchName,
            succeeded: true,
            estimatedTrashBytes: totalEstimated,
            localBranchDeleted: false,
            message: LocalizedMessage(
                key: "worktree.clean.success.caches_trashed",
                arguments: ["\(trashedCount)"],
                fallback: "已将 \(trashedCount) 个可重建构建缓存目录移入系统废纸篓（工作区与本地配置保持完整）"
            )
        )
    }

    // MARK: - 单条 Worktree Fail-Closed 安全移除流程

    private func cleanSingle(
        item: GitWorktreeItem,
        options: CleanupOptions,
        gitExecutable: String?,
        activeProcesses: ActiveProcessDirectorySnapshot
    ) -> ItemOutcome {
        // 1. Fail-Closed：无本机真实 git 绝不继续清理
        guard let gitExecutable else {
            return failure(item, key: "worktree.clean.error.git_missing", fallback: "未检测到本机可用 git，已按 Fail-Closed 原则中止清理")
        }

        // 2. 主工作区、受保护/锁定项、授权目录范围、双向注册与嵌套仓库硬拦截
        let canonWorktree = GitWorktreeScanner.canonicalPath(item.path)
        let canonMainRepo = GitWorktreeScanner.canonicalPath(item.mainRepoPath)
        if canonWorktree == canonMainRepo {
            return failure(item, key: "worktree.clean.error.main_repo_protected", fallback: "主工作区本体受保护，禁止移除")
        }
        if item.isLocked || item.recommendation == .protectedActive {
            return failure(item, key: "worktree.clean.error.protected", fallback: "该工作区处于锁定、活跃占用或受保护状态，已跳过")
        }
        guard item.isWithinAuthorizedRoots,
              let authorizedRoot = item.authorizedRootPath,
              FileManager.default.fileExists(atPath: authorizedRoot),
              GitWorktreeScanner.matchingAuthorizedRoot(forPath: item.path, authorizedRoots: [authorizedRoot]) != nil else {
            return failure(item, key: "worktree.clean.error.outside_authorized", fallback: "工作区超出已授权扫描目录，已拒绝清理")
        }
        guard item.isBidirectionalLinkVerified,
              !item.adminDirPath.isEmpty,
              !item.mainGitDirPath.isEmpty,
              let expectedAdminID = item.adminDirIdentity,
              let expectedMainGitID = item.mainGitDirIdentity else {
            return failure(item, key: "worktree.clean.error.unverified_link", fallback: "Worktree 与主仓库双向注册证据不完整，已拒绝清理")
        }
        guard !item.containsNestedGitRepos else {
            return failure(item, key: "worktree.clean.error.nested_git", fallback: "工作区内包含嵌套 Git 仓库或子 Worktree，禁止整树清理")
        }

        // 3. 实时核验主仓库 `.git` 与单条 `.git/worktrees/<admin>` 物理身份、直接父子关系及 `commondir`
        guard let liveMainGitID = GitWorktreeScanner.readFileIdentity(atPath: item.mainGitDirPath),
              liveMainGitID == expectedMainGitID,
              let liveAdminID = GitWorktreeScanner.readFileIdentity(atPath: item.adminDirPath),
              liveAdminID == expectedAdminID else {
            return failure(item, key: "worktree.clean.error.admin_identity_changed", fallback: "主仓库或 Worktree 管理元数据身份已变更，已自动拦截")
        }

        let expectedWorktreesParent = GitWorktreeScanner.canonicalPath("\(item.mainGitDirPath)/worktrees")
        let actualAdminParent = GitWorktreeScanner.canonicalPath((item.adminDirPath as NSString).deletingLastPathComponent)
        guard actualAdminParent == expectedWorktreesParent else {
            return failure(item, key: "worktree.clean.error.unverified_link", fallback: "管理目录不位于主仓库 .git/worktrees 下，已拒绝清理")
        }
        guard GitWorktreeScanner.verifyAdminCommondir(adminDirPath: item.adminDirPath, expectedMainGitDir: item.mainGitDirPath) else {
            return failure(item, key: "worktree.clean.error.unverified_link", fallback: "管理目录 commondir 校验未通过，已拒绝清理")
        }

        // 实时检查锁定文件
        if FileManager.default.fileExists(atPath: "\(item.adminDirPath)/locked") {
            return failure(item, key: "worktree.clean.error.locked_now", fallback: "工作区已被 git worktree lock 锁定，已跳过")
        }

        // 实时核验主仓库注册列表：确保该路径确为已注册 Worktree，且不是其他任何已注册 Worktree 的父目录
        guard let registeredPaths = GitWorktreeScanner.listGitRegisteredWorktreePaths(
            mainRepoPath: item.mainRepoPath,
            gitExecutable: gitExecutable
        ), registeredPaths.contains(canonWorktree) else {
            return failure(item, key: "worktree.clean.error.registration_changed", fallback: "主仓库 Worktree 注册表已变更，已拦截跳过")
        }
        let targetPrefix = canonWorktree == "/" ? "/" : canonWorktree + "/"
        if registeredPaths.contains(where: { $0 != canonWorktree && $0.hasPrefix(targetPrefix) }) {
            return failure(item, key: "worktree.clean.error.nested_git", fallback: "该目录下嵌套了其他已注册 Worktree，禁止整树清理")
        }

        // 预先校验确切 `.git/worktrees/<adminName>` 元数据目录本身也通过 SafeTrashPathVerifier
        let adminVerification = SafeTrashPathVerifier.verify(
            path: item.adminDirPath,
            expectedIdentity: expectedAdminID,
            expectDirectory: true,
            denylist: denylist,
            allowLeafSymlink: false
        )
        let verifiedAdminTarget: SafeTrashPathVerifier.VerifiedTarget
        switch adminVerification {
        case let .verified(target):
            verifiedAdminTarget = target
        case let .blocked(message):
            return ItemOutcome(
                id: item.id, itemID: item.id, path: item.path, branchName: item.branchName,
                succeeded: false, estimatedTrashBytes: 0, localBranchDeleted: false, message: message
            )
        }

        // 4. 已确认缺失目录（.confirmedMissing）：二次确认仍为真实缺失，仅将确切单条管理目录移入废纸篓（绝不全仓 prune！）
        if item.isPrunable {
            guard GitWorktreeScanner.evaluatePathExistence(atPath: item.path) == .confirmedMissing else {
                return failure(item, key: "worktree.clean.error.path_state_changed", fallback: "目标路径状态已变化或无法确认真实缺失，已跳过")
            }
            do {
                _ = try trashMover.moveToTrash(at: URL(fileURLWithPath: verifiedAdminTarget.realPath, isDirectory: true))
            } catch {
                return failure(
                    item,
                    key: "worktree.clean.error.metadata_trash_failed",
                    fallback: "移除单条 Git 注册元数据失败：\(error.localizedDescription)"
                )
            }
            let branchDeleted = deleteMergedLocalBranchAtomicallyIfRequested(
                item: item,
                options: options,
                gitExecutable: gitExecutable
            )
            return ItemOutcome(
                id: item.id,
                itemID: item.id,
                path: item.path,
                branchName: item.branchName,
                succeeded: true,
                estimatedTrashBytes: 0,
                localBranchDeleted: branchDeleted,
                message: LocalizedMessage(
                    key: "worktree.clean.success.pruned",
                    fallback: "已将该条失效注册元数据移入废纸篓（未影响其他未选工作区）"
                )
            )
        }

        // 5. 常规存在工作区：完整 Fail-Closed 实时复核（进程 + 双向指针 + 嵌套仓 + HEAD/分支 + 完整状态 + 物理身份）
        if let activeProc = activeProcesses.activeProcess(inWorktreePath: item.path) {
            return ItemOutcome(
                id: item.id, itemID: item.id, path: item.path, branchName: item.branchName,
                succeeded: false, estimatedTrashBytes: 0, localBranchDeleted: false,
                message: LocalizedMessage(
                    key: "worktree.clean.error.active_process",
                    arguments: [activeProc],
                    fallback: "检测到进程 \(activeProc) 正在使用该工作区，已拦截跳过"
                )
            )
        }

        // 复核 `<wt>/.git` 双向指针与物理身份
        let dotGitPath = "\(item.path)/.git"
        guard let expectedDotGitID = item.dotGitPointerIdentity,
              let liveDotGitID = GitWorktreeScanner.readFileIdentity(atPath: dotGitPath),
              liveDotGitID == expectedDotGitID,
              GitWorktreeScanner.verifyWorktreeReversePointer(
                dotGitFilePath: dotGitPath,
                worktreePath: item.path,
                expectedAdminDir: item.adminDirPath
              ) else {
            return failure(item, key: "worktree.clean.error.unverified_link", fallback: "工作区 .git 反向指针已变化，已自动拦截")
        }

        // 复核无新增嵌套仓库
        if GitWorktreeScanner.hasShallowNestedGitRepository(atPath: item.path, maxDepth: 4) {
            return failure(item, key: "worktree.clean.error.nested_git", fallback: "检测到嵌套 Git 仓库，已拦截整树清理")
        }

        // 复核实时 HEAD SHA 与分支 ref 一致（Fail-Closed）
        guard let expectedHeadSHA = item.headSHA, !expectedHeadSHA.isEmpty,
              let headRes = try? BoundedSubprocessRunner.run(
                executable: gitExecutable,
                arguments: ["-C", item.path, "--no-optional-locks", "rev-parse", "HEAD"],
                environmentOverrides: BoundedSubprocessRunner.nonInteractiveGitEnvironment,
                timeoutSeconds: 6
              ), headRes.exitCode == 0, !headRes.timedOut,
              headRes.stdout.lowercased() == expectedHeadSHA.lowercased() else {
            return failure(item, key: "worktree.clean.error.toctou_head_changed", fallback: "清理前复核发现 HEAD 提交已变化或无法读取，已自动拦截")
        }

        let liveRefRes = try? BoundedSubprocessRunner.run(
            executable: gitExecutable,
            arguments: ["-C", item.path, "--no-optional-locks", "symbolic-ref", "--quiet", "--short", "HEAD"],
            environmentOverrides: BoundedSubprocessRunner.nonInteractiveGitEnvironment,
            timeoutSeconds: 6
        )
        if item.isDetachedHead {
            if let liveRefRes, liveRefRes.exitCode == 0, !liveRefRes.stdout.isEmpty {
                return failure(item, key: "worktree.clean.error.toctou_head_changed", fallback: "清理前复核发现分支指向已变化，已自动拦截")
            }
        } else {
            guard let liveRefRes, liveRefRes.exitCode == 0, liveRefRes.stdout == item.branchName else {
                return failure(item, key: "worktree.clean.error.toctou_head_changed", fallback: "清理前复核发现当前分支已切换或变化，已自动拦截")
            }
        }

        // Fail-Closed 复核完整工作区状态（无论扫描时是干净还是人工确认的脏项，都必须实时复核且不得新增改动或忽略文件）
        guard let liveStatusRes = try? BoundedSubprocessRunner.run(
            executable: gitExecutable,
            arguments: [
                "-C", item.path, "--no-optional-locks",
                "status", "--porcelain=v1", "--untracked-files=normal", "--ignored=matching"
            ],
            environmentOverrides: BoundedSubprocessRunner.nonInteractiveGitEnvironment,
            timeoutSeconds: 10,
            maxOutputBytes: 256 * 1024
        ), liveStatusRes.exitCode == 0, !liveStatusRes.timedOut else {
            return failure(item, key: "worktree.clean.error.status_recheck_failed", fallback: "清理前无法复核最新 Git 工作区状态，已按 Fail-Closed 原则中止")
        }
        let liveStatus = GitWorktreeScanner.parsePorcelainStatus(liveStatusRes.stdout)
        if liveStatus.stagedCount > item.workingTree.stagedCount
            || liveStatus.modifiedCount > item.workingTree.modifiedCount
            || liveStatus.untrackedCount > item.workingTree.untrackedCount
            || liveStatus.ignoredNonCacheCount > item.workingTree.ignoredNonCacheCount {
            return failure(item, key: "worktree.clean.error.toctou_dirty", fallback: "清理前复核发现该工作区产生了新的改动或未跟踪/本地文件，已自动拦截")
        }

        // 复核目录本身路径防逃逸、Denylist 与物理 FileIdentity
        guard let expectedIdentity = item.identity else {
            return failure(item, key: "cleaner.error.missing_identity", fallback: "缺少扫描期物理身份快照，已按安全原则跳过")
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
                id: item.id, itemID: item.id, path: item.path, branchName: item.branchName,
                succeeded: false, estimatedTrashBytes: 0, localBranchDeleted: false, message: message
            )
        }

        // 6. 将工作区目录移入系统废纸篓（绝不硬删）
        do {
            _ = try trashMover.moveToTrash(at: URL(fileURLWithPath: verifiedTarget.realPath, isDirectory: true))
        } catch {
            return ItemOutcome(
                id: item.id, itemID: item.id, path: item.path, branchName: item.branchName,
                succeeded: false, estimatedTrashBytes: 0, localBranchDeleted: false,
                message: LocalizedMessage(
                    key: "worktree.clean.error.trash_failed",
                    arguments: [error.localizedDescription],
                    fallback: "移入系统废纸篓失败：\(error.localizedDescription)"
                )
            )
        }

        // 7. 仅将确切单条 `.git/worktrees/<adminName>` 元数据移入废纸篓（绝不跑全仓 prune，不波及其他注册）
        do {
            _ = try trashMover.moveToTrash(at: URL(fileURLWithPath: verifiedAdminTarget.realPath, isDirectory: true))
        } catch {
            return failure(
                item,
                key: "worktree.clean.error.metadata_trash_failed",
                fallback: "工作区已移入废纸篓，但单条 Git 元数据移入废纸篓失败：\(error.localizedDescription)"
            )
        }

        // 8. 可选：按期望 SHA 原子删除对应已合入本地分支
        let branchDeleted = deleteMergedLocalBranchAtomicallyIfRequested(
            item: item,
            options: options,
            gitExecutable: gitExecutable
        )

        let message: LocalizedMessage = branchDeleted
            ? LocalizedMessage(key: "worktree.clean.success.trashed_with_branch", fallback: "已移入废纸篓（含单条注册元数据），并按期望 SHA 原子清理已合入本地分支")
            : LocalizedMessage(key: "worktree.clean.success.trashed", fallback: "已将工作区与对应单条 Git 元数据移入系统废纸篓")

        return ItemOutcome(
            id: item.id,
            itemID: item.id,
            path: item.path,
            branchName: item.branchName,
            succeeded: true,
            estimatedTrashBytes: item.allocatedBytes ?? 0,
            localBranchDeleted: branchDeleted,
            message: message
        )
    }

    /// 原子 CAS 清理已合入本地分支：利用 `git update-ref -d refs/heads/<branch> <expectedHeadSHA>` 确保分支 ref 未在扫描后前进。
    private func deleteMergedLocalBranchAtomicallyIfRequested(
        item: GitWorktreeItem,
        options: CleanupOptions,
        gitExecutable: String
    ) -> Bool {
        guard options.deleteMergedLocalBranches,
              item.canCleanMergedLocalBranch,
              let branch = item.branchName,
              !branch.isEmpty,
              let expectedSHA = item.headSHA,
              !expectedSHA.isEmpty else {
            return false
        }

        let refName = "refs/heads/\(branch)"

        // 禁止删除默认主分支
        let protectedNames = Set([item.commitStatus.baseBranchName, "main", "master"].compactMap { $0?.lowercased() })
        if protectedNames.contains(branch.lowercased()) {
            return false
        }

        // 先实时复核当前分支引用 SHA 与冻结快照完全一致
        guard let currentRefRes = try? BoundedSubprocessRunner.run(
            executable: gitExecutable,
            arguments: ["-C", item.mainRepoPath, "--no-optional-locks", "rev-parse", "--verify", refName],
            environmentOverrides: BoundedSubprocessRunner.nonInteractiveGitEnvironment,
            timeoutSeconds: 6
        ), currentRefRes.exitCode == 0,
              currentRefRes.stdout.lowercased() == expectedSHA.lowercased() else {
            return false
        }

        if item.commitStatus.isAncestorOfBase {
            guard let baseRef = item.commitStatus.baseBranchRef, !baseRef.isEmpty,
                  let ancRes = try? BoundedSubprocessRunner.run(
                    executable: gitExecutable,
                    arguments: ["-C", item.mainRepoPath, "--no-optional-locks", "merge-base", "--is-ancestor", expectedSHA, baseRef],
                    environmentOverrides: BoundedSubprocessRunner.nonInteractiveGitEnvironment,
                    timeoutSeconds: 6
                  ), ancRes.exitCode == 0 else {
                return false
            }
        } else if !(item.isSquashMergedBranch && options.allowSquashForceDelete) {
            return false
        }

        // 使用 Git 原生原子比较并删除（Compare-And-Delete）：若期间有人向该分支追加了提交，Git 自动拒绝删除
        guard let result = try? BoundedSubprocessRunner.run(
            executable: gitExecutable,
            arguments: ["-C", item.mainRepoPath, "update-ref", "-d", refName, expectedSHA],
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
            estimatedTrashBytes: 0,
            localBranchDeleted: false,
            message: LocalizedMessage(key: key, fallback: fallback)
        )
    }
}
