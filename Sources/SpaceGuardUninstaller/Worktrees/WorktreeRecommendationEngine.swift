import Foundation
import SpaceGuardCore

/// Git Worktree 智能推荐判定引擎（纯函数，无 I/O，便于精确单测验证全部安全与负向边界）。
///
/// 核心铁律：
/// 1. 授权目录范围外、双向注册未闭合、含嵌套 Git 仓库/Worktree、路径不可核实（离线卷/无权限）、锁定或活跃占用，一律只读（`.protectedActive`），禁止整树清理；
/// 2. 已确认缺失目录（`.confirmedMissing`）仍需校验 HEAD 确实无未合入独有提交，保护 detached 独有提交与 reflog；
/// 3. 必须显式确认已合入（`.mergedByChangeRequest` 或 `.mergedLocally`）+ 工作区干净 + 无非缓存被忽略本地文件 + 提交计数已核实，才进入 `.recommendedClean`；
/// 4. 绑定远端但无法联网核验（含分页截断）、PR/MR `OPEN`/`CLOSED` 未合入、合入后存在新提交（SHA 不一致）、提交计数未知，一律绝不默认勾选。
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
        topBuildArtifactNames: [String],
        isFootprintComplete: Bool
    ) -> GitWorktreeItem {
        let itemID = "\(record.mainRepoPath)::\(record.adminName)"

        // 1. 先计算综合合入状态（无论是否受保护，都保留真实合入状态供只读展示）
        let mergeStatus = resolveMergeStatus(
            hasRemote: repoMeta.remoteDescriptor != nil,
            headSHA: local.headSHA,
            commitStatus: local.commitStatus,
            remoteVerification: remoteVerification
        )

        // 2. 收集全部硬保护原因（命中任意一条即归为 .protectedActive，只读不可勾选整树清理）
        var protectionReasons: [GitWorktreeBlockReason] = []
        if !record.isWithinAuthorizedRoots {
            protectionReasons.append(.outsideAuthorizedRoots)
        }
        if !record.isMainRepoWithinAuthorizedRoots {
            protectionReasons.append(.mainRepoOutsideAuthorizedRoots)
        }
        if record.pathExistenceState == .exists && denylist.isBlocked(path: record.worktreePath, isDirectory: true) {
            protectionReasons.append(.denylistProtected)
        }
        if case let .unverifiable(reason) = record.pathExistenceState {
            protectionReasons.append(.pathUnverifiable(reason))
        }
        if record.pathExistenceState == .exists && !record.isBidirectionalLinkVerified {
            protectionReasons.append(.unverifiedBidirectionalLink)
        }
        if record.pathExistenceState == .exists {
            switch record.nestedGitState {
            case .verifiedNone:
                break
            case .foundNestedGit:
                protectionReasons.append(.containsNestedGitRepos)
            case .unverifiable:
                protectionReasons.append(.nestedGitUnverifiable)
            }
        }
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
                isFootprintComplete: isFootprintComplete,
                idleThresholdDays: idleThresholdDays
            )
        }

        // 3. 已确认缺失目录（.confirmedMissing）：必须核实 HEAD 不存在未合入独有提交才允许默认推荐
        if record.pathExistenceState == .confirmedMissing {
            var missingReasons: [GitWorktreeBlockReason] = []
            if !local.commitStatus.commitStatusVerified {
                missingReasons.append(.commitStatusUnknown)
            } else if !local.commitStatus.isAncestorOfBase || (local.commitStatus.uniqueAheadCount ?? 1) > 0 {
                missingReasons.append(.missingWithUnmergedHead)
            }

            let rec: GitWorktreeRecommendation = missingReasons.isEmpty ? .recommendedClean : .highRiskDirty
            return makeItem(
                id: itemID,
                record: record,
                repoMeta: repoMeta,
                local: local,
                remoteVerification: remoteVerification,
                mergeStatus: mergeStatus,
                recommendation: rec,
                reasons: missingReasons,
                allocatedBytes: 0,
                buildArtifactBytes: 0,
                topBuildArtifactNames: [],
                isFootprintComplete: true,
                idleThresholdDays: idleThresholdDays
            )
        }

        // 4. 常规存在目录：收集全部阻断默认勾选的原因
        var reasons: [GitWorktreeBlockReason] = []
        if local.workingTree.statusCheckFailed {
            reasons.append(.statusCheckFailed)
        } else if !local.workingTree.isClean {
            reasons.append(.uncommittedChanges(local.workingTree.totalDirtyCount))
        }

        if local.workingTree.hasNonRebuildableIgnoredFiles {
            reasons.append(
                .ignoredNonCacheFiles(
                    count: local.workingTree.ignoredNonCacheCount,
                    samples: local.workingTree.ignoredNonCacheSamples
                )
            )
        }

        if !local.commitStatus.commitStatusVerified {
            reasons.append(.commitStatusUnknown)
        }

        switch mergeStatus {
        case .mergedByChangeRequest, .mergedLocally:
            break
        case .unknownCommitStatus:
            if !reasons.contains(.commitStatusUnknown) {
                reasons.append(.commitStatusUnknown)
            }
        case .mergedWithNewCommits:
            reasons.append(.mergedWithNewCommits)
        case .openChangeRequest:
            reasons.append(.openChangeRequest)
        case .closedUnmerged:
            reasons.append(.closedUnmerged)
        case let .unverifiedRemote(reason):
            reasons.append(.remoteUnverified(reason))
        case .unmerged:
            if let ahead = local.commitStatus.uniqueAheadCount, ahead > 0 {
                reasons.append(.unmergedUniqueCommits(ahead))
            }
        }

        let idleDays: Int?
        if let lastActivity = local.lastActivityAt {
            idleDays = Int(max(0, now.timeIntervalSince(lastActivity)) / 86_400)
        } else {
            idleDays = nil
        }

        // 5. 最终推荐分级：显式要求 mergeStatus.isConfirmedMerged（绝不因 reasons 为空误放行未合入项）
        let recommendation: GitWorktreeRecommendation
        if mergeStatus.isConfirmedMerged
            && local.workingTree.isClean
            && !local.workingTree.hasNonRebuildableIgnoredFiles
            && local.commitStatus.commitStatusVerified
            && reasons.isEmpty {
            recommendation = .recommendedClean
        } else if !local.workingTree.isClean
                    || local.workingTree.statusCheckFailed
                    || !local.commitStatus.commitStatusVerified
                    || mergeStatus == .mergedWithNewCommits
                    || mergeStatus == .unknownCommitStatus
                    || (mergeStatus == .unmerged && (local.commitStatus.uniqueAheadCount ?? 1) > 0) {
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
            isFootprintComplete: isFootprintComplete,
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
        guard commitStatus.commitStatusVerified else {
            // 若远端已明确不可用，优先保留 unverifiedRemote 提示，否则显式标记 unknownCommitStatus
            if hasRemote, case let .unavailable(reason) = remoteVerification {
                return .unverifiedRemote(reason)
            }
            return .unknownCommitStatus
        }

        guard hasRemote else {
            return (commitStatus.isAncestorOfBase && commitStatus.uniqueAheadCount == 0)
                ? .mergedLocally
                : .unmerged
        }

        switch remoteVerification {
        case .notApplicable:
            return (commitStatus.isAncestorOfBase && commitStatus.uniqueAheadCount == 0)
                ? .mergedLocally
                : .unmerged

        case let .unavailable(reason):
            // 严控口径：绑定远端但无法联网核验（含分页截断）时，绝不默认放行
            return .unverifiedRemote(reason)

        case let .verified(changeRequest):
            guard let cr = changeRequest else {
                // 已完整联网检索且无关联 PR/MR：仅当提交计数核实为 0 且已为默认主分支祖先时，归为本地已合入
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
        if commitStatus.isAncestorOfBase && commitStatus.uniqueAheadCount == 0 {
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
        isFootprintComplete: Bool,
        idleThresholdDays: Int
    ) -> GitWorktreeItem {
        GitWorktreeItem(
            id: id,
            worktreeAdminName: record.adminName,
            adminDirPath: record.adminDirPath,
            adminDirIdentity: record.adminDirIdentity,
            mainRepoPath: record.mainRepoPath,
            mainRepoAuthorizedRootPath: record.mainRepoAuthorizedRootPath,
            isMainRepoWithinAuthorizedRoots: record.isMainRepoWithinAuthorizedRoots,
            mainGitDirPath: record.mainGitDirPath,
            mainGitDirIdentity: record.mainGitDirIdentity,
            adminMetadataSnapshot: record.adminMetadataSnapshot,
            mainRepoName: repoMeta.repoName,
            path: record.worktreePath,
            authorizedRootPath: record.authorizedRootPath,
            isWithinAuthorizedRoots: record.isWithinAuthorizedRoots,
            dotGitPointerIdentity: record.dotGitPointerIdentity,
            isBidirectionalLinkVerified: record.isBidirectionalLinkVerified,
            nestedGitState: record.nestedGitState,
            pathExistenceState: record.pathExistenceState,
            branchName: local.branchName,
            headSHA: local.headSHA,
            isDetachedHead: local.isDetachedHead,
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
            isFootprintComplete: isFootprintComplete,
            idleThresholdDays: idleThresholdDays
        )
    }
}
