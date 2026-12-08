import Foundation
import SpaceGuardCore

/// 一次扫描的记录状态；完成状态不再接收文件节点。
public enum ScanStatus: String, Sendable, Hashable {
    case running
    case completed
    case cancelled
    case failed
}

/// 扫描范围、起止时间及权限缺口的持久化记录。
public struct Scan: Sendable, Hashable {
    public let id: Int64
    public let rootPath: String
    public let volumeUUID: UUID?
    public let startedAt: Date
    public let finishedAt: Date?
    public let inaccessibleCount: Int64
    public let status: ScanStatus
}

/// 扫描器提供的文件事实。路径只是本次观测位置，同一硬链接身份可有多个路径。
public struct FileNode: Sendable, Hashable {
    /// 已写入同一扫描的父节点行号；根节点或外部父级使用 nil。
    public let parentID: Int64?
    public let name: String
    public let path: String
    public let identity: FileIdentity
    public let fileType: FileEntryType
    public let size: SizeMetrics
    public let timestamps: TimestampSet
    public let lastSeenAt: Date
    public let flags: UInt64
    public let permissionState: PermissionState

    public init(
        parentID: Int64? = nil,
        name: String,
        path: String,
        identity: FileIdentity,
        fileType: FileEntryType,
        size: SizeMetrics,
        timestamps: TimestampSet,
        lastSeenAt: Date,
        flags: UInt64 = 0,
        permissionState: PermissionState = .unknown
    ) {
        self.parentID = parentID
        self.name = name
        self.path = path
        self.identity = identity
        self.fileType = fileType
        self.size = size
        self.timestamps = timestamps
        self.lastSeenAt = lastSeenAt
        self.flags = flags
        self.permissionState = permissionState
    }
}

/// SQLite 全局行号及所属扫描，和文件系统自身的 UInt64 身份严格区分。
public struct IndexedFileNode: Sendable, Hashable {
    public let id: Int64
    public let scanID: Int64
    public let node: FileNode
}

/// 指定目录身份与捕获时刻对应的聚合事实，不推测实际可释放空间。
public struct DirectorySnapshot: Sendable, Hashable {
    public let identity: FileIdentity
    public let path: String
    public let capturedAt: Date
    public let allocatedBytes: Int64
    public let fileCount: Int64

    public init(identity: FileIdentity, path: String, capturedAt: Date, allocatedBytes: Int64, fileCount: Int64) {
        self.identity = identity
        self.path = path
        self.capturedAt = capturedAt
        self.allocatedBytes = allocatedBytes
        self.fileCount = fileCount
    }
}
