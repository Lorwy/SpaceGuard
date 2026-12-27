import Darwin
import Foundation
import os
import SpaceGuardCore

/// 紧凑的目录级卷快照（仅保留 `1...depth` 层目录占用，不保留普通文件行，内存占用降低约 10–20 倍）。
public struct CompactVolumeSnapshot: Sendable, Equatable, Codable {
    public let volumeUUID: UUID?
    public let rootIdentity: FileIdentity
    public let rootPath: String
    public let depth: Int
    public let startedAt: Date
    public let finishedAt: Date
    public let rootObservedBytes: Int64
    /// 相对路径（`1...depth` 层目录）到物理已分配字节数的映射。
    public let directoryBytes: [String: Int64]
    public let visitedEntries: Int

    public init(
        volumeUUID: UUID?,
        rootIdentity: FileIdentity,
        rootPath: String,
        depth: Int,
        startedAt: Date,
        finishedAt: Date,
        rootObservedBytes: Int64,
        directoryBytes: [String: Int64],
        visitedEntries: Int
    ) {
        self.volumeUUID = volumeUUID
        self.rootIdentity = rootIdentity
        self.rootPath = rootPath
        self.depth = depth
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.rootObservedBytes = rootObservedBytes
        self.directoryBytes = directoryBytes
        self.visitedEntries = visitedEntries
    }
}

/// 局部增量复扫的结果状态。
public enum IncrementalVolumeScanOutcome: Sendable, Equatable {
    /// 局部增量复扫成功，返回已同步祖先净变化的全新紧凑快照以及本次重扫的分支数。
    case updated(snapshot: CompactVolumeSnapshot, rescannedBranchCount: Int)
    /// 无法安全增量更新（例如卷身份变化、非目录根文件变更或热分支过多），需调用方回退整卷重扫。
    case requiresFullRescan
}

/// 目录体积测量的截断或非完整停止原因。
public enum DirectoryMeasurementStopReason: String, Sendable, Equatable, Codable {
    case depthLimitReached
    case entryLimitReached
    case unreadableSubdirectory
    case enumerationError
    case cancelled
}

/// 单次目录物理体积测量结果（明确携带完整度与停止原因，禁止把部分下界误当完整结果）。
public struct DirectoryMeasurement: Sendable, Equatable {
    public let allocatedBytes: Int64
    public let isComplete: Bool
    public let stopReason: DirectoryMeasurementStopReason?
    public let visitedEntries: Int
    public let skippedEntries: Int

    public init(
        allocatedBytes: Int64,
        isComplete: Bool,
        stopReason: DirectoryMeasurementStopReason?,
        visitedEntries: Int,
        skippedEntries: Int
    ) {
        self.allocatedBytes = allocatedBytes
        self.isComplete = isComplete
        self.stopReason = stopReason
        self.visitedEntries = visitedEntries
        self.skippedEntries = skippedEntries
    }
}

/// 基于 Darwin `getattrlistbulk` + 有界多核并发的高速目录体积扫描器：
/// - 单次系统调用批量获取目录内全部条目的类型、inode、flags、硬链接数与物理分配大小，消除逐文件 `fstatat` 开销；
/// - 超过 `maxDepth` 层后不分配任何路径字符串，仅在栈上累加字节并归并至第 `maxDepth` 层祖先目录；
/// - 严格遵循 Apple TN3150 防云占位实体化（`SF_DATALESS`）、`O_NOFOLLOW` 防符号链接越界、同卷边界与硬链接去重。
public enum BurstVolumeScanner {
    /// 单工作线程复用缓冲大小（32 KiB），兼顾批量吞吐与极低常驻内存。
    private static let bufferSize = 32 * 1024
    /// 防止极端目录树栈溢出的递归深度保护上限。
    private static let maxHardRecursionDepth = 48
    /// 单分支硬链接去重表上限（防止极端 pnpm/git 仓库撑爆内存）。
    private static let maxBranchHardlinks = 8_192
    /// 跨分支硬链接汇总表上限。
    private static let maxMergedHardlinks = 16_384

    /// 后台温和限流微让步：根据系统当前负载短暂让出 CPU 时间片，防止扫盘打满整机。
    @inline(__always)
    private static func yieldForGentlePacing(throttled: Bool) {
        guard throttled, !Task.isCancelled else { return }
        let usec = SystemLoadMonitor.shared.sample().recommendedPacingMicroseconds
        if usec > 0 {
            Darwin.usleep(usec)
        }
    }

