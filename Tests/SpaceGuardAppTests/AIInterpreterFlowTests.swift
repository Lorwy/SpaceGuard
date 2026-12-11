import Foundation
import SpaceGuardAI
import SpaceGuardCore
import SwiftUI
import XCTest
@testable import SpaceGuardApp

// MARK: - 纯内存受控传输替身（零真实公网、零系统 Keychain、零磁盘删除）

private final class StubAIHTTPTransport: AIHTTPTransporting, @unchecked Sendable {
    private let lock = NSLock()
    private var nextResult: Result<AIHTTPResponse, AIInterpreterError>
    private(set) var callCount: Int = 0
    private(set) var lastAuthorizationHeader: String?

    init(
        result: Result<AIHTTPResponse, AIInterpreterError> = .success(
            AIHTTPResponse(statusCode: 200, body: Data("{}".utf8))
        )
    ) {
        self.nextResult = result
    }

    func setResult(_ result: Result<AIHTTPResponse, AIInterpreterError>) {
        lock.withLock { nextResult = result }
    }

    func start(
        _ request: URLRequest,
        maxBytes: Int,
        timeoutSeconds: TimeInterval,
        mode: AIProviderMode,
        allowedHosts: Set<String>,
        completion: @escaping @Sendable (Result<AIHTTPResponse, Error>) -> Void
    ) -> @Sendable () -> Void {
        _ = maxBytes
        _ = timeoutSeconds
        _ = mode
        _ = allowedHosts
        let result = lock.withLock { () -> Result<AIHTTPResponse, AIInterpreterError> in
            callCount += 1
            lastAuthorizationHeader = request.value(forHTTPHeaderField: "Authorization")
            return nextResult
        }
        switch result {
        case .success(let response):
            let resolvedResponse = AIHTTPResponse(
                statusCode: response.statusCode,
                body: response.body,
                finalURL: response.finalURL ?? request.url,
                expectedContentLength: response.expectedContentLength
            )
            completion(.success(resolvedResponse))
        case .failure(let error):
            completion(.failure(error))
        }
        return {}
    }
}

private final class CancellableSuspendingAIHTTPTransport: AIHTTPTransporting, @unchecked Sendable {
    private let lock = NSLock()
    private var pendingCompletion: (@Sendable (Result<AIHTTPResponse, Error>) -> Void)?
    private(set) var startCount: Int = 0
    private(set) var cancellationCount: Int = 0

    func start(
        _ request: URLRequest,
        maxBytes: Int,
        timeoutSeconds: TimeInterval,
        mode: AIProviderMode,
        allowedHosts: Set<String>,
        completion: @escaping @Sendable (Result<AIHTTPResponse, Error>) -> Void
    ) -> @Sendable () -> Void {
        _ = request
        _ = maxBytes
        _ = timeoutSeconds
        _ = mode
        _ = allowedHosts
        lock.withLock {
            startCount += 1
            pendingCompletion = completion
        }
        return { [weak self] in
            guard let self else { return }
            let callback = self.lock.withLock { () -> (@Sendable (Result<AIHTTPResponse, Error>) -> Void)? in
                self.cancellationCount += 1
                let current = self.pendingCompletion
                self.pendingCompletion = nil
                return current
            }
            callback?(.failure(AIInterpreterError.networkFailure(reason: "已取消")))
        }
    }
}

final class AIInterpreterFlowTests: XCTestCase {
    private static let testHome = "/Users/alice"

    private func makeSSHKeyTarget() -> AITargetSafetyContext {
        let observed = Date(timeIntervalSince1970: 1_700_000_000)
        return AITargetSafetyContext(
            rawPath: "\(Self.testHome)/.ssh/id_ed25519",
            isDirectory: false,
            nodeType: .regularFile,
            allocatedBytes: 4096,
            logicalBytes: 2048,
            fileCount: 1,
            extensionHistogram: ["key": 1],
            sampleEntries: ["id_ed25519"],
            timestamps: TimestampSet(modifiedAt: observed, firstSeenAt: observed),
            gitStatusSummary: nil,
            baselineClientRisk: .r1,
            hasVerifiedTargetBinding: true,
            hasTrustedEvidence: true
        )
    }

    private func makeResponseJSON(suggestedRisk: RiskLevel = .r0) throws -> Data {
        let payload: [String: Any] = [
            "schemaVersion": "1.0",
            "ownerApp": "OpenSSH",
            "category": "user_data",
            "purpose": "SSH 私钥凭证",
            "deleteConsequence": "将永久丢失远程登录凭证",
            "suggestedRisk": suggestedRisk.rawValue,
            "confidence": 0.92,
            "recommendedAction": "trash_candidate"
        ]
        return try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
    }

