import Foundation
import Observation
import SpaceGuardCore
import SpaceGuardScanner

/// 四口径容量拆解模型（严格区分逻辑大小、物理块占用、预计可释放与实测已释放）。
public struct OverviewCapacityBreakdown: Sendable, Hashable {
    /// 逻辑字节总和（`st_size`）
    public let logicalBytes: Int64

    /// 实际物理块占用字节数（`st_blocks * 512`，按硬链接去重）
    public let allocatedBytes: Int64

    /// 保守预计可释放字节数；存在 APFS Clone/共享未知/硬链接/云占位时为 `nil`（未知）
    public let estimatedReclaimableBytes: Int64?

    /// 实测已释放字节数；尚未执行任何删除事务时为 `nil`
    public let actualFreedBytes: Int64?

    /// 创建四口径容量拆解。
    public init(
        logicalBytes: Int64,
        allocatedBytes: Int64,
        estimatedReclaimableBytes: Int64? = nil,
        actualFreedBytes: Int64? = nil
    ) {
        self.logicalBytes = logicalBytes
        self.allocatedBytes = allocatedBytes
        self.estimatedReclaimableBytes = estimatedReclaimableBytes
        self.actualFreedBytes = actualFreedBytes
    }

    /// 从 `#3 ScanResult` 构建四口径容量拆解。
    public init(scanResult: ScanResult, actualFreedBytes: Int64? = nil) {
        self.init(
            logicalBytes: scanResult.totalLogicalBytes,
            allocatedBytes: scanResult.deduplicatedAllocatedBytes,
            estimatedReclaimableBytes: scanResult.estimatedReclaimableBytes,
            actualFreedBytes: actualFreedBytes
        )
    }

    /// 逻辑大小展示文本
    public var formattedLogicalBytes: String {
        ByteCountFormatter.string(fromByteCount: logicalBytes, countStyle: .file)
    }

    /// 实际物理块占用展示文本
    public var formattedAllocatedBytes: String {
        ByteCountFormatter.string(fromByteCount: allocatedBytes, countStyle: .file)
    }

    /// 预计可释放展示文本；`nil` 时明确标注“未知”
    public var formattedEstimatedReclaimableBytes: String {
        guard let estimatedReclaimableBytes else {
            return "未知"
        }
        return ByteCountFormatter.string(fromByteCount: estimatedReclaimableBytes, countStyle: .file)
    }

    /// 实测已释放展示文本；未发生删除事务时明确标注“暂无 / 0 B”
    public var formattedActualFreedBytes: String {
        guard let actualFreedBytes else {
            return "暂无 / 0 B"
        }
        return ByteCountFormatter.string(fromByteCount: actualFreedBytes, countStyle: .file)
    }
}

/// 扫描覆盖率与权限缺口诚实摘要（存在缺口时绝不显示虚假 100%）。
public struct OverviewCoverageSummary: Sendable, Hashable {
    /// 扫描覆盖范围状态
    public let coverageScope: ScanCoverageScope

    /// 覆盖不完整原因集合
    public let coverageReasons: Set<ScanCoverageIncompleteReason>

    /// 已扫描条目总数
    public let scannedCount: Int64

    /// 权限或访问缺口总数
    public let inaccessibleCount: Int64

    /// 跳过未展开的云占位目录数
    public let datalessSkippedCount: Int64

    /// 遇到但未跨越的外接卷边界数
    public let volumeBoundaryCount: Int64

    /// 是否为完整无缺口覆盖（仅当完整扫描且零缺口时为 `true`）
    public var isCompleteCoverage: Bool {
        coverageScope.isComplete && coverageReasons.isEmpty && inaccessibleCount == 0
    }

    /// 诚实覆盖状态说明（存在任何缺口或截断时绝不显示 100%）
    public var honestCoverageLabel: String {
        if isCompleteCoverage {
            return "完整覆盖（无权限缺口）"
        }
        if inaccessibleCount > 0 {
            return "部分覆盖（含 \(inaccessibleCount) 处权限缺口，未达 100%）"
        }
        return "部分覆盖（状态：\(coverageScope.rawValue)，未达 100%）"
    }

    /// 创建覆盖率摘要。
    public init(
        coverageScope: ScanCoverageScope,
        coverageReasons: Set<ScanCoverageIncompleteReason> = [],
        scannedCount: Int64,
        inaccessibleCount: Int64,
        datalessSkippedCount: Int64 = 0,
        volumeBoundaryCount: Int64 = 0
    ) {
        self.coverageScope = coverageScope
        self.coverageReasons = coverageReasons
        self.scannedCount = scannedCount
        self.inaccessibleCount = inaccessibleCount
        self.datalessSkippedCount = datalessSkippedCount
        self.volumeBoundaryCount = volumeBoundaryCount
    }

    /// 从 `#3 ScanResult` 构建覆盖率摘要。
    public init(scanResult: ScanResult) {
        self.init(
            coverageScope: scanResult.coverageScope,
            coverageReasons: scanResult.coverageReasons,
            scannedCount: scanResult.scannedCountForOverview,
            inaccessibleCount: scanResult.inaccessibleCount,
            datalessSkippedCount: scanResult.datalessSkippedCount,
            volumeBoundaryCount: scanResult.volumeBoundaryCount
        )
    }
}

