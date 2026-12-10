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

/// 逐次显式授权门禁：在内部有界存储已签发凭证并原子核销，彻底拦截未签发伪造凭证、重放、过期、篡改与配置漂移。
public actor AIConsentGate {
    private var issuedTokens: [UUID: AIPerRequestConsentToken] = [:]
    private var issuanceOrder: [UUID] = []
    private let maxOutstandingConsents: Int
    private let clock: @Sendable () -> Date

    /// 创建逐次授权门禁（默认最多保留 64 条未核销签发记录）。
    public init(
        maxOutstandingConsents: Int = 64,
        clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.maxOutstandingConsents = max(1, maxOutstandingConsents)
        self.clock = clock
    }

    /// 为已生成的脱敏请求预览签发一次性授权凭证（默认有效期 120 秒），并登记至内部可信签发表。
    public func issueConsent(
        for preview: AIPreparedRequestPreview,
        ttl: TimeInterval = 120
    ) throws -> AIPerRequestConsentToken {
        guard preview.mode != .off, let endpointURL = preview.endpointURL else {
            throw AIInterpreterError.disabledOrUnconfigured(reason: "AI 处于关闭状态或缺少端点，无法签发授权")
        }
        guard ttl.isFinite, ttl > 0, ttl <= 600 else {
            throw AIInterpreterError.policyBlocked(reason: "逐次授权有效期必须在 1...600 秒范围内")
        }
        let now = clock()
        pruneExpiredAndEnforceCapacity(at: now)

        let token = AIPerRequestConsentToken(
            tokenID: UUID(),
            envelopeSHA256: preview.envelopeSHA256,
            configurationGeneration: preview.configurationGeneration,
            mode: preview.mode,
            endpointURL: endpointURL,
            issuedAt: now,
            expiresAt: now.addingTimeInterval(ttl)
        )
        issuedTokens[token.tokenID] = token
        issuanceOrder.append(token.tokenID)
        return token
    }

    /// 原子校验并核销已由本门禁签发的授权凭证；任何未签发、重放、过期、摘要不一致、端点或配置代次漂移均抛出 `AIInterpreterError.consentRequired`。
    public func consumeConsent(
        _ token: AIPerRequestConsentToken,
        for preview: AIPreparedRequestPreview,
        recomputedEnvelopeSHA256: String,
        currentConfiguration: AIProviderConfiguration,
        currentGeneration: UInt64
    ) throws {
        // 先验证该 tokenID 确由本门禁签发并原子移除（同时防止重放）
        guard let authoritativeToken = issuedTokens.removeValue(forKey: token.tokenID) else {
            throw AIInterpreterError.consentRequired
        }
        issuanceOrder.removeAll { $0 == token.tokenID }

        guard authoritativeToken == token else {
            throw AIInterpreterError.consentRequired
        }
        guard currentConfiguration.mode != .off,
              let currentEndpoint = currentConfiguration.endpointURL,
              let previewEndpoint = preview.endpointURL else {
            throw AIInterpreterError.consentRequired
        }
        guard currentGeneration == authoritativeToken.configurationGeneration,
              preview.configurationGeneration == authoritativeToken.configurationGeneration,
              currentConfiguration.mode == authoritativeToken.mode,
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
    }

    private func pruneExpiredAndEnforceCapacity(at now: Date) {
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

/// 可信 AI 配置状态只读提供协议（用于外发前向权威状态源核对当前配置与代次，防止配置被关闭或替换后继续发送）。
public protocol AIConfigurationProviding: Sendable {
    /// 读取当前权威配置及其单调递增代次。
    func currentConfigurationState() async -> (configuration: AIProviderConfiguration, generation: UInt64)
}

extension AIInterpreterActor: AIConfigurationProviding {}

/// 默认关闭的可信配置状态源（未显式接入权威配置时处于 `.off`，确保 Fail-Closed 拒发）。
public actor DisabledAIConfigurationProvider: AIConfigurationProviding {
    public init() {}
    public func currentConfigurationState() async -> (configuration: AIProviderConfiguration, generation: UInt64) {
        (.disabled, 0)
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

/// 有界 AI HTTP 传输协议（支持加固 `URLSession` 与离线替身测试）。
public protocol AIHTTPTransporting: Sendable {
    /// 发送已授权的只读脱敏请求并强制限制响应字节上限与允许主机集合。
    func send(
        _ request: URLRequest,
        maxBytes: Int,
        timeoutSeconds: TimeInterval,
        mode: AIProviderMode,
        allowedHosts: Set<String>
    ) async throws -> AIHTTPResponse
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

    /// 发送单次有界 AI 请求。
    public func send(
        _ request: URLRequest,
        maxBytes: Int,
        timeoutSeconds: TimeInterval,
        mode: AIProviderMode,
        allowedHosts: Set<String>
    ) async throws -> AIHTTPResponse {
        guard maxBytes > 0 else {
            throw AIInterpreterError.policyBlocked(reason: "AI 响应字节上限必须大于 0")
        }
        guard let url = request.url else {
            throw AIInterpreterError.disabledOrUnconfigured(reason: "AI 请求缺少端点 URL")
        }
        _ = try AIEndpointPolicy.validateEndpointURL(url, mode: mode, allowedHosts: allowedHosts)

        let config = Self.makeHardenedConfiguration(timeoutSeconds: timeoutSeconds)
        if let protocolClasses {
            config.protocolClasses = protocolClasses
        }

        let delegate = BoundedAIDataTaskDelegate(
            maxBytes: maxBytes,
            timeoutSeconds: timeoutSeconds,
            mode: mode,
            allowedHosts: allowedHosts
        )
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        let task = session.dataTask(with: request)
        delegate.bind(session: session, task: task)

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                delegate.start(continuation: continuation)
            }
        } onCancel: {
            delegate.cancelFromCaller()
        }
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
    private let transferState = AIOneShotTransferState()
    private let maxBytes: Int
    private let timeoutSeconds: TimeInterval
    private let mode: AIProviderMode
    private let allowedHosts: Set<String>

    private var buffer = Data()
    private var statusCode: Int?
    private var finalURL: URL?
    private var expectedContentLength: Int64?
    private var terminalError: Error?
    private weak var session: URLSession?
    private weak var task: URLSessionDataTask?

    init(
        maxBytes: Int,
        timeoutSeconds: TimeInterval,
        mode: AIProviderMode,
        allowedHosts: Set<String>
    ) {
        self.maxBytes = maxBytes
        self.timeoutSeconds = timeoutSeconds
        self.mode = mode
        self.allowedHosts = allowedHosts
    }

    func bind(session: URLSession, task: URLSessionDataTask) {
        lock.withLock {
            self.session = session
            self.task = task
        }
    }

    func start(continuation: CheckedContinuation<AIHTTPResponse, Error>) {
        if Task.isCancelled {
            _ = transferState.settle(.failure(AIInterpreterError.networkFailure(reason: "请求已取消")))
        }
        let attachment = transferState.attach(continuation: continuation)
        if let immediate = attachment.immediateResult {
            let targets = lock.withLock { (task, session) }
            targets.0?.cancel()
            targets.1?.invalidateAndCancel()
            continuation.resume(with: immediate)
            return
        }
        guard attachment.shouldStartTask else { return }
        if Task.isCancelled {
            cancelFromCaller()
            return
        }
        let taskToResume = lock.withLock { self.task }
        taskToResume?.resume()
    }

    func cancelFromCaller() {
        let targets: (URLSessionDataTask?, URLSession?) = lock.withLock {
            if terminalError == nil {
                terminalError = AIInterpreterError.networkFailure(reason: "请求已取消")
            }
            return (task, session)
        }
        let pending = transferState.settle(.failure(AIInterpreterError.networkFailure(reason: "请求已取消")))
        targets.0?.cancel()
        targets.1?.invalidateAndCancel()
        if let pending {
            pending.continuation.resume(with: pending.result)
        }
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
        guard !transferState.isSettled else { return }
        var exceededError: AIInterpreterError?
        lock.withLock {
            guard terminalError == nil else { return }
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
        let outcome: (Result<AIHTTPResponse, Error>, URLSession?) = lock.withLock {
            let activeSession = self.session
            if let recorded = terminalError {
                return (.failure(recorded), activeSession)
            }
            if let error {
                let nsError = error as NSError
                if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorTimedOut {
                    return (.failure(AIInterpreterError.timeout(seconds: timeoutSeconds)), activeSession)
                }
                return (.failure(AIInterpreterError.networkFailure(reason: "AI 传输失败")), activeSession)
            }
            guard let verifiedStatus = statusCode,
                  verifiedStatus == 200,
                  let verifiedURL = finalURL else {
                return (.failure(AIInterpreterError.networkFailure(reason: "AI 响应缺少已验证状态或最终 URL")), activeSession)
            }
            guard !buffer.isEmpty else {
                return (.failure(AIInterpreterError.invalidResponseJSON(reason: "AI 响应内容为空")), activeSession)
            }
            return (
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

        let pending = transferState.settle(outcome.0)
        outcome.1?.invalidateAndCancel()
        if let pending {
            pending.continuation.resume(with: pending.result)
        }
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
/// - 必须持有由 `AIConsentGate` 实际签发的一次性 `AIPerRequestConsentToken` 才可触发外发传输；
/// - 每次异步挂起后均向可信 `AIConfigurationProviding` 复核最新配置与代次，一旦被关闭或替换立即撤回拒发；
/// - 响应强制经过 `ProtocolV1Codec` 解码与 `AIRiskPolicyGate` 风险只升不降门禁。
public actor AIAuthorizedTransportClient {
    private let consentGate: AIConsentGate
    private let configurationProvider: any AIConfigurationProviding
    private let keychain: any AIKeychainStoring
    private let transport: any AIHTTPTransporting
    private let denylist: HardcodedDenylist
    private let maxResponseBytes: Int

    /// 创建受控授权的 AI 传输客户端（未显式传入 `configurationProvider` 时默认采用 `.disabled` 状态源）。
    public init(
        consentGate: AIConsentGate,
        configurationProvider: any AIConfigurationProviding = DisabledAIConfigurationProvider(),
        keychain: any AIKeychainStoring = InMemoryAIKeychainStore(),
        transport: (any AIHTTPTransporting)? = nil,
        denylist: HardcodedDenylist = HardcodedDenylist(),
        maxResponseBytes: Int = 262_144
    ) {
        self.consentGate = consentGate
        self.configurationProvider = configurationProvider
        self.keychain = keychain
        self.transport = transport ?? URLSessionAIHTTPTransport()
        self.denylist = denylist
        self.maxResponseBytes = max(1024, maxResponseBytes)
    }

    /// 校验可信配置与一次性授权后发送脱敏请求，最终返回经本地风险门禁收口后的评估结果。
    public func executeAuthorizedExplanation(
        preview: AIPreparedRequestPreview,
        consent: AIPerRequestConsentToken,
        homeDirectory: String? = nil
    ) async throws -> AIRiskGateEvaluation {
        let initialState = await configurationProvider.currentConfigurationState()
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

        // 发送前重新生成脱敏信封与摘要，防止调用方伪造 canonicalRequestData 或 envelopeSHA256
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

        // 远端模式必须先从 Keychain 获取非空凭证（仅在内存构造 Bearer 头，绝不记录或回显）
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

        // 异步读取密钥返回后、提交外发前再次向可信状态源核对当前配置与代次，防止配置被关闭或替换后继续发送
        let latestState = await configurationProvider.currentConfigurationState()
        let latestConfig = latestState.configuration
        let latestGeneration = latestState.generation
        guard latestConfig.mode != .off,
              latestGeneration == initialGeneration,
              latestConfig == initialConfig else {
            throw AIInterpreterError.consentRequired
        }

        // 原子核销已由本门禁签发的一次性逐次授权；任何未签发/不匹配/过期/重放均在此拦截，绝不发起传输
        try await consentGate.consumeConsent(
            consent,
            for: preview,
            recomputedEnvelopeSHA256: recomputedSHA256,
            currentConfiguration: latestConfig,
            currentGeneration: latestGeneration
        )

        var request = URLRequest(
            url: endpointURL,
            cachePolicy: .reloadIgnoringLocalAndRemoteCacheData,
            timeoutInterval: latestConfig.timeoutSeconds
        )
        request.httpMethod = "POST"
        request.httpShouldHandleCookies = false
        request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let bearerToken {
            request.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
        }
        request.httpBody = recomputedData

        let allowedHosts: Set<String> = [normalizedHost]
        let response = try await transport.send(
            request,
            maxBytes: maxResponseBytes,
            timeoutSeconds: latestConfig.timeoutSeconds,
            mode: latestConfig.mode,
            allowedHosts: allowedHosts
        )

        guard response.statusCode == 200 else {
            throw AIInterpreterError.networkFailure(reason: "AI 端点返回非 200 状态码")
        }
        guard let finalURL = response.finalURL else {
            throw AIInterpreterError.networkFailure(reason: "AI 响应缺少最终 URL 证据")
        }
        _ = try AIEndpointPolicy.validateEndpointURL(finalURL, mode: latestConfig.mode, allowedHosts: allowedHosts)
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
