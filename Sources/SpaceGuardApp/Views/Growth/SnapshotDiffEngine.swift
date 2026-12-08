import Foundation
import SpaceGuardCore
import SpaceGuardScanner
import SpaceGuardStorage

/// 历史快照对比的时间窗口枚举。
public enum GrowthTimeWindow: String, CaseIterable, Identifiable, Sendable, Hashable, Codable {
    /// 1 小时前
    case oneHour
    /// 24 小时前
    case twentyFourHours
    /// 7 天前
    case sevenDays
    /// 30 天前
    case thirtyDays

    public var id: String { rawValue }

    /// 紧凑时间标签（用于分段选择器）
    public var shortLabel: String {
        switch self {
        case .oneHour: return "1h"
        case .twentyFourHours: return "24h"
        case .sevenDays: return "7d"
        case .thirtyDays: return "30d"
        }
    }

    /// 中文展示名称
    public var displayTitle: String {
        switch self {
        case .oneHour: return "1 小时前"
        case .twentyFourHours: return "24 小时前"
        case .sevenDays: return "7 天前"
        case .thirtyDays: return "30 天前"
        }
    }

    /// 对应的时间间隔（秒）
    public var timeInterval: TimeInterval {
        switch self {
        case .oneHour: return 3600
        case .twentyFourHours: return 86_400
        case .sevenDays: return 7 * 86_400
        case .thirtyDays: return 30 * 86_400
        }
    }
}

/// 目录增长对比状态分类（严格区分已确认变化与不可比未知态）。
public enum DirectoryGrowthStatus: String, Sendable, Hashable, Codable, CaseIterable {
    /// 新增目录（基线不存在、当前存在）
    case added
    /// 膨胀目录（物理块占用净增长 > 0）
    case expanded
    /// 缩减目录（物理块占用净增长 < 0）
    case shrunk
    /// 已确认移除目录（仅当当前快照完整无缺口时才可确认）
    case removed
    /// 未知或不可比（存在权限缺口、未扫描、跨卷或覆盖不完整）
    case unknown

    /// 中文徽章标签
    public var badgeTitle: String {
        switch self {
        case .added: return "新增"
        case .expanded: return "膨胀"
        case .shrunk: return "缩减"
        case .removed: return "已移除"
        case .unknown: return "未知/不可比"
        }
    }
}

/// 快照不可比的具体原因（严格拦截跨卷、跨根目录与残缺扫描误报）。
public enum SnapshotIncomparabilityReason: Sendable, Hashable, Codable {
    /// 缺少符合时间窗口的基线快照
    case missingBaseline
    /// 缺少当前快照
    case missingCurrent
    /// 卷标识不一致或缺失，无法确认同卷
    case volumeMismatch(baselineVolume: String, currentVolume: String)
    /// 扫描根目录不一致
    case rootPathMismatch(baselineRoot: String, currentRoot: String)
    /// 基线扫描覆盖不完整（存在权限缺口、截断、取消或局部子树）
    case baselineIncomplete(scope: ScanCoverageScope)
    /// 当前扫描覆盖不完整（存在权限缺口、截断、取消或局部子树）
    case currentIncomplete(scope: ScanCoverageScope)

    /// 面向用户的中文原因说明
    public var localizedReasonText: String {
        switch self {
        case .missingBaseline:
            return "所选时间窗口内尚无可用的完整基线快照，暂无法计算净增长。"
        case .missingCurrent:
            return "当前尚无已完成的扫描快照。"
        case let .volumeMismatch(baselineVolume, currentVolume):
            return "快照所属卷不一致（基线：\(baselineVolume)，当前：\(currentVolume)），已拦截跨卷对比。"
        case let .rootPathMismatch(baselineRoot, currentRoot):
            return "快照根目录不一致（基线：\(baselineRoot)，当前：\(currentRoot)），已拦截跨目录对比。"
        case let .baselineIncomplete(scope):
            return "基线扫描覆盖不完整（\(scope.rawValue)），不可作为净增长基准。"
        case let .currentIncomplete(scope):
            return "当前扫描覆盖不完整（\(scope.rawValue)），不可判定目录被删除或缩减。"
        }
    }
}

