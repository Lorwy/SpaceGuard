import Foundation
import SpaceGuardCore
import SpaceGuardStorage

/// 独立应用安装副本复合唯一键，严格按 `(volumeID, fileID, bundleID)` 区分副本。
///
/// 同 Bundle ID 的第二副本因 `volumeID` 或 `fileID` 不同而始终保持独立，绝不合并。
public struct AppInstallationKey: Sendable, Hashable, Codable {
    /// 所属卷设备号（`stat.st_dev`），禁止为 `0`
    public let volumeID: UInt64

    /// 卷内文件节点号（`stat.st_ino`），禁止为 `0`
    public let fileID: UInt64

    /// 应用包标识符（`CFBundleIdentifier`）
    public let bundleID: String

    /// 当前安装副本标识是否合法（拒绝 `volumeID == 0`、`fileID == 0` 或空 `bundleID`）。
    public var isValid: Bool {
        volumeID != 0 && fileID != 0 && !bundleID.isEmpty
    }

    /// 创建安装副本唯一键。
    /// - Parameters:
    ///   - volumeID: 所属卷设备号。
    ///   - fileID: 卷内文件节点号。
    ///   - bundleID: 应用包标识符。
    public init(volumeID: UInt64, fileID: UInt64, bundleID: String) {
        self.volumeID = volumeID
        self.fileID = fileID
        self.bundleID = bundleID
    }

    /// 使用 `FileIdentity` 与 `bundleID` 创建安装副本唯一键。
    /// - Parameters:
    ///   - installation: 底层文件系统身份。
    ///   - bundleID: 应用包标识符。
    public init(installation: FileIdentity, bundleID: String) {
        self.volumeID = installation.volumeID
        self.fileID = installation.fileID
        self.bundleID = bundleID
    }
}

/// 信号 1：从 `.app/Contents/Info.plist` 提取的只读元数据。
public struct AppBundleInfoSignal: Sendable, Hashable, Codable {
    /// `CFBundleIdentifier`
    public let bundleID: String
    /// `CFBundleDisplayName`
    public let displayName: String?
    /// `CFBundleName`
    public let bundleName: String?
    /// `CFBundleShortVersionString`
    public let shortVersion: String?
    /// `CFBundleVersion`
    public let bundleVersion: String?
    /// `CFBundleExecutable`
    public let executableName: String?
    /// `SMPrivilegedExecutables`（特权助手标识到代码签名约束的映射）
    public let privilegedExecutables: [String: String]

    /// 归一化展示名称（优先 `CFBundleDisplayName`，回退 `CFBundleName`，最终回退 `bundleID`）。
    public var resolvedName: String {
        if let displayName, !displayName.isEmpty {
            return displayName
        }
        if let bundleName, !bundleName.isEmpty {
            return bundleName
        }
        return bundleID
    }

    /// 归一化版本号（优先 `CFBundleShortVersionString`，回退 `CFBundleVersion`）。
    public var resolvedVersion: String? {
        if let shortVersion, !shortVersion.isEmpty {
            return shortVersion
        }
        if let bundleVersion, !bundleVersion.isEmpty {
            return bundleVersion
        }
        return nil
    }

    /// 创建 `Info.plist` 信号。
    public init(
        bundleID: String,
        displayName: String? = nil,
        bundleName: String? = nil,
        shortVersion: String? = nil,
        bundleVersion: String? = nil,
        executableName: String? = nil,
        privilegedExecutables: [String: String] = [:]
    ) {
        self.bundleID = bundleID
        self.displayName = displayName
        self.bundleName = bundleName
        self.shortVersion = shortVersion
        self.bundleVersion = bundleVersion
        self.executableName = executableName
        self.privilegedExecutables = privilegedExecutables
    }
}

/// 信号 2：从 Security 静态代码签名只读查询提取的签名与权限信息。
public struct AppCodeSignatureSignal: Sendable, Equatable {
    /// 开发者团队标识符（`Team ID`）
    public let teamID: String?
    /// 代码签名验证状态
    public let signatureState: AppSignatureState
    /// Entitlements 中声明的 `com.apple.security.application-groups`
    public let applicationGroups: [String]
    /// 代码签名标识符（`kSecCodeInfoIdentifier`）
    public let signingIdentifier: String?

    /// 仅当签名状态为 `.signed` 时才暴露可信 Team ID；未验证或无效签名的观察字段留空，绝不进入可信归属索引。
    public var trustedTeamID: String? {
        signatureState == .signed ? teamID : nil
    }

