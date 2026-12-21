import Darwin
import Foundation
import SpaceGuardCore
@testable import SpaceGuardRadar
import Testing

private struct ColdReadFixture {
    let directory: URL
    let watched: URL
    let journal: URL
    let stateURL: URL

    init() throws {
        let manager = FileManager.default
        directory = manager.temporaryDirectory
            .appendingPathComponent("SpaceGuardRadar-coldread-\(UUID().uuidString)", isDirectory: true)
        watched = directory.appendingPathComponent("watch", isDirectory: true)
        journal = directory.appendingPathComponent("journal", isDirectory: true)
        try manager.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        for path in [watched, journal] {
            try manager.createDirectory(at: path, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }
        stateURL = journal.appendingPathComponent("radar-state-v1.json")
    }

    func cleanup() {
        // 仅删除当前测试随机建立的临时工作区。
        try? FileManager.default.removeItem(at: directory)
    }

    func scope() throws -> RadarVolumeScope {
        try RadarVolumeScope(volumeID: UUID(), rootPath: watched.path, deviceRelativePath: watched.path)
    }

    func writeRaw(_ data: Data, permissions: Int = 0o600) throws {
        let created = FileManager.default.createFile(
            atPath: stateURL.path, contents: data, attributes: [.posixPermissions: permissions]
        )
        guard created else { throw SpaceGuardError.storageError(reason: "cold read test cannot write state fixture") }
    }

    func writeState(_ state: RadarJournalState, permissions: Int = 0o600) throws {
        try writeRaw(try JSONEncoder().encode(state), permissions: permissions)
    }
}

private func burst(path: String, seconds: Int) -> RadarBurstWrite {
    RadarBurstWrite(
        id: UUID(), path: path,
        observedAt: Date(timeIntervalSince1970: 1_700_000_000 + Double(seconds)),
        windowStartedAt: Date(timeIntervalSince1970: 1_700_000_000),
        increaseBytes: 250_000_000, attribution: .unknown
    )
}

@Suite
struct RadarJournalColdReadTests {
    @Test func missingTargetsReturnNotCreatedWithoutCreatingAnything() throws {
        let fixture = try ColdReadFixture()
        defer { fixture.cleanup() }
        let scope = try fixture.scope()

        // 目录存在但 journal 尚未建立：零创建，不产生锁文件。
        #expect(try RadarJournalColdRead.snapshot(scope: scope, journalDirectory: fixture.journal) == .notCreated)
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.journal.path).isEmpty)

