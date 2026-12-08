import Foundation
import SpaceGuardCore
import SpaceGuardDedupe
import SwiftUI

/// 精确重复文件识别与保留策略界面（纯只读展示与策略勾选，默认不勾选任何待移除项，严禁直接执行任何文件删除）。
public struct DuplicatesView: View {
    @Bindable private var viewModel: DuplicatesViewModel

    /// 创建精确重复文件界面。
    /// - Parameter viewModel: 精确重复文件视图模型。
    public init(viewModel: DuplicatesViewModel) {
        self.viewModel = viewModel
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            headerSection

            if viewModel.shouldShowPhotoHarborHint {
                photoHarborStaticBanner
            }

            if viewModel.groups.isEmpty {
                emptyStateView
            } else {
                groupsListView
            }
        }
        .padding(16)
    }

    // MARK: - 顶部只读统计与保留策略栏

    private var headerSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 16) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("精确重复文件分析（只读模式）")
                        .font(.title3.weight(.semibold))
                    Text("已通过大小分桶、硬链接消重、首尾预哈希与完整 SHA-256 四级校验；默认不勾选任何待移除项，每组至少保留 1 份物理实体。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Picker("建议保留策略", selection: $viewModel.strategyOption) {
                    ForEach(RetentionStrategyOption.allCases) { option in
                        Text(option.displayName).tag(option)
                    }
                }
                .pickerStyle(.menu)
                .frame(maxWidth: 280)
            }

            HStack(spacing: 16) {
                metricCard(
                    title: "精确重复组",
                    value: "\(viewModel.duplicateGroupCount) 组",
                    subtitle: "硬链接已自动消重"
                )
                metricCard(
                    title: "已观察冗余分配",
                    value: viewModel.formattedTotalObservedAllocatedBytes,
                    subtitle: "已选副本分配 \(viewModel.formattedSelectedObservedAllocatedBytes)"
                )
                metricCard(
                    title: "已选待移除副本",
                    value: "\(viewModel.selectedRemovalClusterCount) 个物理实体",
                    subtitle: "仅记录方案，默认不勾选"
                )
                metricCard(
                    title: "保守预计可释放",
                    value: viewModel.formattedSelectedReclaimableBytes,
                    subtitle: "全组保守上限 \(viewModel.formattedTotalReclaimableBytes)"
                )
            }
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
            Text("发现大量相似/重复媒体？可前往 PhotoHarbor 进行视觉相似整理（只读提示，不直接删改）")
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
            Text("暂无精确重复文件组")
                .font(.headline)
            Text("请先注入已授权读取器并运行四级去重流水线；同一物理文件的多个硬链接不会误报为重复。")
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
                        viewModel: viewModel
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

    private var isExpanded: Bool {
        viewModel.expandedGroupIDs.contains(group.id)
    }

    private var reclaimableLabel: String {
        guard let reclaimable = group.estimatedReclaimableBytes else {
            return "可释放 未知"
        }
        return "可释放 \(ByteCountFormatter.string(fromByteCount: reclaimable, countStyle: .file))"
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
                        Text("SHA-256: \(String(group.sha256Hex.prefix(16)))… · 单文件 \(ByteCountFormatter.string(fromByteCount: group.logicalBytes, countStyle: .file)) · 已观察冗余 \(ByteCountFormatter.string(fromByteCount: group.observedDuplicateAllocatedBytes, countStyle: .file))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text("\(group.clusters.count) 个物理实体")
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
            .help(canToggle ? "标记为待移除候选（仅记录方案，不直接删除）" : "每组至少保留 1 个物理实体，不可全部勾选")

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(cluster.primaryPath)
                        .font(.callout)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    if isSuggestedRetained {
                        Text("建议保留")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.green)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.green.opacity(0.14), in: Capsule())
                    }

                    if !cluster.isReclaimableKnown {
                        Text("共享/链外未明")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.secondary.opacity(0.12), in: Capsule())
                    }

                    if cluster.paths.count > 1 {
                        Text("\(cluster.paths.count) 个硬链接")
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
