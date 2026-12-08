import Foundation
import SpaceGuardCore
import SpaceGuardScanner
import SpaceGuardStorage

/// 空间地图只读目录树节点模型（承载扫描事实、四口径大小与四时间维度，严禁混用）。
public struct RadarTreeNode: Sendable, Identifiable, Hashable {
    /// 节点唯一标识
    public let id: String

    /// 文件系统底层对象唯一标识（`volumeID` + `fileID`）
    public let identity: FileIdentity

    /// 节点显示名称
    public let name: String

    /// 观测路径
    public let path: String

    /// 条目类型（普通文件 / 目录 / 符号链接等）
    public let entryType: FileEntryType

    /// 四口径空间占用度量（逻辑大小 / 物理占用 / 保守可回收估算）
    public let size: SizeMetrics

    /// 四时间维度（`createdAt` / `modifiedAt` / `accessedAt` / `firstSeenAt` 严格分离）
    public let timestamps: TimestampSet

    /// 访问权限状态
    public let permissionState: PermissionState

    /// 云占位状态
    public let datalessState: DatalessState

    /// APFS Clone / 共享块探测状态
    public let cloneStatus: CloneShareStatus

    /// 路径解析与真实文件 URL 是否已在安全边界内确认
    public let isResolvedFileURLConfirmed: Bool

    /// 子节点列表（仅目录非空）
    public let children: [RadarTreeNode]

    /// 是否为目录节点
    public var isDirectory: Bool {
        entryType == .directory
    }

    /// 创建空间地图只读树节点。
    /// - Parameters:
    ///   - id: 节点唯一标识，默认由卷号、节点号与路径组合生成。
    ///   - identity: 文件系统底层身份。
    ///   - name: 节点名称。
    ///   - path: 观测路径。
    ///   - entryType: 文件条目类型。
    ///   - size: 四口径空间占用度量。
    ///   - timestamps: 四时间维度集合。
    ///   - permissionState: 权限状态。
    ///   - datalessState: 云占位状态。
    ///   - cloneStatus: APFS Clone 共享块状态。
    ///   - isResolvedFileURLConfirmed: 是否已确认本地路径解析。
    ///   - children: 子节点数组。
    public init(
        id: String? = nil,
        identity: FileIdentity,
        name: String,
        path: String,
        entryType: FileEntryType,
        size: SizeMetrics,
        timestamps: TimestampSet,
        permissionState: PermissionState,
        datalessState: DatalessState,
        cloneStatus: CloneShareStatus,
        isResolvedFileURLConfirmed: Bool,
        children: [RadarTreeNode] = []
    ) {
        self.id = id ?? "\(identity.volumeID):\(identity.fileID):\(path)"
        self.identity = identity
        self.name = name
        self.path = path
        self.entryType = entryType
        self.size = size
        self.timestamps = timestamps
        self.permissionState = permissionState
        self.datalessState = datalessState
        self.cloneStatus = cloneStatus
        self.isResolvedFileURLConfirmed = isResolvedFileURLConfirmed
        self.children = children
    }

    /// 基于 `#3` 扫盘单条记录构建只读树节点。
    /// - Parameters:
    ///   - scannedEntry: 扫描器产出的条目事实。
    ///   - isResolvedFileURLConfirmed: 是否已确认本地文件 URL 解析安全。
    ///   - children: 子节点列表。
    public init(
        scannedEntry: ScannedEntry,
        isResolvedFileURLConfirmed: Bool,
        children: [RadarTreeNode] = []
    ) {
        let node = scannedEntry.node
        self.init(
            identity: node.identity,
            name: node.name,
            path: node.path,
            entryType: node.fileType,
            size: node.size,
            timestamps: node.timestamps,
            permissionState: node.permissionState,
            datalessState: scannedEntry.datalessState,
            cloneStatus: scannedEntry.cloneStatus,
            isResolvedFileURLConfirmed: isResolvedFileURLConfirmed,
            children: children
        )
    }

    /// 在当前子树中按 `id` 深度优先查找目标节点。
    /// - Parameter targetID: 目标节点标识。
    /// - Returns: 匹配到的只读树节点，未找到返回 `nil`。
    public func findNode(id targetID: String) -> RadarTreeNode? {
        if id == targetID {
            return self
        }
        for child in children {
            if let matched = child.findNode(id: targetID) {
                return matched
            }
        }
        return nil
    }

