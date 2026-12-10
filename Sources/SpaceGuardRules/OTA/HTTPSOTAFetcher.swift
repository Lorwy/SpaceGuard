import Foundation
import SpaceGuardCore

/// OTA 生产更新源端点与有界传输安全配置。
///
/// 强校验所有传输边界：仅允许 `https`、非空合法主机名与 `allowedHosts` 白名单，
/// 禁止嵌入凭据、查询参数、片段及路径穿越段，并为签名、清单与规则体分别设置独立字节上限。
public struct OTAEndpointConfiguration: Sendable, Equatable {
    /// 更新源基准 HTTPS URL
    public let baseURL: URL

    /// 允许访问的小写主机名白名单（默认仅包含 `baseURL.host`）
    public let allowedHosts: Set<String>

    /// 清单文件名组件（默认 `"manifest.json"`）
    public let manifestPathComponent: String

    /// 规则包文件名组件（默认 `"rules.json"`）
    public let rulesPathComponent: String

    /// 签名文件名组件（默认 `"manifest.sig"`）
    public let signaturePathComponent: String

    /// 单次请求超时时间（秒，范围 `1...60`）
    public let timeoutInterval: TimeInterval

    /// 签名文件最大允许字节数（范围 `64...4096`，默认 `512`）
    public let maxSignatureBytes: Int

    /// 清单文件最大允许字节数（范围 `256...1_048_576`，默认 `65_536`）
    public let maxManifestBytes: Int

    /// 规则文件最大允许字节数（范围 `256...16_777_216`，默认 `2_097_152`）
    public let maxRulesBytes: Int

    /// 创建并严格校验 OTA 端点配置。
    public init(
        baseURL: URL,
        allowedHosts: Set<String>? = nil,
        manifestPathComponent: String = "manifest.json",
        rulesPathComponent: String = "rules.json",
        signaturePathComponent: String = "manifest.sig",
        timeoutInterval: TimeInterval = 15,
        maxSignatureBytes: Int = 512,
        maxManifestBytes: Int = 65_536,
        maxRulesBytes: Int = 2_097_152
    ) throws {
        let normalizedHost = try Self.validateBaseURL(baseURL)

        let normalizedAllowedHosts: Set<String>
        if let allowedHosts {
            guard !allowedHosts.isEmpty else {
                throw SpaceGuardError.invalidRulePack(reason: "OTA 允许主机白名单不能为空")
            }
            var validated = Set<String>()
            for rawHost in allowedHosts {
                validated.insert(try Self.validateHostString(rawHost))
            }
            guard validated.contains(normalizedHost) else {
                throw SpaceGuardError.invalidRulePack(
                    reason: "OTA 允许主机白名单未包含基准端点主机 \(normalizedHost)"
                )
            }
            normalizedAllowedHosts = validated
        } else {
            normalizedAllowedHosts = [normalizedHost]
        }

        try Self.validatePathComponent(manifestPathComponent, label: "manifest")
        try Self.validatePathComponent(rulesPathComponent, label: "rules")
        try Self.validatePathComponent(signaturePathComponent, label: "signature")

        guard Set([manifestPathComponent, rulesPathComponent, signaturePathComponent]).count == 3 else {
            throw SpaceGuardError.invalidRulePack(reason: "OTA 签名、清单与规则文件名组件不能重复")
        }

        guard timeoutInterval.isFinite, timeoutInterval >= 1, timeoutInterval <= 60 else {
            throw SpaceGuardError.invalidRulePack(reason: "OTA 请求超时时间必须在 1...60 秒范围内")
        }
        guard (64...4096).contains(maxSignatureBytes) else {
            throw SpaceGuardError.invalidRulePack(reason: "OTA 签名字节上限必须在 64...4096 范围内")
        }
        guard (256...1_048_576).contains(maxManifestBytes) else {
            throw SpaceGuardError.invalidRulePack(reason: "OTA 清单字节上限必须在 256...1_048_576 范围内")
        }
        guard (256...16_777_216).contains(maxRulesBytes) else {
            throw SpaceGuardError.invalidRulePack(reason: "OTA 规则字节上限必须在 256...16_777_216 范围内")
        }

        self.baseURL = baseURL
        self.allowedHosts = normalizedAllowedHosts
        self.manifestPathComponent = manifestPathComponent
        self.rulesPathComponent = rulesPathComponent
        self.signaturePathComponent = signaturePathComponent
        self.timeoutInterval = timeoutInterval
        self.maxSignatureBytes = maxSignatureBytes
        self.maxManifestBytes = maxManifestBytes
        self.maxRulesBytes = maxRulesBytes
    }

