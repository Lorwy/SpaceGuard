import Foundation
import SpaceGuardCore
@testable import SpaceGuardRadar
import SpaceGuardStorage
import Testing

private let replayObservedAt = Date(timeIntervalSinceReferenceDate: 722_111_345.1234567)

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
        enableStaging: Bool = true, stop: Bool = true, liveTail: Bool = false, device: Int32 = 7
    ) async throws -> (input: RadarSignalMailbox, source: RadarHistoryStream, attempt: RadarReplayStagingAttempt?) {
        let source = RadarHistoryStream(scope: overrideScope ?? scope, device: device, resume: .after(lower))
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
    var ledgerURL: URL { directory.appendingPathComponent("synthetic-ledger.sqlite3") }

    func staged(
        on tracker: RadarLiveTracker, observedAt: Date? = replayObservedAt, device: Int32 = 7
    ) async throws -> (input: RadarSignalMailbox, receipt: RadarReplayStagingReceipt) {
        let context = try #require(await tracker.stoppedRecoveryContext())
        let (input, _, candidate) = try await mailbox(changes, tracker: tracker, context: context, device: device)
        let attempt = try #require(candidate)
        let receipt = try #require(
            try await tracker.stageReplay(mailbox: input, attempt: attempt, processed: changes, observedAt: observedAt)
        )
        return (input, receipt)
    }

    func storedEvents(in ledger: FeatureLedger, volumeID: UInt64 = 7) async throws -> [StoredFileEvent] {
        try await ledger.fileEvents(
            volumeID: volumeID, from: replayObservedAt.addingTimeInterval(-1), before: replayObservedAt.addingTimeInterval(1)
        )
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
            #expect(try await tracker.stageReplay(
                mailbox: input, attempt: attempt, processed: fixture.changes, observedAt: replayObservedAt
            ) == nil)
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

/// 仅控制测试调度，实际写入走同一个临时 SQLite FeatureLedger。
private struct GatedReplayLedger: RadarReplayLedgerWriting {
    let ledger: FeatureLedger
    let entered: AsyncStream<Void>.Continuation
    let released: AsyncStream<Void>

    func recordFileEventReplay(
        receiptID: UUID, journalID: UUID, volumeID: UInt64, changes: [FileEvent]
    ) async throws -> [Int64] {
        entered.yield()
        var iterator = released.makeAsyncIterator()
        _ = await iterator.next()
        return try await ledger.recordFileEventReplay(
            receiptID: receiptID, journalID: journalID, volumeID: volumeID, changes: changes
        )
    }
}

@Suite(.timeLimit(.minutes(1)))
struct RadarReplayLedgerTests {
    @Test func reverifiedReplayAfterBothActorsReopenDoesNotDuplicateRowsOrAcknowledgePending() async throws {
        let fixture = try ReplayStageFixture()
        defer { fixture.cleanup() }
        let before: Data
        let progress: RadarProgress
        let first: RadarReplayLedgerReceipt
        let firstSourceID: UUID
        let firstReservationID: UUID
        let device: Int32 = -7
        let volumeID = UInt64(UInt32(bitPattern: device))
        do {
            let tracker = try await fixture.tracker()
            let ledger = try FeatureLedger(databaseURL: fixture.ledgerURL)
            before = try fixture.mainJournalBytes()
            progress = await tracker.progress()
            let stage = try await fixture.staged(on: tracker, device: device)
            firstSourceID = stage.receipt.source.id
            firstReservationID = stage.receipt.reservationID
            first = try #require(try await tracker.recordStagedReplay(stage.receipt, mailbox: stage.input, ledger: ledger))
            #expect(first.rowIDs.count == 2)
            #expect(try await tracker.recordStagedReplay(stage.receipt, mailbox: stage.input, ledger: ledger) == first)
            let stored = try await fixture.storedEvents(in: ledger, volumeID: volumeID)
            #expect(stored.map(\.id) == first.rowIDs.reversed())
            #expect(stored.map(\.event.path) == fixture.changes.reversed().map(\.path))
            let details = fixture.changes.reversed().map { FileEvent.Detail.change(eventID: $0.eventID, resolution: .needsRescan) }
            #expect(stored.map(\.event.detail) == details)
            #expect(stored.allSatisfy { $0.event.volumeID == volumeID && $0.event.observedAt == replayObservedAt })
            #expect(await tracker.progress() == progress)
            try await ledger.close()
        }

        let tracker = try RadarLiveTracker(scope: fixture.scope, journalDirectory: fixture.directory,
                                           expectExistingCheckpoint: true)
        let ledger = try FeatureLedger(databaseURL: fixture.ledgerURL)
        let restaged = try await fixture.staged(on: tracker, device: device)
        #expect(restaged.receipt.source.id != firstSourceID)
        #expect(restaged.receipt.reservationID != firstReservationID)
        #expect(try await tracker.recordStagedReplay(restaged.receipt, mailbox: restaged.input, ledger: ledger) == first)
        #expect(try await fixture.storedEvents(in: ledger, volumeID: volumeID).count == 2)
        #expect(await tracker.progress() == progress)
        #expect(progress.lastEventID == fixture.frontier.eventID && progress.requiresRescan == .nativeOverflow)
        #expect(progress.pendingChanges == [fixture.frontier])
        #expect(try fixture.mainJournalBytes() == before)
        try await ledger.close()
    }