        // 目录不存在：同样零创建。
        let missing = fixture.directory.appendingPathComponent("never-created", isDirectory: true)
        #expect(try RadarJournalColdRead.snapshot(scope: scope, journalDirectory: missing) == .notCreated)
        #expect(!FileManager.default.fileExists(atPath: missing.path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.journal.path).isEmpty)
    }

    @Test func snapshotProjectsValidatedStateWithoutLeakingPaths() throws {
        let fixture = try ColdReadFixture()
        defer { fixture.cleanup() }
        let scope = try fixture.scope()
        let root = scope.rootPath + "/incoming"
        var state = RadarJournalState(scope: scope)
        state.cursor = RadarCheckpoint(eventID: 42, sealedByScan: false, frontierPaths: [root])
        state.pending = [RadarChange(eventID: 42, path: root)]
        state.bursts = [burst(path: root, seconds: 20)]
        state.captureOpen = true
        try fixture.writeState(state)

        let result = try RadarJournalColdRead.snapshot(scope: scope, journalDirectory: fixture.journal)
        guard case let .available(snapshot) = result else {
            Issue.record("期望读取到可用的只读摘要")
            return
        }
        #expect(snapshot.generation == state.generation)
        #expect(snapshot.lastEventID == 42)
        #expect(snapshot.requiresRescan == nil)
        #expect(snapshot.pendingChangeCount == 1)
        #expect(snapshot.recentBurstCount == 1)
        #expect(snapshot.captureOpen)
        #expect(snapshot.resumeMode == .after(41))
    }

    @Test func sealedCursorAndLossProjectResumeMode() throws {
        let fixture = try ColdReadFixture()
        defer { fixture.cleanup() }
        let scope = try fixture.scope()
        var sealed = RadarJournalState(scope: scope)
        sealed.cursor = RadarCheckpoint(eventID: 42, sealedByScan: true, frontierPaths: [])
        try fixture.writeState(sealed)
        let sealedResult = try RadarJournalColdRead.snapshot(scope: scope, journalDirectory: fixture.journal)
        #expect(sealedResult == .available(RadarColdSnapshot(state: sealed)))

        var lost = RadarJournalState(scope: scope)
        lost.loss = .nativeOverflow
        try fixture.writeState(lost)
        let lostResult = try RadarJournalColdRead.snapshot(scope: scope, journalDirectory: fixture.journal)
        guard case let .available(lostSnapshot) = lostResult else {
            Issue.record("期望读取到已丢失历史的只读摘要")
            return
        }
        #expect(lostSnapshot.requiresRescan == .nativeOverflow)
        #expect(lostSnapshot.resumeMode == nil)
        #expect(lostSnapshot.lastEventID == nil)
        #expect(!lostSnapshot.captureOpen)
    }

    @Test func coldReadIsZeroWriteAndNeverCreatesWriterLock() throws {
        let fixture = try ColdReadFixture()
        defer { fixture.cleanup() }
        let scope = try fixture.scope()
        var state = RadarJournalState(scope: scope)
        state.captureOpen = true
        try fixture.writeState(state)
        let beforeData = try Data(contentsOf: fixture.stateURL)
        let beforeAttributes = try FileManager.default.attributesOfItem(atPath: fixture.stateURL.path)
        let beforeModified = beforeAttributes[.modificationDate] as? Date
        let beforeEntries = try FileManager.default.contentsOfDirectory(atPath: fixture.journal.path)
        #expect(beforeEntries == ["radar-state-v1.json"])

        _ = try RadarJournalColdRead.snapshot(scope: scope, journalDirectory: fixture.journal)

        #expect(try Data(contentsOf: fixture.stateURL) == beforeData)
        let afterAttributes = try FileManager.default.attributesOfItem(atPath: fixture.stateURL.path)
        let afterModified = afterAttributes[.modificationDate] as? Date
        #expect(afterModified == beforeModified)
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.journal.path) == beforeEntries)
        #expect(!FileManager.default.fileExists(atPath: fixture.journal.appendingPathComponent("radar-writer.lock").path))
    }

    @Test func coldReadWorksWhileTrackerHoldsWriterLock() async throws {
        let fixture = try ColdReadFixture()
        defer { fixture.cleanup() }
        let scope = try fixture.scope()
        let tracker = try RadarLiveTracker(scope: scope, journalDirectory: fixture.journal)
        try await tracker.beginCapture()
        let progress = await tracker.progress()

        let result = try RadarJournalColdRead.snapshot(scope: scope, journalDirectory: fixture.journal)
        guard case let .available(snapshot) = result else {
            Issue.record("期望在写入方持锁时仍能冷读")
            return
        }
        #expect(snapshot.generation == progress.generation)
        #expect(snapshot.captureOpen)
        #expect(snapshot.resumeMode == .fromNow)
        #expect(FileManager.default.fileExists(atPath: fixture.journal.appendingPathComponent("radar-writer.lock").path))
    }

    @Test func rejectsOverPermissiveJournalFileAndDirectory() throws {
        let fixture = try ColdReadFixture()
        defer { fixture.cleanup() }
        let scope = try fixture.scope()
        try fixture.writeState(RadarJournalState(scope: scope), permissions: 0o644)
        let fileError = #expect(throws: SpaceGuardError.self) {
            _ = try RadarJournalColdRead.snapshot(scope: scope, journalDirectory: fixture.journal)
        }
        #expect(!String(describing: fileError).contains(fixture.directory.path))

        let loose = try ColdReadFixture()
        defer { loose.cleanup() }
        let looseScope = try loose.scope()
        let wideDir = loose.directory.appendingPathComponent("open-journal", isDirectory: true)
        try FileManager.default.createDirectory(
            at: wideDir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o755]
        )
        let wideStateURL = wideDir.appendingPathComponent("radar-state-v1.json")
        let created = FileManager.default.createFile(
            atPath: wideStateURL.path, contents: try JSONEncoder().encode(RadarJournalState(scope: looseScope)),
            attributes: [.posixPermissions: 0o600]
        )
        #expect(created)
        let dirError = #expect(throws: SpaceGuardError.self) {
            _ = try RadarJournalColdRead.snapshot(scope: looseScope, journalDirectory: wideDir)
        }
        #expect(!String(describing: dirError).contains(wideDir.path))
    }

    @Test func rejectsSymlinkAndHardLinkJournal() throws {
        let fixture = try ColdReadFixture()
        defer { fixture.cleanup() }
        let scope = try fixture.scope()
        let target = fixture.directory.appendingPathComponent("elsewhere.json")
        try Data("{}".utf8).write(to: target)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
        try FileManager.default.createSymbolicLink(at: fixture.stateURL, withDestinationURL: target)
        #expect(throws: SpaceGuardError.self) {
            _ = try RadarJournalColdRead.snapshot(scope: scope, journalDirectory: fixture.journal)
        }

        let linked = try ColdReadFixture()
        defer { linked.cleanup() }
        let linkedScope = try linked.scope()
        try linked.writeState(RadarJournalState(scope: linkedScope))
        let extra = linked.directory.appendingPathComponent("extra-link.json").path
        #expect(link(linked.stateURL.path, extra) == 0)
        #expect(throws: SpaceGuardError.self) {
            _ = try RadarJournalColdRead.snapshot(scope: linkedScope, journalDirectory: linked.journal)
        }
    }

    @Test func rejectsOversizedCorruptAndInvalidState() throws {
        let fixture = try ColdReadFixture()
        defer { fixture.cleanup() }
        let scope = try fixture.scope()

        // 超过 2 MiB 上限：有效 JSON 后追加空白填充，必须在解码前被字节数拒绝。
        try fixture.writeState(RadarJournalState(scope: scope))
        let handle = try FileHandle(forWritingTo: fixture.stateURL)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(repeating: 0x20, count: 2_097_153))
        try handle.close()
        #expect(throws: SpaceGuardError.self) {
            _ = try RadarJournalColdRead.snapshot(scope: scope, journalDirectory: fixture.journal)
        }

        // 损坏 JSON。
        try fixture.writeRaw(Data("{ not-json".utf8))
        #expect(throws: SpaceGuardError.self) {
            _ = try RadarJournalColdRead.snapshot(scope: scope, journalDirectory: fixture.journal)
        }

        // 记录越界：无游标却存在待复核变化。
        var invalid = RadarJournalState(scope: scope)
        invalid.pending = [RadarChange(eventID: 1, path: scope.rootPath + "/orphan")]
        try fixture.writeState(invalid)
        #expect(throws: SpaceGuardError.self) {
            _ = try RadarJournalColdRead.snapshot(scope: scope, journalDirectory: fixture.journal)
        }
    }

    @Test func rejectsScopeMismatch() throws {
        let fixture = try ColdReadFixture()
        defer { fixture.cleanup() }
        let scope = try fixture.scope()
        try fixture.writeState(RadarJournalState(scope: scope))
        let other = try fixture.scope()
        #expect(throws: SpaceGuardError.self) {
            _ = try RadarJournalColdRead.snapshot(scope: other, journalDirectory: fixture.journal)
        }
    }
}