/// 快照批次可比性评估结果。
public enum SnapshotComparabilityStatus: Sendable, Hashable, Codable {
    /// 可安全进行目录级增长对比
    case comparable
    /// 不可比（携带全部拦截原因）
    case incomparable(reasons: [SnapshotIncomparabilityReason])

    /// 是否可比
    public var isComparable: Bool {
        if case .comparable = self {
            return true
        }
        return false
    }

    /// 不可比原因列表（可比时为空）
    public var reasons: [SnapshotIncomparabilityReason] {
        switch self {
        case .comparable:
            return []
        case let .incomparable(reasons):
            return reasons
        }
    }
}

/// 携带扫描口径元数据的目录快照批次（用于严格门禁校验）。
public struct SnapshotBatch: Sendable, Hashable {
    /// 关联的扫描记录 ID
    public let scanID: Int64?

    /// 规范化后的扫描根目录路径
    public let rootPath: String

    /// 卷 UUID（若可用）
    public let volumeUUID: UUID?

    /// 卷设备号 `st_dev`（若可用）
    public let volumeID: UInt64?

    /// 快照捕获时间
    public let capturedAt: Date

    /// 扫描覆盖范围
    public let coverageScope: ScanCoverageScope

    /// 导致不完整的具体原因集合
    public let coverageReasons: Set<ScanCoverageIncompleteReason>

    /// 权限或访问缺口总数
    public let inaccessibleCount: Int64

    /// 触发缺口或跳过的路径集合（规范化后）
    public let gapPaths: Set<String>

    /// 目录快照列表
    public let snapshots: [DirectorySnapshot]

    /// 是否满足可比对的完整扫描条件
    public var isCompleteComparable: Bool {
        coverageScope.isComplete && coverageReasons.isEmpty && inaccessibleCount == 0
    }

    /// 创建目录快照批次。
    public init(
        scanID: Int64? = nil,
        rootPath: String,
        volumeUUID: UUID? = nil,
        volumeID: UInt64? = nil,
        capturedAt: Date,
        coverageScope: ScanCoverageScope,
        coverageReasons: Set<ScanCoverageIncompleteReason> = [],
        inaccessibleCount: Int64 = 0,
        gapPaths: Set<String> = [],
        snapshots: [DirectorySnapshot]
    ) {
        self.scanID = scanID
        self.rootPath = SnapshotDiffEngine.normalizePath(rootPath)
        self.volumeUUID = volumeUUID
        self.volumeID = volumeID
        self.capturedAt = capturedAt
        self.coverageScope = coverageScope
        self.coverageReasons = coverageReasons
        self.inaccessibleCount = inaccessibleCount
        self.gapPaths = Set(gapPaths.map { SnapshotDiffEngine.normalizePath($0) })
        self.snapshots = snapshots
    }

    /// 从 `#3 ScanResult` 构建快照批次。
    public init(scanResult: ScanResult, volumeUUID: UUID? = nil) {
        self.init(
            scanID: scanResult.scanID,
            rootPath: scanResult.rootPath,
            volumeUUID: volumeUUID,
            volumeID: scanResult.rootVolumeID,
            capturedAt: scanResult.finishedAt,
            coverageScope: scanResult.coverageScope,
            coverageReasons: scanResult.coverageReasons,
            inaccessibleCount: scanResult.inaccessibleCount,
            gapPaths: Set(scanResult.gaps.map(\.path)),
            snapshots: scanResult.snapshots
        )
    }
}

/// 单条目录快照对比条目。
public struct DirectoryDiffEntry: Sendable, Identifiable, Hashable {
    /// 稳定唯一标识
    public let id: String

    /// 文件系统底层对象身份（`volumeID` + `fileID`）
    public let identity: FileIdentity

    /// 目录规范化路径
    public let path: String

    /// 目录显示名称
    public let displayName: String

    /// 增长变化状态
    public let status: DirectoryGrowthStatus

    /// 基线快照物理块占用字节数
    public let baselineBytes: Int64?

    /// 当前快照物理块占用字节数
    public let currentBytes: Int64?

    /// 净增长字节数（不可比或未知状态时为 `nil`，绝不伪造 `0`）
    public let deltaBytes: Int64?

    /// 基线文件数
    public let baselineFileCount: Int64?

