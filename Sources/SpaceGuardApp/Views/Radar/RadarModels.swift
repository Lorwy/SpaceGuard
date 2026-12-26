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

    /// 四口径空间占用度量（目录节点的 `allocatedBytes` 采用 `(volumeID, fileID)` 硬链接去重口径）
    public let size: SizeMetrics

    /// 未去重的原始路径物理块之和（仅目录节点在存在聚合时记录，与 `size.allocatedBytes` 去重口径严格区分）
    public let rawPathAllocatedBytes: Int64?

    /// 四时间维度（`createdAt` / `modifiedAt` / `accessedAt` / `firstSeenAt` 严格分离）
    public let timestamps: TimestampSet

    /// 仅由正式选定目录扫描提供的本轮观察值；不来自历史首见或占位回退。
    let observedInCurrentScanAt: Date?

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
    public init(
        id: String? = nil,
        identity: FileIdentity,
        name: String,
        path: String,
        entryType: FileEntryType,
        size: SizeMetrics,
        rawPathAllocatedBytes: Int64? = nil,
        timestamps: TimestampSet,
        permissionState: PermissionState,
        datalessState: DatalessState,
        cloneStatus: CloneShareStatus,
        isResolvedFileURLConfirmed: Bool,
        children: [RadarTreeNode] = []
    ) {
        self.init(
            id: id, identity: identity, name: name, path: path, entryType: entryType, size: size,
            rawPathAllocatedBytes: rawPathAllocatedBytes, timestamps: timestamps, permissionState: permissionState,
            datalessState: datalessState, cloneStatus: cloneStatus,
            isResolvedFileURLConfirmed: isResolvedFileURLConfirmed, children: children, observedInCurrentScanAt: nil
        )
    }

    private init(
        id: String? = nil,
        identity: FileIdentity,
        name: String,
        path: String,
        entryType: FileEntryType,
        size: SizeMetrics,
        rawPathAllocatedBytes: Int64?,
        timestamps: TimestampSet,
        permissionState: PermissionState,
        datalessState: DatalessState,
        cloneStatus: CloneShareStatus,
        isResolvedFileURLConfirmed: Bool,
        children: [RadarTreeNode],
        observedInCurrentScanAt: Date?
    ) {
        self.id = id ?? "\(identity.volumeID):\(identity.fileID):\(path)"
        self.identity = identity
        self.name = name
        self.path = path
        self.entryType = entryType
        self.size = size
        self.rawPathAllocatedBytes = rawPathAllocatedBytes
        self.timestamps = timestamps
        self.observedInCurrentScanAt = observedInCurrentScanAt
        self.permissionState = permissionState
        self.datalessState = datalessState
        self.cloneStatus = cloneStatus
        self.isResolvedFileURLConfirmed = isResolvedFileURLConfirmed
        self.children = children
    }

    /// 基于 `#3` 扫盘单条记录构建只读树节点。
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

    /// 从 `#3` 完整 `ScanResult` 的扁平条目列表组装整棵层级目录树。
    ///
    /// 按父路径关系重建目录层级，自底向上沿用 `#3` 的 `(volumeID, fileID)` 硬链接去重口径
    /// 聚合目录物理占用（`allocatedBytes`），同时在 `rawPathAllocatedBytes` 中独立保留原始路径物理块之和，
    /// 并保守保留未知可回收估算、权限状态与云占位状态。
    /// - Parameter scanResult: `#3` 扫盘输出报告。
    /// - Returns: 组装完成的空间地图根节点；若扫描无任何条目则返回 `nil`。
    public static func buildTree(from scanResult: ScanResult) -> RadarTreeNode? {
        buildTree(from: scanResult, observation: nil)
    }

    static func buildSelectedDirectoryTree(from scanResult: ScanResult) -> RadarTreeNode? {
        buildTree(from: scanResult, observation: ObservationContext(scanResult))
    }

    private static func buildTree(from scanResult: ScanResult, observation: ObservationContext?) -> RadarTreeNode? {
        guard !scanResult.entries.isEmpty else {
            return nil
        }

        let normalizedRoot = normalizePath(scanResult.rootPath)
        var entriesByPath: [String: ScannedEntry] = [:]
        var childrenByParent: [String: [String]] = [:]

        for entry in scanResult.entries {
            let entryPath = normalizePath(entry.node.path)
            if entriesByPath[entryPath] == nil {
                entriesByPath[entryPath] = entry
                if entryPath != normalizedRoot {
                    let parentPath = normalizePath((entryPath as NSString).deletingLastPathComponent)
                    childrenByParent[parentPath, default: []].append(entryPath)
                }
            }
        }

        return buildSubtree(
            at: normalizedRoot,
            entriesByPath: entriesByPath,
            childrenByParent: childrenByParent,
            fallbackDate: scanResult.startedAt, observation: observation
        ).node
    }

    private struct ObservationContext {
        let volumeID: UInt64
        let startedAt: Date
        let finishedAt: Date

        init?(_ result: ScanResult) {
            guard result.status == .completed, result.scanID == nil,
                  let volumeID = result.rootVolumeID, volumeID != 0,
                  result.startedAt.timeIntervalSince1970.isFinite,
                  result.finishedAt.timeIntervalSince1970.isFinite, result.startedAt <= result.finishedAt else { return nil }
            self.volumeID = volumeID
            startedAt = result.startedAt
            finishedAt = result.finishedAt
        }

        func observedAt(for entry: ScannedEntry) -> Date? {
            let node = entry.node
            let date = node.lastSeenAt
            guard node.permissionState == .accessible, entry.datalessState == .local,
                  node.identity.volumeID == volumeID, node.identity.fileID != 0,
                  date.timeIntervalSince1970.isFinite, date >= startedAt, date <= finishedAt else { return nil }
            return date
        }
    }

    private struct SubtreeBuildOutput {
        let node: RadarTreeNode
        let uniqueFileBytesByIdentity: [FileIdentity: Int64]
        let unidentifiedRegularAllocatedBytes: Int64
        let accessibleRegularLogicalBytes: Int64
        let rawPathAllocatedBytes: Int64
    }

    private static func buildSubtree(
        at path: String,
        entriesByPath: [String: ScannedEntry],
        childrenByParent: [String: [String]],
        fallbackDate: Date,
        observation: ObservationContext?
    ) -> SubtreeBuildOutput {
        let childPaths = childrenByParent[path] ?? []
        let childOutputs = childPaths.map {
            buildSubtree(
                at: $0, entriesByPath: entriesByPath, childrenByParent: childrenByParent,
                fallbackDate: fallbackDate, observation: observation
            )
        }

        var mergedUniqueFiles: [FileIdentity: Int64] = [:]
        var unidentifiedRegularAllocatedSum: Int64 = 0
        var accessibleRegularLogicalSum: Int64 = 0
        var rawAllocatedSum: Int64 = 0
        for childOutput in childOutputs {
            rawAllocatedSum += childOutput.rawPathAllocatedBytes
            unidentifiedRegularAllocatedSum += childOutput.unidentifiedRegularAllocatedBytes
            accessibleRegularLogicalSum += childOutput.accessibleRegularLogicalBytes
            for (identity, bytes) in childOutput.uniqueFileBytesByIdentity {
                if mergedUniqueFiles[identity] == nil {
                    mergedUniqueFiles[identity] = bytes
                }
            }
        }

        let sortedChildren = childOutputs.map(\.node).sorted { lhs, rhs in
            if lhs.size.allocatedBytes != rhs.size.allocatedBytes {
                return lhs.size.allocatedBytes > rhs.size.allocatedBytes
            }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }

        guard let entry = entriesByPath[path] else {
            let deduplicatedBytes = mergedUniqueFiles.values.reduce(0, +) + unidentifiedRegularAllocatedSum
            let aggregated = aggregateDirectorySize(
                ownSize: .zero,
                logicalBytes: accessibleRegularLogicalSum,
                deduplicatedAllocatedBytes: deduplicatedBytes,
                children: sortedChildren
            )
            let displayName = (path as NSString).lastPathComponent.isEmpty ? path : (path as NSString).lastPathComponent
            let node = RadarTreeNode(
                identity: FileIdentity(volumeID: 0, fileID: 0),
                name: displayName,
                path: path,
                entryType: .directory,
                size: aggregated,
                rawPathAllocatedBytes: rawAllocatedSum,
                timestamps: TimestampSet(firstSeenAt: fallbackDate),
                permissionState: .accessible,
                datalessState: .local,
                cloneStatus: .unknown,
                isResolvedFileURLConfirmed: false,
                children: sortedChildren
            )
            return SubtreeBuildOutput(
                node: node,
                uniqueFileBytesByIdentity: mergedUniqueFiles,
                unidentifiedRegularAllocatedBytes: unidentifiedRegularAllocatedSum,
                accessibleRegularLogicalBytes: accessibleRegularLogicalSum,
                rawPathAllocatedBytes: rawAllocatedSum
            )
        }

        let node = entry.node
        let resolvedSize: SizeMetrics
        let nodeRawAllocated: Int64?

        if node.fileType == .directory {
            // 与 #3 ScannerActor 严格对齐：目录自身块不计入去重统计，仅汇总子树内可访问普通文件
            let ownAllocated = max(0, node.size.allocatedBytes)
            let deduplicatedBytes = mergedUniqueFiles.values.reduce(0, +) + unidentifiedRegularAllocatedSum
            let totalRaw = ownAllocated + rawAllocatedSum
            resolvedSize = aggregateDirectorySize(
                ownSize: node.size,
                logicalBytes: accessibleRegularLogicalSum,
                deduplicatedAllocatedBytes: deduplicatedBytes,
                children: sortedChildren
            )
            nodeRawAllocated = totalRaw
            rawAllocatedSum = totalRaw
        } else {
            let ownAllocated = max(0, node.size.allocatedBytes)
            let ownLogical = max(0, node.size.logicalBytes)
            resolvedSize = node.size
            nodeRawAllocated = nil
            rawAllocatedSum = ownAllocated
            if node.permissionState == .accessible && node.fileType == .regularFile {
                accessibleRegularLogicalSum = ownLogical
                if node.identity.volumeID != 0 || node.identity.fileID != 0 {
                    mergedUniqueFiles[node.identity] = ownAllocated
                } else {
                    unidentifiedRegularAllocatedSum = ownAllocated
                }
            }
        }

        let isConfirmedFile = node.fileType == .regularFile
            && node.permissionState == .accessible
            && entry.datalessState == .local
            && path.hasPrefix("/")

        let builtNode = RadarTreeNode(
            identity: node.identity,
            name: node.name.isEmpty ? (path as NSString).lastPathComponent : node.name,
            path: path,
            entryType: node.fileType,
            size: resolvedSize,
            rawPathAllocatedBytes: nodeRawAllocated,
            timestamps: node.timestamps,
            permissionState: node.permissionState,
            datalessState: entry.datalessState,
            cloneStatus: entry.cloneStatus,
            isResolvedFileURLConfirmed: isConfirmedFile,
            children: sortedChildren,
            observedInCurrentScanAt: observation?.observedAt(for: entry)
        )

        return SubtreeBuildOutput(
            node: builtNode,
            uniqueFileBytesByIdentity: mergedUniqueFiles,
            unidentifiedRegularAllocatedBytes: unidentifiedRegularAllocatedSum,
            accessibleRegularLogicalBytes: accessibleRegularLogicalSum,
            rawPathAllocatedBytes: rawAllocatedSum
        )
    }

    private static func aggregateDirectorySize(
        ownSize: SizeMetrics,
        logicalBytes: Int64,
        deduplicatedAllocatedBytes: Int64,
        children: [RadarTreeNode]
    ) -> SizeMetrics {
        var reclaimableSum: Int64? = ownSize.estimatedReclaimableBytes

        for child in children {
            if let current = reclaimableSum, let childReclaimable = child.size.estimatedReclaimableBytes {
                reclaimableSum = current + childReclaimable
            } else {
                reclaimableSum = nil
            }
        }

        return SizeMetrics(
            logicalBytes: logicalBytes,
            allocatedBytes: deduplicatedAllocatedBytes,
            estimatedReclaimableBytes: reclaimableSum,
            actualFreedBytes: ownSize.actualFreedBytes
        )
    }

    private static func normalizePath(_ path: String) -> String {
        guard path.count > 1, path.hasSuffix("/") else {
            return path
        }
        return String(path.dropLast())
    }

    /// 在当前子树中按 `id` 深度优先查找目标节点。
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

