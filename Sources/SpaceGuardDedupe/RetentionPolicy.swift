import Foundation
import SpaceGuardCore

/// 重复组保留策略枚举，用于决定每组中建议保留的物理实体。
public enum RetentionStrategy: Sendable, Hashable {
    /// 目录优先级策略：按给定目录前缀顺序优先建议保留命中最高优先级目录的版本（支持 `~` 展开）
    case preferDirectoryPriority([String])
    /// 优先建议保留修改时间最新的版本
    case keepNewestModified
    /// 优先建议保留修改时间最早的版本
    case keepOldestModified
    /// 优先建议保留路径最短的版本
    case keepShortestPath
}

/// 单个重复组的保留建议与用户选择状态（强约束：默认不勾选任何待移除项，且每组永远至少保留 1 个物理实体）。
public struct GroupRetentionDecision: Sendable, Hashable {
    /// 所属重复组 ID（即 `DuplicateGroup.id`）
    public let groupID: String

    /// 策略建议的主保留物理实体 ID（只读推荐，不自动将其他副本标记为待移除）
    public let suggestedRetainedClusterID: FileIdentity

    /// 用户手动勾选的待移除候选物理实体 ID 集合（默认空集 `[]`，且始终严格少于组内物理实体总数）
    public let selectedRemovalClusterIDs: Set<FileIdentity>

    /// 创建组保留决策。
    public init(
        groupID: String,
        suggestedRetainedClusterID: FileIdentity,
        selectedRemovalClusterIDs: Set<FileIdentity> = []
    ) {
        self.groupID = groupID
        self.suggestedRetainedClusterID = suggestedRetainedClusterID
        self.selectedRemovalClusterIDs = selectedRemovalClusterIDs
    }
}

/// 重复文件保留策略引擎（分离「建议保留」与「用户选择」，并强制执行「每组至少保留 1 个物理实体」铁律）。
public enum RetentionPolicyEngine {
    /// 根据指定策略从重复组中选择建议保留的物理实体。
    /// - Parameters:
    ///   - group: 精确重复文件组。
    ///   - strategy: 保留策略。
    ///   - homeDirectory: 用于展开 `~` 前缀的用户主目录路径。
    /// - Returns: 建议保留的物理实体 `FileIdentity`。
    public static func selectRetainedCluster(
        in group: DuplicateGroup,
        strategy: RetentionStrategy,
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path
    ) -> FileIdentity {
        guard let firstCluster = group.clusters.first else {
            return FileIdentity(volumeID: 0, fileID: 0)
        }

        let sorted = group.clusters.sorted { lhs, rhs in
            compareClusters(lhs, rhs, strategy: strategy, homeDirectory: homeDirectory)
        }
        return sorted.first?.identity ?? firstCluster.identity
    }

    /// 将保留策略应用到重复组列表，仅计算每组的 `suggestedRetainedClusterID`，默认不勾选任何待移除项（`selectedRemovalClusterIDs == []`）。
    /// - Parameters:
    ///   - strategy: 保留策略。
    ///   - groups: 精确重复文件组列表。
    ///   - homeDirectory: 用户主目录路径。
    /// - Returns: 以 `group.id` 为键的保留决策字典（所有组初始 `selectedRemovalClusterIDs` 均为空）。
    public static func apply(
        strategy: RetentionStrategy,
        to groups: [DuplicateGroup],
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path
    ) -> [String: GroupRetentionDecision] {
        var result: [String: GroupRetentionDecision] = [:]
        result.reserveCapacity(groups.count)

        for group in groups {
            let suggestedID = selectRetainedCluster(
                in: group,
                strategy: strategy,
                homeDirectory: homeDirectory
            )
            result[group.id] = GroupRetentionDecision(
                groupID: group.id,
                suggestedRetainedClusterID: suggestedID,
                selectedRemovalClusterIDs: []
            )
        }

        return result
    }

    /// 显式判断是否允许将指定物理实体勾选或取消勾选为待移除（保证组内始终至少保留 1 个未勾选物理实体）。
    /// - Parameters:
    ///   - clusterID: 目标物理实体 ID。
    ///   - group: 所属重复组。
    ///   - decision: 当前组的保留决策。
    /// - Returns: 若允许切换勾选状态则返回 `true`；若该项未勾选且勾选后将导致组内全部实体被选中，强制返回 `false`。
    public static func canSelectForRemoval(
        clusterID: FileIdentity,
        in group: DuplicateGroup,
        decision: GroupRetentionDecision
    ) -> Bool {
        if decision.selectedRemovalClusterIDs.contains(clusterID) {
            return true
        }
        let totalClusters = group.clusters.count
        let afterSelectedCount = decision.selectedRemovalClusterIDs.count + 1
        return afterSelectedCount < totalClusters
    }

