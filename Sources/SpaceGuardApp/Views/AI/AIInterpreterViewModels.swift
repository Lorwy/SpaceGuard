import Foundation
import Observation
import SpaceGuardAI
import SpaceGuardCore

/// 端内 AI 解释器界面状态管理 ViewModel。
/// 默认构造停用受控网络传输（仅本地离线模拟与脱敏预览）；
/// 仅当由单一权威 `AIConsentAndConfigurationAuthority` 显式注入时，方可启用逐次一次性授权与受控传输执行。
@MainActor
@Observable
public final class AIInterpreterViewModel {
    private struct AuthorizedSession {
        let authority: AIConsentAndConfigurationAuthority
        let client: AIAuthorizedTransportClient
    }

    private struct PendingAuthorizedApproval {
        let preview: AIPreparedRequestPreview
        let token: AIPerRequestConsentToken
    }

    /// 当前运行模式（默认 `.off`）
    public var mode: AIProviderMode = .off {
        didSet {
            if oldValue != mode {
                draftMutationEpoch &+= 1
                invalidateConsentPreviewAndInFlight(clearEvaluation: mode == .off)
                if mode == .off {
                    authorizedSession?.authority.revokeAllAndDisable()
                    errorMessage = nil
                }
            }
        }
    }
    /// 服务端点 URL 字符串
    public var endpointURLString: String = "" {
        didSet {
            if oldValue != endpointURLString {
                draftMutationEpoch &+= 1
                invalidateConsentAndPreview()
            }
        }
    }
    /// 模型名称
    public var modelName: String = "" {
        didSet {
            if oldValue != modelName {
                draftMutationEpoch &+= 1
                invalidateConsentAndPreview()
            }
        }
    }
    /// Keychain 账户引用名（仅在 `.remote` 模式使用，绝不存储明文密钥）
    public var keychainAccount: String = "" {
        didSet {
            if oldValue != keychainAccount {
                draftMutationEpoch &+= 1
                invalidateConsentAndPreview()
            }
        }
    }
    /// 当前界面语言
    public var locale: AILocale = .zhHans {
        didSet {
            if oldValue != locale {
                draftMutationEpoch &+= 1
                invalidateConsentAndPreview()
            }
        }
    }
    /// 当前视图绑定的目标安全上下文（目标变更时立即作废既有预览与单次许可）
    public private(set) var boundTargetContext: AITargetSafetyContext?
    /// 是否正在执行离线模拟诊断、受控传输或解释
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
    private let authorizedSession: AuthorizedSession?
    private let denylist: HardcodedDenylist
    private let homeDirectory: String
    @ObservationIgnored private let onBeforeAuthorityCommit: (@Sendable () async -> Void)?
    @ObservationIgnored private var draftMutationEpoch: UInt64 = 0
    private var pendingAuthorizedApproval: PendingAuthorizedApproval?
    @ObservationIgnored private var activeAuthorizedTask: Task<AIRiskGateEvaluation, Error>?
    @ObservationIgnored private var activeAuthorizedTaskID: UUID?
    @ObservationIgnored private var activeOfflineOperationID: UUID?

    /// 是否已启用由单一权威派生的逐次授权受控传输
    public var isAuthorizedTransportEnabled: Bool {
        authorizedSession != nil
    }

    /// 当前是否持有尚未消费的逐次一次性授权凭证
    public var hasPendingOneShotConsent: Bool {
        pendingAuthorizedApproval != nil
    }

    /// 当前待消费一次性授权凭证 ID
    public var pendingConsentTokenID: UUID? {
        pendingAuthorizedApproval?.token.tokenID
    }

    /// 当前是否允许为当前脱敏预览授予一次性发送许可
    public var canApproveOneShotConsent: Bool {
        isAuthorizedTransportEnabled && !isBusy && mode != .off && preparedPreview != nil
    }

    /// 当前是否允许执行已授权的受控解释传输
    public var canExecuteAuthorizedExplanation: Bool {
        guard isAuthorizedTransportEnabled, !isBusy, let approval = pendingAuthorizedApproval else {
            return false
        }
        return preparedPreview == approval.preview
    }

