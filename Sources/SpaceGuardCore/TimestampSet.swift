import Foundation

/// 四时间维度模型（创建时间、修改时间、访问时间、首次观测时间严格分离，严禁混用）。
public struct TimestampSet: Sendable, Hashable, Codable {
    /// 文件创建时间（`birthtime`，部分文件系统可能缺失）
    public let createdAt: Date?

    /// 内容最后修改时间（`mtime`）
    public let modifiedAt: Date?

    /// 最后访问时间（`atime`，可能受挂载选项或索引影响）
    public let accessedAt: Date?

    /// SpaceGuard 首次扫描/观测到该条目的时间
    public let firstSeenAt: Date

    /// 创建四时间维度集合。
    /// - Parameters:
    ///   - createdAt: 文件创建时间。
    ///   - modifiedAt: 内容最后修改时间。
    ///   - accessedAt: 最后访问时间。
    ///   - firstSeenAt: 首次观测时间。
    public init(
        createdAt: Date? = nil,
        modifiedAt: Date? = nil,
        accessedAt: Date? = nil,
        firstSeenAt: Date
    ) {
        self.createdAt = createdAt
        self.modifiedAt = modifiedAt
        self.accessedAt = accessedAt
        self.firstSeenAt = firstSeenAt
    }
}
