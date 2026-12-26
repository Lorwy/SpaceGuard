import Foundation
import SpaceGuardCore
import SpaceGuardDedupe
import SwiftUI

/// 精确重复文件识别与保留策略界面（纯只读展示与策略勾选，默认不勾选任何待移除项，严禁直接执行任何文件删除）。
public struct DuplicatesView: View {
    @Bindable private var viewModel: DuplicatesViewModel
    private let isEnglish: Bool

    /// 创建精确重复文件界面。
    /// - Parameter viewModel: 精确重复文件视图模型。
    public init(viewModel: DuplicatesViewModel) {
        self.init(viewModel: viewModel, isEnglish: false)
    }

    init(viewModel: DuplicatesViewModel, isEnglish: Bool) {
        self.viewModel = viewModel
        self.isEnglish = isEnglish
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if showsFullReportControls {
                if let legacyCoverageNotice {
                    Label(legacyCoverageNotice, systemImage: "exclamationmark.circle")
                        .font(.callout.weight(.semibold))
                }
                headerSection
                if viewModel.shouldShowPhotoHarborHint { photoHarborStaticBanner }
                if viewModel.groups.isEmpty { emptyStateView } else { groupsListView }
            } else {
                coverageOnly
            }
        }
        .padding(16)
    }

    var showsFullReportControls: Bool {
        viewModel.batchDisplay == .complete || (viewModel.batchDisplay == .legacyReport && !viewModel.groups.isEmpty)
    }

    /// 同一个文本投影用于实际组件和离屏测试，不从组数量推断完成。
    var coverageTitle: String? {
        switch viewModel.batchDisplay {
        case .idle: word("尚未分析", "Analysis has not started")
        case .legacyReport:
            viewModel.groups.isEmpty ? word("没有已报告的重复组", "No duplicate groups were reported") : nil
        case .complete:
            viewModel.groups.isEmpty ? word("本次完整批次没有重复文件组", "No duplicate groups in this completed batch") : nil
        case .partial: word("仅部分覆盖，完整结果未知", "Coverage is partial; the complete result is unknown")
        case .budgetExceeded(.candidateCount): word("候选数量超出本次预算", "Candidate count exceeds the batch budget")
        case .budgetExceeded(.logicalBytes): word("文件大小合计超出本次预算", "Total candidate size exceeds the batch budget")
        case .contentReaderUnavailable: word("没有可用的授权读取能力", "Authorized reading is unavailable")
        case .cancelled: word("本次分析已取消", "Analysis cancelled")
        }
    }

    /// 旧报告无覆盖凭证；有已报告的分组也不等于本次完整分析。
    var legacyCoverageNotice: String? {
        guard viewModel.batchDisplay == .legacyReport else { return nil }
        return word("旧报告未提供完整范围证据。", "This legacy report does not establish complete coverage.")
    }

    private var coverageOnly: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let coverageTitle { Text(coverageTitle).font(.title3.bold()) }
            switch viewModel.batchDisplay {
            case .idle:
                Text(word("还没有完成的结果。", "There is no completed result yet."))
            case let .partial(groups, reasons):
                Text(word("仅列已确认的组，不代表全部重复文件。", "Only confirmed groups are listed. This is not a complete result."))
                if reasons.contains(.upstreamIncompleteOrUnverified) {
                    Text(word("输入范围未完整验证。", "The input coverage was not verified as complete."))
                }
                if reasons.contains(.invalidCandidateFacts) || reasons.contains(.candidatesNotVerified) {
                    Text(word("部分候选缺少可核验证据。", "Some candidates lack verified evidence."))
                }
                if !groups.isEmpty {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 12) {
                            ForEach(groups) { group in
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(word("已确认的一组", "Confirmed group")).font(.subheadline.bold())
                                    ForEach(Array(group.paths.enumerated()), id: \.offset) { _, path in
                                        Text(path).font(.callout.monospaced()).textSelection(.enabled)
                                    }
                                }
                            }
                        }
                    }
                }
            case .budgetExceeded:
                Text(word("本次没有读取或确认任何候选。", "No candidates were read or confirmed in this batch."))
            case .contentReaderUnavailable:
                Text(word("未读取文件内容，不能判断是否有重复。", "No file contents were read, so duplicates could not be determined."))
            case .cancelled:
                Text(word("没有保留未完成的结果。", "Incomplete results were discarded."))
            case .legacyReport:
                if let legacyCoverageNotice { Text(legacyCoverageNotice) }
            case .complete:
                EmptyView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func word(_ chinese: String, _ english: String) -> String { isEnglish ? english : chinese }

    // MARK: - 顶部只读统计与保留策略栏

    private var headerSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 16) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(word("精确重复文件分析（只读模式）", "Exact duplicate analysis (read only)"))
                        .font(.title3.weight(.semibold))
                    Text(word("默认不勾选待移除项，每组至少保留一个实体。", "Nothing is selected by default. Keep at least one physical copy per group."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Picker(word("建议保留策略", "Suggested retention policy"), selection: $viewModel.strategyOption) {
                    ForEach(RetentionStrategyOption.allCases) { option in
                        Text(strategyLabel(option)).tag(option)
                    }
                }
                .pickerStyle(.menu)
                .frame(maxWidth: 280)
            }

            HStack(spacing: 16) {
                metricCard(
                    title: word("精确重复组", "Exact duplicate groups"),
                    value: "\(viewModel.duplicateGroupCount)",
                    subtitle: word("硬链接已自动消重", "Hard links counted once")
                )
                metricCard(
                    title: word("已观察冗余分配", "Observed duplicate allocation"),
                    value: viewModel.formattedTotalObservedAllocatedBytes,
                    subtitle: word("已选副本分配 ", "Selected allocation: ") + viewModel.formattedSelectedObservedAllocatedBytes
                )
                metricCard(
                    title: word("已选待移除副本", "Copies marked for removal"),
                    value: "\(viewModel.selectedRemovalClusterCount)",
                    subtitle: word("仅记录方案，默认不勾选", "Plan only; none selected by default")
                )
                metricCard(
                    title: word("保守预计可释放", "Estimated reclaimable"),
                    value: viewModel.selectedEstimatedReclaimableBytes == nil ? word("未知", "Unknown") : viewModel.formattedSelectedReclaimableBytes,
                    subtitle: word("全组保守上限 ", "Conservative total: ") + (viewModel.totalEstimatedReclaimableBytes == nil ? word("未知", "Unknown") : viewModel.formattedTotalReclaimableBytes)
                )
            }
        }
    }

    private func strategyLabel(_ option: RetentionStrategyOption) -> String {
        guard isEnglish else { return option.displayName }
        return switch option {
        case .directoryPriority: "Prefer priority folders"
        case .newestModified: "Prefer most recently modified"
        case .oldestModified: "Prefer earliest modified"
        case .shortestPath: "Prefer shortest path"
        }
    }

    private func metricCard(title: String, value: String, subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.headline)
            Text(subtitle)
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
    }

    // MARK: - PhotoHarbor 静态上下文引导横幅（不触发外链或删改）

    private var photoHarborStaticBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "photo.on.rectangle.angled")
                .font(.title3)
                .foregroundStyle(.blue)
            Text(word("可在 PhotoHarbor 整理相似媒体；此提示不会打开应用或删改文件。", "PhotoHarbor can organize similar media. This hint does not open the app or modify files."))
                .font(.callout)
                .foregroundStyle(.primary)
            Spacer()
        }
        .padding(12)
        .background(Color.blue.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(Color.blue.opacity(0.25), lineWidth: 1)
        )
    }

    // MARK: - 空状态

    private var emptyStateView: some View {
        VStack(spacing: 8) {
            Image(systemName: "checkmark.seal")
                .font(.largeTitle)
                .foregroundStyle(.secondary)
            if let coverageTitle { Text(coverageTitle).font(.headline) }
            Text(word("结论仅适用于这次核验范围，不代表整卷。", "This result applies only to the verified batch, not the entire volume."))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(32)
    }

    // MARK: - 重复组列表

    private var groupsListView: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                ForEach(viewModel.groups) { group in
                    DuplicateGroupCard(
                        group: group,
                        viewModel: viewModel, isEnglish: isEnglish
                    )
                }
            }
        }
    }
}