    @MainActor
    func testAuthorizedExplanationRequiresExplicitOneShotConsentAndEnforcesRiskOnlyUpward() async throws {
        let authority = AIConsentAndConfigurationAuthority()
        let responseBody = try makeResponseJSON(suggestedRisk: .r0)
        let transport = StubAIHTTPTransport(result: .success(AIHTTPResponse(statusCode: 200, body: responseBody)))
        let vm = AIInterpreterViewModel(
            authority: authority,
            keychain: InMemoryAIKeychainStore(),
            transport: transport,
            denylist: HardcodedDenylist(homeDirectory: Self.testHome),
            homeDirectory: Self.testHome
        )
        let target = makeSSHKeyTarget()

        vm.mode = .local
        vm.endpointURLString = "http://127.0.0.1:11434/v1/chat/completions"
        vm.modelName = "qwen2.5-coder"
        await vm.prepareEnvelopePreview(for: target)
        XCTAssertNotNil(vm.preparedPreview)
        XCTAssertFalse(vm.hasPendingOneShotConsent)

        // 1. 未批准单次许可时直接执行：必须被拦截且传输 0 次调用
        await vm.executeAuthorizedExplanation()
        XCTAssertEqual(transport.callCount, 0)
        XCTAssertNotNil(vm.errorMessage)
        XCTAssertNil(vm.evaluation)

        // 2. 批准单次许可并执行：触发 1 次传输，且 R0 被客户端门禁强制升为 R4
        XCTAssertTrue(vm.approveOneShotConsentForCurrentPreview())
        XCTAssertTrue(vm.hasPendingOneShotConsent)
        XCTAssertTrue(vm.canExecuteAuthorizedExplanation)

        await vm.executeAuthorizedExplanation()
        XCTAssertEqual(transport.callCount, 1)
        XCTAssertNil(vm.errorMessage)
        XCTAssertFalse(vm.hasPendingOneShotConsent)
        let eval = try XCTUnwrap(vm.evaluation)
        XCTAssertEqual(eval.suggestedRisk, .r0)
        XCTAssertEqual(eval.effectiveRisk, .r4)
        XCTAssertTrue(eval.wasElevatedByClient)

        // 3. 未重新批准再次执行：一次性消费拦截，传输仍为 1 次
        await vm.executeAuthorizedExplanation()
        XCTAssertEqual(transport.callCount, 1)
        XCTAssertNotNil(vm.errorMessage)
    }

    @MainActor
    func testEditingDraftOrChangingTargetInvalidatesConsentWithZeroTransportCalls() async throws {
        let authority = AIConsentAndConfigurationAuthority()
        let transport = StubAIHTTPTransport()
        let vm = AIInterpreterViewModel(
            authority: authority,
            keychain: InMemoryAIKeychainStore(),
            transport: transport,
            denylist: HardcodedDenylist(homeDirectory: Self.testHome),
            homeDirectory: Self.testHome
        )
        let targetA = makeSSHKeyTarget()
        let targetB = AITargetSafetyContext(
            rawPath: "\(Self.testHome)/Library/Caches/com.example.demo",
            nodeType: .directory,
            allocatedBytes: 8192,
            logicalBytes: 4096,
            fileCount: 3
        )

        vm.mode = .local
        vm.endpointURLString = "http://127.0.0.1:11434/v1/chat/completions"
        vm.modelName = "llama3"
        await vm.prepareEnvelopePreview(for: targetA)
        XCTAssertTrue(vm.approveOneShotConsentForCurrentPreview())
        XCTAssertTrue(vm.hasPendingOneShotConsent)

        // 修改草稿字段立即作废许可与预览
        vm.modelName = "qwen2.5"
        XCTAssertFalse(vm.hasPendingOneShotConsent)
        XCTAssertNil(vm.preparedPreview)
        await vm.executeAuthorizedExplanation()
        XCTAssertEqual(transport.callCount, 0)

        // 重新预览目标 A 并批准，随后切换目标 B 再次预览 -> 原许可作废
        await vm.prepareEnvelopePreview(for: targetA)
        XCTAssertTrue(vm.approveOneShotConsentForCurrentPreview())
        await vm.prepareEnvelopePreview(for: targetB)
        XCTAssertFalse(vm.hasPendingOneShotConsent)
        await vm.executeAuthorizedExplanation()
        XCTAssertEqual(transport.callCount, 0)
    }

