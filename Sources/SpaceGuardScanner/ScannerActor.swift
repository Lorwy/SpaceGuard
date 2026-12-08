import Foundation
import SpaceGuardCore
import SpaceGuardStorage

/// 全盘只读扫盘引擎（Swift 6 `actor`）。
///
/// 职责：
/// - 在 TN3150 防实体化策略下只读采集文件元数据，绝不打开文件内容。
/// - 按 `(volumeID, fileID)` 去重硬链接物理占用，保守处理 APFS Clone 与云占位文件。
/// - 严格执行符号链接不越界、默认不跨卷、权限缺口分级记录。
/// - 支持流式 `pause()` / `resume()` / `cancel()` 与局部子树重扫，并可选分批持久化至 `StorageActor`。
public actor ScannerActor {
    /// 实时进度回调类型
    public typealias ProgressHandler = @Sendable (ScanProgress) async -> Void

    private let sampler: any FileSystemSampling

    /// 当前运行状态
    public private(set) var state: ScannerRunState = .idle

    private var cancelRequested = false
    private var pauseRequested = false
    private var resumeContinuations: [CheckedContinuation<Void, Never>] = []

    /// 创建扫盘引擎实例。
    /// - Parameter sampler: 文件系统只读采样器，默认使用 `LocalPosixFileSystemSampler`。
    public init(sampler: any FileSystemSampling = LocalPosixFileSystemSampler()) {
        self.sampler = sampler
    }

    /// 暂停正在进行的扫描（在下一个目录检查点生效，不跨越未恢复的线程 I/O 策略）。
    public func pause() {
        guard state == .running else { return }
        pauseRequested = true
        state = .paused
    }

    /// 恢复已暂停的扫描。
    public func resume() {
        guard state == .paused else { return }
        pauseRequested = false
        state = .running
        resumeAllWaiters()
    }

    /// 取消当前扫描（若处于暂停态会立即唤醒并进入收尾取消流程）。
    public func cancel() {
        guard state == .running || state == .paused else { return }
        cancelRequested = true
        pauseRequested = false
        state = .cancelling
        resumeAllWaiters()
    }

    /// 执行全盘或指定根目录的只读扫描。
    /// - Parameters:
    ///   - rootURL: 扫描起始根目录 URL。
    ///   - configuration: 扫描配置（默认不跨卷）。
    ///   - storage: 可选持久化存储 Actor。
    ///   - onProgress: 可选实时进度回调。
    /// - Returns: 包含覆盖范围、去重体积、缺口列表与条目事实的 `ScanResult`。
    public func scan(
        rootURL: URL,
        configuration: ScanConfiguration = ScanConfiguration(),
        storage: StorageActor? = nil,
        onProgress: ProgressHandler? = nil
    ) async throws -> ScanResult {
        try await executeScan(
            rootURL: rootURL,
            isSubtreeRescan: false,
            configuration: configuration,
            storage: storage,
            onProgress: onProgress
        )
    }

    /// 对指定子目录执行局部重扫。
    ///
    /// 输出的 `coverageScope` 明确标记为 `.subtreeOnly` 或 `.subtreeWithGaps`（取消时为 `.partialCancelled`），
    /// 绝不把未扫到的兄弟目录或父目录当作已被删除。
    public func rescanSubtree(
        at subtreeURL: URL,
        configuration: ScanConfiguration = ScanConfiguration(),
        storage: StorageActor? = nil,
        onProgress: ProgressHandler? = nil
    ) async throws -> ScanResult {
        try await executeScan(
            rootURL: subtreeURL,
            isSubtreeRescan: true,
            configuration: configuration,
            storage: storage,
            onProgress: onProgress
        )
    }

    // MARK: - 内部扫描执行主循环

    private func executeScan(
        rootURL: URL,
        isSubtreeRescan: Bool,
        configuration: ScanConfiguration,
        storage: StorageActor?,
        onProgress: ProgressHandler?
    ) async throws -> ScanResult {
        guard state == .idle else {
            throw SpaceGuardError.invalidPath(
                path: rootURL.path,
                reason: "ScannerActor is already busy in state '\(state.rawValue)'."
            )
        }

        let rootPath = Self.normalizePath(rootURL.path)
        guard rootPath.hasPrefix("/"), !rootPath.utf8.contains(0) else {
            throw SpaceGuardError.invalidPath(path: rootURL.path, reason: "Scan root must be a valid absolute path.")
        }

        state = .running
        cancelRequested = false
        pauseRequested = false

        defer {
            state = .idle
            cancelRequested = false
            pauseRequested = false
            resumeAllWaiters()
        }

        let startedAt = Date()
        let volumeUUID = sampler.volumeUUID(for: rootPath)

        var scanID: Int64?
        if let storage {
            scanID = try await storage.beginScan(
                rootPath: rootPath,
                volumeUUID: volumeUUID,
                startedAt: startedAt
            )
        }

        do {
            let result = try await runTraversal(
                scanID: scanID,
                rootPath: rootPath,
                isSubtreeRescan: isSubtreeRescan,
                startedAt: startedAt,
                configuration: configuration,
                storage: storage,
                onProgress: onProgress
            )

            if let storage, let scanID {
                try await storage.appendSnapshots(result.snapshots)
                try await storage.finishScan(
                    id: scanID,
                    status: result.status,
                    finishedAt: result.finishedAt,
                    inaccessibleCount: result.inaccessibleCount
                )
            }

            return result
        } catch {
            if let storage, let scanID {
                try? await storage.finishScan(
                    id: scanID,
                    status: .failed,
                    finishedAt: Date(),
                    inaccessibleCount: 1
                )
            }
            throw error
        }
    }

    private func runTraversal(
        scanID: Int64?,
        rootPath: String,
        isSubtreeRescan: Bool,
        startedAt: Date,
        configuration: ScanConfiguration,
        storage: StorageActor?,
        onProgress: ProgressHandler?
    ) async throws -> ScanResult {
        var accumulator = ScanAccumulator(
            rootPath: rootPath,
            scanID: scanID,
            startedAt: startedAt,
            batchSize: configuration.persistBatchSize
        )

        // 先对根目录本身执行 lstat 采样，确认其存在、卷设备号与可读性
        switch sampler.sampleMetadata(at: rootPath, observedAt: startedAt) {
        case let .failure(error):
            let gap = Self.classifyGap(for: error, fallbackPath: rootPath)
            accumulator.recordGap(gap)
            let finishedAt = Date()
            return accumulator.buildResult(
                rootVolumeID: nil,
                status: .failed,
                coverageScope: .failed,
                finishedAt: finishedAt,
                snapshotMinBytes: configuration.snapshotMinAllocatedBytes
            )

        case let .success(rootMetadata):
            let rootVolumeID = rootMetadata.identity.volumeID
            accumulator.rootVolumeID = rootVolumeID

            // 若根本身是符号链接或非目录，仅记录自身节点而不跟随
            if rootMetadata.fileType != .directory {
                accumulator.recordSampledEntry(rootMetadata, parentPath: nil)
                if rootMetadata.fileType == .symbolicLink {
                    accumulator.recordSymlinkSkipped(path: rootMetadata.path)
                }
                try await accumulator.flushIfNeeded(force: true, storage: storage)
                return accumulator.buildResult(
                    rootVolumeID: rootVolumeID,
                    status: .completed,
                    coverageScope: accumulator.determineCoverageScope(
                        cancelled: false,
                        isSubtreeRescan: isSubtreeRescan
                    ),
                    finishedAt: Date(),
                    snapshotMinBytes: configuration.snapshotMinAllocatedBytes
                )
            }

            accumulator.recordSampledEntry(rootMetadata, parentPath: nil)
            accumulator.registerDirectory(path: rootMetadata.path, identity: rootMetadata.identity)

            var queue: [(path: String, depth: Int)] = [(rootMetadata.path, 0)]
            var processedDirs = 0

            while !queue.isEmpty {
                await waitIfPaused()

                if isCancelledOrTaskCancelled() {
                    try await accumulator.flushIfNeeded(force: true, storage: storage)
                    return accumulator.buildResult(
                        rootVolumeID: rootVolumeID,
                        status: .cancelled,
                        coverageScope: .partialCancelled,
                        finishedAt: Date(),
                        snapshotMinBytes: configuration.snapshotMinAllocatedBytes
                    )
                }

                let current = queue.removeFirst()
                processedDirs += 1

                if let maxDepth = configuration.maxDepth, current.depth >= maxDepth {
                    continue
                }

                let now = Date()
                switch sampler.listDirectory(at: current.path, observedAt: now) {
                case let .failure(error):
                    let gap = Self.classifyGap(for: error, fallbackPath: current.path)
                    accumulator.recordGap(gap)

                case let .success(children):
                    for child in children {
                        if child.permissionState != .accessible {
                            accumulator.recordSampledEntry(child, parentPath: current.path)
                            let kind: ScanBoundaryKind = child.permissionState == .sipProtected
                                ? .sipProtected
                                : (child.permissionState == .volumeUnavailable ? .volumeUnavailable : .permissionDenied)
                            accumulator.recordGap(
                                ScanGapRecord(
                                    path: child.path,
                                    kind: kind,
                                    permissionState: child.permissionState,
                                    message: "无法访问条目：\(child.path)"
                                )
                            )
                            continue
                        }

                        // 符号链接不越界：仅记录自身元数据，绝不递归进入目标
                        if child.fileType == .symbolicLink {
                            accumulator.recordSampledEntry(child, parentPath: current.path)
                            accumulator.recordSymlinkSkipped(path: child.path)
                            continue
                        }

                        // 默认不跨卷：遇到不同 st_dev 的目录标记为卷边界，绝不递归进入
                        if child.fileType == .directory,
                           !configuration.followMountPoints,
                           child.identity.volumeID != rootVolumeID
                        {
                            let boundaryChild = PosixSampledMetadata(
                                path: child.path,
                                name: child.name,
                                identity: child.identity,
                                fileType: child.fileType,
                                logicalBytes: child.logicalBytes,
                                allocatedBytes: child.allocatedBytes,
                                linkCount: child.linkCount,
                                timestamps: child.timestamps,
                                flags: child.flags,
                                datalessState: child.datalessState,
                                isCloneOrSharedHint: child.isCloneOrSharedHint,
                                permissionState: .volumeUnavailable
                            )
                            accumulator.recordSampledEntry(boundaryChild, parentPath: current.path)
                            accumulator.recordVolumeBoundary(path: child.path)
                            continue
                        }

                        let addedPhysicalBytes = accumulator.recordSampledEntry(child, parentPath: current.path)
                        if child.fileType == .directory {
                            accumulator.registerDirectory(path: child.path, identity: child.identity)
                            queue.append((child.path, current.depth + 1))
                        } else if addedPhysicalBytes > 0 {
                            accumulator.addBytesToAncestorDirectories(
                                path: current.path,
                                allocatedBytes: addedPhysicalBytes,
                                fileCount: 1
                            )
                        } else if child.fileType == .regularFile {
                            // 重复硬链接或零字节文件仍计入目录文件数，但不重复累加物理字节
                            accumulator.addBytesToAncestorDirectories(
                                path: current.path,
                                allocatedBytes: 0,
                                fileCount: 1
                            )
                        }
                    }
                }

                try await accumulator.flushIfNeeded(force: false, storage: storage)

                if processedDirs % configuration.yieldIntervalDirectories == 0 {
                    if let onProgress {
                        await onProgress(accumulator.makeProgress(currentPath: current.path))
                    }
                    await Task.yield()
                }
            }

            try await accumulator.flushIfNeeded(force: true, storage: storage)
            let finalProgress = accumulator.makeProgress(currentPath: rootPath)
            if let onProgress {
                await onProgress(finalProgress)
            }

            return accumulator.buildResult(
                rootVolumeID: rootVolumeID,
                status: .completed,
                coverageScope: accumulator.determineCoverageScope(
                    cancelled: false,
                    isSubtreeRescan: isSubtreeRescan
                ),
                finishedAt: Date(),
                snapshotMinBytes: configuration.snapshotMinAllocatedBytes
            )
        }
    }

    // MARK: - 暂停与取消控制

    private func isCancelledOrTaskCancelled() -> Bool {
        cancelRequested || Task.isCancelled
    }

    private func waitIfPaused() async {
        while pauseRequested && !cancelRequested && !Task.isCancelled {
            await withCheckedContinuation { continuation in
                resumeContinuations.append(continuation)
            }
        }
    }

    private func resumeAllWaiters() {
        let waiters = resumeContinuations
        resumeContinuations.removeAll()
        for continuation in waiters {
            continuation.resume()
        }
    }

    // MARK: - 路径与错误归类辅助

    private static func normalizePath(_ path: String) -> String {
        let trimmed = (path.count > 1 && path.hasSuffix("/")) ? String(path.dropLast()) : path
        guard trimmed != "/" else { return trimmed }
        let url = URL(fileURLWithPath: trimmed)
        let name = url.lastPathComponent
        guard !name.isEmpty else { return trimmed }
        // 仅用 realpath 规范化父目录中的系统别名（如 /var -> /private/var），绝不解析目标条目自身的符号链接
        let parentPath = url.deletingLastPathComponent().path
        let resolvedParent = resolveRealPath(parentPath)
        return URL(fileURLWithPath: resolvedParent, isDirectory: true)
            .appendingPathComponent(name)
            .path
    }

    private static func resolveRealPath(_ path: String) -> String {
        guard let cResolved = realpath(path, nil) else {
            return path
        }
        defer { free(cResolved) }
        return String(cString: cResolved)
    }

    private static func classifyGap(for error: SpaceGuardError, fallbackPath: String) -> ScanGapRecord {
        switch error {
        case let .permissionDenied(path, errnoCode):
            let isSIP = LocalPosixFileSystemSampler.isSIPProtectedPath(path)
            return ScanGapRecord(
                path: path,
                kind: isSIP ? .sipProtected : .permissionDenied,
                permissionState: isSIP ? .sipProtected : .denied,
                errnoCode: errnoCode,
                message: isSIP ? "受 SIP 保护路径无法读取" : "权限不足，无法读取目录或文件"
            )
        case let .systemCallFailed(operation, path, errnoCode):
            let isVolumeUnavailable = errnoCode == ENXIO || errnoCode == ENODEV || errnoCode == ENOTCONN
            return ScanGapRecord(
                path: path.isEmpty ? fallbackPath : path,
                kind: isVolumeUnavailable ? .volumeUnavailable : .ioError,
                permissionState: isVolumeUnavailable ? .volumeUnavailable : .unknown,
                errnoCode: errnoCode,
                message: "系统调用 \(operation) 失败 (errno=\(errnoCode))"
            )
        default:
            return ScanGapRecord(
                path: fallbackPath,
                kind: .ioError,
                permissionState: .unknown,
                errnoCode: nil,
                message: error.localizedDescription
            )
        }
    }
}

