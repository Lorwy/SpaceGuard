import Foundation
import SpaceGuardCore

/// Git Worktree 授权扫描根目录定义。
public struct GitWorktreeScanRoot: Identifiable, Sendable, Equatable, Hashable, Codable {
    public enum Kind: String, Sendable, Equatable, Hashable, Codable {
        /// 常见代码根目录（如 `~/Code`、`~/Projects`）
        case codeDirectory
        /// AI Coding Agent 集中 Worktree 目录（如 `~/.codex/worktrees`、`~/.claude/worktrees`）
        case agentDirectory
        /// 用户手工添加的自定义开发目录
        case custom
    }

    public let id: String
    public let path: String
    public let kind: Kind
    public let isDefault: Bool
    public var isEnabled: Bool

    public init(
        id: String? = nil,
        path: String,
        kind: Kind,
        isDefault: Bool,
        isEnabled: Bool = true
    ) {
        let cleaned = (path as NSString).standardizingPath
        self.id = id ?? cleaned
        self.path = cleaned
        self.kind = kind
        self.isDefault = isDefault
        self.isEnabled = isEnabled
    }

    /// 构造默认的常见开发目录与 AI Agent Worktree 目录清单。
    public static func defaultRoots(
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path
    ) -> [GitWorktreeScanRoot] {
        let codeDirs = [
            "Code",
            "Projects",
            "Developer",
            "Workspace",
            "Repos",
            "git"
        ]
        let agentDirs = [
            ".codex/worktrees",
            ".claude/worktrees",
            ".cursor/worktrees",
            ".conductor/workspaces"
        ]
        let codeRoots = codeDirs.map { rel in
            GitWorktreeScanRoot(
                path: (homeDirectory as NSString).appendingPathComponent(rel),
                kind: .codeDirectory,
                isDefault: true,
                isEnabled: true
            )
        }
        let agentRoots = agentDirs.map { rel in
            GitWorktreeScanRoot(
                path: (homeDirectory as NSString).appendingPathComponent(rel),
                kind: .agentDirectory,
                isDefault: true,
                isEnabled: true
            )
        }
        return codeRoots + agentRoots
    }
}

/// 远端代码托管平台类型。
public enum GitHostingKind: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
    case github
    case gitlab
    case unknown
}

/// 用户为自建 Git 主机配置的平台映射（例如 `git.company.com -> gitlab`）。
public struct GitHostPlatformMapping: Identifiable, Sendable, Equatable, Hashable, Codable {
    public var id: String { host.lowercased() }
    public let host: String
    public let kind: GitHostingKind

    public init(host: String, kind: GitHostingKind) {
        self.host = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self.kind = kind
    }
}

/// 解析后的仓库远端托管描述（完整支持 GitHub `owner/repo` 与 GitLab 多级子组 `group/sub/.../repo`）。
public struct GitRemoteDescriptor: Sendable, Equatable, Hashable, Codable {
    public let kind: GitHostingKind
    public let host: String
    public let projectPath: String
    public let remoteName: String
    public let rawURL: String

    public init(
        kind: GitHostingKind,
        host: String,
        projectPath: String,
        remoteName: String,
        rawURL: String
    ) {
        self.kind = kind
        self.host = host
        self.projectPath = projectPath
        self.remoteName = remoteName
        self.rawURL = rawURL
    }

    /// 仓库级缓存标识键。
    public var cacheKey: String {
        "\(kind.rawValue)::\(host.lowercased())::\(projectPath.lowercased())"
    }
}

/// 关联 PR / MR 的状态。
public enum ChangeRequestState: String, Sendable, Equatable, Hashable, Codable {
    case open
    case merged
    case closed
}

/// 统一的 GitHub PR / GitLab MR 信息模型。
public struct ChangeRequestInfo: Sendable, Equatable, Hashable, Codable {
    public let platform: GitHostingKind
    public let number: Int
    public let title: String
    public let state: ChangeRequestState
    public let headBranch: String
    public let headSHA: String?
    public let mergeCommitSHA: String?
    public let squashCommitSHA: String?
    public let webURL: String?
    public let mergedAt: Date?
    public let isSquashMerged: Bool