    /// 针对指定目标检查是否允许授予一次性发送许可
    public func canApproveOneShotConsent(for target: AITargetSafetyContext) -> Bool {
        canApproveOneShotConsent
            && boundTargetContext == target
            && preparedPreview?.targetContext == target
    }

    /// 针对指定目标检查是否允许执行已授权的受控解释传输
    public func canExecuteAuthorizedExplanation(for target: AITargetSafetyContext) -> Bool {
        canExecuteAuthorizedExplanation
            && boundTargetContext == target
            && pendingAuthorizedApproval?.preview.targetContext == target
    }

    /// 预览中的脱敏路径类别
    public var previewMaskedPath: String {
        preparedPreview?.envelope.maskedPath ?? ""
    }

    /// 预览 JSON 字符串
    public var requestEnvelopePreviewJSON: String {
        preparedPreview?.jsonPreview ?? ""
    }

    /// 初始化 ViewModel（默认停用受控网络传输，绝不默认构造真实网络客户端）。
    public init(
        interpreter: AIInterpreterActor = AIInterpreterActor(),
        denylist: HardcodedDenylist = HardcodedDenylist(),
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path
    ) {
        self.interpreter = interpreter
        self.authorizedSession = nil
        self.denylist = denylist
        self.homeDirectory = homeDirectory
        self.onBeforeAuthorityCommit = nil
    }

    /// 由单一权威 `AIConsentAndConfigurationAuthority` 派生受控传输客户端，确保预览、授权、取消与传输同源。
    public init(
        authority: AIConsentAndConfigurationAuthority,
        keychain: any AIKeychainStoring = InMemoryAIKeychainStore(),
        transport: any AIHTTPTransporting,
        interpreter: AIInterpreterActor = AIInterpreterActor(),
        denylist: HardcodedDenylist = HardcodedDenylist(),
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path
    ) {
        let initialConfig = authority.currentConfigurationState().configuration
        let client = AIAuthorizedTransportClient(
            authority: authority,
            keychain: keychain,
            transport: transport,
            denylist: denylist
        )
        self.interpreter = interpreter
        self.authorizedSession = AuthorizedSession(authority: authority, client: client)
        self.denylist = denylist
        self.homeDirectory = homeDirectory
        self.mode = initialConfig.mode
        self.endpointURLString = initialConfig.endpointURL?.absoluteString ?? ""
        self.modelName = initialConfig.modelName
        self.keychainAccount = initialConfig.keychainAccount ?? ""
        self.onBeforeAuthorityCommit = nil
    }

    internal init(
        authority: AIConsentAndConfigurationAuthority,
        keychain: any AIKeychainStoring = InMemoryAIKeychainStore(),
        transport: any AIHTTPTransporting,
        interpreter: AIInterpreterActor = AIInterpreterActor(),
        denylist: HardcodedDenylist = HardcodedDenylist(),
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path,
        onBeforeAuthorityCommit: (@Sendable () async -> Void)?
    ) {
        let initialConfig = authority.currentConfigurationState().configuration
        let client = AIAuthorizedTransportClient(
            authority: authority,
            keychain: keychain,
            transport: transport,
            denylist: denylist
        )
        self.interpreter = interpreter
        self.authorizedSession = AuthorizedSession(authority: authority, client: client)
        self.denylist = denylist
        self.homeDirectory = homeDirectory
        self.mode = initialConfig.mode
        self.endpointURLString = initialConfig.endpointURL?.absoluteString ?? ""
        self.modelName = initialConfig.modelName
        self.keychainAccount = initialConfig.keychainAccount ?? ""
        self.onBeforeAuthorityCommit = onBeforeAuthorityCommit
    }

    private func invalidateConsentAndPreview() {
        pendingAuthorizedApproval = nil
        preparedPreview = nil
    }

    private func clearEvaluationAndDrafts() {
        evaluation = nil
        distilledDraft = nil
        distilledRuleJSONPreview = nil
    }