    /// 仅当签名状态为 `.signed` 时才暴露可信 App Groups；未验证或无效签名绝不参与 Group 归属或共享索引。
    public var trustedApplicationGroups: [String] {
        signatureState == .signed ? applicationGroups : []
    }

    /// 创建代码签名信号。
    public init(
        teamID: String? = nil,
        signatureState: AppSignatureState,
        applicationGroups: [String] = [],
        signingIdentifier: String? = nil
    ) {
        self.teamID = teamID
        self.signatureState = signatureState
        self.applicationGroups = applicationGroups
        self.signingIdentifier = signingIdentifier
    }
}

/// 信号 3：从沙盒容器 `.com.apple.containermanagerd.metadata.plist` 提取的容器归属信号。
public struct SandboxContainerSignal: Sendable, Hashable, Codable {
    /// 容器元数据中的 `MCMMetadataIdentifier`
    public let metadataIdentifier: String
    /// 规范化后的容器目录路径
    public let containerPath: String
    /// 是否为共享 Group Container
    public let isGroupContainer: Bool

    /// 创建沙盒容器信号。
    public init(metadataIdentifier: String, containerPath: String, isGroupContainer: Bool) {
        self.metadataIdentifier = metadataIdentifier
        self.containerPath = containerPath
        self.isGroupContainer = isGroupContainer
    }
}

/// 信号 4：从安装包收据 plist 提取的包归属与路径信号。
public struct PackageReceiptSignal: Sendable, Hashable, Codable {
    /// 安装包标识符（`PackageIdentifier` / `Identifier`）
    public let packageID: String
    /// 安装前缀路径（`InstallPrefixPath`）
    public let installPrefixPath: String
    /// 从收据中解析出的绝对归属路径列表
    public let ownedPaths: [String]
    /// 收据文件自身路径
    public let receiptPath: String?

    /// 创建安装包收据信号。
    public init(
        packageID: String,
        installPrefixPath: String,
        ownedPaths: [String],
        receiptPath: String? = nil
    ) {
        self.packageID = packageID
        self.installPrefixPath = installPrefixPath
        self.ownedPaths = ownedPaths
        self.receiptPath = receiptPath
    }
}

/// 多信号融合后的单个独立应用安装副本记录。
public struct InstalledAppRecord: Sendable, Equatable {
    /// 与存储层对齐的应用身份契约
    public let identity: AppIdentity
    /// 复合安装唯一键 `(volumeID, fileID, bundleID)`
    public let installationKey: AppInstallationKey
    /// 规范化后的 `.app` 捆绑包路径
    public let bundlePath: String
    /// `Info.plist` 信号
    public let bundleInfo: AppBundleInfoSignal
    /// 代码签名信号
    public let codeSignature: AppCodeSignatureSignal
    /// 已关联的沙盒容器信号列表
    public let containers: [SandboxContainerSignal]
    /// 已关联的安装包收据信号列表
    public let packageReceipts: [PackageReceiptSignal]
    /// 观测时间戳
    public let observedAt: Date

    /// 从多信号构建独立应用安装副本记录，拒绝零身份（`volumeID == 0 || fileID == 0`）或空 `bundleID`。
    /// - Throws: 当身份无效或路径非绝对路径时抛出 `SpaceGuardError.invalidPath`。
    public init(
        installation: FileIdentity,
        bundlePath: String,
        bundleInfo: AppBundleInfoSignal,
        codeSignature: AppCodeSignatureSignal,
        containers: [SandboxContainerSignal] = [],
        packageReceipts: [PackageReceiptSignal] = [],
        observedAt: Date = Date()
    ) throws {
        guard installation.volumeID != 0, installation.fileID != 0 else {
            throw SpaceGuardError.invalidPath(
                path: bundlePath,
                reason: "拒绝零身份应用副本：volumeID=\(installation.volumeID), fileID=\(installation.fileID)"
            )
        }
        guard !bundleInfo.bundleID.isEmpty else {
            throw SpaceGuardError.invalidPath(
                path: bundlePath,
                reason: "应用 CFBundleIdentifier 不能为空"
            )
        }
        guard let normalizedBundlePath = Self.normalizeLexicalAbsolutePath(bundlePath) else {
            throw SpaceGuardError.invalidPath(
                path: bundlePath,
                reason: "应用路径必须为合法绝对路径且不能包含空字节"
            )
        }

        self.installationKey = AppInstallationKey(installation: installation, bundleID: bundleInfo.bundleID)
        self.identity = AppIdentity(
            installation: installation,
            bundleID: bundleInfo.bundleID,
            teamID: codeSignature.trustedTeamID,
            name: bundleInfo.resolvedName,
            version: bundleInfo.resolvedVersion,
            signatureState: codeSignature.signatureState
        )
        self.bundlePath = normalizedBundlePath
        self.bundleInfo = bundleInfo
        self.codeSignature = codeSignature
        self.containers = containers
        self.packageReceipts = packageReceipts
        self.observedAt = observedAt
    }

