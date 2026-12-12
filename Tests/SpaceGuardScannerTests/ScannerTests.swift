import Darwin
import Foundation
import Testing
import SpaceGuardCore
@testable import SpaceGuardStorage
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

    @Test("硬链接保留多路径节点、物理占用仅计一次且保守置未知可释放")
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
        #expect(result.isBaselineSnapshotEligible == true)
        #expect(result.status == .completed)

        let singleAllocated = fileEntries[0].node.size.allocatedBytes
        #expect(singleAllocated > 0)
        #expect(result.deduplicatedAllocatedBytes == singleAllocated)
        #expect(result.totalLogicalBytes == Int64(payload.count) * 3)

        // 因 st_nlink > 1（扫描范围外仍可能存在硬链接），可释放量保守置为 nil
        #expect(result.hasUnknownReclaimableItems == true)
        #expect(result.estimatedReclaimableBytes == nil)
        for entry in fileEntries {
            #expect(entry.linkCount == 3)
            #expect(entry.node.size.estimatedReclaimableBytes == nil)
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

        // 在 64 MiB 偏移处写入 1 字节，构造大空洞稀疏文件
        let offset: UInt64 = 64 * 1024 * 1024
        try handle.seek(toOffset: offset)
        try handle.write(contentsOf: Data([0x7E]))
        try handle.close()

        var statBuf = stat()
        #expect(lstat(sparseURL.path, &statBuf) == 0)
        let actualLogical = Int64(statBuf.st_size)
        let actualAllocated = Int64(statBuf.st_blocks) * 512

        if actualAllocated < actualLogical {
            let scanner = ScannerActor()
            let result = try await scanner.scan(rootURL: root)
            let sparseEntry = try #require(result.entries.first { $0.node.path == sparseURL.path })
            #expect(sparseEntry.node.size.logicalBytes == actualLogical)
            #expect(sparseEntry.node.size.allocatedBytes == actualAllocated)
            #expect(sparseEntry.node.size.allocatedBytes < sparseEntry.node.size.logicalBytes)
            #expect(result.totalLogicalBytes == actualLogical)
            #expect(result.deduplicatedAllocatedBytes == actualAllocated)
        } else {
            // 若当前运行文件系统未产生稀疏空洞，则使用注入采样器验证逻辑与分配大小分离核算
            let now = Date()
            let syntheticRoot = "/Volumes/SparseTest"
            let mockSampler = MockFileSystemSampler(
                metadataByPath: [
                    syntheticRoot: makeMockMetadata(
                        path: syntheticRoot,
                        name: "SparseTest",
                        identity: FileIdentity(volumeID: 99, fileID: 1),
                        fileType: .directory,
                        linkCount: 2,
                        now: now
                    )
                ],
                childrenByPath: [
                    syntheticRoot: .success([
                        makeMockMetadata(
                            path: "\(syntheticRoot)/sparse.img",
                            name: "sparse.img",
                            identity: FileIdentity(volumeID: 99, fileID: 2),
                            fileType: .regularFile,
                            logicalBytes: 64 * 1024 * 1024 + 1,
                            allocatedBytes: 4096,
                            now: now
                        )
                    ])
                ]
            )
            let scanner = ScannerActor(sampler: mockSampler)
            let result = try await scanner.scan(rootURL: URL(fileURLWithPath: syntheticRoot))
            let sparseEntry = try #require(result.entries.first { $0.node.name == "sparse.img" })
            #expect(sparseEntry.node.size.logicalBytes == 64 * 1024 * 1024 + 1)
            #expect(sparseEntry.node.size.allocatedBytes == 4096)
            #expect(result.totalLogicalBytes == 64 * 1024 * 1024 + 1)
            #expect(result.deduplicatedAllocatedBytes == 4096)
        }
    }

    @Test("权限缺口与真实零字节文件严格区分且不伪装 0 B")
    func permissionGapIsRecordedSeparatelyFromZeroByteFiles() async throws {
        let root = try makeTempDirectory(prefix: "perm")
        let lockedDir = root.appendingPathComponent("locked", isDirectory: true)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: lockedDir.path)
            try? FileManager.default.removeItem(at: root)
        }

        try FileManager.default.createDirectory(at: lockedDir, withIntermediateDirectories: true)
        let zeroFile = root.appendingPathComponent("empty.txt")
        FileManager.default.createFile(atPath: zeroFile.path, contents: Data())

        if geteuid() != 0 {
            try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: lockedDir.path)

            let scanner = ScannerActor()
            let result = try await scanner.scan(rootURL: root)

            #expect(result.zeroByteFileCount == 1)
            #expect(result.inaccessibleCount >= 1)
            #expect(result.coverageScope == .partialWithGaps)
            #expect(result.coverageScope.isComplete == false)
            #expect(result.isBaselineSnapshotEligible == false)
            #expect(result.snapshots.isEmpty)
            #expect(result.estimatedReclaimableBytes == nil)
            #expect(result.gaps.contains { $0.path == lockedDir.path && $0.kind == .permissionDenied })
        }
    }

    @Test("TN3150 同步 I/O 区间（含初始化路径解析）禁用实体化并在结束后恢复")
    func tn3150PolicyIsDisabledDuringSyncIOAndRestoredAfter() async throws {
        let root = try makeTempDirectory(prefix: "tn3150")
        defer { try? FileManager.default.removeItem(at: root) }

        let file = root.appendingPathComponent("doc.txt")
        try Data("hello".utf8).write(to: file)

        let baselinePolicy = try DatalessPolicyGuard.currentThreadMaterializationPolicy()
        let observer = PolicyRecorder()
        let sampler = LocalPosixFileSystemSampler(policyObserver: { activePolicy in
            observer.record(activePolicy)
        })

        // 验证初始化路径解析也在 TN3150 护栏内执行
        _ = sampler.canonicalizeRootPath(root.path)
        let afterCanonicalizeCount = observer.recordedPolicies.count
        #expect(afterCanonicalizeCount >= 1)

        let scanner = ScannerActor(sampler: sampler)
        let result = try await scanner.scan(rootURL: root)

        let afterPolicy = try DatalessPolicyGuard.currentThreadMaterializationPolicy()
        #expect(result.status == .completed)
        #expect(observer.recordedPolicies.count > afterCanonicalizeCount)
        #expect(observer.recordedPolicies.allSatisfy { $0 == IOPOL_MATERIALIZE_DATALESS_FILES_OFF })
        #expect(afterPolicy == baselinePolicy)
    }

    @Test("FSOPT_ATTR_CMN_EXTENDED 正常独占/Clone 与查询失败保守未知")
    func extendedFlagsDetectorCoversExclusiveCloneAndFailure() async throws {
        let root = try makeTempDirectory(prefix: "clone-flags")
        defer { try? FileManager.default.removeItem(at: root) }

        let localFile = root.appendingPathComponent("exclusive.bin")
        try Data(repeating: 0x33, count: 8192).write(to: localFile)

        // 真实调用 getattrlist(..., FSOPT_NOFOLLOW | FSOPT_ATTR_CMN_EXTENDED)
        let realStatus = LocalPosixFileSystemSampler.detectSharedBlocksNoFollow(at: localFile.path)
        #expect(realStatus == .exclusive || realStatus == .sharedClone)

        // 查询不存在路径必然失败，必须返回 .unknown 而非 .exclusive
        let failedStatus = LocalPosixFileSystemSampler.detectSharedBlocksNoFollow(at: root.appendingPathComponent("missing.bin").path)
        #expect(failedStatus == .unknown)

        // 模拟 getattrlist 查询失败：可释放量必须保守置 nil
        let unknownSampler = LocalPosixFileSystemSampler(extendedFlagsDetector: { _ in .unknown })
        let unknownResult = try await ScannerActor(sampler: unknownSampler).scan(rootURL: root)
        #expect(unknownResult.hasUnknownReclaimableItems == true)
        #expect(unknownResult.estimatedReclaimableBytes == nil)

        // 模拟正常独占返回：无硬链接且独占时可估算可释放量
        let exclusiveSampler = LocalPosixFileSystemSampler(extendedFlagsDetector: { _ in .exclusive })
        let exclusiveResult = try await ScannerActor(sampler: exclusiveSampler).scan(rootURL: root)
        #expect(exclusiveResult.hasUnknownReclaimableItems == false)
        #expect(exclusiveResult.estimatedReclaimableBytes == exclusiveResult.deduplicatedAllocatedBytes)
    }

    @Test("云占位目录跳过枚举、外接卷边界、不可达卷与 Clone 保守估算")
    func injectedSamplerVerifiesDatalessDirSkipVolumeBoundaryAndClone() async throws {
        let now = Date()
        let rootPath = "/Volumes/TestRoot"
        let rootID = FileIdentity(volumeID: 100, fileID: 1)

        let datalessDir = PosixSampledMetadata(
            path: "\(rootPath)/iCloudDrive",
            name: "iCloudDrive",
            identity: FileIdentity(volumeID: 100, fileID: 10),
            fileType: .directory,
            logicalBytes: 0,
            allocatedBytes: 0,
            linkCount: 2,
            timestamps: TimestampSet(firstSeenAt: now),
            flags: UInt64(SF_DATALESS),
            datalessState: .dataless,
            cloneStatus: .exclusive,
            permissionState: .accessible
        )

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
            cloneStatus: .unknown,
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
            cloneStatus: .sharedClone,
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
            cloneStatus: .exclusive,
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
            cloneStatus: .exclusive,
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
            cloneStatus: .exclusive,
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
            cloneStatus: .exclusive,
            permissionState: .accessible
        )

        let mockSampler = MockFileSystemSampler(
            metadataByPath: [rootPath: rootMeta],
            childrenByPath: [
                rootPath: .success([datalessDir, datalessFile, cloneFile, normalFile, externalMount, unavailableSubdir]),
                datalessDir.path: .success([]),
                unavailableSubdir.path: .failure(.systemCallFailed(operation: "lstat", path: unavailableSubdir.path, errnoCode: ENODEV)),
                externalMount.path: .success([])
            ]
        )

        let scanner = ScannerActor(sampler: mockSampler)
        let result = try await scanner.scan(rootURL: URL(fileURLWithPath: rootPath))

        #expect(result.datalessFileCount == 1)
        #expect(result.datalessSkippedCount == 1)
        #expect(result.volumeBoundaryCount == 1)
        #expect(result.inaccessibleCount == 1)
        #expect(result.coverageScope == .partialWithGaps)
        #expect(result.coverageReasons.contains(.hasSkippedDataless))
        #expect(result.isBaselineSnapshotEligible == false)
        #expect(result.snapshots.isEmpty)
        #expect(result.hasUnknownReclaimableItems == true)
        #expect(result.estimatedReclaimableBytes == nil)
        #expect(result.knownReclaimableBytes == 4096)
        #expect(result.gaps.contains { $0.path == datalessDir.path && $0.kind == .datalessSkipped })
        #expect(result.gaps.contains { $0.path == externalMount.path && $0.kind == .volumeBoundary })
        #expect(result.gaps.contains { $0.path == unavailableSubdir.path && $0.kind == .volumeUnavailable })
        #expect(mockSampler.listedPaths.contains(datalessDir.path) == false)
        #expect(mockSampler.listedPaths.contains(externalMount.path) == false)
    }

    @Test("部分扫描、深度截断、取消与子树重扫均不污染完整快照基线")
    func partialScansDoNotPolluteBaselineSnapshots() async throws {
        let root = try makeTempDirectory(prefix: "baseline-isolation")
        let dbDir = try makeTempDirectory(prefix: "baseline-db")
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: dbDir)
        }

        let subA = root.appendingPathComponent("subA", isDirectory: true)
        let deep = subA.appendingPathComponent("deep", isDirectory: true)
        try FileManager.default.createDirectory(at: deep, withIntermediateDirectories: true)
        try Data(repeating: 0x01, count: 4096).write(to: deep.appendingPathComponent("d.dat"))

        let dbURL = dbDir.appendingPathComponent("spaceguard.sqlite")
        let storage = try StorageActor(databaseURL: dbURL)
        defer { Task { try? await storage.close() } }

        let scanner = ScannerActor()

        // 1. 深度截断扫描不得写入 DirectorySnapshot
        let depthResult = try await scanner.scan(
            rootURL: root,
            configuration: ScanConfiguration(maxDepth: 1),
            storage: storage
        )
        #expect(depthResult.coverageScope == .depthTruncated)
        #expect(depthResult.coverageScope.isComplete == false)
        #expect(depthResult.coverageReasons == [.depthTruncated])
        #expect(depthResult.isBaselineSnapshotEligible == false)
        #expect(depthResult.snapshots.isEmpty)

        // 2. 子树重扫不得写入 DirectorySnapshot
        let subtreeResult = try await scanner.rescanSubtree(at: subA, storage: storage)
        #expect(subtreeResult.coverageScope == .subtreeOnly)
        #expect(subtreeResult.isBaselineSnapshotEligible == false)
        #expect(subtreeResult.snapshots.isEmpty)

        let rootMeta = try sampleIdentityForTest(at: root.path)
        let snapshotsBeforeFull = try await storage.snapshots(for: rootMeta)
        #expect(snapshotsBeforeFull.isEmpty)

        // 3. 只有可比完整扫描才写入 DirectorySnapshot
        let fullResult = try await scanner.scan(
            rootURL: root,
            configuration: ScanConfiguration(persistBatchSize: 2),
            storage: storage
        )
        let scanID = try #require(fullResult.scanID)
        let storedScan = try await storage.scan(id: scanID)
        #expect(storedScan?.status == .completed)
        #expect(fullResult.coverageScope == .complete)
        #expect(fullResult.isBaselineSnapshotEligible == true)
        #expect(fullResult.snapshots.isEmpty == false)

        let snapshotsAfterFull = try await storage.snapshots(for: rootMeta)
        #expect(snapshotsAfterFull.count == 1)

        let rootNodes = try await storage.fileNodes(scanID: scanID, parentID: nil)
        #expect(rootNodes.count == 1)
    }

    @Test("暂停中遭遇外层 Task 取消可单次唤醒结束并允许下次扫描")
    func externalTaskCancellationWakesPausedScanAndAllowsNextScan() async throws {
        let root = try makeTempDirectory(prefix: "external-cancel")
        defer { try? FileManager.default.removeItem(at: root) }

        for idx in 0..<5 {
            let sub = root.appendingPathComponent("dir-\(idx)", isDirectory: true)
            try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
            try Data(repeating: UInt8(idx), count: 4096).write(to: sub.appendingPathComponent("f.dat"))
        }

        let firstProgressEntered = BoundedScannerGate<Void>(label: "scanner.firstProgressEntered")
        let releaseFirstProgress = BoundedScannerGate<Void>(label: "scanner.releaseFirstProgress")
        let pauseWaiterRegistered = BoundedScannerGate<Void>(label: "scanner.pauseWaiterRegistered")
        let scanner = ScannerActor(
            onPauseWaiterRegistered: {
                pauseWaiterRegistered.finish(.success(()))
            }
        )

        let scanTask = Task {
            try await scanner.scan(
                rootURL: root,
                configuration: ScanConfiguration(yieldIntervalDirectories: 1)
            ) { _ in
                if firstProgressEntered.finish(.success(())) {
                    _ = try? await releaseFirstProgress.wait(timeoutSeconds: 2.0)
                }
            }
        }
        defer {
            releaseFirstProgress.finish(.success(()))
            scanTask.cancel()
        }

        try await firstProgressEntered.wait(timeoutSeconds: 2.0)
        await scanner.pause()
        #expect(await scanner.state == .paused)

        releaseFirstProgress.finish(.success(()))
        try await pauseWaiterRegistered.wait(timeoutSeconds: 2.0)

        // 通过外层 Task.cancel() 中止处于暂停等待中的扫描
        scanTask.cancel()
        let cancelledResult = try await scanTask.value
        #expect(cancelledResult.status == .cancelled)
        #expect(cancelledResult.coverageScope == .partialCancelled)
        #expect(cancelledResult.snapshots.isEmpty)

        let idleState = await scanner.state
        #expect(idleState == .idle)

        // 使用同一个 ScannerActor 实例紧接着发起第 2 轮扫描，验证不会被第 1 轮延迟取消串台影响
        let nextResult = try await scanner.scan(rootURL: root)
        #expect(nextResult.status == .completed)
        #expect(nextResult.coverageScope == .complete)
        #expect(nextResult.isBaselineSnapshotEligible == true)
    }

    @Test("最后一轮进度回调挂起期间取消不发布完整基线快照")
    func cancellingDuringFinalProgressCallbackNeverPublishesBaselineSnapshots() async throws {
        let root = try makeTempDirectory(prefix: "final-progress-cancel")
        let dbDir = try makeTempDirectory(prefix: "final-progress-db")
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: dbDir)
        }

        try Data(repeating: 0x2A, count: 4096).write(to: root.appendingPathComponent("sample.dat"))

        let dbURL = dbDir.appendingPathComponent("spaceguard.sqlite")
        let storage = try StorageActor(databaseURL: dbURL)
        defer { Task { try? await storage.close() } }

        let scanner = ScannerActor()
        let finalProgressEntered = BoundedScannerGate<Void>(label: "scanner.finalProgressEntered")
        let releaseAfterCancel = BoundedScannerGate<Void>(label: "scanner.releaseAfterCancel")
        let progressCallbackCount = AtomicCounter()

        let scanTask = Task {
            try await scanner.scan(
                rootURL: root,
                configuration: ScanConfiguration(yieldIntervalDirectories: 10),
                storage: storage
            ) { _ in
                progressCallbackCount.increment()
                finalProgressEntered.finish(.success(()))
                _ = try? await releaseAfterCancel.wait(timeoutSeconds: 2.0)
            }
        }
        defer {
            releaseAfterCancel.finish(.success(()))
            scanTask.cancel()
        }

        try await finalProgressEntered.wait(timeoutSeconds: 2.0)
        scanTask.cancel()
        releaseAfterCancel.finish(.success(()))

        let result = try await scanTask.value
        #expect(progressCallbackCount.value == 1)
        #expect(result.status == .cancelled)
        #expect(result.coverageScope == .partialCancelled)
        #expect(result.isBaselineSnapshotEligible == false)
        #expect(result.snapshots.isEmpty)

        let scanID = try #require(result.scanID)
        let storedScan = try await storage.scan(id: scanID)
        #expect(storedScan?.status == .cancelled)

        let rootID = try sampleIdentityForTest(at: root.path)
        let storedSnapshots = try await storage.snapshots(for: rootID)
        #expect(storedSnapshots.isEmpty)
    }

    @Test("受锁单终态同步门在超时、取消与重复终结场景下均确定性收敛")
    func boundedScannerGateCleansUpOnTimeoutCancelAndDuplicateFinish() async throws {
        // 1. 有限超时收敛为 ScannerTestGateError.timedOut，后续异类与同类 finish 均返回 false
        let timedOutGate = BoundedScannerGate<Void>(label: "scannerSelfTest.timeout")
        do {
            try await timedOutGate.wait(timeoutSeconds: 0.03)
            Issue.record("超时门控应当抛出 ScannerTestGateError.timedOut")
        } catch let error as ScannerTestGateError {
            #expect(error == .timedOut("scannerSelfTest.timeout"))
        }
        #expect(timedOutGate.isCompleted)
        #expect(!timedOutGate.finish(.success(())))
        #expect(!timedOutGate.finish(.failure(ScannerTestGateError.timedOut("scannerSelfTest.timeout"))))

        // 2. 挂起中取消收敛为 CancellationError，后续 .success 与 CancellationError 均返回 false
        let cancelledGate = BoundedScannerGate<Void>(label: "scannerSelfTest.cancelInFlight")
        let startedGate = BoundedScannerGate<Void>(label: "scannerSelfTest.cancelStarted")
        let waitingTask = Task {
            startedGate.finish(.success(()))
            try await cancelledGate.wait(timeoutSeconds: 2.0)
        }
        defer { waitingTask.cancel() }
        try await startedGate.wait(timeoutSeconds: 2.0)
        waitingTask.cancel()
        do {
            try await waitingTask.value
            Issue.record("取消门控应当抛出 CancellationError")
        } catch is CancellationError {
            // 预期行为
        }
        #expect(cancelledGate.isCompleted)
        #expect(!cancelledGate.finish(.success(())))
        #expect(!cancelledGate.finish(.failure(CancellationError())))

        // 3. 先终结后登记：立即可得终态不挂起
        let preTimedOutGate = BoundedScannerGate<Void>(label: "scannerSelfTest.preTimeout")
        #expect(preTimedOutGate.finish(.failure(ScannerTestGateError.timedOut("scannerSelfTest.preTimeout"))))
        #expect(!preTimedOutGate.finish(.failure(ScannerTestGateError.timedOut("scannerSelfTest.preTimeout"))))
        do {
            try await preTimedOutGate.wait(timeoutSeconds: 2.0)
            Issue.record("先超时后登记应当立即抛出 ScannerTestGateError.timedOut")
        } catch let error as ScannerTestGateError {
            #expect(error == .timedOut("scannerSelfTest.preTimeout"))
        }

        // 4. 提前已取消的 Task 调用 wait 立即抛出 CancellationError 并收敛
        let preCancelledGate = BoundedScannerGate<Void>(label: "scannerSelfTest.preCancelled")
        let preCancelReady = BoundedScannerGate<Void>(label: "scannerSelfTest.preCancelReady")
        let preCancelGo = BoundedScannerGate<Void>(label: "scannerSelfTest.preCancelGo")
        defer { preCancelGo.finish(.success(())) }
        let preCancelledTask = Task {
            preCancelReady.finish(.success(()))
            _ = try? await preCancelGo.wait(timeoutSeconds: 2.0)
            try await preCancelledGate.wait(timeoutSeconds: 2.0)
        }
        defer { preCancelledTask.cancel() }
        try await preCancelReady.wait(timeoutSeconds: 2.0)
        preCancelledTask.cancel()
        preCancelGo.finish(.success(()))
        do {
            try await preCancelledTask.value
            Issue.record("提前取消的 Task 等待门控应当抛出 CancellationError")
        } catch is CancellationError {
            // 预期行为
        }
        #expect(preCancelledGate.isCompleted)

        // 5. 同类重复信号：仅首次赢得单终态迁移返回 true
        let valueRaceGate = BoundedScannerGate<Int>(label: "scannerSelfTest.valueRace")
        #expect(valueRaceGate.finish(.success(1)))
        #expect(!valueRaceGate.finish(.success(2)))
        #expect(!valueRaceGate.finish(.failure(CancellationError())))
        #expect(try await valueRaceGate.wait(timeoutSeconds: 2.0) == 1)

        let cancelRaceGate = BoundedScannerGate<Void>(label: "scannerSelfTest.cancelRace")
        #expect(cancelRaceGate.finish(.failure(CancellationError())))
        #expect(!cancelRaceGate.finish(.failure(CancellationError())))
        #expect(!cancelRaceGate.finish(.success(())))
    }
    @Test("终态事务失败不会提前公开扫描快照", arguments: [false, true])
    func snapshotPublicationRollsBackWithTerminalState(bulk: Bool) async throws {
        let temp = try makeTempDirectory(prefix: "snapshot-transaction")
        defer { try? FileManager.default.removeItem(at: temp) }
        let root = temp.appendingPathComponent("root", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        try Data(repeating: 17, count: 8_192).write(to: root.appendingPathComponent("fixture.dat"))
        let url = temp.appendingPathComponent("index.sqlite")
        let store = try StorageActor(databaseURL: url)
        let fixtureDatabase = try SQLiteDatabase(url: url)
        try fixtureDatabase.execute("""
            CREATE TRIGGER FixtureRejectCompletion BEFORE UPDATE OF status ON Scan
            WHEN NEW.status = 'completed' BEGIN SELECT RAISE(ABORT, 'fixture terminal write failed'); END;
            """)
        try fixtureDatabase.close()

        await #expect(throws: SpaceGuardError.self) {
            if bulk {
                _ = try await BulkScannerActor().scan(rootURL: root, storage: store)
            } else {
                _ = try await ScannerActor().scan(rootURL: root, storage: store)
            }
        }

        let rootID = try sampleIdentityForTest(at: root.path)
        #expect(try await store.scan(id: 1)?.status == .failed)
        #expect(try await store.snapshots(for: rootID).isEmpty)
        try await store.close()
    }

    @Test("P0 与 Bulk 对超过阈值而无快照的普通目录仍保留存在和根大小证据", arguments: [false, true])
    func publishesThresholdIndependentScopeOnProductionEntry(bulk: Bool) async throws {
        let temp = try makeTempDirectory(prefix: "snapshot-scope")
        defer { try? FileManager.default.removeItem(at: temp) }
        let root = temp.appendingPathComponent("root", isDirectory: true)
        let sub = root.appendingPathComponent("empty", isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        try Data(repeating: 34, count: 16_384).write(to: root.appendingPathComponent("sample.dat"))

        let dbURL = temp.appendingPathComponent("index.sqlite")
        let store = try StorageActor(databaseURL: dbURL)
        let p0 = ScannerActor()
        let bulkScanner = BulkScannerActor()
        let complete = ScanConfiguration(persistBatchSize: 1, snapshotMinAllocatedBytes: .max)
        let original = try await (bulk
            ? bulkScanner.scan(rootURL: root, configuration: BulkScanConfiguration(base: complete), storage: store)
            : p0.scan(rootURL: root, configuration: complete, storage: store))
        let scanID = try #require(original.scanID)
        #expect(original.snapshots.isEmpty)
        #expect(original.deduplicatedAllocatedBytes > 0)

        try await store.close()
        let reopened = try StorageActor(databaseURL: dbURL)
        let readback = try await reopened.latestSnapshotBatch(rootPath: original.rootPath)
        if case let .complete(batch) = readback {
            #expect(batch.scan.id == scanID)
            #expect(batch.snapshots.isEmpty)
            #expect(batch.coverage.volumeUUID == batch.scan.volumeUUID)
            #expect(batch.coverage.rootIdentity == (try sampleIdentityForTest(at: root.path)))
            #expect(batch.coverage.rootAllocatedBytes == original.deduplicatedAllocatedBytes)
            #expect(batch.coverage.minimumAllocatedBytes == .max)
            #expect(Set(batch.directories.map(\.path)) == [root.path, sub.path])
        } else {
            Issue.record("完整扫描应跨连接读回独立目录存在证据")
        }

        let truncated = ScanConfiguration(maxDepth: 1)
        let later = try await (bulk
            ? bulkScanner.scan(rootURL: root, configuration: BulkScanConfiguration(base: truncated), storage: reopened)
            : p0.scan(rootURL: root, configuration: truncated, storage: reopened))
        if case let .unverified(latest) = try await reopened.latestSnapshotBatch(rootPath: original.rootPath) {
            #expect(latest.id == later.scanID)
            #expect(latest.status == .completed)
        } else {
            Issue.record("深度截断的最新扫描不得回退旧证据")
        }
        if case let .complete(prior) = try await reopened.snapshotBatch(scanID: scanID) {
            #expect(prior.scan.id == scanID)
        } else {
            Issue.record("旧完整批次只能按明确历史 ID 读取")
        }
        try await reopened.close()
    }

    @Test("未知卷的完整采样不认证存在证明，也不影响旧读接口")
    func unknownVolumeDoesNotCertifyProductionSnapshot() async throws {
        let temp = try makeTempDirectory(prefix: "unknown-snapshot-volume")
        defer { try? FileManager.default.removeItem(at: temp) }
        let root = "/fixture/unknown-volume"
        let identity = FileIdentity(volumeID: 42, fileID: 1)
        let metadata = makeMockMetadata(
            path: root, name: "unknown-volume", identity: identity, fileType: .directory, now: Date()
        )
        let sampler = MockFileSystemSampler(metadataByPath: [root: metadata], childrenByPath: [:])
        let storage = try StorageActor(databaseURL: temp.appendingPathComponent("index.sqlite"))
        let result = try await ScannerActor(sampler: sampler).scan(rootURL: URL(fileURLWithPath: root), storage: storage)
        #expect(result.isBaselineSnapshotEligible)
        if case let .unverified(scan) = try await storage.latestSnapshotBatch(rootPath: root) {
            #expect(scan.id == result.scanID && scan.volumeUUID == nil)
        } else {
            Issue.record("未知卷不能凭设备号构造已认证批次")
        }
        #expect(try await storage.snapshots(for: identity).count == 1)
        try await storage.close()
    }

    @Test("两种扫描器仅认证归属稳定的同目录硬链接", arguments: [false, true])
    func hardLinkParentDeterminesWhetherPerDirectoryAllocationIsComparable(crossDirectory: Bool) async throws {
        let temp = try makeTempDirectory(prefix: "snapshot-hard-link-parent")
        defer { try? FileManager.default.removeItem(at: temp) }
        let root = temp.appendingPathComponent("root", isDirectory: true)
        let child = root.appendingPathComponent("child", isDirectory: true)
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
        let file = root.appendingPathComponent("sample.dat")
        try Data(repeating: 21, count: 8192).write(to: file)
        let peerParent = crossDirectory ? child : root
        try FileManager.default.linkItem(at: file, to: peerParent.appendingPathComponent("peer.dat"))
        let store = try StorageActor(databaseURL: temp.appendingPathComponent("index.sqlite"))
        let p0 = try await ScannerActor().scan(rootURL: root, storage: store)
        let bulk = try await BulkScannerActor().scan(rootURL: root, storage: store)
        #expect(p0.hardLinkDuplicateCount == 1 && bulk.hardLinkDuplicateCount == 1)
        #expect(p0.deduplicatedAllocatedBytes == bulk.deduplicatedAllocatedBytes)
        for result in [p0, bulk] {
            let id = try #require(result.scanID)
            switch try await store.snapshotBatch(scanID: id) {
            case let .complete(batch):
                #expect(!crossDirectory && batch.coverage.rootAllocatedBytes == result.deduplicatedAllocatedBytes)
            case let .unverified(scan):
                #expect(crossDirectory && scan.status == .completed)
            default:
                Issue.record("硬链接仍应保留本次扫描的正确终态和证据状态")
            }
        }
        let rootIdentity = try sampleIdentityForTest(at: root.path)
        #expect(try await store.snapshots(for: rootIdentity).count == 2)
        try await store.close()
    }

    private func sampleIdentityForTest(at path: String) throws -> FileIdentity {
        switch LocalPosixFileSystemSampler().sampleMetadata(at: path, observedAt: Date()) {
        case let .success(meta):
            return meta.identity
        case let .failure(error):
            throw error
        }
    }

    private func makeMockMetadata(
        path: String,
        name: String,
        identity: FileIdentity,
        fileType: FileEntryType,
        logicalBytes: Int64 = 0,
        allocatedBytes: Int64 = 0,
        linkCount: UInt64 = 1,
        now: Date
    ) -> PosixSampledMetadata {
        PosixSampledMetadata(
            path: path,
            name: name,
            identity: identity,
            fileType: fileType,
            logicalBytes: logicalBytes,
            allocatedBytes: allocatedBytes,
            linkCount: linkCount,
            timestamps: TimestampSet(firstSeenAt: now),
            flags: 0,
            datalessState: .local,
            cloneStatus: .exclusive,
            permissionState: .accessible
        )
    }

    @Test("宽目录树保持 FIFO 访问顺序、深度截断、硬链接去重与覆盖缺口并记录耗时内存趋势（#283）")
    func wideTreePreservesFIFODepthHardlinksGapsAndRecordsTrend() async throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let widths = [1_000, 5_000, 20_000]
        let clock = ContinuousClock()

        func currentResidentBytes() -> UInt64 {
            var info = mach_task_basic_info()
            var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size) / 4
            let result = withUnsafeMutablePointer(to: &info) { pointer in
                pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPointer in
                    task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), intPointer, &count)
                }
            }
            return result == KERN_SUCCESS ? info.resident_size : 0
        }

        for width in widths {
            let rootPath = "/virtual/wide-tree-\(width)"
            let rootMeta = makeMockMetadata(
                path: rootPath,
                name: "wide-tree-\(width)",
                identity: FileIdentity(volumeID: 77, fileID: 1),
                fileType: .directory,
                now: now
            )

            var childrenByPath: [String: Result<[PosixSampledMetadata], SpaceGuardError>] = [:]
            var rootChildren: [PosixSampledMetadata] = []
            rootChildren.reserveCapacity(width)
            var expectedFIFO: [String] = [rootPath]
            expectedFIFO.reserveCapacity(width + 2)
            var nestedPaths: [String] = []

            var nextFileID: UInt64 = 10
            for index in 0..<width {
                let dirPath = "\(rootPath)/dir-\(index)"
                let dirMeta = makeMockMetadata(
                    path: dirPath,
                    name: "dir-\(index)",
                    identity: FileIdentity(volumeID: 77, fileID: nextFileID),
                    fileType: .directory,
                    now: now
                )
                nextFileID += 1
                rootChildren.append(dirMeta)
                expectedFIFO.append(dirPath)

                if index == 0 {
                    // 在首目录挂载一个普通文件与一个同 inode 硬链接，验证物理字节仅计一次
                    let fileA = makeMockMetadata(
                        path: "\(dirPath)/shared-a.bin",
                        name: "shared-a.bin",
                        identity: FileIdentity(volumeID: 77, fileID: 9_000_001),
                        fileType: .regularFile,
                        logicalBytes: 4096,
                        allocatedBytes: 4096,
                        linkCount: 2,
                        now: now
                    )
                    let fileB = makeMockMetadata(
                        path: "\(dirPath)/shared-b.bin",
                        name: "shared-b.bin",
                        identity: FileIdentity(volumeID: 77, fileID: 9_000_001),
                        fileType: .regularFile,
                        logicalBytes: 4096,
                        allocatedBytes: 4096,
                        linkCount: 2,
                        now: now
                    )
                    let nestedDirPath = "\(dirPath)/nested"
                    let nestedDir = makeMockMetadata(
                        path: nestedDirPath,
                        name: "nested",
                        identity: FileIdentity(volumeID: 77, fileID: 9_000_002),
                        fileType: .directory,
                        now: now
                    )
                    childrenByPath[dirPath] = .success([fileA, fileB, nestedDir])
                    nestedPaths.append(nestedDirPath)
                } else if index == 1 {
                    childrenByPath[dirPath] = .failure(.permissionDenied(path: dirPath, errnoCode: EACCES))
                } else {
                    childrenByPath[dirPath] = .success([])
                }
            }
            childrenByPath[rootPath] = .success(rootChildren)
            expectedFIFO.append(contentsOf: nestedPaths)

            let sampler = MockFileSystemSampler(
                metadataByPath: [rootPath: rootMeta],
                childrenByPath: childrenByPath
            )
            let scanner = ScannerActor(sampler: sampler)
            let rssBefore = currentResidentBytes()
            let started = clock.now
            let result = try await scanner.scan(
                rootURL: URL(fileURLWithPath: rootPath, isDirectory: true),
                configuration: ScanConfiguration(yieldIntervalDirectories: max(1, width / 4)),
                storage: nil
            )
            let elapsed = started.duration(to: clock.now)
            let rssAfter = currentResidentBytes()
            let elapsedMs = Double(elapsed.components.seconds) * 1_000.0
                + Double(elapsed.components.attoseconds) / 1e15
            let rssDeltaMB = Double(Int64(rssAfter) - Int64(rssBefore)) / (1024.0 * 1024.0)
            print("[WideTreeBenchmark] width=\(width) elapsed_ms=\(String(format: "%.2f", elapsedMs)) rss_delta_mb=\(String(format: "%.2f", rssDeltaMB))")

            #expect(sampler.listedPaths == expectedFIFO)
            #expect(result.status == .completed)
            #expect(result.entries.filter { $0.node.fileType == .directory }.count == width + 2)
            #expect(result.entries.filter { $0.node.fileType == .regularFile }.count == 2)
            #expect(result.deduplicatedAllocatedBytes == 4096)
            #expect(result.inaccessibleCount == 1)
            #expect(result.coverageReasons.contains(.hasInaccessiblePaths))

            if width == 1_000 {
                // 验证 maxDepth: 1 截断语义在宽树下保持一致
                let depthSampler = MockFileSystemSampler(
                    metadataByPath: [rootPath: rootMeta],
                    childrenByPath: childrenByPath
                )
                let depthScanner = ScannerActor(sampler: depthSampler)
                let depthResult = try await depthScanner.scan(
                    rootURL: URL(fileURLWithPath: rootPath, isDirectory: true),
                    configuration: ScanConfiguration(maxDepth: 1, yieldIntervalDirectories: 256),
                    storage: nil
                )
                #expect(depthResult.coverageScope == .depthTruncated)
                #expect(depthResult.coverageReasons.contains(.depthTruncated))
                #expect(depthSampler.listedPaths == [rootPath])
            }
        }
    }

    @Test("宽目录树暂停与取消保持终态语义且不污染下一次扫描（#283）")
    func wideTreePauseAndCancelKeepTerminalSemantics() async throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let width = 1_000
        let rootPath = "/virtual/wide-cancel"
        let rootMeta = makeMockMetadata(
            path: rootPath,
            name: "wide-cancel",
            identity: FileIdentity(volumeID: 78, fileID: 1),
            fileType: .directory,
            now: now
        )
        var childrenByPath: [String: Result<[PosixSampledMetadata], SpaceGuardError>] = [:]
        var rootChildren: [PosixSampledMetadata] = []
        for index in 0..<width {
            let dirPath = "\(rootPath)/d-\(index)"
            rootChildren.append(
                makeMockMetadata(
                    path: dirPath,
                    name: "d-\(index)",
                    identity: FileIdentity(volumeID: 78, fileID: UInt64(10 + index)),
                    fileType: .directory,
                    now: now
                )
            )
            childrenByPath[dirPath] = .success([])
        }
        childrenByPath[rootPath] = .success(rootChildren)

        let sampler = MockFileSystemSampler(metadataByPath: [rootPath: rootMeta], childrenByPath: childrenByPath)
        let scanner = ScannerActor(sampler: sampler)
        let enteredGate = BoundedScannerGate<Void>(label: "wide.pause.entered")
        let scanTask = Task<ScanResult, Error> {
            try await scanner.scan(
                rootURL: URL(fileURLWithPath: rootPath, isDirectory: true),
                configuration: ScanConfiguration(yieldIntervalDirectories: 16),
                storage: nil,
                onProgress: { _ in
                    enteredGate.finish(.success(()))
                }
            )
        }
        try await enteredGate.wait(timeoutSeconds: 2.0)
        await scanner.pause()
        await scanner.cancel()
        let cancelledResult = try await scanTask.value
        #expect(cancelledResult.status == .cancelled)
        #expect(cancelledResult.coverageScope.isComplete == false)
        #expect(cancelledResult.coverageReasons.contains(.cancelled))

        // 同实例下一次宽树扫描应正常完成
        let nextSampler = MockFileSystemSampler(metadataByPath: [rootPath: rootMeta], childrenByPath: childrenByPath)
        let nextScanner = ScannerActor(sampler: nextSampler)
        let completedResult = try await nextScanner.scan(
            rootURL: URL(fileURLWithPath: rootPath, isDirectory: true),
            configuration: ScanConfiguration(yieldIntervalDirectories: 128),
            storage: nil
        )
        #expect(completedResult.status == .completed)
        #expect(completedResult.entries.filter { $0.node.fileType == .directory }.count == width + 1)
    }

    @Test("BoundedFIFOQueue 保持 FIFO、有界前缀压缩与清空回收（#283）")
    func boundedFIFOQueueCompactsAndReleases() {
        var queue = BoundedFIFOQueue<Int>(compactionThreshold: 8)
        #expect(queue.isEmpty)
        #expect(queue.count == 0)
        #expect(queue.dequeue() == nil)

        for value in 0..<20 {
            queue.enqueue(value)
        }
        #expect(queue.count == 20)
        #expect(queue.backingStorageCount == 20)

        var popped: [Int] = []
        for _ in 0..<10 {
            if let item = queue.dequeue() {
                popped.append(item)
            }
        }
        #expect(popped == Array(0..<10))
        #expect(queue.count == 10)
        // head(10) >= threshold(8) 且 10 * 2 >= 20，已触发前缀压缩
        #expect(queue.backingStorageCount == 10)

        for value in 20..<24 {
            queue.enqueue(value)
        }
        while let item = queue.dequeue() {
            popped.append(item)
        }
        #expect(popped == Array(0..<24))
        #expect(queue.isEmpty)
        #expect(queue.count == 0)
        #expect(queue.backingStorageCount == 0)
        queue.releaseStorage()
        #expect(queue.backingStorageCapacity == 0)
    }

    @Test("窄链反复出入队复用小容量且超大缓冲回空后释放，并对比交替微基准（#283）")
    func narrowChainReusesSmallQueueCapacityWithoutChurn() async throws {
        // 1. 窄链功能与容量复用验证：单槽反复出入队（模拟低宽度深链目录树）
        var queue = BoundedFIFOQueue<String>(compactionThreshold: 64)
        queue.enqueue("/root")
        let initialItem = queue.dequeue()
        #expect(initialItem == "/root")
        #expect(queue.isEmpty)
        let retainedSmallCapacity = queue.backingStorageCapacity
        #expect(retainedSmallCapacity > 0)
        #expect(retainedSmallCapacity <= 64)

        for depth in 0..<2_000 {
            queue.enqueue("/root/d-\(depth)")
            #expect(queue.dequeue() == "/root/d-\(depth)")
            #expect(queue.isEmpty)
            #expect(queue.backingStorageCount == 0)
            #expect(queue.backingStorageCapacity == retainedSmallCapacity)
        }

        // 2. 超大缓冲回空时应自动释放，避免宽树后长期残留高水位内存
        for index in 0..<128 {
            queue.enqueue("/wide/\(index)")
        }
        #expect(queue.backingStorageCapacity > 64)
        while queue.dequeue() != nil {}
        #expect(queue.isEmpty)
        #expect(queue.backingStorageCount == 0)
        #expect(queue.backingStorageCapacity == 0)

        // 3. 端到端窄链目录扫描语义验证（200 层单链）
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let chainDepth = 200
        var path = "/virtual/chain"
        var childrenByPath: [String: Result<[PosixSampledMetadata], SpaceGuardError>] = [:]
        var expectedOrder: [String] = [path]
        let rootMeta = makeMockMetadata(
            path: path,
            name: "chain",
            identity: FileIdentity(volumeID: 79, fileID: 1),
            fileType: .directory,
            now: now
        )
        for index in 0..<chainDepth {
            let nextPath = "\(path)/n-\(index)"
            let childMeta = makeMockMetadata(
                path: nextPath,
                name: "n-\(index)",
                identity: FileIdentity(volumeID: 79, fileID: UInt64(10 + index)),
                fileType: .directory,
                now: now
            )
            childrenByPath[path] = .success([childMeta])
            expectedOrder.append(nextPath)
            path = nextPath
        }
        childrenByPath[path] = .success([])

        let sampler = MockFileSystemSampler(metadataByPath: ["/virtual/chain": rootMeta], childrenByPath: childrenByPath)
        let scanner = ScannerActor(sampler: sampler)
        let scanResult = try await scanner.scan(
            rootURL: URL(fileURLWithPath: "/virtual/chain", isDirectory: true),
            configuration: ScanConfiguration(yieldIntervalDirectories: 64),
            storage: nil
        )
        #expect(scanResult.status == .completed)
        #expect(sampler.listedPaths == expectedOrder)
        #expect(scanResult.entries.filter { $0.node.fileType == .directory }.count == chainDepth + 1)

        // 4. 交替 4 轮单槽出入队微基准（无脆弱绝对耗时断言，仅记录校验和与趋势）
        let iterations = 50_000
        let clock = ContinuousClock()
        for round in 1...4 {
            let arrayStart = clock.now
            var legacyQueue: [Int] = []
            var legacyChecksum = 0
            for index in 0..<iterations {
                legacyQueue.append(index)
                legacyChecksum &+= legacyQueue.removeFirst()
            }
            let arrayElapsed = arrayStart.duration(to: clock.now)

            let boundedStart = clock.now
            var boundedQueue = BoundedFIFOQueue<Int>(compactionThreshold: 1_024)
            var boundedChecksum = 0
            for index in 0..<iterations {
                boundedQueue.enqueue(index)
                if let value = boundedQueue.dequeue() {
                    boundedChecksum &+= value
                }
            }
            boundedQueue.releaseStorage()
            let boundedElapsed = boundedStart.duration(to: clock.now)

            #expect(legacyChecksum == boundedChecksum)
            let arrayMs = Double(arrayElapsed.components.seconds) * 1_000.0
                + Double(arrayElapsed.components.attoseconds) / 1e15
            let boundedMs = Double(boundedElapsed.components.seconds) * 1_000.0
                + Double(boundedElapsed.components.attoseconds) / 1e15
            print("[NarrowQueueBenchmark] round=\(round) array_ms=\(String(format: "%.2f", arrayMs)) bounded_ms=\(String(format: "%.2f", boundedMs)) checksum=\(boundedChecksum)")
        }
    }
}