    private func cancelInFlightTaskOnly() {
        activeAuthorizedTask?.cancel()
        activeAuthorizedTask = nil
        activeAuthorizedTaskID = nil
        activeOfflineOperationID = nil
        isBusy = false
    }

    private func invalidateConsentPreviewAndInFlight(clearEvaluation: Bool) {
        invalidateConsentAndPreview()
        cancelInFlightTaskOnly()
        if clearEvaluation {
            clearEvaluationAndDrafts()
        }
    }

    private func currentDraftConfiguration() -> AIProviderConfiguration {
        guard mode != .off else {
            return .disabled
        }
        let trimmedURL = endpointURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        let parsedURL = trimmedURL.isEmpty ? nil : URL(string: trimmedURL)
        let trimmedAccount = keychainAccount.trimmingCharacters(in: .whitespacesAndNewlines)
        let account: String? = (mode == .remote && !trimmedAccount.isEmpty) ? trimmedAccount : nil
        return AIProviderConfiguration(
            mode: mode,
            endpointURL: parsedURL,
            modelName: modelName,
            keychainAccount: account
        )
    }

    /// 同步当前视图目标上下文：若目标发生变化，立即作废旧预览、旧单次许可、旧解释结果与草稿，并取消在途任务。
    public func syncTargetContext(_ target: AITargetSafetyContext) {
        if boundTargetContext != target {
            draftMutationEpoch &+= 1
            boundTargetContext = target
            invalidateConsentPreviewAndInFlight(clearEvaluation: true)
            errorMessage = nil
        }
    }

    /// 同步界面配置到权威边界与离线解释器，并返回当前配置代次。
    /// 若异步跨越期间发生草稿修改、目标切换或撤回，绝不将旧草稿写回权威配置。
    @discardableResult
    public func applyConfiguration() async -> UInt64 {
        let capturedEpoch = draftMutationEpoch
        let config = currentDraftConfiguration()
        let actorGeneration = await interpreter.updateConfiguration(config)
        await onBeforeAuthorityCommit?()
        guard let session = authorizedSession else {
            return actorGeneration
        }
        guard capturedEpoch == draftMutationEpoch else {
            return session.authority.currentConfigurationState().generation
        }
        let state = session.authority.currentConfigurationState()
        if state.configuration != config {
            return session.authority.updateConfiguration(config)
        }
        return state.generation
    }

    /// 纯本地离线模拟连通性诊断（强制绑定当前配置代次与单飞操作身份，绝不冲掉在途请求）。
    public func testConnectivityOfflineSimulation() async {
        guard !isBusy else {
            errorMessage = AIInterpreterError.policyBlocked(reason: "当前有正在进行的 AI 请求，请等待完成或取消").localizedDescription
            return
        }
        let operationID = UUID()
        let capturedEpoch = draftMutationEpoch
        activeOfflineOperationID = operationID
        isBusy = true
        errorMessage = nil
        defer {
            if activeOfflineOperationID == operationID {
                activeOfflineOperationID = nil
                isBusy = false
            }
        }

        let generation = await applyConfiguration()
        guard activeOfflineOperationID == operationID,
              capturedEpoch == draftMutationEpoch else {
            return
        }
        let diagnostic = await interpreter.diagnoseConnectivityOfflineSimulation(expectedGeneration: generation)
        guard activeOfflineOperationID == operationID,
              capturedEpoch == draftMutationEpoch else {
            return
        }
        connectivityDiagnostic = diagnostic
        errorMessage = nil
    }

