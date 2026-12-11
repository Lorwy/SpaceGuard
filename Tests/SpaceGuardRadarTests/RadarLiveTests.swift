import Darwin
import Foundation
import SpaceGuardCore
@testable import SpaceGuardRadar
import Testing

private struct RadarFixture {
    let directory: URL
    let watched: URL
    let journal: URL

    init() throws {
        let manager = FileManager.default
        directory = manager.temporaryDirectory
            .appendingPathComponent("SpaceGuardRadar-fixture-\(UUID().uuidString)", isDirectory: true)
        watched = directory.appendingPathComponent("watch", isDirectory: true)
        journal = directory.appendingPathComponent("journal", isDirectory: true)
        try manager.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        for path in [watched, journal] {
            try manager.createDirectory(at: path, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }
    }

    func cleanup() {
        // 仅删除当前测试随机建立的工作区。
        try? FileManager.default.removeItem(at: directory)
    }

    func syntheticScope(volume: UUID = UUID()) throws -> RadarVolumeScope {
        try RadarVolumeScope(volumeID: volume, rootPath: watched.path, deviceRelativePath: watched.path)
    }

    func byteDistinctGrowthInputs() throws -> (RadarVolumeScope, RadarWindowConfiguration, String, String) {
        let scope = try syntheticScope()
        let settings = try RadarWindowConfiguration(thresholdBytes: 100, windowSeconds: 10)
        return (scope, settings, scope.rootPath + "/caf\u{E9}", scope.rootPath + "/cafe\u{301}")
    }

    func nativeScope() throws -> (RadarVolumeScope, Int32) {
        guard let resolved = realpath(watched.path, nil) else {
            throw SpaceGuardError.storageError(reason: "temporary radar root cannot be resolved")
        }
        defer { free(resolved) }
        let root = String(cString: resolved)
        var metadata = stat()
        var filesystem = statfs()
        let descriptor = open(root, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard descriptor >= 0 else {
            throw SpaceGuardError.storageError(reason: "temporary radar fixture cannot be opened")
        }
        defer { close(descriptor) }
        guard fstat(descriptor, &metadata) == 0, fstatfs(descriptor, &filesystem) == 0 else {
            throw SpaceGuardError.storageError(reason: "temporary radar fixture cannot be measured")
        }
        let mount = withUnsafeBytes(of: &filesystem.f_mntonname) { buffer in
            String(decoding: buffer.prefix(while: { $0 != 0 }), as: UTF8.self)
        }
        let relative: String
        if mount == "/" {
            relative = root
        } else if root.hasPrefix(mount + "/") {
            relative = String(root.dropFirst(mount.count))
        } else {
            // APFS Data 卷可能以 firmlink 进入当前命名空间。仅以这一个临时目录的 inode/设备证明对应关系。
            var same = stat()
            let actualDataPath = mount + root
            guard Darwin.lstat(actualDataPath, &same) == 0, metadata.st_dev == same.st_dev, metadata.st_ino == same.st_ino else {
                throw SpaceGuardError.storageError(reason: "temporary radar fixture cannot be mapped to its device")
            }
            relative = root
        }
        let device = metadata.st_dev
        let id = try RadarFSEvents.journalID(for: device)
        return (try RadarVolumeScope(volumeID: id, rootPath: root, deviceRelativePath: relative), device)
    }
}

private let clock = Date(timeIntervalSince1970: 1_700_000_000)

private func sample(_ root: String, seconds: Int, bytes: Int64) -> RadarDirectorySample {
    RadarDirectorySample(path: root, time: clock.addingTimeInterval(Double(seconds)), allocatedBytes: bytes)
}

private func change(_ scope: RadarVolumeScope, _ id: UInt64, _ leaf: String) -> RadarChange {
    RadarChange(eventID: id, path: scope.rootPath + "/" + leaf)
}

@Suite
struct RadarLiveTests {
    @Test func pathWindowCapacityKeepsNewerBaselinesWhenOtherPathsArriveLate() throws {
        let settings = try RadarWindowConfiguration(thresholdBytes: 100, windowSeconds: 10, maximumPaths: 1)
        var window = RadarGrowthWindow(settings)
        let first = "/fixtures/a"
        let second = "/fixtures/b"

        #expect(window.add(sample(first, seconds: 10, bytes: 100), attribution: .unknown) == nil)
        #expect(window.add(sample(second, seconds: 9, bytes: 100), attribution: .unknown) == nil)
        let firstBurst = window.add(sample(first, seconds: 11, bytes: 250), attribution: .unknown)
        #expect(firstBurst?.increaseBytes == 150)
        #expect(firstBurst?.windowStartedAt == clock.addingTimeInterval(10))

        #expect(window.add(sample(second, seconds: 13, bytes: 100), attribution: .unknown) == nil)
        #expect(window.add(sample(first, seconds: 12, bytes: 600), attribution: .unknown) == nil)
        let secondBurst = window.add(sample(second, seconds: 14, bytes: 260), attribution: .unknown)
        #expect(secondBurst?.increaseBytes == 160)
        #expect(secondBurst?.windowStartedAt == clock.addingTimeInterval(13))
    }

    @Test func pathWindowCapacityTieOrderIsStableAcrossArrivalAndDeviceKinds() throws {
        let settings = try RadarWindowConfiguration(thresholdBytes: 100, windowSeconds: 10, maximumPaths: 1)
        let first = "/fixtures/a"
        let second = "/fixtures/b"
        for order in [[first, second], [second, first]] {
            var window = RadarGrowthWindow(settings)
            for path in order {
                #expect(window.add(sample(path, seconds: 10, bytes: 100), attribution: .unknown) == nil)
            }
            let burst = window.add(sample(second, seconds: 11, bytes: 250), attribution: .unknown)
            #expect(burst?.increaseBytes == 150)
        }
        for order in [[nil, Int32(0)], [Int32(0), nil]] {
            var window = RadarGrowthWindow(settings)
            for device in order {
                #expect(window.add(sample(first, seconds: 10, bytes: 100), attribution: .unknown, originalDevice: device) == nil)
            }
            let burst = window.add(sample(first, seconds: 11, bytes: 250), attribution: .unknown, originalDevice: 0)
            #expect(burst?.increaseBytes == 150)
        }
    }

    @Test func sameIDFrontierResumesInclusivelyAndAckCannotRemoveNewerPendingObservation() async throws {
        let fixture = try RadarFixture()
        defer { fixture.cleanup() }
        let scope = try fixture.syntheticScope()
        let one = change(scope, 7, "first")
        let two = change(scope, 7, "second")
        let replacement = change(scope, 12, "first")
        let oldGeneration: UUID
        do {
            let writer = try RadarLiveTracker(scope: scope, journalDirectory: fixture.journal)
            try await writer.beginCapture()
            let result = try await writer.ingest(.changes([one]))
            oldGeneration = result.progress.generation
            #expect(result.progress.resumeMode == .after(6))
            #expect(result.progress.pendingChanges == [one])
            try await writer.finishCapture()
        }
        let reopened = try RadarLiveTracker(scope: scope, journalDirectory: fixture.journal, expectExistingCheckpoint: true)
        try await reopened.beginCapture()
        let replay = try await reopened.ingest(.changes([change(scope, 6, "stale"), one, two, replacement]))
        #expect(replay.progress.lastEventID == 12 && replay.progress.resumeMode == .after(11))
        #expect(replay.progress.pendingChanges == [two, replacement])
        #expect(try await reopened.acknowledgeVerifiedChanges(generation: oldGeneration, changes: [one, two]) == 1)
        #expect(await reopened.progress().pendingChanges == [replacement])
        #expect(try await reopened.acknowledgeVerifiedChanges(generation: oldGeneration, changes: [two]) == 0)
    }

    @Test func historyLossPersistsBeforeRecoveryAndStopsUnprovenCursorMovement() async throws {
        let fixture = try RadarFixture()
        defer { fixture.cleanup() }
        let scope = try fixture.syntheticScope()
        let seen = change(scope, 14, "pending")
        let restartGeneration: UUID
        do {
            let tracker = try RadarLiveTracker(scope: scope, journalDirectory: fixture.journal)
            try await tracker.beginCapture()
            let result = try await tracker.ingest(.changes([seen]))
            restartGeneration = result.progress.generation
            _ = try await tracker.ingest(.historyLost(.nativeOverflow))
            _ = try await tracker.ingest(.changes([change(scope, 91, "unverified")]))
        }
        let reopened = try RadarLiveTracker(scope: scope, journalDirectory: fixture.journal, expectExistingCheckpoint: true)
        let paused = await reopened.progress()
        #expect(paused.lastEventID == 14 && paused.requiresRescan == .nativeOverflow && paused.resumeMode == nil)
        #expect(paused.pendingChanges == [seen])
        #expect(try await reopened.acknowledgeVerifiedChanges(generation: restartGeneration, changes: [seen]) == 0)
        await #expect(throws: SpaceGuardError.self) {
            try await reopened.installVerifiedRetainedBaseline(through: 13, samples: [])
        }
        try await reopened.installVerifiedRetainedBaseline(through: 17, samples: [])
        let recovered = await reopened.progress()
        #expect(recovered.generation != restartGeneration && recovered.requiresRescan == nil)
        #expect(recovered.resumeMode == .after(17) && recovered.pendingChanges.isEmpty)
        try await reopened.beginCapture()
        let boundary = try await reopened.ingest(.changes([change(scope, 17, "covered"), change(scope, 19, "next")]))
        #expect(boundary.progress.pendingChanges == [change(scope, 19, "next")])
        #expect(try await reopened.acknowledgeVerifiedChanges(generation: restartGeneration, changes: boundary.progress.pendingChanges) == 0)
    }

    @Test func missingCheckpointJournalRotationAndWrapRequireExplicitRecovery() async throws {
        let fixture = try RadarFixture()
        defer { fixture.cleanup() }
        let scope = try fixture.syntheticScope()
        do {
            let tracker = try RadarLiveTracker(scope: scope, journalDirectory: fixture.journal, expectExistingCheckpoint: true)
            #expect(await tracker.progress().requiresRescan == .checkpointMissing)
            #expect(await tracker.progress().resumeMode == nil)
            try await tracker.installVerifiedRetainedBaseline(through: 50, samples: [])
            try await tracker.beginCapture()
            _ = try await tracker.ingest(.historyLost(.eventIDsWrapped))
        }
        let other = try fixture.syntheticScope()
        #expect(throws: SpaceGuardError.self) {
            try RadarLiveTracker(scope: other, journalDirectory: fixture.journal, expectExistingCheckpoint: true)
        }
        let reopened = try RadarLiveTracker(scope: scope, journalDirectory: fixture.journal, expectExistingCheckpoint: true)
        #expect(await reopened.progress().requiresRescan == .eventIDsWrapped)
        try await reopened.installVerifiedRetainedBaseline(through: 3, samples: [])
        #expect(await reopened.progress().resumeMode == .after(3))
    }