// MARK: - 内部累加器与批量持久化状态机

private struct ScanAccumulator {
    struct PendingPersistItem {
        let path: String
        let parentPath: String?
        let nodeTemplate: FileNode
    }

    struct DirectoryAggregation {
        let identity: FileIdentity
        let path: String
        var allocatedBytes: Int64 = 0
        var fileCount: Int64 = 0
    }

    let rootPath: String
    let scanID: Int64?
    let startedAt: Date
    let batchSize: Int

    var rootVolumeID: UInt64?
    var entries: [ScannedEntry] = []
    var gaps: [ScanGapRecord] = []

    var seenHardLinks: Set<FileIdentity> = []
    var directoryAggregations: [String: DirectoryAggregation] = [:]
    var directoryOrder: [String] = []

    var pendingPersist: [PendingPersistItem] = []
    var persistedRowIDs: [String: Int64] = [:]

    var totalLogicalBytes: Int64 = 0
    var deduplicatedAllocatedBytes: Int64 = 0
    var knownReclaimableBytes: Int64 = 0
    var hasUnknownReclaimableItems = false

    var inaccessibleCount: Int64 = 0
    var datalessFileCount: Int64 = 0
    var datalessUnknownCount: Int64 = 0
    var volumeBoundaryCount: Int64 = 0
    var symlinkSkippedCount: Int64 = 0
    var zeroByteFileCount: Int64 = 0
    var hardLinkDuplicateCount: Int64 = 0

