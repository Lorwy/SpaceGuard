import Foundation

/// 服务端只读数据源协议（仅限注入替身或受控只读实现，严禁任意路径/命令/写入操作）。
public protocol ReadOnlyXPCDataSource: Sendable {
    /// 读取助手只读状态摘要。
    func fetchHelperStatus() async -> HelperStatusSummary

    /// 读取本地 APFS 只读快照元信息摘要列表。
    func fetchLocalAPFSSnapshots() async -> [LocalAPFSSnapshotSummary]
}

/// 服务端校验器，负责对入站 XPC 请求执行白名单操作校验、客户端签名身份校验与响应上限校验。
///
/// > Note: 本阶段校验的是请求载荷携带的替身 `XPCClientIdentity` 字段，**不查询权威系统权限，也不是生产级 `SecCode` / `audit_token_t` 双侧代码签名校验**；
/// > 真实双侧代码签名与系统级授权验证留待真实签名环境验收阶段实现。
public struct ReadOnlyXPCServerValidator: Sendable {
    /// 服务端允许访问的受信任客户端签名身份集合。
    public let trustedIdentities: Set<XPCClientIdentity>
    /// 单次响应允许的最大条目数。
    public let maxResponseCount: Int

    /// 初始化服务端校验器。
    /// - Parameters:
    ///   - trustedIdentities: 受信任客户端签名身份白名单集合（自动过滤格式非法的身份）。
    ///   - maxResponseCount: 响应最大条目数，小于 `1` 将钳位为 `1`。
    public init(
        trustedIdentities: Set<XPCClientIdentity>,
        maxResponseCount: Int = 256
    ) {
        self.trustedIdentities = Set(trustedIdentities.filter { $0.isValidFormat() })
        self.maxResponseCount = max(1, maxResponseCount)
    }

    /// 校验原始调用载荷并解析为白名单只读操作。
    /// - Parameter invocation: 原始入站调用载荷。
    /// - Returns: 校验通过时返回白名单操作；否则返回结构化只读错误。
    public func validate(invocation: RawXPCInvocation) -> Result<ReadOnlyXPCOperation, ReadOnlyXPCError> {
        guard let operation = ReadOnlyXPCOperation.parseWhitelisted(invocation.rawOperationName) else {
            return .failure(.operationNotPermitted)
        }
        guard invocation.clientIdentity.isValidFormat() else {
            return .failure(.invalidClientIdentity)
        }
        guard trustedIdentities.contains(invocation.clientIdentity) else {
            return .failure(.untrustedClientIdentity)
        }
        return .success(operation)
    }

    /// 校验响应是否超过安全条目上限。
    /// - Parameter response: 待返回的只读响应。
    /// - Returns: 校验通过返回原响应；超限返回 `.responseLimitExceeded`。
    public func validateResponseLimits(_ response: ReadOnlyXPCResponse) -> Result<ReadOnlyXPCResponse, ReadOnlyXPCError> {
        response.validated(maxCount: maxResponseCount)
    }
}

/// 最小只读 XPC 服务端执行器。
///
/// 仅开放有穷只读操作，严格执行服务端白名单与客户端替身身份校验。
/// 本阶段为纯注入替身实现，不注册真实 LaunchDaemon/SMAppService，不执行真实系统权限或签名校验。
public actor ReadOnlyXPCService {
    private let validator: ReadOnlyXPCServerValidator
    private let dataSource: any ReadOnlyXPCDataSource

    /// 初始化只读 XPC 服务端执行器。
    /// - Parameters:
    ///   - validator: 服务端白名单与签名身份校验器。
    ///   - dataSource: 受控只读数据源替身。
    public init(
        validator: ReadOnlyXPCServerValidator,
        dataSource: any ReadOnlyXPCDataSource
    ) {
        self.validator = validator
        self.dataSource = dataSource
    }

    /// 处理原始入站 XPC 调用。
    /// - Parameter invocation: 原始调用载荷。
    /// - Returns: 校验并执行后的只读响应，或固定文案的结构化错误。
    public func handle(invocation: RawXPCInvocation) async -> Result<ReadOnlyXPCResponse, ReadOnlyXPCError> {
        let operation: ReadOnlyXPCOperation
        switch validator.validate(invocation: invocation) {
        case .success(let validatedOperation):
            operation = validatedOperation
        case .failure(let error):
            return .failure(error)
        }

        let response: ReadOnlyXPCResponse
        switch operation {
        case .queryHelperStatus:
            let summary = await dataSource.fetchHelperStatus()
            response = .helperStatus(summary)
        case .listLocalAPFSSnapshotNames:
            let snapshots = await dataSource.fetchLocalAPFSSnapshots()
            response = .localAPFSSnapshots(snapshots)
        }

        return validator.validateResponseLimits(response)
    }

    /// 处理强类型只读 XPC 请求。
    /// - Parameter request: 强类型只读请求。
    /// - Returns: 校验并执行后的只读响应，或固定文案的结构化错误。
    public func handle(request: ReadOnlyXPCRequest) async -> Result<ReadOnlyXPCResponse, ReadOnlyXPCError> {
        await handle(invocation: RawXPCInvocation(request: request))
    }
}
