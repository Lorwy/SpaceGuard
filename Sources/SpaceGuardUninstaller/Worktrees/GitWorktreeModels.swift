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

/// Worktree 目录在磁盘上的真实存在性状态（严格区分已确认缺失与离线卷/无权限不可验证）。
public enum WorktreePathExistenceState: Sendable, Equatable, Hashable, Codable {
    /// 目录存在且可读
    case exists
    /// 所在卷已挂载且上层目录可读，确认该路径为 `ENOENT` 真实缺失
    case confirmedMissing
    /// 无法确认（如外置卷未挂载、父目录无权限 `EACCES`/`EPERM` 或符号链接异常）
    case unverifiable(String)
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

/// 统一的 GitHub PR / GitLab MR 信息模型（绑定来源仓库与目标分支，防止跨 Fork 同名分支误匹配）。
public struct ChangeRequestInfo: Sendable, Equatable, Hashable, Codable {
    public let platform: GitHostingKind
    public let number: Int
    public let title: String
    public let state: ChangeRequestState
    public let headBranch: String
    public let baseBranch: String?
    public let isSameRepositoryHead: Bool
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
        baseBranch: String? = nil,
        isSameRepositoryHead: Bool = true,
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
        self.baseBranch = baseBranch
        self.isSameRepositoryHead = isSameRepositoryHead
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
    case paginationTruncated
    case apiError(String)
    case disabled
}

/// 远端 PR/MR 核验状态。
public enum RemoteVerificationStatus: Sendable, Equatable, Hashable, Codable {
    /// 纯本地仓库，未配置远端
    case notApplicable
    /// 已成功联网核验（`nil` 表示完整检索后确认该分支无关联 PR/MR）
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

/// 工作区未提交改动与被忽略文件统计。
public struct GitWorkingTreeStatus: Sendable, Equatable, Hashable, Codable {
    public let stagedCount: Int
    public let modifiedCount: Int
    public let untrackedCount: Int
    /// 被 `.gitignore` 忽略但**不属于已知可重建构建缓存**的本地文件数（如 `.env`、验收包 `.zip`、本地配置）
    public let ignoredNonCacheCount: Int
    /// 最多前 3 个被忽略非缓存文件路径样本，用于向用户透明提示
    public let ignoredNonCacheSamples: [String]
    /// 工作区内确认属于已知可重建构建/依赖缓存的顶层相对目录（如 `.build`、`node_modules`、`target`）
    public let rebuildableCacheRelativePaths: [String]
    public let statusCheckFailed: Bool

    public init(
        stagedCount: Int = 0,
        modifiedCount: Int = 0,
        untrackedCount: Int = 0,
        ignoredNonCacheCount: Int = 0,
        ignoredNonCacheSamples: [String] = [],
        rebuildableCacheRelativePaths: [String] = [],
        statusCheckFailed: Bool = false
    ) {
        self.stagedCount = stagedCount
        self.modifiedCount = modifiedCount
        self.untrackedCount = untrackedCount
        self.ignoredNonCacheCount = ignoredNonCacheCount
        self.ignoredNonCacheSamples = ignoredNonCacheSamples
        self.rebuildableCacheRelativePaths = rebuildableCacheRelativePaths
        self.statusCheckFailed = statusCheckFailed
    }

    public var totalDirtyCount: Int {
        stagedCount + modifiedCount + untrackedCount
    }

    public var isClean: Bool {
        !statusCheckFailed && totalDirtyCount == 0
    }

    public var hasNonRebuildableIgnoredFiles: Bool {
        ignoredNonCacheCount > 0
    }
}

/// 本地分支提交相对默认主分支及上游的偏移状态（显式区分「已核实为 0」与「未知/失败」）。
public struct GitCommitStatus: Sendable, Equatable, Hashable, Codable {
    public let uniqueAheadCount: Int?
    public let unpushedCount: Int?
    public let isAncestorOfBase: Bool
    public let commitStatusVerified: Bool
    public let upstreamGone: Bool
    public let baseBranchName: String?
    public let baseBranchRef: String?