    /// 切换指定物理实体的待移除勾选状态，严格保证组内始终至少保留 1 个未勾选物理实体。
    /// - Parameters:
    ///   - clusterID: 目标物理实体 ID。
    ///   - group: 所属重复组。
    ///   - currentDecision: 当前组保留决策。
    /// - Returns: 更新后的 `GroupRetentionDecision`；若操作会清空最后 1 个未勾选实体则原样返回。
    public static func toggleRemovalSelection(
        clusterID: FileIdentity,
        in group: DuplicateGroup,
        currentDecision: GroupRetentionDecision
    ) -> GroupRetentionDecision {
        guard group.clusters.contains(where: { $0.identity == clusterID }) else {
            return currentDecision
        }

        var nextSelected = currentDecision.selectedRemovalClusterIDs

        if nextSelected.contains(clusterID) {
            nextSelected.remove(clusterID)
        } else {
            guard canSelectForRemoval(clusterID: clusterID, in: group, decision: currentDecision) else {
                return currentDecision
            }
            nextSelected.insert(clusterID)
        }

        return GroupRetentionDecision(
            groupID: currentDecision.groupID,
            suggestedRetainedClusterID: currentDecision.suggestedRetainedClusterID,
            selectedRemovalClusterIDs: nextSelected
        )
    }

    // MARK: - 内部策略比较辅助

    private static func compareClusters(
        _ lhs: HardLinkCluster,
        _ rhs: HardLinkCluster,
        strategy: RetentionStrategy,
        homeDirectory: String
    ) -> Bool {
        switch strategy {
        case .preferDirectoryPriority(let rawPrefixes):
            let normalizedPrefixes = rawPrefixes.compactMap {
                normalizePrefix($0, homeDirectory: homeDirectory)
            }
            let lhsRank = bestDirectoryRank(for: lhs, prefixes: normalizedPrefixes)
            let rhsRank = bestDirectoryRank(for: rhs, prefixes: normalizedPrefixes)
            if lhsRank != rhsRank {
                return lhsRank < rhsRank
            }
            return compareByPathLengthThenModified(lhs, rhs)

        case .keepNewestModified:
            let lhsDate = lhs.modifiedAt ?? .distantPast
            let rhsDate = rhs.modifiedAt ?? .distantPast
            if lhsDate != rhsDate {
                return lhsDate > rhsDate
            }
            return lhs.primaryPath < rhs.primaryPath

        case .keepOldestModified:
            let lhsDate = lhs.modifiedAt ?? .distantFuture
            let rhsDate = rhs.modifiedAt ?? .distantFuture
            if lhsDate != rhsDate {
                return lhsDate < rhsDate
            }
            return lhs.primaryPath < rhs.primaryPath

        case .keepShortestPath:
            return compareByPathLengthThenModified(lhs, rhs)
        }
    }

    private static func compareByPathLengthThenModified(_ lhs: HardLinkCluster, _ rhs: HardLinkCluster) -> Bool {
        if lhs.primaryPath.count != rhs.primaryPath.count {
            return lhs.primaryPath.count < rhs.primaryPath.count
        }
        let lhsDate = lhs.modifiedAt ?? .distantPast
        let rhsDate = rhs.modifiedAt ?? .distantPast
        if lhsDate != rhsDate {
            return lhsDate > rhsDate
        }
        return lhs.primaryPath < rhs.primaryPath
    }

    private static func bestDirectoryRank(for cluster: HardLinkCluster, prefixes: [String]) -> Int {
        var bestRank = Int.max
        for path in cluster.paths {
            let normalizedPath = path.precomposedStringWithCanonicalMapping
            for (index, prefix) in prefixes.enumerated() {
                if normalizedPath == prefix || normalizedPath.hasPrefix(prefix + "/") {
                    bestRank = min(bestRank, index)
                    break
                }
            }
        }
        return bestRank
    }

    private static func normalizePrefix(_ rawPrefix: String, homeDirectory: String) -> String? {
        let trimmed = rawPrefix.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return nil
        }
        let expanded: String
        if trimmed == "~" {
            expanded = homeDirectory
        } else if trimmed.hasPrefix("~/") {
            expanded = homeDirectory + String(trimmed.dropFirst(1))
        } else {
            expanded = trimmed
        }
        let nfc = expanded.precomposedStringWithCanonicalMapping
        if nfc.count > 1 && nfc.hasSuffix("/") {
            return String(nfc.dropLast())
        }
        return nfc
    }
}
