import Observation
import SpaceGuardCore
import SwiftUI

/// 增长追踪视图分栏。
public enum GrowthDiffTab: String, CaseIterable, Identifiable, Sendable {
    /// 目录快照暴涨排行
    case directoryDiff
    /// 近期新增文件（三时间口径）
    case recentAdditions

    public var id: String { rawValue }

    /// 分栏标题
    public var title: String {
        switch self {
        case .directoryDiff:
            return "目录暴涨排行"
        case .recentAdditions:
            return "近期新增文件"
        }
    }
}

/// 历史目录快照 Diff 与近期新增文件只读状态控制器。
@MainActor
@Observable
public final class GrowthDiffViewModel {
    /// 当前选中的对比时间窗口
    public var selectedWindow: GrowthTimeWindow = .twentyFourHours

    /// 当前选中的分栏
    public var selectedTab: GrowthDiffTab = .directoryDiff

    /// 历史目录快照批次列表
    public private(set) var historicalBatches: [SnapshotBatch]

    /// 当前最新目录快照批次
    public private(set) var currentBatch: SnapshotBatch?

    /// 近期新增文件原始列表
    public private(set) var recentItems: [RecentAdditionItem]

    /// 分类参考时刻
    public private(set) var referenceDate: Date

    private let diffEngine: SnapshotDiffEngine
    private let classifier: RecentAdditionsClassifier

    /// 创建增长追踪视图模型。
    public init(
        historicalBatches: [SnapshotBatch] = [],
        currentBatch: SnapshotBatch? = nil,
        recentItems: [RecentAdditionItem] = [],
        selectedWindow: GrowthTimeWindow = .twentyFourHours,
        referenceDate: Date = Date(),
        diffEngine: SnapshotDiffEngine = SnapshotDiffEngine(),
        classifier: RecentAdditionsClassifier = RecentAdditionsClassifier()
    ) {
        self.historicalBatches = historicalBatches
        self.currentBatch = currentBatch
        self.recentItems = recentItems
        self.selectedWindow = selectedWindow
        self.referenceDate = referenceDate
        self.diffEngine = diffEngine
        self.classifier = classifier
    }

    /// 替换快照与近期新增数据源。
    public func updateData(
        historicalBatches: [SnapshotBatch],
        currentBatch: SnapshotBatch?,
        recentItems: [RecentAdditionItem],
        referenceDate: Date = Date()
    ) {
        self.historicalBatches = historicalBatches
        self.currentBatch = currentBatch
        self.recentItems = recentItems
        self.referenceDate = referenceDate
    }

    /// 基于当前时间窗口计算的目录快照 Diff 报告。
    public var diffReport: SnapshotDiffReport {
        diffEngine.compare(
            batches: historicalBatches,
            current: currentBatch,
            window: selectedWindow
        )
    }

    /// 按时间边界分组后的近期新增文件切片。
    public var recentSections: [RecentAdditionSection] {
        classifier.groupItems(recentItems, relativeTo: referenceDate)
    }

    /// 格式化字节数为可读字符串。
    nonisolated public static func formatBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    /// 格式化带正负号的净增长字节数；未知时返回 `"未知"`。
    nonisolated public static func formatDeltaBytes(_ delta: Int64?) -> String {
        guard let delta else {
            return "未知"
        }
        if delta > 0 {
            return "+\(formatBytes(delta))"
        }
        if delta < 0 {
            return "-\(formatBytes(-delta))"
        }
        return "0 B"
    }
}

/// 历史目录快照 Diff 与近期新增文件只读视图。
public struct GrowthDiffView: View {
    @Bindable private var viewModel: GrowthDiffViewModel
    private let presentation: InsightPresentation

