import Foundation

/// XPC 只读辅助组件的安装状态。
public enum XPCInstallationState: String, Sendable, Codable, CaseIterable, Equatable {
    /// 未安装助手组件。
    case notInstalled
    /// 已安装但当前在系统设置或配置中被禁用。
    case installedDisabled
    /// 已安装且已启用，可响应最小白名单只读请求。
    case installedEnabled
    /// 已注册但等待用户在系统设置中批准（对应 SMAppService.requiresApproval 语义）。
    case requiresApproval
}

/// XPC 只读辅助访问权限状态。
public enum XPCPermissionState: String, Sendable, Codable, CaseIterable, Equatable {
    /// 尚未决定授权状态。
    case notDetermined
    /// 用户已明确授予只读辅助访问权限。
    case granted
    /// 用户已拒绝只读辅助访问权限。
    case denied
    /// 权限已被显式撤销，需经过用户重新确认方能恢复。
    case revoked
}

/// XPC 只读辅助入口的全局功能配置。
///
/// 默认情况下功能关闭（`isEnabled = false`）且安装状态为未安装（`.notInstalled`），
/// 确保在不启用特权助手时完全不影响主应用只读扫盘与本地过滤。
public struct XPCFeatureConfiguration: Sendable, Equatable, Codable {
    /// 是否开启 XPC 只读辅助入口（默认关闭）。
    public let isEnabled: Bool
    /// 当前助手安装状态（默认未安装）。
    public let installationState: XPCInstallationState
    /// 单次只读请求超时时间（秒）。
    public let requestTimeoutSeconds: TimeInterval
    /// 单次响应允许返回的最大条目数，防止超限响应。
    public let maxResponseCount: Int

    /// 默认关闭的安全出厂配置。
    public static let disabledDefault = XPCFeatureConfiguration(
        isEnabled: false,
        installationState: .notInstalled,
        requestTimeoutSeconds: 3.0,
        maxResponseCount: 256
    )

    /// 初始化 XPC 功能配置。
    /// - Parameters:
    ///   - isEnabled: 是否启用只读辅助入口，默认 `false`。
    ///   - installationState: 助手安装状态，默认 `.notInstalled`。
    ///   - requestTimeoutSeconds: 超时秒数，非正数将被钳位为 `0.1` 秒。
    ///   - maxResponseCount: 响应条目上限，小于 `1` 将被钳位为 `1`。
    public init(
        isEnabled: Bool = false,
        installationState: XPCInstallationState = .notInstalled,
        requestTimeoutSeconds: TimeInterval = 3.0,
        maxResponseCount: Int = 256
    ) {
        self.isEnabled = isEnabled
        self.installationState = installationState
        self.requestTimeoutSeconds = max(0.1, requestTimeoutSeconds)
        self.maxResponseCount = max(1, maxResponseCount)
    }
}

/// 最小有穷只读操作白名单枚举。
///
/// 严禁任何接受任意文件系统路径、Shell 命令、写入、修改、卸载或 root 删除的操作。
public enum ReadOnlyXPCOperation: String, Sendable, Codable, CaseIterable, Equatable {
    /// 查询助手只读状态与支持的操作清单。
    case queryHelperStatus = "query_helper_status"
    /// 列出本地 APFS 只读快照元信息摘要。
    case listLocalAPFSSnapshotNames = "list_local_apfs_snapshot_names"

    /// 严格解析白名单操作名，任何未知操作名均返回 `nil`。
    /// - Parameter rawOperation: 原始操作字符串。
    /// - Returns: 合法的白名单操作；不在白名单内则返回 `nil`。
    public static func parseWhitelisted(_ rawOperation: String) -> ReadOnlyXPCOperation? {
        let trimmed = rawOperation.trimmingCharacters(in: .whitespacesAndNewlines)
        return ReadOnlyXPCOperation(rawValue: trimmed)
    }
}

