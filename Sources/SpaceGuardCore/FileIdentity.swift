/// 文件系统底层对象唯一标识（跨重命名与硬链接去重的主身份，路径仅作为当前观测位置）。
public struct FileIdentity: Sendable, Hashable, Codable {
    /// 所属卷设备号（对应 `stat.st_dev`）
    public let volumeID: UInt64

    /// 卷内文件节点号（对应 `stat.st_ino`）
    public let fileID: UInt64

    /// 创建文件身份标识。
    /// - Parameters:
    ///   - volumeID: 所属卷设备号。
    ///   - fileID: 卷内文件节点号。
    public init(volumeID: UInt64, fileID: UInt64) {
        self.volumeID = volumeID
        self.fileID = fileID
    }
}

/// 文件系统条目类型枚举（用于扫描记录与 TOCTOU 复核比对）。
public enum FileEntryType: String, Sendable, Hashable, Codable, CaseIterable {
    /// 普通文件
    case regularFile
    /// 目录
    case directory
    /// 符号链接
    case symbolicLink
    /// 命名管道（FIFO）
    case fifo
    /// 套接字（Socket）
    case socket
    /// 块设备
    case blockDevice
    /// 字符设备
    case characterDevice
    /// 未知类型
    case unknown
}
