import CryptoKit
import Foundation
import SpaceGuardCore

/// 逐次一次性用户授权凭证：强绑定脱敏请求摘要、配置代次、运行模式、端点 URL 与有效期，消费一次即作废。
public struct AIPerRequestConsentToken: Sendable, Hashable {
    /// 一次性防重放凭证唯一标识
    public let tokenID: UUID
    /// 强绑定的规范化脱敏请求 JSON SHA-256 摘要
    public let envelopeSHA256: String
    /// 签发时绑定的配置代次
    public let configurationGeneration: UInt64
    /// 签发时绑定的运行模式
    public let mode: AIProviderMode
    /// 签发时绑定的服务端点 URL
    public let endpointURL: URL
    /// 签发时间
    public let issuedAt: Date
    /// 过期时间
    public let expiresAt: Date

    /// 创建逐次授权凭证。
    public init(
        tokenID: UUID = UUID(),
        envelopeSHA256: String,
        configurationGeneration: UInt64,
        mode: AIProviderMode,
        endpointURL: URL,
        issuedAt: Date,
        expiresAt: Date
    ) {
        self.tokenID = tokenID
        self.envelopeSHA256 = envelopeSHA256
        self.configurationGeneration = configurationGeneration
        self.mode = mode
        self.endpointURL = endpointURL
        self.issuedAt = issuedAt
        self.expiresAt = expiresAt
    }
}

/// 共享可信配置与逐次授权边界（单一 `NSLock` 全序排序「配置更新/撤回」与「核销并提交启动传输」）。
///
/// 在同一临界区内完成：
/// 1. 有界签发与一次性原子核销 `AIPerRequestConsentToken`（拦截未签发、重放、过期、容量淘汰与配置漂移）；
/// 2. 原子校验最新配置、核销凭证并同步启动传输（记录在 `inFlightCancellers`）：
///    - 若撤回先取得锁：配置变为 `.off` 且清空签发表，后续提交立即拒绝（`consentRequired`），零传输启动；
///    - 若提交先取得锁：已同步启动的传输会立即被后续撤回通过取消句柄明确中止。
public final class AIConsentAndConfigurationAuthority: @unchecked Sendable {
    private let lock = NSLock()
    private var configuration: AIProviderConfiguration
    private var configurationGeneration: UInt64
    private var issuedTokens: [UUID: AIPerRequestConsentToken] = [:]
    private var issuanceOrder: [UUID] = []
    private var inFlightCancellers: [UUID: @Sendable () -> Void] = [:]
    private let maxOutstandingConsents: Int
    private let clock: @Sendable () -> Date

    /// 创建共享授权边界（默认配置为 `.disabled`，确保未接入配置时 Fail-Closed 拒发）。
    public init(
        configuration: AIProviderConfiguration = .disabled,
        maxOutstandingConsents: Int = 64,
        clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.configuration = configuration
        self.configurationGeneration = 1
        self.maxOutstandingConsents = max(1, maxOutstandingConsents)
        self.clock = clock
    }

    /// 读取当前权威配置与代次。
    public func currentConfigurationState() -> (configuration: AIProviderConfiguration, generation: UInt64) {
        lock.withLock { (configuration, configurationGeneration) }
    }

    /// 更新配置并递增代次；同时作废所有未核销授权凭证，并取消所有已提交但未完成的在途传输。
    @discardableResult
    public func updateConfiguration(_ newConfiguration: AIProviderConfiguration) -> UInt64 {
        let (nextGen, cancellers): (UInt64, [@Sendable () -> Void]) = lock.withLock {
            configuration = newConfiguration
            configurationGeneration &+= 1
            issuedTokens.removeAll()
            issuanceOrder.removeAll()
            let active = Array(inFlightCancellers.values)
            inFlightCancellers.removeAll()
            return (configurationGeneration, active)
        }
        for cancel in cancellers {
            cancel()
        }
        return nextGen
    }

    /// 显式撤回全部授权并将配置置为 `.disabled`（同一全序边界内生效）。
    @discardableResult
    public func revokeAllAndDisable() -> UInt64 {
        updateConfiguration(.disabled)
    }