    /// 构造并复核签名文件 HTTPS URL。
    public func signatureURL() throws -> URL {
        try buildValidatedArtifactURL(component: signaturePathComponent)
    }

    /// 构造并复核清单文件 HTTPS URL。
    public func manifestURL() throws -> URL {
        try buildValidatedArtifactURL(component: manifestPathComponent)
    }

    /// 构造并复核规则文件 HTTPS URL。
    public func rulesURL() throws -> URL {
        try buildValidatedArtifactURL(component: rulesPathComponent)
    }

    private func buildValidatedArtifactURL(component: String) throws -> URL {
        let candidate = baseURL.appendingPathComponent(component, isDirectory: false)
        try Self.validateRequestURL(candidate, allowedHosts: allowedHosts)
        return candidate
    }

    /// 复核单个请求 URL 是否满足 HTTPS、无凭据/查询/片段、且主机名命中白名单。
    static func validateRequestURL(_ url: URL, allowedHosts: Set<String>) throws {
        let host = try validateBaseURL(url)
        guard allowedHosts.contains(host) else {
            throw SpaceGuardError.invalidRulePack(reason: "OTA 目标主机 \(host) 不在允许白名单内")
        }
    }

    private static func validateBaseURL(_ url: URL) throws -> String {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw SpaceGuardError.invalidRulePack(reason: "OTA URL 无法解析: \(url.absoluteString)")
        }
        guard components.scheme?.lowercased() == "https" else {
            throw SpaceGuardError.invalidRulePack(reason: "OTA 仅允许 HTTPS 协议，拒绝不安全协议")
        }
        guard components.user == nil, components.password == nil else {
            throw SpaceGuardError.invalidRulePack(reason: "OTA URL 禁止携带用户凭据")
        }
        guard components.query == nil, components.fragment == nil else {
            throw SpaceGuardError.invalidRulePack(reason: "OTA URL 禁止携带查询参数或片段")
        }
        guard let host = components.host else {
            throw SpaceGuardError.invalidRulePack(reason: "OTA URL 缺少主机名")
        }
        let normalizedHost = try validateHostString(host)

        let path = components.percentEncodedPath
        guard !path.utf8.contains(0) else {
            throw SpaceGuardError.invalidRulePack(reason: "OTA URL 路径包含非法空字节")
        }
        let segments = path.split(separator: "/", omittingEmptySubsequences: false)
        if segments.contains("..") || segments.contains(".") {
            throw SpaceGuardError.invalidRulePack(reason: "OTA URL 路径禁止包含 . 或 .. 段")
        }
        return normalizedHost
    }

    private static func validateHostString(_ rawHost: String) throws -> String {
        let normalized = rawHost.lowercased()
        guard !normalized.isEmpty,
              !normalized.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0) || $0.value < 0x20 || $0.value == 0x7F }) else {
            throw SpaceGuardError.invalidRulePack(reason: "OTA 主机名格式非法: \(rawHost)")
        }
        return normalized
    }

    private static func validatePathComponent(_ component: String, label: String) throws {
        guard !component.isEmpty,
              component != ".",
              component != "..",
              !component.contains("/"),
              !component.contains("?"),
              !component.contains("#"),
              !component.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0) || $0.value < 0x20 || $0.value == 0x7F }) else {
            throw SpaceGuardError.invalidRulePack(reason: "OTA \(label) 文件名组件非法: \(component)")
        }
    }
}

/// OTA HTTP 响应承载结构（供传输抽象与严格复核使用）。
public struct OTAHTTPResponse: Sendable, Equatable {
    /// HTTP 状态码
    public let statusCode: Int

    /// 响应体原始字节流
    public let body: Data