/// `#3` 扫盘覆盖范围摘要，用于在空间地图顶部诚实呈现覆盖完整性与缺口。
public struct RadarScanCoverageSummary: Sendable, Hashable {
    public let rootPath: String
    public let status: ScanStatus
    public let coverageScope: ScanCoverageScope
    public let coverageReasons: Set<ScanCoverageIncompleteReason>
    public let inaccessibleCount: Int64
    public let datalessSkippedCount: Int64
    public let volumeBoundaryCount: Int64
    public let symlinkSkippedCount: Int64
    public let deduplicatedAllocatedBytes: Int64
    public let totalLogicalBytes: Int64

    public init(scanResult: ScanResult) {
        self.rootPath = scanResult.rootPath
        self.status = scanResult.status
        self.coverageScope = scanResult.coverageScope
        self.coverageReasons = scanResult.coverageReasons
        self.inaccessibleCount = scanResult.inaccessibleCount
        self.datalessSkippedCount = scanResult.datalessSkippedCount
        self.volumeBoundaryCount = scanResult.volumeBoundaryCount
        self.symlinkSkippedCount = scanResult.symlinkSkippedCount
        self.deduplicatedAllocatedBytes = scanResult.deduplicatedAllocatedBytes
        self.totalLogicalBytes = scanResult.totalLogicalBytes
    }

