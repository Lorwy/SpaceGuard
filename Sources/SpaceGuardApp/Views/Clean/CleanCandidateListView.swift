import SwiftUI
import SpaceGuardCore
import SpaceGuardRules

/// 候选清理主视图：展示 OTA 规则版本与回滚入口、规则类别筛选、风险/禁选说明及 `#22` 工程发现区块。
public struct CleanCandidateListView: View {
    @Bindable private var viewModel: CleanViewModel
    private let onPrepareTransaction: (OperationManifest) -> Void

    public init(
        viewModel: CleanViewModel,
        onPrepareTransaction: @escaping (OperationManifest) -> Void = { _ in }
    ) {
        self.viewModel = viewModel
        self.onPrepareTransaction = onPrepareTransaction
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                otaBanner
                filterToolbar
                candidateListSection
                devDiscoverySection
                footerBar
            }
            .padding(20)
        }
    }

    private var otaBanner: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                Label("规则策略版本：\(viewModel.otaStatus.displayVersionText)", systemImage: "shield.checkered")
                    .font(.headline)

                Text(viewModel.otaStatus.isAutomaticCheckEnabled ? "自动检查：已开启" : "自动检查：已关闭")
                    .font(.caption)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.secondary.opacity(0.14), in: Capsule())

                Spacer()

                if viewModel.otaStatus.isPausedForRecovery {
                    Text("档案异常已锁定")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.red.opacity(0.15), in: Capsule())
                }

                if viewModel.otaStatus.supportsManualSync {
                    Button("检查规则更新") {
                        Task {
                            await viewModel.checkForOTAUpdatesManually()
                        }
                    }
                    .disabled(!viewModel.canCheckForOTAUpdates)
                }

                Button("回滚上一版") {
                    Task {
                        await viewModel.rollbackOTAToPrevious()
                    }
                }
                .disabled(viewModel.isPerformingOTAOperation || viewModel.otaStatus.isPausedForRecovery)

                if !viewModel.otaStatus.rollbackVersions.isEmpty {
                    Menu("指定版本回滚") {
                        ForEach(viewModel.otaStatus.rollbackVersions.reversed(), id: \.self) { version in
                            Button(version) {
                                Task {
                                    await viewModel.rollbackOTA(to: version)
                                }
                            }
                        }
                    }
                    .disabled(viewModel.isPerformingOTAOperation || viewModel.otaStatus.isPausedForRecovery)
                }
            }

            if viewModel.otaStatus.isPausedForRecovery {
                VStack(alignment: .leading, spacing: 6) {
                    if let lockReason = viewModel.otaStatus.lockReason, !lockReason.isEmpty {
                        Text("锁定原因：\(lockReason)")
                            .font(.caption)
                            .foregroundStyle(.red)
                    }

                    if viewModel.trustedRecoveryWatermark == nil {
                        Text("缺少可信防倒退水位线，禁止重置损坏档案")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    } else if viewModel.isConfirmingOTARecovery {
                        HStack(spacing: 10) {
                            Button("确认备份损坏档案并恢复基线") {
                                Task {
                                    await viewModel.recoverLockedOTAArchiveToBaseline()
                                }
                            }
                            .disabled(viewModel.isPerformingOTAOperation)

                            Button("取消") {
                                viewModel.cancelLockedOTARecoveryConfirmation()
                            }
                            .disabled(viewModel.isPerformingOTAOperation)
                        }
                    } else {
                        Button("恢复至内置基线") {
                            viewModel.requestLockedOTARecoveryConfirmation()
                        }
                        .disabled(!viewModel.canRecoverLockedOTAArchive)
                    }
                }
            }

            if let summary = viewModel.otaStatus.lastSyncOutcomeSummary, !summary.isEmpty {
                Text(summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if let errorMessage = viewModel.lastErrorMessage {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
        .padding(14)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 12))
    }

    private var filterToolbar: some View {
        HStack(spacing: 12) {
            Picker("规则类别", selection: $viewModel.selectedCategory) {
                Text("全部类别").tag(CleanCandidateCategory?.none)
                ForEach(CleanCandidateCategory.allCases) { category in
                    Text(category.displayName).tag(CleanCandidateCategory?.some(category))
                }
            }
            .pickerStyle(.segmented)

            Button("默认安全勾选") {
                viewModel.applyDefaultSelections()
            }

            Button("全部取消") {
                viewModel.clearAllSelections()
            }
        }
    }

    private var candidateListSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("清理候选清单（共 \(viewModel.filteredItems.count) 项）")
                .font(.headline)

            if viewModel.filteredItems.isEmpty {
                Text("当前筛选条件下暂无清理候选项")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 12)
            } else {
                ForEach(viewModel.filteredItems) { item in
                    candidateRow(item)
                }
            }
        }
    }

    private func candidateRow(_ item: CleanCandidateItem) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Toggle(
                isOn: Binding(
                    get: { item.isSelectable && item.isSelected },
                    set: { viewModel.setSelection($0, for: item.id) }
                )
            ) {
                EmptyView()
            }
            .labelsHidden()
            .disabled(!item.isSelectable)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(item.ruleTitle ?? item.ruleID ?? item.category.displayName)
                        .font(.subheadline.weight(.semibold))

                    Text(item.category.displayName)
                        .font(.caption)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.secondary.opacity(0.15), in: Capsule())

                    riskBadge(item.effectiveRisk)

                    Spacer()

                    Text("可释放：\(SpaceMetricFormatter.formatBytes(item.estimatedReclaimableBytes))")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                Text(item.canonicalPath)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)

                if let reason = item.selectionDisabledReason {
                    Text("禁选原因：\(reason)")
                        .font(.caption)
                        .foregroundStyle(.orange)
                } else if item.isUncertaintyFlagged {
                    Text("提示：存在不确定证据，默认不勾选")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(12)
        .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 10))
    }

    private var devDiscoverySection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("开发工程与 Git Worktree 候选（只读审阅）")
                .font(.headline)

            switch viewModel.devSectionState {
            case let .unavailable(reason):
                HStack(spacing: 8) {
                    Text("未启用")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2)
                        .background(Color.secondary.opacity(0.18), in: Capsule())
                    Text(reason)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            case let .loaded(report):
                if report.candidates.isEmpty {
                    Text("已启用工程发现，当前未检出 Rust 构建缓存或 Worktree 候选")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(Array(report.candidates.enumerated()), id: \.offset) { _, candidate in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 8) {
                                Text(candidate.kind == .rustFingerprint ? "Rust 构建指纹" : "Git Worktree")
                                    .font(.caption.weight(.semibold))
                                riskBadge(candidate.risk)
                                Text("默认不选中")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Text("可释放：\(SpaceMetricFormatter.formatBytes(candidate.size.estimatedReclaimableBytes))")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            Text(candidate.path)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        .padding(10)
                        .background(.quaternary.opacity(0.2), in: RoundedRectangle(cornerRadius: 8))
                    }
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 12))
    }

    private var footerBar: some View {
        HStack {
            Text("已选 \(viewModel.selectedCount) 项 · 估算可回收：\(SpaceMetricFormatter.formatBytes(viewModel.selectedEstimatedReclaimableBytes))")
                .font(.subheadline)

            Spacer()

            Button("进入事务预览") {
                if let manifest = try? viewModel.buildManifest() {
                    onPrepareTransaction(manifest)
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(!viewModel.canPrepareTransaction)
        }
        .padding(14)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 12))
    }

    private func riskBadge(_ risk: RiskLevel) -> some View {
        let color: Color
        switch risk {
        case .r0, .r4:
            color = .red
        case .r1:
            color = .green
        case .r2:
            color = .orange
        case .r3:
            color = .purple
        }
        return Text(risk.rawValue)
            .font(.caption2.weight(.bold))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.15), in: Capsule())
            .foregroundStyle(color)
    }
}
