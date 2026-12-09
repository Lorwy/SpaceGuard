import Observation
import SwiftUI

/// 只读总览仪表盘视图（四口径容量拆解、覆盖率缺口、近期暴涨 Top 5 与只读跳转引导）。
public struct OverviewDashboardView<SupplementaryHeader: View>: View {
    @Bindable private var viewModel: OverviewDashboardViewModel
    private let presentation: InsightPresentation
    private let supplementaryHeader: SupplementaryHeader

    /// 创建带附加顶部区域的只读总览仪表盘视图。
    public init(
        viewModel: OverviewDashboardViewModel,
        presentation: InsightPresentation = .scan,
        @ViewBuilder supplementaryHeader: () -> SupplementaryHeader
    ) {
        self.viewModel = viewModel
        self.presentation = presentation
        self.supplementaryHeader = supplementaryHeader()
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                supplementaryHeader
                headerSection
                capacitySection
                coverageSection
                topGrowthSection
                navigationGuideSection
            }
            .padding(20)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var headerSection: some View {
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                if presentation == .example {
                    Text("只读总览指标（示例数据 · 未扫描本机磁盘）")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)
                } else {
                    Text("SpaceGuard 总览仪表盘")
                        .font(.title2.bold())
                    Text("只读磁盘洞察：先看清口径与权限缺口，再前往对应视图预览（不提供一键清理）。")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            Label(presentation == .example ? "示例只读" : "只读模式", systemImage: "lock.shield")
                .font(.caption.bold())
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Color.accentColor.opacity(0.12), in: Capsule())
        }
    }

    private var capacitySection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("四口径容量拆解")
                .font(.headline)

            if let capacity = viewModel.capacityBreakdown {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 180), spacing: 12)], spacing: 12) {
                    metricCard(
                        title: "逻辑大小 (Logical)",
                        value: capacity.formattedLogicalBytes,
                        hint: "文件字节长度总和"
                    )
                    metricCard(
                        title: "物理块占用 (Allocated)",
                        value: capacity.formattedAllocatedBytes,
                        hint: "已按硬链接去重"
                    )
                    metricCard(
                        title: "预计可释放 (Estimated)",
                        value: capacity.formattedEstimatedReclaimableBytes,
                        hint: capacity.estimatedReclaimableBytes == nil ? "含共享块或未知项，保守标注未知" : "保守扣除共享块后估算"
                    )
                    metricCard(
                        title: "实测已释放 (Actual Freed)",
                        value: capacity.formattedActualFreedBytes,
                        hint: "仅由删除事务前后卷差值写入"
                    )
                }
            } else {
                placeholderBanner(
                    presentation == .example
                        ? "当前为示例空数据场景（无合成快照），未读取本机扫描结果。"
                        : "尚未执行扫描，暂无四口径容量统计。"
                )
            }
        }
    }

    private var coverageSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(presentation == .example ? "扫描覆盖率与权限缺口（示例数据）" : "扫描覆盖率与权限缺口")
                .font(.headline)

            if let coverage = viewModel.coverageSummary {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Image(systemName: coverage.isCompleteCoverage ? "checkmark.seal.fill" : "exclamationmark.shield.fill")
                            .foregroundStyle(coverage.isCompleteCoverage ? .green : .orange)
                        Text(coverage.honestCoverageLabel)
                            .font(.subheadline.bold())
                    }

                    HStack(spacing: 16) {
                        Text("\(presentation == .example ? "示例条目数" : "已扫描条目")：\(coverage.scannedCount)")
                        Text("权限缺口：\(coverage.inaccessibleCount)")
                        Text("跳过云占位目录：\(coverage.datalessSkippedCount)")
                        Text("未跨越卷边界：\(coverage.volumeBoundaryCount)")
                    }
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
            } else {
                placeholderBanner(
                    presentation == .example
                        ? "当前为示例空数据场景（无覆盖摘要），未探测本机权限。"
                        : "尚未执行扫描，覆盖率与权限缺口待探测。"
                )
            }
        }
    }

    private var topGrowthSection: some View {
        let report = viewModel.topGrowthReport
        let topEntries = viewModel.topGrowthEntries

        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("近期暴涨 Top 5 目录（\(viewModel.topGrowthWindow.displayTitle)）")
                    .font(.headline)
                Spacer()
                Picker("对比窗口", selection: $viewModel.topGrowthWindow) {
                    ForEach(GrowthTimeWindow.allCases) { window in
                        Text(window.shortLabel).tag(window)
                    }
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 220)
            }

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
                VStack(alignment: .leading, spacing: 4) {
                    Text("当前无法安全对比历史增长：")
                        .font(.subheadline.bold())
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
            } else if topEntries.isEmpty {
                placeholderBanner("所选时间窗口内暂无净增长超过 0 的暴涨目录。")
            } else {
                VStack(spacing: 8) {
                    ForEach(Array(topEntries.enumerated()), id: \.element.id) { index, entry in
                        HStack {
                            Text("#\(index + 1)")
                                .font(.caption.monospacedDigit().bold())
                                .foregroundStyle(.secondary)
                                .frame(width: 28, alignment: .leading)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(entry.displayName)
                                    .font(.subheadline.bold())
                                Text(entry.path)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            Spacer()
                            Text(GrowthDiffViewModel.formatDeltaBytes(entry.deltaBytes))
                                .font(.subheadline.monospacedDigit().bold())
                                .foregroundStyle(.red)
                        }
                        .padding(10)
                        .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
                    }
                }
            }
        }
    }

    private var navigationGuideSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("只读引导（预览优先）")
                .font(.headline)
            HStack(spacing: 12) {
                ForEach(OverviewGuideDestination.allCases) { destination in
                    Button(destination.actionTitle) {
                        viewModel.navigate(to: destination)
                    }
                    .buttonStyle(.bordered)
                }
            }
        }
    }

    private func metricCard(title: String, value: String, hint: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.title3.monospacedDigit().bold())
            Text(hint)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
    }

    private func placeholderBanner(_ message: String) -> some View {
        Text(message)
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
    }
}

public extension OverviewDashboardView where SupplementaryHeader == EmptyView {
    /// 创建标准只读总览仪表盘视图（无附加顶部区域）。
    init(
        viewModel: OverviewDashboardViewModel,
        presentation: InsightPresentation = .scan
    ) {
        self.init(viewModel: viewModel, presentation: presentation) {
            EmptyView()
        }
    }
}
