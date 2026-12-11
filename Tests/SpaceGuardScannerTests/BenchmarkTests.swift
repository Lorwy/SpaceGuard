import Darwin
import Foundation
import Testing
import SpaceGuardCore
import SpaceGuardStorage
@testable import SpaceGuardScanner

@Suite("SpaceGuardScanner Bulk & Benchmark Tests")
struct BenchmarkTests {
    private final class ThreadPolicyRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [Int32] = []

        func record(_ policy: Int32) {
            lock.lock()
            values.append(policy)
            lock.unlock()
        }

        func snapshot() -> [Int32] {
            lock.lock()
            defer { lock.unlock() }
            return values
        }
    }

    private func makeTempDirectory(prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let cResolved = realpath(dir.path, nil) {
            defer { free(cResolved) }
            return URL(fileURLWithPath: String(cString: cResolved), isDirectory: true)
        }
        return dir
    }

    /// 构建包含多层级目录、普通文件、隐藏文件、零字节文件、稀疏文件、硬链接、符号链接及权限缺口的合成夹具。
    private func buildRichConsistencyFixture(at root: URL, outside: URL) throws -> URL {
        let subA = root.appendingPathComponent("alpha/nested", isDirectory: true)
        let subB = root.appendingPathComponent("beta", isDirectory: true)
        let lockedDir = root.appendingPathComponent("locked", isDirectory: true)
        try FileManager.default.createDirectory(at: subA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: subB, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: lockedDir, withIntermediateDirectories: true)

        // 普通文件与隐藏文件
        try Data(repeating: 0x11, count: 16 * 1024).write(to: root.appendingPathComponent("root.bin"))
        try Data(repeating: 0x22, count: 4096).write(to: subA.appendingPathComponent(".hidden-cache"))

        // 零字节文件
        FileManager.default.createFile(atPath: subB.appendingPathComponent("empty.txt").path, contents: Data())

        // 稀疏文件（64 MiB 偏移写入 1 字节）
        let sparseURL = subA.appendingPathComponent("sparse.img")
        FileManager.default.createFile(atPath: sparseURL.path, contents: nil)
        let handle = try FileHandle(forWritingTo: sparseURL)
        try handle.seek(toOffset: 64 * 1024 * 1024)
        try handle.write(contentsOf: Data([0x7E]))
        try handle.close()

        // 3 个硬链接指向同一个 inode
        let link1 = subB.appendingPathComponent("hl-1.dat")
        let link2 = subB.appendingPathComponent("hl-2.dat")
        let link3 = subA.appendingPathComponent("hl-3.dat")
        try Data(repeating: 0xCD, count: 32 * 1024).write(to: link1)
        try FileManager.default.linkItem(at: link1, to: link2)
        try FileManager.default.linkItem(at: link1, to: link3)

        // 符号链接（外部越界 + 循环指向根目录）
        try Data(repeating: 0x55, count: 4096).write(to: outside.appendingPathComponent("secret.txt"))
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent("escape-link"),
            withDestinationURL: outside
        )
        try FileManager.default.createSymbolicLink(
            at: subB.appendingPathComponent("loop-link"),
            withDestinationURL: root
        )

        if geteuid() != 0 {
            try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: lockedDir.path)
        }

        return lockedDir
    }

    private func assertResultsConsistent(_ baseline: ScanResult, _ bulk: ScanResult) throws {
        #expect(bulk.status == baseline.status)
        #expect(bulk.coverageScope == baseline.coverageScope)
        #expect(bulk.coverageReasons == baseline.coverageReasons)
        #expect(bulk.isBaselineSnapshotEligible == baseline.isBaselineSnapshotEligible)
        #expect(bulk.entries.count == baseline.entries.count)
        #expect(bulk.totalLogicalBytes == baseline.totalLogicalBytes)
        #expect(bulk.deduplicatedAllocatedBytes == baseline.deduplicatedAllocatedBytes)
        #expect(bulk.estimatedReclaimableBytes == baseline.estimatedReclaimableBytes)
        #expect(bulk.knownReclaimableBytes == baseline.knownReclaimableBytes)
        #expect(bulk.hasUnknownReclaimableItems == baseline.hasUnknownReclaimableItems)
        #expect(bulk.inaccessibleCount == baseline.inaccessibleCount)
        #expect(bulk.zeroByteFileCount == baseline.zeroByteFileCount)
        #expect(bulk.hardLinkDuplicateCount == baseline.hardLinkDuplicateCount)
        #expect(bulk.symlinkSkippedCount == baseline.symlinkSkippedCount)
        #expect(bulk.datalessFileCount == baseline.datalessFileCount)
        #expect(bulk.datalessSkippedCount == baseline.datalessSkippedCount)
        #expect(bulk.datalessUnknownCount == baseline.datalessUnknownCount)
        #expect(bulk.volumeBoundaryCount == baseline.volumeBoundaryCount)

        let baselineFiles = Dictionary(
            uniqueKeysWithValues: baseline.entries
                .filter { $0.node.fileType == .regularFile }
                .map { ($0.node.path, $0) }
        )
        let bulkFiles = Dictionary(
            uniqueKeysWithValues: bulk.entries
                .filter { $0.node.fileType == .regularFile }
                .map { ($0.node.path, $0) }
        )
        #expect(bulkFiles.count == baselineFiles.count)
        for (path, expected) in baselineFiles {
            let actual = try #require(bulkFiles[path])
            #expect(actual.node.identity == expected.node.identity)
            #expect(actual.node.size.logicalBytes == expected.node.size.logicalBytes)
            #expect(actual.node.size.allocatedBytes == expected.node.size.allocatedBytes)
            #expect(actual.linkCount == expected.linkCount)
            #expect(actual.datalessState == expected.datalessState)
            #expect(actual.cloneStatus == expected.cloneStatus)
            #expect(actual.node.permissionState == expected.node.permissionState)
        }
    }

    @Test("Bulk 引擎与 P0 扫描器在复杂合成夹具下口径 100% 一致")
    func bulkAndP0ProduceIdenticalResultsOnRichFixture() async throws {
        let root = try makeTempDirectory(prefix: "bulk-consistency")
        let outside = try makeTempDirectory(prefix: "bulk-outside")
        var lockedDir: URL?
        defer {
            if let lockedDir {
                try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: lockedDir.path)
            }
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: outside)
        }

        lockedDir = try buildRichConsistencyFixture(at: root, outside: outside)

        let p0Scanner = ScannerActor()
        let bulkScanner = BulkScannerActor()

        let p0Result = try await p0Scanner.scan(rootURL: root)
        let bulkResult = try await bulkScanner.scan(
            rootURL: root,
            configuration: BulkScanConfiguration(maxConcurrentDirectories: 4)
        )

        try assertResultsConsistent(p0Result, bulkResult)
        #expect(bulkResult.hardLinkDuplicateCount == 2)
        #expect(bulkResult.symlinkSkippedCount == 2)
        #expect(bulkResult.zeroByteFileCount == 1)
        #expect(bulkResult.snapshots.isEmpty)
        if geteuid() != 0 {
            #expect(bulkResult.inaccessibleCount >= 1)
            #expect(bulkResult.coverageScope == .partialWithGaps)
        }
    }

    @Test("Bulk 引擎完整快照、深度截断与局部子树重扫口径与 P0 一致")
    func bulkSnapshotsDepthAndSubtreeMatchP0() async throws {
        let root = try makeTempDirectory(prefix: "bulk-snapshot")
        defer { try? FileManager.default.removeItem(at: root) }

        let subDir = root.appendingPathComponent("sub/deep", isDirectory: true)
        try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
        try Data(repeating: 0x33, count: 16 * 1024).write(to: root.appendingPathComponent("top.bin"))
        try Data(repeating: 0x44, count: 8 * 1024).write(to: subDir.appendingPathComponent("leaf.bin"))

        let p0 = ScannerActor()
        let bulk = BulkScannerActor()

        // 1. 完整扫描对比 DirectorySnapshot
        let p0Full = try await p0.scan(rootURL: root)
        let bulkFull = try await bulk.scan(rootURL: root)
        try assertResultsConsistent(p0Full, bulkFull)
        #expect(bulkFull.isBaselineSnapshotEligible)

        let p0SnapMap = Dictionary(uniqueKeysWithValues: p0Full.snapshots.map { ($0.path, ($0.allocatedBytes, $0.fileCount)) })
        let bulkSnapMap = Dictionary(uniqueKeysWithValues: bulkFull.snapshots.map { ($0.path, ($0.allocatedBytes, $0.fileCount)) })
        #expect(bulkSnapMap.count == p0SnapMap.count)
        for (path, expected) in p0SnapMap {
            let actual = try #require(bulkSnapMap[path])
            #expect(actual.0 == expected.0)
            #expect(actual.1 == expected.1)
        }

        // 2. 深度截断对比
        let depthConfig = ScanConfiguration(maxDepth: 1)
        let p0Depth = try await p0.scan(rootURL: root, configuration: depthConfig)
        let bulkDepth = try await bulk.scan(rootURL: root, configuration: BulkScanConfiguration(base: depthConfig))
        try assertResultsConsistent(p0Depth, bulkDepth)
        #expect(bulkDepth.coverageScope == .depthTruncated)
        #expect(bulkDepth.snapshots.isEmpty)

        // 3. 局部子树重扫对比
        let p0Sub = try await p0.rescanSubtree(at: subDir)
        let bulkSub = try await bulk.rescanSubtree(at: subDir)
        try assertResultsConsistent(p0Sub, bulkSub)
        #expect(bulkSub.coverageScope == .subtreeOnly)
        #expect(bulkSub.snapshots.isEmpty)
    }

    @Test("Bulk 引擎在并发线程同步 I/O 区间严格执行 TN3150 并支持任务取消")
    func bulkEnforcesTN3150AndSupportsCancellation() async throws {
        let root = try makeTempDirectory(prefix: "bulk-tn3150-cancel")
        defer { try? FileManager.default.removeItem(at: root) }

        for dirIdx in 0..<40 {
            let dir = root.appendingPathComponent("dir-\(dirIdx)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            for fileIdx in 0..<10 {
                try Data(repeating: UInt8(fileIdx), count: 512)
                    .write(to: dir.appendingPathComponent("f-\(fileIdx).dat"))
            }
        }

        let baselinePolicy = try DatalessPolicyGuard.currentThreadMaterializationPolicy()
        let recorder = ThreadPolicyRecorder()
        let bulk = BulkScannerActor(policyObserver: { policy in
            recorder.record(policy)
        })

        let completed = try await bulk.scan(
            rootURL: root,
            configuration: BulkScanConfiguration(maxConcurrentDirectories: 6)
        )
        #expect(completed.status == .completed)
        let observed = recorder.snapshot()
        #expect(!observed.isEmpty)
        #expect(observed.allSatisfy { $0 == Int32(IOPOL_MATERIALIZE_DATALESS_FILES_OFF) })
        let afterPolicy = try DatalessPolicyGuard.currentThreadMaterializationPolicy()
        #expect(afterPolicy == baselinePolicy)

        // 取消测试
        let cancellableTask = Task {
            try await bulk.scan(
                rootURL: root,
                configuration: BulkScanConfiguration(
                    base: ScanConfiguration(yieldIntervalDirectories: 1),
                    maxConcurrentDirectories: 2
                ),
                onProgress: { _ in
                    await bulk.cancel()
                }
            )
        }
        let cancelledResult = try await cancellableTask.value
        #expect(cancelledResult.status == .cancelled)
        #expect(cancelledResult.coverageScope == .partialCancelled)
        #expect(cancelledResult.snapshots.isEmpty)
        #expect(await bulk.state == .idle)
    }

    @Test("Apple Silicon 合成夹具冷热对比基准（P0 vs Darwin getattrlistbulk 并发）")
    func benchmarkP0VsBulkOnSyntheticTree() async throws {
        let root = try makeTempDirectory(prefix: "bulk-benchmark")
        defer { try? FileManager.default.removeItem(at: root) }

        // 生成 250 个子目录 × 20 个文件 = 5,000 个普通文件 + 251 个目录（共 5,251 个节点）
        let dirCount = 250
        let filesPerDir = 20
        let samplePayload = Data(repeating: 0xAA, count: 4096)
        for d in 0..<dirCount {
            let sub = root.appendingPathComponent("bucket-\(d / 25)/dir-\(d)", isDirectory: true)
            try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
            for f in 0..<filesPerDir {
                try samplePayload.write(to: sub.appendingPathComponent("item-\(f).bin"))
            }
        }

        let p0 = ScannerActor()
        let bulk = BulkScannerActor()
        let bulkConfig = BulkScanConfiguration(maxConcurrentDirectories: 8)
        let clock = ContinuousClock()

        func measure(_ body: () async throws -> ScanResult) async throws -> (Duration, ScanResult) {
            let start = clock.now
            let result = try await body()
            return (clock.now - start, result)
        }

        // 冷启动第一轮
        let (p0Cold, p0ColdRes) = try await measure { try await p0.scan(rootURL: root) }
        let (bulkCold, bulkColdRes) = try await measure { try await bulk.scan(rootURL: root, configuration: bulkConfig) }
        try assertResultsConsistent(p0ColdRes, bulkColdRes)

        // 热缓存多轮均值（3 轮）
        var p0WarmTotal: Double = 0
        var bulkWarmTotal: Double = 0
        for _ in 0..<3 {
            let (d1, r1) = try await measure { try await p0.scan(rootURL: root) }
            let (d2, r2) = try await measure { try await bulk.scan(rootURL: root, configuration: bulkConfig) }
            try assertResultsConsistent(r1, r2)
            p0WarmTotal += Double(d1.components.seconds) + Double(d1.components.attoseconds) / 1e18
            bulkWarmTotal += Double(d2.components.seconds) + Double(d2.components.attoseconds) / 1e18
        }

        let p0ColdSec = Double(p0Cold.components.seconds) + Double(p0Cold.components.attoseconds) / 1e18
        let bulkColdSec = Double(bulkCold.components.seconds) + Double(bulkCold.components.attoseconds) / 1e18
        let p0WarmAvg = p0WarmTotal / 3.0
        let bulkWarmAvg = bulkWarmTotal / 3.0
        let coldSpeedup = bulkColdSec > 0 ? p0ColdSec / bulkColdSec : 0
        let warmSpeedup = bulkWarmAvg > 0 ? p0WarmAvg / bulkWarmAvg : 0

        let osVersion = ProcessInfo.processInfo.operatingSystemVersionString
        let cores = ProcessInfo.processInfo.activeProcessorCount
        print(
            """
            [SpaceGuard Benchmark] OS=\(osVersion) | Cores=\(cores) | Nodes=\(bulkColdRes.entries.count) | PhysicalBytes=\(bulkColdRes.deduplicatedAllocatedBytes)
            [SpaceGuard Benchmark] Cold: P0=\(String(format: "%.4f", p0ColdSec))s vs Bulk=\(String(format: "%.4f", bulkColdSec))s (Speedup=\(String(format: "%.2f", coldSpeedup))x)
            [SpaceGuard Benchmark] Warm(avg3): P0=\(String(format: "%.4f", p0WarmAvg))s vs Bulk=\(String(format: "%.4f", bulkWarmAvg))s (Speedup=\(String(format: "%.2f", warmSpeedup))x)
            """
        )

        #expect(bulkColdRes.entries.count == dirCount * filesPerDir + dirCount + 11)
        #expect(bulkWarmAvg > 0)
    }

    @Test("单条解析失败、名称越界与无效 UTF-8 必记 CoverageGap 且阻止发布完整基线")
    func malformedBulkBufferAndInvalidNameProduceCoverageGap() {
        let now = Date()

        // 1. 构造条目长度越界的损坏缓冲区
        var truncatedBuf = [UInt8](repeating: 0, count: 8)
        let badLen: UInt32 = 128
        withUnsafeBytes(of: badLen) { truncatedBuf.replaceSubrange(0..<4, with: $0) }
        let truncatedListing = truncatedBuf.withUnsafeBytes { raw in
            BulkAttrListReader.parseBulkBuffer(
                buffer: raw,
                entryCount: 1,
                directoryPath: "/tmp/corrupt",
                observedAt: now,
                extendedRequested: false,
                fallbackStatProvider: { _ in .failure(ENOENT) }
            )
        }
        #expect(truncatedListing.entryGaps.count == 1)
        #expect(truncatedListing.entryGaps[0].kind == .ioError)

        // 2. 构造有界非 UTF-8 名称（无 NUL 终止符且包含非法字节 0xFF）
        var badNameBuf = [UInt8](repeating: 0, count: 4 + MemoryLayout<attribute_set_t>.size + MemoryLayout<attrreference_t>.size + 4)
        let totalLen = UInt32(badNameBuf.count)
        var attrs = attribute_set_t()
        attrs.commonattr = attrgroup_t(ATTR_CMN_NAME)
        let refOffset = 4 + MemoryLayout<attribute_set_t>.size
        let nameRef = attrreference_t(attr_dataoffset: Int32(MemoryLayout<attrreference_t>.size), attr_length: 4)
        badNameBuf.replaceSubrange(0..<4, with: withUnsafeBytes(of: totalLen) { Array($0) })
        badNameBuf.replaceSubrange(4..<(4 + MemoryLayout<attribute_set_t>.size), with: withUnsafeBytes(of: attrs) { Array($0) })
        badNameBuf.replaceSubrange(refOffset..<(refOffset + MemoryLayout<attrreference_t>.size), with: withUnsafeBytes(of: nameRef) { Array($0) })
        let payloadStart = refOffset + MemoryLayout<attrreference_t>.size
        badNameBuf[payloadStart] = 0xFF
        badNameBuf[payloadStart + 1] = 0xFE
        badNameBuf[payloadStart + 2] = 0xFD
        badNameBuf[payloadStart + 3] = 0xFC

        let badNameListing = badNameBuf.withUnsafeBytes { raw in
            BulkAttrListReader.parseBulkBuffer(
                buffer: raw,
                entryCount: 1,
                directoryPath: "/tmp/corrupt",
                observedAt: now,
                extendedRequested: false,
                fallbackStatProvider: { _ in .failure(ENOENT) }
            )
        }
        #expect(badNameListing.entryGaps.count == 1)
        #expect(badNameListing.entryGaps[0].errnoCode == EILSEQ)

        // 确认经过 BulkScanAccumulator 归并后绝不发布完整快照
        var acc = BulkScanAccumulator(
            rootPath: "/tmp/corrupt",
            scanID: nil,
            startedAt: now,
            batchSize: 100,
            isSubtreeRescan: false
        )
        for gap in badNameListing.entryGaps {
            acc.addGap(gap)
        }
        let result = acc.finalizeResult(
            rootVolumeID: 1,
            status: .completed,
            cancelled: false,
            failed: false,
            finishedAt: now,
            snapshotMinBytes: 0
        )
        #expect(result.coverageScope == .partialWithGaps)
        #expect(result.isBaselineSnapshotEligible == false)
        #expect(result.snapshots.isEmpty)
        #expect(result.inaccessibleCount == 1)
    }

    @Test("缺失批量属性时通过 fstatat 补取真实元数据，补取失败则严格标未知不可访问")
    func missingBulkAttributesFallbackToFstatatOrConservativeUnknown() {
        let now = Date()
        let nameBytes = Array("missing.bin\0".utf8)
        let headerSize = 4 + MemoryLayout<attribute_set_t>.size + MemoryLayout<attrreference_t>.size + MemoryLayout<UInt32>.size
        var buf = [UInt8](repeating: 0, count: headerSize + nameBytes.count)

        let totalLen = UInt32(buf.count)
        var attrs = attribute_set_t()
        // 故意只返回 NAME 和 OBJTYPE（缺失 DEVID、FILEID、FLAGS、LINKCOUNT、ALLOCSIZE、DATALENGTH）
        attrs.commonattr = attrgroup_t(ATTR_CMN_NAME) | attrgroup_t(ATTR_CMN_OBJTYPE)
        let refOffset = 4 + MemoryLayout<attribute_set_t>.size
        let objTypeOffset = refOffset + MemoryLayout<attrreference_t>.size
        let nameRef = attrreference_t(attr_dataoffset: Int32(MemoryLayout<attrreference_t>.size + MemoryLayout<UInt32>.size), attr_length: UInt32(nameBytes.count))

        buf.replaceSubrange(0..<4, with: withUnsafeBytes(of: totalLen) { Array($0) })
        buf.replaceSubrange(4..<(4 + MemoryLayout<attribute_set_t>.size), with: withUnsafeBytes(of: attrs) { Array($0) })
        buf.replaceSubrange(refOffset..<(refOffset + MemoryLayout<attrreference_t>.size), with: withUnsafeBytes(of: nameRef) { Array($0) })
        buf.replaceSubrange(objTypeOffset..<(objTypeOffset + 4), with: withUnsafeBytes(of: UInt32(VREG.rawValue)) { Array($0) })
        buf.replaceSubrange(headerSize..<buf.count, with: nameBytes)

        // 场景 A：fstatat 成功补取真实元数据
        var fakeStat = stat()
        fakeStat.st_dev = 77
        fakeStat.st_ino = 998877
        fakeStat.st_mode = mode_t(S_IFREG | 0o644)
        fakeStat.st_nlink = 1
        fakeStat.st_size = 12345
        fakeStat.st_blocks = 32 // 16384 字节

        let recovered = buf.withUnsafeBytes { raw in
            BulkAttrListReader.parseBulkBuffer(
                buffer: raw,
                entryCount: 1,
                directoryPath: "/tmp/fallback",
                observedAt: now,
                extendedRequested: true,
                fallbackStatProvider: { _ in .success(fakeStat) }
            )
        }
        #expect(recovered.entryGaps.isEmpty)
        #expect(recovered.entries.count == 1)
        let item = recovered.entries[0]
        #expect(item.identity == FileIdentity(volumeID: 77, fileID: 998877))
        #expect(item.logicalBytes == 12345)
        #expect(item.allocatedBytes == 32 * 512)
        #expect(item.permissionState == .accessible)
        #expect(item.cloneStatus == .unknown)

        // 场景 B：fstatat 补取失败（EACCES）时严禁填 0/1 标可访问，必须标记为拒绝/未知
        let denied = buf.withUnsafeBytes { raw in
            BulkAttrListReader.parseBulkBuffer(
                buffer: raw,
                entryCount: 1,
                directoryPath: "/tmp/fallback",
                observedAt: now,
                extendedRequested: true,
                fallbackStatProvider: { _ in .failure(EACCES) }
            )
        }
        #expect(denied.entries.count == 1)
        #expect(denied.entries[0].permissionState == .denied)
        #expect(denied.entries[0].datalessState == .unknown)
        #expect(denied.entries[0].cloneStatus == .unknown)
    }

    @Test("并发目录任务打开后核对身份锚点，发现不匹配立即中止枚举")
    func directoryAnchorMismatchAbortsEnumerationWithCoverageGap() throws {
        let root = try makeTempDirectory(prefix: "bulk-anchor")
        defer { try? FileManager.default.removeItem(at: root) }

        try Data("secret".utf8).write(to: root.appendingPathComponent("inside.txt"))
        let meta = try BulkAttrListReader.sampleRootMetadata(at: root.path, observedAt: Date()).get()

        // 故意传入错误的 fileID，模拟入队后目录被替换为其他 inode
        let mismatchedAnchor = BulkDirectoryAnchor(
            path: root.path,
            expectedIdentity: FileIdentity(volumeID: meta.identity.volumeID, fileID: meta.identity.fileID &+ 999),
            expectedRootVolumeID: meta.identity.volumeID,
            followMountPoints: false
        )

        let result = BulkAttrListReader.listDirectory(anchor: mismatchedAnchor, observedAt: Date())
        switch result {
        case .success:
            Issue.record("预期锚点不匹配时应立即中止并返回错误，不应枚举子项")
        case let .failure(error):
            guard case let .systemCallFailed(operation, _, errnoCode) = error else {
                Issue.record("错误类型不符合预期：\(error)")
                return
            }
            #expect(operation == "fstat.anchorMismatch")
            #expect(errnoCode == EBADF)
        }
    }

    @Test("补采属性与批量结果身份或类型冲突时立即中止合并并记 CoverageGap")
    func fallbackStatConflictAbortsMergeWithCoverageGap() {
        let now = Date()
        let nameBytes = Array("conflict.bin\0".utf8)
        let commonHeaderSize = 4 + MemoryLayout<attribute_set_t>.size + MemoryLayout<attrreference_t>.size
            + MemoryLayout<dev_t>.size + MemoryLayout<UInt32>.size + MemoryLayout<UInt64>.size
        var buf = [UInt8](repeating: 0, count: commonHeaderSize + nameBytes.count)

        let totalLen = UInt32(buf.count)
        var attrs = attribute_set_t()
        // 返回 NAME + DEVID + OBJTYPE + FILEID，故意缺失 fileattr 触发 fstatat 补采
        var commonMask: attrgroup_t = attrgroup_t(ATTR_CMN_NAME)
        commonMask |= attrgroup_t(ATTR_CMN_DEVID)
        commonMask |= attrgroup_t(ATTR_CMN_OBJTYPE)
        commonMask |= attrgroup_t(ATTR_CMN_FILEID)
        attrs.commonattr = commonMask

        var cursor = 4
        buf.replaceSubrange(0..<4, with: withUnsafeBytes(of: totalLen) { Array($0) })
        buf.replaceSubrange(cursor..<(cursor + MemoryLayout<attribute_set_t>.size), with: withUnsafeBytes(of: attrs) { Array($0) })
        cursor += MemoryLayout<attribute_set_t>.size

        let dataOffset = Int32(commonHeaderSize - cursor)
        let nameRef = attrreference_t(attr_dataoffset: dataOffset, attr_length: UInt32(nameBytes.count))
        buf.replaceSubrange(cursor..<(cursor + MemoryLayout<attrreference_t>.size), with: withUnsafeBytes(of: nameRef) { Array($0) })
        cursor += MemoryLayout<attrreference_t>.size

        buf.replaceSubrange(cursor..<(cursor + MemoryLayout<dev_t>.size), with: withUnsafeBytes(of: dev_t(77)) { Array($0) })
        cursor += MemoryLayout<dev_t>.size
        buf.replaceSubrange(cursor..<(cursor + 4), with: withUnsafeBytes(of: UInt32(VREG.rawValue)) { Array($0) })
        cursor += 4
        buf.replaceSubrange(cursor..<(cursor + 8), with: withUnsafeBytes(of: UInt64(100)) { Array($0) })
        buf.replaceSubrange(commonHeaderSize..<buf.count, with: nameBytes)

        var mismatchedStat = stat()
        mismatchedStat.st_dev = 77
        mismatchedStat.st_ino = 999 // inode 冲突！
        mismatchedStat.st_mode = mode_t(S_IFREG | 0o644)
        mismatchedStat.st_nlink = 1

        let outcome = buf.withUnsafeBytes { raw in
            BulkAttrListReader.parseBulkBuffer(
                buffer: raw,
                entryCount: 1,
                directoryPath: "/tmp/conflict",
                observedAt: now,
                extendedRequested: false,
                fallbackStatProvider: { _ in .success(mismatchedStat) }
            )
        }
        #expect(outcome.entries.isEmpty)
        #expect(outcome.entryGaps.count == 1)
        #expect(outcome.entryGaps[0].kind == .ioError)
        #expect(outcome.entryGaps[0].errnoCode == EBADF)
    }

    @Test("批量结果缺少完整身份时完全采用 fstatat 单次采样，绝不混拼且共享状态保守未知")
    func fallbackStatWithoutFullBulkIdentityUsesPureStatAndUnknownClone() {
        let now = Date()
        let nameBytes = Array("purestat.bin\0".utf8)
        let fixedPart = 4 + MemoryLayout<attribute_set_t>.size + MemoryLayout<attrreference_t>.size
            + MemoryLayout<UInt32>.size + MemoryLayout<UInt32>.size + MemoryLayout<UInt64>.size
        var buf = [UInt8](repeating: 0, count: fixedPart + nameBytes.count)

        let totalLen = UInt32(buf.count)
        var attrs = attribute_set_t()
        // 缺少 DEVID 与 FILEID，但携带了 FLAGS=SF_DATALESS 与 forkattr EXT_FLAGS=0（验证绝不混拼）
        attrs.commonattr = attrgroup_t(ATTR_CMN_NAME) | attrgroup_t(ATTR_CMN_OBJTYPE) | attrgroup_t(ATTR_CMN_FLAGS)
        attrs.forkattr = attrgroup_t(ATTR_CMNEXT_EXT_FLAGS)

        var cursor = 4
        buf.replaceSubrange(0..<4, with: withUnsafeBytes(of: totalLen) { Array($0) })
        buf.replaceSubrange(cursor..<(cursor + MemoryLayout<attribute_set_t>.size), with: withUnsafeBytes(of: attrs) { Array($0) })
        cursor += MemoryLayout<attribute_set_t>.size

        let nameRef = attrreference_t(attr_dataoffset: Int32(fixedPart - cursor), attr_length: UInt32(nameBytes.count))
        buf.replaceSubrange(cursor..<(cursor + MemoryLayout<attrreference_t>.size), with: withUnsafeBytes(of: nameRef) { Array($0) })
        cursor += MemoryLayout<attrreference_t>.size

        buf.replaceSubrange(cursor..<(cursor + 4), with: withUnsafeBytes(of: UInt32(VREG.rawValue)) { Array($0) })
        cursor += 4
        buf.replaceSubrange(cursor..<(cursor + 4), with: withUnsafeBytes(of: UInt32(SF_DATALESS)) { Array($0) })
        cursor += 4
        buf.replaceSubrange(cursor..<(cursor + 8), with: withUnsafeBytes(of: UInt64(0)) { Array($0) })
        buf.replaceSubrange(fixedPart..<buf.count, with: nameBytes)

        var pureStat = stat()
        pureStat.st_dev = 88
        pureStat.st_ino = 5566
        pureStat.st_mode = mode_t(S_IFREG | 0o644)
        pureStat.st_flags = 0 // fstatat 显示本地驻留，绝不混拼批量的 SF_DATALESS
        pureStat.st_nlink = 1
        pureStat.st_size = 2048
        pureStat.st_blocks = 8

        let outcome = buf.withUnsafeBytes { raw in
            BulkAttrListReader.parseBulkBuffer(
                buffer: raw,
                entryCount: 1,
                directoryPath: "/tmp/pure",
                observedAt: now,
                extendedRequested: true,
                fallbackStatProvider: { _ in .success(pureStat) }
            )
        }
        #expect(outcome.entryGaps.isEmpty)
        #expect(outcome.entries.count == 1)
        let entry = outcome.entries[0]
        #expect(entry.identity == FileIdentity(volumeID: 88, fileID: 5566))
        #expect(entry.datalessState == .local)
        #expect(entry.cloneStatus == .unknown)
        #expect(entry.logicalBytes == 2048)
        #expect(entry.allocatedBytes == 8 * 512)
    }

    /// 构造隔离双层临时目录并将 `BulkScannerActor` 确定性推进至已登记暂停态；失败时负责取消任务、恢复空闲态并移除临时目录，成功时将所有权移交调用方。
    private func startPausedBulkScan(
        prefix: String,
        gateTimeoutSeconds: Double = 2.0,
        notifyPauseWaiter: Bool = true,
        onRootCreated: ((URL, BulkScannerActor) -> Void)? = nil
    ) async throws -> (root: URL, bulk: BulkScannerActor, scanTask: Task<ScanResult, Error>) {
        let root = try makeTempDirectory(prefix: prefix)
        var scanTask: Task<ScanResult, Error>?
        var bulk: BulkScannerActor?

        let firstProgressEntered = BoundedScannerGate<Void>(label: "\(prefix)-first-progress")
        let releaseFirstProgress = BoundedScannerGate<Void>(label: "\(prefix)-release-progress")
        let pauseWaiterRegistered = BoundedScannerGate<Void>(label: "\(prefix)-pause-registered")

        do {
            let sub = root.appendingPathComponent("sub", isDirectory: true)
            try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
            try Data(repeating: 0x1A, count: 4096).write(to: root.appendingPathComponent("root.bin"))
            try Data(repeating: 0x2B, count: 4096).write(to: sub.appendingPathComponent("child.bin"))

            let createdBulk = BulkScannerActor(
                policyObserver: nil,
                onPauseWaiterRegistered: {
                    if notifyPauseWaiter {
                        pauseWaiterRegistered.finish(.success(()))
                    }
                }
            )
            bulk = createdBulk
            onRootCreated?(root, createdBulk)

            let createdTask = Task {
                try await createdBulk.scan(
                    rootURL: root,
                    configuration: BulkScanConfiguration(
                        base: ScanConfiguration(yieldIntervalDirectories: 1),
                        maxConcurrentDirectories: 1
                    ),
                    onProgress: { _ in
                        if firstProgressEntered.finish(.success(())) {
                            _ = try? await releaseFirstProgress.wait(timeoutSeconds: gateTimeoutSeconds)
                        }
                    }
                )
            }
            scanTask = createdTask

            try await firstProgressEntered.wait(timeoutSeconds: gateTimeoutSeconds)
            await createdBulk.pause()
            releaseFirstProgress.finish(.success(()))
            try await pauseWaiterRegistered.wait(timeoutSeconds: gateTimeoutSeconds)
            guard await createdBulk.state == .paused else {
                throw ScannerTestGateError.timedOut("\(prefix)-unexpected-state")
            }

            return (root, createdBulk, createdTask)
        } catch {
            firstProgressEntered.finish(.success(()))
            releaseFirstProgress.finish(.success(()))
            pauseWaiterRegistered.finish(.success(()))
            scanTask?.cancel()
            await bulk?.cancel()
            _ = await scanTask?.result
            try? FileManager.default.removeItem(at: root)
            throw error
        }
    }

    @Test("Bulk 引擎暂停后恢复可完整完成扫描且状态归零")
    func bulkPauseAndResumeCompletesWithoutDataLoss() async throws {
        let (root, bulk, scanTask) = try await startPausedBulkScan(prefix: "bulk-pause-resume")
        defer {
            scanTask.cancel()
            try? FileManager.default.removeItem(at: root)
        }

        await bulk.resume()
        let result = try await scanTask.value
        #expect(result.status == .completed)
        #expect(!result.snapshots.isEmpty)
        #expect(result.entries.count >= 2)
        #expect(await bulk.state == .idle)
    }

    @Test("Bulk 引擎暂停中外部任务取消可唤醒等待并支持同实例继续扫描")
    func bulkExternalTaskCancellationWakesPausedScanAndAllowsNextScan() async throws {
        let (root, bulk, scanTask) = try await startPausedBulkScan(prefix: "bulk-pause-cancel")
        defer {
            scanTask.cancel()
            try? FileManager.default.removeItem(at: root)
        }

        scanTask.cancel()
        let cancelledResult = try await scanTask.value
        #expect(cancelledResult.status == .cancelled)
        #expect(cancelledResult.coverageScope == .partialCancelled)
        #expect(cancelledResult.snapshots.isEmpty)
        #expect(await bulk.state == .idle)

        let nextResult = try await bulk.scan(
            rootURL: root,
            configuration: BulkScanConfiguration(maxConcurrentDirectories: 2)
        )
        #expect(nextResult.status == .completed)
        #expect(!nextResult.entries.isEmpty)
        #expect(await bulk.state == .idle)
    }

    @Test("Bulk 暂停辅助器在同步门失败时立即取消任务、恢复空闲态并清理临时夹具")
    func bulkStartPausedScanFailureCleansUpTaskAndFixture() async throws {
        var createdRoot: URL?
        var createdBulk: BulkScannerActor?

        do {
            _ = try await startPausedBulkScan(
                prefix: "bulk-pause-failure-cleanup",
                gateTimeoutSeconds: 0.05,
                notifyPauseWaiter: false,
                onRootCreated: { root, bulk in
                    createdRoot = root
                    createdBulk = bulk
                }
            )
            Issue.record("预期在 pauseWaiterRegistered 超时时抛出错误")
        } catch let error as ScannerTestGateError {
            guard case .timedOut = error else {
                Issue.record("期望超时错误，实际为: \(error)")
                return
            }
        }

        let root = try #require(createdRoot)
        let bulk = try #require(createdBulk)
        #expect(!FileManager.default.fileExists(atPath: root.path))
        #expect(await bulk.state == .idle)
    }

    @Test("Bulk 引擎在最终进度回调期间取消绝不发布污染基线的快照")
    func bulkCancellingDuringFinalProgressCallbackNeverPublishesBaselineSnapshots() async throws {
        let root = try makeTempDirectory(prefix: "bulk-final-progress-cancel")
        try Data(repeating: 0x3C, count: 4096).write(to: root.appendingPathComponent("payload.bin"))

        let dbURL = root.appendingPathComponent("spaceguard-test.sqlite")
        let storage = try StorageActor(databaseURL: dbURL)
        let bulk = BulkScannerActor()

        let finalProgressEntered = BoundedScannerGate<Void>(label: "bulk-final-progress")
        let releaseAfterCancel = BoundedScannerGate<Void>(label: "bulk-release-after-cancel")
        let scanTask = Task {
            try await bulk.scan(
                rootURL: root,
                configuration: BulkScanConfiguration(
                    base: ScanConfiguration(yieldIntervalDirectories: 100),
                    maxConcurrentDirectories: 1
                ),
                storage: storage,
                onProgress: { _ in
                    if finalProgressEntered.finish(.success(())) {
                        _ = try? await releaseAfterCancel.wait()
                    }
                }
            )
        }

        let result: ScanResult
        do {
            try await finalProgressEntered.wait()
            scanTask.cancel()
            releaseAfterCancel.finish(.success(()))
            result = try await scanTask.value
        } catch {
            finalProgressEntered.finish(.success(()))
            releaseAfterCancel.finish(.success(()))
            scanTask.cancel()
            await bulk.cancel()
            _ = await scanTask.result
            try? await storage.close()
            try? FileManager.default.removeItem(at: root)
            throw error
        }

        #expect(result.status == .cancelled)
        #expect(result.coverageScope == .partialCancelled)
        #expect(result.isBaselineSnapshotEligible == false)
        #expect(result.snapshots.isEmpty)
        #expect(await bulk.state == .idle)

        if let scanID = result.scanID {
            let storedScan = try await storage.scan(id: scanID)
            #expect(storedScan?.status == .cancelled)
        }
        let rootMeta = try BulkAttrListReader.sampleRootMetadata(at: root.path, observedAt: Date()).get()
        let snapshots = try await storage.snapshots(for: rootMeta.identity)
        #expect(snapshots.isEmpty)

        try? await storage.close()
        try? FileManager.default.removeItem(at: root)
    }
}