    init(rootPath: String, scanID: Int64?, startedAt: Date, batchSize: Int) {
        self.rootPath = rootPath
        self.scanID = scanID
        self.startedAt = startedAt
        self.batchSize = batchSize
    }

    mutating func registerDirectory(path: String, identity: FileIdentity) {
        guard directoryAggregations[path] == nil else { return }
        directoryAggregations[path] = DirectoryAggregation(identity: identity, path: path)
        directoryOrder.append(path)
    }

    mutating func addBytesToAncestorDirectories(path: String, allocatedBytes: Int64, fileCount: Int64) {
        var current = path
        while true {
            if var agg = directoryAggregations[current] {
                agg.allocatedBytes += allocatedBytes
                agg.fileCount += fileCount
                directoryAggregations[current] = agg
            }
            if current == rootPath || current == "/" {
                break
            }
            let parent = URL(fileURLWithPath: current).deletingLastPathComponent().path
            if parent == current || parent.isEmpty {
                break
            }
            current = parent
        }
    }

    /// 记录采样条目并返回本次新增计入的物理字节数（重复硬链接返回 0）。
    @discardableResult
    mutating func recordSampledEntry(_ metadata: PosixSampledMetadata, parentPath: String?) -> Int64 {
        var isDuplicateHardLink = false
        var addedPhysicalBytes: Int64 = 0
        var estimatedReclaimable: Int64?

        if metadata.permissionState == .accessible {
            if metadata.fileType == .regularFile {
                totalLogicalBytes += metadata.logicalBytes

                if metadata.identity.volumeID != 0 || metadata.identity.fileID != 0 {
                    let inserted = seenHardLinks.insert(metadata.identity).inserted
                    if inserted {
                        deduplicatedAllocatedBytes += metadata.allocatedBytes
                        addedPhysicalBytes = metadata.allocatedBytes
                    } else {
                        isDuplicateHardLink = true
                        hardLinkDuplicateCount += 1
                    }
                } else {
                    deduplicatedAllocatedBytes += metadata.allocatedBytes
                    addedPhysicalBytes = metadata.allocatedBytes
                }

                switch metadata.datalessState {
                case .dataless:
                    datalessFileCount += 1
                    hasUnknownReclaimableItems = true
                    estimatedReclaimable = nil
                case .unknown:
                    datalessUnknownCount += 1
                    hasUnknownReclaimableItems = true
                    estimatedReclaimable = nil
                case .local:
                    if metadata.isCloneOrSharedHint {
                        hasUnknownReclaimableItems = true
                        estimatedReclaimable = nil
                    } else if isDuplicateHardLink {
                        estimatedReclaimable = 0
                    } else {
                        estimatedReclaimable = metadata.allocatedBytes
                        knownReclaimableBytes += metadata.allocatedBytes
                    }
                }

                if metadata.logicalBytes == 0 && metadata.allocatedBytes == 0 && metadata.datalessState == .local {
                    zeroByteFileCount += 1
                }
            } else {
                // 目录与特殊条目自身元数据不计入可释放文件估算
                if metadata.datalessState == .unknown {
                    datalessUnknownCount += 1
                    hasUnknownReclaimableItems = true
                }
                estimatedReclaimable = metadata.fileType == .directory ? nil : 0
            }
        } else {
            // 无权限条目绝不伪装成 0 B 可释放，标记存在未知项
            hasUnknownReclaimableItems = true
            estimatedReclaimable = nil
        }

        let size = SizeMetrics(
            logicalBytes: metadata.logicalBytes,
            allocatedBytes: metadata.allocatedBytes,
            estimatedReclaimableBytes: estimatedReclaimable,
            actualFreedBytes: nil
        )

        let node = FileNode(
            parentID: nil,
            name: metadata.name,
            path: metadata.path,
            identity: metadata.identity,
            fileType: metadata.fileType,
            size: size,
            timestamps: metadata.timestamps,
            lastSeenAt: metadata.timestamps.firstSeenAt,
            flags: metadata.flags,
            permissionState: metadata.permissionState
        )

        entries.append(
            ScannedEntry(
                node: node,
                linkCount: metadata.linkCount,
                isDuplicateHardLink: isDuplicateHardLink,
                datalessState: metadata.datalessState,
                isCloneOrSharedHint: metadata.isCloneOrSharedHint
            )
        )

        if scanID != nil {
            pendingPersist.append(PendingPersistItem(path: metadata.path, parentPath: parentPath, nodeTemplate: node))
        }

        return addedPhysicalBytes
    }