    @Test func boundedBacklogStopsBeforeAcceptingMoreEventsOrSilentPathLoss() async throws {
        let fixture = try RadarFixture()
        defer { fixture.cleanup() }
        let scope = try fixture.syntheticScope()
        let tracker = try RadarLiveTracker(scope: scope, journalDirectory: fixture.journal)
        try await tracker.beginCapture()
        let small = change(scope, 2, "first")
        _ = try await tracker.ingest(.changes([small]))
        let full = (3...130).map { change(scope, UInt64($0), "synthetic-\($0)") }
        let overCapacity = try await tracker.ingest(.changes(full))
        #expect(overCapacity.progress.requiresRescan == .consumerBackpressure)
        #expect(overCapacity.progress.lastEventID == 2 && overCapacity.progress.pendingChanges == [small])
        #expect(overCapacity.progress.resumeMode == nil && overCapacity.newBursts.isEmpty)
    }

    @Test func writeFailureAfterCaptureDoesNotAdvanceCursorAndUncleanRestartRequiresRescan() async throws {
        let fixture = try RadarFixture()
        defer { fixture.cleanup() }
        let scope = try fixture.syntheticScope()
        let onDisk = fixture.journal.appendingPathComponent("radar-state-v1.json")
        let saved = fixture.journal.appendingPathComponent("fixture-valid-state")
        let event = change(scope, 9, "fixture")
        do {
            let tracker = try RadarLiveTracker(scope: scope, journalDirectory: fixture.journal)
            try await tracker.beginCapture()
            #expect(throws: SpaceGuardError.self) {
                try RadarLiveTracker(scope: scope, journalDirectory: fixture.journal)
            }
            try FileManager.default.moveItem(at: onDisk, to: saved)
            try FileManager.default.createDirectory(at: onDisk, withIntermediateDirectories: false)
            await #expect(throws: SpaceGuardError.self) { try await tracker.ingest(.changes([event])) }
            #expect(await tracker.progress().lastEventID == nil)
            #expect(await tracker.progress().pendingChanges.isEmpty)
            #expect(await tracker.progress().requiresRescan == .checkpointUnwritable)
            try FileManager.default.removeItem(at: onDisk)
            try FileManager.default.moveItem(at: saved, to: onDisk)

            let ignored = try await tracker.ingest(.changes([change(scope, 11, "later")]))
            #expect(ignored.progress.lastEventID == nil && ignored.progress.resumeMode == nil)
            // 有意不写正常停止记录，模拟进程在 I/O 失效后退出。
        }
        let reopened = try RadarLiveTracker(scope: scope, journalDirectory: fixture.journal, expectExistingCheckpoint: true)
        #expect(await reopened.progress().requiresRescan == .unexpectedStop)
        #expect(await reopened.progress().resumeMode == nil)
        try await reopened.installVerifiedRetainedBaseline(through: 12, samples: [])
        #expect(await reopened.progress().resumeMode == .after(12))
    }

    @Test func burstUsesNetWindowAndKeepsMeasuredFactSeparateFromOpenHandleHint() async throws {
        let fixture = try RadarFixture()
        defer { fixture.cleanup() }
        let scope = try fixture.syntheticScope()
        let settings = try RadarWindowConfiguration(thresholdBytes: 100, windowSeconds: 10)
        let measured = scope.rootPath
        let process = try RadarProcessHint(pid: 42, name: "synthetic-fixture", ancestorPIDs: [5])
        let firstBurst: RadarBurstWrite
        do {
            let tracker = try RadarLiveTracker(scope: scope, journalDirectory: fixture.journal, configuration: settings)
            try await tracker.beginCapture()
            try await tracker.seedGrowthBaseline([sample(measured, seconds: 0, bytes: 1_000)])
            for observation in [(1, 1_100), (2, 900), (3, 1_050)] {
                let status = try await tracker.ingest(
                    .changes([change(scope, UInt64(observation.0), "sample")]),
                    samples: [sample(measured, seconds: observation.0, bytes: Int64(observation.1))]
                )
                #expect(status.newBursts.isEmpty)
            }
            let output = try await tracker.ingest(
                .changes([change(scope, 4, "sample")]), samples: [sample(measured, seconds: 4, bytes: 1_140)],
                processHints: [measured: process]
            )
            firstBurst = try #require(output.newBursts.first)
            #expect(firstBurst.increaseBytes == 140)
            #expect(firstBurst.attribution == .openHandleObserved(process))
            let alarmRepeat = try await tracker.ingest(
                .changes([change(scope, 5, "sample")]), samples: [sample(measured, seconds: 5, bytes: 1_400)]
            )
            #expect(alarmRepeat.newBursts.isEmpty)
            try await tracker.finishCapture()
        }
        let reopened = try RadarLiveTracker(scope: scope, journalDirectory: fixture.journal, configuration: settings)
        #expect(await reopened.progress().recentBursts == [firstBurst])
        #expect(try await reopened.acknowledgePersistedBursts(ids: [firstBurst.id]) == 1)
        #expect(try await reopened.acknowledgePersistedBursts(ids: [firstBurst.id]) == 0)
    }

    @Test func canonicallyEquivalentButByteDistinctPathsNeverShareGrowthBaseline() async throws {
        let fixture = try RadarFixture()
        defer { fixture.cleanup() }
        let (scope, settings, composed, decomposed) = try fixture.byteDistinctGrowthInputs()
        #expect(composed == decomposed && !composed.utf8.elementsEqual(decomposed.utf8))
        let stored: RadarBurstWrite
        do {
            let tracker = try RadarLiveTracker(scope: scope, journalDirectory: fixture.journal, configuration: settings)
            try await tracker.beginCapture()
            try await tracker.seedGrowthBaseline([sample(composed, seconds: 0, bytes: 1_000)])
            let unmatched = try await tracker.ingest(
                .changes([RadarChange(eventID: 1, path: decomposed + "/fixture")]),
                samples: [sample(decomposed, seconds: 1, bytes: 1_350)]
            )
            #expect(unmatched.newBursts.isEmpty)
            let matched = try await tracker.ingest(
                .changes([RadarChange(eventID: 2, path: composed + "/fixture")]),
                samples: [sample(composed, seconds: 2, bytes: 1_300)]
            )
            stored = try #require(matched.newBursts.first)
            #expect(stored.path.utf8.elementsEqual(composed.utf8))
            #expect(stored.increaseBytes == 300 && stored.attribution == .unknown)
            try await tracker.finishCapture()
        }
        let reopened = try RadarLiveTracker(scope: scope, journalDirectory: fixture.journal)
        let afterReopen = await reopened.progress().recentBursts
        #expect(afterReopen == [stored])
        #expect(afterReopen.first?.path.utf8.elementsEqual(composed.utf8) == true)
    }

    @Test func injectedHandleHintForByteDistinctPathCannotReplaceUnknownAttribution() async throws {
        let fixture = try RadarFixture()
        defer { fixture.cleanup() }
        let (scope, settings, composed, decomposed) = try fixture.byteDistinctGrowthInputs()
        let tracker = try RadarLiveTracker(scope: scope, journalDirectory: fixture.journal, configuration: settings)
        try await tracker.beginCapture()
        try await tracker.seedGrowthBaseline([sample(decomposed, seconds: 0, bytes: 1_000)])
        let outcome = try await tracker.ingest(
            .changes([RadarChange(eventID: 1, path: decomposed + "/fixture")]),
            samples: [sample(composed, seconds: 1, bytes: 1_100), sample(decomposed, seconds: 1, bytes: 1_300)],
            processHints: [composed: try RadarProcessHint(pid: 42, name: "synthetic-fixture")]
        )
        let burst = try #require(outcome.newBursts.first)
        #expect(burst.path.utf8.elementsEqual(decomposed.utf8) && burst.increaseBytes == 300)
        #expect(burst.attribution == .unknown)
        #expect(await tracker.progress().recentBursts == [burst])
        try await tracker.finishCapture()
    }

    @Test func nativeMailboxPublishesOneTerminalLossInsteadOfPartialBacklog() async throws {
        let fixture = try RadarFixture()
        defer { fixture.cleanup() }
        let scope = try fixture.syntheticScope()
        let mailbox = RadarSignalMailbox(capacity: 1)
        #expect(mailbox.offer(.changes([change(scope, 4, "first")])))
        #expect(!mailbox.offer(.changes([change(scope, 5, "second")])))
        #expect(!mailbox.offer(.changes([change(scope, 6, "third")])))
        #expect(await mailbox.next() == .historyLost(.consumerBackpressure))
        #expect(await mailbox.next() == nil)
        mailbox.finish()
        #expect(mailbox.stoppedBecause == .consumerBackpressure)
        let stopped = RadarSignalMailbox(capacity: 1)
        #expect(stopped.offer(.changes([change(scope, 7, "still-buffered")])))
        stopped.finish()
        #expect(stopped.stoppedBecause == .stoppedWithPending)
        #expect(await stopped.next() == nil)
    }

    @Test func retainedBurstCapacityDoesNotEraseAnyUnacknowledgedRecord() async throws {
        let fixture = try RadarFixture()
        defer { fixture.cleanup() }
        let scope = try fixture.syntheticScope()
        let settings = try RadarWindowConfiguration(thresholdBytes: 100, windowSeconds: 10)
        let tracker = try RadarLiveTracker(scope: scope, journalDirectory: fixture.journal, configuration: settings)
        try await tracker.beginCapture()
        var emitted: [RadarBurstWrite] = []
        for index in 0...RadarJournalState.maximumBursts {
            let startID = UInt64(2 * index + 1)
            let seconds = index * 20
            _ = try await tracker.ingest(
                .changes([change(scope, startID, "sample")]), samples: [sample(scope.rootPath, seconds: seconds, bytes: 0)]
            )
            let growth = try await tracker.ingest(
                .changes([change(scope, startID + 1, "sample")]),
                samples: [sample(scope.rootPath, seconds: seconds + 1, bytes: 200)]
            )
            if index == RadarJournalState.maximumBursts {
                #expect(growth.progress.requiresRescan == .consumerBackpressure)
                #expect(growth.progress.lastEventID == startID && growth.newBursts.isEmpty)
            } else {
                emitted.append(try #require(growth.newBursts.first))
            }
        }
        #expect(await tracker.progress().recentBursts == emitted)
    }

    @Test func nativeLocalFileChangeProducesDurableBurstWithExplicitlyUnknownProcess() async throws {
        let fixture = try RadarFixture()
        defer { fixture.cleanup() }
        let (scope, device) = try fixture.nativeScope()
        let (produced, terminal) = try await observeNativeFixture(fixture, scope: scope, device: device)
        #expect(produced.increaseBytes >= 65_536)
        #expect(produced.attribution == .unknown)
        let reopened = try RadarLiveTracker(scope: scope, journalDirectory: fixture.journal, expectExistingCheckpoint: true)
        let state = await reopened.progress()
        #expect(state.lastEventID != nil && state.requiresRescan == terminal)
        #expect(state.recentBursts == [produced])
        #expect(state.pendingChanges.contains { $0.path == scope.rootPath + "/native.bin" })
    }

    private func observeNativeFixture(
        _ fixture: RadarFixture, scope: RadarVolumeScope, device: Int32
    ) async throws -> (RadarBurstWrite, RadarLossReason?) {
        let threshold = try RadarWindowConfiguration(thresholdBytes: 1_024, windowSeconds: 30)
        let tracker = try RadarLiveTracker(scope: scope, journalDirectory: fixture.journal, configuration: threshold)
        try await tracker.seedGrowthBaseline([RadarDirectorySample(path: scope.rootPath, time: Date(), allocatedBytes: 0)])
        let started = try await tracker.beginCapture()
        let resume = try #require(started.resumeMode)
        let subscription = try RadarFSEvents.start(scope: scope, device: device, resume: resume)
        defer { subscription.cancel() }
        let physical = scope.rootPath + "/native.bin"
        let observed = try await withThrowingTaskGroup(of: RadarBurstWrite.self) { group in
            group.addTask {
                for await signal in subscription.signals {
                    switch signal {
                    case let .historyLost(reason):
                        throw SpaceGuardError.storageError(reason: "native test got history loss: \(reason)")
                    case let .changes(batch):
                        guard batch.contains(where: { $0.path == physical }) else { continue }
                        var statResult = stat()
                        guard Darwin.lstat(physical, &statResult) == 0 else {
                            throw SpaceGuardError.storageError(reason: "temporary burst measurement failed")
                        }
                        let measured = RadarDirectorySample(
                            path: scope.rootPath, time: Date(), allocatedBytes: Int64(statResult.st_blocks) * 512
                        )
                        let output = try await tracker.ingest(signal, samples: [measured])
                        return try #require(output.newBursts.first)
                    }
                }
                throw SpaceGuardError.storageError(reason: "native radar stream ended before test write")
            }
            group.addTask {
                try await Task.sleep(for: .seconds(8))
                throw SpaceGuardError.storageError(reason: "native radar did not observe the temporary write in time")
            }
            defer { group.cancelAll() }
            try await Task.sleep(for: .milliseconds(250))
            try Data(repeating: 0x53, count: 131_072).write(to: URL(fileURLWithPath: physical))
            return try #require(await group.next())
        }
        let terminal = await subscription.cancelAndWait()
        try await tracker.finishCapture(terminalLoss: terminal)
        var iterator = subscription.signals.makeAsyncIterator()
        if let remainder = await iterator.next() {
            #expect(terminal.map(RadarSignal.historyLost) == remainder)
        }
        #expect(await iterator.next() == nil)
        return (observed, terminal)
    }
}