    public init(
        uniqueAheadCount: Int? = nil,
        unpushedCount: Int? = nil,
        isAncestorOfBase: Bool = false,
        commitStatusVerified: Bool = false,
        upstreamGone: Bool = false,
        baseBranchName: String? = nil,
        baseBranchRef: String? = nil
    ) {
        self.uniqueAheadCount = uniqueAheadCount
        self.unpushedCount = unpushedCount
        self.isAncestorOfBase = isAncestorOfBase
        self.commitStatusVerified = commitStatusVerified
        self.upstreamGone = upstreamGone
        self.baseBranchName = baseBranchName
        self.baseBranchRef = baseBranchRef
    }
}

/// 综合本地 Git 与远端 PR/MR 判定出的合入状态。
public enum GitWorktreeMergeStatus: Sendable, Equatable, Hashable, Codable {
    /// 已通过关联 PR/MR 核验合入（且 SHA 一致无新提交）
    case mergedByChangeRequest(isSquash: Bool)
    /// 纯本地无远端仓库（或已完整联网确认无 PR/MR）且已核实合入默认主分支
    case mergedLocally
    /// PR/MR 曾合入，但本地 HEAD 存在合入后新提交或发生了同名分支复用
    case mergedWithNewCommits
    /// 关联 PR/MR 仍处于打开状态
    case openChangeRequest
    /// 关联 PR/MR 已关闭但未合入
    case closedUnmerged
    /// 尚未合入
    case unmerged
    /// 提交合入关系未知或核验失败
    case unknownCommitStatus
    /// 绑定远端但无法完成联网核验
    case unverifiedRemote(RemoteVerificationUnavailableReason)

    /// 是否已明确核实为可安全归类的已合入状态。
    public var isConfirmedMerged: Bool {
        switch self {
        case .mergedByChangeRequest, .mergedLocally:
            return true
        default:
            return false
        }
    }
}

/// 智能推荐分级。
public enum GitWorktreeRecommendation: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
    /// 推荐默认勾选（已确认缺失且无独有提交，或已确认合入 + 干净 + 无非缓存忽略文件 + 无活跃任务）
    case recommendedClean
    /// 超过闲置天数阈值但未合入/未核验（不默认勾选，供人工核对）
    case idleReviewRequired
    /// 需核对（无法联网核验 / 含被忽略本地文件 / PR 进行中 / 关闭未合入 / 近期未合入）
    case reviewRequired
    /// 高风险（有未提交改动 / 未合入独有提交 / 合入后有新提交 / 提交计数未知）
    case highRiskDirty
    /// 受保护 / 只读（超出授权目录 / 双向注册未闭合 / 含嵌套仓库 / 离线卷不可确认 / 锁定 / 活跃占用 / Denylist）
    case protectedActive
}

/// 不默认勾选或阻断的原因标签。
public enum GitWorktreeBlockReason: Sendable, Equatable, Hashable, Codable {
    case outsideAuthorizedRoots
    case unverifiedBidirectionalLink
    case containsNestedGitRepos
    case pathUnverifiable(String)
    case uncommittedChanges(Int)
    case statusCheckFailed
    case commitStatusUnknown
    case ignoredNonCacheFiles(count: Int, samples: [String])
    case missingWithUnmergedHead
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

/// 单条 Git Worktree 的完整冻结扫描与安全评估快照。
public struct GitWorktreeItem: Identifiable, Sendable, Equatable, Hashable, Codable {
    public let id: String
    /// `.git/worktrees/<adminName>` 中的管理目录名
    public let worktreeAdminName: String
    public let adminDirPath: String
    public let adminDirIdentity: FileIdentity?
    public let mainRepoPath: String
    public let mainGitDirPath: String
    public let mainGitDirIdentity: FileIdentity?
    public let mainRepoName: String
    public let path: String
    public let authorizedRootPath: String?
    public let isWithinAuthorizedRoots: Bool
    public let dotGitPointerIdentity: FileIdentity?
    public let isBidirectionalLinkVerified: Bool
    public let containsNestedGitRepos: Bool
    public let pathExistenceState: WorktreePathExistenceState
    public let branchName: String?
    public let headSHA: String?
    public let isDetachedHead: Bool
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
    /// 其中可重建构建产物/依赖缓存占用的字节数（如 `.build`、`node_modules`、`target`）
    public let buildArtifactBytes: Int64?
    /// 占比最高的前 2 个构建产物目录名称
    public let topBuildArtifactNames: [String]
    /// 体积测量是否完整（若触达深度或条目上限则为 `false`，展示为下界估算 `≥`）
    public let isFootprintComplete: Bool
    /// 扫描时采用的闲置天数阈值
    public let idleThresholdDays: Int