    /// 当前文件数
    public let currentFileCount: Int64?

    /// 补充口径说明
    public let note: String?

    /// 创建目录 Diff 条目。
    public init(
        identity: FileIdentity,
        path: String,
        status: DirectoryGrowthStatus,
        baselineBytes: Int64?,
        currentBytes: Int64?,
        deltaBytes: Int64?,
        baselineFileCount: Int64? = nil,
        currentFileCount: Int64? = nil,
        note: String? = nil
    ) {
        let normalized = SnapshotDiffEngine.normalizePath(path)
        self.id = "\(identity.volumeID):\(identity.fileID):\(normalized):\(status.rawValue)"
        self.identity = identity
        self.path = normalized
        let urlName = URL(fileURLWithPath: normalized).lastPathComponent
        self.displayName = urlName.isEmpty ? normalized : urlName
        self.status = status
        self.baselineBytes = baselineBytes
        self.currentBytes = currentBytes
        self.deltaBytes = deltaBytes
        self.baselineFileCount = baselineFileCount
        self.currentFileCount = currentFileCount
        self.note = note
    }
}

/// 历史目录快照 Diff 报告。
public struct SnapshotDiffReport: Sendable, Hashable {
    /// 所选时间窗口
    public let window: GrowthTimeWindow

    /// 批次可比性状态
    public let comparability: SnapshotComparabilityStatus

    /// 选用的基线捕获时间
    public let baselineCapturedAt: Date?

    /// 当前快照捕获时间
    public let currentCapturedAt: Date?

    /// 全部目录变化条目（已按净增长降序排列）
    public let entries: [DirectoryDiffEntry]

    /// 计算整体净增长（仅当可比时有值）
    public var totalNetGrowthBytes: Int64? {
        guard comparability.isComparable else {
            return nil
        }
        return entries.compactMap(\.deltaBytes).reduce(0, +)
    }

    /// 返回净增长大于 0 的暴涨 Top 目录榜。
    public func topGrowthEntries(limit: Int = 5) -> [DirectoryDiffEntry] {
        guard comparability.isComparable, limit > 0 else {
            return []
        }
        return Array(
            entries
                .filter { entry in
                    guard let delta = entry.deltaBytes else { return false }
                    return delta > 0 && (entry.status == .added || entry.status == .expanded)
                }
                .prefix(limit)
        )
    }
}

/// 历史目录快照 Diff 引擎（无状态纯函数式计算，满足 Swift 6 严格并发）。
public struct SnapshotDiffEngine: Sendable {
    public init() {}

    /// 规范化目录路径（移除末尾冗余 `/` 以便口径对齐）。
    public static func normalizePath(_ path: String) -> String {
        guard path.count > 1 else {
            return path
        }
        var result = path
        while result.count > 1 && result.hasSuffix("/") {
            result.removeLast()
        }
        return result
    }

    /// 从历史批次中为指定时间窗口选择最合适的完整基线快照。
    ///
    /// 仅匹配同一卷与同一规范化根目录，且要求基线自身满足完整扫描条件、捕获时间不晚于 `current.capturedAt - window.timeInterval`。
    public func selectBaseline(
        from batches: [SnapshotBatch],
        relativeTo current: SnapshotBatch,
        window: GrowthTimeWindow
    ) -> SnapshotBatch? {
        let targetDate = current.capturedAt.addingTimeInterval(-window.timeInterval)
        let eligible = batches.filter { candidate in
            candidate.capturedAt <= targetDate
                && candidate.isCompleteComparable
                && isSameVolume(candidate, current)
                && candidate.rootPath == current.rootPath
        }
        return eligible.max { lhs, rhs in
            lhs.capturedAt < rhs.capturedAt
        }
    }

    /// 在历史批次集合中自动挑选基线并对比当前批次。
    public func compare(
        batches: [SnapshotBatch],
        current: SnapshotBatch?,
        window: GrowthTimeWindow
    ) -> SnapshotDiffReport {
        guard let current else {
            return SnapshotDiffReport(
                window: window,
                comparability: .incomparable(reasons: [.missingCurrent]),
                baselineCapturedAt: nil,
                currentCapturedAt: nil,
                entries: []
            )
        }
        let baseline = selectBaseline(from: batches, relativeTo: current, window: window)
        return compare(baseline: baseline, current: current, window: window)
    }

