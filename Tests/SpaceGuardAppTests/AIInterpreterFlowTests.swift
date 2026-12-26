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

private struct DeterministicSignalTimeoutError: Error, LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// 共享受锁单终态等待门：保证无论“信号 / 超时 / 取消”与“continuation 登记”谁先发生，
/// 均恰好以单一终态完成一次 `CheckedContinuation`，绝不遗漏唤醒或二次恢复。
private final class BoundedSignalGate: @unchecked Sendable {
    private enum State {
        case pending
        case waiting(CheckedContinuation<Void, Error>)
        case completed(Result<Void, Error>)
    }

    private let lock = NSLock()
    private var state: State = .pending

    func register(_ continuation: CheckedContinuation<Void, Error>) {
        let immediate: Result<Void, Error>? = lock.withLock {
            switch state {
            case .pending:
                state = .waiting(continuation)
                return nil
            case .waiting:
                return nil
            case .completed(let result):
                return result
            }
        }
        if let immediate {
            continuation.resume(with: immediate)
        }
    }

    func complete(with result: Result<Void, Error>) {
        let continuation: CheckedContinuation<Void, Error>? = lock.withLock {
            switch state {
            case .pending:
                state = .completed(result)
                return nil
            case .waiting(let cont):
                state = .completed(result)
                return cont
            case .completed:
                return nil
            }
        }
        continuation?.resume(with: result)
    }
}

private func awaitSignalWithTimeout(
    description: String,
    timeoutSeconds: TimeInterval = 2.0,
    enqueue: @escaping @Sendable (_ waiterID: UUID, _ gate: BoundedSignalGate) -> Bool,
    removeWaiter: @escaping @Sendable (_ waiterID: UUID) -> BoundedSignalGate?
) async throws {
    let waiterID = UUID()
    let gate = BoundedSignalGate()
    if enqueue(waiterID, gate) {
        return
    }
    try await withTaskCancellationHandler {
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                try await withCheckedThrowingContinuation { cont in
                    gate.register(cont)
                }
            }
            group.addTask {
                try await Task.sleep(for: .seconds(timeoutSeconds))
                let error = DeterministicSignalTimeoutError(message: "\(description)（\(timeoutSeconds)s 超时）")
                if let pendingGate = removeWaiter(waiterID) {
                    pendingGate.complete(with: .failure(error))
                } else {
                    gate.complete(with: .failure(error))
                }
                throw error
            }
            _ = try await group.next()
            group.cancelAll()
        }
    } onCancel: {
        if let pendingGate = removeWaiter(waiterID) {
            pendingGate.complete(with: .failure(CancellationError()))
        } else {
            gate.complete(with: .failure(CancellationError()))
        }
    }
}

private final class CancellableSuspendingAIHTTPTransport: AIHTTPTransporting, @unchecked Sendable {
    private let lock = NSLock()
    private var pendingCompletion: (@Sendable (Result<AIHTTPResponse, Error>) -> Void)?
    private var lastRequestURL: URL?
    private var startedWaiters: [(id: UUID, gate: BoundedSignalGate)] = []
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
        _ = maxBytes
        _ = timeoutSeconds
        _ = mode
        _ = allowedHosts
        let waiters = lock.withLock { () -> [BoundedSignalGate] in
            startCount += 1
            lastRequestURL = request.url
            pendingCompletion = completion
            let currentWaiters = startedWaiters.map(\.gate)
            startedWaiters.removeAll()
            return currentWaiters
        }
        waiters.forEach { $0.complete(with: .success(())) }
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

    func waitUntilStarted(timeoutSeconds: TimeInterval = 2.0) async throws {
        try await awaitSignalWithTimeout(
            description: "等待 AIHTTPTransport 启动请求",
            timeoutSeconds: timeoutSeconds,
            enqueue: { [self] waiterID, gate in
                lock.withLock {
                    if startCount > 0 {
                        return true
                    }
                    startedWaiters.append((id: waiterID, gate: gate))
                    return false
                }
            },
            removeWaiter: { [self] waiterID in
                lock.withLock {
                    guard let idx = startedWaiters.firstIndex(where: { $0.id == waiterID }) else { return nil }
                    return startedWaiters.remove(at: idx).gate
                }
            }
        )
    }

