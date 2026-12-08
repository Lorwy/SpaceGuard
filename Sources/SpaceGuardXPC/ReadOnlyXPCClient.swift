import Foundation

/// 只读辅助入口的当前可用性评估结果。
public enum ReadOnlyXPCAvailability: Sendable, Equatable {
    /// 所有前置门禁均已满足，可发起白名单只读查询。
    case available
    /// 处于安全降级状态，附带固定本地文案的结构化原因。
    case degraded(reason: ReadOnlyXPCError)

    /// 是否可直接发起只读辅助查询。
    public var isAvailable: Bool {
        if case .available = self {
            return true
        }
        return false
    }
}

/// XPC 最小只读辅助入口客户端。
///
/// 每次调用均强制执行四重前置门禁：
/// 1. 全局配置必须已开启（默认关闭）；
/// 2. 助手安装状态必须为 `.installedEnabled`；
/// 3. 权限存储状态必须为 `.granted`（已拒绝/已撤销立即拦截）；
/// 4. 本地客户端签名身份必须通过格式校验；
/// 随后施加单次请求超时与响应条目上限保护，任何失败均安全降级为结构化 `ReadOnlyXPCError`。
public actor ReadOnlyXPCClient {
    private var configuration: XPCFeatureConfiguration
    private let clientIdentity: XPCClientIdentity
    private let permissionStore: any XPCPermissionStore
    private let transport: any ReadOnlyXPCTransport

    /// 初始化只读 XPC 客户端。
    /// - Parameters:
    ///   - configuration: 功能开关与安装态配置，默认 `.disabledDefault`（默认关闭、未安装）。
    ///   - clientIdentity: 当前客户端代码签名身份。
    ///   - permissionStore: 权限状态存储，默认 `InMemoryXPCPermissionStore()`。
    ///   - transport: 传输通道，默认 `DisabledReadOnlyXPCTransport()`。
    public init(
        configuration: XPCFeatureConfiguration = .disabledDefault,
        clientIdentity: XPCClientIdentity,
        permissionStore: any XPCPermissionStore = InMemoryXPCPermissionStore(),
        transport: any ReadOnlyXPCTransport = DisabledReadOnlyXPCTransport()
    ) {
        self.configuration = configuration
        self.clientIdentity = clientIdentity
        self.permissionStore = permissionStore
        self.transport = transport
    }

    /// 获取当前功能配置快照。
    public func currentConfiguration() -> XPCFeatureConfiguration {
        configuration
    }

    /// 更新功能配置（例如由设置或安装探测更新状态）。
    public func updateConfiguration(_ newConfiguration: XPCFeatureConfiguration) {
        self.configuration = newConfiguration
    }

    /// 评估当前只读辅助入口是否可用，不可用时返回结构化降级原因（绝不抛异常，不影响主应用扫盘）。
    public func evaluateAvailability() async -> ReadOnlyXPCAvailability {
        if let gateError = await checkPreflightGates() {
            return .degraded(reason: gateError)
        }
        return .available
    }

    /// 显式撤销当前只读辅助访问权限，后续所有请求立即被拒绝。
    @discardableResult
    public func revokePermission() async -> XPCPermissionState {
        await permissionStore.revoke()
    }

    /// 查询助手只读状态摘要。
    public func queryHelperStatus() async -> Result<HelperStatusSummary, ReadOnlyXPCError> {
        switch await execute(operation: .queryHelperStatus) {
        case .success(.helperStatus(let summary)):
            return .success(summary)
        case .success(.localAPFSSnapshots):
            return .failure(.transportUnavailable)
        case .failure(let error):
            return .failure(error)
        }
    }

    /// 列出本地 APFS 只读快照元信息摘要。
    public func listLocalAPFSSnapshots() async -> Result<[LocalAPFSSnapshotSummary], ReadOnlyXPCError> {
        switch await execute(operation: .listLocalAPFSSnapshotNames) {
        case .success(.localAPFSSnapshots(let snapshots)):
            return .success(snapshots)
        case .success(.helperStatus):
            return .failure(.transportUnavailable)
        case .failure(let error):
            return .failure(error)
        }
    }

    /// 执行有穷白名单只读操作，带前置门禁、超时保护与响应上限校验。
    public func execute(operation: ReadOnlyXPCOperation) async -> Result<ReadOnlyXPCResponse, ReadOnlyXPCError> {
        if let gateError = await checkPreflightGates() {
            return .failure(gateError)
        }

        let request = ReadOnlyXPCRequest(
            operation: operation,
            clientIdentity: clientIdentity
        )

        let timeoutNanoseconds = Self.timeoutNanoseconds(from: configuration.requestTimeoutSeconds)
        let rawResult = await sendWithTimeout(request: request, timeoutNanoseconds: timeoutNanoseconds)

        switch rawResult {
        case .success(let response):
            return response.validated(maxCount: configuration.maxResponseCount)
        case .failure(let error):
            return .failure(error)
        }
    }

    // MARK: - 内部门禁与超时辅助

    private func checkPreflightGates() async -> ReadOnlyXPCError? {
        guard configuration.isEnabled else {
            return .featureDisabled
        }

        switch configuration.installationState {
        case .notInstalled:
            return .helperNotInstalled
        case .installedDisabled:
            return .helperDisabledInSystem
        case .requiresApproval:
            return .helperRequiresApproval
        case .installedEnabled:
            break
        }

        let permissionState = await permissionStore.currentState()
        switch permissionState {
        case .notDetermined:
            return .permissionNotDetermined
        case .denied:
            return .permissionDenied
        case .revoked:
            return .permissionRevoked
        case .granted:
            break
        }

        guard clientIdentity.isValidFormat() else {
            return .invalidClientIdentity
        }

        return nil
    }

    private func sendWithTimeout(
        request: ReadOnlyXPCRequest,
        timeoutNanoseconds: UInt64
    ) async -> Result<ReadOnlyXPCResponse, ReadOnlyXPCError> {
        let transportRef = self.transport
        return await withTaskGroup(of: Result<ReadOnlyXPCResponse, ReadOnlyXPCError>.self) { group in
            group.addTask {
                await transportRef.send(request)
            }
            group.addTask {
                do {
                    try await Task.sleep(nanoseconds: timeoutNanoseconds)
                    return .failure(.requestTimedOut)
                } catch {
                    return .failure(.requestTimedOut)
                }
            }

            let firstResult = await group.next() ?? .failure(.transportUnavailable)
            group.cancelAll()
            return firstResult
        }
    }

    private static func timeoutNanoseconds(from seconds: TimeInterval) -> UInt64 {
        let clamped = max(0.05, min(seconds, 60.0))
        return UInt64(clamped * 1_000_000_000)
    }
}