    /// 是否完整覆盖（无取消、无深度截断、无权限或云占位缺口）。
    public var isComplete: Bool {
        status == .completed && coverageScope.isComplete && coverageReasons.isEmpty
    }

    /// 正式局部地图只展示已观察占用，不将存在缺口的结果解释为目录总量。
    func selectedDirectoryBanner(isEnglish: Bool) -> String {
        let bytes = RadarFormatting.formatBytes(deduplicatedAllocatedBytes)
        if isComplete {
            return isEnglish ? "Selected directory scanned · \(bytes) deduplicated allocated"
                : "所选目录扫描完成 · 去重物理占用 \(bytes)"
        }
        let observed = isEnglish ? "Observed allocated: \(bytes); not the directory total."
            : "已观察去重物理占用 \(bytes)，不是目录总量。"
        var limits: [String] = []
        if inaccessibleCount > 0 {
            limits.append(isEnglish ? "\(inaccessibleCount) unreadable or unprocessed" : "\(inaccessibleCount) 项不可访问或未处理")
        }
        if coverageReasons.contains(.depthTruncated) {
            limits.append(isEnglish ? "depth limit" : "达到目录深度限制")
        }
        if datalessSkippedCount > 0 || coverageReasons.contains(.hasDatalessUnknown) {
            limits.append(isEnglish ? "cloud placeholders excluded or unknown" : "跳过或无法确认云占位项")
        }
        if volumeBoundaryCount > 0 {
            limits.append(isEnglish ? "volume boundaries not crossed" : "未跨越挂载边界")
        }
        return limits.isEmpty ? observed : observed + " " + limits.joined(separator: " · ")
    }