    mutating func recordGap(_ gap: ScanGapRecord) {
        inaccessibleCount += 1
        hasUnknownReclaimableItems = true
        gaps.append(gap)
    }

    mutating func recordVolumeBoundary(path: String) {
        volumeBoundaryCount += 1
        hasUnknownReclaimableItems = true
        gaps.append(
            ScanGapRecord(
                path: path,
                kind: .volumeBoundary,
                permissionState: .volumeUnavailable,
                errnoCode: nil,
                message: "默认不跨越卷挂载点：\(path)"
            )
        )
    }

    mutating func recordSymlinkSkipped(path: String) {
        symlinkSkippedCount += 1
        gaps.append(
            ScanGapRecord(
                path: path,
                kind: .symbolicLinkSkipped,
                permissionState: .accessible,
                errnoCode: nil,
                message: "符号链接不跟随递归：\(path)"
            )
        )
    }

    mutating func flushIfNeeded(force: Bool, storage: StorageActor?) async throws {
        guard let storage, let scanID else {
            pendingPersist.removeAll(keepingCapacity: true)
            return
        }
        guard !pendingPersist.isEmpty else { return }
        guard force || pendingPersist.count >= batchSize else { return }

        // 按父子依赖顺序分段写入：若当前批内存在以本批前面条目为父目录的节点，先落盘已就绪前缀拿到 parentID
        var index = 0
        while index < pendingPersist.count {
            var batch: [FileNode] = []
            var batchPaths: [String] = []

            while index < pendingPersist.count {
                let item = pendingPersist[index]
                let resolvedParentID: Int64?
                if let parentPath = item.parentPath {
                    if let existingID = persistedRowIDs[parentPath] {
                        resolvedParentID = existingID
                    } else if batchPaths.contains(parentPath) {
                        // 父节点就在当前待提交批内，先提交当前批以获取其数据库 rowID
                        break
                    } else {
                        resolvedParentID = nil
                    }
                } else {
                    resolvedParentID = nil
                }

                let template = item.nodeTemplate
                batch.append(
                    FileNode(
                        parentID: resolvedParentID,
                        name: template.name,
                        path: template.path,
                        identity: template.identity,
                        fileType: template.fileType,
                        size: template.size,
                        timestamps: template.timestamps,
                        lastSeenAt: template.lastSeenAt,
                        flags: template.flags,
                        permissionState: template.permissionState
                    )
                )
                batchPaths.append(item.path)
                index += 1
            }

            if !batch.isEmpty {
                let insertedIDs = try await storage.appendFileNodes(batch, scanID: scanID)
                for (path, rowID) in zip(batchPaths, insertedIDs) {
                    persistedRowIDs[path] = rowID
                }
            }
        }

        pendingPersist.removeAll(keepingCapacity: true)
    }