/// 客户端代码签名身份校验契约。
///
/// 用于客户端声明自身身份及服务端对等端进行签名白名单校验，
/// 显式拒绝空字符串、纯空白或占位符身份。
///
/// > Note: 本阶段仅作为注入替身携带的身份字段契约，**并非生产级 `SecCode` / `audit_token_t` 真实代码签名校验**；
/// > 真实双侧代码签名与权威系统授权验证留待真实签名环境验收阶段接入。
public struct XPCClientIdentity: Sendable, Equatable, Hashable, Codable {
    /// Apple 开发者 Team ID（例如 10 位字母数字标识）。
    public let teamID: String
    /// 客户端应用的 Bundle Identifier。
    public let bundleID: String
    /// 受信任的代码签名或 Designated Requirement 摘要（如 SHA-256 十六进制串）。
    public let designatedRequirementDigest: String

    /// 禁止作为合法身份使用的占位符集合（小写比对）。
    private static let disallowedPlaceholders: Set<String> = [
        "unknown",
        "placeholder",
        "todo",
        "tbd",
        "none",
        "null",
        "nil",
        "changeme",
        "test-placeholder",
        "com.example.placeholder",
        "0000000000"
    ]

    /// 初始化客户端签名身份。
    /// - Parameters:
    ///   - teamID: 开发者 Team ID。
    ///   - bundleID: 应用 Bundle ID。
    ///   - designatedRequirementDigest: 代码签名 Designated Requirement 摘要。
    public init(
        teamID: String,
        bundleID: String,
        designatedRequirementDigest: String
    ) {
        self.teamID = teamID
        self.bundleID = bundleID
        self.designatedRequirementDigest = designatedRequirementDigest
    }

    /// 校验客户端签名身份格式是否合法（拒绝空值、空白及占位符）。
    /// - Returns: 格式合法返回 `true`，否则返回 `false`。
    public func isValidFormat() -> Bool {
        let trimmedTeamID = teamID.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedBundleID = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedDigest = designatedRequirementDigest.trimmingCharacters(in: .whitespacesAndNewlines)

        let fields = [trimmedTeamID, trimmedBundleID, trimmedDigest]
        for field in fields {
            if field.isEmpty || Self.isDisallowedPlaceholder(field) {
                return false
            }
            if field.contains("/") || field.contains("\\") || field.rangeOfCharacter(from: .whitespacesAndNewlines) != nil {
                return false
            }
        }

        // Team ID 需为非空的字母数字组合，且 Bundle ID 至少包含分段点号且不以点号起止。
        let isTeamIDAlphanumeric = trimmedTeamID.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) }
        let hasValidBundleStructure = trimmedBundleID.contains(".")
            && !trimmedBundleID.hasPrefix(".")
            && !trimmedBundleID.hasSuffix(".")

        return isTeamIDAlphanumeric && hasValidBundleStructure && trimmedDigest.count >= 8
    }

    private static func isDisallowedPlaceholder(_ value: String) -> Bool {
        let lowercased = value.lowercased()
        if disallowedPlaceholders.contains(lowercased) {
            return true
        }
        return lowercased.contains("placeholder")
    }
}

/// 助手只读状态摘要。
public struct HelperStatusSummary: Sendable, Equatable, Codable {
    /// 当前助手安装状态。
    public let installationState: XPCInstallationState
    /// 助手语义化版本号。
    public let helperVersion: String
    /// 是否运行在严格只读模式（本阶段恒为 `true`）。
    public let isReadOnlyMode: Bool
    /// 服务端当前开放的有穷只读白名单操作集合。
    public let supportedOperations: [ReadOnlyXPCOperation]

    /// 初始化助手只读状态摘要。
    public init(
        installationState: XPCInstallationState,
        helperVersion: String,
        isReadOnlyMode: Bool = true,
        supportedOperations: [ReadOnlyXPCOperation] = ReadOnlyXPCOperation.allCases
    ) {
        self.installationState = installationState
        self.helperVersion = helperVersion
        self.isReadOnlyMode = isReadOnlyMode
        self.supportedOperations = supportedOperations
    }
}

