/// 文件或目录的访问权限状态。
public enum PermissionState: String, Sendable, Hashable, Codable, CaseIterable {
    /// 可正常访问
    case accessible
    /// 权限被拒绝（`EACCES` / `EPERM`）
    case denied
    /// 受 macOS 系统完整性保护（SIP）限制
    case sipProtected
    /// 需要“完全磁盘访问权限”（Full Disk Access）
    case fullDiskAccessRequired
    /// 所属卷不可用或已卸载
    case volumeUnavailable
    /// 未知权限状态
    case unknown
}

/// macOS 完全磁盘访问权限（Full Disk Access）探测状态。
public enum FullDiskAccessStatus: String, Sendable, Hashable, Codable, CaseIterable {
    /// 已授予完全磁盘访问权限
    case granted
    /// 未授予或被拒绝
    case denied
    /// 尚未确定
    case notDetermined
}
