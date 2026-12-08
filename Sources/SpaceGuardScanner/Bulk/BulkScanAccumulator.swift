import Foundation
import SpaceGuardCore
import SpaceGuardStorage

/// 并发扫盘的线程安全结果归并器（仅在 `BulkScannerActor` 隔离域内串行更新）。
struct BulkScanAccumulator {
    private struct PendingNode {
        let path: String
        let parentPath: String?
        let template: FileNode
    }

    private struct DirStats {
        let identity: FileIdentity
        let path: String
        var bytes: Int64 = 0
        var files: Int64 = 0
    }

    let rootPath: String
    let scanID: Int64?
    let startedAt: Date
    let batchSize: Int
    let isSubtreeRescan: Bool

    var rootVolumeID: UInt64?
    var depthTruncated = false

    private(set) var entries: [ScannedEntry] = []
    private(set) var gaps: [ScanGapRecord] = []

    private var seenIdentities: Set<FileIdentity> = []
    private var dirMap: [String: DirStats] = [:]
    private var dirSequence: [String] = []

    private var pendingNodes: [PendingNode] = []
    private var rowIDByPath: [String: Int64] = [:]

    private(set) var totalLogicalBytes: Int64 = 0
    private(set) var deduplicatedAllocatedBytes: Int64 = 0
    private(set) var knownReclaimableBytes: Int64 = 0
    private(set) var hasUnknownReclaimableItems = false

    private(set) var inaccessibleCount: Int64 = 0
    private(set) var datalessFileCount: Int64 = 0
    private(set) var datalessSkippedCount: Int64 = 0
    private(set) var datalessUnknownCount: Int64 = 0
    private(set) var volumeBoundaryCount: Int64 = 0
    private(set) var symlinkSkippedCount: Int64 = 0
    private(set) var zeroByteFileCount: Int64 = 0
    private(set) var hardLinkDuplicateCount: Int64 = 0

    init(
        rootPath: String,
        scanID: Int64?,
        startedAt: Date,
        batchSize: Int,
        isSubtreeRescan: Bool
    ) {
        self.rootPath = rootPath
        self.scanID = scanID
        self.startedAt = startedAt
        self.batchSize = batchSize
        self.isSubtreeRescan = isSubtreeRescan
    }

    mutating func registerDirectory(path: String, identity: FileIdentity) {
        guard dirMap[path] == nil else { return }
        dirMap[path] = DirStats(identity: identity, path: path)
        dirSequence.append(path)
    }

    mutating func propagateBytesToAncestors(from dirPath: String, physicalBytes: Int64, fileIncrement: Int64) {
        var cursor = dirPath
        while !cursor.isEmpty {
            if var stats = dirMap[cursor] {
                stats.bytes += physicalBytes
                stats.files += fileIncrement
                dirMap[cursor] = stats
            }
            if cursor == rootPath || cursor == "/" {
                break
            }
            let parent = (cursor as NSString).deletingLastPathComponent
            if parent.isEmpty || parent == cursor {
                break
            }
            cursor = parent
        }
    }

