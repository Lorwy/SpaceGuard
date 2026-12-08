import Foundation
import SpaceGuardCore
import SpaceGuardScanner

/// 近期新增文件的时间边界分组。
public enum RecentAdditionGroup: String, CaseIterable, Identifiable, Sendable, Hashable, Codable {
    /// 今日新增（今天首次观测且文件创建于近期）
    case today
    /// 近 7 天新增
    case lastSevenDays
    /// 近 30 天新增
    case lastThirtyDays
    /// 首次发现但创建时间较早（如解压归档、仓库克隆或旧包拷贝产物）
    case olderOriginRecentlyDiscovered

    public var id: String { rawValue }

    /// 分组标题
    public var title: String {
        switch self {
        case .today:
            return "今日新增"
        case .lastSevenDays:
            return "近 7 天新增"
        case .lastThirtyDays:
            return "近 30 天新增"
        case .olderOriginRecentlyDiscovered:
            return "首次发现但创建时间较早"
        }
    }

    /// 明确的时间边界说明
    public var boundaryDescription: String {
        switch self {
        case .today:
            return "边界：今日 00:00 至当前首次观测，且文件系统创建时间在近 7 天内"
        case .lastSevenDays:
            return "边界：近 7 天内首次观测（不含今日），且创建时间在近 7 天内"
        case .lastThirtyDays:
            return "边界：近 8–30 天内首次观测，且创建时间在近 30 天内"
        case .olderOriginRecentlyDiscovered:
            return "边界：近 30 天内首次观测，但文件 birthtime 明显更早（解压/克隆产物）"
        }
    }
}

/// 近期新增文件条目（严格分离 `firstSeenAt`、`createdAt` 与 `dateAddedAt` 三类时间口径）。
public struct RecentAdditionItem: Sendable, Identifiable, Hashable {
    /// 稳定唯一标识
    public let id: String

    /// 文件系统底层对象身份（`volumeID` + `fileID`）
    public let identity: FileIdentity

    /// 文件名称
    public let name: String

    /// 观测路径
    public let path: String

    /// 逻辑字节大小（`st_size`）
    public let logicalBytes: Int64

    /// 实际物理块占用（`st_blocks * 512`）
    public let allocatedBytes: Int64

    /// SpaceGuard 账本首次观测时间（不可用其他时间替代）。
    ///
    /// - Note: 单轮 `#3` 扫盘直接产出的 `firstSeenAt` 仅代表当次扫描观测时间；
    ///   接入持久存储历史账本并校验卷/根身份前，不得将其冒充为历史首次见到时间。
    public let firstSeenAt: Date

    /// `firstSeenAt` 是否已由持久存储历史账本背书（单轮 `#3` 扫盘直出为 `false`）
    public let isFirstSeenBackedByPersistentLedger: Bool

    /// 文件系统创建时间（`birthtime`，可能缺失）
    public let createdAt: Date?

    /// Spotlight 添加时间（`kMDItemDateAdded`，可选元数据，缺失时显示 `—`）
    public let dateAddedAt: Date?

    /// 创建近期新增文件条目。
    public init(
        identity: FileIdentity,
        name: String,
        path: String,
        logicalBytes: Int64,
        allocatedBytes: Int64,
        firstSeenAt: Date,
        createdAt: Date?,
        dateAddedAt: Date? = nil,
        isFirstSeenBackedByPersistentLedger: Bool = false
    ) {
        self.id = "\(identity.volumeID):\(identity.fileID):\(path)"
        self.identity = identity
        self.name = name
        self.path = path
        self.logicalBytes = logicalBytes
        self.allocatedBytes = allocatedBytes
        self.firstSeenAt = firstSeenAt
        self.createdAt = createdAt
        self.dateAddedAt = dateAddedAt
        self.isFirstSeenBackedByPersistentLedger = isFirstSeenBackedByPersistentLedger
    }

    /// 从扫盘条目构建近期新增记录（严格保留原始时间口径，不进行回退替代；单轮扫盘不冒充历史首次观测）。
    public init(
        scannedEntry: ScannedEntry,
        dateAddedAt: Date? = nil,
        isFirstSeenBackedByPersistentLedger: Bool = false
    ) {
        let node = scannedEntry.node
        self.init(
            identity: node.identity,
            name: node.name,
            path: node.path,
            logicalBytes: node.size.logicalBytes,
            allocatedBytes: node.size.allocatedBytes,
            firstSeenAt: node.timestamps.firstSeenAt,
            createdAt: node.timestamps.createdAt,
            dateAddedAt: dateAddedAt,
            isFirstSeenBackedByPersistentLedger: isFirstSeenBackedByPersistentLedger
        )
    }

