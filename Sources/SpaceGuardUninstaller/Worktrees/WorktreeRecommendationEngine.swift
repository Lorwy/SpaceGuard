import Foundation
import SpaceGuardCore

/// Git Worktree 智能推荐判定引擎（纯函数，无 I/O，便于精确单测验证全部边界条件）。
///
/// 核心铁律：
/// 1. 失效元数据（目录已缺失且未锁定）默认勾选；
/// 2. 绑定远端的仓库必须联网实锤 PR/MR `MERGED` 且 `HEAD` 与 PR/MR SHA 一致（防分支复用与合入后追加提交）；
/// 3. 绑定远端但无法联网核验、PR/MR 处于 `OPEN` / `CLOSED`、有未提交修改、有独有未合入提交、活跃进程/锁定，一律绝不默认勾选。
public enum WorktreeRecommendationEngine {
    static func evaluate(
        record: GitWorktreeScanner.DiscoveredWorktreeRecord,
        repoMeta: GitWorktreeScanner.RepoMetadata,
        local: GitWorktreeScanner.LocalWorktreeInspection,
        remoteVerification: RemoteVerificationStatus,
        denylist: HardcodedDenylist,
        idleThresholdDays: Int,
        now: Date,
        allocatedBytes: Int64?,
        buildArtifactBytes: Int64?,
        topBuildArtifactNames: [String]
    ) -> GitWorktreeItem {
        let itemID = "\(record.mainRepoPath)::\(record.adminName)"

        // 1. 最高优先级：Denylist 保护
        if !record.isPrunable && denylist.isBlocked(path: record.worktreePath, isDirectory: true) {
            return makeItem(
                id: itemID,
                record: record,
                repoMeta: repoMeta,
                local: local,
                remoteVerification: remoteVerification,
                mergeStatus: .unmerged,
                recommendation: .protectedActive,
                reasons: [.denylistProtected],
                allocatedBytes: allocatedBytes,
                buildArtifactBytes: buildArtifactBytes,
                topBuildArtifactNames: topBuildArtifactNames,
                idleThresholdDays: idleThresholdDays
            )
        }

        // 2. 失效元数据（目录已不存在，仅清主仓 `.git/worktrees/<id>`）
        if record.isPrunable {
            if record.isLocked {
                return makeItem(
                    id: itemID,
                    record: record,
                    repoMeta: repoMeta,
                    local: local,
                    remoteVerification: .notApplicable,
                    mergeStatus: .mergedLocally,
                    recommendation: .protectedActive,
                    reasons: [.locked(record.lockReason)],
                    allocatedBytes: 0,
                    buildArtifactBytes: 0,
                    topBuildArtifactNames: [],
                    idleThresholdDays: idleThresholdDays
                )
            }
            return makeItem(
                id: itemID,
                record: record,
                repoMeta: repoMeta,
                local: local,
                remoteVerification: .notApplicable,
                mergeStatus: .mergedLocally,
                recommendation: .recommendedClean,
                reasons: [],
                allocatedBytes: 0,
                buildArtifactBytes: 0,
                topBuildArtifactNames: [],
                idleThresholdDays: idleThresholdDays
            )
        }

        // 3. 计算综合合入状态（含 SHA 一致性校验，防同名分支复用与合入后追加提交）
        let mergeStatus = resolveMergeStatus(
            hasRemote: repoMeta.remoteDescriptor != nil,
            headSHA: local.headSHA,
            commitStatus: local.commitStatus,
            remoteVerification: remoteVerification
        )

        // 4. 活跃与锁定保护（不可选删）
        var protectionReasons: [GitWorktreeBlockReason] = []
        if record.isLocked {
            protectionReasons.append(.locked(record.lockReason))
        }
        if let activeProc = local.activeProcessName {
            protectionReasons.append(.activeProcess(activeProc))
        }
        if local.isRecentlyActive {
            protectionReasons.append(.recentlyActive)
        }
        if !protectionReasons.isEmpty {
            return makeItem(
                id: itemID,
                record: record,
                repoMeta: repoMeta,
                local: local,
                remoteVerification: remoteVerification,
                mergeStatus: mergeStatus,
                recommendation: .protectedActive,
                reasons: protectionReasons,
                allocatedBytes: allocatedBytes,
                buildArtifactBytes: buildArtifactBytes,
                topBuildArtifactNames: topBuildArtifactNames,
                idleThresholdDays: idleThresholdDays
            )
        }

        // 5. 收集全部阻断默认勾选的原因
        var reasons: [GitWorktreeBlockReason] = []
        if local.workingTree.statusCheckFailed {
            reasons.append(.statusCheckFailed)
        } else if !local.workingTree.isClean {
            reasons.append(.uncommittedChanges(local.workingTree.totalDirtyCount))
        }

        switch mergeStatus {
        case .mergedByChangeRequest, .mergedLocally:
            break
        case .mergedWithNewCommits:
            reasons.append(.mergedWithNewCommits)
        case .openChangeRequest:
            reasons.append(.openChangeRequest)
        case .closedUnmerged:
            reasons.append(.closedUnmerged)
        case let .unverifiedRemote(reason):
            reasons.append(.remoteUnverified(reason))
        case .unmerged:
            if local.commitStatus.uniqueAheadCount > 0 {
                reasons.append(.unmergedUniqueCommits(local.commitStatus.uniqueAheadCount))
            }
        }

        let idleDays: Int?
        if let lastActivity = local.lastActivityAt {
            idleDays = Int(max(0, now.timeIntervalSince(lastActivity)) / 86_400)
        } else {
            idleDays = nil
        }

        // 6. 最终分级
        let recommendation: GitWorktreeRecommendation
        if local.workingTree.isClean && reasons.isEmpty {
            recommendation = .recommendedClean
        } else if !local.workingTree.isClean
                    || local.workingTree.statusCheckFailed
                    || mergeStatus == .mergedWithNewCommits
                    || (mergeStatus == .unmerged && local.commitStatus.uniqueAheadCount > 0) {
            recommendation = .highRiskDirty
        } else if let days = idleDays, days >= idleThresholdDays {
            if case .unmerged = mergeStatus {
                reasons.append(.idleUnmerged(days: days))
            }
            recommendation = .idleReviewRequired
        } else {
            recommendation = .reviewRequired
        }

        return makeItem(
            id: itemID,
            record: record,
            repoMeta: repoMeta,
            local: local,
            remoteVerification: remoteVerification,
            mergeStatus: mergeStatus,
            recommendation: recommendation,
            reasons: reasons,
            allocatedBytes: allocatedBytes,
            buildArtifactBytes: buildArtifactBytes,
            topBuildArtifactNames: topBuildArtifactNames,
            idleThresholdDays: idleThresholdDays
        )
    }