// MARK: - 测试辅助工具与注入适配器

internal enum ScannerTestGateError: Error, Equatable, Sendable {
    case timedOut(String)
}

/// 受锁保护的单终态同步门：仅首次赢得终态迁移的调用返回 `true`，并严格在锁外唤醒 continuation。
internal final class BoundedScannerGate<Value: Sendable>: @unchecked Sendable {
    private enum State {
        case pending
        case waiting(CheckedContinuation<Value, Error>)
        case completed(Result<Value, Error>)
    }

    let label: String
    private let lock = NSLock()
    private var state: State = .pending

    init(label: String) {
        self.label = label
    }

    var isCompleted: Bool {
        lock.withLock {
            if case .completed = state {
                return true
            }
            return false
        }
    }

    @discardableResult
    func finish(_ result: Result<Value, Error>) -> Bool {
        let outcome: (didFinish: Bool, waiterToResume: CheckedContinuation<Value, Error>?) = lock.withLock {
            switch state {
            case .pending:
                state = .completed(result)
                return (true, nil)
            case let .waiting(continuation):
                state = .completed(result)
                return (true, continuation)
            case .completed:
                return (false, nil)
            }
        }
        outcome.waiterToResume?.resume(with: result)
        return outcome.didFinish
    }

    func register(_ continuation: CheckedContinuation<Value, Error>) -> Result<Value, Error>? {
        lock.withLock {
            switch state {
            case .pending:
                state = .waiting(continuation)
                return nil
            case .waiting:
                return .failure(ScannerTestGateError.timedOut("\(label): duplicate waiter"))
            case let .completed(result):
                return result
            }
        }
    }

    func wait(timeoutSeconds: Double = 2.0) async throws -> Value {
        try await awaitBoundedScannerGate(self, timeoutSeconds: timeoutSeconds)
    }
}

internal func awaitBoundedScannerGate<Value: Sendable>(
    _ gate: BoundedScannerGate<Value>,
    timeoutSeconds: Double = 2.0
) async throws -> Value {
    let timeoutTask = Task {
        try? await Task.sleep(for: .seconds(timeoutSeconds))
        guard !Task.isCancelled else { return }
        gate.finish(.failure(ScannerTestGateError.timedOut(gate.label)))
    }
    defer { timeoutTask.cancel() }

    return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { continuation in
            if Task.isCancelled {
                gate.finish(.failure(CancellationError()))
            }
            if let immediate = gate.register(continuation) {
                continuation.resume(with: immediate)
            }
        }
    } onCancel: {
        gate.finish(.failure(CancellationError()))
    }
}

private final class AtomicCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var value: Int {
        lock.withLock { count }
    }

    func increment() {
        lock.withLock { count += 1 }
    }
}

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

    func canonicalizeRootPath(_ path: String) -> String {
        path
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