    /// 格式化 `firstSeenAt` 展示文本。
    public func formattedFirstSeen(using formatter: DateFormatter = Self.defaultDateFormatter) -> String {
        formatter.string(from: firstSeenAt)
    }

    /// 格式化 `createdAt`（`birthtime`）展示文本；缺失时返回 `"—"`。
    public func formattedCreatedAt(using formatter: DateFormatter = Self.defaultDateFormatter) -> String {
        guard let createdAt else {
            return "—"
        }
        return formatter.string(from: createdAt)
    }

    /// 格式化 `dateAddedAt`（`kMDItemDateAdded`）展示文本；缺失时返回 `"—"`。
    public func formattedDateAddedAt(using formatter: DateFormatter = Self.defaultDateFormatter) -> String {
        guard let dateAddedAt else {
            return "—"
        }
        return formatter.string(from: dateAddedAt)
    }

    /// 默认中文日期时间格式化器。
    public static let defaultDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_Hans_CN")
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter
    }()
}

/// 按时间边界分组后的近期新增文件切片。
public struct RecentAdditionSection: Sendable, Identifiable, Hashable {
    public var id: RecentAdditionGroup { group }

    /// 所属分组
    public let group: RecentAdditionGroup

    /// 该分组下的文件条目（按物理块占用降序）
    public let items: [RecentAdditionItem]

    /// 该分组下的物理块占用总和
    public var totalAllocatedBytes: Int64 {
        items.reduce(0) { $0 + $1.allocatedBytes }
    }

    /// 创建分组切片。
    public init(group: RecentAdditionGroup, items: [RecentAdditionItem]) {
        self.group = group
        self.items = items
    }
}

/// 近期新增文件分类器（严格分离三类时间口径，精准识别解压/克隆等早期 `birthtime` 产物）。
public struct RecentAdditionsClassifier: Sendable {
    /// 认定为“创建时间明显早于首次观测”的最小差值阈值（默认 7 天）
    public let olderOriginAgeThreshold: TimeInterval

    /// 创建分类器。
    public init(olderOriginAgeThreshold: TimeInterval = 7 * 86_400) {
        self.olderOriginAgeThreshold = olderOriginAgeThreshold
    }

    /// 判定单条记录在指定参考时刻下的时间边界分组；若 `firstSeenAt` 超过 30 天则返回 `nil`。
    public func classify(
        _ item: RecentAdditionItem,
        relativeTo referenceDate: Date = Date(),
        calendar: Calendar = .current
    ) -> RecentAdditionGroup? {
        let thirtyDaysAgo = referenceDate.addingTimeInterval(-30 * 86_400)
        guard item.firstSeenAt >= thirtyDaysAgo else {
            return nil
        }

        // 若文件系统 birthtime 明显早于首次观测时间（或早于 30 天窗口），视为解压/克隆等早期 origin 产物
        if let createdAt = item.createdAt {
            let ageGap = item.firstSeenAt.timeIntervalSince(createdAt)
            if createdAt < thirtyDaysAgo || ageGap >= olderOriginAgeThreshold {
                return .olderOriginRecentlyDiscovered
            }
        }

        let startOfToday = calendar.startOfDay(for: referenceDate)
        if item.firstSeenAt >= startOfToday {
            return .today
        }

        let sevenDaysAgo = referenceDate.addingTimeInterval(-7 * 86_400)
        if item.firstSeenAt >= sevenDaysAgo {
            return .lastSevenDays
        }

        return .lastThirtyDays
    }

    /// 对一组近期新增记录按时间边界分组，组内按物理块占用降序排序。
    public func groupItems(
        _ items: [RecentAdditionItem],
        relativeTo referenceDate: Date = Date(),
        calendar: Calendar = .current
    ) -> [RecentAdditionSection] {
        var buckets: [RecentAdditionGroup: [RecentAdditionItem]] = [:]

        for item in items {
            guard let group = classify(item, relativeTo: referenceDate, calendar: calendar) else {
                continue
            }
            buckets[group, default: []].append(item)
        }

        return RecentAdditionGroup.allCases.compactMap { group in
            guard let groupItems = buckets[group], !groupItems.isEmpty else {
                return nil
            }
            let sorted = groupItems.sorted { lhs, rhs in
                if lhs.allocatedBytes != rhs.allocatedBytes {
                    return lhs.allocatedBytes > rhs.allocatedBytes
                }
                return lhs.firstSeenAt > rhs.firstSeenAt
            }
            return RecentAdditionSection(group: group, items: sorted)
        }
    }
}