    /// 响应最终 URL（若可用，用于复核主机白名单与 HTTPS 协议）
    public let finalURL: URL?

    /// 响应头声明的预期长度（若未知则为 `nil`）
    public let expectedContentLength: Int64?

    /// 创建 OTA HTTP 响应结构。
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

/// 可注入的有界 HTTP 传输协议（支持生产 `URLSession` 与离线替身测试）。
public protocol OTAHTTPTransporting: Sendable {
    /// 发送单次只读请求并强制限制最大接收字节数与允许主机白名单。
    func send(_ request: URLRequest, maxBytes: Int, allowedHosts: Set<String>) async throws -> OTAHTTPResponse
}

/// 基于加固 `URLSession` 的有界 HTTPS 传输实现。
///
/// 强制禁用 Cookie、磁盘/内存缓存、持久凭据存储与一切 HTTP 重定向，
/// 并在流式接收过程中实时执行字节上限熔断以防止大载荷 OOM。
public final class URLSessionOTAHTTPTransport: OTAHTTPTransporting, @unchecked Sendable {
    private let timeoutInterval: TimeInterval
    private let protocolClasses: [AnyClass]?

    /// 创建加固型 `URLSession` OTA 传输器。
    public init(timeoutInterval: TimeInterval = 15) {
        self.timeoutInterval = timeoutInterval
        self.protocolClasses = nil
    }

    /// 内部测试构造器：仅在当前独立 `URLSessionConfiguration` 注入离线 `URLProtocol`，绝不全局注册。
    init(timeoutInterval: TimeInterval = 15, protocolClasses: [AnyClass]?) {
        self.timeoutInterval = timeoutInterval
        self.protocolClasses = protocolClasses
    }

    /// 构造禁用 Cookie、缓存、持久凭据且强制最低 TLS 1.2 的 `URLSessionConfiguration`。
    public static func makeHardenedConfiguration(timeoutInterval: TimeInterval) -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        config.urlCache = nil
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.waitsForConnectivity = false
        config.tlsMinimumSupportedProtocolVersion = .TLSv12
        config.timeoutIntervalForRequest = timeoutInterval
        config.timeoutIntervalForResource = timeoutInterval
        return config
    }