private extension ScanResult {
    var scannedCountForOverview: Int64 {
        Int64(entries.count)
    }
}

/// 总览仪表盘允许的只读跳转引导目标（严禁任何直接删除入口）。
public enum OverviewGuideDestination: String, CaseIterable, Identifiable, Sendable, Hashable {
    /// 前往全盘空间地图下钻排查
    case radar
    /// 前往增长追踪查看完整 Diff 与近期新增
    case growth
    /// 前往专项清理视图预览（不直接执行删除）
    case clean

    public var id: String { rawValue }

    /// 引导按钮中文标题
    public var actionTitle: String {
        switch self {
        case .radar:
            return "前往全盘空间地图"
        case .growth:
            return "查看完整增长追踪"
        case .clean:
            return "前往专项清理预览"
        }
    }

    /// 对应的主窗口导航目标
    var appDestination: AppDestination {
        switch self {
        case .radar: return .radar
        case .growth: return .growth
        case .clean: return .clean
        }
    }
}

/// 只读总览仪表盘状态控制器（严格执行零直接删除铁律）。
@MainActor
@Observable
public final class OverviewDashboardViewModel {
    /// 静态只读门禁声明：总览仪表盘绝对禁止直接删除
    public static let allowsDirectDeletion: Bool = false

    /// 实例只读门禁声明：总览仪表盘绝对禁止直接删除
    public let allowsDirectDeletion: Bool = false

    /// 四口径容量拆解（未扫描前为 `nil`）
    public private(set) var capacityBreakdown: OverviewCapacityBreakdown?

    /// 扫描覆盖率与权限缺口摘要
    public private(set) var coverageSummary: OverviewCoverageSummary?

    /// Top 5 暴涨目录所采用的时间窗口
    public var topGrowthWindow: GrowthTimeWindow

    /// 历史快照批次
    public private(set) var historicalBatches: [SnapshotBatch]

    /// 当前快照批次
    public private(set) var currentBatch: SnapshotBatch?

    /// 只读跳转引导回调（仅用于切换视图预览，不执行删除）
    public var onRequestNavigate: ((OverviewGuideDestination) -> Void)?

    private let diffEngine: SnapshotDiffEngine

    /// 创建只读总览仪表盘状态控制器。
    public init(
        capacityBreakdown: OverviewCapacityBreakdown? = nil,
        coverageSummary: OverviewCoverageSummary? = nil,
        historicalBatches: [SnapshotBatch] = [],
        currentBatch: SnapshotBatch? = nil,
        topGrowthWindow: GrowthTimeWindow = .twentyFourHours,
        diffEngine: SnapshotDiffEngine = SnapshotDiffEngine(),
        onRequestNavigate: ((OverviewGuideDestination) -> Void)? = nil
    ) {
        self.capacityBreakdown = capacityBreakdown
        self.coverageSummary = coverageSummary
        self.historicalBatches = historicalBatches
        self.currentBatch = currentBatch
        self.topGrowthWindow = topGrowthWindow
        self.diffEngine = diffEngine
        self.onRequestNavigate = onRequestNavigate
    }

    /// 更新扫描结果与历史快照数据。
    public func updateFromScan(
        scanResult: ScanResult,
        volumeUUID: UUID? = nil,
        actualFreedBytes: Int64? = nil,
        historicalBatches: [SnapshotBatch]
    ) {
        self.capacityBreakdown = OverviewCapacityBreakdown(
            scanResult: scanResult,
            actualFreedBytes: actualFreedBytes
        )
        self.coverageSummary = OverviewCoverageSummary(scanResult: scanResult)
        self.historicalBatches = historicalBatches
        self.currentBatch = SnapshotBatch(scanResult: scanResult, volumeUUID: volumeUUID)
    }

    /// 更新纯合成展示数据（用于预览与测试）。
    public func updateOverview(
        capacityBreakdown: OverviewCapacityBreakdown?,
        coverageSummary: OverviewCoverageSummary?,
        historicalBatches: [SnapshotBatch],
        currentBatch: SnapshotBatch?
    ) {
        self.capacityBreakdown = capacityBreakdown
        self.coverageSummary = coverageSummary
        self.historicalBatches = historicalBatches
        self.currentBatch = currentBatch
    }

    /// 近期暴涨分析报告
    public var topGrowthReport: SnapshotDiffReport {
        diffEngine.compare(
            batches: historicalBatches,
            current: currentBatch,
            window: topGrowthWindow
        )
    }

    /// 近期净增长 Top 5 目录榜（严格限制最多 5 条）。
    public var topGrowthEntries: [DirectoryDiffEntry] {
        topGrowthReport.topGrowthEntries(limit: 5)
    }

    /// 触发只读视图跳转引导。
    public func navigate(to destination: OverviewGuideDestination) {
        onRequestNavigate?(destination)
    }
}