    /// 对比显式指定的基线批次与当前批次。
    public func compare(
        baseline: SnapshotBatch?,
        current: SnapshotBatch?,
        window: GrowthTimeWindow
    ) -> SnapshotDiffReport {
        guard let current else {
            return SnapshotDiffReport(
                window: window,
                comparability: .incomparable(reasons: [.missingCurrent]),
                baselineCapturedAt: baseline?.capturedAt,
                currentCapturedAt: nil,
                entries: []
            )
        }

        guard let baseline else {
            return SnapshotDiffReport(
                window: window,
                comparability: .incomparable(reasons: [.missingBaseline]),
                baselineCapturedAt: nil,
                currentCapturedAt: current.capturedAt,
                entries: []
            )
        }

        let gateReasons = validateComparability(baseline: baseline, current: current)
        if !gateReasons.isEmpty {
            let unknownEntries = buildIncomparableUnknownEntries(baseline: baseline, current: current)
            return SnapshotDiffReport(
                window: window,
                comparability: .incomparable(reasons: gateReasons),
                baselineCapturedAt: baseline.capturedAt,
                currentCapturedAt: current.capturedAt,
                entries: unknownEntries
            )
        }

        let entries = computeComparableDiffEntries(baseline: baseline, current: current)
        return SnapshotDiffReport(
            window: window,
            comparability: .comparable,
            baselineCapturedAt: baseline.capturedAt,
            currentCapturedAt: current.capturedAt,
            entries: entries
        )
    }

    // MARK: - 内部门禁与对齐逻辑

    private func validateComparability(
        baseline: SnapshotBatch,
        current: SnapshotBatch
    ) -> [SnapshotIncomparabilityReason] {
        var reasons: [SnapshotIncomparabilityReason] = []

        if !isSameVolume(baseline, current) {
            reasons.append(
                .volumeMismatch(
                    baselineVolume: volumeDescription(baseline),
                    currentVolume: volumeDescription(current)
                )
            )
        }

        if baseline.rootPath != current.rootPath {
            reasons.append(
                .rootPathMismatch(
                    baselineRoot: baseline.rootPath,
                    currentRoot: current.rootPath
                )
            )
        }

        if !baseline.isCompleteComparable {
            reasons.append(.baselineIncomplete(scope: baseline.coverageScope))
        }

        if !current.isCompleteComparable {
            reasons.append(.currentIncomplete(scope: current.coverageScope))
        }

        return reasons
    }

    private func isSameVolume(_ lhs: SnapshotBatch, _ rhs: SnapshotBatch) -> Bool {
        if let leftUUID = lhs.volumeUUID, let rightUUID = rhs.volumeUUID {
            if leftUUID != rightUUID {
                return false
            }
            if let leftID = lhs.volumeID, let rightID = rhs.volumeID {
                return leftID == rightID
            }
            return true
        }

        if let leftID = lhs.volumeID, let rightID = rhs.volumeID {
            return leftID == rightID
        }

        return false
    }

    private func volumeDescription(_ batch: SnapshotBatch) -> String {
        if let uuid = batch.volumeUUID {
            return uuid.uuidString
        }
        if let volumeID = batch.volumeID {
            return "dev:\(volumeID)"
        }
        return "未知卷"
    }

    private func buildIncomparableUnknownEntries(
        baseline: SnapshotBatch,
        current: SnapshotBatch
    ) -> [DirectoryDiffEntry] {
        var baselineByID: [FileIdentity: DirectorySnapshot] = [:]
        for item in baseline.snapshots {
            baselineByID[item.identity] = item
        }

        var currentByID: [FileIdentity: DirectorySnapshot] = [:]
        for item in current.snapshots {
            currentByID[item.identity] = item
        }

        let allIdentities = Set(baselineByID.keys).union(currentByID.keys)
        let entries: [DirectoryDiffEntry] = allIdentities.compactMap { identity in
            let baseSnap = baselineByID[identity]
            let currSnap = currentByID[identity]
            guard let path = currSnap?.path ?? baseSnap?.path else {
                return nil
            }
            return DirectoryDiffEntry(
                identity: identity,
                path: path,
                status: .unknown,
                baselineBytes: baseSnap?.allocatedBytes,
                currentBytes: currSnap?.allocatedBytes,
                deltaBytes: nil,
                baselineFileCount: baseSnap?.fileCount,
                currentFileCount: currSnap?.fileCount,
                note: "快照不可比，保守标记为未知"
            )
        }

        return entries.sorted { $0.path < $1.path }
    }

