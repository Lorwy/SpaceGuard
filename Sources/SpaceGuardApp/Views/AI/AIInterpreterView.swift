import SpaceGuardAI
import SpaceGuardCore
import SwiftUI

/// 端内实时 AI 解释器配置与只读解释界面（最小阶段仅提供离线模拟与只读草稿预览，严禁任何外部发送或删除按钮）。
public struct AIInterpreterView: View {
    @Bindable private var viewModel: AIInterpreterViewModel
    private let targetContext: AITargetSafetyContext
    @State private var isEnvelopeExpanded = false
    @State private var isDistilledRuleExpanded = true

    /// 初始化 AI 解释器视图。
    public init(viewModel: AIInterpreterViewModel, targetContext: AITargetSafetyContext) {
        self.viewModel = viewModel
        self.targetContext = targetContext
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                headerBanner
                configurationSection
                envelopePreviewSection
                actionSection
                if let errorMessage = viewModel.errorMessage {
                    errorBanner(errorMessage)
                }
                if let evaluation = viewModel.evaluation {
                    evaluationCard(evaluation)
                }
                if let draft = viewModel.distilledDraft, let ruleJSON = viewModel.distilledRuleJSONPreview {
                    distilledRuleSection(draft: draft, jsonText: ruleJSON)
                }
            }
            .padding(20)
        }
        .task(id: targetContext) {
            await viewModel.prepareEnvelopePreview(for: targetContext)
        }
        .onChange(of: targetContext) { _, newTarget in
            viewModel.syncTargetContext(newTarget)
        }
    }

    private var headerBanner: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(
                viewModel.isAuthorizedTransportEnabled
                    ? "端内实时 AI 解释器（Protocol v1 · 逐次一次性授权）"
                    : "端内实时 AI 解释器（Protocol v1 · 离线模拟与只读脱敏）"
            )
            .font(.title2.bold())
            Text(
                viewModel.isAuthorizedTransportEnabled
                    ? "主路径由内置规则与 OTA 规则覆盖；每次发送前必须核对脱敏信封并显式授予单次许可，绝不读取文件内容、绝不拥有删除权限。"
                    : "主路径由内置规则与 OTA 规则覆盖；当前为纯本地离线模拟阶段，绝不读取文件内容、绝不外发网络请求、绝不拥有删除权限。"
            )
            .font(.callout)
            .foregroundStyle(.secondary)
        }
    }

    private var configurationSection: some View {
        GroupBox("提供方配置（默认关闭）") {
            VStack(alignment: .leading, spacing: 12) {
                Picker("运行模式", selection: $viewModel.mode) {
                    Text("关闭 (off)").tag(AIProviderMode.off)
                    Text("本地 (Ollama / LM Studio)").tag(AIProviderMode.local)
                    Text("远端 (OpenAI 兼容 + Keychain)").tag(AIProviderMode.remote)
                }
                .pickerStyle(.segmented)

                if viewModel.mode != .off {
                    TextField("端点 URL", text: $viewModel.endpointURLString)
                        .textFieldStyle(.roundedBorder)
                    TextField("模型名称", text: $viewModel.modelName)
                        .textFieldStyle(.roundedBorder)
                    if viewModel.mode == .remote {
                        TextField("Keychain 账户引用（非明文密钥）", text: $viewModel.keychainAccount)
                            .textFieldStyle(.roundedBorder)
                    }
                }

                if !viewModel.isAuthorizedTransportEnabled {
                    HStack {
                        Button("离线模拟连通性检查") {
                            Task { await viewModel.testConnectivityOfflineSimulation() }
                        }
                        .disabled(viewModel.isBusy)

                        if let diagnostic = viewModel.connectivityDiagnostic {
                            diagnosticBadge(diagnostic)
                        }
                    }
                }
            }
            .padding(8)
        }
    }

    private var envelopePreviewSection: some View {
        GroupBox("脱敏信封预览（结构化类别与粗粒度统计）") {
            DisclosureGroup(
                isExpanded: $isEnvelopeExpanded,
                content: {
                    if viewModel.requestEnvelopePreviewJSON.isEmpty {
                        Text("暂无预览数据")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ScrollView(.horizontal) {
                            Text(viewModel.requestEnvelopePreviewJSON)
                                .font(.system(.caption, design: .monospaced))
                                .textSelection(.enabled)
                        }
                    }
                },
                label: {
                    HStack {
                        Text("脱敏类别：\(viewModel.previewMaskedPath.isEmpty ? "-" : viewModel.previewMaskedPath)")
                            .font(.callout)
                        Spacer()
                        Text("fileContentsRead: false")
                            .font(.caption.monospaced())
                            .foregroundStyle(.green)
                    }
                }
            )
            .padding(8)
        }
    }

    private var actionSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            if viewModel.isAuthorizedTransportEnabled {
                HStack(spacing: 10) {
                    Text(viewModel.hasPendingOneShotConsent ? "已授予单次发送许可" : "未授权（需先核对脱敏信封）")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(
                            (viewModel.hasPendingOneShotConsent ? Color.green : Color.secondary).opacity(0.15),
                            in: Capsule()
                        )

                    Button("刷新脱敏预览") {
                        Task {
                            await viewModel.prepareEnvelopePreview(for: targetContext)
                        }
                    }
                    .disabled(viewModel.isBusy)

                    Button("批准本次单次发送") {
                        viewModel.approveOneShotConsentForCurrentPreview(for: targetContext)
                    }
                    .disabled(!viewModel.canApproveOneShotConsent(for: targetContext))

                    Button("发送已授权解释请求") {
                        Task {
                            await viewModel.executeAuthorizedExplanation(for: targetContext)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!viewModel.canExecuteAuthorizedExplanation(for: targetContext))

                    if viewModel.isBusy {
                        Button("取消请求") {
                            viewModel.cancelInFlightAuthorizedRequest()
                        }
                        .buttonStyle(.bordered)
                    }

                    Button("撤回全部授权并关闭", role: .destructive) {
                        viewModel.revokeAllAuthorizedAccess()
                    }
                    .buttonStyle(.bordered)
                }
            } else {
                HStack(spacing: 12) {
                    Button("运行离线模拟解释") {
                        Task {
                            await viewModel.explainTargetOfflineSimulation(targetContext)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(viewModel.isBusy || viewModel.mode == .off)
                }
            }

            if viewModel.evaluation != nil {
                Button("生成只读规则草稿预览（不可加载）") {
                    viewModel.previewDistilledLocalRule()
                }
                .buttonStyle(.bordered)
            }
        }
    }

    private func diagnosticBadge(_ diagnostic: AIConnectivityDiagnostic) -> some View {
        let label: String
        let color: Color
        switch diagnostic {
        case let .connected(msg):
            label = "正常：\(msg)"
            color = .green
        case let .disabledOrUnconfigured(msg):
            label = "未配置/关闭：\(msg)"
            color = .secondary
        case let .staleConfiguration(msg):
            label = "代次已变更：\(msg)"
            color = .orange
        case let .timeout(seconds):
            label = "超时（\(Int(seconds))s）"
            color = .orange
        case let .invalidJSON(msg):
            label = "JSON 异常：\(msg)"
            color = .red
        case let .networkFailure(msg):
            label = "模拟失败：\(msg)"
            color = .red
        }
        return Text(label)
            .font(.caption)
            .foregroundStyle(color)
    }

    private func errorBanner(_ message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Text(message)
                .font(.callout)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.12))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    private func evaluationCard(_ evaluation: AIRiskGateEvaluation) -> some View {
        GroupBox("只读解释结果（客户端门禁已校验）") {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("最终风险等级：\(evaluation.effectiveRisk.rawValue)")
                        .font(.headline)
                    if evaluation.wasElevatedByClient {
                        Text("（已由客户端从 \(evaluation.suggestedRisk.rawValue) 强升）")
                            .font(.callout.bold())
                            .foregroundStyle(.red)
                    }
                }
                Text("归属：\(evaluation.response.ownerApp) · 分类：\(evaluation.response.category.rawValue)")
                    .font(.subheadline)
                Text("用途：\(evaluation.response.purpose)")
                    .font(.body)
                Text("删除后果：\(evaluation.response.deleteConsequence)")
                    .font(.body)
                    .foregroundStyle(.secondary)
                if !evaluation.elevationReasons.isEmpty {
                    Divider()
                    ForEach(evaluation.elevationReasons, id: \.self) { reason in
                        Text("安全门禁提示：\(reason)")
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }
            }
            .padding(8)
        }
    }

    private func distilledRuleSection(draft: AIRuleDraftPreview, jsonText: String) -> some View {
        let stateLabel = draft.verificationState == .verifiedEvidenceBound
            ? "已绑定证据 · 仅只读草稿（不可被规则引擎加载）"
            : "未验证目标绑定 · 仅只读草稿（不可被规则引擎加载）"

        return GroupBox("独立只读规则草稿（\(stateLabel)）") {
            DisclosureGroup("查看独立草稿 JSON（\(draft.draftFormat)）", isExpanded: $isDistilledRuleExpanded) {
                ScrollView(.horizontal) {
                    Text(jsonText)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                }
            }
            .padding(8)
        }
    }
}
