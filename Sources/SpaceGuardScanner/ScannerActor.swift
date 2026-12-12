import Foundation
import SpaceGuardCore
import SpaceGuardStorage

// 两条真实扫描入口使用同一覆盖资格与终态事务，不能由阈值快照反推目录存在。
extension ScanResult {
    func storageSnapshotCoverage(
        configuration: ScanConfiguration,
        volumeUUID: UUID?,
        sampleRoot: () -> Result<PosixSampledMetadata, SpaceGuardError>,
        readVolumeUUID: () -> UUID?
    ) -> ScanSnapshotCoverage? {
        guard status == .completed, isBaselineSnapshotEligible, inaccessibleCount == 0,
              hasStableHardLinkAttribution,
              !configuration.followMountPoints, let volumeUUID, let originalRoot = entries.first?.node,
              let rootVolumeID, rootVolumeID != 0, originalRoot.identity.volumeID == rootVolumeID,
              originalRoot.identity.fileID != 0, originalRoot.fileType == .directory,
              originalRoot.path.utf8.elementsEqual(rootPath.utf8),
              case let .success(finalRoot) = sampleRoot(),
              finalRoot.identity == originalRoot.identity, finalRoot.fileType == .directory,
              finalRoot.permissionState == .accessible, finalRoot.datalessState == .local,
              finalRoot.path.utf8.elementsEqual(rootPath.utf8), readVolumeUUID() == volumeUUID else { return nil }

        var directories = Set<FileIdentity>()
        for entry in entries {
            let node = entry.node
            guard node.fileType == .directory || node.fileType == .regularFile else { continue }
            guard node.identity.volumeID == rootVolumeID, node.identity.fileID != 0,
                  node.permissionState == .accessible else { return nil }
            if node.fileType == .directory, !directories.insert(node.identity).inserted { return nil }
        }
        return ScanSnapshotCoverage(
            volumeUUID: volumeUUID, rootIdentity: originalRoot.identity, rootAllocatedBytes: deduplicatedAllocatedBytes,
            minimumAllocatedBytes: configuration.snapshotMinAllocatedBytes, directoryCount: directories.count
        )
    }

    private var hasStableHardLinkAttribution: Bool {
        guard hardLinkDuplicateCount > 0 else { return true }
        // 同一身份跨父目录时，两条累加器会把块量记到首先看到的路径，不能认证精确目录增量。
        let repeated = Set(entries.lazy.filter(\.isDuplicateHardLink).map { $0.node.identity })
        var first: [FileIdentity: (parent: Data, bytes: Int64)] = [:]
        for entry in entries where repeated.contains(entry.node.identity) {
            let path = entry.node.path.utf8
            guard let separator = path.lastIndex(of: 47) else { return false }
            let observation = (parent: Data(path[..<separator]), bytes: entry.node.size.allocatedBytes)
            if let previous = first.updateValue(observation, forKey: entry.node.identity),
               previous != observation { return false }
        }
        return true
    }

    func publishSnapshotState(
        to storage: StorageActor, scanID: Int64, coverage: ScanSnapshotCoverage?
    ) async throws -> ScanResult {
        do {
            try await storage.finishScanWithSnapshots(
                id: scanID, status: status, finishedAt: finishedAt, inaccessibleCount: inaccessibleCount,
                snapshots: isBaselineSnapshotEligible ? snapshots : [], coverage: coverage
            )
            return self
        } catch is CancellationError {
            let cancelled = downgradedToCancelled(finishedAt: Date())
            try await storage.finishScan(
                id: scanID, status: .cancelled, finishedAt: cancelled.finishedAt,
                inaccessibleCount: cancelled.inaccessibleCount
            )
            return cancelled
        }
    }
}

/// 摊还 O(1) 的游标式有界压缩 FIFO 队列。
///
/// 出队时立即将槽位置为 `nil` 释放路径字符串引用，避免宽目录 BFS 扫描时
/// `Array.removeFirst()` 反复搬移剩余元素造成的二次方开销；
/// 低宽度树短暂变空时保留小容量以复用分配，超大缓冲回空或扫描结束时立即释放。
struct BoundedFIFOQueue<Element> {
    private var storage: [Element?]
    private var head: Int = 0
    private let compactionThreshold: Int