    @Test func noTimestampStaleAttemptAndLateSourceCannotWriteTheLedger() async throws {
        let fixture = try ReplayStageFixture()
        defer { fixture.cleanup() }
        let tracker = try await fixture.tracker()
        let ledger = try FeatureLedger(databaseURL: fixture.ledgerURL)
        let before = try fixture.mainJournalBytes()
        let withoutTime = try await fixture.staged(on: tracker, observedAt: nil)
        #expect(try await tracker.recordStagedReplay(withoutTime.receipt, mailbox: withoutTime.input, ledger: ledger) == nil)

        let old = try await fixture.staged(on: tracker)
        let current = try await fixture.staged(on: tracker)
        #expect(try await tracker.recordStagedReplay(old.receipt, mailbox: old.input, ledger: ledger) == nil)
        #expect(try await tracker.recordStagedReplay(current.receipt, mailbox: old.input, ledger: ledger) == nil)
        #expect(!current.input.offerNativeLoss(.nativeOverflow, source: current.receipt.source))
        #expect(try await tracker.recordStagedReplay(current.receipt, mailbox: current.input, ledger: ledger) == nil)
        #expect(try await fixture.storedEvents(in: ledger).isEmpty)
        #expect(try fixture.mainJournalBytes() == before)
        try await ledger.close()
    }

