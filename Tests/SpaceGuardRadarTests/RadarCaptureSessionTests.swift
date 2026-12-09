import Foundation
import SpaceGuardCore
@testable import SpaceGuardRadar
import Testing

private enum ScriptFailure: Error, Equatable {
    case open, read, deadline
}

/// 两条分支都支持取消，故意失约的替身也不会把测试卡在裸 continuation 上。
private func nextBeforeFixtureDeadline<Value: Sendable>(_ stream: AsyncStream<Value>) async -> Value? {
    await withTaskGroup(of: Value?.self) { group in
        group.addTask {
            var iterator = stream.makeAsyncIterator()
            return await iterator.next()
        }
        group.addTask {
            try? await Task.sleep(for: .seconds(5))
            return nil
        }
        let first = await group.next() ?? nil
        group.cancelAll()
        return first
    }
}

private actor CaptureGate {
    private var open = false
    private var waiters: [UUID: AsyncStream<Void>.Continuation] = [:]

    func wait() async -> Bool {
        if open { return true }
        let (stream, sender) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let id = UUID()
        waiters[id] = sender
        defer { waiters[id] = nil }
        return await nextBeforeFixtureDeadline(stream) != nil
    }

    func release() {
        open = true
        let waiting = waiters.values
        waiters.removeAll()
        for waiter in waiting {
            waiter.yield(())
            waiter.finish()
        }
    }
}

private actor ScriptedRadarInput {
    private typealias Step = Result<RadarCaptureInput.Read, ScriptFailure>
    private let stream: AsyncStream<Step>
    private let sender: AsyncStream<Step>.Continuation
    private let stopGate: CaptureGate?
    private let tailLoss: RadarLossReason?
    let didBeginStop = CaptureGate()
    let didReadFirst = CaptureGate()
    let didReadSecond = CaptureGate()
    let didReadThird = CaptureGate()
    private(set) var stopCalls = 0
    private(set) var readCalls = 0

    init(stopGate: CaptureGate? = nil, tailLoss: RadarLossReason? = nil) {
        (stream, sender) = AsyncStream.makeStream()
        self.stopGate = stopGate
        self.tailLoss = tailLoss
    }

    nonisolated func asInput() -> RadarCaptureInput {
        RadarCaptureInput(read: { try await self.receive() }, cancelAndWait: { await self.stop() })
    }

    func send(_ input: RadarCaptureInput.Read) { sender.yield(.success(input)) }
    func failRead() { sender.yield(.failure(.read)) }

    func calls() -> (read: Int, stop: Int) { (readCalls, stopCalls) }

    private func receive() async throws -> RadarCaptureInput.Read {
        readCalls += 1
        if readCalls == 1 { await didReadFirst.release() }
        if readCalls == 2 { await didReadSecond.release() }
        if readCalls == 3 { await didReadThird.release() }
        guard let step = await nextBeforeFixtureDeadline(stream) else { throw ScriptFailure.deadline }
        return try step.get()
    }

    private func stop() async -> RadarLossReason? {
        stopCalls += 1
        await didBeginStop.release()
        if let stopGate, !(await stopGate.wait()) {
            sender.finish()
            return .unexpectedStop
        }
        // 不清测试缓冲区；会话应在收到此尾标时退出，而不是继续等待。
        send(.stopped)
        return tailLoss
    }
}

/// 用真实原生邮箱模拟一个续读源，不创建 CoreServices 订阅。
private actor CaptureHistoryFixture {
    let source: RadarHistoryStream
    let box: RadarSignalMailbox
    let reachedSecondRead = CaptureGate()
    private var reads = 0

    init(scope: RadarVolumeScope, resume: RadarResumeMode) {
        let source = RadarHistoryStream(scope: scope, device: 7, resume: resume)
        self.source = source
        box = RadarSignalMailbox(capacity: 4, history: source)
    }

    nonisolated var input: RadarCaptureInput {
        RadarCaptureInput(read: { await self.read() }, cancelAndWait: { [box] in
            box.finish()
            return box.stoppedBecause
        })
    }

    private func read() async -> RadarCaptureInput.Read {
        reads += 1
        if reads == 2 { await reachedSecondRead.release() }
        return await box.readForCapture()
    }
}

