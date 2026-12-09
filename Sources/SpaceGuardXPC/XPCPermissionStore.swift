import Foundation

/// XPC 只读辅助权限持久化与查询协议。
public protocol XPCPermissionStore: Sendable {
    /// 获取当前权限状态。
    func currentState() async -> XPCPermissionState

    /// 尝试授予权限。
    /// - Parameter reauthorizeAfterRevocation: 若当前处于 `.revoked` 状态，必须显式传入 `true` 表示用户重新确认授权，否则拒绝免确认恢复。
    /// - Returns: 更新后的权限状态；若因撤销后未显式重新确认而被阻止，则返回 `.revoked`。
    @discardableResult
    func grant(reauthorizeAfterRevocation: Bool) async -> XPCPermissionState

    /// 记录用户拒绝授权。
    @discardableResult
    func deny() async -> XPCPermissionState

    /// 显式撤销权限。撤销后立即拒绝后续请求，且不可通过普通静默方式免确认恢复。
    @discardableResult
    func revoke() async -> XPCPermissionState
}

/// 基于内存状态的线程安全权限存储替身（默认状态为 `.notDetermined`）。
public actor InMemoryXPCPermissionStore: XPCPermissionStore {
    private var state: XPCPermissionState

    /// 初始化内存权限存储。
    /// - Parameter initialState: 初始权限状态，默认 `.notDetermined`。
    public init(initialState: XPCPermissionState = .notDetermined) {
        self.state = initialState
    }

    public func currentState() async -> XPCPermissionState {
        state
    }

    @discardableResult
    public func grant(reauthorizeAfterRevocation: Bool = false) async -> XPCPermissionState {
        // 一旦权限被显式撤销，严禁在未经过用户显式重新确认的情况下免确认恢复。
        if state == .revoked && !reauthorizeAfterRevocation {
            return state
        }
        state = .granted
        return state
    }

    @discardableResult
    public func deny() async -> XPCPermissionState {
        // 已撤销状态下保持撤销记录语义，防止降级为普通拒绝后绕过重新确认门禁。
        if state != .revoked {
            state = .denied
        }
        return state
    }

    @discardableResult
    public func revoke() async -> XPCPermissionState {
        state = .revoked
        return state
    }
}
