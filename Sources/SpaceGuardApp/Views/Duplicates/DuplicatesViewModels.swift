import Foundation
import Observation
import SpaceGuardCore
import SpaceGuardDedupe

/// 界面可选的保留策略选项枚举（映射至 `RetentionStrategy`）。
public enum RetentionStrategyOption: String, Sendable, CaseIterable, Identifiable {
    /// 目录优先级（默认优先建议保留 `~/Projects` 等重要目录）
    case directoryPriority
    /// 建议保留最新修改时间
    case newestModified
    /// 建议保留最早修改时间
    case oldestModified
    /// 建议保留最短路径
    case shortestPath

    public var id: String { rawValue }

    /// 界面展示名称
    public var displayName: String {
        switch self {
        case .directoryPriority:
            return "目录优先级（建议保留项目目录）"
        case .newestModified:
            return "建议保留最新修改"
        case .oldestModified:
            return "建议保留最早修改"
        case .shortestPath:
            return "建议保留最短路径"
        }
    }
}

/// 部分批次只传递可观察的路径，没有保留策略、容量或可释放指标。
struct ObservedDuplicateGroup: Equatable, Identifiable {
    let id: String
    let paths: [String]

    init(_ group: DuplicateGroup) {
        id = group.id
        paths = group.clusters.flatMap(\.paths)
    }
}

enum DuplicatesBatchDisplay: Equatable {
    case idle
    case legacyReport
    case complete
    case partial(groups: [ObservedDuplicateGroup], reasons: Set<DedupeBatchCoverageGap>)
    case budgetExceeded(DedupeBatchBudgetLimit)
    case contentReaderUnavailable
    case cancelled

    var allowsRetentionControls: Bool {
        self == .complete || self == .legacyReport
    }
}

/// 精确重复文件只读分析与保留策略管理 ViewModel（默认不勾选任何待移除项，严禁直接触发任何文件删除）。
@MainActor
@Observable
public final class DuplicatesViewModel {
    /// 最近一次四级流水线分析报告
    public private(set) var report: DedupePipelineReport?

    private(set) var batchDisplay: DuplicatesBatchDisplay

    /// 当前选中的保留策略选项（仅更新建议保留项，绝不自动勾选待移除项）
    public var strategyOption: RetentionStrategyOption {
        didSet {
            if oldValue != strategyOption {
                rebuildSuggestedDecisionsPreservingUserSelection()
            }
        }
    }

    /// 目录优先级列表（用于 `.directoryPriority` 策略）
    public var priorityDirectories: [String] {
        didSet {
            if oldValue != priorityDirectories && strategyOption == .directoryPriority {
                rebuildSuggestedDecisionsPreservingUserSelection()
            }
        }
    }

    /// 各重复组当前的保留建议与用户选择状态（键为 `DuplicateGroup.id`）
    public private(set) var decisions: [String: GroupRetentionDecision] = [:]

    /// 当前展开查看硬链接路径详情的重复组 ID 集合
    public var expandedGroupIDs: Set<String> = []

    /// 触发 PhotoHarbor 静态引导提示的媒体重复组阈值
    public let photoHarborHintThreshold: Int

    /// 用于展开 `~` 前缀的用户主目录
    private let homeDirectory: String

    /// 支持的常见图片/视频扩展名集合（用于判断是否展示 PhotoHarbor 静态上下文提示）
    private static let mediaExtensions: Set<String> = [
        "jpg", "jpeg", "png", "heic", "heif", "webp", "gif", "tiff", "tif", "raw", "dng", "cr2", "nef", "arw",
        "mov", "mp4", "m4v", "avi", "mkv", "hevc"
    ]

    /// 初始化重复文件视图模型。
    /// - Parameters:
    ///   - report: 可选初始流水线报告。
    ///   - strategyOption: 初始保留策略，默认 `.directoryPriority`。
    ///   - priorityDirectories: 目录优先级列表，默认 `["~/Projects", "~/Documents"]`。
    ///   - photoHarborHintThreshold: 触发 PhotoHarbor 静态引导提示的媒体重复组数量阈值，默认 `3`。
    ///   - homeDirectory: 用户主目录路径。
    public init(
        report: DedupePipelineReport? = nil,
        strategyOption: RetentionStrategyOption = .directoryPriority,
        priorityDirectories: [String] = ["~/Projects", "~/Documents"],
        photoHarborHintThreshold: Int = 3,
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path
    ) {
        self.report = report
        self.batchDisplay = report == nil ? .idle : .legacyReport
        self.strategyOption = strategyOption
        self.priorityDirectories = priorityDirectories
        self.photoHarborHintThreshold = max(1, photoHarborHintThreshold)
        self.homeDirectory = homeDirectory

        if let report {
            self.decisions = RetentionPolicyEngine.apply(
                strategy: currentRetentionStrategy,
                to: report.groups,
                homeDirectory: homeDirectory
            )
            self.expandedGroupIDs = Set(report.groups.prefix(5).map(\.id))
        }
    }