private struct CaptureFixture: Sendable {
    let directory: URL
    let scope: RadarVolumeScope

    init() throws {
        let name = "radar-session-" + UUID().uuidString
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(name, isDirectory: true)
        let virtualScope = "/synthetic-radar/" + name
        scope = try RadarVolumeScope(volumeID: UUID(), rootPath: virtualScope, deviceRelativePath: virtualScope)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
    }

    func cleanup() { try? FileManager.default.removeItem(at: directory) }

    func tracker() throws -> RadarLiveTracker {
        try RadarLiveTracker(scope: scope, journalDirectory: directory)
    }

    func openCleanlyStoppedHistory() async throws -> (RadarCaptureSession, CaptureHistoryFixture) {
        let tracker = try tracker()
        try await tracker.beginCapture()
        _ = try await tracker.ingest(.changes([event(7)]))
        try await tracker.finishCapture()
        let history = CaptureHistoryFixture(scope: scope, resume: .after(6))
        let session = RadarCaptureSession(tracker: tracker) { _, resume in
            #expect(resume == .after(6))
            return history.input
        }
        try await session.start()
        return (session, history)
    }

    func state() throws -> RadarJournalState {
        let file = directory.appendingPathComponent("radar-state-v1.json")
        return try JSONDecoder().decode(RadarJournalState.self, from: Data(contentsOf: file))
    }

    func openMeasuredSession(stopGate: CaptureGate? = nil) async throws
        -> (RadarCaptureSession, ScriptedRadarInput, RadarProgress) {
        let source = ScriptedRadarInput(stopGate: stopGate)
        let session = RadarCaptureSession(tracker: try tracker()) { _, _ in source.asInput() }
        return (session, source, try await session.start())
    }

    func expectNoBurst(_ closed: RadarProgress?, pending: [UInt64], gap: RadarLossReason? = nil) throws {
        let progress = try #require(closed)
        #expect(progress.requiresRescan == gap && progress.recentBursts.isEmpty)
        #expect(progress.pendingChanges == pending.map(event))
        #expect(try state().bursts.isEmpty)
    }

    func observed(
        _ id: UInt64, generation: UUID, seconds: Int, bytes: Int64, measuredScope: RadarVolumeScope? = nil,
        trigger: RadarChange? = nil, samplePath: String? = nil, repeatTrigger: Bool = false
    ) -> RadarCaptureInput.Read {
        let change = event(id)
        return .observedChanges(repeatTrigger ? [change, change] : [change], RadarCaptureInput.Measurement(
            generation: generation, scope: measuredScope ?? scope, trigger: trigger ?? change,
            sample: RadarDirectorySample(
                path: samplePath ?? scope.rootPath, time: Date(timeIntervalSinceReferenceDate: Double(seconds)),
                allocatedBytes: bytes
            )
        ))
    }

    func event(_ id: UInt64) -> RadarChange {
        RadarChange(eventID: id, path: scope.rootPath + "/event-" + String(id))
    }
}

