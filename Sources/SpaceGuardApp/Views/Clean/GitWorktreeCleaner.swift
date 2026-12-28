import Darwin
import Foundation
import SpaceGuardCore
import SpaceGuardUninstaller

/// Git Worktree 安全清理执行器（Fail-Closed 契约）：
/// 1. 强依赖本机真实 `git`，缺失、命令失败或输出截断一律中止跳过；
/// 2. 清理前重新闭合校验：工作区与主仓库/管理元数据双端授权目录范围、双向 `.git`/`commondir` 归属、完整无剪枝嵌套 `.git` 核验（`.verifiedNone`）、物理身份、无锁与无活跃进程、实时 `HEAD`/分支 ref 与冻结 `status -z` SHA-256 完整证据；
/// 3. 缺失注册清理前实时复核 `<adminDir>/HEAD`、`index` 与 `logs/HEAD` 快照；绝不执行全仓 `git worktree prune`，仅将用户确认的单条 `.git/worktrees/<adminName>` 移入废纸篓；
/// 4. 可选清理对应已合入本地分支仅在实时校验「未被任何其余工作区检出」「非真实默认分支」「ref 仍等于期望 SHA」后执行标准安全 `git branch -d`（绝不使用 `update-ref -d` 或 `-D` 绕过 Git 检出与合入保护）。
struct GitWorktreeCleaner: Sendable {
    struct CleanupOptions: Sendable, Equatable {
        /// 是否在移除工作区后同步清理对应已合入本地分支（默认关闭；首版仅走安全 `git branch -d`）。
        let deleteMergedLocalBranches: Bool

        init(deleteMergedLocalBranches: Bool = false) {
            self.deleteMergedLocalBranches = deleteMergedLocalBranches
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

    /// 批量清理冻结确认清单中的 Worktree（逐条实时采样活跃进程与锁状态，绝不执行全仓 prune，绝不触碰远端分支）。
    func cleanBatch(
        items: [GitWorktreeItem],
        options: CleanupOptions = CleanupOptions()
    ) -> BatchOutcome {
        let gitExecutable = gitExecutableOverride ?? BoundedSubprocessRunner.resolveRealGitExecutable()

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
                gitExecutable: gitExecutable
            )
            outcomes.append(outcome)
        }

        return BatchOutcome(outcomes: outcomes)
    }

    // MARK: - 单条 Worktree Fail-Closed 安全移除流程

