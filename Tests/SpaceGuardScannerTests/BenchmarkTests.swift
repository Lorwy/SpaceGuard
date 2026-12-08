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
}
