import Foundation
import SpaceGuardCore
import SpaceGuardScanner

/// 精确重复文件流水线输入候选条目（基于 `#3` `ScannedEntry` 提取关键安全、身份与共享状态字段）。
public struct DedupeCandidateEntry: Sendable, Hashable {
    /// 文件系统底层对象唯一标识 `(volumeID, fileID)`
    public let identity: FileIdentity

    /// 扫描观测到的原始路径
    public let path: String

    /// 经由 `realpath` 等确认的真实路径；若未确认则为 `nil`（Stage 1 将予以排除）
    public let resolvedPath: String?

    /// 文件系统条目类型（仅 `.regularFile` 允许进入去重流水线）
    public let entryType: FileEntryType

    /// 逻辑字节大小（对应 `st_size`）
    public let logicalBytes: Int64

    /// 实际物理块占用字节数（对应 `st_blocks * 512`）
    public let allocatedBytes: Int64

    /// 访问权限状态（仅 `.accessible` 允许读取内容）
    public let permissionState: PermissionState

    /// 云占位状态（仅 `.local` 允许读取内容，严禁触发云占位实体化）
    public let datalessState: DatalessState

    /// 内容最后修改时间（`mtime`，用于读取前后防漂移复核与保留策略排序）
    public let modifiedAt: Date?

    /// 可选硬链接计数（对应 `stat.st_nlink`；为 `nil` 时视为未知，不可直接断言可释放空间）
    public let linkCount: UInt64?

    /// APFS Clone / 共享块探测状态（默认 `.unknown`，未确认独占前不可断言可释放空间）
    public let cloneStatus: CloneShareStatus

    /// 创建精确重复候选条目。
    /// - Parameters:
    ///   - identity: 文件系统底层唯一身份标识。
    ///   - path: 扫描观测路径。
    ///   - resolvedPath: 已确认的真实路径；未确认时传 `nil`。
    ///   - entryType: 条目类型。
    ///   - logicalBytes: 逻辑字节长度。
    ///   - allocatedBytes: 物理块占用字节数。
    ///   - permissionState: 权限状态。
    ///   - datalessState: 云占位状态。
    ///   - modifiedAt: 内容最后修改时间。
    ///   - linkCount: 可选硬链接计数，默认 `nil`（未知）。
    ///   - cloneStatus: APFS Clone / 共享块状态，默认 `.unknown`。
    public init(
        identity: FileIdentity,
        path: String,
        resolvedPath: String?,
        entryType: FileEntryType,
        logicalBytes: Int64,
        allocatedBytes: Int64,
        permissionState: PermissionState,
        datalessState: DatalessState,
        modifiedAt: Date?,
        linkCount: UInt64? = nil,
        cloneStatus: CloneShareStatus = .unknown
    ) {
        self.identity = identity
        self.path = path
        self.resolvedPath = resolvedPath
        self.entryType = entryType
        self.logicalBytes = logicalBytes
        self.allocatedBytes = allocatedBytes
        self.permissionState = permissionState
        self.datalessState = datalessState
        self.modifiedAt = modifiedAt
        self.linkCount = linkCount
        self.cloneStatus = cloneStatus
    }

    /// 从 `#3` 扫描条目 `ScannedEntry` 构建候选条目。
    /// - Parameters:
    ///   - scannedEntry: 扫描器产出的条目事实。
    ///   - resolvedPath: 由调用方或真实路径解析器确认的真实路径，默认 `nil`（Fail-Closed）。
    public init(scannedEntry: ScannedEntry, resolvedPath: String? = nil) {
        self.init(
            identity: scannedEntry.node.identity,
            path: scannedEntry.node.path,
            resolvedPath: resolvedPath,
            entryType: scannedEntry.node.fileType,
            logicalBytes: scannedEntry.node.size.logicalBytes,
            allocatedBytes: scannedEntry.node.size.allocatedBytes,
            permissionState: scannedEntry.node.permissionState,
            datalessState: scannedEntry.datalessState,
            modifiedAt: scannedEntry.node.timestamps.modifiedAt,
            linkCount: scannedEntry.linkCount,
            cloneStatus: scannedEntry.cloneStatus
        )
    }
}