    /// 生成中英文覆盖状态提示文案。
    public func bannerText(isEnglish: Bool) -> String {
        if isComplete {
            return isEnglish
                ? "Complete read-only scan: \(rootPath) (\(RadarFormatting.formatBytes(deduplicatedAllocatedBytes)) allocated)"
                : "完整只读扫描：\(rootPath)（去重物理占用 \(RadarFormatting.formatBytes(deduplicatedAllocatedBytes))）"
        }

        var gaps: [String] = []
        if inaccessibleCount > 0 {
            gaps.append(isEnglish ? "inaccessible: \(inaccessibleCount)" : "无权限缺口 \(inaccessibleCount) 项")
        }
        if datalessSkippedCount > 0 {
            gaps.append(isEnglish ? "dataless skipped: \(datalessSkippedCount)" : "跳过云占位目录 \(datalessSkippedCount) 项")
        }
        if volumeBoundaryCount > 0 {
            gaps.append(isEnglish ? "volume boundaries: \(volumeBoundaryCount)" : "未跨卷边界 \(volumeBoundaryCount) 处")
        }
        if status == .cancelled {
            gaps.append(isEnglish ? "cancelled" : "已取消（局部结果）")
        }
        let detail = gaps.isEmpty ? coverageScope.rawValue : gaps.joined(separator: " · ")
        return isEnglish
            ? "Partial scan coverage (\(coverageScope.rawValue)): \(detail)"
            : "扫描覆盖受限（\(coverageScope.rawValue)）：\(detail)"
    }
}

/// 空间地图多语言文本辅助（遵循 `LocalizationController` 的中英文实时切换）。
public enum RadarLocalization {
    @MainActor
    static func isEnglish(_ controller: LocalizationController?) -> Bool {
        controller?.effectiveLocaleIdentifier == "en"
    }

    public static func text(zh: String, en: String, isEnglish: Bool) -> String {
        isEnglish ? en : zh
    }
}

/// 空间地图展示格式化工具（严格区分双口径大小与四时间维度，缺失时间统一显示 `—`）。
public enum RadarFormatting {
    /// 缺失值占位符
    public static let missingPlaceholder = "—"