/// 本地 APFS 只读快照元信息摘要（不含任何敏感文件系统路径）。
public struct LocalAPFSSnapshotSummary: Sendable, Equatable, Codable {
    /// 快照名称标识。
    public let snapshotName: String
    /// 所属卷名称。
    public let volumeName: String
    /// 快照创建时间。
    public let createdAt: Date
    /// 是否标记为可自动清理的本地快照。
    public let isPurgeable: Bool

    /// 初始化本地 APFS 快照摘要。
    public init(
        snapshotName: String,
        volumeName: String,
        createdAt: Date,
        isPurgeable: Bool
    ) {
        self.snapshotName = snapshotName
        self.volumeName = volumeName
        self.createdAt = createdAt
        self.isPurgeable = isPurgeable
    }
}

/// 客户端发起的结构化只读 XPC 请求。
///
/// 仅包含有穷白名单操作枚举、客户端签名身份与请求元数据，不携带任何路径或命令参数。
public struct ReadOnlyXPCRequest: Sendable, Equatable, Codable {
    /// 白名单只读操作。
    public let operation: ReadOnlyXPCOperation
    /// 客户端签名身份。
    public let clientIdentity: XPCClientIdentity
    /// 请求唯一标识。
    public let requestID: UUID
    /// 请求发起时间戳。
    public let requestedAt: Date

    /// 初始化只读 XPC 请求。
    public init(
        operation: ReadOnlyXPCOperation,
        clientIdentity: XPCClientIdentity,
        requestID: UUID = UUID(),
        requestedAt: Date = Date()
    ) {
        self.operation = operation
        self.clientIdentity = clientIdentity
        self.requestID = requestID
        self.requestedAt = requestedAt
    }
}

/// 服务端接收的原始 XPC 调用载荷（用于校验未知操作字符串与未知客户端身份）。
public struct RawXPCInvocation: Sendable, Equatable {
    /// 原始操作名称字符串，服务端必须通过白名单严格校验。
    public let rawOperationName: String
    /// 客户端签名身份。
    public let clientIdentity: XPCClientIdentity
    /// 请求唯一标识。
    public let requestID: UUID
    /// 请求发起时间戳。
    public let requestedAt: Date

    /// 初始化原始 XPC 调用载荷。
    public init(
        rawOperationName: String,
        clientIdentity: XPCClientIdentity,
        requestID: UUID = UUID(),
        requestedAt: Date = Date()
    ) {
        self.rawOperationName = rawOperationName
        self.clientIdentity = clientIdentity
        self.requestID = requestID
        self.requestedAt = requestedAt
    }

    /// 从强类型请求构造原始调用载荷。
    public init(request: ReadOnlyXPCRequest) {
        self.rawOperationName = request.operation.rawValue
        self.clientIdentity = request.clientIdentity
        self.requestID = request.requestID
        self.requestedAt = request.requestedAt
    }
}

/// 最小只读 XPC 响应载体。
public enum ReadOnlyXPCResponse: Sendable, Equatable, Codable {
    /// 助手只读状态摘要响应。
    case helperStatus(HelperStatusSummary)
    /// 本地 APFS 快照元信息摘要列表响应。
    case localAPFSSnapshots([LocalAPFSSnapshotSummary])

    /// 校验响应条目数是否超出安全上限。
    /// - Parameter maxCount: 允许的最大条目数。
    /// - Returns: 未超限返回自身；超限返回 `.responseLimitExceeded`。
    public func validated(maxCount: Int) -> Result<ReadOnlyXPCResponse, ReadOnlyXPCError> {
        let safeLimit = max(1, maxCount)
        switch self {
        case .helperStatus(let summary):
            guard summary.supportedOperations.count <= safeLimit else {
                return .failure(.responseLimitExceeded)
            }
            return .success(self)
        case .localAPFSSnapshots(let snapshots):
            guard snapshots.count <= safeLimit else {
                return .failure(.responseLimitExceeded)
            }
            return .success(self)
        }
    }
}
