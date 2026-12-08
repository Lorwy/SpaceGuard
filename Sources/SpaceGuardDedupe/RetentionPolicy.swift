import Foundation
import SpaceGuardCore

/// 重复组保留策略枚举，用于决定每组中优先强制保留的物理实体。
public enum RetentionStrategy: Sendable, Hashable {
    /// 目录优先级策略：按给定目录前缀顺序优先保留命中最高优先级目录的版本（支持 `~` 展开）
    case preferDirectoryPriority([String])
    /// 优先保留修改时间最新的版本
    case keepNewestModified
    /// 优先保留修改时间最早的版本
    case keepOldestModified
    /// 优先保留路径最短的版本
    case keepShortestPath
}

/// 单个重复组的保留与待选决策（强约束：每组永远至少保留 1 个物理实体）。
public struct GroupRetentionDecision: Sendable, Hashable {
    /// 所属重复组 ID（即 `DuplicateGroup.id`）
    public let groupID: String

    /// 被强保留的物理实体 ID（永不为空，且永不在 `selectedForRemovalClusterIDs` 中）
    public let retainedClusterID: FileIdentity

    /// 当前勾选为待清理候选的物理实体 ID 集合（只读标记，本模块不执行删除）
    public let selectedForRemovalClusterIDs: Set<FileIdentity>

    /// 创建组保留决策。
    public init(
        groupID: String,
        retainedClusterID: FileIdentity,
        selectedForRemovalClusterIDs: Set<FileIdentity>
    ) {
        self.groupID = groupID
        self.retainedClusterID = retainedClusterID
        self.selectedForRemovalClusterIDs = selectedForRemovalClusterIDs
    }
}

/// 重复文件保留策略引擎（强制执行「每组至少保留 1 个物理实体」铁律）。
public enum RetentionPolicyEngine {
    /// 根据指定策略从重复组中选择应被强制保留的物理实体。
    /// - Parameters:
    ///   - group: 精确重复文件组。
    ///   - strategy: 保留策略。
    ///   - homeDirectory: 用于展开 `~` 前缀的用户主目录路径。
    /// - Returns: 选中的保留物理实体 `FileIdentity`（若组为空则返回零占位标识，正常组必含 ≥ 2 项）。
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

    /// 为一组重复文件构建初始保留决策（自动选中 1 个主保留项，其余物理实体默认勾选为待清理候选）。
    /// - Parameters:
    ///   - groups: 精确重复文件组列表。
    ///   - strategy: 保留策略。
    ///   - homeDirectory: 用户主目录路径。
    /// - Returns: 以 `group.id` 为键的保留决策字典。
    public static func buildInitialDecisions(
        for groups: [DuplicateGroup],
        strategy: RetentionStrategy,
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path
    ) -> [String: GroupRetentionDecision] {
        var result: [String: GroupRetentionDecision] = [:]
        result.reserveCapacity(groups.count)

        for group in groups {
            let retainedID = selectRetainedCluster(
                in: group,
                strategy: strategy,
                homeDirectory: homeDirectory
            )
            let removalIDs = Set(
                group.clusters
                    .map(\.identity)
                    .filter { $0 != retainedID }
            )
            result[group.id] = GroupRetentionDecision(
                groupID: group.id,
                retainedClusterID: retainedID,
                selectedForRemovalClusterIDs: removalIDs
            )
        }

        return result
    }

    /// 判断是否允许将指定物理实体勾选为待清理（若勾选会导致组内所有实体全部被选中，则强制拒绝）。
    /// - Parameters:
    ///   - clusterID: 目标物理实体 ID。
    ///   - group: 所属重复组。
    ///   - decision: 当前组的保留决策。
    /// - Returns: 若允许切换勾选状态（包括取消已勾选状态，或在至少保留 1 项的前提下勾选）则返回 `true`。
    public static func canToggleRemovalSelection(
        clusterID: FileIdentity,
        in group: DuplicateGroup,
        decision: GroupRetentionDecision
    ) -> Bool {
        // 已勾选的允许取消勾选
        if decision.selectedForRemovalClusterIDs.contains(clusterID) {
            return true
        }
        // 未勾选的只有在组内还存在其他未勾选实体时才允许勾选（保证至少保留 1 项）
        let totalClusters = group.clusters.count
        let afterSelectedCount = decision.selectedForRemovalClusterIDs.count + 1
        return afterSelectedCount < totalClusters
    }

    /// 显式判断「从未勾选状态勾选为待清理」是否合法（用于 UI 禁用最后一个保留项的勾选框）。
    /// - Parameters:
    ///   - clusterID: 目标物理实体 ID。
    ///   - group: 所属重复组。
    ///   - decision: 当前组的保留决策。
    /// - Returns: 若该项当前未被勾选且组内已无其他可保留项，返回 `false`；否则返回 `true`。
    public static func canSelectForRemoval(
        clusterID: FileIdentity,
        in group: DuplicateGroup,
        decision: GroupRetentionDecision
    ) -> Bool {
        if decision.selectedForRemovalClusterIDs.contains(clusterID) {
            return true
        }
        return canToggleRemovalSelection(clusterID: clusterID, in: group, decision: decision)
    }

    /// 切换指定物理实体的待清理勾选状态，严格保证组内始终至少保留 1 个未勾选物理实体。
    /// - Parameters:
    ///   - clusterID: 目标物理实体 ID。
    ///   - group: 所属重复组。
    ///   - currentDecision: 当前组保留决策。
    /// - Returns: 更新后的 `GroupRetentionDecision`；若操作会清空最后 1 个保留项则原样返回。
    public static func toggleRemovalSelection(
        clusterID: FileIdentity,
        in group: DuplicateGroup,
        currentDecision: GroupRetentionDecision
    ) -> GroupRetentionDecision {
        guard group.clusters.contains(where: { $0.identity == clusterID }) else {
            return currentDecision
        }

        var nextSelected = currentDecision.selectedForRemovalClusterIDs
        var nextRetained = currentDecision.retainedClusterID

        if nextSelected.contains(clusterID) {
            // 取消勾选为待清理
            nextSelected.remove(clusterID)
        } else {
            // 尝试勾选为待清理前，校验是否至少还剩 1 个未勾选物理实体
            guard canToggleRemovalSelection(clusterID: clusterID, in: group, decision: currentDecision) else {
                return currentDecision
            }
            nextSelected.insert(clusterID)

            // 如果用户主动勾选了当前主保留项，将主保留徽章安全转移至另一个未勾选物理实体
            if clusterID == nextRetained {
                if let fallbackRetained = group.clusters.first(where: {
                    $0.identity != clusterID && !nextSelected.contains($0.identity)
                }) {
                    nextRetained = fallbackRetained.identity
                } else {
                    // 兜底保护：绝不允许无主保留项
                    return currentDecision
                }
            }
        }

        return GroupRetentionDecision(
            groupID: currentDecision.groupID,
            retainedClusterID: nextRetained,
            selectedForRemovalClusterIDs: nextSelected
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
            // 同优先级下回退到路径更短、再按修改时间最新、再按字典序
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
