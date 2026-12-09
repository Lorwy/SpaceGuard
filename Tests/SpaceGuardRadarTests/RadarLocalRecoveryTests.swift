import Foundation
import SpaceGuardCore
@testable import SpaceGuardRadar
import SpaceGuardScanner
import Testing

private struct LocalRecoveryFixture {
    private let container: URL
    let scope: RadarVolumeScope
    let journal: URL
    let root: RadarRecoveryRoot
    let sampler = LocalPosixFileSystemSampler()

    init() throws {
        let manager = FileManager.default
        container = manager.temporaryDirectory.appendingPathComponent("radar-recovery-" + UUID().uuidString,
                                                                       isDirectory: true)
        let watched = container.appendingPathComponent("watch", isDirectory: true)
        journal = container.appendingPathComponent("journal", isDirectory: true)
        for directory in [container, watched, journal] {
            try manager.createDirectory(at: directory, withIntermediateDirectories: false,
                                        attributes: [.posixPermissions: 0o700])
        }
        let leaves = watched.appendingPathComponent("subtree", isDirectory: true)
        try manager.createDirectory(at: leaves, withIntermediateDirectories: false)
        try Data(repeating: 0x57, count: 65_536).write(to: leaves.appendingPathComponent("fixture.bin"))
        let path = sampler.canonicalizeRootPath(watched.path)
        let sample = try sampler.sampleMetadata(at: path, observedAt: Date()).get()
        let watchedScope = try RadarVolumeScope(volumeID: UUID(), rootPath: path, deviceRelativePath: path)
        scope = watchedScope
        root = try RadarRecoveryRoot(scope: watchedScope, identity: sample.identity)
    }

    func cleanup() { try? FileManager.default.removeItem(at: container) }

    func trackerWithLostHistory() async throws -> RadarLiveTracker {
        let tracker = try RadarLiveTracker(scope: scope, journalDirectory: journal)
        try await tracker.beginCapture()
        _ = try await tracker.ingest(.changes([RadarChange(eventID: 21, path: scope.rootPath + "/known.txt")]))
        _ = try await tracker.ingest(.historyLost(.nativeOverflow))
        return tracker
    }

    func journalBytes() throws -> Data {
        try Data(contentsOf: journal.appendingPathComponent("radar-state-v1.json"))
    }
}

private struct UnreadableRecoveryListing: FileSystemSampling {
    let base: LocalPosixFileSystemSampler

    func canonicalizeRootPath(_ path: String) -> String { base.canonicalizeRootPath(path) }

    func sampleMetadata(at path: String, observedAt: Date) -> Result<PosixSampledMetadata, SpaceGuardError> {
        base.sampleMetadata(at: path, observedAt: observedAt)
    }

    func listDirectory(at path: String, observedAt: Date) -> Result<[PosixSampledMetadata], SpaceGuardError> {
        // 用替身模拟缺口，不修改权限或实际访问任何其它范围。
        .failure(.permissionDenied(path: path, errnoCode: 13))
    }

    func volumeUUID(for path: String) -> UUID? { nil }
}

@Suite(.timeLimit(.minutes(1)))
struct RadarLocalRecoveryTests {
    @Test func realLocalRescanIsReadOnlyRepeatableAndCannotAdvanceCheckpoint() async throws {
        let fixture = try LocalRecoveryFixture()
        defer { fixture.cleanup() }
        let tracker = try await fixture.trackerWithLostHistory()
        let recovery = RadarLocalRecovery(tracker: tracker, validatedRoot: fixture.root, sampler: fixture.sampler)
        #expect(try await recovery.rescan() == .unknown(.noStoppedLoss))
        try await tracker.finishCapture()

        let before = await tracker.progress()
        let bytes = try fixture.journalBytes()
        for _ in 0..<2 {
            let result = try await recovery.rescan()
            guard case let .observed(observation) = result else {
                Issue.record("真实临时目录局部重扫未提供覆盖证据：\(result)")
                return
            }
            #expect(observation.scope == fixture.scope && observation.rootIdentity == fixture.root.identity)
            #expect(observation.context.lastEventID == 21 && observation.context.loss == .nativeOverflow)
            #expect(observation.context.generation == before.generation)
            #expect(observation.observedEntries == 3 && observation.observedAllocatedBytes >= 65_536)
            #expect(observation.startedAt <= observation.finishedAt)
            #expect(await tracker.progress() == before)
            #expect(try fixture.journalBytes() == bytes)
        }
        await #expect(throws: SpaceGuardError.self) { try await tracker.beginCapture() }
    }