    public init(
        platform: GitHostingKind,
        number: Int,
        title: String,
        state: ChangeRequestState,
        headBranch: String,
        headSHA: String? = nil,
        mergeCommitSHA: String? = nil,
        squashCommitSHA: String? = nil,
        webURL: String? = nil,
        mergedAt: Date? = nil,
        isSquashMerged: Bool = false
    ) {
        self.platform = platform
        self.number = number
        self.title = title
        self.state = state
        self.headBranch = headBranch
        self.headSHA = headSHA
        self.mergeCommitSHA = mergeCommitSHA
        self.squashCommitSHA = squashCommitSHA
        self.webURL = webURL
        self.mergedAt = mergedAt
        self.isSquashMerged = isSquashMerged
    }

    /// 展示编号（GitHub 为 `PR #123`，GitLab 为 `MR !123`）。
    public var displayBadge: String {
        switch platform {
        case .gitlab:
            return "MR !\(number)"
        case .github, .unknown:
            return "PR #\(number)"
        }
    }
}

/// 无法完成联网 PR/MR 核验的具体原因。
public enum RemoteVerificationUnavailableReason: Sendable, Equatable, Hashable, Codable {
    case offline
    case cliNotInstalled
    case notAuthenticated
    case unsupportedPlatform
    case rateLimited
    case apiError(String)
    case disabled
}

/// 远端 PR/MR 核验状态。
public enum RemoteVerificationStatus: Sendable, Equatable, Hashable, Codable {
    /// 纯本地仓库，未配置远端
    case notApplicable
    /// 已成功联网核验（`nil` 表示当前分支无关联 PR/MR）
    case verified(ChangeRequestInfo?)
    /// 无法完成联网核验（按安全红线绝不默认勾选）
    case unavailable(RemoteVerificationUnavailableReason)

    /// 已核验出的关联 PR/MR（若存在）。
    public var changeRequest: ChangeRequestInfo? {
        if case let .verified(info) = self {
            return info
        }
        return nil
    }
}

/// 工作区未提交改动统计。
public struct GitWorkingTreeStatus: Sendable, Equatable, Hashable, Codable {
    public let stagedCount: Int
    public let modifiedCount: Int
    public let untrackedCount: Int
    public let statusCheckFailed: Bool

    public init(
        stagedCount: Int = 0,
        modifiedCount: Int = 0,
        untrackedCount: Int = 0,
        statusCheckFailed: Bool = false
    ) {
        self.stagedCount = stagedCount
        self.modifiedCount = modifiedCount
        self.untrackedCount = untrackedCount
        self.statusCheckFailed = statusCheckFailed
    }

    public var totalDirtyCount: Int {
        stagedCount + modifiedCount + untrackedCount
    }

    public var isClean: Bool {
        !statusCheckFailed && totalDirtyCount == 0
    }
}

/// 本地分支提交相对默认主分支及上游的偏移状态。
public struct GitCommitStatus: Sendable, Equatable, Hashable, Codable {
    public let uniqueAheadCount: Int
    public let unpushedCount: Int
    public let isAncestorOfBase: Bool
    public let upstreamGone: Bool
    public let baseBranchName: String?

    public init(
        uniqueAheadCount: Int = 0,
        unpushedCount: Int = 0,
        isAncestorOfBase: Bool = false,
        upstreamGone: Bool = false,
        baseBranchName: String? = nil
    ) {
        self.uniqueAheadCount = uniqueAheadCount
        self.unpushedCount = unpushedCount
        self.isAncestorOfBase = isAncestorOfBase
        self.upstreamGone = upstreamGone
        self.baseBranchName = baseBranchName
    }
}

/// 综合本地 Git 与远端 PR/MR 判定出的合入状态。
public enum GitWorktreeMergeStatus: Sendable, Equatable, Hashable, Codable {
    /// 已通过关联 PR/MR 核验合入（且 SHA 一致无新提交）
    case mergedByChangeRequest(isSquash: Bool)
    /// 纯本地无远端仓库且已合入本地默认主分支
    case mergedLocally
    /// PR/MR 曾合入，但本地 HEAD 存在合入后新提交或发生了同名分支复用
    case mergedWithNewCommits
    /// 关联 PR/MR 仍处于打开状态
    case openChangeRequest
    /// 关联 PR/MR 已关闭但未合入
    case closedUnmerged
    /// 尚未合入
    case unmerged
    /// 绑定远端但无法完成联网核验
    case unverifiedRemote(RemoteVerificationUnavailableReason)
}