    @MainActor
    func testRevokeAllAndCancelInFlightImmediatelyCancelsTransportAndDisablesMode() async throws {
        let authority = AIConsentAndConfigurationAuthority()
        let transport = CancellableSuspendingAIHTTPTransport()
        let vm = AIInterpreterViewModel(
            authority: authority,
            keychain: InMemoryAIKeychainStore(),
            transport: transport,
            denylist: HardcodedDenylist(homeDirectory: Self.testHome),
            homeDirectory: Self.testHome
        )
        let target = makeSSHKeyTarget()

        vm.mode = .local
        vm.endpointURLString = "http://127.0.0.1:11434/v1/chat/completions"
        vm.modelName = "qwen2.5"
        await vm.prepareEnvelopePreview(for: target)
        XCTAssertTrue(vm.approveOneShotConsentForCurrentPreview())

        let execTask = Task {
            await vm.executeAuthorizedExplanation()
        }
        for _ in 0..<20 where transport.startCount == 0 {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(transport.startCount, 1)

        // 在途一键撤回全部授权并关闭
        vm.revokeAllAuthorizedAccess()
        await execTask.value

        XCTAssertEqual(transport.cancellationCount, 1)
        XCTAssertEqual(vm.mode, .off)
        XCTAssertEqual(authority.currentConfigurationState().configuration.mode, .off)
        XCTAssertFalse(vm.isBusy)
        XCTAssertFalse(vm.hasPendingOneShotConsent)
        XCTAssertNil(vm.preparedPreview)
        XCTAssertNil(vm.evaluation)
    }

    @MainActor
    func testOfflineDefaultViewModelRemainsDisabledForAuthorizedTransport() async throws {
        let vm = AIInterpreterViewModel()
        XCTAssertFalse(vm.isAuthorizedTransportEnabled)
        XCTAssertFalse(vm.canApproveOneShotConsent)
        XCTAssertFalse(vm.canExecuteAuthorizedExplanation)

        await vm.executeAuthorizedExplanation()
        XCTAssertNotNil(vm.errorMessage)
        XCTAssertNil(vm.evaluation)
    }

    @MainActor
    func testStaleConfigOrPreviewTaskCannotOverwriteRevokedMode() async throws {
        let authority = AIConsentAndConfigurationAuthority()
        let transport = StubAIHTTPTransport()
        let vm = AIInterpreterViewModel(
            authority: authority,
            keychain: InMemoryAIKeychainStore(),
            transport: transport,
            homeDirectory: Self.testHome
        )
        let target = makeSSHKeyTarget()

        vm.mode = .local
        vm.endpointURLString = "http://127.0.0.1:11434/v1/chat/completions"
        vm.modelName = "qwen2.5"

        // 启动旧配置/预览任务（让其先抓取 .local 草稿并挂起在 actor 边界），随后立即撤回全部授权
        let staleConfigTask = Task {
            await vm.applyConfiguration()
        }
        let stalePreviewTask = Task {
            await vm.prepareEnvelopePreview(for: target)
        }
        await Task.yield()
        vm.revokeAllAuthorizedAccess()

        _ = await staleConfigTask.value
        await stalePreviewTask.value

        XCTAssertEqual(vm.mode, .off)
        XCTAssertEqual(authority.currentConfigurationState().configuration.mode, .off)
        XCTAssertNil(authority.currentConfigurationState().configuration.endpointURL)
        XCTAssertNil(vm.preparedPreview)
        XCTAssertFalse(vm.hasPendingOneShotConsent)
    }

    @MainActor
    func testReusedViewTargetChangeInvalidatesConsentAndRejectsExecutionForNewTarget() async throws {
        let authority = AIConsentAndConfigurationAuthority()
        let responseBody = try makeResponseJSON(suggestedRisk: .r1)
        let transport = StubAIHTTPTransport(result: .success(AIHTTPResponse(statusCode: 200, body: responseBody)))
        let vm = AIInterpreterViewModel(
            authority: authority,
            keychain: InMemoryAIKeychainStore(),
            transport: transport,
            denylist: HardcodedDenylist(homeDirectory: Self.testHome),
            homeDirectory: Self.testHome
        )
        let targetA = makeSSHKeyTarget()
        let targetB = AITargetSafetyContext(
            rawPath: "\(Self.testHome)/Library/Caches/com.example.other",
            nodeType: .directory,
            allocatedBytes: 4096,
            logicalBytes: 2048,
            fileCount: 2
        )

        vm.mode = .local
        vm.endpointURLString = "http://127.0.0.1:11434/v1/chat/completions"
        vm.modelName = "qwen2.5"
        await vm.prepareEnvelopePreview(for: targetA)
        XCTAssertTrue(vm.approveOneShotConsentForCurrentPreview(for: targetA))
        XCTAssertTrue(vm.hasPendingOneShotConsent)

        // 1. 即使尚未调用 syncTargetContext，直接以新目标 targetB 调用执行入口也必须拒绝且零传输
        await vm.executeAuthorizedExplanation(for: targetB)
        XCTAssertEqual(transport.callCount, 0)
        XCTAssertNotNil(vm.errorMessage)
        XCTAssertFalse(vm.hasPendingOneShotConsent)

        // 2. 重新为 targetA 批准后，视图复用到 targetB 调用 syncTargetContext(targetB) 立即作废旧预览与旧许可
        await vm.prepareEnvelopePreview(for: targetA)
        XCTAssertTrue(vm.approveOneShotConsentForCurrentPreview(for: targetA))
        vm.syncTargetContext(targetB)
        XCTAssertFalse(vm.hasPendingOneShotConsent)
        XCTAssertNil(vm.preparedPreview)

        await vm.executeAuthorizedExplanation(for: targetB)
        XCTAssertEqual(transport.callCount, 0)
    }

    @MainActor
    func testTargetChangeClearsEvaluationDraftsAndCancelsInFlightAndModeOffResetsBusy() async throws {
        let authority = AIConsentAndConfigurationAuthority()
        let responseBody = try makeResponseJSON(suggestedRisk: .r1)
        let stubTransport = StubAIHTTPTransport(result: .success(AIHTTPResponse(statusCode: 200, body: responseBody)))
        let vm = AIInterpreterViewModel(
            authority: authority,
            keychain: InMemoryAIKeychainStore(),
            transport: stubTransport,
            denylist: HardcodedDenylist(homeDirectory: Self.testHome),
            homeDirectory: Self.testHome
        )
        let targetA = makeSSHKeyTarget()
        let observed = Date(timeIntervalSince1970: 1_700_000_000)
        let targetB = AITargetSafetyContext(
            rawPath: "\(Self.testHome)/Library/Caches/com.example.other",
            isDirectory: true,
            nodeType: .directory,
            allocatedBytes: 4096,
            logicalBytes: 2048,
            fileCount: 2,
            timestamps: TimestampSet(modifiedAt: observed, firstSeenAt: observed),
            baselineClientRisk: .r1,
            hasVerifiedTargetBinding: true,
            hasTrustedEvidence: true
        )

        // 1. targetB 产出评估与规则草稿后切换至 targetA -> 旧结果与旧草稿必须立即清空
        vm.mode = .local
        vm.endpointURLString = "http://127.0.0.1:11434/v1/chat/completions"
        vm.modelName = "qwen2.5"
        await vm.prepareEnvelopePreview(for: targetB)
        XCTAssertTrue(vm.approveOneShotConsentForCurrentPreview(for: targetB))
        await vm.executeAuthorizedExplanation(for: targetB)
        XCTAssertNotNil(vm.evaluation)
        vm.previewDistilledLocalRule()
        XCTAssertNotNil(vm.distilledDraft)
        XCTAssertNotNil(vm.distilledRuleJSONPreview)

        vm.syncTargetContext(targetA)
        XCTAssertNil(vm.evaluation)
        XCTAssertNil(vm.distilledDraft)
        XCTAssertNil(vm.distilledRuleJSONPreview)
        XCTAssertNil(vm.preparedPreview)
        XCTAssertFalse(vm.hasPendingOneShotConsent)

        // 2. 在途请求中：切换目标应立即取消在途请求且不发布旧结果；模式 Picker 切回 .off 应立即清 isBusy 并撤回授权
        let suspendingTransport = CancellableSuspendingAIHTTPTransport()
        let liveVM = AIInterpreterViewModel(
            authority: authority,
            keychain: InMemoryAIKeychainStore(),
            transport: suspendingTransport,
            homeDirectory: Self.testHome
        )
        liveVM.mode = .local
        liveVM.endpointURLString = "http://127.0.0.1:11434/v1/chat/completions"
        liveVM.modelName = "qwen2.5"
        await liveVM.prepareEnvelopePreview(for: targetA)
        XCTAssertTrue(liveVM.approveOneShotConsentForCurrentPreview(for: targetA))

        let inFlightTask = Task {
            await liveVM.executeAuthorizedExplanation(for: targetA)
        }
        for _ in 0..<20 where suspendingTransport.startCount == 0 {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(suspendingTransport.startCount, 1)
        XCTAssertTrue(liveVM.isBusy)

        // 模拟用户通过 Picker 直接将 mode 切为 .off
        liveVM.mode = .off
        XCTAssertFalse(liveVM.isBusy)
        XCTAssertEqual(suspendingTransport.cancellationCount, 1)
        XCTAssertEqual(authority.currentConfigurationState().configuration.mode, .off)
        await inFlightTask.value
        XCTAssertFalse(liveVM.isBusy)
        XCTAssertNil(liveVM.evaluation)
    }

    @MainActor
    func testOfflineExplanationStaleTaskCannotRebindTargetOrClearNewerBusy() async throws {
        final class SuspendingOfflineSimulator: AIOfflineSimulationProviding, @unchecked Sendable {
            private let lock = NSLock()
            private var continuations: [CheckedContinuation<Data, Error>] = []

            var pendingCount: Int {
                lock.withLock { continuations.count }
            }

            func simulateResponse(requestData: Data, configuration: AIProviderConfiguration) async throws -> Data {
                _ = requestData
                _ = configuration
                return try await withCheckedThrowingContinuation { cont in
                    lock.withLock {
                        continuations.append(cont)
                    }
                }
            }

            func simulateConnectivityCheck(configuration: AIProviderConfiguration) async throws {
                _ = configuration
            }

            func resumeNext(with result: Result<Data, Error>) {
                let cont = lock.withLock { () -> CheckedContinuation<Data, Error>? in
                    guard !continuations.isEmpty else { return nil }
                    return continuations.removeFirst()
                }
                cont?.resume(with: result)
            }
        }

        let simulator = SuspendingOfflineSimulator()
        let actor = AIInterpreterActor(
            offlineSimulator: simulator,
            denylist: HardcodedDenylist(homeDirectory: Self.testHome)
        )
        let vm = AIInterpreterViewModel(
            interpreter: actor,
            denylist: HardcodedDenylist(homeDirectory: Self.testHome),
            homeDirectory: Self.testHome
        )
        let targetA = makeSSHKeyTarget()
        let observed = Date(timeIntervalSince1970: 1_700_000_000)
        let targetB = AITargetSafetyContext(
            rawPath: "\(Self.testHome)/Library/Caches/com.example.newer",
            isDirectory: true,
            nodeType: .directory,
            allocatedBytes: 4096,
            logicalBytes: 2048,
            fileCount: 2,
            timestamps: TimestampSet(modifiedAt: observed, firstSeenAt: observed),
            baselineClientRisk: .r1,
            hasVerifiedTargetBinding: true,
            hasTrustedEvidence: true
        )

        vm.mode = .local
        vm.endpointURLString = "http://127.0.0.1:11434/v1/chat/completions"
        vm.modelName = "qwen2.5"

        // 1. 启动 targetA 离线解释并等待其挂起
        let taskA = Task {
            await vm.explainTargetOfflineSimulation(targetA)
        }
        for _ in 0..<40 where simulator.pendingCount < 1 {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(simulator.pendingCount, 1)
        XCTAssertTrue(vm.isBusy)

        // 2. 切换目标至 targetB 并启动较新的 targetB 离线解释
        vm.syncTargetContext(targetB)
        XCTAssertFalse(vm.isBusy)
        let taskB = Task {
            await vm.explainTargetOfflineSimulation(targetB)
        }
        for _ in 0..<40 where simulator.pendingCount < 2 {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(simulator.pendingCount, 2)
        XCTAssertTrue(vm.isBusy)

        // 3. 让旧任务 targetA 先返回 -> 绝不覆盖 targetB 绑定、绝不发布结果、绝不冲掉 targetB 的 isBusy
        let responseA = try makeResponseJSON(suggestedRisk: .r0)
        simulator.resumeNext(with: .success(responseA))
        await taskA.value
        XCTAssertEqual(vm.boundTargetContext, targetB)
        XCTAssertTrue(vm.isBusy)
        XCTAssertNil(vm.evaluation)

        // 4. 让较新任务 targetB 返回 -> 正常发布结果并结束 isBusy
        let responseB = try makeResponseJSON(suggestedRisk: .r1)
        simulator.resumeNext(with: .success(responseB))
        await taskB.value
        XCTAssertFalse(vm.isBusy)
        XCTAssertEqual(vm.boundTargetContext, targetB)
        XCTAssertEqual(vm.evaluation?.effectiveRisk, .r1)
        XCTAssertNil(vm.errorMessage)
    }
}