    @Test func rootMismatchAndCoverageGapLeaveUnknownWithoutReplacingJournal() async throws {
        let fixture = try LocalRecoveryFixture()
        defer { fixture.cleanup() }
        let tracker = try await fixture.trackerWithLostHistory()
        try await tracker.finishCapture()
        let before = await tracker.progress()
        let bytes = try fixture.journalBytes()

        let differentInode = FileIdentity(volumeID: fixture.root.identity.volumeID, fileID: fixture.root.identity.fileID ^ 1)
        let differentlyIdentified = try RadarRecoveryRoot(scope: fixture.scope, identity: differentInode)
        let mismatch = RadarLocalRecovery(tracker: tracker, validatedRoot: differentlyIdentified, sampler: fixture.sampler)
        #expect(try await mismatch.rescan() == .unknown(.rootUnverified))

        let foreignJournal = try RadarVolumeScope(
            volumeID: UUID(), rootPath: fixture.scope.rootPath, deviceRelativePath: fixture.scope.deviceRelativePath
        )
        let wrongScopeRoot = try RadarRecoveryRoot(scope: foreignJournal, identity: fixture.root.identity)
        let wrongScope = RadarLocalRecovery(tracker: tracker, validatedRoot: wrongScopeRoot, sampler: fixture.sampler)
        #expect(try await wrongScope.rescan() == .unknown(.wrongScope))

        let unreadable = UnreadableRecoveryListing(base: fixture.sampler)
        let partial = RadarLocalRecovery(tracker: tracker, validatedRoot: fixture.root, sampler: unreadable)
        #expect(try await partial.rescan() == .unknown(.coverageUnknown))
        #expect(await tracker.progress() == before)
        #expect(try fixture.journalBytes() == bytes)
    }

    @Test func overlappingAndCancelledRequestsDoNotReturnEvidenceOrWrite() async throws {
        let fixture = try LocalRecoveryFixture()
        defer { fixture.cleanup() }
        let tracker = try await fixture.trackerWithLostHistory()
        try await tracker.finishCapture()
        let recovery = RadarLocalRecovery(tracker: tracker, validatedRoot: fixture.root, sampler: fixture.sampler)
        let before = await tracker.progress()
        let bytes = try fixture.journalBytes()

        let started = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let release = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let attempt = Task {
            try await recovery.rescan {
                started.continuation.yield(())
                var iterator = release.stream.makeAsyncIterator()
                _ = await iterator.next()
            }
        }
        defer {
            attempt.cancel()
            started.continuation.finish()
            release.continuation.finish()
        }
        var iterator = started.stream.makeAsyncIterator()
        _ = try #require(await iterator.next())
        #expect(try await recovery.rescan() == .unknown(.alreadyRunning))
        attempt.cancel()
        release.continuation.finish()
        await #expect(throws: CancellationError.self) { try await attempt.value }
        #expect(await tracker.progress() == before)
        #expect(try fixture.journalBytes() == bytes)
    }

    @Test func staleSweepCannotReportEvidenceAgainstNewJournalGeneration() async throws {
        let fixture = try LocalRecoveryFixture()
        defer { fixture.cleanup() }
        let tracker = try await fixture.trackerWithLostHistory()
        try await tracker.finishCapture()
        let recovery = RadarLocalRecovery(tracker: tracker, validatedRoot: fixture.root, sampler: fixture.sampler)
        let progressBefore = await tracker.progress()
        let entered = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let release = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let attempt = Task {
            try await recovery.rescan {
                entered.continuation.yield(())
                var iterator = release.stream.makeAsyncIterator()
                _ = await iterator.next()
            }
        }
        defer {
            attempt.cancel()
            entered.continuation.finish()
            release.continuation.finish()
        }
        var iterator = entered.stream.makeAsyncIterator()
        _ = try #require(await iterator.next())

        // 外部测试拥有的是人造事件历史，模拟一次单独的受信检查点安装；恢复器本身不能调用它。
        try await tracker.installVerifiedRetainedBaseline(through: 30, samples: [])
        let newProgress = await tracker.progress()
        let newJournal = try fixture.journalBytes()
        #expect(newProgress.generation != progressBefore.generation)
        release.continuation.finish()
        #expect(try await attempt.value == .unknown(.stale))
        #expect(await tracker.progress() == newProgress)
        #expect(try fixture.journalBytes() == newJournal)
    }
}