    /// 加载新的流水线分析报告并按当前策略生成保留建议（默认不勾选任何待移除项）。
    /// - Parameter report: 四级流水线分析报告。
    public func loadReport(_ report: DedupePipelineReport) {
        applyReport(report, display: .legacyReport)
    }

    /// 组件尚未接生产入口；有界批次是纯展示输入，不会在这里启动分析。
    func applyBatchOutcome(_ outcome: DedupeBatchOutcome) {
        switch outcome {
        case let .complete(report):
            applyReport(report, display: .complete)
        case let .partial(groups, reasons):
            resetReport(display: .partial(groups: groups.map(ObservedDuplicateGroup.init), reasons: reasons))
        case let .budgetExceeded(limit):
            resetReport(display: .budgetExceeded(limit))
        case .contentReaderUnavailable:
            resetReport(display: .contentReaderUnavailable)
        case .cancelled:
            resetReport(display: .cancelled)
        }
    }

    private func resetReport(display: DuplicatesBatchDisplay) {
        report = nil
        expandedGroupIDs = []
        decisions = [:]
        batchDisplay = display
    }

    private func applyReport(_ report: DedupePipelineReport, display: DuplicatesBatchDisplay) {
        self.report = report
        batchDisplay = display
        self.expandedGroupIDs = Set(report.groups.prefix(5).map(\.id))
        self.decisions = RetentionPolicyEngine.apply(
            strategy: currentRetentionStrategy,
            to: report.groups,
            homeDirectory: homeDirectory
        )
    }

    /// 当前生效的 `RetentionStrategy` 策略值。
    public var currentRetentionStrategy: RetentionStrategy {
        switch strategyOption {
        case .directoryPriority:
            return .preferDirectoryPriority(priorityDirectories)
        case .newestModified:
            return .keepNewestModified
        case .oldestModified:
            return .keepOldestModified
        case .shortestPath:
            return .keepShortestPath
        }
    }

    /// 重复文件组列表（只读）。
    public var groups: [DuplicateGroup] {
        report?.groups ?? []
    }

    /// 重复文件组总数。
    public var duplicateGroupCount: Int {
        groups.count
    }

    /// 用户当前手动勾选的待移除独立物理实体总数（按 `HardLinkCluster` 计数，扣除硬链接重复）。
    public var selectedRemovalClusterCount: Int {
        decisions.values.reduce(0) { $0 + $1.selectedRemovalClusterIDs.count }
    }

    /// 用户当前勾选待移除副本对应的已观察物理分配字节（不代表确定可释放量）。
    public var selectedObservedDuplicateAllocatedBytes: Int64 {
        var total: Int64 = 0
        for group in groups {
            guard let decision = decisions[group.id] else {
                continue
            }
            for cluster in group.clusters where decision.selectedRemovalClusterIDs.contains(cluster.identity) {
                total += cluster.allocatedBytes
            }
        }
        return total
    }

    /// 用户当前勾选待移除副本的保守可释放字节；仅当全部勾选项均确认独占且无链外硬链接时返回确定值，否则为 `nil`（未知）。
    public var selectedEstimatedReclaimableBytes: Int64? {
        guard batchDisplay.allowsRetentionControls else { return nil }
        var total: Int64 = 0
        for group in groups {
            guard let decision = decisions[group.id] else {
                continue
            }
            for cluster in group.clusters where decision.selectedRemovalClusterIDs.contains(cluster.identity) {
                guard cluster.isReclaimableKnown else {
                    return nil
                }
                total += cluster.allocatedBytes
            }
        }
        return total
    }

    /// 全报告已观察重复副本分配字节总量（扣除每组至少 1 份主副本，不代表确定可释放量）。
    public var totalObservedDuplicateAllocatedBytes: Int64 {
        report?.totalObservedDuplicateAllocatedBytes ?? 0
    }

    /// 全报告保守预计可释放字节总量；存在未知共享或可能链外硬链接时为 `nil`（未知）。
    public var totalEstimatedReclaimableBytes: Int64? {
        report?.totalEstimatedReclaimableBytes
    }

    /// 格式化后的用户已选副本已观察分配空间文本。
    public var formattedSelectedObservedAllocatedBytes: String {
        ByteCountFormatter.string(fromByteCount: selectedObservedDuplicateAllocatedBytes, countStyle: .file)
    }