/// 智能推荐分级。
public enum GitWorktreeRecommendation: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
    /// 推荐默认勾选（失效元数据，或已确认合入 + 干净 + 无活跃任务）
    case recommendedClean
    /// 超过闲置天数阈值但未合入/未核验（不默认勾选，供人工核对）
    case idleReviewRequired
    /// 需核对（无法联网核验 / PR 进行中 / 关闭未合入 / 近期未合入）
    case reviewRequired
    /// 高风险（有未提交改动 / 未合入独有提交 / 合入后有新提交）
    case highRiskDirty
    /// 受保护 / 使用中（锁定 / 活跃进程占用 / 极近期写入 / 命中 Denylist）
    case protectedActive
}

/// 不默认勾选或拦截的原因标签。
public enum GitWorktreeBlockReason: Sendable, Equatable, Hashable, Codable {
    case uncommittedChanges(Int)
    case statusCheckFailed
    case unmergedUniqueCommits(Int)
    case openChangeRequest
    case closedUnmerged
    case mergedWithNewCommits
    case remoteUnverified(RemoteVerificationUnavailableReason)
    case locked(String?)
    case activeProcess(String)
    case recentlyActive
    case denylistProtected
    case idleUnmerged(days: Int)
}

/// 单条 Git Worktree 的完整扫描与评估快照。
public struct GitWorktreeItem: Identifiable, Sendable, Equatable, Hashable, Codable {
    public let id: String
    /// `.git/worktrees/<adminName>` 中的管理目录名
    public let worktreeAdminName: String
    public let mainRepoPath: String
    public let mainRepoName: String
    public let path: String
    public let branchName: String?
    public let headSHA: String?
    public let isDetachedHead: Bool
    /// Worktree 目录已不存在，仅主仓库留有失效元数据
    public let isPrunable: Bool
    public let isLocked: Bool
    public let lockReason: String?
    public let activeProcessName: String?
    public let lastActivityAt: Date?
    public let isRecentlyActive: Bool
    public let workingTree: GitWorkingTreeStatus
    public let commitStatus: GitCommitStatus
    public let remoteDescriptor: GitRemoteDescriptor?
    public let remoteVerification: RemoteVerificationStatus
    public let mergeStatus: GitWorktreeMergeStatus
    public let recommendation: GitWorktreeRecommendation
    public let nonDefaultReasons: [GitWorktreeBlockReason]
    public let identity: FileIdentity?
    /// 该 Worktree 自身目录独立占用的磁盘字节数（不含主仓库共享 `.git` 对象库）
    public let allocatedBytes: Int64?
    /// 其中构建产物/依赖缓存占用的字节数（如 `.build`、`node_modules`、`target`）
    public let buildArtifactBytes: Int64?
    /// 占比最高的前 2 个构建产物目录名称
    public let topBuildArtifactNames: [String]
    /// 扫描时采用的闲置天数阈值
    public let idleThresholdDays: Int

    public init(
        id: String,
        worktreeAdminName: String,
        mainRepoPath: String,
        mainRepoName: String,
        path: String,
        branchName: String?,
        headSHA: String?,
        isDetachedHead: Bool,
        isPrunable: Bool,
        isLocked: Bool,
        lockReason: String?,
        activeProcessName: String?,
        lastActivityAt: Date?,
        isRecentlyActive: Bool,
        workingTree: GitWorkingTreeStatus,
        commitStatus: GitCommitStatus,
        remoteDescriptor: GitRemoteDescriptor?,
        remoteVerification: RemoteVerificationStatus,
        mergeStatus: GitWorktreeMergeStatus,
        recommendation: GitWorktreeRecommendation,
        nonDefaultReasons: [GitWorktreeBlockReason],
        identity: FileIdentity?,
        allocatedBytes: Int64?,
        buildArtifactBytes: Int64? = nil,
        topBuildArtifactNames: [String] = [],
        idleThresholdDays: Int = 7
    ) {
        self.id = id
        self.worktreeAdminName = worktreeAdminName
        self.mainRepoPath = mainRepoPath
        self.mainRepoName = mainRepoName
        self.path = path
        self.branchName = branchName
        self.headSHA = headSHA
        self.isDetachedHead = isDetachedHead
        self.isPrunable = isPrunable
        self.isLocked = isLocked
        self.lockReason = lockReason
        self.activeProcessName = activeProcessName
        self.lastActivityAt = lastActivityAt
        self.isRecentlyActive = isRecentlyActive
        self.workingTree = workingTree
        self.commitStatus = commitStatus
        self.remoteDescriptor = remoteDescriptor
        self.remoteVerification = remoteVerification
        self.mergeStatus = mergeStatus
        self.recommendation = recommendation
        self.nonDefaultReasons = nonDefaultReasons
        self.identity = identity
        self.allocatedBytes = allocatedBytes
        self.buildArtifactBytes = buildArtifactBytes
        self.topBuildArtifactNames = topBuildArtifactNames
        self.idleThresholdDays = idleThresholdDays
    }