@Suite(.timeLimit(.minutes(1)))
struct RadarCaptureSessionTests {
    @Test func durableStartSharedStopAndLateInputDoNotContaminateRestart() async throws {
        let fixture = try CaptureFixture()
        defer { fixture.cleanup() }
        let tracker = try fixture.tracker()
        let releaseFirstStop = CaptureGate()
        let first = ScriptedRadarInput(stopGate: releaseFirstStop)
        let second = ScriptedRadarInput()
        let session = RadarCaptureSession(tracker: tracker) { scope, resume in
            #expect(scope == fixture.scope)
            let persisted = try fixture.state()
            #expect(persisted.captureOpen && persisted.loss == nil)
            switch resume {
            case .fromNow:
                #expect(persisted.cursor == nil)
                return first.asInput()
            case .after(6):
                #expect(persisted.cursor?.eventID == 7)
                return second.asInput()
            case .after:
                Issue.record("重启未使用已提交游标的排除式边界")
                throw ScriptFailure.open
            }
        }
        let original = try await session.start()
        #expect(original.resumeMode == .fromNow)
        await first.send(.signal(.changes([fixture.event(7)])))
        try #require(await first.didReadSecond.wait())
        async let a = session.stop()
        try #require(await first.didBeginStop.wait())
        async let b = session.stop()
        await #expect(throws: SpaceGuardError.self) { try await session.start() }
        #expect(try fixture.state().captureOpen)
        await releaseFirstStop.release()
        let (left, right) = try await (a, b)
        #expect(left == right)
        #expect(left?.lastEventID == 7 && left?.requiresRescan == nil)
        let firstCalls = await first.calls()
        #expect(firstCalls == (read: 2, stop: 1))
        #expect(try !fixture.state().captureOpen)

        await first.send(.signal(.changes([fixture.event(99)])))
        #expect(try await session.start().resumeMode == .after(6))
        await second.send(.signal(.changes([fixture.event(8)])))
        try #require(await second.didReadSecond.wait())
        let restarted = try await session.stop()
        #expect(restarted?.pendingChanges == [fixture.event(7), fixture.event(8)])
        let unchanged = await first.calls()
        #expect(unchanged == firstCalls)
        #expect(await second.stopCalls == 1)
    }

    @Test func exclusiveResumeViolationTerminatesCaptureWithoutAdvancingStoredCursor() async throws {
        let fixture = try CaptureFixture()
        defer { fixture.cleanup() }
        let (session, history) = try await fixture.openCleanlyStoppedHistory()

        var bad = RadarNativeBatch()
        bad.changes = [fixture.event(6), fixture.event(20)]
        let allowed = history.box.offerNative(bad, source: history.source)
        #expect(!allowed)
        let final: RadarProgress?
        if allowed {
            // 旧实现错误交付。等会话消费违约批再收束，使负对照不依赖调度。
            try #require(await history.reachedSecondRead.wait())
            final = try await session.stop()
        } else {
            final = try await session.waitForEnd()
        }
        #expect(final?.lastEventID == 7 && final?.pendingChanges == [fixture.event(7)])
        #expect(final?.requiresRescan == .invalidEvent && final?.resumeMode == nil)
        let saved = try fixture.state()
        #expect(!saved.captureOpen && saved.loss == .invalidEvent && saved.cursor?.eventID == 7)
        await #expect(throws: SpaceGuardError.self) { try await session.start() }
    }

    @Test func stopWithoutHistoricalBoundaryMarksGapButKeepsDeliveredPendingFacts() async throws {
        let fixture = try CaptureFixture()
        defer { fixture.cleanup() }
        let (session, history) = try await fixture.openCleanlyStoppedHistory()
        var allowed = RadarNativeBatch()
        allowed.changes = [fixture.event(8)]
        #expect(history.box.offerNative(allowed, source: history.source))
        try #require(await history.reachedSecondRead.wait())
        let closed = try await session.stop()
        #expect(closed?.lastEventID == 8 && closed?.pendingChanges == [fixture.event(7), fixture.event(8)])
        #expect(closed?.requiresRescan == .unexpectedStop && closed?.resumeMode == nil)
        let saved = try fixture.state()
        #expect(!saved.captureOpen && saved.loss == .unexpectedStop && saved.cursor?.eventID == 8)
    }

    @Test func injectedFreshRootMeasurementsCreateUnattributedBurstInReopenedJournal() async throws {
        let fixture = try CaptureFixture()
        defer { fixture.cleanup() }
        let expected: RadarBurstWrite
        do {
            let (session, source, started) = try await fixture.openMeasuredSession()
            await source.send(fixture.observed(7, generation: started.generation, seconds: 50, bytes: 1_000))
            await source.send(fixture.observed(8, generation: started.generation, seconds: 55, bytes: 350_001_000))
            try #require(await source.didReadThird.wait())
            let closed = try #require(try await session.stop())
            #expect(closed.requiresRescan == nil && closed.pendingChanges == [fixture.event(7), fixture.event(8)])
            expected = try #require(closed.recentBursts.first)
            #expect(expected.path == fixture.scope.rootPath && expected.increaseBytes == 350_000_000)
            #expect(expected.attribution == .unknown)
        }

        let reopened = try fixture.tracker()
        #expect(await reopened.progress().recentBursts == [expected])
        #expect(try fixture.state().bursts == [expected])
    }