    /// 执行单次有界 HTTPS GET 请求并在重定向、非 200 状态或超限时立即取消熔断。
    public func send(
        _ request: URLRequest,
        maxBytes: Int,
        allowedHosts: Set<String>
    ) async throws -> OTAHTTPResponse {
        guard maxBytes > 0 else {
            throw SpaceGuardError.invalidRulePack(reason: "OTA 传输最大字节上限必须大于 0")
        }
        guard let url = request.url else {
            throw SpaceGuardError.invalidRulePack(reason: "OTA 请求缺少 URL")
        }
        try OTAEndpointConfiguration.validateRequestURL(url, allowedHosts: allowedHosts)

        let config = Self.makeHardenedConfiguration(timeoutInterval: timeoutInterval)
        if let protocolClasses {
            config.protocolClasses = protocolClasses
        }

        let delegate = BoundedOTADataTaskDelegate(maxBytes: maxBytes, allowedHosts: allowedHosts)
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

/// 顺序无关的一次性传输终态状态机：无论取消/完成回调发生在 continuation 登记之前、之中还是之后，
/// 均保证最终只向等待者交付一次结果，彻底消除提前取消导致的永久挂起或二次 resume 崩溃。
internal final class OTAOneShotTransferState: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<OTAHTTPResponse, Error>?
    private var settledResult: Result<OTAHTTPResponse, Error>?
    private var hasResumed = false

    var isSettled: Bool {
        lock.withLock { settledResult != nil }
    }

    /// 登记等待者 continuation；若此前已记录终态，则立即消费并返回该终态（且不应再启动底层任务）。
    func attach(
        continuation: CheckedContinuation<OTAHTTPResponse, Error>
    ) -> (immediateResult: Result<OTAHTTPResponse, Error>?, shouldStartTask: Bool) {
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

    /// 写入终态结果；若已存在终态则忽略，若等待者已登记则取出 continuation 供锁外立即 resume。
    func settle(
        _ result: Result<OTAHTTPResponse, Error>
    ) -> (continuation: CheckedContinuation<OTAHTTPResponse, Error>, result: Result<OTAHTTPResponse, Error>)? {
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

/// 管理单次 `URLSessionDataTask` 流式有界读取与一次性 Continuation 收敛的内部委托。
private final class BoundedOTADataTaskDelegate: NSObject, URLSessionDataDelegate, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let transferState = OTAOneShotTransferState()
    private let maxBytes: Int
    private let allowedHosts: Set<String>

    private var buffer = Data()
    private var statusCode: Int?
    private var finalURL: URL?
    private var expectedContentLength: Int64?
    private var terminalError: Error?
    private weak var session: URLSession?
    private weak var task: URLSessionDataTask?

    init(maxBytes: Int, allowedHosts: Set<String>) {
        self.maxBytes = maxBytes
        self.allowedHosts = allowedHosts
    }

    func bind(session: URLSession, task: URLSessionDataTask) {
        lock.withLock {
            self.session = session
            self.task = task
        }
    }

    func start(continuation: CheckedContinuation<OTAHTTPResponse, Error>) {
        if Task.isCancelled {
            _ = transferState.settle(.failure(SpaceGuardError.cancelled))
        }

        let attachment = transferState.attach(continuation: continuation)
        if let immediateResult = attachment.immediateResult {
            let targets = lock.withLock { (task, session) }
            targets.0?.cancel()
            targets.1?.invalidateAndCancel()
            continuation.resume(with: immediateResult)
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
                terminalError = SpaceGuardError.cancelled
            }
            return (task, session)
        }
        let pending = transferState.settle(.failure(SpaceGuardError.cancelled))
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
                terminalError = SpaceGuardError.invalidRulePack(
                    reason: "OTA 传输禁止任何 HTTP 重定向（状态码 \(response.statusCode)）"
                )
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
        guard let httpResponse = response as? HTTPURLResponse else {
            failBeforeFinish(
                SpaceGuardError.invalidRulePack(reason: "OTA 响应不是有效的 HTTPURLResponse"),
                completionHandler: completionHandler
            )
            return
        }

        guard let responseURL = httpResponse.url else {
            failBeforeFinish(
                SpaceGuardError.invalidRulePack(reason: "OTA 响应缺少最终 URL 证据"),
                completionHandler: completionHandler
            )
            return
        }

        do {
            try OTAEndpointConfiguration.validateRequestURL(responseURL, allowedHosts: allowedHosts)
        } catch {
            failBeforeFinish(error, completionHandler: completionHandler)
            return
        }

        guard httpResponse.statusCode == 200 else {
            failBeforeFinish(
                SpaceGuardError.invalidRulePack(reason: "OTA HTTP 状态码非 200（实际 \(httpResponse.statusCode)）"),
                completionHandler: completionHandler
            )
            return
        }

        let expected = httpResponse.expectedContentLength
        if expected > 0 && expected > Int64(maxBytes) {
            failBeforeFinish(
                SpaceGuardError.invalidRulePack(
                    reason: "OTA 响应声明长度 \(expected) 超过安全上限 \(maxBytes) 字节"
                ),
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
        var exceededError: SpaceGuardError?
        lock.withLock {
            guard terminalError == nil else { return }
            let projected = buffer.count + data.count
            if projected > maxBytes {
                exceededError = SpaceGuardError.invalidRulePack(
                    reason: "OTA 响应流实际字节数（\(projected)）超过上限 \(maxBytes) 字节，已熔断"
                )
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
        let outcome: (Result<OTAHTTPResponse, Error>, URLSession?) = lock.withLock {
            let activeSession = self.session

            if let recorded = terminalError {
                return (.failure(recorded), activeSession)
            }
            if let error {
                let nsError = error as NSError
                if (nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled) || Task.isCancelled {
                    return (.failure(SpaceGuardError.cancelled), activeSession)
                }
                return (
                    .failure(SpaceGuardError.invalidRulePack(reason: "OTA 网络请求失败: \(error.localizedDescription)")),
                    activeSession
                )
            }
            guard let verifiedStatus = statusCode,
                  verifiedStatus == 200,
                  let verifiedURL = finalURL else {
                return (
                    .failure(SpaceGuardError.invalidRulePack(reason: "OTA 响应缺少已验证的 HTTP 200 状态码或最终 URL 证据")),
                    activeSession
                )
            }
            guard !buffer.isEmpty else {
                return (.failure(SpaceGuardError.invalidRulePack(reason: "OTA 响应内容为空")), activeSession)
            }
            let response = OTAHTTPResponse(
                statusCode: verifiedStatus,
                body: buffer,
                finalURL: verifiedURL,
                expectedContentLength: expectedContentLength
            )
            return (.success(response), activeSession)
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

/// 生产级有界 HTTPS OTA 更新源拉取器。
///
/// 仅在显式调用 `fetchLatest()` 时按「签名 → 清单 → 规则体」顺序发起三次有界只读请求，
/// 并在返回 `OTAFetchPayload` 前对响应状态码、最终主机白名单及字节边界执行双重防御复核。
public struct HTTPSOTAFetcher: OTAFetching, Sendable {
    /// 已校验的端点与有界配置
    public let configuration: OTAEndpointConfiguration

    private let transport: any OTAHTTPTransporting

    /// 创建有界 HTTPS OTA 拉取器；未传入 `transport` 时默认使用加固型 `URLSessionOTAHTTPTransport`。
    public init(
        configuration: OTAEndpointConfiguration,
        transport: (any OTAHTTPTransporting)? = nil
    ) {
        self.configuration = configuration
        self.transport = transport ?? URLSessionOTAHTTPTransport(timeoutInterval: configuration.timeoutInterval)
    }

    /// 依次拉取 `manifest.sig`、`manifest.json` 与 `rules.json` 三元组并组装为 `OTAFetchPayload`。
    public func fetchLatest() async throws -> OTAFetchPayload {
        let signatureData = try await fetchArtifact(
            url: try configuration.signatureURL(),
            maxBytes: configuration.maxSignatureBytes,
            artifactLabel: "signature"
        )
        let manifestData = try await fetchArtifact(
            url: try configuration.manifestURL(),
            maxBytes: configuration.maxManifestBytes,
            artifactLabel: "manifest"
        )
        let rulesData = try await fetchArtifact(
            url: try configuration.rulesURL(),
            maxBytes: configuration.maxRulesBytes,
            artifactLabel: "rules"
        )

        return OTAFetchPayload(
            manifestData: manifestData,
            rulesData: rulesData,
            signatureData: signatureData
        )
    }

    private func fetchArtifact(url: URL, maxBytes: Int, artifactLabel: String) async throws -> Data {
        try OTAEndpointConfiguration.validateRequestURL(url, allowedHosts: configuration.allowedHosts)

        var request = URLRequest(
            url: url,
            cachePolicy: .reloadIgnoringLocalAndRemoteCacheData,
            timeoutInterval: configuration.timeoutInterval
        )
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false

        let response = try await transport.send(
            request,
            maxBytes: maxBytes,
            allowedHosts: configuration.allowedHosts
        )

        // 双重防御复核：即使注入自定义 transport 也不能绕过状态码、最终 URL 证据、主机白名单、非空与字节上限
        guard response.statusCode == 200 else {
            throw SpaceGuardError.invalidRulePack(
                reason: "OTA \(artifactLabel) 响应状态码非 200（实际 \(response.statusCode)）"
            )
        }
        guard let finalURL = response.finalURL else {
            throw SpaceGuardError.invalidRulePack(
                reason: "OTA \(artifactLabel) 响应缺少最终 URL 证据"
            )
        }
        try OTAEndpointConfiguration.validateRequestURL(finalURL, allowedHosts: configuration.allowedHosts)
        if let expected = response.expectedContentLength, expected > Int64(maxBytes) {
            throw SpaceGuardError.invalidRulePack(
                reason: "OTA \(artifactLabel) 声明字节数超过上限 \(maxBytes)"
            )
        }
        guard !response.body.isEmpty, response.body.count <= maxBytes else {
            throw SpaceGuardError.invalidRulePack(
                reason: "OTA \(artifactLabel) 载荷为空或超过上限 \(maxBytes) 字节"
            )
        }
        return response.body
    }
}