    @Test func sameJournalIdentityConflictRollsBackTheEarlierNewEvent() async throws {
        let fixture = try ReplayStageFixture()
        defer { fixture.cleanup() }
        let tracker = try await fixture.tracker()
        let ledger = try FeatureLedger(databaseURL: fixture.ledgerURL)
        let original = FileEvent(
            volumeID: 7, path: fixture.additional.path, observedAt: replayObservedAt,
            detail: .change(eventID: fixture.additional.eventID, resolution: .pending)
        )
        let ids = try await ledger.recordFileEventReplay(
            receiptID: UUID(), journalID: fixture.scope.volumeID, volumeID: 7, changes: [original]
        )
        let before = try fixture.mainJournalBytes()
        let progress = await tracker.progress()
        let stage = try await fixture.staged(on: tracker)
        await #expect(throws: SpaceGuardError.storageError(reason: "replayed change overlaps a recorded identity")) {
            try await tracker.recordStagedReplay(stage.receipt, mailbox: stage.input, ledger: ledger)
        }
        let visible = try await fixture.storedEvents(in: ledger)
        #expect(visible.map(\.id) == ids && visible.map(\.event) == [original])
        #expect(await tracker.progress() == progress)
        #expect(try fixture.mainJournalBytes() == before)
        try await ledger.close()
    }

    @Test func updatedObservationTimeCannotReplaceTheOriginalReplayReceipt() async throws {
        let fixture = try ReplayStageFixture()
        defer { fixture.cleanup() }
        let tracker = try await fixture.tracker()
        let ledger = try FeatureLedger(databaseURL: fixture.ledgerURL)
        let original = try await fixture.staged(on: tracker)
        let receipt = try #require(try await tracker.recordStagedReplay(original.receipt, mailbox: original.input, ledger: ledger))
        let later = try await fixture.staged(on: tracker, observedAt: Date(
            timeIntervalSinceReferenceDate: replayObservedAt.timeIntervalSinceReferenceDate.nextUp
        ))
        await #expect(throws: SpaceGuardError.storageError(reason: "replay receipt conflicts with original batch")) {
            try await tracker.recordStagedReplay(later.receipt, mailbox: later.input, ledger: ledger)
        }
        let visible = try await fixture.storedEvents(in: ledger)
        #expect(visible.map(\.id) == receipt.rowIDs.reversed())
        #expect(visible.allSatisfy { $0.event.observedAt == replayObservedAt })
        try await ledger.close()
    }

    @Test func closedLedgerDoesNotAcknowledgeAndCanBeRetriedAfterReopen() async throws {
        let fixture = try ReplayStageFixture()
        defer { fixture.cleanup() }
        let tracker = try await fixture.tracker()
        let closed = try FeatureLedger(databaseURL: fixture.ledgerURL)
        let before = try fixture.mainJournalBytes()
        let progress = await tracker.progress()
        let stage = try await fixture.staged(on: tracker)
        try await closed.close()
        await #expect(throws: SpaceGuardError.storageError(reason: "SQLite connection is closed")) {
            try await tracker.recordStagedReplay(stage.receipt, mailbox: stage.input, ledger: closed)
        }

        let ledger = try FeatureLedger(databaseURL: fixture.ledgerURL)
        #expect(try await fixture.storedEvents(in: ledger).isEmpty)
        let result = try #require(try await tracker.recordStagedReplay(stage.receipt, mailbox: stage.input, ledger: ledger))
        #expect(try await fixture.storedEvents(in: ledger).map(\.id) == result.rowIDs.reversed())
        #expect(await tracker.progress() == progress)
        #expect(try fixture.mainJournalBytes() == before)
        try await ledger.close()
    }

    @Test func replacedAttemptWhileWaitingForSQLiteCannotReturnOldReceiptButCanRetryRealRows() async throws {
        let fixture = try ReplayStageFixture()
        defer { fixture.cleanup() }
        let tracker = try await fixture.tracker()
        let ledger = try FeatureLedger(databaseURL: fixture.ledgerURL)
        let before = try fixture.mainJournalBytes()
        let progress = await tracker.progress()
        let old = try await fixture.staged(on: tracker)
        let entered = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingOldest(1))
        let released = AsyncStream<Void>.makeStream()
        let delayed = GatedReplayLedger(ledger: ledger, entered: entered.continuation, released: released.stream)
        let running = Task {
            defer { entered.continuation.finish() }
            return try await tracker.recordStagedReplay(old.receipt, mailbox: old.input, ledger: delayed)
        }
        defer {
            released.continuation.finish()
            running.cancel()
        }
        var signal = entered.stream.makeAsyncIterator()
        try #require(await signal.next() != nil)
        let fresh = try await fixture.staged(on: tracker)
        released.continuation.finish()
        #expect(try await running.value == nil)
        let earlier = try await fixture.storedEvents(in: ledger)
        #expect(earlier.count == 2)
        let retried = try #require(try await tracker.recordStagedReplay(fresh.receipt, mailbox: fresh.input, ledger: ledger))
        #expect(retried.rowIDs == earlier.map(\.id).reversed())
        #expect(try await fixture.storedEvents(in: ledger).count == 2)
        #expect(await tracker.progress() == progress)
        #expect(try fixture.mainJournalBytes() == before)
        try await ledger.close()
    }
}
