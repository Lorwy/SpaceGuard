import Foundation
import SpaceGuardCore
import Testing
@testable import SpaceGuardDedupe

struct DedupeBatchCoverageTests {
    @Test("默认停用和取消不能产生完整零重复报告")
    func defaultAndCancelledAreDistinct() async {
        let entries = [candidate(1, bytes: 64), candidate(2, bytes: 64)]
        let defaultBatch = await DedupePipelineActor().runBoundedBatch(entries: entries, coverage: .verifiedCompleteSelection)
        #expect(defaultBatch == .contentReaderUnavailable)
        let options = DedupePipelineActor(contentReader: MemoryReader(cancelOnFullHash: true))
        let cancelled = await Task.detached {
            await options.runBoundedBatch(entries: entries, coverage: .verifiedCompleteSelection)
        }.value
        #expect(cancelled == .cancelled)
    }

    @Test("预算在任何哈希前拒绝整批，边界精确等于上限时允许")
    func budgetRejectsWholeBatchWithoutReading() async {
        let entries = [candidate(1, bytes: 64), candidate(2, bytes: 64)]
        let rejecting = DedupePipelineActor(contentReader: MemoryReader(rejectUnexpectedInvocation: true))
        let count = await rejecting.runBoundedBatch(
            entries: entries, coverage: .verifiedCompleteSelection, budget: .init(candidateLimit: 1)
        )
        let bytes = await rejecting.runBoundedBatch(
            entries: entries, coverage: .verifiedCompleteSelection, budget: .init(logicalByteLimit: 127)
        )
        #expect(count == .budgetExceeded(.candidateCount))
        #expect(bytes == .budgetExceeded(.logicalBytes))
        let admitted = await DedupePipelineActor(contentReader: MemoryReader()).runBoundedBatch(
            entries: entries, coverage: .verifiedCompleteSelection, budget: .init(candidateLimit: 2, logicalByteLimit: 128)
        )
        guard case let .complete(report) = admitted else {
            Issue.record("等于预算上限的批次应可以完成")
            return
        }
        #expect(report.groups.count == 1)
        #expect(DedupeBatchBudget(candidateLimit: Int.max, logicalByteLimit: Int64.max).candidateLimit == 4_096)
    }

    @Test("可信范围才能声称无重复，范围未知时零组不等于零重复")
    func completedNoDuplicatesVersusUnknownScope() async {
        let entries = [candidate(1, bytes: 20), candidate(2, bytes: 30)]
        let pipeline = DedupePipelineActor(contentReader: MemoryReader(rejectUnexpectedInvocation: true))
        let complete = await pipeline.runBoundedBatch(entries: entries, coverage: .verifiedCompleteSelection)
        guard case let .complete(report) = complete else {
            Issue.record("不同大小的可信候选在无需读内容时仍可完成")
            return
        }
        #expect(report.groups.isEmpty)
        #expect(report.totalEstimatedReclaimableBytes == 0)
        let unknown = await pipeline.runBoundedBatch(entries: entries, coverage: .incompleteOrUnverifiedSelection)
        #expect(unknown == .partial(confirmedGroups: [], reasons: [.upstreamIncompleteOrUnverified]))
    }

    @Test("任一无授权或无法核验的候选使总口径未知，只保留已经确认的重复组")
    func unverifiedAndUnreadableNeverBecomeComplete() async throws {
        let entries = [
            candidate(1, bytes: 64), candidate(2, bytes: 64), candidate(3, bytes: 64),
            candidate(4, bytes: 64, hasMetadata: false),
        ]
        let result = await DedupePipelineActor(contentReader: MemoryReader(unavailableID: 3)).runBoundedBatch(
            entries: entries, coverage: .verifiedCompleteSelection
        )
        guard case let .partial(groups, reasons) = result else {
            Issue.record("有证据缺口的批次必须为局部")
            return
        }
        #expect(reasons == [.candidatesNotVerified])
        let group = try #require(groups.first)
        #expect(groups.count == 1)
        #expect(group.clusters.map(\.identity.fileID) == [1, 2])
        #expect(group.estimatedReclaimableBytes == nil)
    }

    @Test("不可量化或由提供者生成的过大分配数据不会溢出并假报有效")
    func invalidAllocationFactsStayUnknown() async {
        let pipeline = DedupePipelineActor(contentReader: MemoryReader(rejectUnexpectedInvocation: true))
        let invalid = await pipeline.runBoundedBatch(
            entries: [candidate(1, bytes: 64, allocated: -1)], coverage: .verifiedCompleteSelection
        )
        let unrepresentable = await pipeline.runBoundedBatch(
            entries: [candidate(1, bytes: 64, allocated: Int64.max),
                      candidate(2, bytes: 64, allocated: 1)], coverage: .verifiedCompleteSelection
        )
        #expect(invalid == .partial(confirmedGroups: [], reasons: [.invalidCandidateFacts]))
        #expect(unrepresentable == .partial(confirmedGroups: [], reasons: [.invalidCandidateFacts]))
        let inconsistent = await pipeline.runBoundedBatch(
            entries: [candidate(1, bytes: 64), candidate(1, bytes: 65)], coverage: .verifiedCompleteSelection
        )
        #expect(inconsistent == .partial(confirmedGroups: [], reasons: [.invalidCandidateFacts]))
    }

    private func candidate(_ id: UInt64, bytes: Int64, allocated: Int64 = 64, hasMetadata: Bool = true) -> DedupeCandidateEntry {
        let tag = "/synthetic-dedupe/fixture-\(id)"
        return .init(identity: .init(volumeID: 12, fileID: id), path: tag, resolvedPath: tag,
                     entryType: .regularFile, logicalBytes: bytes, allocatedBytes: allocated,
                     permissionState: .accessible, datalessState: .local,
                     modifiedAt: hasMetadata ? Date(timeIntervalSince1970: 1_700_000_000) : nil,
                     linkCount: 1, cloneStatus: .exclusive)
    }

    private struct MemoryReader: DedupeContentReading {
        var rejectUnexpectedInvocation = false
        var cancelOnFullHash = false
        var unavailableID: UInt64?

        func readPreHash(entry: DedupeCandidateEntry, sampleByteCount: Int) throws -> String {
            try validate(entry)
            return "memory-prehash"
        }

        func readFullSHA256(entry: DedupeCandidateEntry, chunkSize: Int) throws -> String {
            try validate(entry)
            if cancelOnFullHash {
                withUnsafeCurrentTask { $0?.cancel() }
                throw SpaceGuardError.cancelled
            }
            return String(repeating: "a", count: 64)
        }

        private func validate(_ entry: DedupeCandidateEntry) throws {
            if rejectUnexpectedInvocation { Issue.record("此用例不得调用内容读取器") }
            if entry.identity.fileID == unavailableID {
                throw SpaceGuardError.permissionDenied(path: entry.path, errnoCode: EACCES)
            }
        }
    }
}