    public init(
        id: String,
        worktreeAdminName: String,
        adminDirPath: String = "",
        adminDirIdentity: FileIdentity? = nil,
        mainRepoPath: String,
        mainGitDirPath: String = "",
        mainGitDirIdentity: FileIdentity? = nil,
        mainRepoName: String,
        path: String,
        authorizedRootPath: String? = nil,
        isWithinAuthorizedRoots: Bool = true,
        dotGitPointerIdentity: FileIdentity? = nil,
        isBidirectionalLinkVerified: Bool = true,
        containsNestedGitRepos: Bool = false,
        pathExistenceState: WorktreePathExistenceState = .exists,
        branchName: String?,
        headSHA: String?,
        isDetachedHead: Bool,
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
        isFootprintComplete: Bool = true,
        idleThresholdDays: Int = 7
    ) {
        self.id = id
        self.worktreeAdminName = worktreeAdminName
        self.adminDirPath = adminDirPath
        self.adminDirIdentity = adminDirIdentity
        self.mainRepoPath = mainRepoPath
        self.mainGitDirPath = mainGitDirPath
        self.mainGitDirIdentity = mainGitDirIdentity
        self.mainRepoName = mainRepoName
        self.path = path
        self.authorizedRootPath = authorizedRootPath
        self.isWithinAuthorizedRoots = isWithinAuthorizedRoots
        self.dotGitPointerIdentity = dotGitPointerIdentity
        self.isBidirectionalLinkVerified = isBidirectionalLinkVerified
        self.containsNestedGitRepos = containsNestedGitRepos
        self.pathExistenceState = pathExistenceState
        self.branchName = branchName
        self.headSHA = headSHA
        self.isDetachedHead = isDetachedHead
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
        self.isFootprintComplete = isFootprintComplete
        self.idleThresholdDays = idleThresholdDays
    }

    /// Worktree 目录已确认缺失（仅剩主仓管理注册元数据）。
    public var isPrunable: Bool {
        pathExistenceState == .confirmedMissing
    }

    /// 是否由智能推荐默认勾选。
    public var isDefaultSelected: Bool {
        recommendation == .recommendedClean
    }

    /// 是否允许用户勾选整树清理（受保护/超授权根/未闭合链接/含嵌套仓/离线卷项禁止整树勾选）。
    public var isSelectableForCleanup: Bool {
        recommendation != .protectedActive
    }

    /// 是否存在可独立安全清理的可重建构建缓存（即使工作区脏或未合入，也可只清构建缓存保留源码与 `.env`）。
    public var canCleanBuildCachesOnly: Bool {
        !isPrunable
            && isWithinAuthorizedRoots
            && isBidirectionalLinkVerified
            && !workingTree.rebuildableCacheRelativePaths.isEmpty
    }

    /// 是否已确认合入且可随工作区安全清理本地分支（必须拥有精确 `headSHA` 用于原子保护）。
    public var canCleanMergedLocalBranch: Bool {
        guard let branchName, !branchName.isEmpty, !isDetachedHead,
              let headSHA, !headSHA.isEmpty else {
            return false
        }
        return mergeStatus.isConfirmedMerged
    }

