import Darwin
import Foundation
import Testing
import SpaceGuardCore
import SpaceGuardStorage
@testable import SpaceGuardScanner

@Suite("SpaceGuardScanner Tests")
struct ScannerTests {
    private func makeTempDirectory(prefix: String = "SpaceGuardScannerTests") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let cResolved = realpath(dir.path, nil) {
            defer { free(cResolved) }
            return URL(fileURLWithPath: String(cString: cResolved), isDirectory: true)
        }
        return dir
    }

    @Test("硬链接保留多路径节点但物理占用仅计入一次")
    func hardLinksDeduplicatePhysicalBytes() async throws {
        let root = try makeTempDirectory(prefix: "hardlink")
        defer { try? FileManager.default.removeItem(at: root) }

        let fileA = root.appendingPathComponent("a.bin")
        let fileB = root.appendingPathComponent("b.bin")
        let subDir = root.appendingPathComponent("sub", isDirectory: true)
        try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
        let fileC = subDir.appendingPathComponent("c.bin")

        let payload = Data(repeating: 0xAB, count: 64 * 1024)
        try payload.write(to: fileA)
        try FileManager.default.linkItem(at: fileA, to: fileB)
        try FileManager.default.linkItem(at: fileA, to: fileC)

        let scanner = ScannerActor()
        let result = try await scanner.scan(rootURL: root)

        let fileEntries = result.entries.filter { $0.node.fileType == .regularFile }
        #expect(fileEntries.count == 3)
        #expect(result.hardLinkDuplicateCount == 2)
        #expect(result.coverageScope == .complete)
        #expect(result.status == .completed)

        let singleAllocated = fileEntries[0].node.size.allocatedBytes
        #expect(singleAllocated > 0)
        #expect(result.deduplicatedAllocatedBytes == singleAllocated)
        #expect(result.totalLogicalBytes == Int64(payload.count) * 3)
        #expect(result.estimatedReclaimableBytes == singleAllocated)

        let duplicates = fileEntries.filter { $0.isDuplicateHardLink }
        #expect(duplicates.count == 2)
        for dup in duplicates {
            #expect(dup.node.size.estimatedReclaimableBytes == 0)
        }
    }

    @Test("符号链接不越界且不递归循环目录")
    func symbolicLinksDoNotEscapeOrLoop() async throws {
        let root = try makeTempDirectory(prefix: "symlink-root")
        let outside = try makeTempDirectory(prefix: "symlink-outside")
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: outside)
        }

        let secretFile = outside.appendingPathComponent("outside-secret.txt")
        try Data(repeating: 0x55, count: 8192).write(to: secretFile)

        let escapeLink = root.appendingPathComponent("escape-link")
        try FileManager.default.createSymbolicLink(at: escapeLink, withDestinationURL: outside)

        let loopLink = root.appendingPathComponent("loop-to-root")
        try FileManager.default.createSymbolicLink(at: loopLink, withDestinationURL: root)

        let scanner = ScannerActor()
        let result = try await scanner.scan(rootURL: root)

        #expect(result.symlinkSkippedCount == 2)
        #expect(result.entries.contains { $0.node.path == secretFile.path } == false)
        #expect(result.entries.filter { $0.node.fileType == .symbolicLink }.count == 2)
        #expect(result.gaps.filter { $0.kind == .symbolicLinkSkipped }.count == 2)
        #expect(result.inaccessibleCount == 0)
    }

    @Test("稀疏文件逻辑大小与物理块分配大小严格分离")
    func sparseFileSeparatesLogicalAndAllocatedBytes() async throws {
        let root = try makeTempDirectory(prefix: "sparse")
        defer { try? FileManager.default.removeItem(at: root) }

        let sparseURL = root.appendingPathComponent("sparse.img")
        FileManager.default.createFile(atPath: sparseURL.path, contents: nil)
        let handle = try FileHandle(forWritingTo: sparseURL)
        defer { try? handle.close() }

        // 仅在 8 MiB 偏移处写入 4 KiB，APFS 上应保持极小物理块占用
        let offset: UInt64 = 8 * 1024 * 1024
        try handle.seek(toOffset: offset)
        try handle.write(contentsOf: Data(repeating: 0x7E, count: 4096))
        try handle.close()

        let scanner = ScannerActor()
        let result = try await scanner.scan(rootURL: root)

        let sparseEntry = try #require(result.entries.first { $0.node.path == sparseURL.path })
        #expect(sparseEntry.node.size.logicalBytes == Int64(offset) + 4096)
        #expect(sparseEntry.node.size.allocatedBytes < sparseEntry.node.size.logicalBytes)
        #expect(result.totalLogicalBytes == sparseEntry.node.size.logicalBytes)
        #expect(result.deduplicatedAllocatedBytes == sparseEntry.node.size.allocatedBytes)
    }

    @Test("权限缺口与真实零字节文件严格区分且不伪装 0 B")
    func permissionGapIsRecordedSeparatelyFromZeroByteFiles() async throws {
        let root = try makeTempDirectory(prefix: "perm")
        let lockedDir = root.appendingPathComponent("locked", isDirectory: true)
        defer {
            // 恢复权限以便清理临时目录
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: lockedDir.path)
            try? FileManager.default.removeItem(at: root)
        }

        try FileManager.default.createDirectory(at: lockedDir, withIntermediateDirectories: true)
        let zeroFile = root.appendingPathComponent("empty.txt")
        FileManager.default.createFile(atPath: zeroFile.path, contents: Data())

        // 仅在非 root 用户下 chmod 000 才触发 EACCES
        if geteuid() != 0 {
            try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: lockedDir.path)

            let scanner = ScannerActor()
            let result = try await scanner.scan(rootURL: root)

            #expect(result.zeroByteFileCount == 1)
            #expect(result.inaccessibleCount >= 1)
            #expect(result.coverageScope == .partialWithGaps)
            #expect(result.estimatedReclaimableBytes == nil)
            #expect(result.gaps.contains { $0.path == lockedDir.path && $0.kind == .permissionDenied })
        }
    }

    @Test("TN3150 同步 I/O 区间设置防实体化策略并在结束后恢复")
    func tn3150PolicyIsDisabledDuringSyncIOAndRestoredAfter() async throws {
        let root = try makeTempDirectory(prefix: "tn3150")
        defer { try? FileManager.default.removeItem(at: root) }

        let file = root.appendingPathComponent("doc.txt")
        try Data("hello".utf8).write(to: file)

        let baselinePolicy = try DatalessPolicyGuard.currentThreadMaterializationPolicy()
        let observer = PolicyRecorder()
        let sampler = LocalPosixFileSystemSampler { activePolicy in
            observer.record(activePolicy)
        }

        let scanner = ScannerActor(sampler: sampler)
        let result = try await scanner.scan(rootURL: root)

        let afterPolicy = try DatalessPolicyGuard.currentThreadMaterializationPolicy()
        #expect(result.status == .completed)
        #expect(observer.recordedPolicies.isEmpty == false)
        #expect(observer.recordedPolicies.allSatisfy { $0 == IOPOL_MATERIALIZE_DATALESS_FILES_OFF })
        #expect(afterPolicy == baselinePolicy)
    }

    @Test("注入适配器验证外接卷边界、不可达卷、SF_DATALESS 与 APFS Clone 保守估算")
    func injectedSamplerVerifiesVolumeBoundaryDatalessAndClone() async throws {
        let now = Date()
        let rootPath = "/Volumes/TestRoot"
        let rootID = FileIdentity(volumeID: 100, fileID: 1)

        let datalessFile = PosixSampledMetadata(
            path: "\(rootPath)/cloud.bin",
            name: "cloud.bin",
            identity: FileIdentity(volumeID: 100, fileID: 2),
            fileType: .regularFile,
            logicalBytes: 1_000_000,
            allocatedBytes: 0,
            linkCount: 1,
            timestamps: TimestampSet(firstSeenAt: now),
            flags: UInt64(SF_DATALESS),
            datalessState: .dataless,
            isCloneOrSharedHint: false,
            permissionState: .accessible
        )

        let cloneFile = PosixSampledMetadata(
            path: "\(rootPath)/clone.bin",
            name: "clone.bin",
            identity: FileIdentity(volumeID: 100, fileID: 3),
            fileType: .regularFile,
            logicalBytes: 8192,
            allocatedBytes: 8192,
            linkCount: 1,
            timestamps: TimestampSet(firstSeenAt: now),
            flags: 0,
            datalessState: .local,
            isCloneOrSharedHint: true,
            permissionState: .accessible
        )

        let normalFile = PosixSampledMetadata(
            path: "\(rootPath)/normal.bin",
            name: "normal.bin",
            identity: FileIdentity(volumeID: 100, fileID: 4),
            fileType: .regularFile,
            logicalBytes: 4096,
            allocatedBytes: 4096,
            linkCount: 1,
            timestamps: TimestampSet(firstSeenAt: now),
            flags: 0,
            datalessState: .local,
            isCloneOrSharedHint: false,
            permissionState: .accessible
        )

        let externalMount = PosixSampledMetadata(
            path: "\(rootPath)/ExternalDrive",
            name: "ExternalDrive",
            identity: FileIdentity(volumeID: 200, fileID: 1),
            fileType: .directory,
            logicalBytes: 0,
            allocatedBytes: 0,
            linkCount: 2,
            timestamps: TimestampSet(firstSeenAt: now),
            flags: 0,
            datalessState: .local,
            isCloneOrSharedHint: false,
            permissionState: .accessible
        )

        let unavailableSubdir = PosixSampledMetadata(
            path: "\(rootPath)/OfflineMount",
            name: "OfflineMount",
            identity: FileIdentity(volumeID: 100, fileID: 5),
            fileType: .directory,
            logicalBytes: 0,
            allocatedBytes: 0,
            linkCount: 2,
            timestamps: TimestampSet(firstSeenAt: now),
            flags: 0,
            datalessState: .unknown,
            isCloneOrSharedHint: false,
            permissionState: .accessible
        )

        let rootMeta = PosixSampledMetadata(
            path: rootPath,
            name: "TestRoot",
            identity: rootID,
            fileType: .directory,
            logicalBytes: 0,
            allocatedBytes: 0,
            linkCount: 2,
            timestamps: TimestampSet(firstSeenAt: now),
            flags: 0,
            datalessState: .local,
            isCloneOrSharedHint: false,
            permissionState: .accessible
        )

        let mockSampler = MockFileSystemSampler(
            metadataByPath: [rootPath: rootMeta],
            childrenByPath: [
                rootPath: .success([datalessFile, cloneFile, normalFile, externalMount, unavailableSubdir]),
                unavailableSubdir.path: .failure(.systemCallFailed(operation: "lstat", path: unavailableSubdir.path, errnoCode: ENODEV)),
                externalMount.path: .success([])
            ]
        )

        let scanner = ScannerActor(sampler: mockSampler)
        let result = try await scanner.scan(rootURL: URL(fileURLWithPath: rootPath))

        #expect(result.datalessFileCount == 1)
        #expect(result.volumeBoundaryCount == 1)
        #expect(result.inaccessibleCount == 1)
        #expect(result.coverageScope == .partialWithGaps)
        #expect(result.hasUnknownReclaimableItems == true)
        #expect(result.estimatedReclaimableBytes == nil)
        #expect(result.knownReclaimableBytes == 4096)
        #expect(result.gaps.contains { $0.path == externalMount.path && $0.kind == .volumeBoundary })
        #expect(result.gaps.contains { $0.path == unavailableSubdir.path && $0.kind == .volumeUnavailable })
        #expect(mockSampler.listedPaths.contains(externalMount.path) == false)
    }

    @Test("支持暂停恢复、取消终态、局部重扫覆盖范围与 StorageActor 持久化")
    func pauseResumeCancelRescanAndStoragePersistence() async throws {
        let root = try makeTempDirectory(prefix: "lifecycle")
        let dbDir = try makeTempDirectory(prefix: "scanner-db")
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: dbDir)
        }

        let subA = root.appendingPathComponent("subA", isDirectory: true)
        let subB = root.appendingPathComponent("subB", isDirectory: true)
        try FileManager.default.createDirectory(at: subA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: subB, withIntermediateDirectories: true)

        try Data(repeating: 0x01, count: 4096).write(to: subA.appendingPathComponent("a.dat"))
        try Data(repeating: 0x02, count: 8192).write(to: subB.appendingPathComponent("b.dat"))

        let dbURL = dbDir.appendingPathComponent("spaceguard.sqlite")
        let storage = try StorageActor(databaseURL: dbURL)
        defer { Task { try? await storage.close() } }

        let scanner = ScannerActor()

        // 1. 完整扫描并持久化到 StorageActor
        let fullResult = try await scanner.scan(
            rootURL: root,
            configuration: ScanConfiguration(persistBatchSize: 2),
            storage: storage
        )
        let scanID = try #require(fullResult.scanID)
        let storedScan = try await storage.scan(id: scanID)
        #expect(storedScan?.status == .completed)
        #expect(fullResult.coverageScope == .complete)
        #expect(fullResult.snapshots.isEmpty == false)

        let rootNodes = try await storage.fileNodes(scanID: scanID, parentID: nil)
        #expect(rootNodes.count == 1)
        let childNodes = try await storage.fileNodes(scanID: scanID, parentID: rootNodes[0].id)
        #expect(childNodes.count == 2)

        // 2. 局部重扫输出明确子树覆盖范围
        let subtreeResult = try await scanner.rescanSubtree(at: subA)
        #expect(subtreeResult.coverageScope == .subtreeOnly)
        #expect(subtreeResult.entries.contains { $0.node.path.contains("subB") } == false)

        // 3. 暂停、恢复与取消验证
        let slowSampler = SlowDirectorySampler(delayNanoseconds: 25_000_000)
        let controlledScanner = ScannerActor(sampler: slowSampler)

        let scanTask = Task {
            try await controlledScanner.scan(
                rootURL: root,
                configuration: ScanConfiguration(yieldIntervalDirectories: 1),
                storage: storage
            )
        }

        try await Task.sleep(nanoseconds: 10_000_000)
        await controlledScanner.pause()
        let pausedState = await controlledScanner.state
        #expect(pausedState == .paused || pausedState == .idle)

        await controlledScanner.resume()
        await controlledScanner.cancel()

        let cancelledResult = try await scanTask.value
        #expect(cancelledResult.status == .cancelled)
        #expect(cancelledResult.coverageScope == .partialCancelled)
        if let cancelledScanID = cancelledResult.scanID {
            let storedCancelled = try await storage.scan(id: cancelledScanID)
            #expect(storedCancelled?.status == .cancelled)
        }
    }
}