/// 候选条目在去重流水线中被安全跳过或剔除的原因分类。
public enum DedupeSkipReason: String, Sendable, Hashable, Codable, CaseIterable {
    /// 非普通文件（目录、符号链接、FIFO、Socket 或设备节点等）
    case nonRegularFile
    /// 零字节或负字节文件
    case nonPositiveSize
    /// 未确认本地驻留（云占位 `.dataless` 或 `.unknown`）
    case notLocalDataless
    /// 权限未确认或访问受限（`permissionState != .accessible`）
    case permissionNotAccessible
    /// 零身份或无效节点标识（`volumeID == 0 || fileID == 0`）
    case zeroIdentity
    /// 未确认真实路径（`resolvedPath == nil`）
    case missingResolvedPath
    /// 命中硬编码 Denylist 安全护栏
    case denylistBlocked
    /// 读取前后发生身份/大小/mtime 漂移或出现 Dataless/权限异常
    case identityDrift
    /// 底层内容读取失败或当前读取器已停用
    case readFailed
}

/// 单条被流水线跳过的候选记录，供诊断与可审计展示。
public struct DedupeSkippedEntry: Sendable, Hashable {
    /// 被跳过条目的原始路径
    public let path: String

    /// 跳过原因分类
    public let reason: DedupeSkipReason

    /// 可选的详细诊断说明
    public let detail: String?

    /// 创建跳过记录。
    public init(path: String, reason: DedupeSkipReason, detail: String? = nil) {
        self.path = path
        self.reason = reason
        self.detail = detail
    }
}

/// 同一物理文件实体（相同 `(volumeID, fileID)`）对应的硬链接路径簇。
public struct HardLinkCluster: Sendable, Hashable, Identifiable {
    /// 以底层 `(volumeID, fileID)` 作为物理实体唯一标识
    public var id: FileIdentity { identity }

    /// 底层物理实体身份标识
    public let identity: FileIdentity

    /// 指向该物理实体的全部去重排序后观测路径列表（长度 ≥ 1）
    public let paths: [String]

    /// 对应的已确认真实路径列表
    public let resolvedPaths: [String]

    /// 逻辑字节长度
    public let logicalBytes: Int64

    /// 已观察到的物理块占用字节数（同一硬链接簇仅计入 1 次物理占用）
    public let allocatedBytes: Int64

    /// 内容最后修改时间
    public let modifiedAt: Date?

    /// 观测到的硬链接总计数（`nil` 表示未知）
    public let linkCount: UInt64?

    /// APFS Clone / 共享块探测状态
    public let cloneStatus: CloneShareStatus

    /// 是否已明确确认独占且无链外硬链接（`cloneStatus == .exclusive` 且已观察路径数覆盖全部 `linkCount`）
    public var isReclaimableKnown: Bool {
        guard cloneStatus == .exclusive, let linkCount, linkCount >= 1 else {
            return false
        }
        return UInt64(paths.count) >= linkCount
    }

    /// 主展示路径（取字典序首个路径，确保展示顺序稳定）
    public var primaryPath: String {
        paths.first ?? ""
    }

    /// 创建硬链接路径簇。
    public init(
        identity: FileIdentity,
        paths: [String],
        resolvedPaths: [String],
        logicalBytes: Int64,
        allocatedBytes: Int64,
        modifiedAt: Date?,
        linkCount: UInt64? = nil,
        cloneStatus: CloneShareStatus = .unknown
    ) {
        self.identity = identity
        self.paths = paths
        self.resolvedPaths = resolvedPaths
        self.logicalBytes = logicalBytes
        self.allocatedBytes = allocatedBytes
        self.modifiedAt = modifiedAt
        self.linkCount = linkCount
        self.cloneStatus = cloneStatus
    }
}

/// 经四级流水线完整 `SHA-256` 校验确认的精确重复文件组。
public struct DuplicateGroup: Sendable, Hashable, Identifiable {
    /// 使用完整 `SHA-256` 十六进制摘要作为稳定组标识
    public var id: String { sha256Hex }