    /// 记录单个已采样条目，并返回本次新增计入的物理字节数（重复硬链接返回 0）。
    @discardableResult
    mutating func appendEntry(_ meta: PosixSampledMetadata, parentPath: String?) -> Int64 {
        var isDupLink = false
        var addedPhysical: Int64 = 0
        var reclaimable: Int64?

        if meta.permissionState != .accessible {
            hasUnknownReclaimableItems = true
        } else if meta.fileType == .regularFile {
            totalLogicalBytes += meta.logicalBytes

            let needsDedup = meta.identity.volumeID != 0 || meta.identity.fileID != 0
            if !needsDedup || seenIdentities.insert(meta.identity).inserted {
                deduplicatedAllocatedBytes += meta.allocatedBytes
                addedPhysical = meta.allocatedBytes
            } else {
                isDupLink = true
                hardLinkDuplicateCount += 1
            }

            switch meta.datalessState {
            case .dataless:
                datalessFileCount += 1
                hasUnknownReclaimableItems = true
            case .unknown:
                datalessUnknownCount += 1
                hasUnknownReclaimableItems = true
            case .local:
                if meta.cloneStatus == .exclusive && meta.linkCount <= 1 {
                    reclaimable = meta.allocatedBytes
                    knownReclaimableBytes += meta.allocatedBytes
                } else {
                    hasUnknownReclaimableItems = true
                }
            }

            if meta.logicalBytes == 0 && meta.allocatedBytes == 0 && meta.datalessState == .local {
                zeroByteFileCount += 1
            }
        } else {
            if meta.datalessState == .unknown {
                datalessUnknownCount += 1
                hasUnknownReclaimableItems = true
            }
            reclaimable = meta.fileType == .directory ? nil : 0
        }

        let node = FileNode(
            parentID: nil,
            name: meta.name,
            path: meta.path,
            identity: meta.identity,
            fileType: meta.fileType,
            size: SizeMetrics(
                logicalBytes: meta.logicalBytes,
                allocatedBytes: meta.allocatedBytes,
                estimatedReclaimableBytes: reclaimable,
                actualFreedBytes: nil
            ),
            timestamps: meta.timestamps,
            lastSeenAt: meta.timestamps.firstSeenAt,
            flags: meta.flags,
            permissionState: meta.permissionState
        )

        entries.append(
            ScannedEntry(
                node: node,
                linkCount: meta.linkCount,
                isDuplicateHardLink: isDupLink,
                datalessState: meta.datalessState,
                cloneStatus: meta.cloneStatus
            )
        )

        if scanID != nil {
            pendingNodes.append(PendingNode(path: meta.path, parentPath: parentPath, template: node))
        }

        return addedPhysical
    }

    mutating func addGap(
        path: String,
        kind: ScanBoundaryKind,
        permissionState: PermissionState,
        errnoCode: Int32? = nil,
        message: String
    ) {
        switch kind {
        case .permissionDenied, .sipProtected, .volumeUnavailable, .ioError:
            inaccessibleCount += 1
            hasUnknownReclaimableItems = true
        case .datalessSkipped:
            datalessSkippedCount += 1
            hasUnknownReclaimableItems = true
        case .volumeBoundary:
            volumeBoundaryCount += 1
            hasUnknownReclaimableItems = true
        case .datalessUnknown:
            datalessUnknownCount += 1
            hasUnknownReclaimableItems = true
        case .symbolicLinkSkipped:
            symlinkSkippedCount += 1
        }

        gaps.append(
            ScanGapRecord(
                path: path,
                kind: kind,
                permissionState: permissionState,
                errnoCode: errnoCode,
                message: message
            )
        )
    }

    mutating func addGap(_ record: ScanGapRecord) {
        addGap(
            path: record.path,
            kind: record.kind,
            permissionState: record.permissionState,
            errnoCode: record.errnoCode,
            message: record.message
        )
    }

    mutating func flush(force: Bool, storage: StorageActor?) async throws {
        guard let storage, let scanID else {
            pendingNodes.removeAll(keepingCapacity: true)
            return
        }
        guard !pendingNodes.isEmpty, force || pendingNodes.count >= batchSize else { return }

        var cursor = 0
        while cursor < pendingNodes.count {
            var batch: [FileNode] = []
            var batchPaths: [String] = []

            while cursor < pendingNodes.count {
                let item = pendingNodes[cursor]
                var parentID: Int64?
                if let pPath = item.parentPath {
                    if let cached = rowIDByPath[pPath] {
                        parentID = cached
                    } else if batchPaths.contains(pPath) {
                        break
                    }
                }

                let t = item.template
                batch.append(
                    FileNode(
                        parentID: parentID,
                        name: t.name,
                        path: t.path,
                        identity: t.identity,
                        fileType: t.fileType,
                        size: t.size,
                        timestamps: t.timestamps,
                        lastSeenAt: t.lastSeenAt,
                        flags: t.flags,
                        permissionState: t.permissionState
                    )
                )
                batchPaths.append(item.path)
                cursor += 1
            }

            if !batch.isEmpty {
                let ids = try await storage.appendFileNodes(batch, scanID: scanID)
                for (p, rowID) in zip(batchPaths, ids) {
                    rowIDByPath[p] = rowID
                }
            }
        }

        pendingNodes.removeAll(keepingCapacity: true)
    }