    /// 基于当前权威配置与代次构建强绑定的脱敏请求预览快照（零代次漂移）。
    public func prepareRequestPreview(
        for target: AITargetSafetyContext,
        locale: AILocale,
        homeDirectory: String? = nil
    ) throws -> AIPreparedRequestPreview {
        let (snapshotConfig, snapshotGeneration) = currentConfigurationState()
        let resolvedHome = homeDirectory ?? FileManager.default.homeDirectoryForCurrentUser.path
        let envelope = try ProtocolV1Codec.buildRequestEnvelope(
            rawPath: target.rawPath,
            homeDirectory: resolvedHome,
            locale: locale,
            nodeType: target.nodeType,
            allocatedBytes: target.allocatedBytes,
            logicalBytes: target.logicalBytes,
            fileCount: target.fileCount,
            extensionHistogram: target.extensionHistogram,
            sampleEntries: target.sampleEntries,
            timestamps: target.timestamps,
            gitStatusSummary: target.gitStatusSummary
        )
        let canonicalData = try ProtocolV1Codec.encodeRequestEnvelope(envelope, prettyPrinted: true)
        let previewString = String(data: canonicalData, encoding: .utf8) ?? "{}"
        let digest = SHA256.hash(data: canonicalData).map { String(format: "%02x", $0) }.joined()
        return AIPreparedRequestPreview(
            targetContext: target,
            locale: locale,
            envelope: envelope,
            canonicalRequestData: canonicalData,
            jsonPreview: previewString,
            envelopeSHA256: digest,
            configurationGeneration: snapshotGeneration,
            mode: snapshotConfig.mode,
            endpointURL: snapshotConfig.endpointURL
        )
    }

    /// 为脱敏请求预览签发一次性授权凭证（强绑定当前权威配置与代次）。
    public func issueConsent(
        for preview: AIPreparedRequestPreview,
        ttl: TimeInterval = 120
    ) throws -> AIPerRequestConsentToken {
        guard ttl.isFinite, ttl > 0, ttl <= 600 else {
            throw AIInterpreterError.policyBlocked(reason: "逐次授权有效期必须在 1...600 秒范围内")
        }

        return try lock.withLock {
            guard configuration.mode != .off,
                  let currentEndpoint = configuration.endpointURL,
                  preview.mode == configuration.mode,
                  preview.endpointURL == currentEndpoint,
                  preview.configurationGeneration == configurationGeneration else {
                throw AIInterpreterError.disabledOrUnconfigured(reason: "AI 处于关闭状态或预览与当前权威配置不匹配")
            }

            let now = clock()
            pruneExpiredAndEnforceCapacityLocked(at: now)

            let token = AIPerRequestConsentToken(
                tokenID: UUID(),
                envelopeSHA256: preview.envelopeSHA256,
                configurationGeneration: configurationGeneration,
                mode: configuration.mode,
                endpointURL: currentEndpoint,
                issuedAt: now,
                expiresAt: now.addingTimeInterval(ttl)
            )
            issuedTokens[token.tokenID] = token
            issuanceOrder.append(token.tokenID)
            return token
        }
    }

    /// 在同一授权锁内先完成全部校验，再由 `callCancellation` 原子决定是否提交，最后才消费令牌并启动传输。
    internal func commitAndStartDispatch(
        preview: AIPreparedRequestPreview,
        consent: AIPerRequestConsentToken,
        recomputedEnvelopeSHA256: String,
        expectedInitialGeneration: UInt64,
        expectedInitialConfiguration: AIProviderConfiguration,
        callCancellation: AICallDispatchGate,
        startTransport: (_ committedConfiguration: AIProviderConfiguration, _ onFinish: @escaping @Sendable () -> Void) -> @Sendable () -> Void
    ) throws -> (dispatchID: UUID, postCommitCancel: (@Sendable () -> Void)?) {
        let dispatchID = UUID()
        var pendingCancelAfterUnlock: (@Sendable () -> Void)?

        try lock.withLock {
            guard configuration.mode != .off,
                  let currentEndpoint = configuration.endpointURL,
                  configurationGeneration == expectedInitialGeneration,
                  configuration == expectedInitialConfiguration else {
                throw AIInterpreterError.consentRequired
            }

            guard let authoritativeToken = issuedTokens[consent.tokenID] else {
                throw AIInterpreterError.consentRequired
            }

            guard authoritativeToken == consent,
                  let previewEndpoint = preview.endpointURL,
                  configurationGeneration == authoritativeToken.configurationGeneration,
                  preview.configurationGeneration == authoritativeToken.configurationGeneration,
                  configuration.mode == authoritativeToken.mode,
                  preview.mode == authoritativeToken.mode,
                  currentEndpoint == authoritativeToken.endpointURL,
                  previewEndpoint == authoritativeToken.endpointURL,
                  preview.envelopeSHA256 == authoritativeToken.envelopeSHA256,
                  recomputedEnvelopeSHA256 == authoritativeToken.envelopeSHA256 else {
                throw AIInterpreterError.consentRequired
            }

            let now = clock()
            guard now >= authoritativeToken.issuedAt, now < authoritativeToken.expiresAt else {
                throw AIInterpreterError.consentRequired
            }

            // 全部校验通过后，原子决定「提交」还是「已被调用方取消」；取消先决定则绝不消费令牌、绝不启动传输
            guard callCancellation.beginCommitDecision() else {
                throw AIInterpreterError.networkFailure(reason: "请求已取消")
            }

            _ = issuedTokens.removeValue(forKey: consent.tokenID)
            issuanceOrder.removeAll { $0 == consent.tokenID }

            let finishRelay = FinishRelay()
            let rawCancel = startTransport(configuration) {
                finishRelay.markFinished()
            }
            let onceCancel = Self.makeOnceCancel(rawCancel)
            if !finishRelay.bindLateCleanup({ [weak self] in
                self?.removeInFlightCanceller(dispatchID)
            }) {
                inFlightCancellers[dispatchID] = onceCancel
            }

            // 若在 beginCommitDecision 与 finishCommitDecision 之间发生并发取消，带出到解锁后单次执行
            pendingCancelAfterUnlock = callCancellation.finishCommitDecision(cancelHandle: onceCancel)
        }

        return (dispatchID, pendingCancelAfterUnlock)
    }