    /// 完整文件内容 `SHA-256` 小写十六进制摘要
    public let sha256Hex: String

    /// 组内每个文件的逻辑字节大小
    public let logicalBytes: Int64

    /// 组内包含的独立物理实体列表（保证包含 ≥ 2 个不同 `(volumeID, fileID)`）
    public let clusters: [HardLinkCluster]

    /// 已观察到的重复副本物理分配字节总量（扣除每组至少 1 份主副本，不代表确定可释放量）
    public let observedDuplicateAllocatedBytes: Int64

    /// 保守预计可释放字节数；仅当组内全部物理实体均确认独占（`.exclusive`）且无链外硬链接时给出，否则为 `nil`（未知）
    public let estimatedReclaimableBytes: Int64?

    /// 创建精确重复文件组。
    public init(
        sha256Hex: String,
        logicalBytes: Int64,
        clusters: [HardLinkCluster],
        observedDuplicateAllocatedBytes: Int64,
        estimatedReclaimableBytes: Int64?
    ) {
        self.sha256Hex = sha256Hex
        self.logicalBytes = logicalBytes
        self.clusters = clusters
        self.observedDuplicateAllocatedBytes = observedDuplicateAllocatedBytes
        self.estimatedReclaimableBytes = estimatedReclaimableBytes
    }
}

/// 四级精确重复文件流水线的完整输出报告（只读分析结果）。
public struct DedupePipelineReport: Sendable, Hashable {
    /// 最终确认的精确重复文件组（按保守可释放/已观察分配字节降序、SHA-256 升序稳定排序）
    public let groups: [DuplicateGroup]

    /// 各阶段被安全过滤或因漂移剔除的条目记录
    public let skippedEntries: [DedupeSkippedEntry]

    /// 通过 Stage 1 安全过滤的候选条目总数
    public let stage1CandidateCount: Int

    /// Stage 2 中文件大小 ≥ 2 项的原始 Size 桶数
    public let stage2BucketCount: Int

    /// Stage 2 硬链接消重后仍含 ≥ 2 个独立物理实体的桶数
    public let stage2ClusterCount: Int

    /// Stage 3 预哈希后仍含 ≥ 2 个独立物理实体的桶数
    public let stage3PreHashBucketCount: Int

    /// Stage 4 完整 SHA-256 确认的最终重复组数
    public let stage4ConfirmedGroupCount: Int

    /// 因同 Size 桶内全部路径指向同一个 `(volumeID, fileID)` 硬链接而被消重排除的桶数
    public let hardLinkOnlyCollapsedCount: Int

    /// 所有确认重复组的已观察冗余分配字节总和（不代表确定可释放）
    public let totalObservedDuplicateAllocatedBytes: Int64

    /// 所有确认重复组的保守可释放字节总估算；若存在任一共享未知或链外硬链接未明的组，则保守为 `nil`（未知）
    public let totalEstimatedReclaimableBytes: Int64?

    /// 创建流水线报告。
    public init(
        groups: [DuplicateGroup],
        skippedEntries: [DedupeSkippedEntry],
        stage1CandidateCount: Int,
        stage2BucketCount: Int,
        stage2ClusterCount: Int,
        stage3PreHashBucketCount: Int,
        stage4ConfirmedGroupCount: Int,
        hardLinkOnlyCollapsedCount: Int,
        totalObservedDuplicateAllocatedBytes: Int64,
        totalEstimatedReclaimableBytes: Int64?
    ) {
        self.groups = groups
        self.skippedEntries = skippedEntries
        self.stage1CandidateCount = stage1CandidateCount
        self.stage2BucketCount = stage2BucketCount
        self.stage2ClusterCount = stage2ClusterCount
        self.stage3PreHashBucketCount = stage3PreHashBucketCount
        self.stage4ConfirmedGroupCount = stage4ConfirmedGroupCount
        self.hardLinkOnlyCollapsedCount = hardLinkOnlyCollapsedCount
        self.totalObservedDuplicateAllocatedBytes = totalObservedDuplicateAllocatedBytes
        self.totalEstimatedReclaimableBytes = totalEstimatedReclaimableBytes
    }
}