    /// 高速扫描本地卷根下沉最多 `depth` 层目录的物理占用（默认 2 路低优先级能效核并发，低 CPU 占用）。
    /// - Parameter minTrackedDirectoryBytes: 第 3 层及以下目录纳入 `directoryBytes` 快照的最小字节阈值（默认 `0` 表示全部保留；生产雷达传入 `32_768` 可裁掉 ~70% 微小目录键，大幅降低常驻内存，且不影响父目录与卷根汇总精确度）。
    public static func capture(
        _ target: VolumeScanTarget,
        depth: Int,
        maxConcurrency: Int = 2,
        throttled: Bool = true,
        minTrackedDirectoryBytes: Int64 = 0,
        progress: @escaping @Sendable (Int) -> Void = { _ in }
    ) async throws -> CompactVolumeSnapshot {
        guard VolumeScan.depths.contains(depth) else {
            throw SpaceGuardError.invalidPath(path: "", reason: "Unsupported display depth")
        }
        let startedAt = Date()
        let exclusions = collectPrivateExclusions(for: target)
        let rootDevice = dev_t(bitPattern: UInt32(truncatingIfNeeded: target.rootIdentity.volumeID))

        // 第 1 阶段：快速读取卷根直接子项（普通文件直接累加，一级目录拆分为并发工作单元）
        struct BranchWork: Sendable {
            let relativePath: String
            let fullPath: String
            let expectedInode: UInt64
            let level: Int
        }

        let topPhase: (rootFileBytes: Int64, branches: [BranchWork], rootHardlinks: [UInt64: Int64], visited: Int) =
            try DatalessPolicyGuard.withMaterializationDisabled {
                let rootFD = Darwin.open(target.rootPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
                guard rootFD >= 0 else {
                    throw SpaceGuardError.permissionDenied(path: target.rootPath, errnoCode: errno)
                }
                defer { _ = Darwin.close(rootFD) }

                var rootStat = stat()
                guard Darwin.fstat(rootFD, &rootStat) == 0,
                      VolumeScanTarget.identity(rootStat) == target.rootIdentity else {
                    throw SpaceGuardError.toctouMismatch(path: target.rootPath, reason: "Volume changed")
                }

                let buffer = UnsafeMutableRawBufferPointer.allocate(
                    byteCount: bufferSize,
                    alignment: MemoryLayout<UInt64>.alignment
                )
                defer { buffer.deallocate() }

                var rootBytes: Int64 = 0
                var branches: [BranchWork] = []
                var hardlinks: [UInt64: Int64] = [:]
                var count = 0

                try enumerateBulk(fd: rootFD, buffer: buffer) { entry in
                    count += 1
                    guard entry.device == rootDevice,
                          (entry.flags & UInt32(SF_DATALESS)) == 0 else { return }
                    let childID = FileIdentity(volumeID: target.rootIdentity.volumeID, fileID: entry.fileID)
                    if exclusions.contains(childID) { return }

                    if entry.objType == VREG.rawValue {
                        if entry.linkCount > 1 {
                            hardlinks[entry.fileID] = entry.allocSize
                        } else {
                            rootBytes = saturatingAdd(rootBytes, entry.allocSize)
                        }
                    } else if entry.objType == VDIR.rawValue, let name = entry.decodeName() {
                        let full = target.rootPath == "/" ? "/" + name : target.rootPath + "/" + name
                        branches.append(BranchWork(relativePath: name, fullPath: full, expectedInode: entry.fileID, level: 1))
                    }
                }
                return (rootBytes, branches, hardlinks, count)
            }

        guard !Task.isCancelled else { throw SpaceGuardError.cancelled }

        // 将超大顶层目录（如 Users / Library）再展开一层为独立并行分支，充分吃满多核 Apple Silicon 性能
        var workQueue: [BranchWork] = []
        var expandedParentDirs: [(relativePath: String, directFileBytes: Int64)] = []
        var mergedHardlinks = topPhase.rootHardlinks
        let totalVisited = OSAllocatedUnfairLock(initialState: topPhase.visited)

        try DatalessPolicyGuard.withMaterializationDisabled {
            let buffer = UnsafeMutableRawBufferPointer.allocate(
                byteCount: bufferSize,
                alignment: MemoryLayout<UInt64>.alignment
            )
            defer { buffer.deallocate() }

            for branch in topPhase.branches {
                if depth >= 2, (branch.relativePath == "Users" || branch.relativePath == "Library") {
                    let fd = Darwin.open(branch.fullPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                    guard fd >= 0 else { continue }
                    defer { _ = Darwin.close(fd) }
                    var st = stat()
                    guard Darwin.fstat(fd, &st) == 0,
                          st.st_dev == rootDevice,
                          UInt64(st.st_ino) == branch.expectedInode,
                          (st.st_flags & UInt32(SF_DATALESS)) == 0 else {
                        continue
                    }
                    var directBytes: Int64 = 0
                    var subCount = 0
                    try enumerateBulk(fd: fd, buffer: buffer) { entry in
                        subCount += 1
                        guard entry.device == rootDevice,
                              (entry.flags & UInt32(SF_DATALESS)) == 0 else { return }
                        let childID = FileIdentity(volumeID: target.rootIdentity.volumeID, fileID: entry.fileID)
                        if exclusions.contains(childID) { return }
                        if entry.objType == VREG.rawValue {
                            if entry.linkCount > 1 {
                                mergedHardlinks[entry.fileID] = entry.allocSize
                            } else {
                                directBytes = saturatingAdd(directBytes, entry.allocSize)
                            }
                        } else if entry.objType == VDIR.rawValue, let name = entry.decodeName() {
                            workQueue.append(
                                BranchWork(
                                    relativePath: branch.relativePath + "/" + name,
                                    fullPath: branch.fullPath + "/" + name,
                                    expectedInode: entry.fileID,
                                    level: 2
                                )
                            )
                        }
                    }
                    expandedParentDirs.append((branch.relativePath, directBytes))
                    let deltaCount = subCount
                    totalVisited.withLock { $0 += deltaCount }
                } else {
                    workQueue.append(branch)
                }
            }
        }

        // 第 2 阶段：有界 TaskGroup 并发扫描所有分支，每个 worker 独享复用的 64 KiB 缓冲与本地聚合表（零锁竞争）
        struct BranchResult: Sendable {
            let rootRelativePath: String
            let branchTotalBytes: Int64
            let directoryBytes: [String: Int64]
            let hardlinks: [UInt64: Int64]
        }

        let workerLimit = max(1, min(maxConcurrency, workQueue.count))
        var allDirectoryBytes: [String: Int64] = [:]
        allDirectoryBytes.reserveCapacity(1024)

        for parent in expandedParentDirs where parent.directFileBytes > 0 {
            allDirectoryBytes[parent.relativePath] = parent.directFileBytes
        }

        var rootTotalBytes = topPhase.rootFileBytes

        try await withThrowingTaskGroup(of: BranchResult?.self) { group in
            var nextIndex = 0

            func enqueueNext() {
                guard nextIndex < workQueue.count else { return }
                let item = workQueue[nextIndex]
                nextIndex += 1
                group.addTask(priority: .background) {
                    try Task.checkCancellation()
                    return try autoreleasepool {
                        try DiskIOPolicyGuard.withThrottledDiskIO(enabled: throttled) {
                            try DatalessPolicyGuard.withMaterializationDisabled {
                                let fd = Darwin.open(item.fullPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                                guard fd >= 0 else { return nil }
                                defer { _ = Darwin.close(fd) }
                                var st = stat()
                                guard Darwin.fstat(fd, &st) == 0,
                                      st.st_dev == rootDevice,
                                      UInt64(st.st_ino) == item.expectedInode,
                                      (st.st_flags & UInt32(SF_DATALESS)) == 0 else {
                                    return nil
                                }
                                let walker = BulkBranchWalker(
                                    rootDevice: rootDevice,
                                    rootVolumeID: target.rootIdentity.volumeID,
                                    maxDepth: depth,
                                    exclusions: exclusions,
                                    throttled: throttled,
                                    minTrackedDirectoryBytes: minTrackedDirectoryBytes,
                                    progressCounter: totalVisited,
                                    progressCallback: progress
                                )
                                let bytes = try walker.walkDirectory(
                                    fd: fd,
                                    relativePath: item.relativePath,
                                    level: item.level
                                )
                                return BranchResult(
                                    rootRelativePath: item.relativePath,
                                    branchTotalBytes: bytes,
                                    directoryBytes: walker.directoryBytes,
                                    hardlinks: walker.hardlinks
                                )
                            }
                        }
                    }
                }
            }

            for _ in 0..<workerLimit {
                enqueueNext()
            }

            while let result = try await group.next() {
                enqueueNext()
                guard let result else { continue }
                var branchNetBytes = result.branchTotalBytes
                for (inode, bytes) in result.hardlinks {
                    if mergedHardlinks[inode] != nil {
                        // 跨分支重复硬链接：仅扣减重复计入，避免卷根双计
                        branchNetBytes = max(0, branchNetBytes - bytes)
                    } else if mergedHardlinks.count < maxMergedHardlinks {
                        mergedHardlinks[inode] = bytes
                    }
                }
                rootTotalBytes = saturatingAdd(rootTotalBytes, branchNetBytes)
                for (path, bytes) in result.directoryBytes where bytes > 0 {
                    allDirectoryBytes[path] = saturatingAdd(allDirectoryBytes[path] ?? 0, bytes)
                }
                // 如果是展开自一级目录的二级分支，把二级分支体积向上汇入一级目录
                if let slashIndex = result.rootRelativePath.firstIndex(of: "/") {
                    let topName = String(result.rootRelativePath[..<slashIndex])
                    if branchNetBytes > 0 {
                        allDirectoryBytes[topName] = saturatingAdd(allDirectoryBytes[topName] ?? 0, branchNetBytes)
                    }
                }
            }
        }

        // 仅补记卷根直属文件中首次出现的硬链接（分支内硬链接已在对应分支累加）
        for (_, bytes) in topPhase.rootHardlinks {
            rootTotalBytes = saturatingAdd(rootTotalBytes, bytes)
        }

        let finalVisited = totalVisited.withLock { $0 }
        progress(finalVisited)
        MemoryFootprintRelief.releaseUnusedHeapPages()

        return CompactVolumeSnapshot(
            volumeUUID: target.volumeUUID,
            rootIdentity: target.rootIdentity,
            rootPath: target.rootPath,
            depth: depth,
            startedAt: startedAt,
            finishedAt: Date(),
            rootObservedBytes: rootTotalBytes,
            directoryBytes: allDirectoryBytes,
            visitedEntries: finalVisited
        )
    }

    /// 去除嵌套冗余分支（若祖先已在脏分支集合中，则无需再单独扫描其子目录，防止重复计入）。
    public static func pruneNestedBranches(_ rawBranches: Set<String>, maxDepth: Int) -> [String] {
        let normalized: [String] = rawBranches.compactMap { raw in
            let parts = raw.split(separator: "/", omittingEmptySubsequences: true)
                .map(String.init)
                .filter { $0 != "." && $0 != ".." }
            guard !parts.isEmpty else { return nil }
            let clipped = parts.count > maxDepth ? Array(parts.prefix(maxDepth)) : parts
            return clipped.joined(separator: "/")
        }
        let sorted = Set(normalized).sorted { lhs, rhs in
            let lDepth = lhs.utf8.count(where: { $0 == 47 })
            let rDepth = rhs.utf8.count(where: { $0 == 47 })
            if lDepth != rDepth { return lDepth < rDepth }
            return lhs.utf8.lexicographicallyPrecedes(rhs.utf8)
        }
        var kept: [String] = []
        kept.reserveCapacity(sorted.count)
        for candidate in sorted {
            let isDescendant = kept.contains { ancestor in
                candidate == ancestor || candidate.hasPrefix(ancestor + "/")
            }
            if !isDescendant {
                kept.append(candidate)
            }
        }
        return kept
    }

    /// 对 `FSEvents` 捕获的脏目录分支执行**毫秒级局部增量复扫**：
    /// - 仅使用 `getattrlistbulk` 并发重扫发生改动的 ≤depth 层分支，绝不重扫未改动的磁盘区域；
    /// - 自动把每个分支的新旧差值（`delta`）精确传播到全部祖先目录与卷根总量；
    /// - 若遇到卷身份漂移、脏分支过多（>48）或顶层普通文件变更，自动返回 `.requiresFullRescan` 安全回退整卷扫盘。
    public static func captureIncremental(
        _ target: VolumeScanTarget,
        previous: CompactVolumeSnapshot,
        dirtyBranches: Set<String>,
        maxConcurrency: Int = 2,
        throttled: Bool = true,
        minTrackedDirectoryBytes: Int64 = 0,
        progress: @escaping @Sendable (Int) -> Void = { _ in }
    ) async throws -> IncrementalVolumeScanOutcome {
        let depth = previous.depth
        guard VolumeScan.depths.contains(depth),
              previous.rootIdentity == target.rootIdentity,
              previous.rootPath == target.rootPath else {
            return .requiresFullRescan
        }

        // 向上提升脏分支至最近一个自身拥有精确旧总量的祖先（或一级目录）：
        // 1. 解决新建父链缺失旧基线的问题；
        // 2. 彻底消除深层小目录（< minTrackedDirectoryBytes）因被裁剪不在 directoryBytes 中，
        //    重复增量复扫时把旧大小误当 0 而持续虚增父级与卷根总量的漂移缺陷。
        var promoted = Set<String>()
        for raw in dirtyBranches {
            let parts = raw.split(separator: "/", omittingEmptySubsequences: true)
                .map(String.init)
                .filter { $0 != "." && $0 != ".." }
            guard !parts.isEmpty else { continue }
            var clipped = parts.count > depth ? Array(parts.prefix(depth)) : parts
            while clipped.count > 1 {
                let candidatePath = clipped.joined(separator: "/")
                let parentPath = clipped.dropLast().joined(separator: "/")
                if previous.directoryBytes[candidatePath] != nil {
                    break
                }
                if clipped.count <= 2 && minTrackedDirectoryBytes == 0 && previous.directoryBytes[parentPath] != nil {
                    break
                }
                clipped.removeLast()
            }
            promoted.insert(clipped.joined(separator: "/"))
        }

        let pruned = pruneNestedBranches(promoted, maxDepth: depth)
        guard !pruned.isEmpty, pruned.count <= 48 else {
            return .requiresFullRescan
        }

        let startedAt = Date()
        let rootDevice = dev_t(bitPattern: UInt32(truncatingIfNeeded: target.rootIdentity.volumeID))
        let exclusions = collectPrivateExclusions(for: target)

        // 先核验卷根身份未变
        let rootValid: Bool = (try? DatalessPolicyGuard.withMaterializationDisabled {
            let rootFD = Darwin.open(target.rootPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
            guard rootFD >= 0 else { return false }
            defer { _ = Darwin.close(rootFD) }
            var st = stat()
            return Darwin.fstat(rootFD, &st) == 0 && VolumeScanTarget.identity(st) == target.rootIdentity
        }) ?? false
        guard rootValid else {
            return .requiresFullRescan
        }

        enum SingleBranchOutcome: Sendable {
            case rescanned(branchPath: String, totalBytes: Int64, subdirs: [String: Int64])
            case vanished(branchPath: String)
            case needsFullRescan
        }

        let totalVisited = OSAllocatedUnfairLock(initialState: 0)
        var outcomes: [SingleBranchOutcome] = []
        outcomes.reserveCapacity(pruned.count)

        let workerLimit = max(1, min(maxConcurrency, pruned.count))
        try await withThrowingTaskGroup(of: SingleBranchOutcome.self) { group in
            var nextIndex = 0

            func enqueueNext() {
                guard nextIndex < pruned.count else { return }
                let branchPath = pruned[nextIndex]
                nextIndex += 1
                group.addTask(priority: .background) {
                    try Task.checkCancellation()
                    return try autoreleasepool {
                        try DiskIOPolicyGuard.withThrottledDiskIO(enabled: throttled) {
                            try DatalessPolicyGuard.withMaterializationDisabled {
                                let fullPath = target.rootPath == "/" ? "/" + branchPath : target.rootPath + "/" + branchPath
                                var st = stat()
                                guard Darwin.lstat(fullPath, &st) == 0 else {
                                    if errno == ENOENT {
                                        return .vanished(branchPath: branchPath)
                                    }
                                    return .needsFullRescan
                                }
                                let kind = st.st_mode & S_IFMT
                                if kind == S_IFLNK {
                                    return .vanished(branchPath: branchPath)
                                }
                                guard kind == S_IFDIR else {
                                    // 顶层普通文件发生变更时回退整卷以确保根文件体积精确
                                    return .needsFullRescan
                                }
                                guard st.st_dev == rootDevice, (st.st_flags & UInt32(SF_DATALESS)) == 0 else {
                                    return .vanished(branchPath: branchPath)
                                }
                                let fd = Darwin.open(fullPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                                guard fd >= 0 else {
                                    if errno == ENOENT { return .vanished(branchPath: branchPath) }
                                    return .needsFullRescan
                                }
                                defer { _ = Darwin.close(fd) }

                                let level = 1 + branchPath.utf8.count(where: { $0 == 47 })
                                let walker = BulkBranchWalker(
                                    rootDevice: rootDevice,
                                    rootVolumeID: target.rootIdentity.volumeID,
                                    maxDepth: depth,
                                    exclusions: exclusions,
                                    throttled: throttled,
                                    minTrackedDirectoryBytes: minTrackedDirectoryBytes,
                                    progressCounter: totalVisited,
                                    progressCallback: progress
                                )
                                let branchBytes = try walker.walkDirectory(fd: fd, relativePath: branchPath, level: level)
                                var updatedSubdirs = walker.directoryBytes
                                if branchBytes > 0 && (level <= 2 || branchBytes >= minTrackedDirectoryBytes) {
                                    updatedSubdirs[branchPath] = branchBytes
                                }
                                return .rescanned(branchPath: branchPath, totalBytes: branchBytes, subdirs: updatedSubdirs)
                            }
                        }
                    }
                }
            }

            for _ in 0..<workerLimit {
                enqueueNext()
            }

            while let result = try await group.next() {
                enqueueNext()
                outcomes.append(result)
            }
        }

        if outcomes.contains(where: { if case .needsFullRescan = $0 { return true }; return false }) {
            return .requiresFullRescan
        }

        var updatedDirectories = previous.directoryBytes
        var updatedRootBytes = previous.rootObservedBytes

        for outcome in outcomes {
            switch outcome {
            case let .rescanned(branchPath, newTotal, subdirs):
                let oldTotal = updatedDirectories[branchPath] ?? 0
                let delta = newTotal - oldTotal
                // 清除该分支旧的子目录条目并替换为本次新扫结果
                let prefix = branchPath + "/"
                let staleKeys = updatedDirectories.keys.filter { $0 == branchPath || $0.hasPrefix(prefix) }
                for key in staleKeys {
                    updatedDirectories.removeValue(forKey: key)
                }
                for (path, bytes) in subdirs {
                    updatedDirectories[path] = bytes
                }
                propagateDeltaToAncestors(
                    branchPath: branchPath,
                    delta: delta,
                    directoryBytes: &updatedDirectories,
                    rootBytes: &updatedRootBytes
                )

            case let .vanished(branchPath):
                let oldTotal = updatedDirectories[branchPath] ?? 0
                let delta = -oldTotal
                let prefix = branchPath + "/"
                let staleKeys = updatedDirectories.keys.filter { $0 == branchPath || $0.hasPrefix(prefix) }
                for key in staleKeys {
                    updatedDirectories.removeValue(forKey: key)
                }
                if delta != 0 {
                    propagateDeltaToAncestors(
                        branchPath: branchPath,
                        delta: delta,
                        directoryBytes: &updatedDirectories,
                        rootBytes: &updatedRootBytes
                    )
                }

            case .needsFullRescan:
                return .requiresFullRescan
            }
        }

        let finalVisited = totalVisited.withLock { $0 }
        progress(finalVisited)
        MemoryFootprintRelief.releaseUnusedHeapPages()

        let updatedSnapshot = CompactVolumeSnapshot(
            volumeUUID: previous.volumeUUID,
            rootIdentity: previous.rootIdentity,
            rootPath: previous.rootPath,
            depth: depth,
            startedAt: startedAt,
            finishedAt: Date(),
            rootObservedBytes: max(0, updatedRootBytes),
            directoryBytes: updatedDirectories,
            visitedEntries: finalVisited
        )
        return .updated(snapshot: updatedSnapshot, rescannedBranchCount: pruned.count)
    }

    private static func propagateDeltaToAncestors(
        branchPath: String,
        delta: Int64,
        directoryBytes: inout [String: Int64],
        rootBytes: inout Int64
    ) {
        guard delta != 0 else { return }
        rootBytes = max(0, clampedAdd(rootBytes, delta))
        var current = branchPath
        while let slash = current.lastIndex(of: "/") {
            let parent = String(current[..<slash])
            if let existing = directoryBytes[parent] {
                directoryBytes[parent] = max(0, clampedAdd(existing, delta))
            }
            current = parent
        }
    }

    private static func clampedAdd(_ lhs: Int64, _ rhs: Int64) -> Int64 {
        let (sum, overflow) = lhs.addingReportingOverflow(rhs)
        if overflow {
            return rhs > 0 ? Int64.max : 0
        }
        return sum
    }

    /// 使用复用缓冲 `getattrlistbulk` 高速计算单个目录或文件的物理占用（`st_blocks * 512` / `ATTR_FILE_ALLOCSIZE`）。
    /// 默认启用线程级磁盘 I/O 降权与微让步，避免后台批量算体积打满 CPU。
    public static func fastAllocatedBytes(
        atPath path: String,
        maxDepth: Int = 24,
        maxEntries: Int = 60_000,
        throttled: Bool = true
    ) -> Int64? {
        measureAllocatedBytes(
            atPath: path,
            maxDepth: maxDepth,
            maxEntries: maxEntries,
            throttled: throttled
        )?.allocatedBytes
    }

    /// 高速测量指定路径的物理分配体积，并如实返回完整度与截断/失败原因（杜绝静默返回下界误作完整值）。
    public static func measureAllocatedBytes(
        atPath path: String,
        maxDepth: Int = 24,
        maxEntries: Int = 60_000,
        throttled: Bool = true
    ) -> DirectoryMeasurement? {
        DiskIOPolicyGuard.withThrottledDiskIO(enabled: throttled) {
            try? DatalessPolicyGuard.withMaterializationDisabled {
                var rootStat = stat()
                guard Darwin.lstat(path, &rootStat) == 0 else { return nil }
                guard (rootStat.st_flags & UInt32(SF_DATALESS)) == 0 else { return nil }
                let kind = rootStat.st_mode & S_IFMT
                if kind == S_IFREG {
                    let (bytes, overflow) = Int64(rootStat.st_blocks).multipliedReportingOverflow(by: 512)
                    guard !overflow, bytes >= 0 else { return nil }
                    return DirectoryMeasurement(
                        allocatedBytes: bytes,
                        isComplete: true,
                        stopReason: nil,
                        visitedEntries: 1,
                        skippedEntries: 0
                    )
                }
                guard kind == S_IFDIR else { return nil }

                let rootFD = Darwin.open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard rootFD >= 0 else { return nil }
                defer { _ = Darwin.close(rootFD) }

                let buffer = UnsafeMutableRawBufferPointer.allocate(
                    byteCount: bufferSize,
                    alignment: MemoryLayout<UInt64>.alignment
                )
                defer { buffer.deallocate() }

                var seenHardlinks = Set<UInt64>()
                var visited = 0
                var skipped = 0
                var nextYieldAt = 4096
                var total: Int64 = 0
                var stopReason: DirectoryMeasurementStopReason?
                let device = rootStat.st_dev

                func recordStop(_ reason: DirectoryMeasurementStopReason) {
                    if stopReason == nil {
                        stopReason = reason
                    }
                }

                func walk(fd: Int32, depth: Int) {
                    if Task.isCancelled {
                        recordStop(.cancelled)
                        return
                    }
                    if visited >= maxEntries {
                        recordStop(.entryLimitReached)
                        return
                    }
                    var childNames: [(name: String, expectedInode: UInt64)] = []
                    do {
                        try enumerateBulk(
                            fd: fd,
                            buffer: buffer,
                            shouldStop: {
                                if Task.isCancelled {
                                    recordStop(.cancelled)
                                    return true
                                }
                                if visited >= maxEntries {
                                    recordStop(.entryLimitReached)
                                    return true
                                }
                                return false
                            },
                            onError: { _ in
                                skipped += 1
                                recordStop(.enumerationError)
                            }
                        ) { entry in
                            guard visited < maxEntries else {
                                recordStop(.entryLimitReached)
                                return
                            }
                            visited += 1
                            if throttled && visited >= nextYieldAt {
                                nextYieldAt = visited + 4096
                                yieldForGentlePacing(throttled: true)
                            }
                            guard entry.device == device,
                                  (entry.flags & UInt32(SF_DATALESS)) == 0 else { return }
                            if entry.objType == VREG.rawValue {
                                if entry.linkCount > 1 {
                                    if seenHardlinks.count < maxBranchHardlinks {
                                        guard seenHardlinks.insert(entry.fileID).inserted else { return }
                                    }
                                }
                                total = saturatingAdd(total, entry.allocSize)
                            } else if entry.objType == VDIR.rawValue,
                                      let name = entry.decodeName() {
                                if depth >= maxDepth {
                                    skipped += 1
                                    recordStop(.depthLimitReached)
                                } else if visited >= maxEntries {
                                    skipped += 1
                                    recordStop(.entryLimitReached)
                                } else {
                                    childNames.append((name, entry.fileID))
                                }
                            }
                        }
                    } catch SpaceGuardError.cancelled {
                        recordStop(.cancelled)
                        return
                    } catch {
                        skipped += 1
                        recordStop(.enumerationError)
                        return
                    }

                    for child in childNames {
                        if Task.isCancelled {
                            recordStop(.cancelled)
                            break
                        }
                        if visited >= maxEntries {
                            recordStop(.entryLimitReached)
                            break
                        }
                        let childFD = Darwin.openat(fd, child.name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                        guard childFD >= 0 else {
                            skipped += 1
                            recordStop(.unreadableSubdirectory)
                            continue
                        }
                        defer { _ = Darwin.close(childFD) }
                        var st = stat()
                        guard Darwin.fstat(childFD, &st) == 0 else {
                            skipped += 1
                            recordStop(.unreadableSubdirectory)
                            continue
                        }
                        guard st.st_dev == device,
                              UInt64(st.st_ino) == child.expectedInode,
                              (st.st_flags & UInt32(SF_DATALESS)) == 0 else {
                            continue
                        }
                        walk(fd: childFD, depth: depth + 1)
                    }
                }

                walk(fd: rootFD, depth: 0)
                return DirectoryMeasurement(
                    allocatedBytes: total,
                    isComplete: stopReason == nil,
                    stopReason: stopReason,
                    visitedEntries: visited,
                    skippedEntries: skipped
                )
            }
        }
    }

    // MARK: - 底层 getattrlistbulk 轻量解析（零 Date/Metadata 对象分配，供同模块扫描器复用）

    struct RawBulkEntry {
        let namePtr: UnsafeRawPointer
        let nameLen: Int
        let device: dev_t
        let objType: UInt32
        let flags: UInt32
        let fileID: UInt64
        let modSec: Int
        let modNsec: Int
        let linkCount: UInt32
        let allocSize: Int64
        let logicalSize: Int64?

        func decodeName() -> String? {
            guard nameLen > 0 else { return nil }
            let raw = UnsafeRawBufferPointer(start: namePtr, count: nameLen)
            let count = raw.firstIndex(of: 0) ?? nameLen
            guard count > 0 else { return nil }
            if count == 1 && raw[0] == 46 { return nil } // "."
            if count == 2 && raw[0] == 46 && raw[1] == 46 { return nil } // ".."
            return String(decoding: raw[..<count], as: UTF8.self)
        }
    }

    static func enumerateBulk(
        fd: Int32,
        buffer: UnsafeMutableRawBufferPointer,
        includeModTime: Bool = false,
        includeLogicalSize: Bool = false,
        shouldStop: (() -> Bool)? = nil,
        onError: ((Int32) -> Void)? = nil,
        visitor: (RawBulkEntry) -> Void
    ) throws {
        var attrList = attrlist()
        attrList.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        var common = attrgroup_t(ATTR_CMN_RETURNED_ATTRS)
            | attrgroup_t(ATTR_CMN_NAME)
            | attrgroup_t(ATTR_CMN_DEVID)
            | attrgroup_t(ATTR_CMN_OBJTYPE)
            | attrgroup_t(ATTR_CMN_FLAGS)
            | attrgroup_t(ATTR_CMN_FILEID)
            | attrgroup_t(ATTR_CMN_ERROR)
        if includeModTime {
            common |= attrgroup_t(ATTR_CMN_MODTIME)
        }
        attrList.commonattr = common
        var fileAttrs = attrgroup_t(ATTR_FILE_LINKCOUNT)
            | attrgroup_t(ATTR_FILE_ALLOCSIZE)
        if includeLogicalSize {
            fileAttrs |= attrgroup_t(ATTR_FILE_DATALENGTH)
        }
        attrList.fileattr = fileAttrs

        guard let base = buffer.baseAddress else { return }

        while true {
            guard !Task.isCancelled else { throw SpaceGuardError.cancelled }
            if shouldStop?() == true { return }
            errno = 0
            let count = getattrlistbulk(fd, &attrList, base, buffer.count, 0)
            if count < 0 {
                let code = errno
                if code == ENOTSUP || code == EINVAL {
                    enumerateReaddirFallback(fd: fd, shouldStop: shouldStop, visitor: visitor)
                    return
                }
                onError?(code)
                return
            }
            if count == 0 {
                break
            }

            let rawBuf = UnsafeRawBufferPointer(buffer)
            var offset = 0
            for _ in 0..<Int(count) {
                if shouldStop?() == true { return }
                guard offset + MemoryLayout<UInt32>.size <= rawBuf.count else { break }
                let length = Int(rawBuf.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
                guard length >= MemoryLayout<UInt32>.size, offset + length <= rawBuf.count else { break }
                let entryPtr = base.advanced(by: offset)
                parseMinimalEntry(entryPtr: entryPtr, length: length, fd: fd, visitor: visitor)
                offset += length
            }
        }
    }

    private static func parseMinimalEntry(
        entryPtr: UnsafeRawPointer,
        length: Int,
        fd: Int32,
        visitor: (RawBulkEntry) -> Void
    ) {
        var cursor = MemoryLayout<UInt32>.size
        guard cursor + MemoryLayout<attribute_set_t>.size <= length else { return }
        let returned = entryPtr.loadUnaligned(fromByteOffset: cursor, as: attribute_set_t.self)
        cursor += MemoryLayout<attribute_set_t>.size

        var namePtr = entryPtr
        var nameLen = 0
        if (returned.commonattr & attrgroup_t(ATTR_CMN_NAME)) != 0 {
            let fieldOffset = cursor
            guard cursor + MemoryLayout<attrreference_t>.size <= length else { return }
            let ref = entryPtr.loadUnaligned(fromByteOffset: cursor, as: attrreference_t.self)
            cursor += MemoryLayout<attrreference_t>.size
            let start = fieldOffset + Int(ref.attr_dataoffset)
            let len = Int(ref.attr_length)
            if start >= MemoryLayout<UInt32>.size, len > 0, start + len <= length {
                namePtr = entryPtr.advanced(by: start)
                nameLen = len
            }
        }

        var device: dev_t = 0
        if (returned.commonattr & attrgroup_t(ATTR_CMN_DEVID)) != 0 {
            guard cursor + MemoryLayout<dev_t>.size <= length else { return }
            device = entryPtr.loadUnaligned(fromByteOffset: cursor, as: dev_t.self)
            cursor += MemoryLayout<dev_t>.size
        }

        var objType: UInt32 = 0
        if (returned.commonattr & attrgroup_t(ATTR_CMN_OBJTYPE)) != 0 {
            guard cursor + MemoryLayout<UInt32>.size <= length else { return }
            objType = entryPtr.loadUnaligned(fromByteOffset: cursor, as: UInt32.self)
            cursor += MemoryLayout<UInt32>.size
        }

        var modSec: Int = 0
        var modNsec: Int = 0
        if (returned.commonattr & attrgroup_t(ATTR_CMN_MODTIME)) != 0 {
            guard cursor + MemoryLayout<timespec>.size <= length else { return }
            let ts = entryPtr.loadUnaligned(fromByteOffset: cursor, as: timespec.self)
            modSec = Int(ts.tv_sec)
            modNsec = Int(ts.tv_nsec)
            cursor += MemoryLayout<timespec>.size
        }

        var flags: UInt32 = 0
        if (returned.commonattr & attrgroup_t(ATTR_CMN_FLAGS)) != 0 {
            guard cursor + MemoryLayout<UInt32>.size <= length else { return }
            flags = entryPtr.loadUnaligned(fromByteOffset: cursor, as: UInt32.self)
            cursor += MemoryLayout<UInt32>.size
        }

        var fileID: UInt64 = 0
        if (returned.commonattr & attrgroup_t(ATTR_CMN_FILEID)) != 0 {
            guard cursor + MemoryLayout<UInt64>.size <= length else { return }
            fileID = entryPtr.loadUnaligned(fromByteOffset: cursor, as: UInt64.self)
            cursor += MemoryLayout<UInt64>.size
        }

        if (returned.commonattr & attrgroup_t(ATTR_CMN_ERROR)) != 0 {
            guard cursor + MemoryLayout<UInt32>.size <= length else { return }
            let errVal = entryPtr.loadUnaligned(fromByteOffset: cursor, as: UInt32.self)
            cursor += MemoryLayout<UInt32>.size
            if errVal != 0 { return }
        }

        var linkCount: UInt32 = 1
        if (returned.fileattr & attrgroup_t(ATTR_FILE_LINKCOUNT)) != 0 {
            guard cursor + MemoryLayout<UInt32>.size <= length else { return }
            linkCount = entryPtr.loadUnaligned(fromByteOffset: cursor, as: UInt32.self)
            cursor += MemoryLayout<UInt32>.size
        }

        var allocSize: Int64 = 0
        var logicalSize: Int64?
        if (returned.fileattr & attrgroup_t(ATTR_FILE_ALLOCSIZE)) != 0 {
            guard cursor + MemoryLayout<Int64>.size <= length else { return }
            allocSize = max(0, entryPtr.loadUnaligned(fromByteOffset: cursor, as: Int64.self))
            cursor += MemoryLayout<Int64>.size
        } else if objType == VREG.rawValue, nameLen > 0 {
            // 极少数文件系统未返回 ATTR_FILE_ALLOCSIZE 时同步回退 fstatat
            let raw = UnsafeRawBufferPointer(start: namePtr, count: nameLen)
            let cLen = raw.firstIndex(of: 0) ?? nameLen
            if cLen > 0 {
                let name = String(decoding: raw[..<cLen], as: UTF8.self)
                var st = stat()
                if Darwin.fstatat(fd, name, &st, AT_SYMLINK_NOFOLLOW) == 0 {
                    let (bytes, overflow) = Int64(st.st_blocks).multipliedReportingOverflow(by: 512)
                    allocSize = overflow ? 0 : max(0, bytes)
                    logicalSize = max(0, Int64(st.st_size))
                    linkCount = UInt32(st.st_nlink)
                    modSec = Int(st.st_mtimespec.tv_sec)
                    modNsec = Int(st.st_mtimespec.tv_nsec)
                }
            }
        }

        if (returned.fileattr & attrgroup_t(ATTR_FILE_DATALENGTH)) != 0 {
            guard cursor + MemoryLayout<Int64>.size <= length else { return }
            logicalSize = max(0, entryPtr.loadUnaligned(fromByteOffset: cursor, as: Int64.self))
            cursor += MemoryLayout<Int64>.size
        }

        visitor(
            RawBulkEntry(
                namePtr: namePtr,
                nameLen: nameLen,
                device: device,
                objType: objType,
                flags: flags,
                fileID: fileID,
                modSec: modSec,
                modNsec: modNsec,
                linkCount: linkCount,
                allocSize: allocSize,
                logicalSize: logicalSize
            )
        )
    }

    private static func enumerateReaddirFallback(
        fd: Int32,
        shouldStop: (() -> Bool)? = nil,
        visitor: (RawBulkEntry) -> Void
    ) {
        let copy = Darwin.dup(fd)
        guard copy >= 0 else { return }
        guard let stream = Darwin.fdopendir(copy) else {
            _ = Darwin.close(copy)
            return
        }
        defer { _ = Darwin.closedir(stream) }

        while !Task.isCancelled {
            if shouldStop?() == true { break }
            errno = 0
            guard let entry = Darwin.readdir(stream) else { break }
            let len = Int(entry.pointee.d_namlen)
            let name = withUnsafeBytes(of: &entry.pointee.d_name) {
                String(decoding: $0.prefix(len), as: UTF8.self)
            }
            if name == "." || name == ".." { continue }
            var st = stat()
            guard Darwin.fstatat(fd, name, &st, AT_SYMLINK_NOFOLLOW) == 0 else { continue }
            let objType: UInt32
            switch st.st_mode & S_IFMT {
            case S_IFREG: objType = VREG.rawValue
            case S_IFDIR: objType = VDIR.rawValue
            default: continue
            }
            let (bytes, overflow) = Int64(st.st_blocks).multipliedReportingOverflow(by: 512)
            name.withCString { cStr in
                visitor(
                    RawBulkEntry(
                        namePtr: UnsafeRawPointer(cStr),
                        nameLen: name.utf8.count,
                        device: st.st_dev,
                        objType: objType,
                        flags: st.st_flags,
                        fileID: UInt64(st.st_ino),
                        modSec: Int(st.st_mtimespec.tv_sec),
                        modNsec: Int(st.st_mtimespec.tv_nsec),
                        linkCount: UInt32(st.st_nlink),
                        allocSize: overflow ? 0 : max(0, bytes),
                        logicalSize: max(0, Int64(st.st_size))
                    )
                )
            }
        }
    }

    private final class BulkBranchWalker {
        let rootDevice: dev_t
        let rootVolumeID: UInt64
        let maxDepth: Int
        let exclusions: Set<FileIdentity>
        let throttled: Bool
        let minTrackedDirectoryBytes: Int64
        let progressCounter: OSAllocatedUnfairLock<Int>
        let progressCallback: @Sendable (Int) -> Void

        var directoryBytes: [String: Int64] = [:]
        var hardlinks: [UInt64: Int64] = [:]
        private var localVisited = 0
        private var pacingCounter = 0
        private let buffer: UnsafeMutableRawBufferPointer

        init(
            rootDevice: dev_t,
            rootVolumeID: UInt64,
            maxDepth: Int,
            exclusions: Set<FileIdentity>,
            throttled: Bool,
            minTrackedDirectoryBytes: Int64,
            progressCounter: OSAllocatedUnfairLock<Int>,
            progressCallback: @escaping @Sendable (Int) -> Void
        ) {
            self.rootDevice = rootDevice
            self.rootVolumeID = rootVolumeID
            self.maxDepth = maxDepth
            self.exclusions = exclusions
            self.throttled = throttled
            self.minTrackedDirectoryBytes = max(0, minTrackedDirectoryBytes)
            self.progressCounter = progressCounter
            self.progressCallback = progressCallback
            self.buffer = UnsafeMutableRawBufferPointer.allocate(
                byteCount: BurstVolumeScanner.bufferSize,
                alignment: MemoryLayout<UInt64>.alignment
            )
        }

        deinit {
            buffer.deallocate()
        }

        func walkDirectory(fd: Int32, relativePath: String?, level: Int) throws -> Int64 {
            guard level <= BurstVolumeScanner.maxHardRecursionDepth else { return 0 }
            var directBytes: Int64 = 0
            var subdirs: [(name: String, expectedInode: UInt64)] = []

            try BurstVolumeScanner.enumerateBulk(fd: fd, buffer: buffer) { entry in
                localVisited += 1
                pacingCounter += 1
                if throttled && pacingCounter >= 4096 {
                    pacingCounter = 0
                    BurstVolumeScanner.yieldForGentlePacing(throttled: true)
                }
                if localVisited >= 8192 {
                    let count = localVisited
                    localVisited = 0
                    let global = progressCounter.withLock { state -> Int in
                        state += count
                        return state
                    }
                    progressCallback(global)
                }
                guard entry.device == rootDevice,
                      (entry.flags & UInt32(SF_DATALESS)) == 0 else { return }
                let childID = FileIdentity(volumeID: rootVolumeID, fileID: entry.fileID)
                if exclusions.contains(childID) { return }

                if entry.objType == VREG.rawValue {
                    if entry.linkCount > 1 {
                        if hardlinks[entry.fileID] == nil {
                            if hardlinks.count < BurstVolumeScanner.maxBranchHardlinks {
                                hardlinks[entry.fileID] = entry.allocSize
                            }
                            directBytes = BurstVolumeScanner.saturatingAdd(directBytes, entry.allocSize)
                        }
                    } else {
                        directBytes = BurstVolumeScanner.saturatingAdd(directBytes, entry.allocSize)
                    }
                } else if entry.objType == VDIR.rawValue,
                          level < BurstVolumeScanner.maxHardRecursionDepth,
                          let name = entry.decodeName() {
                    subdirs.append((name, entry.fileID))
                }
            }

            var totalBytes = directBytes
            let nextLevel = level + 1
            for sub in subdirs {
                guard !Task.isCancelled else { throw SpaceGuardError.cancelled }
                let childFD = Darwin.openat(fd, sub.name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard childFD >= 0 else { continue }
                defer { _ = Darwin.close(childFD) }
                var st = stat()
                guard Darwin.fstat(childFD, &st) == 0,
                      st.st_dev == rootDevice,
                      UInt64(st.st_ino) == sub.expectedInode,
                      (st.st_flags & UInt32(SF_DATALESS)) == 0 else {
                    continue
                }
                // 超过 maxDepth 层不再拼接相对路径 String，零字符串分配，直接把子目录体积汇总到祖先！
                let childPath: String?
                if nextLevel <= maxDepth, let parentPath = relativePath {
                    childPath = parentPath + "/" + sub.name
                } else {
                    childPath = nil
                }
                let subBytes = try walkDirectory(fd: childFD, relativePath: childPath, level: nextLevel)
                totalBytes = BurstVolumeScanner.saturatingAdd(totalBytes, subBytes)
            }

            // 仅存储非空且达到追踪阈值的目录（1–2 层始终保留，3 层及以下跳过极小目录），大幅缩减快照字典常驻内存
            if let relativePath, level <= maxDepth, totalBytes > 0,
               (level <= 2 || totalBytes >= minTrackedDirectoryBytes) {
                directoryBytes[relativePath] = totalBytes
            }
            if localVisited > 0, level <= 2 {
                let count = localVisited
                localVisited = 0
                let global = progressCounter.withLock { state -> Int in
                    state += count
                    return state
                }
                progressCallback(global)
            }
            return totalBytes
        }
    }

    private static func collectPrivateExclusions(for target: VolumeScanTarget) -> Set<FileIdentity> {
        var result = Set<FileIdentity>()
        guard target.rootPath == VolumeScanTarget.startupData,
              let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return result
        }
        for name in ["SpaceGuard", "SpaceGuard-GrowthHistory", "SpaceGuard-DiskDepthHistory"] {
            let path = support.appendingPathComponent(name, isDirectory: true).path
            let fd = Darwin.open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
            if fd >= 0 {
                var info = stat()
                if Darwin.fstat(fd, &info) == 0 {
                    result.insert(VolumeScanTarget.identity(info))
                }
                _ = Darwin.close(fd)
            }
        }
        return result
    }

    private static func saturatingAdd(_ lhs: Int64, _ rhs: Int64) -> Int64 {
        guard rhs > 0 else { return lhs }
        let (sum, overflow) = lhs.addingReportingOverflow(rhs)
        return overflow ? Int64.max : sum
    }
}
