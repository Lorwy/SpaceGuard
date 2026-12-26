import Foundation
import SpaceGuardCore
import SpaceGuardStorage

public enum DevScanCoverage: String, Sendable, Equatable {
    case complete, partial, unknown
}

public enum DevResidency: String, Sendable, Equatable {
    case local, dataless, unknown
}

/// 单条扫描事实，不代表目录后代均已验证；独占也不代表不存在 APFS 快照。
public enum DevBlockSharing: String, Sendable, Equatable {
    case exclusive, mayShare, unknown
}

public struct DevObservedEntry: Sendable, Equatable {
    public let node: FileNode
    public let verifiedPath: String?
    public let residency: DevResidency
    public let blockSharing: DevBlockSharing

    public init(node: FileNode, verifiedPath: String? = nil, residency: DevResidency = .unknown,
                blockSharing: DevBlockSharing = .unknown) {
        self.node = node
        self.verifiedPath = verifiedPath
        self.residency = residency
        self.blockSharing = blockSharing
    }
}

/// 输入来自一次已声明范围的观察；覆盖结论只对该根和该卷有效。
public struct DevScanSnapshot: Sendable {
    public let rootPath: String
    public let rootIdentity: FileIdentity
    public let completedAt: Date
    public let coverage: DevScanCoverage
    public let entries: [DevObservedEntry]

    public init(rootPath: String, rootIdentity: FileIdentity, completedAt: Date,
                coverage: DevScanCoverage, entries: [DevObservedEntry]) {
        self.rootPath = rootPath
        self.rootIdentity = rootIdentity
        self.completedAt = completedAt
        self.coverage = coverage
        self.entries = entries
    }
}

public enum DevBuildActivity: String, Sendable, Equatable {
    case inactive, active, unknown
}

public enum DevGitRegistration: String, Sendable, Equatable {
    case standalone, linkedWorktree, noRepository, unregistered, unknown
}

/// clean 须来自已检查未跟踪变更的证据，不能由目录形状或缺少修改时间推断。
public enum DevWorktreeCleanliness: String, Sendable, Equatable {
    case clean, dirty, unknown
}

/// retained 须明确证实提交另有保留；无 upstream、脱离分支或探测失败不能默认为 retained。
public enum DevCommitRetention: String, Sendable, Equatable {
    case retained, unpushed, unknown
}

/// 调用方注入的同根同身份观察。本模块不寻找进程、不运行 Git，也不打开项目文件。
public struct DevRuntimeEvidence: Sendable, Equatable {
    public let projectPath: String
    public let projectIdentity: FileIdentity
    public let observedAt: Date
    public let buildActivity: DevBuildActivity
    public let gitRegistration: DevGitRegistration
    public let cleanliness: DevWorktreeCleanliness
    public let commitRetention: DevCommitRetention

    public init(
        projectPath: String, projectIdentity: FileIdentity, observedAt: Date,
        buildActivity: DevBuildActivity = .unknown, gitRegistration: DevGitRegistration = .unknown,
        cleanliness: DevWorktreeCleanliness = .unknown, commitRetention: DevCommitRetention = .unknown
    ) {
        self.projectPath = projectPath
        self.projectIdentity = projectIdentity
        self.observedAt = observedAt
        self.buildActivity = buildActivity
        self.gitRegistration = gitRegistration
        self.cleanliness = cleanliness
        self.commitRetention = commitRetention
    }
}

public enum DevProjectMarkerKind: String, Sendable, Equatable {
    case cargoManifest, nodeManifest, swiftManifest, pythonManifest, goModule, gitDirectory, gitPointer
}

public struct DevProjectMarker: Sendable, Equatable {
    public let kind: DevProjectMarkerKind
    public let path: String
    /// 指标仅证明是本次可信观察，不证明标志内容或 Worktree 注册。
    public let verifiedObservation: Bool
}

public struct DevDiscoveredProject: Sendable, Equatable {
    public let rootPath: String
    public let identity: FileIdentity
    public let markers: [DevProjectMarker]
}

public enum DevCandidateKind: String, Sendable, Equatable {
    /// 精确到一个已观察的指纹目录，从不代表整个 Cargo target。
    case rustFingerprint
    case gitWorktree
}

public enum DevCandidateDisposition: String, Sendable, Equatable {
    case reviewOnly, keep, needsEvidence, protected
}

public enum DevCandidateReason: String, Sendable, Hashable {
    case scopeIncomplete, staleSnapshot, permissionUnconfirmed, residencyUnconfirmed, pathUnconfirmed
    case markerUnconfirmed, protectedPath, protectedPermission, dataless
    case activityUnknown, staleRuntimeEvidence, activeBuild
    case gitRegistrationUnconfirmed, worktreeStateUnknown, dirtyWorktree, commitRetentionUnknown, unpushedCommits
    case fingerprintTimeUnknown, recentFingerprint
}

public struct DevObservedSize: Sendable, Equatable {
    /// 仅当前目录条目自己报告的分配字节，绝不当作递归聚合。
    public let entryAllocatedBytes: Int64?
    public let blockSharing: DevBlockSharing
    /// 指纹与工作区的发现输入无法证明整棵树及 APFS 快照的可释放字节。
    public var estimatedReclaimableBytes: Int64? { nil }
}

public struct DevCandidate: Sendable, Equatable {
    public let kind: DevCandidateKind
    public let projectPath: String
    public let path: String
    public let disposition: DevCandidateDisposition
    public let risk: RiskLevel
    public let reasons: [DevCandidateReason]
    /// 仅当两条观察时间都存在且合理时，输出其中较新者作为指纹年龄证据。
    public let fingerprintLastUseHint: Date?
    public let size: DevObservedSize
    public var defaultSelected: Bool { false }
}

public struct DevDiscoveryReport: Sendable, Equatable {
    public let projects: [DevDiscoveredProject]
    public let candidates: [DevCandidate]
    /// 跨卷、范围外或非法路径的观察被忽略，不混入当前范围。
    public let skippedEntries: Int
}

public struct DevDiscoveryPolicy: Sendable, Equatable {
    public let staleDays: Int
    public let evidenceMaxAge: TimeInterval
    public let maximumEntries: Int

    public static let standard = Self(days: 14, maximumAge: 300, entryLimit: 20_000)

    public init(staleDays: Int = 14, evidenceMaxAge: TimeInterval = 300, maximumEntries: Int = 20_000) throws {
        guard (1...3_650).contains(staleDays), evidenceMaxAge.isFinite,
              (1...86_400).contains(evidenceMaxAge), (1...50_000).contains(maximumEntries) else {
            throw SpaceGuardError.invalidRulePack(reason: "工程发现的时间或条目上限无效")
        }
        self.init(days: staleDays, maximumAge: evidenceMaxAge, entryLimit: maximumEntries)
    }

    private init(days: Int, maximumAge: TimeInterval, entryLimit: Int) {
        staleDays = days
        evidenceMaxAge = maximumAge
        maximumEntries = entryLimit
    }
}