    /// 初始化队列，可选放入首个元素。
    init(initialElement: Element? = nil, compactionThreshold: Int = 1_024) {
        self.compactionThreshold = max(1, compactionThreshold)
        if let initialElement {
            self.storage = [initialElement]
        } else {
            self.storage = []
        }
    }

    /// 队列当前待消费元素数量。
    var count: Int {
        storage.count - head
    }

    /// 队列是否为空。
    var isEmpty: Bool {
        head >= storage.count
    }

    /// 底层数组当前占用的槽位数（含尚未压缩的已消费前缀，供单测验证压缩有界性）。
    var backingStorageCount: Int {
        storage.count
    }

    /// 底层数组当前分配容量（供单测验证小容量复用与超大缓冲回收）。
    var backingStorageCapacity: Int {
        storage.capacity
    }

    /// 在队尾追加一个元素。
    mutating func enqueue(_ element: Element) {
        storage.append(element)
    }

    /// 从队首弹出元素；队列为空时返回 `nil`。
    mutating func dequeue() -> Element? {
        guard head < storage.count else {
            return nil
        }
        let element = storage[head]
        storage[head] = nil
        head += 1
        compactIfNeeded()
        return element
    }

    /// 显式释放全部底层存储（用于扫描结束或提前取消退出时彻底回收缓冲）。
    mutating func releaseStorage() {
        storage.removeAll(keepingCapacity: false)
        head = 0
    }

    private mutating func compactIfNeeded() {
        if head >= storage.count {
            // 短暂变空时仅对小容量保留复用，避免低宽度树每层反复 malloc/free；
            // 出队已逐槽置 nil，不会保留已消费对象引用。
            let keepCapacity = storage.capacity <= compactionThreshold
            storage.removeAll(keepingCapacity: keepCapacity)
            head = 0
        } else if head >= compactionThreshold && head * 2 >= storage.count {
            storage.removeFirst(head)
            head = 0
        }
    }
}