    private func computeComparableDiffEntries(
        baseline: SnapshotBatch,
        current: SnapshotBatch
    ) -> [DirectoryDiffEntry] {
        var baselineByID: [FileIdentity: DirectorySnapshot] = [:]
        for item in baseline.snapshots {
            baselineByID[item.identity] = item
        }

        var currentByID: [FileIdentity: DirectorySnapshot] = [:]
        for item in current.snapshots {
            currentByID[item.identity] = item
        }

        let allIdentities = Set(baselineByID.keys).union(currentByID.keys)
        var results: [DirectoryDiffEntry] = []

        for identity in allIdentities {
            let baseSnap = baselineByID[identity]
            let currSnap = currentByID[identity]

            switch (baseSnap, currSnap) {
            case (nil, let curr?):
                results.append(
                    DirectoryDiffEntry(
                        identity: identity,
                        path: curr.path,
                        status: .added,
                        baselineBytes: nil,
                        currentBytes: curr.allocatedBytes,
                        deltaBytes: curr.allocatedBytes,
                        baselineFileCount: nil,
                        currentFileCount: curr.fileCount
                    )
                )

            case (let base?, let curr?):
                let delta = curr.allocatedBytes - base.allocatedBytes
                if delta > 0 {
                    results.append(
                        DirectoryDiffEntry(
                            identity: identity,
                            path: curr.path,
                            status: .expanded,
                            baselineBytes: base.allocatedBytes,
                            currentBytes: curr.allocatedBytes,
                            deltaBytes: delta,
                            baselineFileCount: base.fileCount,
                            currentFileCount: curr.fileCount
                        )
                    )
                } else if delta < 0 {
                    results.append(
                        DirectoryDiffEntry(
                            identity: identity,
                            path: curr.path,
                            status: .shrunk,
                            baselineBytes: base.allocatedBytes,
                            currentBytes: curr.allocatedBytes,
                            deltaBytes: delta,
                            baselineFileCount: base.fileCount,
                            currentFileCount: curr.fileCount
                        )
                    )
                }

            case (let base?, nil):
                let normalizedPath = Self.normalizePath(base.path)
                if isPathAffectedByGaps(normalizedPath, gapPaths: current.gapPaths) {
                    results.append(
                        DirectoryDiffEntry(
                            identity: identity,
                            path: normalizedPath,
                            status: .unknown,
                            baselineBytes: base.allocatedBytes,
                            currentBytes: nil,
                            deltaBytes: nil,
                            baselineFileCount: base.fileCount,
                            currentFileCount: nil,
                            note: "目录位于缺口范围内，不判定为已移除"
                        )
                    )
                } else {
                    results.append(
                        DirectoryDiffEntry(
                            identity: identity,
                            path: normalizedPath,
                            status: .removed,
                            baselineBytes: base.allocatedBytes,
                            currentBytes: 0,
                            deltaBytes: -base.allocatedBytes,
                            baselineFileCount: base.fileCount,
                            currentFileCount: 0
                        )
                    )
                }

            case (nil, nil):
                break
            }
        }

        return sortEntries(results)
    }

    private func isPathAffectedByGaps(_ path: String, gapPaths: Set<String>) -> Bool {
        for gap in gapPaths {
            if path == gap || path.hasPrefix(gap + "/") || gap.hasPrefix(path + "/") {
                return true
            }
        }
        return false
    }

    private func sortEntries(_ entries: [DirectoryDiffEntry]) -> [DirectoryDiffEntry] {
        entries.sorted { lhs, rhs in
            switch (lhs.deltaBytes, rhs.deltaBytes) {
            case let (left?, right?):
                if left != right {
                    return left > right
                }
                return lhs.path < rhs.path
            case (_?, nil):
                return true
            case (nil, _?):
                return false
            case (nil, nil):
                return lhs.path < rhs.path
            }
        }
    }
}