    /// 综合远端 PR/MR 核验结果与本地 Git 提交关系，判定真实合入状态。
    public static func resolveMergeStatus(
        hasRemote: Bool,
        headSHA: String?,
        commitStatus: GitCommitStatus,
        remoteVerification: RemoteVerificationStatus
    ) -> GitWorktreeMergeStatus {
        guard hasRemote else {
            return commitStatus.isAncestorOfBase ? .mergedLocally : .unmerged
        }

        switch remoteVerification {
        case .notApplicable:
            return commitStatus.isAncestorOfBase ? .mergedLocally : .unmerged

        case let .unavailable(reason):
            // 严控口径：绑定远端但无法联网核验时，绝不默认放行
            return .unverifiedRemote(reason)

        case let .verified(changeRequest):
            guard let cr = changeRequest else {
                // 已成功联网但该分支/Detached HEAD 无关联 PR/MR：若已合入主分支且无独有提交，视为已合入
                if commitStatus.isAncestorOfBase && commitStatus.uniqueAheadCount == 0 {
                    return .mergedLocally
                }
                return .unmerged
            }

            switch cr.state {
            case .open:
                return .openChangeRequest
            case .closed:
                return .closedUnmerged
            case .merged:
                // SHA 一致性校验：防止同名分支复用或 PR/MR 合入后本地又追加了新提交
                let shaMatches = isLocalHeadCoveredByMergedRequest(
                    localHeadSHA: headSHA,
                    commitStatus: commitStatus,
                    changeRequest: cr
                )
                guard shaMatches else {
                    return .mergedWithNewCommits
                }
                let isSquash = cr.isSquashMerged || !commitStatus.isAncestorOfBase
                return .mergedByChangeRequest(isSquash: isSquash)
            }
        }
    }

    private static func isLocalHeadCoveredByMergedRequest(
        localHeadSHA: String?,
        commitStatus: GitCommitStatus,
        changeRequest: ChangeRequestInfo
    ) -> Bool {
        if commitStatus.isAncestorOfBase {
            return true
        }
        guard let local = localHeadSHA?.lowercased(), !local.isEmpty else {
            return false
        }
        let knownMergedSHAs = [
            changeRequest.headSHA,
            changeRequest.mergeCommitSHA,
            changeRequest.squashCommitSHA
        ].compactMap { $0?.lowercased() }

        return knownMergedSHAs.contains { candidate in
            candidate == local || candidate.hasPrefix(local) || local.hasPrefix(candidate)
        }
    }

    private static func makeItem(
        id: String,
        record: GitWorktreeScanner.DiscoveredWorktreeRecord,
        repoMeta: GitWorktreeScanner.RepoMetadata,
        local: GitWorktreeScanner.LocalWorktreeInspection,
        remoteVerification: RemoteVerificationStatus,
        mergeStatus: GitWorktreeMergeStatus,
        recommendation: GitWorktreeRecommendation,
        reasons: [GitWorktreeBlockReason],
        allocatedBytes: Int64?,
        buildArtifactBytes: Int64?,
        topBuildArtifactNames: [String],
        idleThresholdDays: Int
    ) -> GitWorktreeItem {
        GitWorktreeItem(
            id: id,
            worktreeAdminName: record.adminName,
            mainRepoPath: record.mainRepoPath,
            mainRepoName: repoMeta.repoName,
            path: record.worktreePath,
            branchName: local.branchName,
            headSHA: local.headSHA,
            isDetachedHead: local.isDetachedHead,
            isPrunable: record.isPrunable,
            isLocked: record.isLocked,
            lockReason: record.lockReason,
            activeProcessName: local.activeProcessName,
            lastActivityAt: local.lastActivityAt,
            isRecentlyActive: local.isRecentlyActive,
            workingTree: local.workingTree,
            commitStatus: local.commitStatus,
            remoteDescriptor: repoMeta.remoteDescriptor,
            remoteVerification: remoteVerification,
            mergeStatus: mergeStatus,
            recommendation: recommendation,
            nonDefaultReasons: reasons,
            identity: local.identity,
            allocatedBytes: allocatedBytes,
            buildArtifactBytes: buildArtifactBytes,
            topBuildArtifactNames: topBuildArtifactNames,
            idleThresholdDays: idleThresholdDays
        )
    }
}