    /// 创建增长追踪视图。
    public init(
        viewModel: GrowthDiffViewModel,
        presentation: InsightPresentation = .scan
    ) {
        self.viewModel = viewModel
        self.presentation = presentation
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            headerBar

            switch viewModel.selectedTab {
            case .directoryDiff:
                directoryDiffSection
            case .recentAdditions:
                recentAdditionsSection
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var headerBar: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                if presentation == .example {
                    Text("只读快照对比（示例数据 · 未读取本机账本）")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)
                } else {
                    Text("增长追踪与近期新增")
                        .font(.title2.bold())
                    Text("只读快照对比与三时间口径洞察，不执行任何直接删除。")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }

            Spacer()

            Picker("视图分栏", selection: $viewModel.selectedTab) {
                ForEach(GrowthDiffTab.allCases) { tab in
                    Text(tab.title).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .frame(maxWidth: 260)

            if viewModel.selectedTab == .directoryDiff {
                Picker("时间窗口", selection: $viewModel.selectedWindow) {
                    ForEach(GrowthTimeWindow.allCases) { window in
                        Text(window.shortLabel).tag(window)
                    }
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 220)
            }
        }
    }

    private var directoryDiffSection: some View {
        let report = viewModel.diffReport
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                Text(report.actualSpanDescription)
                    .font(.caption)
                    .foregroundStyle(report.isStaleBaselineForWindow ? .orange : .secondary)
                Spacer()
                Text("全局净增长（经核验根总量）：\(GrowthDiffViewModel.formatDeltaBytes(report.totalNetDeltaBytes))")
                    .font(.caption.monospacedDigit().bold())
                    .foregroundStyle(report.totalNetDeltaBytes == nil ? .orange : .primary)
            }

            if case let .incomparable(reasons) = report.comparability {
                incomparableBanner(reasons: reasons)
            }

            if report.entries.isEmpty {
                emptyStateCard(
                    title: presentation == .example ? "示例空数据：暂无目录变化记录" : "暂无可展示的目录变化记录",
                    subtitle: presentation == .example
                        ? "当前处于空数据示例场景，未读取本机历史快照；可切换回「标准示例」查看对比结果。"
                        : "请先完成至少两次同卷同根目录的完整扫描，以生成可比对的历史快照。"
                )
            } else {
                List(report.entries) { entry in
                    diffRow(entry)
                }
                .listStyle(.inset)
            }
        }
    }

    private func incomparableBanner(reasons: [SnapshotIncomparabilityReason]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("快照不可比：已拦截潜在误报", systemImage: "exclamationmark.triangle.fill")
                .font(.headline)
                .foregroundStyle(.orange)
            ForEach(Array(reasons.enumerated()), id: \.offset) { _, reason in
                Text("• \(reason.localizedReasonText)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 10))
    }

    private func diffRow(_ entry: DirectoryDiffEntry) -> some View {
        HStack(spacing: 12) {
            statusBadge(for: entry.status)

            VStack(alignment: .leading, spacing: 2) {
                Text(entry.displayName)
                    .font(.headline)
                Text(entry.path)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let note = entry.note {
                    Text(note)
                        .font(.caption2)
                        .foregroundStyle(.orange)
                }
            }

            Spacer()

            VStack(alignment: .trailing, spacing: 2) {
                Text(GrowthDiffViewModel.formatDeltaBytes(entry.deltaBytes))
                    .font(.body.monospacedDigit().bold())
                    .foregroundStyle(deltaColor(for: entry.status))
                Text(sizeTransitionText(entry))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
    }

    private func sizeTransitionText(_ entry: DirectoryDiffEntry) -> String {
        let baseText = entry.baselineBytes.map(GrowthDiffViewModel.formatBytes) ?? "—"
        let currText = entry.currentBytes.map(GrowthDiffViewModel.formatBytes) ?? "未知"
        return "\(baseText) → \(currText)"
    }

    private func statusBadge(for status: DirectoryGrowthStatus) -> some View {
        Text(status.badgeTitle)
            .font(.caption.bold())
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(badgeColor(for: status).opacity(0.15), in: Capsule())
            .foregroundStyle(badgeColor(for: status))
    }

    private func badgeColor(for status: DirectoryGrowthStatus) -> Color {
        switch status {
        case .added: return .blue
        case .expanded: return .red
        case .shrunk: return .green
        case .removed: return .secondary
        case .unknown: return .orange
        }
    }

    private func deltaColor(for status: DirectoryGrowthStatus) -> Color {
        switch status {
        case .added, .expanded: return .red
        case .shrunk: return .green
        case .removed: return .secondary
        case .unknown: return .orange
        }
    }

    private var recentAdditionsSection: some View {
        let sections = viewModel.recentSections
        return VStack(alignment: .leading, spacing: 12) {
            Text("时间口径严格分离：首次观测 (firstSeenAt) / 创建时间 (birthtime) / 添加时间 (kMDItemDateAdded)，缺失元数据统一显示 “—”。注：单轮扫盘的首次观测仅代表当次扫描，接入持久历史账本前不冒充历史首次见到。")
                .font(.caption)
                .foregroundStyle(.secondary)

            if sections.isEmpty {
                emptyStateCard(
                    title: presentation == .example ? "示例空数据：暂无近期新增文件记录" : "近 30 天内暂无新增文件记录",
                    subtitle: presentation == .example
                        ? "当前示例场景无近期新增记录，未扫描本机磁盘或读取真实历史账本。"
                        : "完成扫盘后，此处将按时间边界展示新发现的文件并区分早期 birthtime 产物。"
                )
            } else {
                List {
                    ForEach(sections) { section in
                        Section {
                            ForEach(section.items) { item in
                                recentItemRow(item)
                            }
                        } header: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("\(section.group.title)（\(section.items.count) 项 · \(GrowthDiffViewModel.formatBytes(section.totalAllocatedBytes))）")
                                    .font(.subheadline.bold())
                                Text(section.group.boundaryDescription)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .listStyle(.inset)
            }
        }
    }

    private func recentItemRow(_ item: RecentAdditionItem) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(item.name)
                    .font(.headline)
                Spacer()
                Text(GrowthDiffViewModel.formatBytes(item.allocatedBytes))
                    .font(.body.monospacedDigit().bold())
            }

            Text(item.path)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)

            HStack(spacing: 16) {
                Text("首次观测：\(item.formattedFirstSeen())")
                Text("创建时间：\(item.formattedCreatedAt())")
                Text("添加时间：\(item.formattedDateAddedAt())")
            }
            .font(.caption2.monospacedDigit())
            .foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
    }

    private func emptyStateCard(title: String, subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.headline)
            Text(subtitle)
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
    }
}