    /// 格式化后的全报告已观察冗余分配空间文本。
    public var formattedTotalObservedAllocatedBytes: String {
        ByteCountFormatter.string(fromByteCount: totalObservedDuplicateAllocatedBytes, countStyle: .file)
    }

    /// 格式化后的用户已选保守可释放空间文本；若共享状态或链外硬链接未明则返回“未知”。
    public var formattedSelectedReclaimableBytes: String {
        guard let selectedEstimatedReclaimableBytes else {
            return "未知"
        }
        return ByteCountFormatter.string(fromByteCount: selectedEstimatedReclaimableBytes, countStyle: .file)
    }

    /// 格式化后的全报告保守可释放空间文本；若共享状态或链外硬链接未明则返回“未知”。
    public var formattedTotalReclaimableBytes: String {
        guard let totalEstimatedReclaimableBytes else {
            return "未知"
        }
        return ByteCountFormatter.string(fromByteCount: totalEstimatedReclaimableBytes, countStyle: .file)
    }

    /// 媒体类型（图片/视频）重复组数量。
    public var mediaDuplicateGroupCount: Int {
        groups.filter { group in
            group.clusters.contains { cluster in
                cluster.paths.contains { path in
                    let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
                    return Self.mediaExtensions.contains(ext)
                }
            }
        }.count
    }

    /// 是否应展示 PhotoHarbor 静态上下文引导横幅（只读提示，不直接调用外部应用或删改文件）。
    public var shouldShowPhotoHarborHint: Bool {
        mediaDuplicateGroupCount >= photoHarborHintThreshold
    }

    /// 校验指定物理实体是否允许勾选为待移除（永远保证每组至少保留 1 个物理实体）。
    /// - Parameters:
    ///   - clusterID: 目标物理实体 ID。
    ///   - groupID: 所属重复组 ID。
    /// - Returns: 若允许勾选或取消勾选则返回 `true`；若为组内最后一个未勾选实体则强制返回 `false`。
    public func canSelectForRemoval(clusterID: FileIdentity, in groupID: String) -> Bool {
        guard let group = groups.first(where: { $0.id == groupID }),
              let decision = decisions[groupID] else {
            return false
        }
        return RetentionPolicyEngine.canSelectForRemoval(
            clusterID: clusterID,
            in: group,
            decision: decision
        )
    }

    /// 切换指定物理实体的待移除勾选状态（只读标记，绝不执行删除；若会清空最后 1 个保留项则拒绝）。
    /// - Parameters:
    ///   - clusterID: 目标物理实体 ID。
    ///   - groupID: 所属重复组 ID。
    public func toggleRemovalSelection(clusterID: FileIdentity, in groupID: String) {
        guard let group = groups.first(where: { $0.id == groupID }),
              let currentDecision = decisions[groupID] else {
            return
        }
        decisions[groupID] = RetentionPolicyEngine.toggleRemovalSelection(
            clusterID: clusterID,
            in: group,
            currentDecision: currentDecision
        )
    }

    /// 判断指定物理实体当前是否为策略建议保留项。
    public func isSuggestedRetainedCluster(_ clusterID: FileIdentity, in groupID: String) -> Bool {
        decisions[groupID]?.suggestedRetainedClusterID == clusterID
    }

    /// 判断指定物理实体当前是否已被用户手动勾选为待移除候选。
    public func isSelectedForRemoval(_ clusterID: FileIdentity, in groupID: String) -> Bool {
        decisions[groupID]?.selectedRemovalClusterIDs.contains(clusterID) ?? false
    }

    /// 切换组详情展开状态。
    public func toggleGroupExpanded(_ groupID: String) {
        guard batchDisplay.allowsRetentionControls else { return }
        if expandedGroupIDs.contains(groupID) {
            expandedGroupIDs.remove(groupID)
        } else {
            expandedGroupIDs.insert(groupID)
        }
    }

    private func rebuildSuggestedDecisionsPreservingUserSelection() {
        let fresh = RetentionPolicyEngine.apply(
            strategy: currentRetentionStrategy,
            to: groups,
            homeDirectory: homeDirectory
        )
        var merged: [String: GroupRetentionDecision] = [:]
        merged.reserveCapacity(fresh.count)
        for (groupID, suggestion) in fresh {
            let existingSelected = decisions[groupID]?.selectedRemovalClusterIDs ?? []
            merged[groupID] = GroupRetentionDecision(
                groupID: groupID,
                suggestedRetainedClusterID: suggestion.suggestedRetainedClusterID,
                selectedRemovalClusterIDs: existingSelected
            )
        }
        decisions = merged
    }
}
