import Darwin
import Foundation
import os
import SpaceGuardCore

/// 紧凑的目录级卷快照（仅保留 `1...depth` 层目录占用，不保留普通文件行，内存占用降低约 10–20 倍）。
public struct CompactVolumeSnapshot: Sendable, Equatable {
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

/// 基于 Darwin `getattrlistbulk` + 有界多核并发的高速目录体积扫描器：
/// - 单次系统调用批量获取目录内全部条目的类型、inode、flags、硬链接数与物理分配大小，消除逐文件 `fstatat` 开销；
/// - 超过 `maxDepth` 层后不分配任何路径字符串，仅在栈上累加字节并归并至第 `maxDepth` 层祖先目录；
/// - 严格遵循 Apple TN3150 防云占位实体化（`SF_DATALESS`）、`O_NOFOLLOW` 防符号链接越界、同卷边界与硬链接去重。
public enum BurstVolumeScanner {
    /// 单工作线程复用缓冲大小（64 KiB），避免深目录递归反复 malloc/free。
    private static let bufferSize = 64 * 1024
    /// 防止极端目录树栈溢出的递归深度保护上限。
    private static let maxHardRecursionDepth = 48

    /// 高速扫描本地卷根下沉最多 `depth` 层目录的物理占用（并发扫描一级/二级子目录分支）。
    public static func capture(
        _ target: VolumeScanTarget,
        depth: Int,
        maxConcurrency: Int = min(6, max(2, ProcessInfo.processInfo.activeProcessorCount)),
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
        allDirectoryBytes.reserveCapacity(4096)

        for parent in expandedParentDirs {
            allDirectoryBytes[parent.relativePath] = parent.directFileBytes
        }

        var rootTotalBytes = topPhase.rootFileBytes

        try await withThrowingTaskGroup(of: BranchResult?.self) { group in
            var nextIndex = 0

            func enqueueNext() {
                guard nextIndex < workQueue.count else { return }
                let item = workQueue[nextIndex]
                nextIndex += 1
                group.addTask {
                    try Task.checkCancellation()
                    return try DatalessPolicyGuard.withMaterializationDisabled {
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

            for _ in 0..<workerLimit {
                enqueueNext()
            }

            while let result = try await group.next() {
                enqueueNext()
                guard let result else { continue }
                rootTotalBytes = saturatingAdd(rootTotalBytes, result.branchTotalBytes)
                for (path, bytes) in result.directoryBytes {
                    allDirectoryBytes[path] = saturatingAdd(allDirectoryBytes[path] ?? 0, bytes)
                }
                for (inode, bytes) in result.hardlinks {
                    if mergedHardlinks[inode] == nil {
                        mergedHardlinks[inode] = bytes
                    }
                }
                // 如果是展开自一级目录的二级分支，把二级分支体积向上汇入一级目录
                if let slashIndex = result.rootRelativePath.firstIndex(of: "/") {
                    let topName = String(result.rootRelativePath[..<slashIndex])
                    if allDirectoryBytes[topName] != nil {
                        allDirectoryBytes[topName] = saturatingAdd(allDirectoryBytes[topName] ?? 0, result.branchTotalBytes)
                    }
                }
            }
        }

        // 将去重后的跨文件硬链接字节计入卷根总量
        for (_, bytes) in mergedHardlinks {
            rootTotalBytes = saturatingAdd(rootTotalBytes, bytes)
        }

        let finalVisited = totalVisited.withLock { $0 }
        progress(finalVisited)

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

    /// 使用复用缓冲 `getattrlistbulk` 高速计算单个目录或文件的物理占用（`st_blocks * 512` / `ATTR_FILE_ALLOCSIZE`）。
    /// 相比 `readdir + fstatat` 在含数万文件的应用包或缓存目录上提速 5–10 倍。
    public static func fastAllocatedBytes(
        atPath path: String,
        maxDepth: Int = 24,
        maxEntries: Int = 60_000
    ) -> Int64? {
        try? DatalessPolicyGuard.withMaterializationDisabled {
            var rootStat = stat()
            guard Darwin.lstat(path, &rootStat) == 0 else { return nil }
            guard (rootStat.st_flags & UInt32(SF_DATALESS)) == 0 else { return nil }
            let kind = rootStat.st_mode & S_IFMT
            if kind == S_IFREG {
                let (bytes, overflow) = Int64(rootStat.st_blocks).multipliedReportingOverflow(by: 512)
                return overflow || bytes < 0 ? nil : bytes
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
            var total: Int64 = 0
            let device = rootStat.st_dev

            func walk(fd: Int32, depth: Int) {
                guard !Task.isCancelled, depth <= maxDepth, visited < maxEntries else { return }
                var childNames: [(name: String, expectedInode: UInt64)] = []
                do {
                    try enumerateBulk(fd: fd, buffer: buffer) { entry in
                        visited += 1
                        guard entry.device == device,
                              (entry.flags & UInt32(SF_DATALESS)) == 0 else { return }
                        if entry.objType == VREG.rawValue {
                            if entry.linkCount > 1 {
                                guard seenHardlinks.insert(entry.fileID).inserted else { return }
                            }
                            total = saturatingAdd(total, entry.allocSize)
                        } else if entry.objType == VDIR.rawValue,
                                  depth < maxDepth,
                                  visited < maxEntries,
                                  let name = entry.decodeName() {
                            childNames.append((name, entry.fileID))
                        }
                    }
                } catch {
                    return
                }

                for child in childNames {
                    guard !Task.isCancelled, visited < maxEntries else { break }
                    let childFD = Darwin.openat(fd, child.name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                    guard childFD >= 0 else { continue }
                    defer { _ = Darwin.close(childFD) }
                    var st = stat()
                    guard Darwin.fstat(childFD, &st) == 0,
                          st.st_dev == device,
                          UInt64(st.st_ino) == child.expectedInode,
                          (st.st_flags & UInt32(SF_DATALESS)) == 0 else {
                        continue
                    }
                    walk(fd: childFD, depth: depth + 1)
                }
            }

            walk(fd: rootFD, depth: 0)
            return total
        }
    }

    // MARK: - 底层 getattrlistbulk 轻量解析（零 Date/Metadata 对象分配）

    private struct RawBulkEntry {
        let namePtr: UnsafeRawPointer
        let nameLen: Int
        let device: dev_t
        let objType: UInt32
        let flags: UInt32
        let fileID: UInt64
        let linkCount: UInt32
        let allocSize: Int64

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

    private static func enumerateBulk(
        fd: Int32,
        buffer: UnsafeMutableRawBufferPointer,
        visitor: (RawBulkEntry) -> Void
    ) throws {
        var attrList = attrlist()
        attrList.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        attrList.commonattr = attrgroup_t(ATTR_CMN_RETURNED_ATTRS)
            | attrgroup_t(ATTR_CMN_NAME)
            | attrgroup_t(ATTR_CMN_DEVID)
            | attrgroup_t(ATTR_CMN_OBJTYPE)
            | attrgroup_t(ATTR_CMN_FLAGS)
            | attrgroup_t(ATTR_CMN_FILEID)
            | attrgroup_t(ATTR_CMN_ERROR)
        attrList.fileattr = attrgroup_t(ATTR_FILE_LINKCOUNT)
            | attrgroup_t(ATTR_FILE_ALLOCSIZE)

        guard let base = buffer.baseAddress else { return }

        while true {
            guard !Task.isCancelled else { throw SpaceGuardError.cancelled }
            errno = 0
            let count = getattrlistbulk(fd, &attrList, base, buffer.count, 0)
            if count < 0 {
                let code = errno
                if code == ENOTSUP || code == EINVAL {
                    enumerateReaddirFallback(fd: fd, visitor: visitor)
                    return
                }
                return
            }
            if count == 0 {
                break
            }

            let rawBuf = UnsafeRawBufferPointer(buffer)
            var offset = 0
            for _ in 0..<Int(count) {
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
                    linkCount = UInt32(st.st_nlink)
                }
            }
        }

        visitor(
            RawBulkEntry(
                namePtr: namePtr,
                nameLen: nameLen,
                device: device,
                objType: objType,
                flags: flags,
                fileID: fileID,
                linkCount: linkCount,
                allocSize: allocSize
            )
        )
    }

    private static func enumerateReaddirFallback(fd: Int32, visitor: (RawBulkEntry) -> Void) {
        let copy = Darwin.dup(fd)
        guard copy >= 0 else { return }
        guard let stream = Darwin.fdopendir(copy) else {
            _ = Darwin.close(copy)
            return
        }
        defer { _ = Darwin.closedir(stream) }

        while !Task.isCancelled {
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
                        linkCount: UInt32(st.st_nlink),
                        allocSize: overflow ? 0 : max(0, bytes)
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
        let progressCounter: OSAllocatedUnfairLock<Int>
        let progressCallback: @Sendable (Int) -> Void

        var directoryBytes: [String: Int64] = [:]
        var hardlinks: [UInt64: Int64] = [:]
        private var localVisited = 0
        private let buffer: UnsafeMutableRawBufferPointer

        init(
            rootDevice: dev_t,
            rootVolumeID: UInt64,
            maxDepth: Int,
            exclusions: Set<FileIdentity>,
            progressCounter: OSAllocatedUnfairLock<Int>,
            progressCallback: @escaping @Sendable (Int) -> Void
        ) {
            self.rootDevice = rootDevice
            self.rootVolumeID = rootVolumeID
            self.maxDepth = maxDepth
            self.exclusions = exclusions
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
                            hardlinks[entry.fileID] = entry.allocSize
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

            if let relativePath, level <= maxDepth {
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
        for name in ["SpaceGuard-GrowthHistory", "SpaceGuard-DiskDepthHistory"] {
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
