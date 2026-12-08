import Foundation
import SpaceGuardCore
import SpaceGuardStorage

/// 扫描器当前运行状态。
public enum ScannerRunState: String, Sendable, Hashable, Codable, CaseIterable {
    /// 空闲待命
    case idle
    /// 正在扫描
    case running
    /// 已暂停，等待恢复或取消
    case paused
    /// 正在中止取消
    case cancelling
}

/// APFS Clone / 写时复制共享块探测状态。
public enum CloneShareStatus: String, Sendable, Hashable, Codable, CaseIterable {
    /// 已通过 `getattrlist(..., FSOPT_ATTR_CMN_EXTENDED)` 明确确认未共享物理块（独占）
    case exclusive
    /// 检测到 `EF_MAY_SHARE_BLOCKS` 或 `EF_SHARES_ALL_BLOCKS`，可能存在 APFS Clone 共享块
    case sharedClone
    /// 无法查询或未确认共享状态（例如 `getattrlist` 失败或测试替身未提供），保守视为共享未知
    case unknown
}

/// 扫描边界或权限缺口分类。
public enum ScanBoundaryKind: String, Sendable, Hashable, Codable, CaseIterable {
    /// 权限被拒绝（`EACCES` / `EPERM`）
    case permissionDenied
    /// 受 macOS 系统完整性保护（SIP）限制
    case sipProtected
    /// 跨卷挂载点边界（默认不跨卷递归）
    case volumeBoundary
    /// 卷不可用、已卸载或不可读
    case volumeUnavailable
    /// 符号链接未跟随（防止越界或循环递归）
    case symbolicLinkSkipped
    /// 云占位目录跳过未展开（遵循 Apple TN3150）
    case datalessSkipped
    /// 云占位状态未知
    case datalessUnknown
    /// 其他底层 I/O 错误
    case ioError
}

/// 导致扫描覆盖范围不完整的具体原因。
public enum ScanCoverageIncompleteReason: String, Sendable, Hashable, Codable, CaseIterable {
    /// 达到 `maxDepth` 深度限制，部分子目录被截断未扫描
    case depthTruncated
    /// 局部子树重扫（仅覆盖指定子树，不可作为全盘基线）
    case subtreeOnly
    /// 扫描被主动取消或外层任务取消
    case cancelled
    /// 存在无权限或不可达路径
    case hasInaccessiblePaths
    /// 跳过未展开的云占位目录
    case hasSkippedDataless
    /// 存在云占位状态未知的条目
    case hasDatalessUnknown
    /// 遇到默认未跨越的卷挂载点边界
    case hasVolumeBoundary
    /// 扫描因根目录不可达或严重错误失败
    case failed
}

/// 扫描过程中观测到的单条权限缺口或边界记录。
public struct ScanGapRecord: Sendable, Hashable, Codable {
    /// 触发缺口或边界的文件系统路径
    public let path: String

    /// 缺口/边界类型
    public let kind: ScanBoundaryKind

    /// 对应的结构化权限状态
    public let permissionState: PermissionState

    /// 底层系统调用错误码（若适用）
    public let errnoCode: Int32?

    /// 诊断说明
    public let message: String

    /// 创建扫描缺口记录。
    public init(
        path: String,
        kind: ScanBoundaryKind,
        permissionState: PermissionState,
        errnoCode: Int32? = nil,
        message: String
    ) {
        self.path = path
        self.kind = kind
        self.permissionState = permissionState
        self.errnoCode = errnoCode
        self.message = message
    }
}