    /// 词法规范化绝对路径（复用 `HardcodedDenylist` 的 Fail-Closed 词法规范化规则）。
    static func normalizeLexicalAbsolutePath(_ rawPath: String) -> String? {
        guard rawPath.hasPrefix("/") else {
            return nil
        }
        return HardcodedDenylist(homeDirectory: "/var/empty").normalizePath(rawPath)
    }
}

/// 应用发现覆盖度状态，用于判断是否可能存在未观测到的第二副本。
public enum AppDiscoveryCoverage: String, Sendable, Hashable, Codable {
    /// 未知状态（默认）：尚未取得完整覆盖证明，禁止判定独占归属
    case unknown
    /// 覆盖完整，已扫描所有预期本地卷与应用目录且无读取失败
    case complete
    /// 存在权限缺口（如缺少完全磁盘访问权限导致部分目录不可读）
    case partialPermissions
    /// 存在未扫描卷或外部卷不可达，无法排除同 Bundle ID 第二副本
    case partialVolumes
    /// 其他原因导致发现不完整（含部分信号读取失败或存在未验证根）
    case incomplete
}

/// 信号读取失败分类，用于保留部分读取失败证据而非默默忽略。
public enum SignalReadFailureKind: String, Sendable, Hashable, Codable {
    case bundleInfo
    case codeSignature
    case sandboxContainer
    case packageReceipt
    case directoryListing
}

/// 单条只读信号读取失败记录（保留失败路径与原因，触发覆盖缺口降级）。
public struct SignalReadFailure: Sendable, Hashable, Codable {
    /// 发生失败的路径
    public let path: String
    /// 失败信号类别
    public let kind: SignalReadFailureKind
    /// 失败原因说明
    public let reason: String

    /// 创建只读信号读取失败记录。
    public init(path: String, kind: SignalReadFailureKind, reason: String) {
        self.path = path
        self.kind = kind
        self.reason = reason
    }
}

/// 归属证据强度分级。
public enum OwnershipEvidenceStrength: String, Sendable, Hashable, Codable {
    /// 强证据：收据安装（`.installedBy`）、容器/签名明确归属（`.ownedBy`）、共享组/组件声明（`.sharedBy`）
    case strong
    /// 弱证据：路径引用（`.references`）或目录名模糊共现（`.observedWith`）
    case weak

    /// 根据存储层 `OwnershipEvidence` 映射证据强度。
    public static func from(_ evidence: OwnershipEvidence) -> OwnershipEvidenceStrength {
        switch evidence {
        case .installedBy, .ownedBy, .sharedBy:
            return .strong
        case .references, .observedWith:
            return .weak
        }
    }
}

/// 归属图中的单条有向边（应用安装副本 → 目标服务目录/文件）。
public struct OwnershipGraphEdge: Sendable, Equatable {
    /// 目标路径（规范化绝对路径）
    public let targetPath: String
    /// 关联的应用安装副本复合键
    public let appInstallationKey: AppInstallationKey
    /// 证据类型（与 `SpaceGuardStorage.OwnershipEvidence` 对齐）
    public let evidence: OwnershipEvidence
    /// 证据强度（强证据 / 弱证据）
    public let strength: OwnershipEvidenceStrength
    /// 置信度（`0.0 ... 1.0`）
    public let confidence: Double
    /// 人类可读的证据来源说明
    public let reason: String
    /// 首次观测时间
    public let firstSeenAt: Date
    /// 最近验证时间
    public let lastVerifiedAt: Date

    /// 创建有向归属边。
    public init(
        targetPath: String,
        appInstallationKey: AppInstallationKey,
        evidence: OwnershipEvidence,
        confidence: Double,
        reason: String,
        firstSeenAt: Date,
        lastVerifiedAt: Date
    ) {
        self.targetPath = targetPath
        self.appInstallationKey = appInstallationKey
        self.evidence = evidence
        self.strength = OwnershipEvidenceStrength.from(evidence)
        self.confidence = min(1.0, max(0.0, confidence))
        self.reason = reason
        self.firstSeenAt = firstSeenAt
        self.lastVerifiedAt = lastVerifiedAt
    }
}