    func resume(with result: Result<AIHTTPResponse, Error>) {
        let (callback, requestURL) = lock.withLock { () -> ((@Sendable (Result<AIHTTPResponse, Error>) -> Void)?, URL?) in
            let current = pendingCompletion
            pendingCompletion = nil
            return (current, lastRequestURL)
        }
        switch result {
        case .success(let response):
            let resolved = AIHTTPResponse(
                statusCode: response.statusCode,
                body: response.body,
                finalURL: response.finalURL ?? requestURL,
                expectedContentLength: response.expectedContentLength
            )
            callback?(.success(resolved))
        case .failure:
            callback?(result)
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
        try await transport.waitUntilStarted()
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
        final class CommitBarrier: @unchecked Sendable {
            private let lock = NSLock()
            private var enteredCount = 0
            private var enteredWaiters: [(id: UUID, gate: BoundedSignalGate)] = []
            private var isReleased = false
            private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

            func enterAndPause() async {
                let matched: [BoundedSignalGate] = lock.withLock {
                    enteredCount += 1
                    guard enteredCount >= 2 else { return [] }
                    let pending = enteredWaiters.map(\.gate)
                    enteredWaiters.removeAll()
                    return pending
                }
                matched.forEach { $0.complete(with: .success(())) }
                await withCheckedContinuation { cont in
                    let shouldResume = lock.withLock { () -> Bool in
                        if isReleased { return true }
                        releaseWaiters.append(cont)
                        return false
                    }
                    if shouldResume {
                        cont.resume()
                    }
                }
            }

            func waitUntilBothEntered(timeoutSeconds: TimeInterval = 2.0) async throws {
                try await awaitSignalWithTimeout(
                    description: "等待旧配置与预览任务同时抵达权威提交边界",
                    timeoutSeconds: timeoutSeconds,
                    enqueue: { [self] waiterID, gate in
                        lock.withLock {
                            if enteredCount >= 2 { return true }
                            enteredWaiters.append((id: waiterID, gate: gate))
                            return false
                        }
                    },
                    removeWaiter: { [self] waiterID in
                        lock.withLock {
                            guard let idx = enteredWaiters.firstIndex(where: { $0.id == waiterID }) else { return nil }
                            return enteredWaiters.remove(at: idx).gate
                        }
                    }
                )
            }

            func release() {
                let pending = lock.withLock { () -> (entered: [BoundedSignalGate], release: [CheckedContinuation<Void, Never>]) in
                    isReleased = true
                    let e = enteredWaiters.map(\.gate)
                    enteredWaiters.removeAll()
                    let r = releaseWaiters
                    releaseWaiters.removeAll()
                    return (e, r)
                }
                pending.entered.forEach { $0.complete(with: .failure(CancellationError())) }
                pending.release.forEach { $0.resume() }
            }
        }

        let authority = AIConsentAndConfigurationAuthority()
        let transport = StubAIHTTPTransport()
        let barrier = CommitBarrier()
        let vm = AIInterpreterViewModel(
            authority: authority,
            keychain: InMemoryAIKeychainStore(),
            transport: transport,
            homeDirectory: Self.testHome,
            onBeforeAuthorityCommit: {
                await barrier.enterAndPause()
            }
        )
        let target = makeSSHKeyTarget()

        vm.mode = .local
        vm.endpointURLString = "http://127.0.0.1:11434/v1/chat/completions"
        vm.modelName = "qwen2.5"

        // 启动旧配置/预览任务并确定性等待其跨过 actor 更新停留在提交边界，随后再撤回全部授权
        let staleConfigTask = Task {
            await vm.applyConfiguration()
        }
        let stalePreviewTask = Task {
            await vm.prepareEnvelopePreview(for: target)
        }
        defer {
            barrier.release()
            staleConfigTask.cancel()
            stalePreviewTask.cancel()
        }
        try await barrier.waitUntilBothEntered()
        vm.revokeAllAuthorizedAccess()
        barrier.release()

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
        try await suspendingTransport.waitUntilStarted()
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
            private var pendingWaiters: [(id: UUID, targetCount: Int, gate: BoundedSignalGate)] = []

            var pendingCount: Int {
                lock.withLock { continuations.count }
            }

            func simulateResponse(requestData: Data, configuration: AIProviderConfiguration) async throws -> Data {
                _ = requestData
                _ = configuration
                return try await withCheckedThrowingContinuation { cont in
                    let readyWaiters = lock.withLock { () -> [BoundedSignalGate] in
                        continuations.append(cont)
                        let currentCount = continuations.count
                        let matched = pendingWaiters.filter { currentCount >= $0.targetCount }.map(\.gate)
                        pendingWaiters.removeAll { currentCount >= $0.targetCount }
                        return matched
                    }
                    readyWaiters.forEach { $0.complete(with: .success(())) }
                }
            }

            func waitUntilPendingCount(atLeast targetCount: Int, timeoutSeconds: TimeInterval = 2.0) async throws {
                try await awaitSignalWithTimeout(
                    description: "等待离线模拟器挂起数量 >= \(targetCount)",
                    timeoutSeconds: timeoutSeconds,
                    enqueue: { [self] waiterID, gate in
                        lock.withLock {
                            if continuations.count >= targetCount {
                                return true
                            }
                            pendingWaiters.append((id: waiterID, targetCount: targetCount, gate: gate))
                            return false
                        }
                    },
                    removeWaiter: { [self] waiterID in
                        lock.withLock {
                            guard let idx = pendingWaiters.firstIndex(where: { $0.id == waiterID }) else { return nil }
                            return pendingWaiters.remove(at: idx).gate
                        }
                    }
                )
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
        try await simulator.waitUntilPendingCount(atLeast: 1)
        XCTAssertEqual(simulator.pendingCount, 1)
        XCTAssertTrue(vm.isBusy)

        // 2. 切换目标至 targetB 并启动较新的 targetB 离线解释
        vm.syncTargetContext(targetB)
        XCTAssertFalse(vm.isBusy)
        let taskB = Task {
            await vm.explainTargetOfflineSimulation(targetB)
        }
        try await simulator.waitUntilPendingCount(atLeast: 2)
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

    @MainActor
    func testConnectivityAndSameTargetPreviewAreBlockedDuringInFlightAuthorizedRequest() async throws {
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
        let originalPreview = try XCTUnwrap(vm.preparedPreview)
        XCTAssertTrue(vm.approveOneShotConsentForCurrentPreview(for: target))

        let inFlightTask = Task {
            await vm.executeAuthorizedExplanation(for: target)
        }
        try await transport.waitUntilStarted()
        XCTAssertTrue(vm.isBusy)

        // 1. 在途受控传输期间触发连通性诊断 -> 必须被单飞互斥拒绝，不得冲掉 isBusy 或发布诊断
        await vm.testConnectivityOfflineSimulation()
        XCTAssertTrue(vm.isBusy)
        XCTAssertNil(vm.connectivityDiagnostic)

        // 2. 在途受控传输期间触发同目标预览 -> 必须被单飞互斥拒绝，不得递增代次丢弃在途结果
        await vm.prepareEnvelopePreview(for: target)
        XCTAssertTrue(vm.isBusy)
        XCTAssertEqual(vm.preparedPreview, originalPreview)

        // 3. 放行在途传输 -> 正常发布评估结果并清除临时拦截提示
        let responseBody = try makeResponseJSON(suggestedRisk: .r1)
        transport.resume(with: .success(AIHTTPResponse(statusCode: 200, body: responseBody)))
        await inFlightTask.value

        XCTAssertFalse(vm.isBusy)
        XCTAssertNotNil(vm.evaluation)
        XCTAssertNil(vm.errorMessage)
    }

    @MainActor
    func testBoundedDeterministicWaitersFailFastOnTimeoutAndCleanUpWaiters() async throws {
        let transport = CancellableSuspendingAIHTTPTransport()
        do {
            try await transport.waitUntilStarted(timeoutSeconds: 0.05)
            XCTFail("未启动请求时有限超时等待必须抛出错误")
        } catch is DeterministicSignalTimeoutError {
            // 期望快速超时退出，绝不挂死
        }

        // 超时清理后后续真实启动仍可正常唤醒其他等待者
        let waiterTask = Task {
            try await transport.waitUntilStarted(timeoutSeconds: 1.0)
        }
        _ = transport.start(
            URLRequest(url: URL(string: "http://127.0.0.1:11434")!),
            maxBytes: 1024,
            timeoutSeconds: 5,
            mode: .local,
            allowedHosts: ["127.0.0.1"],
            completion: { _ in }
        )
        try await waiterTask.value

        // 取消/超时先于 continuation 登记的确定性回归：晚登记必须立即收到终态错误，绝不挂起；后续信号不二次恢复
        let preCancelledGate = BoundedSignalGate()
        preCancelledGate.complete(with: .failure(CancellationError()))
        do {
            try await withCheckedThrowingContinuation { cont in
                preCancelledGate.register(cont)
            }
            XCTFail("取消先于登记时晚到的 register 必须立即抛出 CancellationError")
        } catch is CancellationError {
            // 期望立即完成并清理
        }
        preCancelledGate.complete(with: .success(()))

        let preTimedOutGate = BoundedSignalGate()
        preTimedOutGate.complete(with: .failure(DeterministicSignalTimeoutError(message: "先超时后登记")))
        do {
            try await withCheckedThrowingContinuation { cont in
                preTimedOutGate.register(cont)
            }
            XCTFail("超时先于登记时晚到的 register 必须立即抛出 DeterministicSignalTimeoutError")
        } catch is DeterministicSignalTimeoutError {
            // 期望立即完成并清理
        }
    }

    @MainActor
    func testCancelledConnectivityCheckCannotClobberNewerOperationBusyStateOrDiagnostic() async throws {
        final class SuspendingConnectivityAndExplainSimulator: AIOfflineSimulationProviding, @unchecked Sendable {
            private let lock = NSLock()
            private var connectivityContinuation: CheckedContinuation<Void, Error>?
            private var connectivityEntered = false
            private var connectivityWaiters: [(id: UUID, gate: BoundedSignalGate)] = []

            private var explainContinuation: CheckedContinuation<Data, Error>?
            private var explainEntered = false
            private var explainWaiters: [(id: UUID, gate: BoundedSignalGate)] = []

            func simulateConnectivityCheck(configuration: AIProviderConfiguration) async throws {
                _ = configuration
                try await withCheckedThrowingContinuation { cont in
                    let waiters = lock.withLock { () -> [BoundedSignalGate] in
                        connectivityContinuation = cont
                        connectivityEntered = true
                        let pending = connectivityWaiters.map(\.gate)
                        connectivityWaiters.removeAll()
                        return pending
                    }
                    waiters.forEach { $0.complete(with: .success(())) }
                }
            }

            func simulateResponse(requestData: Data, configuration: AIProviderConfiguration) async throws -> Data {
                _ = requestData
                _ = configuration
                return try await withCheckedThrowingContinuation { cont in
                    let waiters = lock.withLock { () -> [BoundedSignalGate] in
                        explainContinuation = cont
                        explainEntered = true
                        let pending = explainWaiters.map(\.gate)
                        explainWaiters.removeAll()
                        return pending
                    }
                    waiters.forEach { $0.complete(with: .success(())) }
                }
            }

            func waitUntilConnectivityEntered(timeoutSeconds: TimeInterval = 2.0) async throws {
                try await awaitSignalWithTimeout(
                    description: "等待连通性诊断进入挂起",
                    timeoutSeconds: timeoutSeconds,
                    enqueue: { [self] waiterID, gate in
                        lock.withLock {
                            if connectivityEntered { return true }
                            connectivityWaiters.append((id: waiterID, gate: gate))
                            return false
                        }
                    },
                    removeWaiter: { [self] waiterID in
                        lock.withLock {
                            guard let idx = connectivityWaiters.firstIndex(where: { $0.id == waiterID }) else { return nil }
                            return connectivityWaiters.remove(at: idx).gate
                        }
                    }
                )
            }

            func waitUntilExplainEntered(timeoutSeconds: TimeInterval = 2.0) async throws {
                try await awaitSignalWithTimeout(
                    description: "等待离线解释进入挂起",
                    timeoutSeconds: timeoutSeconds,
                    enqueue: { [self] waiterID, gate in
                        lock.withLock {
                            if explainEntered { return true }
                            explainWaiters.append((id: waiterID, gate: gate))
                            return false
                        }
                    },
                    removeWaiter: { [self] waiterID in
                        lock.withLock {
                            guard let idx = explainWaiters.firstIndex(where: { $0.id == waiterID }) else { return nil }
                            return explainWaiters.remove(at: idx).gate
                        }
                    }
                )
            }

            func resumeConnectivity() {
                let cont = lock.withLock { () -> CheckedContinuation<Void, Error>? in
                    let c = connectivityContinuation
                    connectivityContinuation = nil
                    return c
                }
                cont?.resume()
            }

            func resumeExplain(with result: Result<Data, Error>) {
                let cont = lock.withLock { () -> CheckedContinuation<Data, Error>? in
                    let c = explainContinuation
                    explainContinuation = nil
                    return c
                }
                cont?.resume(with: result)
            }

            func cancelPending() {
                let pending = lock.withLock {
                    let c = connectivityContinuation
                    connectivityContinuation = nil
                    let e = explainContinuation
                    explainContinuation = nil
                    let cWaiters = connectivityWaiters.map(\.gate)
                    connectivityWaiters.removeAll()
                    let eWaiters = explainWaiters.map(\.gate)
                    explainWaiters.removeAll()
                    return (c, e, cWaiters + eWaiters)
                }
                pending.0?.resume(throwing: CancellationError())
                pending.1?.resume(throwing: CancellationError())
                pending.2.forEach { $0.complete(with: .failure(CancellationError())) }
            }
        }

        let simulator = SuspendingConnectivityAndExplainSimulator()
        defer { simulator.cancelPending() }
        let actor = AIInterpreterActor(
            offlineSimulator: simulator,
            denylist: HardcodedDenylist(homeDirectory: Self.testHome)
        )
        let vm = AIInterpreterViewModel(
            interpreter: actor,
            denylist: HardcodedDenylist(homeDirectory: Self.testHome),
            homeDirectory: Self.testHome
        )
        let target = makeSSHKeyTarget()

        vm.mode = .local
        vm.endpointURLString = "http://127.0.0.1:11434/v1/chat/completions"
        vm.modelName = "qwen2.5"

        // 1. 启动连通性诊断并确定性等待其挂起
        let task1 = Task {
            await vm.testConnectivityOfflineSimulation()
        }
        defer { task1.cancel() }
        try await simulator.waitUntilConnectivityEntered()
        XCTAssertTrue(vm.isBusy)

        // 2. 取消当前请求后，立即启动较新的离线解释任务并等待其挂起
        vm.cancelInFlightAuthorizedRequest()
        XCTAssertFalse(vm.isBusy)

        let task2 = Task {
            await vm.explainTargetOfflineSimulation(target)
        }
        defer { task2.cancel() }
        try await simulator.waitUntilExplainEntered()
        XCTAssertTrue(vm.isBusy)

        // 3. 放行已取消的旧连通性诊断 -> 绝不能冲掉 task2 的 isBusy 或发布过期诊断
        simulator.resumeConnectivity()
        await task1.value
        XCTAssertTrue(vm.isBusy)
        XCTAssertNil(vm.connectivityDiagnostic)

        // 4. 放行 task2 -> 正常发布评估结果并结束 isBusy
        let responseBody = try makeResponseJSON(suggestedRisk: .r1)
        simulator.resumeExplain(with: .success(responseBody))
        await task2.value
        XCTAssertFalse(vm.isBusy)
        XCTAssertNotNil(vm.evaluation)
        XCTAssertNil(vm.errorMessage)
    }
}