/// 本次扫描的实际覆盖范围声明（严禁把取消、深度截断、权限缺口或局部重扫伪装为全盘完整覆盖）。
public enum ScanCoverageScope: String, Sendable, Hashable, Codable, CaseIterable {
    /// 完整覆盖目标根路径，无取消、无深度截断且无阻断性缺口
    case complete
    /// 目标根路径遍历完成，但因 `maxDepth` 发生深度截断
    case depthTruncated
    /// 目标根路径已遍历完成，但存在权限缺口、云占位跳过、外接卷边界或未知云状态
    case partialWithGaps
    /// 扫描被主动取消，仅覆盖已遍历部分
    case partialCancelled
    /// 扫描处于暂停状态
    case partialPaused
    /// 局部子树重扫（仅覆盖指定子目录，不代表父级或全盘）
    case subtreeOnly
    /// 局部子树重扫完成，但子树内仍存在缺口或深度截断
    case subtreeWithGaps
    /// 扫描因根目录不可达或严重错误失败
    case failed

    /// 是否为可比对的完整扫描覆盖范围
    public var isComplete: Bool {
        self == .complete
    }
}

/// 扫描配置参数。
public struct ScanConfiguration: Sendable, Hashable {
    /// 是否跨越挂载点递归扫描其他卷（默认 `false`，严禁默认跨卷）
    public let followMountPoints: Bool

    /// 持久化到 `StorageActor` 时的分批写入大小
    public let persistBatchSize: Int

    /// 产出 `DirectorySnapshot` 所需的最小目录分配字节数（默认 `0` 记录所有目录）
    public let snapshotMinAllocatedBytes: Int64

    /// 最大遍历深度（`nil` 表示不限制，用于局部或浅层重扫）
    public let maxDepth: Int?

    /// 每批处理多少个目录后让出执行权以响应暂停/取消（默认 `16`）
    public let yieldIntervalDirectories: Int

    /// 创建扫描配置。
    public init(
        followMountPoints: Bool = false,
        persistBatchSize: Int = 500,
        snapshotMinAllocatedBytes: Int64 = 0,
        maxDepth: Int? = nil,
        yieldIntervalDirectories: Int = 16
    ) {
        self.followMountPoints = followMountPoints
        self.persistBatchSize = max(1, persistBatchSize)
        self.snapshotMinAllocatedBytes = max(0, snapshotMinAllocatedBytes)
        self.maxDepth = maxDepth
        self.yieldIntervalDirectories = max(1, yieldIntervalDirectories)
    }
}

/// 单个被扫描条目的完整事实记录。
public struct ScannedEntry: Sendable, Hashable {
    /// 标准化后的文件节点事实（可直接持久化至 `StorageActor`）
    public let node: FileNode

    /// 硬链接计数（对应 `stat.st_nlink`）
    public let linkCount: UInt64

    /// 若为 `true`，表示该条目与同一次扫描中已计入的 `(volumeID, fileID)` 共享同一物理存储，汇总物理占用时不重复累加
    public let isDuplicateHardLink: Bool

    /// 云占位状态
    public let datalessState: DatalessState

    /// APFS Clone / 共享块探测状态
    public let cloneStatus: CloneShareStatus

    /// 是否可能存在共享块或 Clone（`cloneStatus != .exclusive`）
    public var isCloneOrSharedHint: Bool {
        cloneStatus != .exclusive
    }

    /// 创建扫描条目事实。
    public init(
        node: FileNode,
        linkCount: UInt64,
        isDuplicateHardLink: Bool,
        datalessState: DatalessState,
        cloneStatus: CloneShareStatus
    ) {
        self.node = node
        self.linkCount = linkCount
        self.isDuplicateHardLink = isDuplicateHardLink
        self.datalessState = datalessState
        self.cloneStatus = cloneStatus
    }
}

/// 扫描实时进度快照。
public struct ScanProgress: Sendable, Hashable {
    /// 已扫描条目总数
    public let scannedCount: Int64

    /// 权限或访问缺口数
    public let inaccessibleCount: Int64

    /// 确认属于云占位的条目数
    public let datalessCount: Int64

    /// 跳过未展开的云占位目录数
    public let datalessSkippedCount: Int64

    /// 云占位状态未知的条目数
    public let datalessUnknownCount: Int64

    /// 遇到但未跨越的外接卷/挂载点边界数
    public let volumeBoundaryCount: Int64

    /// 跳过未跟随的符号链接数
    public let symlinkSkippedCount: Int64

