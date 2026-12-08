import Foundation
import Observation
import SpaceGuardAI
import SpaceGuardCore
import SpaceGuardRules

/// 端内 AI 解释器界面状态管理 ViewModel（默认关闭，预览、授权与发送强绑定，仅展示只读规则草稿，严禁直接删除）。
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
    /// 连通性诊断状态
    public private(set) var connectivityDiagnostic: AIConnectivityDiagnostic?
    /// 发送前强绑定的请求预览快照（预览与发送使用同一份字节序列）
    public private(set) var preparedPreview: AIPreparedRequestPreview?
    /// 最近一次经过客户端风险门禁覆写后的解释评估结果
    public private(set) var evaluation: AIRiskGateEvaluation?
    /// 最近一次只读规则草稿结果（未验证目标绑定时绝不产出可加载规则）
    public private(set) var distilledDraft: DistilledLocalRuleDraft?
    /// 错误提示信息（本地固定脱敏文案）
    public private(set) var errorMessage: String?

    private let interpreter: AIInterpreterActor
    private let denylist: HardcodedDenylist
    private let homeDirectory: String

    /// 预览中的脱敏路径类别
    public var previewMaskedPath: String {
        preparedPreview?.envelope.maskedPath ?? ""
    }

    /// 预览 JSON 字符串
    public var requestEnvelopePreviewJSON: String {
        preparedPreview?.jsonPreview ?? ""
    }

    /// 只读规则草稿 JSON 预览文本
    public var distilledRuleJSONPreview: String? {
        guard let distilledDraft else { return nil }
        return String(data: distilledDraft.jsonData, encoding: .utf8)
    }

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

    /// 同步界面配置到 `AIInterpreterActor` 并返回当前配置代次。
    @discardableResult
    public func applyConfiguration() async -> UInt64 {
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
        return await interpreter.updateConfiguration(config)
    }

    /// 独立授权的连通性诊断：必须由用户显式点击授权（`userConsentGranted == true`）。
    public func testConnectivity(userConsentGranted: Bool = true) async {
        isBusy = true
        errorMessage = nil
        defer { isBusy = false }

        let generation = await applyConfiguration()
        let diagnostic = await interpreter.diagnoseConnectivity(
            consentGranted: userConsentGranted,
            expectedGeneration: generation
        )
        connectivityDiagnostic = diagnostic
    }

    /// 在发送前生成并锁定脱敏请求预览快照（预览即实际发送内容）。
    public func prepareEnvelopePreview(for target: AITargetSafetyContext) async {
        errorMessage = nil
        do {
            preparedPreview = try await interpreter.previewRequestEnvelope(
                for: target,
                locale: locale,
                homeDirectory: homeDirectory
            )
        } catch {
            preparedPreview = nil
            errorMessage = error.localizedDescription
        }
    }

    /// 在用户显式确认当前预览后发起只读解释：严格绑定预览 SHA-256、端点与配置代次。
    public func explainTarget(_ target: AITargetSafetyContext, userConsentGranted: Bool) async {
        isBusy = true
        errorMessage = nil
        evaluation = nil
        distilledDraft = nil
        defer { isBusy = false }

        _ = await applyConfiguration()
        await prepareEnvelopePreview(for: target)

        guard userConsentGranted else {
            errorMessage = AIInterpreterError.consentRequired.localizedDescription
            return
        }
        guard let preview = preparedPreview else {
            if errorMessage == nil {
                errorMessage = AIInterpreterError.invalidInputPath(reason: "无法生成脱敏预览").localizedDescription
            }
            return
        }

        let consentGrant = preview.issueConsentGrant()
        do {
            evaluation = try await interpreter.explain(
                preparedPreview: preview,
                consentGrant: consentGrant,
                homeDirectory: homeDirectory
            )
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// 基于强绑定了目标与可信证据的 `evaluation` 生成只读规则草稿预览（绝不直接删除，未验证绑定时不可加载）。
    public func previewDistilledLocalRule() {
        errorMessage = nil
        distilledDraft = nil
        guard let evaluation else {
            errorMessage = "请先完成 AI 解释后再预览规则草稿。"
            return
        }
        do {
            distilledDraft = try LocalRuleDistiller.distillDraft(
                from: evaluation,
                denylist: denylist
            )
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
