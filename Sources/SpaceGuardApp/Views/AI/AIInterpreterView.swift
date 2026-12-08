import SpaceGuardAI
import SpaceGuardCore
import SwiftUI

/// 端内实时 AI 解释器配置与只读解释界面（默认关闭，仅提供只读解释与规则沉淀预览，严禁任何删除按钮）。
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
                if let ruleJSON = viewModel.distilledRuleJSONPreview {
                    distilledRuleSection(ruleJSON)
                }
            }
            .padding(20)
        }
        .task {
            await viewModel.prepareEnvelopePreview(for: targetContext)
        }
    }

    private var headerBanner: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("端内实时 AI 解释器（Protocol v1 · 只读脱敏）")
                .font(.title2.bold())
            Text("主路径由内置规则与 OTA 规则覆盖；AI 仅作可选解释辅助，绝不读取文件内容、绝不拥有删除权限。")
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

                HStack {
                    Button("测试连通性") {
                        Task { await viewModel.testConnectivity() }
                    }
                    .disabled(viewModel.isBusy)

                    if let diagnostic = viewModel.connectivityDiagnostic {
                        diagnosticBadge(diagnostic)
                    }
                }
            }
            .padding(8)
        }
    }

    private var envelopePreviewSection: some View {
        GroupBox("发送前脱敏信封预览") {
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
                        Text("脱敏路径：\(viewModel.previewMaskedPath.isEmpty ? "-" : viewModel.previewMaskedPath)")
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
        HStack(spacing: 12) {
            Button("发送脱敏元数据并解释") {
                Task {
                    await viewModel.explainTarget(targetContext, userConsentGranted: true)
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(viewModel.isBusy || viewModel.mode == .off)

            if viewModel.evaluation != nil {
                Button("沉淀为 Layer 1 本地规则（默认不勾选）") {
                    viewModel.previewDistilledLocalRule(for: targetContext)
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
        case let .timeout(seconds):
            label = "超时（\(Int(seconds))s）"
            color = .orange
        case let .invalidJSON(msg):
            label = "JSON 异常：\(msg)"
            color = .red
        case let .networkFailure(msg):
            label = "传输失败：\(msg)"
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

    private func distilledRuleSection(_ jsonText: String) -> some View {
        GroupBox("Layer 1 本地规则沉淀预览（defaultSelected = false）") {
            DisclosureGroup("查看已校验规则 JSON", isExpanded: $isDistilledRuleExpanded) {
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