/// 全盘只读扫盘引擎（Swift 6 `actor`）。
///
/// 职责：
/// - 在 TN3150 防实体化策略下只读采集文件元数据，绝不打开文件内容。
/// - 按 `(volumeID, fileID)` 去重硬链接物理占用，保守处理 APFS Clone、共享未知、多硬链接与云占位文件。
/// - 严格执行符号链接不越界、云占位目录不入队枚举、默认不跨卷、权限缺口分级记录。
/// - 支持流式 `pause()` / `resume()` / `cancel()`（含外层 `Task` 取消唤醒）与局部子树重扫。
/// - 仅在可比对的完整扫描时发布 `DirectorySnapshot` 基线，防止部分/取消/深度截断/子树扫描污染增长基线。
public actor ScannerActor {
    /// 实时进度回调类型
    public typealias ProgressHandler = @Sendable (ScanProgress) async -> Void

    private let sampler: any FileSystemSampling
    private let onPauseWaiterRegistered: (@Sendable () -> Void)?

    /// 当前运行状态
    public private(set) var state: ScannerRunState = .idle

    private var cancelRequested = false
    private var pauseRequested = false
    private var finalizing = false
    private var currentGeneration: UInt64 = 0
    private var resumeContinuations: [UUID: (generation: UInt64, continuation: CheckedContinuation<Void, Never>)] = [:]

    /// 创建扫盘引擎实例。
    /// - Parameter sampler: 文件系统只读采样器，默认使用 `LocalPosixFileSystemSampler`。
    public init(sampler: any FileSystemSampling = LocalPosixFileSystemSampler()) {
        self.sampler = sampler
        self.onPauseWaiterRegistered = nil
    }

    internal init(
        sampler: any FileSystemSampling = LocalPosixFileSystemSampler(),
        onPauseWaiterRegistered: (@Sendable () -> Void)?
    ) {
        self.sampler = sampler
        self.onPauseWaiterRegistered = onPauseWaiterRegistered
    }

    /// 暂停正在进行的扫描（在下一个目录检查点生效，不跨越未恢复的线程 I/O 策略）。
    public func pause() {
        guard state == .running, !finalizing else { return }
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
        guard !finalizing, state == .running || state == .paused else { return }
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
    /// 且绝不发布污染完整基线的 `DirectorySnapshot`，绝不把未扫到的兄弟目录或父目录当作已被删除。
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

        // 所有路径规范化均经由采样器在 TN3150 同步护栏内执行
        let rootPath = sampler.canonicalizeRootPath(rootURL.path)
        guard rootPath.hasPrefix("/"), !rootPath.utf8.contains(0) else {
            throw SpaceGuardError.invalidPath(path: rootURL.path, reason: "Scan root must be a valid absolute path.")
        }

        state = .running
        currentGeneration &+= 1
        let scanGeneration = currentGeneration
        cancelRequested = false
        pauseRequested = false

        defer {
            state = .idle
            finalizing = false
            cancelRequested = false
            pauseRequested = false
            resumeAllWaiters(for: scanGeneration)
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
            var result = try await runTraversal(
                scanID: scanID,
                generation: scanGeneration,
                rootPath: rootPath,
                isSubtreeRescan: isSubtreeRescan,
                startedAt: startedAt,
                configuration: configuration,
                storage: storage,
                onProgress: onProgress
            )

            // 基线提交点前最终复核取消，确保最后挂起期间取消的扫描绝不发布完整基线快照
            if isCancelled(generation: scanGeneration) && result.status != .cancelled && result.status != .failed {
                result = result.downgradedToCancelled(finishedAt: Date())
            }

            if let storage, let scanID {
                // 扫描器内最后取消点结束；外层 Task 取消仍可在 SQLite 事务发布前使其回滚。
                finalizing = true
                let coverage = result.storageSnapshotCoverage(configuration: configuration, volumeUUID: volumeUUID) {
                    sampler.sampleMetadata(at: rootPath, observedAt: Date())
                } readVolumeUUID: {
                    sampler.volumeUUID(for: rootPath)
                }
                result = try await result.publishSnapshotState(to: storage, scanID: scanID, coverage: coverage)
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
        generation: UInt64,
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
            batchSize: configuration.persistBatchSize,
            isSubtreeRescan: isSubtreeRescan
        )

        // 先对根目录本身执行 lstat 采样，确认其存在、卷设备号、云占位与可读性
        switch sampler.sampleMetadata(at: rootPath, observedAt: startedAt) {
        case let .failure(error):
            let gap = Self.classifyGap(for: error, fallbackPath: rootPath)
            accumulator.recordGap(gap)
            return accumulator.buildResult(
                rootVolumeID: nil,
                status: .failed,
                cancelled: false,
                failed: true,
                finishedAt: Date(),
                snapshotMinBytes: configuration.snapshotMinAllocatedBytes
            )

        case let .success(rootMetadata):
            let rootVolumeID = rootMetadata.identity.volumeID
            accumulator.rootVolumeID = rootVolumeID

            // 若根本身是符号链接/非目录或已确认为云占位目录，仅记录自身节点而不入队枚举
            if rootMetadata.fileType != .directory || rootMetadata.datalessState == .dataless {
                accumulator.recordSampledEntry(rootMetadata, parentPath: nil)
                if rootMetadata.fileType == .symbolicLink {
                    accumulator.recordSymlinkSkipped(path: rootMetadata.path)
                } else if rootMetadata.fileType == .directory && rootMetadata.datalessState == .dataless {
                    accumulator.recordDatalessDirectorySkipped(path: rootMetadata.path)
                }
                try await accumulator.flushIfNeeded(force: true, storage: storage)
                let cancelledAfterFlush = isCancelled(generation: generation)
                return accumulator.buildResult(
                    rootVolumeID: rootVolumeID,
                    status: cancelledAfterFlush ? .cancelled : .completed,
                    cancelled: cancelledAfterFlush,
                    failed: false,
                    finishedAt: Date(),
                    snapshotMinBytes: configuration.snapshotMinAllocatedBytes
                )
            }

            accumulator.recordSampledEntry(rootMetadata, parentPath: nil)
            accumulator.registerDirectory(path: rootMetadata.path, identity: rootMetadata.identity)

            var queue = BoundedFIFOQueue(initialElement: (path: rootMetadata.path, depth: 0))
            defer { queue.releaseStorage() }
            var processedDirs = 0

            while !queue.isEmpty {
                await waitIfPaused(generation: generation)

                if isCancelled(generation: generation) {
                    try await accumulator.flushIfNeeded(force: true, storage: storage)
                    return accumulator.buildResult(
                        rootVolumeID: rootVolumeID,
                        status: .cancelled,
                        cancelled: true,
                        failed: false,
                        finishedAt: Date(),
                        snapshotMinBytes: configuration.snapshotMinAllocatedBytes
                    )
                }

                guard let current = queue.dequeue() else { break }
                processedDirs += 1

                if let maxDepth = configuration.maxDepth, current.depth >= maxDepth {
                    accumulator.depthTruncated = true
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

                        // TN3150：确认为云占位的目录直接跳过，绝不入队枚举
                        if child.fileType == .directory && child.datalessState == .dataless {
                            accumulator.recordSampledEntry(child, parentPath: current.path)
                            accumulator.recordDatalessDirectorySkipped(path: child.path)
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
                                cloneStatus: child.cloneStatus,
                                permissionState: .volumeUnavailable
                            )
                            accumulator.recordSampledEntry(boundaryChild, parentPath: current.path)
                            accumulator.recordVolumeBoundary(path: child.path)
                            continue
                        }

                        let addedPhysicalBytes = accumulator.recordSampledEntry(child, parentPath: current.path)
                        if child.fileType == .directory {
                            accumulator.registerDirectory(path: child.path, identity: child.identity)
                            queue.enqueue((path: child.path, depth: current.depth + 1))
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

            // 最终挂起（节点落盘与最后一轮进度回调）完成后再次复核取消，防止基线被已取消扫描污染
            let cancelledAtEnd = isCancelled(generation: generation)
            return accumulator.buildResult(
                rootVolumeID: rootVolumeID,
                status: cancelledAtEnd ? .cancelled : .completed,
                cancelled: cancelledAtEnd,
                failed: false,
                finishedAt: Date(),
                snapshotMinBytes: configuration.snapshotMinAllocatedBytes
            )
        }
    }

    // MARK: - 暂停与取消控制（绑定扫描代次 + 单次精确唤醒）

    private func isCancelled(generation: UInt64) -> Bool {
        (generation == currentGeneration && cancelRequested) || Task.isCancelled
    }

    private func waitIfPaused(generation: UInt64) async {
        while generation == currentGeneration && pauseRequested && !isCancelled(generation: generation) {
            let waiterID = UUID()
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    self.registerPauseContinuation(id: waiterID, generation: generation, continuation: continuation)
                }
            } onCancel: {
                Task {
                    await self.cancelPauseWaiter(id: waiterID, generation: generation)
                }
            }
        }
    }

    private func registerPauseContinuation(
        id: UUID,
        generation: UInt64,
        continuation: CheckedContinuation<Void, Never>
    ) {
        // 若代次已变更、不再处于暂停态或已取消，立即单次唤醒，避免永久挂起
        guard generation == currentGeneration, pauseRequested, !isCancelled(generation: generation) else {
            continuation.resume()
            return
        }
        resumeContinuations[id] = (generation: generation, continuation: continuation)
        onPauseWaiterRegistered?()
    }

    private func cancelPauseWaiter(id: UUID, generation: UInt64) {
        // 先核对代次与 waiter 是否仍活跃：已完成或已移除的旧 waiter 绝不修改状态或唤醒其他 waiter
        guard generation == currentGeneration,
              let entry = resumeContinuations.removeValue(forKey: id)
        else {
            return
        }
        cancelRequested = true
        pauseRequested = false
        if state == .paused || state == .running {
            state = .cancelling
        }
        entry.continuation.resume()
    }

    private func resumeAllWaiters(for generation: UInt64? = nil) {
        if let generation {
            let matchingIDs = resumeContinuations.compactMap { key, value in
                value.generation == generation ? key : nil
            }
            for id in matchingIDs {
                if let entry = resumeContinuations.removeValue(forKey: id) {
                    entry.continuation.resume()
                }
            }
            return
        }
        let waiters = resumeContinuations
        resumeContinuations.removeAll()
        for (_, entry) in waiters {
            entry.continuation.resume()
        }
    }

    // MARK: - 错误归类辅助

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
    let isSubtreeRescan: Bool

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
    var depthTruncated = false

    var inaccessibleCount: Int64 = 0
    var datalessFileCount: Int64 = 0
    var datalessSkippedCount: Int64 = 0
    var datalessUnknownCount: Int64 = 0
    var volumeBoundaryCount: Int64 = 0
    var symlinkSkippedCount: Int64 = 0
    var zeroByteFileCount: Int64 = 0
    var hardLinkDuplicateCount: Int64 = 0

    init(rootPath: String, scanID: Int64?, startedAt: Date, batchSize: Int, isSubtreeRescan: Bool) {
        self.rootPath = rootPath
        self.scanID = scanID
        self.startedAt = startedAt
        self.batchSize = batchSize
        self.isSubtreeRescan = isSubtreeRescan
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

                // 物理去重不等于可释放：仅当本地驻留、独占未共享且 linkCount <= 1 时才可安全估算可释放量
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
                    if metadata.cloneStatus != .exclusive || metadata.linkCount > 1 {
                        hasUnknownReclaimableItems = true
                        estimatedReclaimable = nil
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
                cloneStatus: metadata.cloneStatus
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

    mutating func recordDatalessDirectorySkipped(path: String) {
        datalessSkippedCount += 1
        hasUnknownReclaimableItems = true
        gaps.append(
            ScanGapRecord(
                path: path,
                kind: .datalessSkipped,
                permissionState: .accessible,
                errnoCode: nil,
                message: "云占位目录跳过枚举（TN3150）：\(path)"
            )
        )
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
            datalessSkippedCount: datalessSkippedCount,
            datalessUnknownCount: datalessUnknownCount,
            volumeBoundaryCount: volumeBoundaryCount,
            symlinkSkippedCount: symlinkSkippedCount,
            uniquePhysicalBytes: deduplicatedAllocatedBytes,
            logicalBytes: totalLogicalBytes,
            currentPath: currentPath
        )
    }

    func collectCoverageReasons(cancelled: Bool, failed: Bool) -> Set<ScanCoverageIncompleteReason> {
        var reasons: Set<ScanCoverageIncompleteReason> = []
        if failed { reasons.insert(.failed) }
        if cancelled { reasons.insert(.cancelled) }
        if isSubtreeRescan { reasons.insert(.subtreeOnly) }
        if depthTruncated { reasons.insert(.depthTruncated) }
        if inaccessibleCount > 0 { reasons.insert(.hasInaccessiblePaths) }
        if datalessSkippedCount > 0 { reasons.insert(.hasSkippedDataless) }
        if datalessUnknownCount > 0 { reasons.insert(.hasDatalessUnknown) }
        if volumeBoundaryCount > 0 { reasons.insert(.hasVolumeBoundary) }
        return reasons
    }

    func determineCoverageScope(reasons: Set<ScanCoverageIncompleteReason>) -> ScanCoverageScope {
        if reasons.contains(.failed) {
            return .failed
        }
        if reasons.contains(.cancelled) {
            return .partialCancelled
        }
        if isSubtreeRescan {
            let nonSubtreeReasons = reasons.subtracting([.subtreeOnly])
            return nonSubtreeReasons.isEmpty ? .subtreeOnly : .subtreeWithGaps
        }
        if reasons.isEmpty {
            return .complete
        }
        if reasons == [.depthTruncated] {
            return .depthTruncated
        }
        return .partialWithGaps
    }

    func buildResult(
        rootVolumeID: UInt64?,
        status: ScanStatus,
        cancelled: Bool,
        failed: Bool,
        finishedAt: Date,
        snapshotMinBytes: Int64
    ) -> ScanResult {
        let reasons = collectCoverageReasons(cancelled: cancelled, failed: failed)
        let coverageScope = determineCoverageScope(reasons: reasons)

        // 仅可比对的完整扫描才生成目录增长基线快照；部分/取消/深度截断/子树扫描绝不发布污染基线
        let snapshots: [DirectorySnapshot]
        if coverageScope.isComplete && reasons.isEmpty {
            snapshots = directoryOrder.compactMap { path in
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
        } else {
            snapshots = []
        }

        return ScanResult(
            scanID: scanID,
            rootPath: rootPath,
            rootVolumeID: rootVolumeID,
            status: status,
            coverageScope: coverageScope,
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