    /// 是否由智能推荐默认勾选。
    public var isDefaultSelected: Bool {
        recommendation == .recommendedClean
    }

    /// 是否允许用户选择清理（锁定/活跃/受保护条目禁止勾选）。
    public var isSelectableForCleanup: Bool {
        recommendation != .protectedActive
    }

    /// 是否已确认合入且可随工作区安全清理本地分支。
    public var canCleanMergedLocalBranch: Bool {
        guard let branchName, !branchName.isEmpty, !isDetachedHead else { return false }
        switch mergeStatus {
        case .mergedByChangeRequest, .mergedLocally:
            return true
        default:
            return false
        }
    }

    /// 清理该分支时是否属于 Squash 合入（需要用户确认后走 `git branch -D`）。
    public var isSquashMergedBranch: Bool {
        if case let .mergedByChangeRequest(isSquash) = mergeStatus {
            return isSquash && !commitStatus.isAncestorOfBase
        }
        return false
    }

    /// 相对给定时间的闲置天数。
    public func idleDays(relativeTo now: Date = Date()) -> Int? {
        guard let lastActivityAt else { return nil }
        let seconds = max(0, now.timeIntervalSince(lastActivityAt))
        return Int(seconds / 86_400)
    }

    /// 跨重启识别「新增可清理工作区」的稳定指纹。
    public var fingerprint: String {
        "\(mainRepoPath)::\(worktreeAdminName)::\(path)"
    }

    /// 复制并更新体积统计字段。
    public func updatingFootprint(
        allocatedBytes: Int64?,
        buildArtifactBytes: Int64?,
        topBuildArtifactNames: [String]
    ) -> GitWorktreeItem {
        GitWorktreeItem(
            id: id,
            worktreeAdminName: worktreeAdminName,
            mainRepoPath: mainRepoPath,
            mainRepoName: mainRepoName,
            path: path,
            branchName: branchName,
            headSHA: headSHA,
            isDetachedHead: isDetachedHead,
            isPrunable: isPrunable,
            isLocked: isLocked,
            lockReason: lockReason,
            activeProcessName: activeProcessName,
            lastActivityAt: lastActivityAt,
            isRecentlyActive: isRecentlyActive,
            workingTree: workingTree,
            commitStatus: commitStatus,
            remoteDescriptor: remoteDescriptor,
            remoteVerification: remoteVerification,
            mergeStatus: mergeStatus,
            recommendation: recommendation,
            nonDefaultReasons: nonDefaultReasons,
            identity: identity,
            allocatedBytes: allocatedBytes,
            buildArtifactBytes: buildArtifactBytes,
            topBuildArtifactNames: topBuildArtifactNames,
            idleThresholdDays: idleThresholdDays
        )
    }
}

/// 按主仓库（项目）聚合的 Worktree 分组。
public struct GitWorktreeRepoGroup: Identifiable, Sendable, Equatable, Hashable, Codable {
    public let id: String
    public let repoName: String
    public let mainRepoPath: String
    public let defaultBranchName: String?
    public let remoteDescriptor: GitRemoteDescriptor?
    public let worktrees: [GitWorktreeItem]

    public init(
        repoName: String,
        mainRepoPath: String,
        defaultBranchName: String?,
        remoteDescriptor: GitRemoteDescriptor?,
        worktrees: [GitWorktreeItem]
    ) {
        self.id = mainRepoPath
        self.repoName = repoName
        self.mainRepoPath = mainRepoPath
        self.defaultBranchName = defaultBranchName
        self.remoteDescriptor = remoteDescriptor
        self.worktrees = worktrees
    }

    /// 本项目下全部 Worktree 独立占用字节汇总（不含主仓库共享 `.git`）。
    public var totalIndependentBytes: Int64 {
        worktrees.reduce(0) { $0 + ($1.allocatedBytes ?? 0) }
    }

    /// 本项目下智能推荐默认清理的条目数。
    public var recommendedCount: Int {
        worktrees.filter(\.isDefaultSelected).count
    }