    func makeProgress(currentPath: String) -> ScanProgress {
        ScanProgress(
            scannedCount: Int64(entries.count),
            inaccessibleCount: inaccessibleCount,
            datalessCount: datalessFileCount,
            datalessUnknownCount: datalessUnknownCount,
            volumeBoundaryCount: volumeBoundaryCount,
            symlinkSkippedCount: symlinkSkippedCount,
            uniquePhysicalBytes: deduplicatedAllocatedBytes,
            logicalBytes: totalLogicalBytes,
            currentPath: currentPath
        )
    }

    func determineCoverageScope(cancelled: Bool, isSubtreeRescan: Bool) -> ScanCoverageScope {
        if cancelled {
            return .partialCancelled
        }
        let hasGaps = inaccessibleCount > 0 || volumeBoundaryCount > 0 || datalessUnknownCount > 0
        if isSubtreeRescan {
            return hasGaps ? .subtreeWithGaps : .subtreeOnly
        }
        return hasGaps ? .partialWithGaps : .complete
    }

    func buildResult(
        rootVolumeID: UInt64?,
        status: ScanStatus,
        coverageScope: ScanCoverageScope,
        finishedAt: Date,
        snapshotMinBytes: Int64
    ) -> ScanResult {
        let snapshots: [DirectorySnapshot] = directoryOrder.compactMap { path in
            guard let agg = directoryAggregations[path], agg.allocatedBytes >= snapshotMinBytes else {
                return nil
            }
            return DirectorySnapshot(
                identity: agg.identity,
                path: agg.path,
                capturedAt: finishedAt,
                allocatedBytes: agg.allocatedBytes,
                fileCount: agg.fileCount
            )
        }

        return ScanResult(
            scanID: scanID,
            rootPath: rootPath,
            rootVolumeID: rootVolumeID,
            status: status,
            coverageScope: coverageScope,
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
            datalessUnknownCount: datalessUnknownCount,
            volumeBoundaryCount: volumeBoundaryCount,
            symlinkSkippedCount: symlinkSkippedCount,
            zeroByteFileCount: zeroByteFileCount,
            hardLinkDuplicateCount: hardLinkDuplicateCount
        )
    }
}
