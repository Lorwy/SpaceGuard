import Foundation
import SpaceGuardCore
@testable import SpaceGuardRadar
import Testing

private struct ReplayStageFixture {
    let directory: URL
    let scope: RadarVolumeScope
    let frontier: RadarChange
    let additional: RadarChange

    init() throws {
        let name = "radar-replay-stage-" + UUID().uuidString
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(name, isDirectory: true)
        scope = try RadarVolumeScope(volumeID: UUID(), rootPath: "/synthetic/" + name,
                                     deviceRelativePath: "/synthetic/" + name)
        frontier = RadarChange(eventID: 21, path: scope.rootPath + "/frontier")
        additional = RadarChange(eventID: 22, path: scope.rootPath + "/new-entry")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
    }

    var replayFile: URL { directory.appendingPathComponent(RadarPrivateJournal.replayStageName) }
    var changes: [RadarChange] { [frontier, additional] }

    func cleanup() { try? FileManager.default.removeItem(at: directory) }

    func mainJournalBytes() throws -> Data {
        try Data(contentsOf: directory.appendingPathComponent("radar-state-v1.json"))
    }

    func tracker() async throws -> RadarLiveTracker {
        let tracker = try RadarLiveTracker(scope: scope, journalDirectory: directory)
        try await tracker.beginCapture()
        _ = try await tracker.ingest(.changes([frontier]))
        try await tracker.finishCapture(terminalLoss: .nativeOverflow)
        return tracker
    }

    func mailbox(
        _ events: [RadarChange], tracker: RadarLiveTracker, context: RadarRecoveryContext,
        scope overrideScope: RadarVolumeScope? = nil, lower: UInt64 = 20,
        enableStaging: Bool = true, stop: Bool = true, liveTail: Bool = false
    ) async throws -> (input: RadarSignalMailbox, source: RadarHistoryStream, attempt: RadarReplayStagingAttempt?) {
        let source = RadarHistoryStream(scope: overrideScope ?? scope, device: 7, resume: .after(lower))
        let input = RadarSignalMailbox(capacity: 2, history: source, retainStagingDigest: enableStaging)
        let attempt = try await tracker.beginReplayStaging(mailbox: input, expected: context)
        var packet = RadarNativeBatch()
        packet.changes = events
        packet.appendHistoryDone()
        if liveTail { packet.changes.append(RadarChange(eventID: 23, path: scope.rootPath + "/live")) }
        try #require(input.offerNative(packet, source: source))
        if !packet.changes.isEmpty { #expect(await input.next() == .changes(packet.changes)) }
        if stop { input.finish() }
        return (input, source, attempt)
    }
}

@Suite(.timeLimit(.minutes(1)))
struct RadarReplayStagingTests {
    @Test func exactSyntheticReplayIsSyncedReopenedAndIdempotentWithoutChangingCheckpoint() async throws {
        let fixture = try ReplayStageFixture()
        defer { fixture.cleanup() }
        let baseline: RadarProgress
        let journal: Data
        do {
            let tracker = try await fixture.tracker()
            let context = try #require(await tracker.stoppedRecoveryContext())
            let (input, source, rawAttempt) = try await fixture.mailbox(fixture.changes, tracker: tracker, context: context)
            let attempt = try #require(rawAttempt)
            journal = try fixture.mainJournalBytes()
            baseline = await tracker.progress()

            let receipt = try #require(try await tracker.stageReplay(
                mailbox: input, attempt: attempt, processed: fixture.changes
            ))
            let bytes = try Data(contentsOf: fixture.replayFile)
            let record = try JSONDecoder().decode(RadarStagedReplay.self, from: bytes)
            #expect(record.sourceID == source.id && record.ownerGeneration == context.generation)
            #expect(record.reservationID == attempt.reservation.id && receipt.reservationID == record.reservationID)
            #expect(record.scope == fixture.scope && record.device == 7 && record.requestedAfter == 20)
            #expect(record.changes == fixture.changes && record.fingerprint == receipt.records.fingerprint)
            #expect(record.originalLoss == .nativeOverflow && record.originalCursor == 21)
            #expect(try await tracker.stageReplay(mailbox: input, attempt: attempt, processed: fixture.changes) == receipt)
            #expect(try Data(contentsOf: fixture.replayFile) == bytes)
            #expect(try fixture.mainJournalBytes() == journal)
            #expect(await tracker.progress() == baseline)
        }