    /// 清理该分支时是否属于 Squash 合入（需基于期望 SHA 执行原子 `update-ref -d`）。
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

    /// 复制并更新体积统计与完整性标志。
    public func updatingFootprint(
        allocatedBytes: Int64?,
        buildArtifactBytes: Int64?,
        topBuildArtifactNames: [String],
        isFootprintComplete: Bool
    ) -> GitWorktreeItem {
        GitWorktreeItem(
            id: id,
            worktreeAdminName: worktreeAdminName,
            adminDirPath: adminDirPath,
            adminDirIdentity: adminDirIdentity,
            mainRepoPath: mainRepoPath,
            mainGitDirPath: mainGitDirPath,
            mainGitDirIdentity: mainGitDirIdentity,
            mainRepoName: mainRepoName,
            path: path,
            authorizedRootPath: authorizedRootPath,
            isWithinAuthorizedRoots: isWithinAuthorizedRoots,
            dotGitPointerIdentity: dotGitPointerIdentity,
            isBidirectionalLinkVerified: isBidirectionalLinkVerified,
            containsNestedGitRepos: containsNestedGitRepos,
            pathExistenceState: pathExistenceState,
            branchName: branchName,
            headSHA: headSHA,
            isDetachedHead: isDetachedHead,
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
            isFootprintComplete: isFootprintComplete,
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

    /// 本项目下智能推荐默认清理预计移入废纸篓字节数。
    public var recommendedBytes: Int64 {
        worktrees.filter(\.isDefaultSelected).reduce(0) { $0 + ($1.allocatedBytes ?? 0) }
    }
}

/// 一次完整 Git Worktree 扫描汇总结果。
public struct GitWorktreeScanResult: Sendable, Equatable, Codable {
    public let groups: [GitWorktreeRepoGroup]
    public let scannedRoots: [String]
    public let skippedDirectoryCount: Int
    public let wasDiscoveryTruncated: Bool
    public let scannedAt: Date
    public let gitExecutableAvailable: Bool
    public let remoteVerificationPerformed: Bool

    public init(
        groups: [GitWorktreeRepoGroup],
        scannedRoots: [String],
        skippedDirectoryCount: Int,
        wasDiscoveryTruncated: Bool = false,
        scannedAt: Date,
        gitExecutableAvailable: Bool,
        remoteVerificationPerformed: Bool
    ) {
        self.groups = groups
        self.scannedRoots = scannedRoots
        self.skippedDirectoryCount = skippedDirectoryCount
        self.wasDiscoveryTruncated = wasDiscoveryTruncated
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

    /// 全部智能推荐默认清理预计移入废纸篓字节数。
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

    /// 已确认缺失目录的失效元数据条目数。
    public var prunableCount: Int {
        allWorktrees.filter(\.isPrunable).count
    }

    /// 是否存在任何体积测量被截断或不完整的条目。
    public var hasIncompleteFootprints: Bool {
        allWorktrees.contains { !$0.isFootprintComplete }
    }

    /// 更新后台并发算出的独立占用体积与完整性标志。
    public func updatingFootprints(
        _ map: [String: (allocatedBytes: Int64?, buildArtifactBytes: Int64?, topBuildArtifactNames: [String], isComplete: Bool)]
    ) -> GitWorktreeScanResult {
        let updatedGroups = groups.map { group in
            let updatedItems = group.worktrees.map { item -> GitWorktreeItem in
                guard let info = map[item.id] else { return item }
                return item.updatingFootprint(
                    allocatedBytes: info.allocatedBytes,
                    buildArtifactBytes: info.buildArtifactBytes,
                    topBuildArtifactNames: info.topBuildArtifactNames,
                    isFootprintComplete: info.isComplete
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
            wasDiscoveryTruncated: wasDiscoveryTruncated,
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
            wasDiscoveryTruncated: wasDiscoveryTruncated,
            scannedAt: scannedAt,
            gitExecutableAvailable: gitExecutableAvailable,
            remoteVerificationPerformed: remoteVerificationPerformed
        )
    }
}