    private func cleanSingle(
        item: GitWorktreeItem,
        options: CleanupOptions,
        gitExecutable: String?
    ) -> ItemOutcome {
        // 1. Fail-Closed：无本机真实 git 绝不继续清理
        guard let gitExecutable else {
            return failure(item, key: "worktree.clean.error.git_missing", fallback: "未检测到本机可用 git，已按 Fail-Closed 原则中止清理")
        }

        // 2. 主工作区、受保护/锁定项、双端授权目录范围（工作区 + 主仓 + 管理目录）、双向注册与嵌套仓库硬拦截
        let canonWorktree = GitWorktreeScanner.canonicalPath(item.path)
        let canonMainRepo = GitWorktreeScanner.canonicalPath(item.mainRepoPath)
        if canonWorktree == canonMainRepo {
            return failure(item, key: "worktree.clean.error.main_repo_protected", fallback: "主工作区本体受保护，禁止移除")
        }
        if item.isLocked || item.recommendation == .protectedActive {
            return failure(item, key: "worktree.clean.error.protected", fallback: "该工作区处于锁定、活跃占用或受保护状态，已跳过")
        }
        guard item.isWithinAuthorizedRoots,
              let wtAuthorizedRoot = item.authorizedRootPath,
              FileManager.default.fileExists(atPath: wtAuthorizedRoot),
              GitWorktreeScanner.matchingAuthorizedRoot(forPath: item.path, authorizedRoots: [wtAuthorizedRoot]) != nil else {
            return failure(item, key: "worktree.clean.error.outside_authorized", fallback: "工作区超出已授权扫描目录，已拒绝清理")
        }
        guard item.isMainRepoWithinAuthorizedRoots,
              let mainAuthorizedRoot = item.mainRepoAuthorizedRootPath,
              FileManager.default.fileExists(atPath: mainAuthorizedRoot),
              GitWorktreeScanner.matchingAuthorizedRoot(forPath: item.mainRepoPath, authorizedRoots: [mainAuthorizedRoot]) != nil,
              GitWorktreeScanner.matchingAuthorizedRoot(forPath: item.mainGitDirPath, authorizedRoots: [mainAuthorizedRoot]) != nil,
              GitWorktreeScanner.matchingAuthorizedRoot(forPath: item.adminDirPath, authorizedRoots: [mainAuthorizedRoot]) != nil else {
            return failure(item, key: "worktree.clean.error.main_repo_outside_authorized", fallback: "关联主仓库或管理目录超出已授权扫描目录，已拒绝修改")
        }
        guard item.isBidirectionalLinkVerified,
              !item.adminDirPath.isEmpty,
              !item.mainGitDirPath.isEmpty,
              let expectedAdminID = item.adminDirIdentity,
              let expectedMainGitID = item.mainGitDirIdentity else {
            return failure(item, key: "worktree.clean.error.unverified_link", fallback: "Worktree 与主仓库双向注册证据不完整，已拒绝清理")
        }
        guard item.nestedGitState == .verifiedNone else {
            return failure(item, key: "worktree.clean.error.nested_git", fallback: "工作区包含嵌套 Git 仓库或未能完整核实不含嵌套仓库，禁止整树清理")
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

        if FileManager.default.fileExists(atPath: "\(item.adminDirPath)/locked") {
            return failure(item, key: "worktree.clean.error.locked_now", fallback: "工作区已被 git worktree lock 锁定，已跳过")
        }

        // 实时核验完整主仓库注册列表（要求 isCompleteOutput == true）
        guard let registry = GitWorktreeScanner.listGitWorktreeRegistry(
            mainRepoPath: item.mainRepoPath,
            gitExecutable: gitExecutable
        ), registry.registeredPaths.contains(canonWorktree) else {
            return failure(item, key: "worktree.clean.error.registration_changed", fallback: "主仓库 Worktree 注册表已变更或读取不完整，已拦截跳过")
        }
        let targetPrefix = canonWorktree == "/" ? "/" : canonWorktree + "/"
        if registry.registeredPaths.contains(where: { $0 != canonWorktree && $0.hasPrefix(targetPrefix) }) {
            return failure(item, key: "worktree.clean.error.nested_git", fallback: "该目录下嵌套了其他已注册 Worktree，禁止整树清理")
        }

        // 校验单条 `.git/worktrees/<adminName>` 元数据目录本身通过 SafeTrashPathVerifier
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

        // 4. 已确认缺失目录（.confirmedMissing）：实时复核管理目录 HEAD/index/reflog 快照与解析 SHA 未变化后，仅移走该单条管理目录
        if item.isPrunable {
            guard GitWorktreeScanner.evaluatePathExistence(atPath: item.path) == .confirmedMissing else {
                return failure(item, key: "worktree.clean.error.path_state_changed", fallback: "目标路径状态已变化或无法确认真实缺失，已跳过")
            }
            let liveAdminMeta = GitWorktreeScanner.captureAdminMetadataSnapshot(adminDirPath: item.adminDirPath)
            guard liveAdminMeta == item.adminMetadataSnapshot else {
                return failure(item, key: "worktree.clean.error.toctou_head_changed", fallback: "缺失工作区的管理元数据（HEAD/index/reflog）已变化，已自动拦截")
            }
            if let expectedHeadSHA = item.headSHA, !expectedHeadSHA.isEmpty {
                let liveMissingHeadSHA: String?
                if let branch = item.branchName, !item.isDetachedHead {
                    let res = try? BoundedSubprocessRunner.run(
                        executable: gitExecutable,
                        arguments: ["-C", item.mainRepoPath, "--no-optional-locks", "rev-parse", "--verify", "refs/heads/\(branch)"],
                        environmentOverrides: BoundedSubprocessRunner.nonInteractiveGitEnvironment,
                        timeoutSeconds: 5
                    )
                    liveMissingHeadSHA = (res?.exitCode == 0 && res?.isCompleteOutput == true) ? res?.stdout : nil
                } else {
                    liveMissingHeadSHA = liveAdminMeta.headFileContent
                }
                guard let liveMissingHeadSHA, liveMissingHeadSHA.lowercased() == expectedHeadSHA.lowercased() else {
                    return failure(item, key: "worktree.clean.error.toctou_head_changed", fallback: "缺失工作区对应的 HEAD 提交已变化，已自动拦截")
                }
            }

            // 临近移走缺失管理目录前再次复核锁、授权根与管理目录物理身份
            guard !FileManager.default.fileExists(atPath: "\(item.adminDirPath)/locked"),
                  FileManager.default.fileExists(atPath: wtAuthorizedRoot),
                  FileManager.default.fileExists(atPath: mainAuthorizedRoot),
                  GitWorktreeScanner.readFileIdentity(atPath: item.adminDirPath) == expectedAdminID,
                  GitWorktreeScanner.readFileIdentity(atPath: item.mainGitDirPath) == expectedMainGitID else {
                return failure(item, key: "worktree.clean.error.admin_identity_changed", fallback: "临近移入废纸篓前检测到锁、授权目录或管理元数据已变化，已自动拦截")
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
            let branchDeleted = deleteMergedLocalBranchSafelyIfRequested(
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

        // 5. 常规存在工作区：逐条实时采样活跃进程 + 完整 Fail-Closed 实时复核
        if let activeProc = activeProcessProvider().activeProcess(inWorktreePath: item.path) {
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

        // 完整无剪枝复核整棵子树不含嵌套 .git 且无不可读子目录
        guard GitWorktreeScanner.inspectNestedGitRepositories(atPath: item.path) == .verifiedNone else {
            return failure(item, key: "worktree.clean.error.nested_git", fallback: "检测到嵌套 Git 仓库或存在不可读子目录，已拦截整树清理")
        }

        // 复核实时 HEAD SHA 与分支 ref 一致（要求 isCompleteOutput == true）
        guard let expectedHeadSHA = item.headSHA, !expectedHeadSHA.isEmpty,
              let headRes = try? BoundedSubprocessRunner.run(
                executable: gitExecutable,
                arguments: ["-C", item.path, "--no-optional-locks", "rev-parse", "HEAD"],
                environmentOverrides: BoundedSubprocessRunner.nonInteractiveGitEnvironment,
                timeoutSeconds: 6
              ), headRes.exitCode == 0, headRes.isCompleteOutput,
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
            guard let liveRefRes, liveRefRes.exitCode == 0, liveRefRes.isCompleteOutput, liveRefRes.stdout == item.branchName else {
                return failure(item, key: "worktree.clean.error.toctou_head_changed", fallback: "清理前复核发现当前分支已切换或变化，已自动拦截")
            }
        }

        // 精确比对冻结的完整 `status -z --untracked-files=all --ignored=matching` + 文件 lstat SHA-256 证据指纹
        guard let expectedStatusDigest = item.workingTree.statusEvidenceDigest, !expectedStatusDigest.isEmpty else {
            return failure(item, key: "worktree.clean.error.status_recheck_failed", fallback: "缺少扫描期完整工作区状态证据，已按 Fail-Closed 原则中止")
        }
        let liveStatus = GitWorktreeScanner.inspectWorkingTreeStatus(
            worktreePath: item.path,
            gitExecutable: gitExecutable
        )
        guard !liveStatus.statusCheckFailed, let liveDigest = liveStatus.statusEvidenceDigest else {
            return failure(item, key: "worktree.clean.error.status_recheck_failed", fallback: "清理前无法完整复核最新 Git 工作区状态，已按 Fail-Closed 原则中止")
        }
        guard liveDigest == expectedStatusDigest else {
            return failure(item, key: "worktree.clean.error.toctou_dirty", fallback: "清理前复核发现工作区文件状态或内容与确认快照不一致，已自动拦截")
        }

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

        // 6. 临近移入废纸篓前最终刷新本条活跃进程、锁、授权根与管理目录身份，防止慢速遍历期间状态变化
        if let lateActiveProc = activeProcessProvider().activeProcess(inWorktreePath: item.path) {
            return ItemOutcome(
                id: item.id, itemID: item.id, path: item.path, branchName: item.branchName,
                succeeded: false, estimatedTrashBytes: 0, localBranchDeleted: false,
                message: LocalizedMessage(
                    key: "worktree.clean.error.active_process",
                    arguments: [lateActiveProc],
                    fallback: "检测到进程 \(lateActiveProc) 正在使用该工作区，已拦截跳过"
                )
            )
        }
        guard !FileManager.default.fileExists(atPath: "\(item.adminDirPath)/locked"),
              FileManager.default.fileExists(atPath: wtAuthorizedRoot),
              FileManager.default.fileExists(atPath: mainAuthorizedRoot),
              GitWorktreeScanner.readFileIdentity(atPath: item.adminDirPath) == expectedAdminID,
              GitWorktreeScanner.readFileIdentity(atPath: item.mainGitDirPath) == expectedMainGitID else {
            return failure(item, key: "worktree.clean.error.admin_identity_changed", fallback: "临近移入废纸篓前检测到锁、授权目录或管理元数据已变化，已自动拦截")
        }

        // 将工作区目录移入系统废纸篓（绝不硬删）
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

        // 7. 临近移走单条 `.git/worktrees/<adminName>` 元数据前再次核验身份与锁
        guard !FileManager.default.fileExists(atPath: "\(item.adminDirPath)/locked"),
              GitWorktreeScanner.readFileIdentity(atPath: item.adminDirPath) == expectedAdminID else {
            return failure(
                item,
                key: "worktree.clean.error.metadata_trash_failed",
                fallback: "工作区已移入废纸篓，但单条 Git 元数据临近移动时身份或锁状态已变化"
            )
        }
        do {
            _ = try trashMover.moveToTrash(at: URL(fileURLWithPath: verifiedAdminTarget.realPath, isDirectory: true))
        } catch {
            return failure(
                item,
                key: "worktree.clean.error.metadata_trash_failed",
                fallback: "工作区已移入废纸篓，但单条 Git 元数据移入废纸篓失败：\(error.localizedDescription)"
            )
        }

        // 8. 可选：严格校验所有剩余 Worktree 检出状态与真实默认分支后，执行安全 `git branch -d`
        let branchDeleted = deleteMergedLocalBranchSafelyIfRequested(
            item: item,
            options: options,
            gitExecutable: gitExecutable
        )

        let message: LocalizedMessage = branchDeleted
            ? LocalizedMessage(key: "worktree.clean.success.trashed_with_branch", fallback: "已移入废纸篓（含单条注册元数据），并安全清理已合入本地分支")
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

    /// 严格安全的本地分支清理：
    /// 1. 实时读取 `git worktree list --porcelain`（完整无截断），确认该分支未被主工作区或**任何其他剩余 Worktree**检出；
    /// 2. 实时核验非真实默认分支（`origin/HEAD`、主工作区当前分支、`main`、`master`）；
    /// 3. 实时核验 `refs/heads/<branch>` SHA 仍等于冻结 `expectedHeadSHA` 且确为默认主分支祖先；
    /// 4. 仅执行标准安全 `git branch -d <branch>`（绝不调用绕过 checkout 保护的 `update-ref -d` 或 `-D`）。
    private func deleteMergedLocalBranchSafelyIfRequested(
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

        // 1. 实时读取完整注册表，确认无任何剩余 Worktree 仍检出该分支
        guard let liveRegistry = GitWorktreeScanner.listGitWorktreeRegistry(
            mainRepoPath: item.mainRepoPath,
            gitExecutable: gitExecutable
        ) else {
            return false
        }
        if liveRegistry.checkedOutBranches.contains(branch) {
            return false
        }

        // 2. 实时核验真实默认分支与主工作区当前分支
        let liveDefault = GitWorktreeScanner.detectDefaultBranchStatic(
            mainRepoPath: item.mainRepoPath,
            gitExecutable: gitExecutable
        )
        let protectedNames = Set([
            item.commitStatus.baseBranchName,
            liveDefault.name,
            liveRegistry.mainWorktreeBranch,
            "main",
            "master"
        ].compactMap { $0?.lowercased() })
        if protectedNames.contains(branch.lowercased()) {
            return false
        }

        // 3. 实时核验分支 ref SHA 与冻结快照完全一致且确为默认分支祖先
        let refName = "refs/heads/\(branch)"
        guard let currentRefRes = try? BoundedSubprocessRunner.run(
            executable: gitExecutable,
            arguments: ["-C", item.mainRepoPath, "--no-optional-locks", "rev-parse", "--verify", refName],
            environmentOverrides: BoundedSubprocessRunner.nonInteractiveGitEnvironment,
            timeoutSeconds: 6
        ), currentRefRes.exitCode == 0, currentRefRes.isCompleteOutput,
              currentRefRes.stdout.lowercased() == expectedSHA.lowercased() else {
            return false
        }

        guard let baseRef = liveDefault.ref ?? item.commitStatus.baseBranchRef, !baseRef.isEmpty,
              let ancRes = try? BoundedSubprocessRunner.run(
                executable: gitExecutable,
                arguments: ["-C", item.mainRepoPath, "--no-optional-locks", "merge-base", "--is-ancestor", expectedSHA, baseRef],
                environmentOverrides: BoundedSubprocessRunner.nonInteractiveGitEnvironment,
                timeoutSeconds: 6
              ), ancRes.exitCode == 0, ancRes.isCompleteOutput else {
            return false
        }

        // 4. 仅使用标准安全 `git branch -d`（Git 原生强制检查未检出与已合入约束）
        guard let result = try? BoundedSubprocessRunner.run(
            executable: gitExecutable,
            arguments: ["-C", item.mainRepoPath, "branch", "-d", branch],
            environmentOverrides: BoundedSubprocessRunner.nonInteractiveGitEnvironment,
            timeoutSeconds: subprocessTimeoutSeconds
        ) else {
            return false
        }
        return result.exitCode == 0 && result.isCompleteOutput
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