        let reopened = try RadarLiveTracker(scope: fixture.scope, journalDirectory: fixture.directory,
                                            expectExistingCheckpoint: true)
        #expect(await reopened.progress() == baseline)
        let newContext = try #require(await reopened.stoppedRecoveryContext())
        let (noData, _, rawAttempt) = try await fixture.mailbox([], tracker: reopened, context: newContext)
        let attempt = try #require(rawAttempt)
        #expect(try await reopened.stageReplay(mailbox: noData, attempt: attempt, processed: []) == nil)
        #expect(try fixture.mainJournalBytes() == journal)
    }

    @Test func countAloneWrongOwnerForeignScopeAndMissingFrontierCannotStage() async throws {
        let fixture = try ReplayStageFixture()
        defer { fixture.cleanup() }
        let tracker = try await fixture.tracker()
        let context = try #require(await tracker.stoppedRecoveryContext())
        let before = try fixture.mainJournalBytes()
        let (input, _, rawAttempt) = try await fixture.mailbox(fixture.changes, tracker: tracker, context: context)
        let attempt = try #require(rawAttempt)

        let altered = RadarChange(eventID: 22, path: fixture.scope.rootPath + "/another")
        #expect(try await tracker.stageReplay(
            mailbox: input, attempt: attempt, processed: [fixture.frontier, altered]
        ) == nil)
        let stale = RadarRecoveryContext(generation: UUID(), loss: context.loss, lastEventID: context.lastEventID)
        #expect(try await fixture.mailbox(fixture.changes, tracker: tracker, context: stale).attempt == nil)
        let anotherScope = try RadarVolumeScope(volumeID: UUID(), rootPath: fixture.scope.rootPath,
                                                deviceRelativePath: fixture.scope.deviceRelativePath)
        #expect(try await fixture.mailbox(fixture.changes, tracker: tracker, context: context, scope: anotherScope).attempt == nil)
        let incomplete = try await fixture.mailbox([fixture.additional], tracker: tracker, context: context)
        let incompleteAttempt = try #require(incomplete.attempt)
        #expect(try await tracker.stageReplay(mailbox: incomplete.input, attempt: incompleteAttempt, processed: [fixture.additional]) == nil)
        #expect(try await fixture.mailbox(fixture.changes, tracker: tracker, context: context, lower: 19).attempt == nil)
        #expect(!FileManager.default.fileExists(atPath: fixture.replayFile.path))
        #expect(try fixture.mainJournalBytes() == before)
    }

    @Test func runningMixedLateAndNormalNonStagingInputsCannotProduceReceipt() async throws {
        let fixture = try ReplayStageFixture()
        defer { fixture.cleanup() }
        let tracker = try await fixture.tracker()
        let context = try #require(await tracker.stoppedRecoveryContext())

        let (active, source, rawAttempt) = try await fixture.mailbox(
            fixture.changes, tracker: tracker, context: context, stop: false
        )
        let attempt = try #require(rawAttempt)
        #expect(try await tracker.stageReplay(mailbox: active, attempt: attempt, processed: fixture.changes) == nil)
        active.finish()
        #expect(active.sealedReplayForStaging != nil)
        #expect(!active.offerNativeLoss(.nativeOverflow, source: source))
        #expect(try await tracker.stageReplay(mailbox: active, attempt: attempt, processed: fixture.changes) == nil)

        let mixed = try await fixture.mailbox(fixture.changes, tracker: tracker, context: context, liveTail: true)
        let mixedAttempt = try #require(mixed.attempt)
        #expect(mixed.input.historyEvidence?.status == .boundaryDelivered(historicalChanges: 2))
        #expect(try await tracker.stageReplay(mailbox: mixed.input, attempt: mixedAttempt, processed: fixture.changes) == nil)
        let normal = try await fixture.mailbox(fixture.changes, tracker: tracker, context: context, enableStaging: false)
        #expect(normal.input.historyEvidence?.status == .boundaryDelivered(historicalChanges: 2))
        #expect(normal.attempt == nil)
        #expect(!FileManager.default.fileExists(atPath: fixture.replayFile.path))
    }

    @Test func cancelledOrFailedFilesystemCommitNeverProducesReceiptOrChangesPrimaryJournal() async throws {
        let fixture = try ReplayStageFixture()
        defer { fixture.cleanup() }
        let tracker = try await fixture.tracker()
        let context = try #require(await tracker.stoppedRecoveryContext())
        let (input, _, rawAttempt) = try await fixture.mailbox(fixture.changes, tracker: tracker, context: context)
        let attempt = try #require(rawAttempt)
        let before = try fixture.mainJournalBytes()

        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await tracker.stageReplay(mailbox: input, attempt: attempt, processed: fixture.changes)
        }
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        #expect(!FileManager.default.fileExists(atPath: fixture.replayFile.path))

        // 只在本测试随机目录里模拟目标无法原子替换；不改权限或主 journal 文件。
        try FileManager.default.createDirectory(at: fixture.replayFile, withIntermediateDirectories: false)
        await #expect(throws: SpaceGuardError.self) {
            try await tracker.stageReplay(mailbox: input, attempt: attempt, processed: fixture.changes)
        }
        #expect(await tracker.stoppedRecoveryContext() == context)
        #expect(try fixture.mainJournalBytes() == before)
    }

    @Test func oldMailboxInSameOwnerGenerationCannotOverwriteLatestAttempt() async throws {
        let fixture = try ReplayStageFixture()
        defer { fixture.cleanup() }
        let tracker = try await fixture.tracker()
        let context = try #require(await tracker.stoppedRecoveryContext())
        let old = try await fixture.mailbox(fixture.changes, tracker: tracker, context: context)
        let oldAttempt = try #require(old.attempt)
        let new = try await fixture.mailbox(fixture.changes, tracker: tracker, context: context)
        let newAttempt = try #require(new.attempt)

        #expect(try await tracker.beginReplayStaging(mailbox: old.input, expected: context) == nil)
        #expect(try await tracker.stageReplay(mailbox: old.input, attempt: newAttempt, processed: fixture.changes) == nil)
        let published = try #require(try await tracker.stageReplay(
            mailbox: new.input, attempt: newAttempt, processed: fixture.changes
        ))
        let ownedBytes = try Data(contentsOf: fixture.replayFile)
        #expect(published.source == new.source)
        #expect(try await tracker.stageReplay(mailbox: old.input, attempt: oldAttempt, processed: fixture.changes) == nil)
        #expect(try Data(contentsOf: fixture.replayFile) == ownedBytes)
    }

}
