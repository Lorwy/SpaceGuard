import CryptoKit
import Darwin
import Foundation
import SpaceGuardCore
import SpaceGuardDedupe
import SpaceGuardScanner
import Testing

struct SelectedDirectoryDedupeIntegrationTests {
    @Test("选定目录的实际扫描、首尾预哈希与完整摘要仅合并相同内容")
    func readsOnlyObservedOrdinaryFiles() async throws {
        try await withFixture { scan in
            let outcome = await scan.pipeline.runBoundedBatch(
                entries: scan.entries, coverage: .verifiedCompleteSelection,
                budget: .init(candidateLimit: 3, logicalByteLimit: 3 * 16_384)
            )
            guard case let .complete(report) = outcome else {
                Issue.record("完整合成范围和正常授权应得到完整结果：\(outcome)")
                return
            }
            #expect(report.stage1CandidateCount == 3)
            #expect(report.stage2BucketCount == 1)
            #expect(report.stage3PreHashBucketCount == 1)
            #expect(report.skippedEntries.isEmpty)
            let group = try #require(report.groups.first)
            #expect(report.groups.count == 1)
            #expect(Set(group.clusters.flatMap(\.paths)) == Set(scan.matchingPaths))
            #expect(group.sha256Hex == scan.expectedSHA256)
            #expect(scan.reads.count == 6, "三个候选各完成一次预哈希和一次完整哈希")
        }
    }

    @Test("候选数或逻辑字节预算不足时不会进入任何只读借用")
    func budgetStopsBeforeBorrowing() async throws {
        try await withFixture { scan in
            let candidateLimited = await scan.pipeline.runBoundedBatch(
                entries: scan.entries, coverage: .verifiedCompleteSelection, budget: .init(candidateLimit: 2)
            )
            let byteLimited = await scan.pipeline.runBoundedBatch(
                entries: scan.entries, coverage: .verifiedCompleteSelection, budget: .init(logicalByteLimit: 3 * 16_384 - 1)
            )
            #expect(candidateLimited == .budgetExceeded(.candidateCount))
            #expect(byteLimited == .budgetExceeded(.logicalBytes))
            #expect(scan.reads.count == 0)
        }
    }

    @Test("已签发许可在会话结束后不能进入同步借用，不报告完整零重复")
    func endedSessionDoesNotBorrow() async throws {
        try await withFixture { scan in
            scan.sampler.endContentObservation()
            let outcome = await scan.pipeline.runBoundedBatch(
                entries: scan.entries, coverage: .verifiedCompleteSelection
            )
            #expect(outcome == .partial(confirmedGroups: [], reasons: [.candidatesNotVerified]))
            #expect(scan.reads.count == 0)
        }
    }

    private func withFixture(_ body: (FixtureScan) async throws -> Void) async throws {
        let canonicalParent = try #require(realpath(FileManager.default.temporaryDirectory.path, nil))
        defer { free(canonicalParent) }
        let root = URL(fileURLWithPath: String(cString: canonicalParent), isDirectory: true)
            .appendingPathComponent("spaceguard-selected-dedupe-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }

        let ordinary = Data(repeating: 0x57, count: 16_384)
        var differentMiddle = ordinary
        differentMiddle[8_192] = 0x86
        let paths = try [ordinary, ordinary, differentMiddle].enumerated().map { index, bytes in
            let file = root.appendingPathComponent("fixture-\(index).bin")
            try bytes.write(to: file, options: .withoutOverwriting)
            return file.path
        }
        let sampler = try SelectedDirectorySampler(selectedDirectoryURL: root, enableContentObservation: true)
        defer { sampler.endContentObservation() }
        let result = try await ScannerActor(sampler: sampler).scan(rootURL: root, storage: nil)
        try #require(result.status == .completed)
        let observed = result.entries.filter { $0.node.fileType == .regularFile }
        // 此处只认证已知全部由本测试创建的普通文件集合，不推断任意目录的覆盖率。
        try #require(observed.count == paths.count && Set(observed.map(\.node.path)) == Set(paths))
        let permits = try observed.map { entry in
            // 夹具路径位于显式选取的新建本地目录；Scanner 的许可复核才是实际读取门禁。
            let candidate = DedupeCandidateEntry(scannedEntry: entry, resolvedPath: entry.node.path)
            return (candidate, try #require(sampler.contentReadPermit(for: entry)))
        }
        let reads = BorrowCounter()
        let reader = FixtureReader(sampler: sampler, permits: Dictionary(uniqueKeysWithValues: permits), reads: reads)
        let pipeline = DedupePipelineActor(
            contentReader: reader, denylist: HardcodedDenylist(homeDirectory: root.appendingPathComponent("unused").path),
            sampleByteCount: 4096, streamChunkSize: 2048
        )
        let sha = SHA256.hash(data: ordinary).map { String(format: "%02x", $0) }.joined()
        try await body(FixtureScan(sampler: sampler, pipeline: pipeline, entries: permits.map(\.0),
                                   expectedSHA256: sha, matchingPaths: Array(paths.prefix(2)), reads: reads))
    }

    private struct FixtureScan {
        let sampler: SelectedDirectorySampler
        let pipeline: DedupePipelineActor
        let entries: [DedupeCandidateEntry]
        let expectedSHA256: String
        let matchingPaths: [String]
        let reads: BorrowCounter
    }

    private final class BorrowCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var calls = 0

        var count: Int { lock.withLock { calls } }
        func record() { lock.withLock { calls += 1 } }
    }

    private struct FixtureReader: DedupeContentReading {
        let sampler: SelectedDirectorySampler
        let permits: [DedupeCandidateEntry: SelectedDirectoryFileReadPermit]
        let reads: BorrowCounter

        func readPreHash(entry: DedupeCandidateEntry, sampleByteCount: Int) throws -> String {
            try withReader(for: entry) { try $0.readPreHash(entry: entry, sampleByteCount: sampleByteCount) }
        }

        func readFullSHA256(entry: DedupeCandidateEntry, chunkSize: Int) throws -> String {
            try withReader(for: entry) { try $0.readFullSHA256(entry: entry, chunkSize: chunkSize) }
        }

        private func withReader(
            for entry: DedupeCandidateEntry, _ digest: (DescriptorDedupeContentReader) throws -> String
        ) throws -> String {
            guard let permit = permits[entry] else {
                throw SpaceGuardError.permissionDenied(path: entry.path, errnoCode: EACCES)
            }
            return try sampler.withObservedRegularFileDescriptor(permit) { fd in
                reads.record()
                // 同步完成哈希，只返回摘要；读取器和它拥有的副本均不离开这一借用。
                let capability = try AuthorizedDedupeReadCapability(borrowingVerifiedDescriptor: fd, expected: entry)
                return try digest(DescriptorDedupeContentReader { _ in capability })
            }
        }
    }
}