    /// 在解释前生成脱敏请求预览快照（受控模式由权威边界直接派生，零代次漂移；旧任务不得覆盖撤回或新目标）。
    public func prepareEnvelopePreview(for target: AITargetSafetyContext) async {
        syncTargetContext(target)
        guard !isBusy else {
            errorMessage = AIInterpreterError.policyBlocked(reason: "当前有正在进行的 AI 请求，请等待完成或取消").localizedDescription
            return
        }
        draftMutationEpoch &+= 1
        let capturedEpoch = draftMutationEpoch
        pendingAuthorizedApproval = nil
        errorMessage = nil
        do {
            let preview: AIPreparedRequestPreview
            if let session = authorizedSession {
                _ = await applyConfiguration()
                guard capturedEpoch == draftMutationEpoch,
                      boundTargetContext == target else {
                    return
                }
                preview = try session.authority.prepareRequestPreview(
                    for: target,
                    locale: locale,
                    homeDirectory: homeDirectory
                )
            } else {
                preview = try await interpreter.previewRequestEnvelope(
                    for: target,
                    locale: locale,
                    homeDirectory: homeDirectory
                )
            }
            guard capturedEpoch == draftMutationEpoch,
                  boundTargetContext == target else {
                return
            }
            preparedPreview = preview
        } catch {
            guard capturedEpoch == draftMutationEpoch,
                  boundTargetContext == target else {
                return
            }
            preparedPreview = nil
            errorMessage = error.localizedDescription
        }
    }

    /// 为当前脱敏预览签发逐次一次性发送许可（强绑定当前目标、草稿配置与权威代次）。
    @discardableResult
    public func approveOneShotConsentForCurrentPreview(
        for target: AITargetSafetyContext? = nil,
        ttl: TimeInterval = 120
    ) -> Bool {
        pendingAuthorizedApproval = nil
        guard let session = authorizedSession else {
            errorMessage = AIInterpreterError.disabledOrUnconfigured(reason: "当前未启用受控传输客户端").localizedDescription
            return false
        }
        guard !isBusy else {
            errorMessage = AIInterpreterError.policyBlocked(reason: "当前有正在进行的 AI 请求，请等待完成或取消").localizedDescription
            return false
        }
        let effectiveTarget = target ?? boundTargetContext
        guard let effectiveTarget,
              boundTargetContext == effectiveTarget,
              let preview = preparedPreview,
              preview.targetContext == effectiveTarget else {
            errorMessage = AIInterpreterError.consentRequired.localizedDescription
            return false
        }
        let draft = currentDraftConfiguration()
        guard draft == session.authority.currentConfigurationState().configuration else {
            errorMessage = AIInterpreterError.disabledOrUnconfigured(reason: "配置已修改，请先刷新脱敏预览").localizedDescription
            return false
        }
        do {
            let token = try session.authority.issueConsent(for: preview, ttl: ttl)
            pendingAuthorizedApproval = PendingAuthorizedApproval(preview: preview, token: token)
            errorMessage = nil
            return true
        } catch {
            pendingAuthorizedApproval = nil
            errorMessage = error.localizedDescription
            return false
        }
    }

    /// 校验并一次性消费已授予的逐次许可，发起受控 AI 解释传输（强绑定传入目标，绝不接收外部 token/preview 绕过）。
    public func executeAuthorizedExplanation(for target: AITargetSafetyContext? = nil) async {
        guard !isBusy else {
            errorMessage = AIInterpreterError.policyBlocked(reason: "当前有正在进行的 AI 请求，请等待完成或取消").localizedDescription
            return
        }
        let consumedApproval = pendingAuthorizedApproval
        pendingAuthorizedApproval = nil

        guard let session = authorizedSession else {
            errorMessage = AIInterpreterError.disabledOrUnconfigured(reason: "当前未启用受控传输客户端").localizedDescription
            return
        }
        let effectiveTarget = target ?? boundTargetContext
        guard let effectiveTarget,
              boundTargetContext == effectiveTarget,
              let consumedApproval,
              preparedPreview == consumedApproval.preview,
              consumedApproval.preview.targetContext == effectiveTarget else {
            errorMessage = AIInterpreterError.consentRequired.localizedDescription
            return
        }
        let authorityState = session.authority.currentConfigurationState()
        guard currentDraftConfiguration() == authorityState.configuration,
              authorityState.generation == consumedApproval.token.configurationGeneration else {
            errorMessage = AIInterpreterError.disabledOrUnconfigured(reason: "配置已发生变化，请重新生成预览并授予单次许可").localizedDescription
            return
        }

        let capturedEpoch = draftMutationEpoch
        isBusy = true
        errorMessage = nil
        clearEvaluationAndDrafts()

        let taskID = UUID()
        let task = Task<AIRiskGateEvaluation, Error> {
            try await session.client.executeAuthorizedExplanation(
                preview: consumedApproval.preview,
                consent: consumedApproval.token,
                homeDirectory: homeDirectory
            )
        }
        activeAuthorizedTask = task
        activeAuthorizedTaskID = taskID

        defer {
            if activeAuthorizedTaskID == taskID {
                activeAuthorizedTask = nil
                activeAuthorizedTaskID = nil
                isBusy = false
            }
        }

        do {
            let result = try await task.value
            if activeAuthorizedTaskID == taskID,
               capturedEpoch == draftMutationEpoch,
               boundTargetContext == effectiveTarget {
                evaluation = result
                errorMessage = nil
            }
        } catch {
            if activeAuthorizedTaskID == taskID,
               capturedEpoch == draftMutationEpoch,
               boundTargetContext == effectiveTarget {
                clearEvaluationAndDrafts()
                errorMessage = error.localizedDescription
            }
        }
    }

