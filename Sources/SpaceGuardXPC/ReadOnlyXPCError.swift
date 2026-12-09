import Foundation

/// XPC 只读辅助入口的结构化错误域。
///
/// 所有错误均映射为固定本地中文文案，绝不透传底层系统错误详情或敏感路径。
public enum ReadOnlyXPCError: Error, Sendable, Equatable {
    /// 全局功能开关处于默认关闭状态。
    case featureDisabled
    /// 助手组件尚未安装。
    case helperNotInstalled
    /// 助手组件尚未在系统设置中获得批准。
    case helperRequiresApproval
    /// 助手组件已在系统中被停用。
    case helperDisabledInSystem
    /// 尚未授予只读辅助访问权限。
    case permissionNotDetermined
    /// 只读辅助访问权限已被拒绝。
    case permissionDenied
    /// 只读辅助访问权限已被显式撤销。
    case permissionRevoked
    /// 客户端签名身份格式无效或包含占位符。
    case invalidClientIdentity
    /// 客户端签名身份未在服务端受信任白名单内。
    case untrustedClientIdentity
    /// 请求的操作不在最小只读白名单内。
    case operationNotPermitted
    /// 响应条目数超出安全上限。
    case responseLimitExceeded
    /// 请求在规定时间内超时。
    case requestTimedOut
    /// 传输通道不可用或通信失败。
    case transportUnavailable

    /// 面向调用方的固定本地化中文错误文案（不透传任何底层细节）。
    public var localizedMessage: String {
        switch self {
        case .featureDisabled:
            return "只读辅助入口当前处于默认关闭状态。"
        case .helperNotInstalled:
            return "只读辅助组件尚未安装。"
        case .helperRequiresApproval:
            return "只读辅助组件尚未在系统设置中获得批准。"
        case .helperDisabledInSystem:
            return "只读辅助组件已在系统中被停用。"
        case .permissionNotDetermined:
            return "尚未授予只读辅助访问权限。"
        case .permissionDenied:
            return "只读辅助访问权限已被拒绝。"
        case .permissionRevoked:
            return "只读辅助访问权限已被撤销，需要重新授权后方可使用。"
        case .invalidClientIdentity:
            return "客户端签名身份无效或包含非法占位符。"
        case .untrustedClientIdentity:
            return "客户端签名身份未通过服务端白名单校验。"
        case .operationNotPermitted:
            return "请求的操作不在最小只读白名单内，已被拒绝。"
        case .responseLimitExceeded:
            return "只读辅助响应数据超出安全上限，已被拦截。"
        case .requestTimedOut:
            return "只读辅助请求超时，已自动降级。"
        case .transportUnavailable:
            return "只读辅助通信通道不可用，已安全降级。"
        }
    }
}
