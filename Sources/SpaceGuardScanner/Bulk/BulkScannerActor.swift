import Darwin
import Foundation
import SpaceGuardCore
import SpaceGuardStorage

/// Darwin `getattrlistbulk` 并发扫盘配置。
public struct BulkScanConfiguration: Sendable, Hashable {
    /// 基础扫描配置（卷边界、持久化批次、最大深度等）
    public let base: ScanConfiguration

    /// 有界 `TaskGroup` 最大并发目录读取数
    public let maxConcurrentDirectories: Int

    /// 创建并发扫盘配置。
    public init(
        base: ScanConfiguration = ScanConfiguration(),
        maxConcurrentDirectories: Int = max(4, min(ProcessInfo.processInfo.activeProcessorCount, 12))
    ) {
        self.base = base
        self.maxConcurrentDirectories = max(1, maxConcurrentDirectories)
    }
}

/// 基于 Darwin `getattrlistbulk` + 有界 `TaskGroup` 的并发只读扫盘引擎（Swift 6 `actor`）。
///
/// 与 P0 `ScannerActor` 保持 100% 一致的扫描安全边界与口径：
/// - 物理块占用与逻辑大小严格分离，硬链接按 `(volumeID, fileID)` 去重且仅计入 1 次物理占用；
/// - 符号链接不越界不循环、默认不跨卷挂载点边界、云占位目录跳过不枚举；
/// - 权限缺口（`EACCES` / `EPERM`）严格记入 `ScanGapRecord`，绝不伪装为 `0 B`；
/// - 仅在可比对的完整扫描时发布 `DirectorySnapshot` 基线；
/// - 每个并发工作线程仅在同步 `DatalessPolicyGuard` 区间内执行 `open` / `getattrlistbulk` / `close`，绝不跨越 `await`。
public actor BulkScannerActor {
    /// 实时进度回调类型
    public typealias ProgressHandler = @Sendable (ScanProgress) async -> Void

    private struct DirectoryTaskOutput: Sendable {
        let directoryPath: String
        let depth: Int
        let result: Result<BulkDirectoryListing, SpaceGuardError>
    }

    private struct QueuedDirectory: Sendable {
        let anchor: BulkDirectoryAnchor
        let depth: Int
    }

    private let policyObserver: DatalessPolicyGuard.PolicyObserver?
    private let onPauseWaiterRegistered: (@Sendable () -> Void)?

    /// 当前运行状态
    public private(set) var state: ScannerRunState = .idle

    private var cancelRequested = false
    private var pauseRequested = false
    private var finalizing = false
    private var currentGeneration: UInt64 = 0
    private var resumeContinuations: [UUID: (generation: UInt64, continuation: CheckedContinuation<Void, Never>)] = [:]

    /// 创建并发扫盘引擎实例。
    /// - Parameter policyObserver: 可选 TN3150 策略观测回调，用于测试验证同步区间策略切换。
    public init(policyObserver: DatalessPolicyGuard.PolicyObserver? = nil) {
        self.policyObserver = policyObserver
        self.onPauseWaiterRegistered = nil
    }

    internal init(
        policyObserver: DatalessPolicyGuard.PolicyObserver? = nil,
        onPauseWaiterRegistered: (@Sendable () -> Void)?
    ) {
        self.policyObserver = policyObserver
        self.onPauseWaiterRegistered = onPauseWaiterRegistered
    }

    /// 暂停正在进行的扫描（在下一个调度检查点生效）。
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

    /// 取消当前扫描（若处于暂停态会立即唤醒并进入取消收尾流程）。
    public func cancel() {
        guard !finalizing, state == .running || state == .paused else { return }
        cancelRequested = true
        pauseRequested = false
        state = .cancelling
        resumeAllWaiters()
    }

    /// 执行全盘或指定根目录的并发只读扫描。
    public func scan(
        rootURL: URL,
        configuration: BulkScanConfiguration = BulkScanConfiguration(),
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

    /// 对指定子目录执行并发局部重扫（绝不发布污染完整基线的 `DirectorySnapshot`）。
    public func rescanSubtree(
        at subtreeURL: URL,
        configuration: BulkScanConfiguration = BulkScanConfiguration(),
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

    // MARK: - 主执行流程

    private func executeScan(
        rootURL: URL,
        isSubtreeRescan: Bool,
        configuration: BulkScanConfiguration,
        storage: StorageActor?,
        onProgress: ProgressHandler?
    ) async throws -> ScanResult {
        guard state == .idle else {
            throw SpaceGuardError.invalidPath(
                path: rootURL.path,
                reason: "BulkScannerActor is already busy in state '\(state.rawValue)'."
            )
        }

        let rootPath = BulkAttrListReader.canonicalizeRootPath(rootURL.path, policyObserver: policyObserver)
        guard rootPath.hasPrefix("/"), !rootPath.utf8.contains(0) else {
            throw SpaceGuardError.invalidPath(path: rootURL.path, reason: "Scan root must be a valid absolute path.")
        }

        state = .running
        currentGeneration &+= 1
        let generation = currentGeneration
        cancelRequested = false
        pauseRequested = false

        defer {
            state = .idle
            finalizing = false
            cancelRequested = false
            pauseRequested = false
            resumeAllWaiters(for: generation)
        }

        let startedAt = Date()
        let volumeUUID = BulkAttrListReader.volumeUUID(for: rootPath, policyObserver: policyObserver)

        var scanID: Int64?
        if let storage {
            scanID = try await storage.beginScan(
                rootPath: rootPath,
                volumeUUID: volumeUUID,
                startedAt: startedAt
            )
        }

        do {
            var result = try await runConcurrentTraversal(
                scanID: scanID,
                generation: generation,
                rootPath: rootPath,
                isSubtreeRescan: isSubtreeRescan,
                startedAt: startedAt,
                configuration: configuration,
                storage: storage,
                onProgress: onProgress
            )

            if isCancelled(generation: generation), result.status != .cancelled, result.status != .failed {
                result = result.downgradedToCancelled(finishedAt: Date())
            }

            if let storage, let scanID {
                // 扫描器内最后取消点结束；外层 Task 取消仍可在 SQLite 事务发布前使其回滚。
                finalizing = true
                let coverage = result.storageSnapshotCoverage(configuration: configuration.base, volumeUUID: volumeUUID) {
                    BulkAttrListReader.sampleRootMetadata(
                        at: rootPath, observedAt: Date(), policyObserver: policyObserver
                    )
                } readVolumeUUID: {
                    BulkAttrListReader.volumeUUID(for: rootPath, policyObserver: policyObserver)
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

    private func runConcurrentTraversal(
        scanID: Int64?,
        generation: UInt64,
        rootPath: String,
        isSubtreeRescan: Bool,
        startedAt: Date,
        configuration: BulkScanConfiguration,
        storage: StorageActor?,
        onProgress: ProgressHandler?
    ) async throws -> ScanResult {
        var acc = BulkScanAccumulator(
            rootPath: rootPath,
            scanID: scanID,
            startedAt: startedAt,
            batchSize: configuration.base.persistBatchSize,
            isSubtreeRescan: isSubtreeRescan
        )

        switch BulkAttrListReader.sampleRootMetadata(at: rootPath, observedAt: startedAt, policyObserver: policyObserver) {
        case let .failure(error):
            acc.addGap(Self.classifyErrorGap(error, fallbackPath: rootPath))
            return acc.finalizeResult(
                rootVolumeID: nil,
                status: .failed,
                cancelled: false,
                failed: true,
                finishedAt: Date(),
                snapshotMinBytes: configuration.base.snapshotMinAllocatedBytes
            )

        case let .success(rootMeta):
            let rootVolumeID = rootMeta.identity.volumeID
            acc.rootVolumeID = rootVolumeID
            acc.appendEntry(rootMeta, parentPath: nil)

            if rootMeta.fileType != .directory || rootMeta.datalessState == .dataless {
                if rootMeta.fileType == .symbolicLink {
                    acc.addGap(
                        path: rootMeta.path,
                        kind: .symbolicLinkSkipped,
                        permissionState: .accessible,
                        message: "符号链接不跟随递归：\(rootMeta.path)"
                    )
                } else if rootMeta.fileType == .directory && rootMeta.datalessState == .dataless {
                    acc.addGap(
                        path: rootMeta.path,
                        kind: .datalessSkipped,
                        permissionState: .accessible,
                        message: "云占位目录跳过枚举（TN3150）：\(rootMeta.path)"
                    )
                }
                try await acc.flush(force: true, storage: storage)
                let cancelledNow = isCancelled(generation: generation)
                return acc.finalizeResult(
                    rootVolumeID: rootVolumeID,
                    status: cancelledNow ? .cancelled : .completed,
                    cancelled: cancelledNow,
                    failed: false,
                    finishedAt: Date(),
                    snapshotMinBytes: configuration.base.snapshotMinAllocatedBytes
                )
            }

            acc.registerDirectory(path: rootMeta.path, identity: rootMeta.identity)

            let rootAnchor = BulkDirectoryAnchor(
                path: rootMeta.path,
                expectedIdentity: rootMeta.identity,
                expectedRootVolumeID: rootVolumeID,
                followMountPoints: configuration.base.followMountPoints
            )
            var pendingDirs: [QueuedDirectory] = [QueuedDirectory(anchor: rootAnchor, depth: 0)]
            var queueIndex = 0
            var processedDirs = 0
            let maxConcurrency = configuration.maxConcurrentDirectories
            let observer = policyObserver

            let wasCancelled: Bool = try await withThrowingTaskGroup(of: DirectoryTaskOutput.self) { group in
                var inFlight = 0

                // 初始派发根目录任务（深度 0）
                while inFlight < maxConcurrency && queueIndex < pendingDirs.count {
                    if isCancelled(generation: generation) {
                        group.cancelAll()
                        return true
                    }
                    let dir = pendingDirs[queueIndex]
                    queueIndex += 1
                    if let maxDepth = configuration.base.maxDepth, dir.depth >= maxDepth {
                        acc.depthTruncated = true
                        continue
                    }
                    inFlight += 1
                    Self.addDirectoryTask(to: &group, dir: dir, observer: observer)
                }

                while inFlight > 0 {
                    await waitIfPaused(generation: generation)

                    if isCancelled(generation: generation) {
                        group.cancelAll()
                        return true
                    }

                    guard let output = try await group.next() else {
                        break
                    }
                    inFlight -= 1
                    processedDirs += 1

                    if isCancelled(generation: generation) {
                        group.cancelAll()
                        return true
                    }

                    Self.processDirectoryOutput(
                        output,
                        rootVolumeID: rootVolumeID,
                        followMountPoints: configuration.base.followMountPoints,
                        accumulator: &acc,
                        discoveredSubdirectories: &pendingDirs
                    )

                    try await acc.flush(force: false, storage: storage)

                    if processedDirs % configuration.base.yieldIntervalDirectories == 0 {
                        if let onProgress {
                            await onProgress(acc.progressSnapshot(currentPath: output.directoryPath))
                        }
                        await Task.yield()
                    }

                    while inFlight < maxConcurrency && queueIndex < pendingDirs.count {
                        if isCancelled(generation: generation) {
                            group.cancelAll()
                            return true
                        }
                        let dir = pendingDirs[queueIndex]
                        queueIndex += 1
                        if let maxDepth = configuration.base.maxDepth, dir.depth >= maxDepth {
                            acc.depthTruncated = true
                            continue
                        }
                        inFlight += 1
                        Self.addDirectoryTask(to: &group, dir: dir, observer: observer)
                    }

                    if queueIndex > 1024 && queueIndex * 2 >= pendingDirs.count {
                        pendingDirs.removeFirst(queueIndex)
                        queueIndex = 0
                    }
                }

                return false
            }

            try await acc.flush(force: true, storage: storage)

            if wasCancelled || isCancelled(generation: generation) {
                return acc.finalizeResult(
                    rootVolumeID: rootVolumeID,
                    status: .cancelled,
                    cancelled: true,
                    failed: false,
                    finishedAt: Date(),
                    snapshotMinBytes: configuration.base.snapshotMinAllocatedBytes
                )
            }

            if let onProgress {
                await onProgress(acc.progressSnapshot(currentPath: rootPath))
            }

            let cancelledAtEnd = isCancelled(generation: generation)
            return acc.finalizeResult(
                rootVolumeID: rootVolumeID,
                status: cancelledAtEnd ? .cancelled : .completed,
                cancelled: cancelledAtEnd,
                failed: false,
                finishedAt: Date(),
                snapshotMinBytes: configuration.base.snapshotMinAllocatedBytes
            )
        }
    }

    private static func addDirectoryTask(
        to group: inout ThrowingTaskGroup<DirectoryTaskOutput, any Error>,
        dir: QueuedDirectory,
        observer: DatalessPolicyGuard.PolicyObserver?
    ) {
        group.addTask {
            if Task.isCancelled {
                return DirectoryTaskOutput(
                    directoryPath: dir.anchor.path,
                    depth: dir.depth,
                    result: .failure(.systemCallFailed(operation: "getattrlistbulk", path: dir.anchor.path, errnoCode: ECANCELED))
                )
            }
            let listResult = BulkAttrListReader.listDirectory(
                anchor: dir.anchor,
                observedAt: Date(),
                policyObserver: observer
            )
            return DirectoryTaskOutput(
                directoryPath: dir.anchor.path,
                depth: dir.depth,
                result: listResult
            )
        }
    }

    private static func processDirectoryOutput(
        _ output: DirectoryTaskOutput,
        rootVolumeID: UInt64,
        followMountPoints: Bool,
        accumulator acc: inout BulkScanAccumulator,
        discoveredSubdirectories: inout [QueuedDirectory]
    ) {
        switch output.result {
        case let .failure(error):
            acc.addGap(classifyErrorGap(error, fallbackPath: output.directoryPath))

        case let .success(listing):
            // 优先记录单条解码/解析缺口，确保任何条目失败都会阻止发布完整基线快照
            for entryGap in listing.entryGaps {
                acc.addGap(entryGap)
            }

            for child in listing.entries {
                if child.permissionState != .accessible {
                    acc.appendEntry(child, parentPath: output.directoryPath)
                    let kind: ScanBoundaryKind = child.permissionState == .sipProtected
                        ? .sipProtected
                        : (child.permissionState == .volumeUnavailable ? .volumeUnavailable : .permissionDenied)
                    acc.addGap(
                        path: child.path,
                        kind: kind,
                        permissionState: child.permissionState,
                        message: "无法访问条目：\(child.path)"
                    )
                    continue
                }

                if child.fileType == .symbolicLink {
                    acc.appendEntry(child, parentPath: output.directoryPath)
                    acc.addGap(
                        path: child.path,
                        kind: .symbolicLinkSkipped,
                        permissionState: .accessible,
                        message: "符号链接不跟随递归：\(child.path)"
                    )
                    continue
                }

                if child.fileType == .directory && child.datalessState == .dataless {
                    acc.appendEntry(child, parentPath: output.directoryPath)
                    acc.addGap(
                        path: child.path,
                        kind: .datalessSkipped,
                        permissionState: .accessible,
                        message: "云占位目录跳过枚举（TN3150）：\(child.path)"
                    )
                    continue
                }

                if child.fileType == .directory,
                   !followMountPoints,
                   child.identity.volumeID != rootVolumeID {
                    let boundaryEntry = PosixSampledMetadata(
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
                    acc.appendEntry(boundaryEntry, parentPath: output.directoryPath)
                    acc.addGap(
                        path: child.path,
                        kind: .volumeBoundary,
                        permissionState: .volumeUnavailable,
                        message: "默认不跨越卷挂载点：\(child.path)"
                    )
                    continue
                }

                let addedPhysical = acc.appendEntry(child, parentPath: output.directoryPath)
                if child.fileType == .directory {
                    acc.registerDirectory(path: child.path, identity: child.identity)
                    let childAnchor = BulkDirectoryAnchor(
                        path: child.path,
                        expectedIdentity: child.identity,
                        expectedRootVolumeID: rootVolumeID,
                        followMountPoints: followMountPoints
                    )
                    discoveredSubdirectories.append(QueuedDirectory(anchor: childAnchor, depth: output.depth + 1))
                } else if addedPhysical > 0 {
                    acc.propagateBytesToAncestors(from: output.directoryPath, physicalBytes: addedPhysical, fileIncrement: 1)
                } else if child.fileType == .regularFile {
                    acc.propagateBytesToAncestors(from: output.directoryPath, physicalBytes: 0, fileIncrement: 1)
                }
            }
        }
    }

    // MARK: - 暂停与取消控制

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
        guard generation == currentGeneration, pauseRequested, !isCancelled(generation: generation) else {
            continuation.resume()
            return
        }
        resumeContinuations[id] = (generation: generation, continuation: continuation)
        onPauseWaiterRegistered?()
    }

    private func cancelPauseWaiter(id: UUID, generation: UInt64) {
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
            let ids = resumeContinuations.compactMap { $0.value.generation == generation ? $0.key : nil }
            for id in ids {
                resumeContinuations.removeValue(forKey: id)?.continuation.resume()
            }
            return
        }
        let all = resumeContinuations
        resumeContinuations.removeAll()
        for (_, entry) in all {
            entry.continuation.resume()
        }
    }

    // MARK: - 错误归类

    private static func classifyErrorGap(_ error: SpaceGuardError, fallbackPath: String) -> ScanGapRecord {
        switch error {
        case let .permissionDenied(path, errnoCode):
            let sip = LocalPosixFileSystemSampler.isSIPProtectedPath(path)
            return ScanGapRecord(
                path: path,
                kind: sip ? .sipProtected : .permissionDenied,
                permissionState: sip ? .sipProtected : .denied,
                errnoCode: errnoCode,
                message: sip ? "受 SIP 保护路径无法读取" : "权限不足，无法读取目录或文件"
            )
        case let .systemCallFailed(operation, path, errnoCode):
            if operation == "fstat.datalessDirectory" {
                return ScanGapRecord(
                    path: path.isEmpty ? fallbackPath : path,
                    kind: .datalessSkipped,
                    permissionState: .accessible,
                    errnoCode: errnoCode,
                    message: "云占位目录跳过枚举（TN3150）：\(path.isEmpty ? fallbackPath : path)"
                )
            }
            if operation == "fstat.volumeBoundaryMismatch" {
                return ScanGapRecord(
                    path: path.isEmpty ? fallbackPath : path,
                    kind: .volumeBoundary,
                    permissionState: .volumeUnavailable,
                    errnoCode: errnoCode,
                    message: "默认不跨越卷挂载点：\(path.isEmpty ? fallbackPath : path)"
                )
            }
            let volErr = errnoCode == ENXIO || errnoCode == ENODEV || errnoCode == ENOTCONN
            return ScanGapRecord(
                path: path.isEmpty ? fallbackPath : path,
                kind: volErr ? .volumeUnavailable : .ioError,
                permissionState: volErr ? .volumeUnavailable : .unknown,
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