    /// 取消在途受控解释请求并作废待消费单次许可与旧异步任务代次。
    public func cancelInFlightAuthorizedRequest() {
        draftMutationEpoch &+= 1
        pendingAuthorizedApproval = nil
        cancelInFlightTaskOnly()
        errorMessage = AIInterpreterError.networkFailure(reason: "请求已取消").localizedDescription
    }

    /// 立即取消在途请求、作废旧配置/预览任务、清空预览与许可、撤回权威层全部授权并切回 `.off`。
    public func revokeAllAuthorizedAccess() {
        draftMutationEpoch &+= 1
        invalidateConsentPreviewAndInFlight(clearEvaluation: true)
        authorizedSession?.authority.revokeAllAndDisable()
        mode = .off
        errorMessage = nil
    }

    private func isCurrentOfflineOperation(
        _ operationID: UUID,
        epoch: UInt64,
        target: AITargetSafetyContext
    ) -> Bool {
        activeOfflineOperationID == operationID
            && epoch == draftMutationEpoch
            && boundTargetContext == target
    }

    /// 执行纯本地离线模拟解释（仅在开始时绑定当前目标，跨挂起严格核对操作身份、代次与目标所有权）。
    public func explainTargetOfflineSimulation(_ target: AITargetSafetyContext) async {
        guard !isBusy else {
            errorMessage = AIInterpreterError.policyBlocked(reason: "当前有正在进行的 AI 请求，请等待完成或取消").localizedDescription
            return
        }
        syncTargetContext(target)
        let operationID = UUID()
        let capturedEpoch = draftMutationEpoch
        activeOfflineOperationID = operationID
        isBusy = true
        errorMessage = nil
        clearEvaluationAndDrafts()
        defer {
            if activeOfflineOperationID == operationID {
                activeOfflineOperationID = nil
                isBusy = false
            }
        }

        let generation = await applyConfiguration()
        guard isCurrentOfflineOperation(operationID, epoch: capturedEpoch, target: target) else {
            return
        }

        do {
            let preview = try await interpreter.previewRequestEnvelope(
                for: target,
                locale: locale,
                homeDirectory: homeDirectory
            )
            guard isCurrentOfflineOperation(operationID, epoch: capturedEpoch, target: target) else {
                return
            }
            preparedPreview = preview

            let result = try await interpreter.explainOfflineSimulation(
                preparedPreview: preview,
                expectedGeneration: generation,
                homeDirectory: homeDirectory
            )
            guard isCurrentOfflineOperation(operationID, epoch: capturedEpoch, target: target) else {
                return
            }
            evaluation = result
            errorMessage = nil
        } catch {
            if isCurrentOfflineOperation(operationID, epoch: capturedEpoch, target: target) {
                errorMessage = error.localizedDescription
            }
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
