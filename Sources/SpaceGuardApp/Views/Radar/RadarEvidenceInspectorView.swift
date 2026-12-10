import SwiftUI

/// 右侧空间证据检视器：展示身份、双口径大小、四时间明细、安全状态与 Quick Look 门禁。
public struct RadarEvidenceInspectorView: View {
    /// 当前选中的节点（未选中时显示引导空态）
    public let selectedNode: RadarTreeNode?

    /// 最近一次 Quick Look 门禁裁决结果
    public let quickLookDecision: QuickLookPreviewDecision?

    /// 触发 Quick Look 预览动作回调
    public let onTriggerQuickLook: () -> Void

    /// 若选中节点为目录，触发下钻回调
    public let onDrillDown: (String) -> Void

    /// 是否使用英文界面
    public let isEnglish: Bool

    private let showsFileEvidence: Bool
    private let lastTimestamp: RadarLastTimestampPresentation

    /// 创建右侧证据检视器视图。
    public init(
        selectedNode: RadarTreeNode?,
        quickLookDecision: QuickLookPreviewDecision?,
        isEnglish: Bool = false,
        onTriggerQuickLook: @escaping () -> Void,
        onDrillDown: @escaping (String) -> Void
    ) {
        self.init(selectedNode: selectedNode, quickLookDecision: quickLookDecision, isEnglish: isEnglish,
                  onTriggerQuickLook: onTriggerQuickLook, onDrillDown: onDrillDown, showsFileEvidence: true)
    }

    init(
        selectedNode: RadarTreeNode?,
        quickLookDecision: QuickLookPreviewDecision?,
        isEnglish: Bool,
        onTriggerQuickLook: @escaping () -> Void,
        onDrillDown: @escaping (String) -> Void,
        showsFileEvidence: Bool,
        lastTimestamp: RadarLastTimestampPresentation = .firstSeen
    ) {
        self.selectedNode = selectedNode
        self.quickLookDecision = quickLookDecision
        self.isEnglish = isEnglish
        self.onTriggerQuickLook = onTriggerQuickLook
        self.onDrillDown = onDrillDown
        self.showsFileEvidence = showsFileEvidence
        self.lastTimestamp = lastTimestamp
    }

    public var body: some View {
        ScrollView {
            if let node = selectedNode {
                VStack(alignment: .leading, spacing: 14) {
                    headerSection(for: node)
                    Divider()
                    keyValueSection(
                        title: isEnglish ? "Space Metrics" : "空间占用口径",
                        rows: RadarFormatting.sizeSummaryRows(for: node.size, isEnglish: isEnglish)
                    )
                    Divider()
                    keyValueSection(
                        title: isEnglish ? "Four Timestamps (Separated)" : "四时间维度（严格分离）",
                        rows: timestampRows(for: node)
                    )
                    if lastTimestamp == .currentObservation {
                        Text(isEnglish
                             ? "Observed in this scan only, not when the item was created or first seen."
                             : "本次观察仅指此次扫描，不代表创建或历史首见。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if showsFileEvidence {
                        Divider()
                        safetyEvidenceSection(for: node)
                        Divider()
                        quickLookSection(for: node, policyDecision: QuickLookPreviewPolicy.evaluate(node))
                    }
                }
                .padding(14)
            } else {
                ContentUnavailableView(
                    isEnglish ? "No Item Selected" : "未选择文件或目录",
                    systemImage: "sidebar.right",
                    description: Text(isEnglish
                        ? "Select any node in the Treemap or outline tree to inspect timestamps and space metrics."
                        : "在左侧 Treemap 或目录树中点击任意节点，查看四时间证据与空间占用口径。")
                )
                .frame(maxWidth: .infinity, minHeight: 260)
            }
        }
        .background(.background)
    }

    func timestampRows(for node: RadarTreeNode) -> [(label: String, value: String)] {
        lastTimestamp.rows(for: node, isEnglish: isEnglish)
    }

    private func headerSection(for node: RadarTreeNode) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: node.isDirectory ? "folder.fill" : "doc.fill")
                    .foregroundStyle(.tint)
                Text(node.name)
                    .font(.headline)
                    .lineLimit(2)
            }

            Text(node.path)
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .textSelection(.enabled)

            if showsFileEvidence {
                HStack(spacing: 12) {
                    Text("volumeID: \(node.identity.volumeID)")
                    Text("fileID: \(node.identity.fileID)")
                }
                .font(.caption2.monospaced())
                .foregroundStyle(.secondary)
            }

            if node.isDirectory {
                Button {
                    onDrillDown(node.id)
                } label: {
                    Label(isEnglish ? "Open Directory" : "下钻进入此目录", systemImage: "arrow.down.right.square")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .padding(.top, 2)
            }
        }
    }

    private func keyValueSection(title: String, rows: [(label: String, value: String)]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.subheadline.weight(.semibold))

            ForEach(rows, id: \.label) { row in
                HStack {
                    Text(row.label)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(row.value)
                        .font(.caption.monospacedDigit())
                }
            }
        }
    }

    private func safetyEvidenceSection(for node: RadarTreeNode) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("只读状态证据")
                .font(.subheadline.weight(.semibold))

            evidenceRow(label: "权限状态", value: RadarFormatting.permissionDescription(node.permissionState))
            evidenceRow(label: "云占位状态", value: RadarFormatting.datalessDescription(node.datalessState))
            evidenceRow(label: "APFS Clone", value: RadarFormatting.cloneStatusDescription(node.cloneStatus))
            evidenceRow(label: "路径解析确认", value: node.isResolvedFileURLConfirmed ? "已确认" : "未确认")
        }
    }

    private func quickLookSection(for node: RadarTreeNode, policyDecision: QuickLookPreviewDecision) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(isEnglish ? "Quick Look Safety Gate" : "Quick Look 只读安全门禁")
                .font(.subheadline.weight(.semibold))

            Button(action: onTriggerQuickLook) {
                Label(isEnglish ? "Verify Quick Look Eligibility" : "校验 Quick Look 安全门禁", systemImage: "lock.shield")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .disabled(!policyDecision.isAllowed)

            if let denial = policyDecision.denialMessage ?? quickLookDecision?.denialMessage {
                Label(denial, systemImage: "lock.shield")
                    .font(.caption)
                    .foregroundStyle(.orange)
            } else {
                Text(isEnglish
                    ? "Gate passed. Note: system-level QLPreviewPanel delivery is conservatively disabled at this stage; only read-only gate verification is active."
                    : "已通过只读安全门禁校验。现阶段仅开放只读安全门禁预览校验，系统级文件预览面板已保守禁用。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func evidenceRow(label: String, value: String) -> some View {
        HStack(alignment: .top) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            Text(value)
                .font(.caption)
                .multilineTextAlignment(.trailing)
        }
    }
}