    /// 本项目下智能推荐默认清理可释放字节数。
    public var recommendedBytes: Int64 {
        worktrees.filter(\.isDefaultSelected).reduce(0) { $0 + ($1.allocatedBytes ?? 0) }
    }
}

/// 一次完整 Git Worktree 扫描汇总结果。
public struct GitWorktreeScanResult: Sendable, Equatable, Codable {
    public let groups: [GitWorktreeRepoGroup]
    public let scannedRoots: [String]
    public let skippedDirectoryCount: Int
    public let scannedAt: Date
    public let gitExecutableAvailable: Bool
    public let remoteVerificationPerformed: Bool

    public init(
        groups: [GitWorktreeRepoGroup],
        scannedRoots: [String],
        skippedDirectoryCount: Int,
        scannedAt: Date,
        gitExecutableAvailable: Bool,
        remoteVerificationPerformed: Bool
    ) {
        self.groups = groups
        self.scannedRoots = scannedRoots
        self.skippedDirectoryCount = skippedDirectoryCount
        self.scannedAt = scannedAt
        self.gitExecutableAvailable = gitExecutableAvailable
        self.remoteVerificationPerformed = remoteVerificationPerformed
    }

    /// 展平的全部 Worktree 条目。
    public var allWorktrees: [GitWorktreeItem] {
        groups.flatMap(\.worktrees)
    }

    /// 全部智能推荐默认清理项。
    public var recommendedItems: [GitWorktreeItem] {
        allWorktrees.filter(\.isDefaultSelected)
    }

    /// 全部智能推荐默认清理预计释放字节数。
    public var recommendedBytes: Int64 {
        recommendedItems.reduce(0) { $0 + ($1.allocatedBytes ?? 0) }
    }

    /// 全部已发现 Worktree 独立占用总字节数。
    public var totalIndependentBytes: Int64 {
        allWorktrees.reduce(0) { $0 + ($1.allocatedBytes ?? 0) }
    }

    /// 长期闲置需人工核对条目数。
    public var idleReviewCount: Int {
        allWorktrees.filter { $0.recommendation == .idleReviewRequired }.count
    }

    /// 失效元数据条目数。
    public var prunableCount: Int {
        allWorktrees.filter(\.isPrunable).count
    }

    /// 更新后台并发算出的独立占用体积与构建产物占比。
    public func updatingFootprints(
        _ map: [String: (allocatedBytes: Int64?, buildArtifactBytes: Int64?, topBuildArtifactNames: [String])]
    ) -> GitWorktreeScanResult {
        let updatedGroups = groups.map { group in
            let updatedItems = group.worktrees.map { item -> GitWorktreeItem in
                guard let info = map[item.id] else { return item }
                return item.updatingFootprint(
                    allocatedBytes: info.allocatedBytes,
                    buildArtifactBytes: info.buildArtifactBytes,
                    topBuildArtifactNames: info.topBuildArtifactNames
                )
            }
            return GitWorktreeRepoGroup(
                repoName: group.repoName,
                mainRepoPath: group.mainRepoPath,
                defaultBranchName: group.defaultBranchName,
                remoteDescriptor: group.remoteDescriptor,
                worktrees: updatedItems
            )
        }
        return GitWorktreeScanResult(
            groups: updatedGroups,
            scannedRoots: scannedRoots,
            skippedDirectoryCount: skippedDirectoryCount,
            scannedAt: scannedAt,
            gitExecutableAvailable: gitExecutableAvailable,
            remoteVerificationPerformed: remoteVerificationPerformed
        )
    }

    /// 移除指定 ID 集合对应的已清理条目，并自动剔除变空的仓库分组。
    public func removing(itemIDs: Set<String>) -> GitWorktreeScanResult {
        let updatedGroups = groups.compactMap { group -> GitWorktreeRepoGroup? in
            let remaining = group.worktrees.filter { !itemIDs.contains($0.id) }
            guard !remaining.isEmpty else { return nil }
            return GitWorktreeRepoGroup(
                repoName: group.repoName,
                mainRepoPath: group.mainRepoPath,
                defaultBranchName: group.defaultBranchName,
                remoteDescriptor: group.remoteDescriptor,
                worktrees: remaining
            )
        }
        return GitWorktreeScanResult(
            groups: updatedGroups,
            scannedRoots: scannedRoots,
            skippedDirectoryCount: skippedDirectoryCount,
            scannedAt: scannedAt,
            gitExecutableAvailable: gitExecutableAvailable,
            remoteVerificationPerformed: remoteVerificationPerformed
        )
    }
}
