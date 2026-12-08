import Foundation
import Observation
import SpaceGuardAI
import SpaceGuardCore
import SpaceGuardRules

/// 端内 AI 解释器界面状态管理 ViewModel（默认关闭，仅提供只读解释与规则沉淀预览，严禁直接删除）。
@MainActor
@Observable
public final class AIInterpreterViewModel {
    /// 当前运行模式（默认 `.off`）
    public var mode: AIProviderMode = .off
    /// 服务端点 URL 字符串
    public var endpointURLString: String = ""
    /// 模型名称
    public var modelName: String = ""
    /// Keychain 账户引用名（仅在 `.remote` 模式使用，绝不存储明文密钥）
    public var keychainAccount: String = ""
    /// 当前界面语言
    public var locale: AILocale = .zhHans
    /// 是否正在执行连通性测试或解释请求
    public private(set) var isBusy: Bool = false
    /// 连通性诊断状态文本与类型
    public private(set) var connectivityDiagnostic: AIConnectivityDiagnostic?
    /// 发送前脱敏 Request Envelope 预览 JSON 字符串
    public private(set) var requestEnvelopePreviewJSON: String = ""
    /// 预览中的脱敏路径
    public private(set) var previewMaskedPath: String = ""
    /// 最近一次经过客户端风险门禁覆写后的解释评估结果
    public private(set) var evaluation: AIRiskGateEvaluation?
    /// 最近一次沉淀为 Layer 1 本地规则的只读 JSON 预览
    public private(set) var distilledRuleJSONPreview: String?
    /// 错误提示信息（严格区分关闭/未配置、未授权、超时、JSON 异常与传输错误）
    public private(set) var errorMessage: String?

    private let interpreter: AIInterpreterActor
    private let denylist: HardcodedDenylist
    private let homeDirectory: String

    /// 初始化 ViewModel（默认注入停用适配器与内存 Keychain 替身）。
    public init(
        interpreter: AIInterpreterActor = AIInterpreterActor(),
        denylist: HardcodedDenylist = HardcodedDenylist(),
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path
    ) {
        self.interpreter = interpreter
        self.denylist = denylist
        self.homeDirectory = homeDirectory
    }

    /// 同步界面配置到 `AIInterpreterActor`。
    public func applyConfiguration() async {
        let trimmedURL = endpointURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        let parsedURL = trimmedURL.isEmpty ? nil : URL(string: trimmedURL)
        let account: String? = (mode == .remote && !keychainAccount.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            ? keychainAccount.trimmingCharacters(in: .whitespacesAndNewlines)
            : nil

        let config = AIProviderConfiguration(
            mode: mode,
            endpointURL: parsedURL,
            modelName: modelName,
            keychainAccount: account
        )
        await interpreter.updateConfiguration(config)
    }

    /// 测试当前配置连通性并更新诊断状态。
    public func testConnectivity() async {
        isBusy = true
        errorMessage = nil
        defer { isBusy = false }

        await applyConfiguration()
        let diagnostic = await interpreter.diagnoseConnectivity()
        connectivityDiagnostic = diagnostic
    }

    /// 在发送前生成脱敏 Request Envelope 折叠预览（绝不触发网络，绝不读取文件内容）。
    public func prepareEnvelopePreview(for target: AITargetSafetyContext) async {
        errorMessage = nil
        do {
            let preview = try await interpreter.previewRequestEnvelope(
                for: target,
                locale: locale,
                homeDirectory: homeDirectory
            )
            previewMaskedPath = preview.envelope.maskedPath
            requestEnvelopePreviewJSON = preview.jsonPreview
        } catch {
            previewMaskedPath = ""
            requestEnvelopePreviewJSON = ""
            errorMessage = error.localizedDescription
        }
    }

    /// 在用户显式点击发起且授权后，发送脱敏元数据并展示客户端覆写后的只读解释结果。
    public func explainTarget(_ target: AITargetSafetyContext, userConsentGranted: Bool) async {
        isBusy = true
        errorMessage = nil
        evaluation = nil
        distilledRuleJSONPreview = nil
        defer { isBusy = false }

        await applyConfiguration()
        await prepareEnvelopePreview(for: target)

        do {
            let result = try await interpreter.explain(
                target: target,
                locale: locale,
                homeDirectory: homeDirectory,
                userConsentGranted: userConsentGranted
            )
            evaluation = result
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// 生成「沉淀为 Layer 1 本地规则（默认不勾选）」的只读 JSON 预览，绝不执行删除或自动勾选。
    public func previewDistilledLocalRule(for target: AITargetSafetyContext) {
        errorMessage = nil
        distilledRuleJSONPreview = nil
        guard let evaluation else {
            errorMessage = "请先完成 AI 解释后再预览规则沉淀。"
            return
        }
        do {
            let distilled = try LocalRuleDistiller.distill(
                evaluation: evaluation,
                rawPath: target.rawPath,
                isDirectory: target.isDirectory,
                denylist: denylist
            )
            if let text = String(data: distilled.jsonData, encoding: .utf8) {
                distilledRuleJSONPreview = text
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