// MARK: - 测试辅助工具与注入适配器

private final class PolicyRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var policies: [Int32] = []

    var recordedPolicies: [Int32] {
        lock.lock()
        defer { lock.unlock() }
        return policies
    }

    func record(_ policy: Int32) {
        lock.lock()
        policies.append(policy)
        lock.unlock()
    }
}

private final class MockFileSystemSampler: FileSystemSampling, @unchecked Sendable {
    private let metadataByPath: [String: PosixSampledMetadata]
    private let childrenByPath: [String: Result<[PosixSampledMetadata], SpaceGuardError>]
    private let lock = NSLock()
    private var recordedListedPaths: [String] = []

    init(
        metadataByPath: [String: PosixSampledMetadata],
        childrenByPath: [String: Result<[PosixSampledMetadata], SpaceGuardError>]
    ) {
        self.metadataByPath = metadataByPath
        self.childrenByPath = childrenByPath
    }

    var listedPaths: [String] {
        lock.lock()
        defer { lock.unlock() }
        return recordedListedPaths
    }

    func sampleMetadata(at path: String, observedAt: Date) -> Result<PosixSampledMetadata, SpaceGuardError> {
        if let meta = metadataByPath[path] {
            return .success(meta)
        }
        return .failure(.systemCallFailed(operation: "lstat", path: path, errnoCode: ENOENT))
    }

    func listDirectory(at path: String, observedAt: Date) -> Result<[PosixSampledMetadata], SpaceGuardError> {
        lock.lock()
        recordedListedPaths.append(path)
        lock.unlock()
        return childrenByPath[path] ?? .success([])
    }

    func volumeUUID(for path: String) -> UUID? {
        nil
    }
}

private struct SlowDirectorySampler: FileSystemSampling {
    let delayNanoseconds: UInt64
    private let inner = LocalPosixFileSystemSampler()

    func sampleMetadata(at path: String, observedAt: Date) -> Result<PosixSampledMetadata, SpaceGuardError> {
        inner.sampleMetadata(at: path, observedAt: observedAt)
    }

    func listDirectory(at path: String, observedAt: Date) -> Result<[PosixSampledMetadata], SpaceGuardError> {
        usleep(useconds_t(delayNanoseconds / 1000))
        return inner.listDirectory(at: path, observedAt: observedAt)
    }

    func volumeUUID(for path: String) -> UUID? {
        inner.volumeUUID(for: path)
    }
}
