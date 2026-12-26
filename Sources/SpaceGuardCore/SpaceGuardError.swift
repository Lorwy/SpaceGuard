import Foundation

/// SpaceGuard 统一结构化错误域（所有系统调用、权限与安全拦截错误均须转化为本枚举）。
public enum SpaceGuardError: Error, Sendable, Hashable, LocalizedError {
    /// 路径命中硬编码 Denylist 保护规则
    case denylistBlocked(path: String, matchedRule: String)
    /// 清理前 `lstat` TOCTOU 复核发现目标状态发生变更
    case toctouMismatch(path: String, reason: String)
    /// 系统权限拒绝
    case permissionDenied(path: String, errnoCode: Int32)
    /// 底层系统调用失败
    case systemCallFailed(operation: String, path: String, errnoCode: Int32)
    /// 非法或畸形路径
    case invalidPath(path: String, reason: String)
    /// 任务被取消
    case cancelled

    /// 面向日志与诊断的可读错误描述。
    public var errorDescription: String? {
        switch self {
        case let .denylistBlocked(path, matchedRule):
            return "Path '\(path)' is blocked by hardcoded denylist rule '\(matchedRule)'."
        case let .toctouMismatch(path, reason):
            return "TOCTOU verification failed for '\(path)': \(reason)."
        case let .permissionDenied(path, errnoCode):
            return "Permission denied for '\(path)' (errno=\(errnoCode))."
        case let .systemCallFailed(operation, path, errnoCode):
            return "System call '\(operation)' failed for '\(path)' (errno=\(errnoCode))."
        case let .invalidPath(path, reason):
            return "Invalid path '\(path)': \(reason)."
        case .cancelled:
            return "Operation was cancelled."
        }
    }
}