    private static func makeOnceCancel(_ raw: @escaping @Sendable () -> Void) -> @Sendable () -> Void {
        let box = TransportCancelBox()
        box.set(raw)
        return {
            box.cancel()
        }
    }

    private func removeInFlightCanceller(_ dispatchID: UUID) {
        lock.withLock {
            _ = inFlightCancellers.removeValue(forKey: dispatchID)
        }
    }

    /// 隔离同步完成回调与 `authority.lock`，防止 `startTransport` 同步触发 `onFinish` 时重入同一把非递归 `NSLock`。
    private final class FinishRelay: @unchecked Sendable {
        private let stateLock = NSLock()
        private var finishedEarly = false
        private var onLateFinish: (@Sendable () -> Void)?

        func markFinished() {
            let cleanup: (@Sendable () -> Void)? = stateLock.withLock {
                if let late = onLateFinish {
                    onLateFinish = nil
                    return late
                }
                finishedEarly = true
                return nil
            }
            cleanup?()
        }

        func bindLateCleanup(_ cleanup: @escaping @Sendable () -> Void) -> Bool {
            stateLock.withLock {
                if finishedEarly {
                    return true
                }
                onLateFinish = cleanup
                return false
            }
        }
    }

    private func pruneExpiredAndEnforceCapacityLocked(at now: Date) {
        let expiredIDs = Set(issuedTokens.values.filter { $0.expiresAt <= now }.map(\.tokenID))
        if !expiredIDs.isEmpty {
            for id in expiredIDs {
                issuedTokens.removeValue(forKey: id)
            }
            issuanceOrder.removeAll { expiredIDs.contains($0) }
        }
        while issuedTokens.count >= maxOutstandingConsents, let oldestID = issuanceOrder.first {
            issuanceOrder.removeFirst()
            issuedTokens.removeValue(forKey: oldestID)
        }
    }
}

/// AI 协议 HTTP 响应承载结构。
public struct AIHTTPResponse: Sendable, Equatable {
    /// HTTP 状态码
    public let statusCode: Int
    /// 响应体原始字节流
    public let body: Data
    /// 响应最终 URL（用于校验传输未逃逸出允许主机与协议）
    public let finalURL: URL?
    /// 响应声明长度（若未知则为 `nil`）
    public let expectedContentLength: Int64?

    /// 创建 AI HTTP 响应承载结构。
    public init(
        statusCode: Int,
        body: Data,
        finalURL: URL? = nil,
        expectedContentLength: Int64? = nil
    ) {
        self.statusCode = statusCode
        self.body = body
        self.finalURL = finalURL
        self.expectedContentLength = expectedContentLength
    }
}

/// 有界 AI HTTP 传输协议（支持同步启动返回取消句柄，以便在同一授权边界内全序提交）。
public protocol AIHTTPTransporting: Sendable {
    /// 在调用方持有的授权临界区内同步启动传输并返回立即取消句柄；完成时回调 `completion`。
    func start(
        _ request: URLRequest,
        maxBytes: Int,
        timeoutSeconds: TimeInterval,
        mode: AIProviderMode,
        allowedHosts: Set<String>,
        completion: @escaping @Sendable (Result<AIHTTPResponse, Error>) -> Void
    ) -> @Sendable () -> Void
}

