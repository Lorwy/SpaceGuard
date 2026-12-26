import SwiftUI
import SpaceGuardCore
import SpaceGuardDeletion
import SpaceGuardStorage

/// 事务预览与安全不覆盖撤销中心视图。
public struct OpsCenterView: View {
    @Bindable private var viewModel: OpsCenterViewModel

    public init(viewModel: OpsCenterViewModel) {
        self.viewModel = viewModel
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if let errorMessage = viewModel.errorMessage {
                    Text(errorMessage)
                        .font(.subheadline)
                        .foregroundStyle(.red)
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.red.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
                }

                activePhaseSection
                historySection
            }
            .padding(20)
        }
    }

    @ViewBuilder
    private var activePhaseSection: some View {
        switch viewModel.phase {
        case .idle:
            statusNoticeBox("当前无待预览的清理事务。请先在清理候选中勾选条目并进入事务预览。")

        case let .preparingPreview(manifestID, _):
            HStack(spacing: 12) {
                ProgressView()
                Text("正在执行只读静态预检（清单 \(manifestID.uuidString)）...")
                    .font(.subheadline)
                Spacer()
                Button("取消预检") {
                    Task {
                        await viewModel.cancelPreview()
                    }
                }
            }
            .padding(14)
            .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 12))

        case let .previewing(manifest, report):
            previewCard(manifest: manifest, report: report)

        case let .executing(manifestID, executionID):
            HStack(spacing: 12) {
                ProgressView()
                Text(viewModel.isCancellingExecution ? "正在中止事务 \(manifestID.uuidString)..." : "正在执行事务 \(manifestID.uuidString)...")
                    .font(.subheadline)
                Spacer()
                Button("中止执行", role: .destructive) {
                    Task {
                        await viewModel.cancelActiveExecution(executionID: executionID)
                    }
                }
                .disabled(viewModel.isCancellingExecution)
            }
            .padding(14)
            .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 12))

        case let .cancelled(manifestID):
            statusNoticeBox("事务 \(manifestID.uuidString) 已取消，未继续执行删除动作。")

        case let .finished(summary):
            VStack(alignment: .leading, spacing: 8) {
                Text("最近事务已完成：\(statusDisplayName(summary.status))")
                    .font(.headline)
                metricsStrip(for: summary)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 12))
        }
    }

    private func statusNoticeBox(_ message: String) -> some View {
        Text(message)
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 12))
    }

    private func previewCard(manifest: OperationManifest, report: StaticPreflightReport) -> some View {
        let req = RiskConfirmationDraft.requirement(for: manifest)
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("不可变清单预览（\(report.validatedItemCount) 项）")
                    .font(.headline)
                Spacer()
                Text("估算可回收：\(SpaceMetricFormatter.formatBytes(manifest.estimatedReclaimableBytes))")
                    .font(.subheadline.monospacedDigit())
            }

            Text("清单指纹：\(report.manifestFingerprint)")
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)

            ForEach(manifest.items) { item in
                HStack(spacing: 8) {
                    Text(item.riskLevel.rawValue)
                        .font(.caption.weight(.bold))
                        .foregroundStyle(item.riskLevel == .r3 ? .purple : .orange)
                    Text(item.canonicalPath)
                        .font(.caption.monospaced())
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Text(SpaceMetricFormatter.formatBytes(item.logicalBytes))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 8) {
                if req.needsR1 {
                    Toggle("我已核对清单内容，确认执行常规（R1）清理", isOn: $viewModel.confirmationDraft.isR1Confirmed)
                }
                if req.needsR2 {
                    Toggle("我已知晓包含 R2 谨慎项，明确确认移入废纸篓", isOn: $viewModel.confirmationDraft.isR2ExplicitlyConfirmed)
                }
                if req.r3Count > 0 {
                    Toggle("二次确认：清单包含 \(req.r3Count) 项 R3 高影响数据，仍确认处理", isOn: $viewModel.confirmationDraft.isR3ExtraConfirmed)
                    TextField("请填写 R3 二次确认原因（必填）", text: $viewModel.confirmationDraft.r3ConfirmationReason)
                        .textFieldStyle(.roundedBorder)
                }
            }

            HStack {
                Button("取消事务") {
                    Task {
                        await viewModel.cancelPreview()
                    }
                }
                Spacer()
                Button("确认并移入废纸篓") {
                    Task {
                        await viewModel.confirmAndExecute()
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(!viewModel.canConfirmAndExecute)
            }
        }
        .padding(16)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 12))
    }

    private var historySectionTitle: String {
        if viewModel.history.isEmpty && viewModel.historyVerificationState != .verified {
            return "事务历史与撤销中心"
        }
        return "事务历史与撤销中心（共 \(viewModel.history.count) 条）"
    }

    private var historySection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(historySectionTitle)
                    .font(.headline)
                Spacer()
                Button("刷新历史记录") {
                    Task {
                        await viewModel.loadPersistedHistory()
                    }
                }
                .disabled(viewModel.isLoadingHistory || viewModel.isExecuting || viewModel.isUndoing)
            }

            if viewModel.isLoadingHistory && !viewModel.history.isEmpty {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text("正在重新核验持久化历史与对账日志，核验完成前已暂停撤销...")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if viewModel.isUndoing {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text("正在执行安全不覆盖撤销，完成前已暂停其他撤销、刷新与执行操作...")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if let historyError = viewModel.historyLoadError {
                Text(historyError)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.red.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
            }

            if viewModel.history.isEmpty {
                HStack(spacing: 8) {
                    if viewModel.isLoadingHistory {
                        ProgressView()
                            .controlSize(.small)
                    }
                    Text(viewModel.historyEmptyStateDescription)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            } else {
                ForEach(viewModel.history) { summary in
                    historyCard(summary)
                }
            }
        }
    }

    private func historyCard(_ summary: OperationExecutionSummary) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("事务 \(summary.id.uuidString)")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Text(statusDisplayName(summary.status))
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2)
                    .background(Color.secondary.opacity(0.16), in: Capsule())
            }

            metricsStrip(for: summary)

            if !summary.pendingReconciliationRecords.isEmpty {
                Text("存在 \(summary.pendingReconciliationRecords.count) 条未决对账记录，已暂停自动重试与撤销")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            ForEach(summary.manifest.items) { item in
                let outcome = summary.outcomes.first(where: { $0.itemID == item.id })
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text(item.canonicalPath)
                            .font(.caption.monospaced())
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                        Text(itemStatusDisplayName(outcome?.status))
                            .font(.caption)
                            .foregroundStyle(.secondary)

                        if summary.canUndo(itemID: item.id) {
                            Button("安全撤销") {
                                Task {
                                    await viewModel.undoItem(operationID: summary.id, itemID: item.id)
                                }
                            }
                            .buttonStyle(.bordered)
                            .disabled(!viewModel.canUndoItem(operationID: summary.id, itemID: item.id))
                        }
                    }

                    if let itemError = outcome?.error {
                        Text("执行错误：\(itemError)")
                            .font(.caption2)
                            .foregroundStyle(.red)
                    }
                    if let undoError = summary.undoErrorByItemID[item.id] {
                        Text(undoError)
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    }
                }
                .padding(8)
                .background(.quaternary.opacity(0.2), in: RoundedRectangle(cornerRadius: 8))
            }
        }
        .padding(14)
        .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 12))
    }

    private func metricsStrip(for summary: OperationExecutionSummary) -> some View {
        HStack(spacing: 16) {
            Text("估算可回收：\(SpaceMetricFormatter.formatBytes(summary.estimatedReclaimableBytes))")
            Text("实测卷容量变化：\(SpaceMetricFormatter.formatSignedDelta(summary.observedVolumeDeltaBytes))")
            Text("账本记录释放：\(SpaceMetricFormatter.formatBytes(summary.actualFreedBytes))")
        }
        .font(.caption.monospacedDigit())
        .foregroundStyle(.secondary)
    }

    private func statusDisplayName(_ status: OperationStatus) -> String {
        switch status {
        case .pending:
            return "待执行"
        case .completed:
            return "全部完成"
        case .partiallyCompleted:
            return "部分失败"
        case .cancelled:
            return "已取消"
        case .failed:
            return "执行失败"
        }
    }

    private func itemStatusDisplayName(_ status: OperationItemStatus?) -> String {
        switch status {
        case .pending:
            return "待处理"
        case .completed:
            return "已移入废纸篓"
        case .skipped:
            return "已跳过"
        case .toctouMismatch:
            return "TOCTOU 校验失败"
        case .failed:
            return "失败"
        case .restored:
            return "已安全撤销"
        case .none:
            return "未执行"
        }
    }
}