/// 单个精确重复文件组卡片。
private struct DuplicateGroupCard: View {
    let group: DuplicateGroup
    let viewModel: DuplicatesViewModel
    let isEnglish: Bool

    private func word(_ chinese: String, _ english: String) -> String { isEnglish ? english : chinese }

    private var isExpanded: Bool {
        viewModel.expandedGroupIDs.contains(group.id)
    }

    private var reclaimableLabel: String {
        guard let reclaimable = group.estimatedReclaimableBytes else {
            return word("可释放 未知", "Reclaimable: Unknown")
        }
        return word("可释放 ", "Reclaimable: ") + ByteCountFormatter.string(fromByteCount: reclaimable, countStyle: .file)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                viewModel.toggleGroupExpanded(group.id)
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(URL(fileURLWithPath: group.clusters.first?.primaryPath ?? "").lastPathComponent)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                        Text("SHA-256: \(String(group.sha256Hex.prefix(16)))… · "
                             + word("单文件 ", "Per file: ") + ByteCountFormatter.string(fromByteCount: group.logicalBytes, countStyle: .file)
                             + " · " + word("已观察冗余 ", "Observed duplicate allocation: ")
                             + ByteCountFormatter.string(fromByteCount: group.observedDuplicateAllocatedBytes, countStyle: .file))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text("\(group.clusters.count)" + word(" 个物理实体", " physical copies"))
                        .font(.caption)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.secondary.opacity(0.12), in: Capsule())
                    Text(reclaimableLabel)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(group.estimatedReclaimableBytes == nil ? Color.secondary : Color.orange)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isExpanded {
                Divider()
                ForEach(group.clusters) { cluster in
                    clusterRow(cluster)
                }
            }
        }
        .padding(12)
        .background(Color.secondary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(Color.secondary.opacity(0.16), lineWidth: 1)
        )
    }

    private func clusterRow(_ cluster: HardLinkCluster) -> some View {
        let isSuggestedRetained = viewModel.isSuggestedRetainedCluster(cluster.identity, in: group.id)
        let isSelected = viewModel.isSelectedForRemoval(cluster.identity, in: group.id)
        let canToggle = viewModel.canSelectForRemoval(clusterID: cluster.identity, in: group.id)

        return HStack(alignment: .top, spacing: 10) {
            Toggle(
                isOn: Binding(
                    get: { isSelected },
                    set: { _ in
                        viewModel.toggleRemovalSelection(clusterID: cluster.identity, in: group.id)
                    }
                )
            ) {
                EmptyView()
            }
            .toggleStyle(.checkbox)
            .disabled(!canToggle)
            .help(canToggle
                ? word("标记为待移除候选（仅记录方案，不直接删除）", "Mark as a removal candidate without deleting it")
                : word("每组至少保留 1 个物理实体", "Keep at least one physical copy"))

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(cluster.primaryPath)
                        .font(.callout)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    if isSuggestedRetained {
                        Text(word("建议保留", "Suggested to keep"))
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.green)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.green.opacity(0.14), in: Capsule())
                    }

                    if !cluster.isReclaimableKnown {
                        Text(word("共享/链外未明", "Sharing or other links unknown"))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.secondary.opacity(0.12), in: Capsule())
                    }

                    if cluster.paths.count > 1 {
                        Text("\(cluster.paths.count)" + word(" 个硬链接", " hard links"))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.secondary.opacity(0.12), in: Capsule())
                    }
                }

                if cluster.paths.count > 1 {
                    ForEach(cluster.paths, id: \.self) { linkPath in
                        Text("↳ \(linkPath)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
            }

            Spacer()

            if let modifiedAt = cluster.modifiedAt {
                Text(modifiedAt.formatted(date: .abbreviated, time: .shortened))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.vertical, 4)
    }
}