/// 顺序无关的一次性 AI 传输终态状态机，保证提前取消、途中取消或完成回调均只交付一次结果。
internal final class AIOneShotTransferState: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<AIHTTPResponse, Error>?
    private var settledResult: Result<AIHTTPResponse, Error>?
    private var hasResumed = false

    var isSettled: Bool {
        lock.withLock { settledResult != nil }
    }

    func attach(
        continuation: CheckedContinuation<AIHTTPResponse, Error>
    ) -> (immediateResult: Result<AIHTTPResponse, Error>?, shouldStartTask: Bool) {
        lock.withLock {
            if let existing = settledResult, !hasResumed {
                hasResumed = true
                return (existing, false)
            }
            if hasResumed {
                return (nil, false)
            }
            self.continuation = continuation
            return (nil, true)
        }
    }

    func settle(
        _ result: Result<AIHTTPResponse, Error>
    ) -> (continuation: CheckedContinuation<AIHTTPResponse, Error>, result: Result<AIHTTPResponse, Error>)? {
        lock.withLock {
            guard settledResult == nil else {
                return nil
            }
            settledResult = result
            guard let cont = continuation, !hasResumed else {
                return nil
            }
            continuation = nil
            hasResumed = true
            return (cont, result)
        }
    }
}

/// 基于加固 `URLSession` 的有界 AI 协议传输器。
///
/// 强制使用 `ephemeral` 会话，禁用 Cookie、缓存、持久凭据与一切 HTTP 重定向，
/// 远端模式强制 HTTPS + TLS 1.2+，并在流式接收过程中实时执行 `maxBytes` 字节熔断。
public final class URLSessionAIHTTPTransport: AIHTTPTransporting, @unchecked Sendable {
    private let protocolClasses: [AnyClass]?

    /// 创建默认加固 `URLSession` AI 传输器。
    public init() {
        self.protocolClasses = nil
    }

    /// 内部测试构造器：仅在当前独立 `URLSessionConfiguration` 注入离线 `URLProtocol`，绝不全局注册。
    internal init(protocolClasses: [AnyClass]?) {
        self.protocolClasses = protocolClasses
    }

    /// 构造禁用 Cookie、缓存、持久凭据并强制最低 TLS 1.2 的 `URLSessionConfiguration`。
    public static func makeHardenedConfiguration(timeoutSeconds: TimeInterval) -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        config.urlCache = nil
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.waitsForConnectivity = false
        config.tlsMinimumSupportedProtocolVersion = .TLSv12
        config.timeoutIntervalForRequest = timeoutSeconds
        config.timeoutIntervalForResource = timeoutSeconds
        return config
    }

    /// 同步启动单次有界 AI 请求并返回取消句柄。
    public func start(
        _ request: URLRequest,
        maxBytes: Int,
        timeoutSeconds: TimeInterval,
        mode: AIProviderMode,
        allowedHosts: Set<String>,
        completion: @escaping @Sendable (Result<AIHTTPResponse, Error>) -> Void
    ) -> @Sendable () -> Void {
        guard maxBytes > 0 else {
            completion(.failure(AIInterpreterError.policyBlocked(reason: "AI 响应字节上限必须大于 0")))
            return {}
        }
        guard let url = request.url else {
            completion(.failure(AIInterpreterError.disabledOrUnconfigured(reason: "AI 请求缺少端点 URL")))
            return {}
        }
        do {
            _ = try AIEndpointPolicy.validateEndpointURL(url, mode: mode, allowedHosts: allowedHosts)
        } catch {
            completion(.failure(error))
            return {}
        }

        let config = Self.makeHardenedConfiguration(timeoutSeconds: timeoutSeconds)
        if let protocolClasses {
            config.protocolClasses = protocolClasses
        }

        let delegate = BoundedAIDataTaskDelegate(
            maxBytes: maxBytes,
            timeoutSeconds: timeoutSeconds,
            mode: mode,
            allowedHosts: allowedHosts,
            completion: completion
        )
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        let task = session.dataTask(with: request)
        delegate.bind(session: session, task: task)
        task.resume()
        return {
            delegate.cancelFromCaller()
        }
    }

    /// 异步便捷发送入口。
    public func send(
        _ request: URLRequest,
        maxBytes: Int,
        timeoutSeconds: TimeInterval,
        mode: AIProviderMode,
        allowedHosts: Set<String>
    ) async throws -> AIHTTPResponse {
        let state = AIOneShotTransferState()
        let cancelBox = TransportCancelBox()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let cancel = start(
                    request,
                    maxBytes: maxBytes,
                    timeoutSeconds: timeoutSeconds,
                    mode: mode,
                    allowedHosts: allowedHosts
                ) { result in
                    if let pending = state.settle(result) {
                        pending.continuation.resume(with: pending.result)
                    }
                }
                cancelBox.set(cancel)
                let attachment = state.attach(continuation: continuation)
                if let immediate = attachment.immediateResult {
                    continuation.resume(with: immediate)
                }
            }
        } onCancel: {
            cancelBox.cancel()
            if let pending = state.settle(.failure(AIInterpreterError.networkFailure(reason: "请求已取消"))) {
                pending.continuation.resume(with: pending.result)
            }
        }
    }
}