    /// 按 `(volumeID, fileID)` 去重后的累计物理块占用字节数
    public let uniquePhysicalBytes: Int64

    /// 累计逻辑字节数
    public let logicalBytes: Int64

    /// 当前正在处理的路径
    public let currentPath: String

    /// 创建扫描进度快照。
    public init(
        scannedCount: Int64,
        inaccessibleCount: Int64,
        datalessCount: Int64,
        datalessSkippedCount: Int64,
        datalessUnknownCount: Int64,
        volumeBoundaryCount: Int64,
        symlinkSkippedCount: Int64,
        uniquePhysicalBytes: Int64,
        logicalBytes: Int64,
        currentPath: String
    ) {
        self.scannedCount = scannedCount
        self.inaccessibleCount = inaccessibleCount
        self.datalessCount = datalessCount
        self.datalessSkippedCount = datalessSkippedCount
        self.datalessUnknownCount = datalessUnknownCount
        self.volumeBoundaryCount = volumeBoundaryCount
        self.symlinkSkippedCount = symlinkSkippedCount
        self.uniquePhysicalBytes = uniquePhysicalBytes
        self.logicalBytes = logicalBytes
        self.currentPath = currentPath
    }
}

/// 一次扫描或局部重扫的完整输出报告。
public struct ScanResult: Sendable, Hashable {
    /// 若已持久化到 `StorageActor`，则为对应的数据库扫描行号
    public let scanID: Int64?

    /// 扫描起始根路径
    public let rootPath: String

    /// 起始根所在卷设备号（`st_dev`）
    public let rootVolumeID: UInt64?

    /// 扫描终态（`completed` / `cancelled` / `failed`）
    public let status: ScanStatus

    /// 本次扫描的实际覆盖范围
    public let coverageScope: ScanCoverageScope

    /// 导致扫描不完整的具体原因集合（完整扫描为空）
    public let coverageReasons: Set<ScanCoverageIncompleteReason>

    /// 是否允许发布为可比对的目录增长基线快照（仅完整扫描为 `true`）
    public var isBaselineSnapshotEligible: Bool {
        coverageScope.isComplete && coverageReasons.isEmpty
    }

    /// 扫描开始时间
    public let startedAt: Date

    /// 扫描结束时间
    public let finishedAt: Date

    /// 全部观测到的条目事实（含重复硬链接观测路径、云占位及缺口目录自身节点）
    public let entries: [ScannedEntry]

    /// 生成的目录聚合快照（仅可比完整扫描会生成并持久化，部分/取消/子树扫描为空）
    public let snapshots: [DirectorySnapshot]

    /// 扫描过程中记录的所有权限缺口与边界
    public let gaps: [ScanGapRecord]

    /// 逻辑字节总和（不计权限缺口伪值）
    public let totalLogicalBytes: Int64

    /// 按 `(volumeID, fileID)` 去重后的实际物理块总占用（同一硬链接组仅计入 1 次）
    public let deduplicatedAllocatedBytes: Int64

    /// 保守汇总的可估算释放字节数；若存在 Clone、共享未知、硬链接(`st_nlink > 1`)、云占位或未知状态项，则为 `nil`（未知）
    public let estimatedReclaimableBytes: Int64?

    /// 已知可安全估算部分的物理字节总和（不含未知项、共享块与硬链接）
    public let knownReclaimableBytes: Int64

    /// 是否存在无法精确估算释放量的条目（如 APFS Clone、共享未知、多硬链接、云占位或状态未知）
    public let hasUnknownReclaimableItems: Bool

    /// 权限或访问缺口总数（`inaccessibleCount`）
    public let inaccessibleCount: Int64

    /// 确认云占位（`SF_DATALESS`）文件数
    public let datalessFileCount: Int64

    /// 跳过未展开的云占位目录数
    public let datalessSkippedCount: Int64

    /// 云占位状态未知条目数
    public let datalessUnknownCount: Int64