    @Test func rejectedMeasurementsKeepRealChangesWithoutAddingGrowthOrConsumingAfterLoss() async throws {
        let fixture = try CaptureFixture()
        defer { fixture.cleanup() }
        let (session, source, started) = try await fixture.openMeasuredSession()
        let generation = started.generation
        let unrelated = try RadarVolumeScope(volumeID: UUID(), rootPath: fixture.scope.rootPath,
                                             deviceRelativePath: fixture.scope.deviceRelativePath)
        let spike: Int64 = 350_001_000
        await source.send(fixture.observed(7, generation: generation, seconds: 50, bytes: 1_000))
        for ignored in [
            fixture.observed(8, generation: UUID(), seconds: 51, bytes: spike),
            fixture.observed(10, generation: generation, seconds: 52, bytes: spike, measuredScope: unrelated),
            fixture.observed(11, generation: generation, seconds: 53, bytes: spike, trigger: fixture.event(19)),
            fixture.observed(12, generation: generation, seconds: 54, bytes: spike, samplePath: fixture.event(12).path),
            fixture.observed(13, generation: generation, seconds: 55, bytes: spike, repeatTrigger: true),
            fixture.observed(13, generation: generation, seconds: 56, bytes: spike),
            fixture.observed(14, generation: generation, seconds: 49, bytes: spike)
        ] {
            await source.send(ignored)
        }
        await source.send(.signal(.historyLost(.nativeOverflow)))
        await source.send(fixture.observed(15, generation: generation, seconds: 57, bytes: spike))
        try fixture.expectNoBurst(try await session.waitForEnd(), pending: [7, 8, 10, 11, 12, 13, 14], gap: .nativeOverflow)
    }

    @Test func observationsFromResumedHistoryCannotAddGrowthEvenWithPreexistingBaseline() async throws {
        let fixture = try CaptureFixture()
        defer { fixture.cleanup() }
        let tracker = try fixture.tracker()
        try await tracker.beginCapture()
        try await tracker.seedGrowthBaseline([RadarDirectorySample(
            path: fixture.scope.rootPath, time: Date(timeIntervalSinceReferenceDate: 50), allocatedBytes: 1_000
        )])
        _ = try await tracker.ingest(.changes([fixture.event(7)]))
        try await tracker.finishCapture()

        let source = ScriptedRadarInput()
        let session = RadarCaptureSession(tracker: tracker) { _, resume in
            #expect(resume == .after(6))
            return source.asInput()
        }
        let started = try await session.start()
        await source.send(fixture.observed(8, generation: started.generation, seconds: 55, bytes: 350_001_000))
        try #require(await source.didReadSecond.wait())
        try fixture.expectNoBurst(try await session.stop(), pending: [7, 8])
    }

    @Test func measurementReturningAfterStopCannotRecordBurstButDeliveredEventIsKept() async throws {
        let fixture = try CaptureFixture()
        defer { fixture.cleanup() }
        let releaseStop = CaptureGate()
        let (session, source, started) = try await fixture.openMeasuredSession(stopGate: releaseStop)
        await source.send(fixture.observed(7, generation: started.generation, seconds: 50, bytes: 1_000))
        try #require(await source.didReadSecond.wait())

        async let stopping = session.stop()
        try #require(await source.didBeginStop.wait())
        await source.send(fixture.observed(8, generation: started.generation, seconds: 55, bytes: 350_001_000))
        await releaseStop.release()
        try fixture.expectNoBurst(try await stopping, pending: [7, 8])
        #expect(await source.stopCalls == 1)
    }