/// 单次调用的「取消 vs 提交」原子决策门：确保取消先决定时不消费令牌且零启动，提交先决定时解锁后至多触发一次底层取消。
internal final class AICallDispatchGate: @unchecked Sendable {
    private enum Phase {
        case pending
        case cancelled
        case committing(cancelRequested: Bool)
        case committed(handle: @Sendable () -> Void, cancelInvoked: Bool)
    }

    private let lock = NSLock()
    private var phase: Phase = .pending

    /// 原子决定是否进入提交阶段；若已被调用方取消则立即返回 `false`。
    func beginCommitDecision() -> Bool {
        lock.withLock {
            switch phase {
            case .pending:
                phase = .committing(cancelRequested: false)
                return true
            case .cancelled, .committing, .committed:
                return false
            }
        }
    }

    /// 绑定在途取消句柄；若提交期间并发收到了取消请求，则返回该句柄供调用方在释放外层锁后单次执行。
    func finishCommitDecision(cancelHandle: @escaping @Sendable () -> Void) -> (@Sendable () -> Void)? {
        lock.withLock {
            switch phase {
            case let .committing(cancelRequested):
                if cancelRequested {
                    phase = .committed(handle: cancelHandle, cancelInvoked: true)
                    return cancelHandle
                }
                phase = .committed(handle: cancelHandle, cancelInvoked: false)
                return nil
            case .pending, .cancelled, .committed:
                return nil
            }
        }
    }

    /// 请求取消本次调用：若尚未提交则原子锁定为 `.cancelled`；若已提交且未取消过则返回在途取消句柄供锁外单次执行。
    func requestCancel() -> (@Sendable () -> Void)? {
        lock.withLock {
            switch phase {
            case .pending:
                phase = .cancelled
                return nil
            case .cancelled:
                return nil
            case let .committing(cancelRequested):
                if !cancelRequested {
                    phase = .committing(cancelRequested: true)
                }
                return nil
            case let .committed(handle, cancelInvoked):
                guard !cancelInvoked else { return nil }
                phase = .committed(handle: handle, cancelInvoked: true)
                return handle
            }
        }
    }
}

private final class TransportCancelBox: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelHandler: (@Sendable () -> Void)?
    private var isCancelled = false
    private var hasInvoked = false

    func set(_ handler: @escaping @Sendable () -> Void) {
        let toInvoke: (@Sendable () -> Void)? = lock.withLock {
            cancelHandler = handler
            if isCancelled && !hasInvoked {
                hasInvoked = true
                return handler
            }
            return nil
        }
        toInvoke?()
    }

    func cancel() {
        let toInvoke: (@Sendable () -> Void)? = lock.withLock {
            isCancelled = true
            guard !hasInvoked, let handler = cancelHandler else {
                return nil
            }
            hasInvoked = true
            return handler
        }
        toInvoke?()
    }
}

/// 端点安全策略校验辅助。
internal enum AIEndpointPolicy {
    static let loopbackHosts: Set<String> = ["127.0.0.1", "localhost", "::1"]

    @discardableResult
    static func validateEndpointURL(
        _ url: URL,
        mode: AIProviderMode,
        allowedHosts: Set<String>? = nil
    ) throws -> String {
        guard mode != .off else {
            throw AIInterpreterError.disabledOrUnconfigured(reason: "AI 处于关闭状态")
        }
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw AIInterpreterError.policyBlocked(reason: "AI 端点 URL 无法解析")
        }
        guard components.user == nil, components.password == nil else {
            throw AIInterpreterError.policyBlocked(reason: "AI 端点 URL 禁止携带用户凭据")
        }
        guard components.query == nil, components.fragment == nil else {
            throw AIInterpreterError.policyBlocked(reason: "AI 端点 URL 禁止携带查询参数或片段")
        }
        guard let rawHost = components.host else {
            throw AIInterpreterError.policyBlocked(reason: "AI 端点 URL 缺少主机名")
        }
        let host = rawHost.lowercased()
        guard !host.isEmpty,
              !host.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0) || $0.value < 0x20 || $0.value == 0x7F }) else {
            throw AIInterpreterError.policyBlocked(reason: "AI 端点主机名非法")
        }

        let scheme = components.scheme?.lowercased() ?? ""
        switch mode {
        case .off:
            throw AIInterpreterError.disabledOrUnconfigured(reason: "AI 处于关闭状态")
        case .remote:
            guard scheme == "https" else {
                throw AIInterpreterError.policyBlocked(reason: "远端模式仅允许 HTTPS 端点")
            }
        case .local:
            guard scheme == "http" || scheme == "https" else {
                throw AIInterpreterError.policyBlocked(reason: "本地模式仅允许 HTTP/HTTPS 协议")
            }
            guard loopbackHosts.contains(host) else {
                throw AIInterpreterError.policyBlocked(reason: "本地模式仅允许回环地址端点")
            }
        }

        if let allowedHosts, !allowedHosts.contains(host) {
            throw AIInterpreterError.policyBlocked(reason: "AI 响应主机不在允许白名单内")
        }
        return host
    }
}