    func progressSnapshot(currentPath: String) -> ScanProgress {
        ScanProgress(
            scannedCount: Int64(entries.count),
            inaccessibleCount: inaccessibleCount,
            datalessCount: datalessFileCount,
            datalessSkippedCount: datalessSkippedCount,
            datalessUnknownCount: datalessUnknownCount,
            volumeBoundaryCount: volumeBoundaryCount,
            symlinkSkippedCount: symlinkSkippedCount,
            uniquePhysicalBytes: deduplicatedAllocatedBytes,
            logicalBytes: totalLogicalBytes,
            currentPath: currentPath
        )
    }

    func finalizeResult(
        rootVolumeID: UInt64?,
        status: ScanStatus,
        cancelled: Bool,
        failed: Bool,
        finishedAt: Date,
        snapshotMinBytes: Int64
    ) -> ScanResult {
        var reasons: Set<ScanCoverageIncompleteReason> = []
        if failed { reasons.insert(.failed) }
        if cancelled { reasons.insert(.cancelled) }
        if isSubtreeRescan { reasons.insert(.subtreeOnly) }
        if depthTruncated { reasons.insert(.depthTruncated) }
        if inaccessibleCount > 0 { reasons.insert(.hasInaccessiblePaths) }
        if datalessSkippedCount > 0 { reasons.insert(.hasSkippedDataless) }
        if datalessUnknownCount > 0 { reasons.insert(.hasDatalessUnknown) }
        if volumeBoundaryCount > 0 { reasons.insert(.hasVolumeBoundary) }

        let scope: ScanCoverageScope
        if reasons.contains(.failed) {
            scope = .failed
        } else if reasons.contains(.cancelled) {
            scope = .partialCancelled
        } else if isSubtreeRescan {
            scope = reasons.subtracting([.subtreeOnly]).isEmpty ? .subtreeOnly : .subtreeWithGaps
        } else if reasons.isEmpty {
            scope = .complete
        } else if reasons == [.depthTruncated] {
            scope = .depthTruncated
        } else {
            scope = .partialWithGaps
        }

        let snapshots: [DirectorySnapshot] = (scope.isComplete && reasons.isEmpty)
            ? dirSequence.compactMap { path in
                guard let stats = dirMap[path], stats.bytes >= snapshotMinBytes else { return nil }
                return DirectorySnapshot(
                    identity: stats.identity,
                    path: stats.path,
                    capturedAt: finishedAt,
                    allocatedBytes: stats.bytes,
                    fileCount: stats.files
                )
            }
            : []

        return ScanResult(
            scanID: scanID,
            rootPath: rootPath,
            rootVolumeID: rootVolumeID,
            status: status,
            coverageScope: scope,
            coverageReasons: reasons,
            startedAt: startedAt,
            finishedAt: finishedAt,
            entries: entries,
            snapshots: snapshots,
            gaps: gaps,
            totalLogicalBytes: totalLogicalBytes,
            deduplicatedAllocatedBytes: deduplicatedAllocatedBytes,
            estimatedReclaimableBytes: hasUnknownReclaimableItems ? nil : knownReclaimableBytes,
            knownReclaimableBytes: knownReclaimableBytes,
            hasUnknownReclaimableItems: hasUnknownReclaimableItems,
            inaccessibleCount: inaccessibleCount,
            datalessFileCount: datalessFileCount,
            datalessSkippedCount: datalessSkippedCount,
            datalessUnknownCount: datalessUnknownCount,
            volumeBoundaryCount: volumeBoundaryCount,
            symlinkSkippedCount: symlinkSkippedCount,
            zeroByteFileCount: zeroByteFileCount,
            hardLinkDuplicateCount: hardLinkDuplicateCount
        )
    }
}