    @Test func failedOpenIsDurablyUncleanAndNeverLeavesAnActiveCapture() async throws {
        let fixture = try CaptureFixture()
        defer { fixture.cleanup() }
        let tracker = try fixture.tracker()
        let session = RadarCaptureSession(tracker: tracker) { _, _ in
            #expect(try fixture.state().captureOpen)
            throw ScriptFailure.open
        }
        await #expect(throws: ScriptFailure.open) { try await session.start() }
        await #expect(throws: ScriptFailure.open) { try await session.waitForEnd() }
        let persisted = try fixture.state()
        #expect(!persisted.captureOpen && persisted.loss == .unexpectedStop && persisted.cursor == nil)
        #expect(await tracker.progress().resumeMode == nil)
        await #expect(throws: SpaceGuardError.self) { try await session.start() }
    }

    @Test func refusedBeginDoesNotOpenOrFinalizeAnotherCapture() async throws {
        let fixture = try CaptureFixture()
        defer { fixture.cleanup() }
        let tracker = try fixture.tracker()
        try await tracker.beginCapture()
        let session = RadarCaptureSession(tracker: tracker) { _, _ in
            Issue.record("起始标记未获准时打开了输入")
            throw ScriptFailure.open
        }
        await #expect(throws: SpaceGuardError.self) { try await session.start() }
        #expect(try fixture.state().captureOpen)
        try await tracker.finishCapture()
    }

    @Test func unexplainedEOFIsUncleanEvenWhileStopIsWaiting() async throws {
        let fixture = try CaptureFixture()
        defer { fixture.cleanup() }
        let releaseStop = CaptureGate()
        let source = ScriptedRadarInput(stopGate: releaseStop)
        let session = RadarCaptureSession(tracker: try fixture.tracker()) { _, _ in source.asInput() }
        try await session.start()
        try #require(await source.didReadFirst.wait())
        async let terminal = session.stop()
        try #require(await source.didBeginStop.wait())
        await source.send(.ended)
        #expect(try fixture.state().captureOpen)
        await releaseStop.release()
        let stopped = try await terminal
        #expect(stopped?.requiresRescan == .unexpectedStop)
        let persisted = try fixture.state()
        #expect(!persisted.captureOpen && persisted.loss == .unexpectedStop)
    }

    @Test func observedHistoryLossIsNotReplacedWithASecondaryDrainedGap() async throws {
        let fixture = try CaptureFixture()
        defer { fixture.cleanup() }
        let source = ScriptedRadarInput(tailLoss: .stoppedWithPending)
        let session = RadarCaptureSession(tracker: try fixture.tracker()) { _, _ in source.asInput() }
        try await session.start()
        await source.send(.signal(.changes([fixture.event(4)])))
        await source.send(.signal(.historyLost(.nativeOverflow)))
        await source.send(.signal(.changes([fixture.event(5)])))
        let progress = try await session.waitForEnd()
        #expect(progress?.requiresRescan == .nativeOverflow && progress?.lastEventID == 4)
        let persisted = try fixture.state()
        #expect(!persisted.captureOpen && persisted.loss == .nativeOverflow)
        let calls = await source.calls()
        #expect(calls == (read: 2, stop: 1))
    }

    @Test func gapDiscoveredOnlyByDrainIsPersistedBeforeReturningStop() async throws {
        let fixture = try CaptureFixture()
        defer { fixture.cleanup() }
        let source = ScriptedRadarInput(tailLoss: .stoppedWithPending)
        let session = RadarCaptureSession(tracker: try fixture.tracker()) { _, _ in source.asInput() }
        try await session.start()
        #expect(try await session.stop()?.requiresRescan == .stoppedWithPending)
        let persisted = try fixture.state()
        #expect(!persisted.captureOpen && persisted.loss == .stoppedWithPending)
    }

    @Test func readErrorIsReportedAfterSingleDurableShutdown() async throws {
        let fixture = try CaptureFixture()
        defer { fixture.cleanup() }
        let source = ScriptedRadarInput()
        let session = RadarCaptureSession(tracker: try fixture.tracker()) { _, _ in source.asInput() }
        try await session.start()
        await source.failRead()
        await #expect(throws: ScriptFailure.read) { try await session.waitForEnd() }
        await #expect(throws: ScriptFailure.read) { try await session.stop() }
        #expect(await source.stopCalls == 1)
        let persisted = try fixture.state()
        #expect(!persisted.captureOpen && persisted.loss == .unexpectedStop)
    }
}