    /// 查找从当前根节点到目标节点 `targetID` 的面包屑路径序列。
    /// - Parameter targetID: 目标节点标识。
    /// - Returns: 包含根与目标节点的路径数组；未找到时返回 `nil`。
    public func breadcrumbPath(to targetID: String) -> [RadarTreeNode]? {
        if id == targetID {
            return [self]
        }
        for child in children {
            if let subPath = child.breadcrumbPath(to: targetID) {
                return [self] + subPath
            }
        }
        return nil
    }
}

/// 空间地图展示格式化工具（严格区分双口径大小与四时间维度，缺失时间统一显示 `—`）。
public enum RadarFormatting {
    /// 缺失值占位符
    public static let missingPlaceholder = "—"

    /// 格式化字节数为人类可读文本（遵循十进制文件大小风格）。
    /// - Parameter bytes: 字节数。
    /// - Returns: 格式化后的字符串（例如 `128 MB`）。
    public static func formatBytes(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useBytes, .useKB, .useMB, .useGB, .useTB]
        formatter.countStyle = .file
        formatter.includesUnit = true
        formatter.isAdaptive = true
        return formatter.string(fromByteCount: max(0, bytes))
    }

    /// 格式化可选时间戳；缺失时严格返回 `—`，绝不用其他时间字段替代。
    /// - Parameter date: 可选时间值。
    /// - Returns: 确定性本地化时间文本或 `—`。
    public static func formatTimestamp(_ date: Date?) -> String {
        guard let date else {
            return missingPlaceholder
        }
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.formatOptions = [.withFullDate, .withTime, .withDashSeparatorInDate, .withColonSeparatorInTime]
        return formatter.string(from: date)
    }

    /// 生成四时间明细行（严格分离创建、修改、访问与首见时间）。
    /// - Parameter timestamps: 节点四时间集合。
    /// - Returns: 带中文标签的四行时间展示数组。
    public static func fourTimestampRows(for timestamps: TimestampSet) -> [(label: String, value: String)] {
        [
            ("创建时间", formatTimestamp(timestamps.createdAt)),
            ("修改时间", formatTimestamp(timestamps.modifiedAt)),
            ("访问时间", formatTimestamp(timestamps.accessedAt)),
            ("首见时间", formatTimestamp(timestamps.firstSeenAt))
        ]
    }

    /// 生成双口径及可回收估算明细行。
    /// - Parameter size: 四口径空间占用度量。
    /// - Returns: 带中文标签的大小展示数组。
    public static func sizeSummaryRows(for size: SizeMetrics) -> [(label: String, value: String)] {
        let reclaimableText: String
        if let estimated = size.estimatedReclaimableBytes {
            reclaimableText = formatBytes(estimated)
        } else {
            reclaimableText = "未知（含共享块 / 硬链接或云占位）"
        }
        return [
            ("物理占用 (allocated)", formatBytes(size.allocatedBytes)),
            ("逻辑大小 (logical)", formatBytes(size.logicalBytes)),
            ("保守可估算释放", reclaimableText)
        ]
    }

    /// 权限状态的中文可读描述。
    public static func permissionDescription(_ state: PermissionState) -> String {
        switch state {
        case .accessible:
            return "已确认可访问"
        case .denied:
            return "权限被拒绝 (EACCES/EPERM)"
        case .sipProtected:
            return "受 SIP 系统完整性保护"
        case .fullDiskAccessRequired:
            return "需要完全磁盘访问权限 (FDA)"
        case .volumeUnavailable:
            return "所属卷不可用或已卸载"
        case .unknown:
            return "权限状态未知"
        }
    }

    /// 云占位状态的中文可读描述。
    public static func datalessDescription(_ state: DatalessState) -> String {
        switch state {
        case .local:
            return "已本地驻留"
        case .dataless:
            return "云占位文件 (SF_DATALESS，未下载)"
        case .unknown:
            return "云占位状态未知"
        }
    }

    /// APFS Clone 共享状态的中文可读描述。
    public static func cloneStatusDescription(_ status: CloneShareStatus) -> String {
        switch status {
        case .exclusive:
            return "独占物理块"
        case .sharedClone:
            return "可能存在 APFS Clone 共享块"
        case .unknown:
            return "共享块状态未知（保守估算）"
        }
    }
}
