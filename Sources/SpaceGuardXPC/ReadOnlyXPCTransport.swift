import Foundation

/// 只读 XPC 传输通道协议。
///
/// 默认注入 `DisabledReadOnlyXPCTransport`，确保未开启或未安装时不触发任何系统 XPC 连接。
public protocol ReadOnlyXPCTransport: Sendable {
    /// 发送只读 XPC 请求并返回结构化结果（不向调用方抛出未捕获异常）。
    func send(_ request: ReadOnlyXPCRequest) async -> Result<ReadOnlyXPCResponse, ReadOnlyXPCError>
}

/// 默认关闭/不可用传输替身。
///
/// 在助手未启用、未安装或不可用时始终安全降级返回固定错误，绝不连接真实系统服务。
public struct DisabledReadOnlyXPCTransport: ReadOnlyXPCTransport {
    private let failureReason: ReadOnlyXPCError

    /// 初始化默认关闭传输替身。
    /// - Parameter failureReason: 降级返回的固定结构化错误，默认 `.transportUnavailable`。
    public init(failureReason: ReadOnlyXPCError = .transportUnavailable) {
        self.failureReason = failureReason
    }

    public func send(_ request: ReadOnlyXPCRequest) async -> Result<ReadOnlyXPCResponse, ReadOnlyXPCError> {
        .failure(failureReason)
    }
}

/// 内存回环传输替身，用于端到端注入测试闭环与延迟/故障模拟。
///
/// 支持 Swift 结构化并发协同取消（`Task.sleep` 响应取消并映射为 `.requestTimedOut`）。
public struct InMemoryLoopbackXPCTransport: ReadOnlyXPCTransport {
    private let service: ReadOnlyXPCService
    private let simulatedDelayNanoseconds: UInt64
    private let simulatedTransportFailure: ReadOnlyXPCError?

    /// 初始化内存回环传输替身。
    /// - Parameters:
    ///   - service: 接收请求的受控服务端实例。
    ///   - simulatedDelayNanoseconds: 模拟网络/IPC 延迟纳秒数，默认 `0`。
    ///   - simulatedTransportFailure: 若非 `nil`，直接模拟传输层故障并映射为固定错误。
    public init(
        service: ReadOnlyXPCService,
        simulatedDelayNanoseconds: UInt64 = 0,
        simulatedTransportFailure: ReadOnlyXPCError? = nil
    ) {
        self.service = service
        self.simulatedDelayNanoseconds = simulatedDelayNanoseconds
        self.simulatedTransportFailure = simulatedTransportFailure
    }

    public func send(_ request: ReadOnlyXPCRequest) async -> Result<ReadOnlyXPCResponse, ReadOnlyXPCError> {
        if let simulatedTransportFailure {
            return .failure(simulatedTransportFailure)
        }

        if simulatedDelayNanoseconds > 0 {
            do {
                try await Task.sleep(nanoseconds: simulatedDelayNanoseconds)
            } catch {
                // 任务被取消时（例如客户端超时触发）统一映射为结构化超时错误，不透传底层异常。
                return .failure(.requestTimedOut)
            }
        }

        return await service.handle(request: request)
    }
}