/// 反向共享冲突状态。
public enum OwnershipConflictState: String, Sendable, Hashable, Codable {
    /// 无已知共享冲突
    case none
    /// 同 Bundle ID 存在 ≥2 个独立安装副本（不同 `volumeID` / `fileID`）
    case duplicateBundleCopy
    /// App Group 被 ≥2 个独立应用引用
    case sharedAppGroup
    /// 共享组件、收据路径、容器或同 Team 共享组件被 ≥2 个独立应用引用
    case sharedComponent
    /// 命中硬编码 Denylist 保护规则
    case denylistProtected
}

/// 归属分类结论。
public enum OwnershipClassification: String, Sendable, Hashable, Codable {
    /// 强对象绑定证据归属单一已签名应用副本，且覆盖完整无冲突
    case exclusive
    /// 被多个独立安装副本共享（含同 Bundle ID 第二副本或共享 App Group）
    case shared
    /// 仅命中弱归属信号/关联线索，或关联应用签名状态不可信（`.unsigned` / `.invalid` / `.unknown`）
    case weakOrUncertain
    /// 存在发现覆盖缺口、读取失败或未验证根，无法排除第二副本，归属不确定
    case uncertainDueToCoverageGap
    /// 命中 `HardcodedDenylist` 或路径非法
    case protected
}

/// 候选服务目录或残留项类型。
public enum CandidateTargetKind: String, Sendable, Hashable, Codable {
    case applicationSupport
    case caches
    case preferences
    case sandboxContainer
    case groupContainer
    case launchAgent
    case privilegedHelper
    case receiptOwnedFile
    case other
}

/// 提交给归属图进行只读冲突与风险评估的候选目标描述。
public struct CandidateTargetInput: Sendable, Hashable {
    /// 候选目标路径
    public let path: String
    /// 目标是否为目录（不确定时保守传 `true`）
    public let isDirectory: Bool
    /// 候选目标分类
    public let kind: CandidateTargetKind
    /// 显式关联的 Bundle ID（如来自规则或容器元数据）
    public let associatedBundleID: String?
    /// 显式关联的 App Group ID（如 Group Container 标识）
    public let associatedAppGroupID: String?
    /// 显式关联的 Team ID
    public let associatedTeamID: String?
    /// 弱信号提示（例如仅通过目录名模糊匹配到的应用名或 Bundle ID 片段）
    public let weakNameMatchHint: String?
    /// 基础建议风险等级（仅在独占强证据下作为起点，遵循风险只升不降原则）
    public let baseRisk: RiskLevel

    /// 创建候选目标评估输入。
    public init(
        path: String,
        isDirectory: Bool = true,
        kind: CandidateTargetKind = .other,
        associatedBundleID: String? = nil,
        associatedAppGroupID: String? = nil,
        associatedTeamID: String? = nil,
        weakNameMatchHint: String? = nil,
        baseRisk: RiskLevel = .r2
    ) {
        self.path = path
        self.isDirectory = isDirectory
        self.kind = kind
        self.associatedBundleID = associatedBundleID
        self.associatedAppGroupID = associatedAppGroupID
        self.associatedTeamID = associatedTeamID
        self.weakNameMatchHint = weakNameMatchHint
        self.baseRisk = baseRisk
    }
}

/// 单个候选目标经过反向共享冲突图评估后的只读结论（绝不触发删除或进程操作）。
public struct TargetOwnershipAssessment: Sendable, Equatable {
    /// 规范化后的目标路径（若原始路径非法则保留原始输入）
    public let targetPath: String
    /// 目标是否为目录
    public let isDirectory: Bool
    /// 冲突状态
    public let conflictState: OwnershipConflictState
    /// 归属分类
    public let ownershipClassification: OwnershipClassification
    /// 是否被强制阻断勾选（共享冲突或 Denylist 命中时为 `true`）
    public let isBlockedFromSelection: Bool
    /// 是否允许默认选中（保守规则：共享冲突、弱信号、不可信签名或证据缺口一律为 `false`）
    public let defaultSelected: Bool
    /// 生效风险等级（冲突或 Denylist 命中强制提升至 `.r4`）
    public let effectiveRisk: RiskLevel
    /// 是否存在应用发现覆盖不完整导致的证据缺口
    public let hasEvidenceGap: Bool
    /// 若命中 `HardcodedDenylist`，记录具体命中规则
    public let denylistMatch: DenylistMatch?
    /// 关联到该目标的所有有向归属边
    public let edges: [OwnershipGraphEdge]
    /// 所有引用该目标的独立应用安装副本键（去重排序）
    public let referencingApps: [AppInstallationKey]
    /// 阻断、降级或归属判定的可读原因列表
    public let reasons: [String]
}