    /// 遇到但默认未跨越的卷边界数
    public let volumeBoundaryCount: Int64

    /// 跳过未跟随的符号链接数
    public let symlinkSkippedCount: Int64

    /// 真实 `0` 字节普通文件数（与权限缺口严格区分）
    public let zeroByteFileCount: Int64

    /// 被去重掉的重复硬链接观测条目数
    public let hardLinkDuplicateCount: Int64

    /// 创建扫描结果。
    public init(
        scanID: Int64?,
        rootPath: String,
        rootVolumeID: UInt64?,
        status: ScanStatus,
        coverageScope: ScanCoverageScope,
        coverageReasons: Set<ScanCoverageIncompleteReason>,
        startedAt: Date,
        finishedAt: Date,
        entries: [ScannedEntry],
        snapshots: [DirectorySnapshot],
        gaps: [ScanGapRecord],
        totalLogicalBytes: Int64,
        deduplicatedAllocatedBytes: Int64,
        estimatedReclaimableBytes: Int64?,
        knownReclaimableBytes: Int64,
        hasUnknownReclaimableItems: Bool,
        inaccessibleCount: Int64,
        datalessFileCount: Int64,
        datalessSkippedCount: Int64,
        datalessUnknownCount: Int64,
        volumeBoundaryCount: Int64,
        symlinkSkippedCount: Int64,
        zeroByteFileCount: Int64,
        hardLinkDuplicateCount: Int64
    ) {
        self.scanID = scanID
        self.rootPath = rootPath
        self.rootVolumeID = rootVolumeID
        self.status = status
        self.coverageScope = coverageScope
        self.coverageReasons = coverageReasons
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.entries = entries
        self.snapshots = snapshots
        self.gaps = gaps
        self.totalLogicalBytes = totalLogicalBytes
        self.deduplicatedAllocatedBytes = deduplicatedAllocatedBytes
        self.estimatedReclaimableBytes = estimatedReclaimableBytes
        self.knownReclaimableBytes = knownReclaimableBytes
        self.hasUnknownReclaimableItems = hasUnknownReclaimableItems
        self.inaccessibleCount = inaccessibleCount
        self.datalessFileCount = datalessFileCount
        self.datalessSkippedCount = datalessSkippedCount
        self.datalessUnknownCount = datalessUnknownCount
        self.volumeBoundaryCount = volumeBoundaryCount
        self.symlinkSkippedCount = symlinkSkippedCount
        self.zeroByteFileCount = zeroByteFileCount
        self.hardLinkDuplicateCount = hardLinkDuplicateCount
    }

    /// 返回降级为取消终态的副本（清空基线快照并补充 `.cancelled` 原因，绝不污染完整基线）。
    public func downgradedToCancelled(finishedAt: Date) -> ScanResult {
        var updatedReasons = coverageReasons
        updatedReasons.insert(.cancelled)
        return ScanResult(
            scanID: scanID,
            rootPath: rootPath,
            rootVolumeID: rootVolumeID,
            status: .cancelled,
            coverageScope: .partialCancelled,
            coverageReasons: updatedReasons,
            startedAt: startedAt,
            finishedAt: finishedAt,
            entries: entries,
            snapshots: [],
            gaps: gaps,
            totalLogicalBytes: totalLogicalBytes,
            deduplicatedAllocatedBytes: deduplicatedAllocatedBytes,
            estimatedReclaimableBytes: estimatedReclaimableBytes,
            knownReclaimableBytes: knownReclaimableBytes,
            hasUnknownReclaimableItems: hasUnknownReclaimableItems,
            inaccessibleCount: inaccessibleCount,
            datalessFileCount: datalessFileCount,
            datalessSkippedCount: datalessSkippedCount,
            datalessUnknownCount: datalessUnknownCount,
            volumeBoundaryCount: volumeBoundaryCount,
            symlinkSkippedCount: symlinkSkippedCount,
            zeroByteFileCount: zeroByteFileCount,
            hardLinkDuplicateCount: hardLinkDuplicateCount
        )
    }
}
