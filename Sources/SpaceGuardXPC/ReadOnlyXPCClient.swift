import Foundation

/// 只读辅助入口的当前可用性评估结果。
public enum ReadOnlyXPCAvailability: Sendable, Equatable {
    /// 配置及权限允许尝试白名单只读查询；不表示助手已连接或可达。
    case available
    /// 处于安全降级状态，附带固定本地文案的结构化原因。
    case degraded(reason: ReadOnlyXPCError)

    /// 是否可尝试发起只读辅助查询。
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
/// 且在每次异步挂起（`await`）返回后均会重新核对配置代次与最新权限状态，
/// 防止挂起期间发生禁用、切换或撤销时仍使用过期快照继续发送或返回结果。
public actor ReadOnlyXPCClient {
    private var configuration: XPCFeatureConfiguration
    /// 单调递增的配置代次，用于跨异步边界检测配置是否发生过变更。
    private var configurationGeneration: UInt64 = 0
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

    /// 更新功能配置并递增配置代次（使任何在途挂起检查在恢复后立即失效）。
    public func updateConfiguration(_ newConfiguration: XPCFeatureConfiguration) {
        self.configuration = newConfiguration
        self.configurationGeneration &+= 1
    }

    /// 仅评估本地前置条件与已知禁用传输，不发请求，也不探测助手连接。
    public func evaluateAvailability() async -> ReadOnlyXPCAvailability {
        switch await checkPreflightGates() {
        case .success:
            // 配置和权限就绪不代表已接入助手；默认禁用传输不可能完成请求。
            if transport is DisabledReadOnlyXPCTransport { return .degraded(reason: .transportUnavailable) }
            return .available
        case .failure(let error):
            return .degraded(reason: error)
        }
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

    /// 执行有穷白名单只读操作，跨异步边界复核配置代次与权限状态，并施加协同取消超时与响应上限校验。
    public func execute(operation: ReadOnlyXPCOperation) async -> Result<ReadOnlyXPCResponse, ReadOnlyXPCError> {
        let capturedSnapshot: XPCFeatureConfiguration
        let capturedGeneration: UInt64
        switch await checkPreflightGates() {
        case .success(let checked):
            capturedSnapshot = checked.configuration
            capturedGeneration = checked.generation
        case .failure(let error):
            return .failure(error)
        }

        let request = ReadOnlyXPCRequest(
            operation: operation,
            clientIdentity: clientIdentity
        )

        let timeoutNanoseconds = Self.timeoutNanoseconds(from: capturedSnapshot.requestTimeoutSeconds)
        let rawResult = await sendWithCooperativeTimeout(
            request: request,
            timeoutNanoseconds: timeoutNanoseconds
        )

        // 传输挂起返回后再次核对配置代次与最新权限状态，防止期间禁用/撤销导致过期结果透出。
        if let postFlightError = await reverifyAfterSuspension(
            expectedConfiguration: capturedSnapshot,
            expectedGeneration: capturedGeneration
        ) {
            return .failure(postFlightError)
        }

        switch rawResult {
        case .success(let response):
            return response.validated(maxCount: capturedSnapshot.maxResponseCount)
        case .failure(let error):
            return .failure(error)
        }
    }

    // MARK: - 内部同步/异步门禁与协同取消超时辅助

    private func checkPreflightGates() async -> Result<(configuration: XPCFeatureConfiguration, generation: UInt64), ReadOnlyXPCError> {
        // 1. 挂起前捕获当前不可变快照与代次，并做同步门禁检查。
        let entrySnapshot = configuration
        let entryGeneration = configurationGeneration
        if let syncError = validateConfigurationAndIdentity(entrySnapshot) {
            return .failure(syncError)
        }

        // 2. 异步读取权限状态。
        let permissionState = await permissionStore.currentState()

        // 3. 挂起返回后立即复核配置快照、代次及权限状态，禁止使用过期快照。
        if let postReadError = verifyConfigurationAndPermission(
            expectedConfiguration: entrySnapshot,
            expectedGeneration: entryGeneration,
            permissionState: permissionState
        ) {
            return .failure(postReadError)
        }

        return .success((entrySnapshot, entryGeneration))
    }

    private func reverifyAfterSuspension(
        expectedConfiguration: XPCFeatureConfiguration,
        expectedGeneration: UInt64
    ) async -> ReadOnlyXPCError? {
        let latestPermission = await permissionStore.currentState()
        return verifyConfigurationAndPermission(
            expectedConfiguration: expectedConfiguration,
            expectedGeneration: expectedGeneration,
            permissionState: latestPermission
        )
    }

    private func verifyConfigurationAndPermission(
        expectedConfiguration: XPCFeatureConfiguration,
        expectedGeneration: UInt64,
        permissionState: XPCPermissionState
    ) -> ReadOnlyXPCError? {
        if let latestSyncError = validateConfigurationAndIdentity(configuration) {
            return latestSyncError
        }
        guard configurationGeneration == expectedGeneration, configuration == expectedConfiguration else {
            // 挂起期间配置被切换或重置，立即中止当前在途请求。
            return .featureDisabled
        }
        return validatePermissionState(permissionState)
    }

    private func validateConfigurationAndIdentity(_ config: XPCFeatureConfiguration) -> ReadOnlyXPCError? {
        guard config.isEnabled else {
            return .featureDisabled
        }

        switch config.installationState {
        case .notInstalled:
            return .helperNotInstalled
        case .installedDisabled:
            return .helperDisabledInSystem
        case .requiresApproval:
            return .helperRequiresApproval
        case .installedEnabled:
            break
        }

        guard clientIdentity.isValidFormat() else {
            return .invalidClientIdentity
        }

        return nil
    }

    private func validatePermissionState(_ permissionState: XPCPermissionState) -> ReadOnlyXPCError? {
        switch permissionState {
        case .notDetermined:
            return .permissionNotDetermined
        case .denied:
            return .permissionDenied
        case .revoked:
            return .permissionRevoked
        case .granted:
            return nil
        }
    }

    /// 协同取消超时包装：
    /// 仅保证对支持 Swift 协同取消（`Task.checkCancellation()` / 可取消挂起）的内存替身按时返回 `.requestTimedOut`；
    /// 生产端真实 `NSXPCConnection` 若存在不响应协同取消的底层阻塞，其中断与 `invalidate()` 需在真实 XPC 接入阶段另行实现和验证。
    private func sendWithCooperativeTimeout(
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