private final class BoundedAIDataTaskDelegate: NSObject, URLSessionDataDelegate, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let maxBytes: Int
    private let timeoutSeconds: TimeInterval
    private let mode: AIProviderMode
    private let allowedHosts: Set<String>
    private var completion: (@Sendable (Result<AIHTTPResponse, Error>) -> Void)?

    private var buffer = Data()
    private var statusCode: Int?
    private var finalURL: URL?
    private var expectedContentLength: Int64?
    private var terminalError: Error?
    private var isSettled = false
    private weak var session: URLSession?
    private weak var task: URLSessionDataTask?

    init(
        maxBytes: Int,
        timeoutSeconds: TimeInterval,
        mode: AIProviderMode,
        allowedHosts: Set<String>,
        completion: @escaping @Sendable (Result<AIHTTPResponse, Error>) -> Void
    ) {
        self.maxBytes = maxBytes
        self.timeoutSeconds = timeoutSeconds
        self.mode = mode
        self.allowedHosts = allowedHosts
        self.completion = completion
    }

    func bind(session: URLSession, task: URLSessionDataTask) {
        lock.withLock {
            self.session = session
            self.task = task
        }
    }

    func cancelFromCaller() {
        let (targets, handler): ((URLSessionDataTask?, URLSession?), (@Sendable (Result<AIHTTPResponse, Error>) -> Void)?) = lock.withLock {
            if terminalError == nil {
                terminalError = AIInterpreterError.networkFailure(reason: "请求已取消")
            }
            guard !isSettled else { return ((task, session), nil) }
            isSettled = true
            let cb = completion
            completion = nil
            return ((task, session), cb)
        }
        targets.0?.cancel()
        targets.1?.invalidateAndCancel()
        handler?(.failure(AIInterpreterError.networkFailure(reason: "请求已取消")))
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        lock.withLock {
            if terminalError == nil {
                terminalError = AIInterpreterError.policyBlocked(reason: "AI 传输禁止 HTTP 重定向")
            }
        }
        completionHandler(nil)
        task.cancel()
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        guard let httpResponse = response as? HTTPURLResponse,
              let responseURL = httpResponse.url else {
            failBeforeFinish(
                AIInterpreterError.networkFailure(reason: "AI 响应缺少有效 HTTP 元数据"),
                completionHandler: completionHandler
            )
            return
        }

        do {
            _ = try AIEndpointPolicy.validateEndpointURL(responseURL, mode: mode, allowedHosts: allowedHosts)
        } catch {
            failBeforeFinish(error, completionHandler: completionHandler)
            return
        }

        guard httpResponse.statusCode == 200 else {
            failBeforeFinish(
                AIInterpreterError.networkFailure(reason: "AI 端点返回非 200 状态码"),
                completionHandler: completionHandler
            )
            return
        }

        let expected = httpResponse.expectedContentLength
        if expected > 0 && expected > Int64(maxBytes) {
            failBeforeFinish(
                AIInterpreterError.policyBlocked(reason: "AI 响应长度超过安全上限"),
                completionHandler: completionHandler
            )
            return
        }

        lock.withLock {
            statusCode = httpResponse.statusCode
            finalURL = responseURL
            expectedContentLength = expected >= 0 ? expected : nil
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        var exceededError: AIInterpreterError?
        lock.withLock {
            guard !isSettled, terminalError == nil else { return }
            let projected = buffer.count + data.count
            if projected > maxBytes {
                exceededError = AIInterpreterError.policyBlocked(reason: "AI 响应流超过安全字节上限")
                terminalError = exceededError
                return
            }
            buffer.append(data)
        }
        if exceededError != nil {
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let outcome: ((@Sendable (Result<AIHTTPResponse, Error>) -> Void)?, Result<AIHTTPResponse, Error>, URLSession?) = lock.withLock {
            guard !isSettled else { return (nil, .failure(AIInterpreterError.networkFailure(reason: "请求已取消")), nil) }
            isSettled = true
            let cb = completion
            completion = nil
            let activeSession = self.session

            if let recorded = terminalError {
                return (cb, .failure(recorded), activeSession)
            }
            if let error {
                let nsError = error as NSError
                if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorTimedOut {
                    return (cb, .failure(AIInterpreterError.timeout(seconds: timeoutSeconds)), activeSession)
                }
                return (cb, .failure(AIInterpreterError.networkFailure(reason: "AI 传输失败")), activeSession)
            }
            guard let verifiedStatus = statusCode,
                  verifiedStatus == 200,
                  let verifiedURL = finalURL else {
                return (cb, .failure(AIInterpreterError.networkFailure(reason: "AI 响应缺少已验证状态或最终 URL")), activeSession)
            }
            guard !buffer.isEmpty else {
                return (cb, .failure(AIInterpreterError.invalidResponseJSON(reason: "AI 响应内容为空")), activeSession)
            }
            return (
                cb,
                .success(
                    AIHTTPResponse(
                        statusCode: verifiedStatus,
                        body: buffer,
                        finalURL: verifiedURL,
                        expectedContentLength: expectedContentLength
                    )
                ),
                activeSession
            )
        }

        outcome.2?.invalidateAndCancel()
        outcome.0?(outcome.1)
    }

    private func failBeforeFinish(
        _ error: Error,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        lock.withLock {
            if terminalError == nil {
                terminalError = error
            }
        }
        completionHandler(.cancel)
    }
}

/// 受控授权的端内 AI 协议传输协调器：
/// - 共享同一个 `AIConsentAndConfigurationAuthority` 边界，在同一把锁内全序排序「配置撤回」与「核销并启动传输」；
/// - 响应强制经过 `ProtocolV1Codec` 解码与 `AIRiskPolicyGate` 风险只升不降门禁。
public actor AIAuthorizedTransportClient {
    private let authority: AIConsentAndConfigurationAuthority
    private let keychain: any AIKeychainStoring
    private let transport: any AIHTTPTransporting
    private let denylist: HardcodedDenylist
    private let maxResponseBytes: Int

    /// 创建受控授权的 AI 传输客户端（默认使用停用的 `AIConsentAndConfigurationAuthority()`）。
    public init(
        authority: AIConsentAndConfigurationAuthority = AIConsentAndConfigurationAuthority(),
        keychain: any AIKeychainStoring = InMemoryAIKeychainStore(),
        transport: (any AIHTTPTransporting)? = nil,
        denylist: HardcodedDenylist = HardcodedDenylist(),
        maxResponseBytes: Int = 262_144
    ) {
        self.authority = authority
        self.keychain = keychain
        self.transport = transport ?? URLSessionAIHTTPTransport()
        self.denylist = denylist
        self.maxResponseBytes = max(1024, maxResponseBytes)
    }

    /// 校验可信配置与一次性授权后在同一授权临界区内启动传输，支持调用任务取消（提交前拒发、在途解锁后单次取消）。
    public func executeAuthorizedExplanation(
        preview: AIPreparedRequestPreview,
        consent: AIPerRequestConsentToken,
        homeDirectory: String? = nil
    ) async throws -> AIRiskGateEvaluation {
        guard !Task.isCancelled else {
            throw AIInterpreterError.networkFailure(reason: "请求已取消")
        }

        let initialState = authority.currentConfigurationState()
        let initialConfig = initialState.configuration
        let initialGeneration = initialState.generation

        guard initialConfig.mode != .off,
              let endpointURL = initialConfig.endpointURL else {
            throw AIInterpreterError.disabledOrUnconfigured(reason: "AI 未启用或未配置端点")
        }
        guard !initialConfig.modelName.isEmpty else {
            throw AIInterpreterError.disabledOrUnconfigured(reason: "未配置模型名称")
        }

        let normalizedHost = try AIEndpointPolicy.validateEndpointURL(endpointURL, mode: initialConfig.mode)

        // 发送前重新生成脱敏信封与摘要
        let resolvedHome = homeDirectory ?? denylist.homeDirectory ?? FileManager.default.homeDirectoryForCurrentUser.path
        let recomputedEnvelope = try ProtocolV1Codec.buildRequestEnvelope(
            rawPath: preview.targetContext.rawPath,
            homeDirectory: resolvedHome,
            locale: preview.locale,
            nodeType: preview.targetContext.nodeType,
            allocatedBytes: preview.targetContext.allocatedBytes,
            logicalBytes: preview.targetContext.logicalBytes,
            fileCount: preview.targetContext.fileCount,
            extensionHistogram: preview.targetContext.extensionHistogram,
            sampleEntries: preview.targetContext.sampleEntries,
            timestamps: preview.targetContext.timestamps,
            gitStatusSummary: preview.targetContext.gitStatusSummary
        )
        let recomputedData = try ProtocolV1Codec.encodeRequestEnvelope(recomputedEnvelope, prettyPrinted: true)
        let recomputedSHA256 = Self.sha256Hex(recomputedData)

        // 远端模式先从 Keychain 读取凭证
        var bearerToken: String?
        if initialConfig.mode == .remote {
            guard let account = initialConfig.keychainAccount, !account.isEmpty else {
                throw AIInterpreterError.disabledOrUnconfigured(reason: "远端模式缺少 Keychain 账户引用")
            }
            let secret: String?
            do {
                secret = try await keychain.readSecret(account: account)
            } catch {
                throw AIInterpreterError.disabledOrUnconfigured(reason: "密钥存储访问失败")
            }
            guard let secret, !secret.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw AIInterpreterError.disabledOrUnconfigured(reason: "Keychain 中未找到有效密钥")
            }
            bearerToken = secret
        }

        guard !Task.isCancelled else {
            throw AIInterpreterError.networkFailure(reason: "请求已取消")
        }

        let allowedHosts: Set<String> = [normalizedHost]
        let transferState = AIOneShotTransferState()
        let callGate = AICallDispatchGate()

        let response = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<AIHTTPResponse, Error>) in
                if Task.isCancelled {
                    _ = callGate.requestCancel()
                    _ = transferState.settle(.failure(AIInterpreterError.networkFailure(reason: "请求已取消")))
                } else {
                    var postCommitCancel: (@Sendable () -> Void)?
                    do {
                        let committed = try authority.commitAndStartDispatch(
                            preview: preview,
                            consent: consent,
                            recomputedEnvelopeSHA256: recomputedSHA256,
                            expectedInitialGeneration: initialGeneration,
                            expectedInitialConfiguration: initialConfig,
                            callCancellation: callGate
                        ) { committedConfig, onFinish in
                            var request = URLRequest(
                                url: endpointURL,
                                cachePolicy: .reloadIgnoringLocalAndRemoteCacheData,
                                timeoutInterval: committedConfig.timeoutSeconds
                            )
                            request.httpMethod = "POST"
                            request.httpShouldHandleCookies = false
                            request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
                            request.setValue("application/json", forHTTPHeaderField: "Accept")
                            if let bearerToken {
                                request.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
                            }
                            request.httpBody = recomputedData

                            return transport.start(
                                request,
                                maxBytes: maxResponseBytes,
                                timeoutSeconds: committedConfig.timeoutSeconds,
                                mode: committedConfig.mode,
                                allowedHosts: allowedHosts
                            ) { result in
                                onFinish()
                                if let pending = transferState.settle(result) {
                                    pending.continuation.resume(with: pending.result)
                                }
                            }
                        }
                        postCommitCancel = committed.postCommitCancel
                    } catch {
                        _ = transferState.settle(.failure(error))
                    }
                    postCommitCancel?()
                }

                let attachment = transferState.attach(continuation: continuation)
                if let immediate = attachment.immediateResult {
                    continuation.resume(with: immediate)
                }
            }
        } onCancel: {
            let inFlightCancel = callGate.requestCancel()
            inFlightCancel?()
            if let pending = transferState.settle(.failure(AIInterpreterError.networkFailure(reason: "请求已取消"))) {
                pending.continuation.resume(with: pending.result)
            }
        }

        guard response.statusCode == 200 else {
            throw AIInterpreterError.networkFailure(reason: "AI 端点返回非 200 状态码")
        }
        guard let finalURL = response.finalURL else {
            throw AIInterpreterError.networkFailure(reason: "AI 响应缺少最终 URL 证据")
        }
        _ = try AIEndpointPolicy.validateEndpointURL(finalURL, mode: initialConfig.mode, allowedHosts: allowedHosts)
        guard !response.body.isEmpty, response.body.count <= maxResponseBytes else {
            throw AIInterpreterError.policyBlocked(reason: "AI 响应载荷为空或超过字节上限")
        }

        let decodedResponse = try ProtocolV1Codec.decodeResponse(response.body)
        return AIRiskPolicyGate.applyClientSafetyGate(
            response: decodedResponse,
            targetContext: preview.targetContext,
            denylist: denylist
        )
    }

    private static func sha256Hex(_ data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}