    /// 格式化字节数为人类可读文本（遵循十进制文件大小风格）。
    public static func formatBytes(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useBytes, .useKB, .useMB, .useGB, .useTB]
        formatter.countStyle = .file
        formatter.includesUnit = true
        formatter.isAdaptive = true
        return formatter.string(fromByteCount: max(0, bytes))
    }

    /// 格式化可选时间戳；缺失时严格返回 `—`，绝不用其他时间字段替代。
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
    public static func fourTimestampRows(
        for timestamps: TimestampSet,
        isEnglish: Bool = false
    ) -> [(label: String, value: String)] {
        [
            (isEnglish ? "Created" : "创建时间", formatTimestamp(timestamps.createdAt)),
            (isEnglish ? "Modified" : "修改时间", formatTimestamp(timestamps.modifiedAt)),
            (isEnglish ? "Accessed" : "访问时间", formatTimestamp(timestamps.accessedAt)),
            (isEnglish ? "First Seen" : "首见时间", formatTimestamp(timestamps.firstSeenAt))
        ]
    }

    /// 生成双口径及可回收估算明细行。
    public static func sizeSummaryRows(
        for size: SizeMetrics,
        isEnglish: Bool = false
    ) -> [(label: String, value: String)] {
        let reclaimableText: String
        if let estimated = size.estimatedReclaimableBytes {
            reclaimableText = formatBytes(estimated)
        } else {
            reclaimableText = isEnglish
                ? "Unknown (shared blocks / hard links / dataless)"
                : "未知（含共享块 / 硬链接或云占位）"
        }
        return [
            (isEnglish ? "Allocated Size" : "物理占用 (allocated)", formatBytes(size.allocatedBytes)),
            (isEnglish ? "Logical Size" : "逻辑大小 (logical)", formatBytes(size.logicalBytes)),
            (isEnglish ? "Est. Reclaimable" : "保守可估算释放", reclaimableText)
        ]
    }

    /// 权限状态的中文/英文可读描述。
    public static func permissionDescription(_ state: PermissionState, isEnglish: Bool = false) -> String {
        switch state {
        case .accessible:
            return isEnglish ? "Accessible" : "已确认可访问"
        case .denied:
            return isEnglish ? "Denied (EACCES/EPERM)" : "权限被拒绝 (EACCES/EPERM)"
        case .sipProtected:
            return isEnglish ? "SIP Protected" : "受 SIP 系统完整性保护"
        case .fullDiskAccessRequired:
            return isEnglish ? "Full Disk Access Required" : "需要完全磁盘访问权限 (FDA)"
        case .volumeUnavailable:
            return isEnglish ? "Volume Unavailable" : "所属卷不可用或已卸载"
        case .unknown:
            return isEnglish ? "Permission Unknown" : "权限状态未知"
        }
    }

    /// 云占位状态的可读描述。
    public static func datalessDescription(_ state: DatalessState, isEnglish: Bool = false) -> String {
        switch state {
        case .local:
            return isEnglish ? "Locally Resident" : "已本地驻留"
        case .dataless:
            return isEnglish ? "Dataless (SF_DATALESS)" : "云占位文件 (SF_DATALESS，未下载)"
        case .unknown:
            return isEnglish ? "Dataless Status Unknown" : "云占位状态未知"
        }
    }

    /// APFS Clone 共享状态的可读描述。
    public static func cloneStatusDescription(_ status: CloneShareStatus, isEnglish: Bool = false) -> String {
        switch status {
        case .exclusive:
            return isEnglish ? "Exclusive Blocks" : "独占物理块"
        case .sharedClone:
            return isEnglish ? "Shared Clone Blocks" : "可能存在 APFS Clone 共享块"
        case .unknown:
            return isEnglish ? "Clone Status Unknown" : "共享块状态未知（保守估算）"
        }
    }
}


enum RadarLastTimestampPresentation: Equatable {
    case firstSeen, currentObservation

    func label(isEnglish: Bool) -> String {
        switch self {
        case .firstSeen: isEnglish ? "First Seen" : "首见时间"
        case .currentObservation: isEnglish ? "Observed This Scan" : "本次观察"
        }
    }

    func text(for node: RadarTreeNode, isEnglish: Bool) -> String {
        switch self {
        case .firstSeen:
            RadarFormatting.formatTimestamp(node.timestamps.firstSeenAt)
        case .currentObservation:
            node.observedInCurrentScanAt.map(RadarFormatting.formatTimestamp) ?? (isEnglish ? "Unknown" : "未知")
        }
    }

    func rows(for node: RadarTreeNode, isEnglish: Bool) -> [(label: String, value: String)] {
        var result = RadarFormatting.fourTimestampRows(for: node.timestamps, isEnglish: isEnglish)
        result.removeLast()
        result.append((label(isEnglish: isEnglish), text(for: node, isEnglish: isEnglish)))
        return result
    }
}
