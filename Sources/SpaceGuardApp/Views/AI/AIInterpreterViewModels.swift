import Foundation
import Observation
import SpaceGuardAI
import SpaceGuardCore

/// 端内 AI 解释器界面状态管理 ViewModel（最小阶段仅运行纯本地离线模拟与脱敏预览，绝不外发网络请求或执行删除）。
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
    /// 是否正在执行离线模拟诊断或解释
    public private(set) var isBusy: Bool = false
    /// 离线模拟连通性诊断状态
    public private(set) var connectivityDiagnostic: AIConnectivityDiagnostic?
    /// 发送前强绑定的请求预览快照
    public private(set) var preparedPreview: AIPreparedRequestPreview?
    /// 最近一次经过客户端风险门禁覆写后的解释评估结果
    public private(set) var evaluation: AIRiskGateEvaluation?
    /// 最近一次只读规则草稿结果（与 RulePack 完全不兼容，绝不加载生效）
    public private(set) var distilledDraft: AIRuleDraftPreview?
    /// 只读规则草稿 JSON 预览文本
    public private(set) var distilledRuleJSONPreview: String?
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

    /// 初始化 ViewModel（默认注入停用离线模拟器与内存 Keychain 替身）。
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

    /// 纯本地离线模拟连通性诊断（强制绑定当前配置代次）。
    public func testConnectivityOfflineSimulation() async {
        isBusy = true
        errorMessage = nil
        defer { isBusy = false }

        let generation = await applyConfiguration()
        connectivityDiagnostic = await interpreter.diagnoseConnectivityOfflineSimulation(expectedGeneration: generation)
    }

    /// 在解释前生成脱敏请求预览快照（纯本地结构化脱敏）。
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

    /// 执行纯本地离线模拟解释（绑定当前配置代次与预览内容，不触发外部网络请求）。
    public func explainTargetOfflineSimulation(_ target: AITargetSafetyContext) async {
        isBusy = true
        errorMessage = nil
        evaluation = nil
        distilledDraft = nil
        distilledRuleJSONPreview = nil
        defer { isBusy = false }

        let generation = await applyConfiguration()
        await prepareEnvelopePreview(for: target)

        guard let preview = preparedPreview else {
            if errorMessage == nil {
                errorMessage = AIInterpreterError.invalidInputPath(reason: "无法生成脱敏预览").localizedDescription
            }
            return
        }

        do {
            evaluation = try await interpreter.explainOfflineSimulation(
                preparedPreview: preview,
                expectedGeneration: generation,
                homeDirectory: homeDirectory
            )
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// 基于强绑定了目标与可信证据的 `evaluation` 生成独立只读草稿预览（绝不可被规则引擎加载）。
    public func previewDistilledLocalRule() {
        errorMessage = nil
        distilledDraft = nil
        distilledRuleJSONPreview = nil
        guard let evaluation else {
            errorMessage = "请先完成离线模拟解释后再预览规则草稿。"
            return
        }
        do {
            let result = try LocalRuleDistiller.distillDraft(from: evaluation, denylist: denylist)
            distilledDraft = result.draft
            distilledRuleJSONPreview = String(data: result.jsonData, encoding: .utf8)
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
