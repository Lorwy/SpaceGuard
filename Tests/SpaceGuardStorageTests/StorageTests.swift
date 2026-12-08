import Foundation
import SpaceGuardCore
@testable import SpaceGuardStorage
import Testing

private struct Fixture {
    let directory: URL
    let databaseURL: URL

    init() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SpaceGuard-StorageTests-\(UUID().uuidString)", isDirectory: true)
        databaseURL = directory.appendingPathComponent("index.sqlite3")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    }

    func clean() {
        // 只清理由当前测试随机创建的夹具目录。
        try? FileManager.default.removeItem(at: directory)
    }

    func database() throws -> SQLiteDatabase {
        try SQLiteDatabase(url: databaseURL)
    }
}

private let instant = Date(timeIntervalSince1970: 1_700_000_000)
private let identity = FileIdentity(volumeID: .max, fileID: (1 << 63) + 3)

private func file(
    _ path: String, parentID: Int64? = nil, id: FileIdentity = identity,
    size: SizeMetrics = SizeMetrics(logicalBytes: 15, allocatedBytes: 4096)
) -> FileNode {
    FileNode(
        parentID: parentID, name: "资料's📁", path: path, identity: id, fileType: .regularFile,
        size: size,
        timestamps: TimestampSet(
            createdAt: instant.addingTimeInterval(-10.125), modifiedAt: nil,
            accessedAt: instant.addingTimeInterval(1.25), firstSeenAt: instant
        ),
        lastSeenAt: instant.addingTimeInterval(2.5), flags: .max, permissionState: .denied
    )
}

private func snapshot(_ seconds: Double, id: FileIdentity = identity, size: Int64 = 4096) -> DirectorySnapshot {
    DirectorySnapshot(
        identity: id, path: "/fixture/同名目录", capturedAt: instant.addingTimeInterval(seconds),
        allocatedBytes: size, fileCount: 3
    )
}

private func integer(_ database: SQLiteDatabase, _ sql: String) throws -> Int64 {
    try #require(database.query(sql, decode: { try $0.integer(0) }).first)
}

private func strings(_ database: SQLiteDatabase, _ sql: String) throws -> [String] {
    try database.query(sql, decode: { try $0.text(0) })
}

@Suite
struct StorageTests {
    @Test func opensScanTablesInRealWALAndRetainsDataAfterReopen() async throws {
        let f = try Fixture()
        defer { f.clean() }
        let store = try StorageActor(databaseURL: f.databaseURL)
        let volumeUUID = UUID()
        let id = try await store.beginScan(rootPath: "/fixture/临时路径", volumeUUID: volumeUUID, startedAt: instant)
        let raw = try f.database()
        #expect(try strings(raw, "PRAGMA journal_mode") == ["wal"])
        #expect(try integer(raw, "PRAGMA user_version") == StorageSchema.currentVersion)
        let tables = try strings(raw, "SELECT name FROM sqlite_master WHERE type='table' ORDER BY name")
        #expect(Set(["DirectorySnapshot", "FileNode", "Scan"]).isSubset(of: tables))
        #expect(FileManager.default.fileExists(atPath: f.databaseURL.path + "-wal"))
        try raw.close()
        try await store.finishScan(
            id: id, status: .completed, finishedAt: instant.addingTimeInterval(1), inaccessibleCount: 4
        )
        try await store.close()
        try await store.close()
        await #expect(throws: SpaceGuardError.self) { try await store.scan(id: id) }
        let reopened = try StorageActor(databaseURL: f.databaseURL)
        let row = try #require(await reopened.scan(id: id))
        #expect(row.id == id)
        #expect(row.rootPath == "/fixture/临时路径")
        #expect(row.volumeUUID == volumeUUID)
        #expect(row.startedAt == instant)
        #expect(row.finishedAt == instant.addingTimeInterval(1))
        #expect(row.status == .completed && row.inaccessibleCount == 4)
        await #expect(throws: SpaceGuardError.self) {
            try await reopened.finishScan(id: id, status: .cancelled, inaccessibleCount: 0)
        }
        await #expect(throws: SpaceGuardError.self) {
            try await reopened.appendFileNodes([file("/fixture/after-finish")], scanID: id)
        }
        try await reopened.close()

        // 所有连接关闭后再重开、检查点和再次关闭，确保没有语句或读事务泄漏。
        let check = try f.database()
        let busy = try check.query("PRAGMA wal_checkpoint(TRUNCATE)", decode: { try $0.integer(0) })
        #expect(busy == [0])
        try check.close()
    }

    @Test func refusesFinalDatabaseSymlinkWithoutChangingItsDestination() throws {
        let f = try Fixture()
        defer { f.clean() }
        let seed = try f.database()
        try seed.execute("CREATE TABLE Sentinel (value INTEGER); INSERT INTO Sentinel VALUES (17)")
        try seed.close()
        let link = f.directory.appendingPathComponent("linked.sqlite3")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: f.databaseURL)
        #expect(throws: SpaceGuardError.self) { try StorageActor(databaseURL: link) }
        let verify = try f.database()
        #expect(try integer(verify, "PRAGMA user_version") == 0)
        #expect(try integer(verify, "SELECT value FROM Sentinel") == 17)
        #expect(try strings(verify, "PRAGMA journal_mode") == ["delete"])
        try verify.close()
    }

    @Test func rejectsFutureVersionBeforeChangingJournalOrTables() throws {
        let f = try Fixture()
        defer { f.clean() }
        let seed = try f.database()
        try seed.execute("CREATE TABLE FutureData (value INTEGER); INSERT INTO FutureData VALUES (42);")
        let futureVersion = StorageSchema.currentVersion + 1
        try seed.execute("PRAGMA user_version = \(futureVersion)")
        #expect(try strings(seed, "PRAGMA journal_mode") == ["delete"])
        try seed.close()
        #expect(throws: SpaceGuardError.storageError(reason: "unsupported SQLite schema version \(futureVersion); maximum \(StorageSchema.currentVersion)")) {
            try StorageActor(databaseURL: f.databaseURL)
        }
        let verify = try f.database()
        #expect(try integer(verify, "PRAGMA user_version") == futureVersion)
        #expect(try integer(verify, "SELECT value FROM FutureData") == 42)
        #expect(try strings(verify, "PRAGMA journal_mode") == ["delete"])
        #expect(try strings(verify, "SELECT name FROM sqlite_master WHERE type='table'") == ["FutureData"])
        try verify.close()
    }

    @Test func failedMigrationRollsBackEarlierDDLAndDoesNotAdvanceVersion() async throws {
        let f = try Fixture()
        defer { f.clean() }
        let seed = try f.database()
        try seed.execute("CREATE TABLE DirectorySnapshot (keep_me INTEGER); INSERT INTO DirectorySnapshot VALUES (31)")
        try seed.close()
        #expect(throws: SpaceGuardError.self) { try StorageActor(databaseURL: f.databaseURL) }
        let after = try f.database()
        #expect(try integer(after, "PRAGMA user_version") == 0)
        #expect(try strings(after, "SELECT name FROM sqlite_master ORDER BY name") == ["DirectorySnapshot"])
        #expect(try integer(after, "SELECT keep_me FROM DirectorySnapshot") == 31)
        try after.execute("DROP TABLE DirectorySnapshot")
        try after.close()
        let repaired = try StorageActor(databaseURL: f.databaseURL)
        try await repaired.close()
        let version = try f.database()
        #expect(try integer(version, "PRAGMA user_version") == StorageSchema.currentVersion)
        try version.close()
    }

    @Test func parallelFirstOpenAppliesMigrationExactlyOnce() async throws {
        let f = try Fixture()
        defer { f.clean() }
        let url = f.databaseURL
        let scans = try await withThrowingTaskGroup(of: Int64.self) { group in
            for index in 0..<6 {
                group.addTask {
                    let store = try StorageActor(databaseURL: url)
                    let id = try await store.beginScan(rootPath: "/fixture/bootstrap/\(index)")
                    try await store.close()
                    return id
                }
            }
            return try await group.reduce(into: Set<Int64>()) { $0.insert($1) }
        }
        #expect(scans.count == 6)
        let verify = try f.database()
        #expect(try integer(verify, "PRAGMA user_version") == StorageSchema.currentVersion)
        #expect(try integer(verify, "SELECT count(*) FROM Scan") == 6)
        try verify.close()
    }

    @Test func walReaderKeepsItsSnapshotWhileOtherConnectionsCommit() async throws {
        let f = try Fixture()
        defer { f.clean() }
        let left = try StorageActor(databaseURL: f.databaseURL)
        let right = try StorageActor(databaseURL: f.databaseURL)
        let id = try await left.beginScan(rootPath: "/fixture/wal", startedAt: instant)
        let reader = try f.database()
        try reader.execute("BEGIN")
        #expect(try integer(reader, "SELECT count(*) FROM FileNode") == 0)
        async let a = left.appendFileNodes([file("/fixture/wal/1"), file("/fixture/wal/2")], scanID: id)
        async let b = right.appendFileNodes([file("/fixture/wal/3")], scanID: id)
        let (one, two) = try await (a, b)
        #expect(one.count == 2 && two.count == 1)
        #expect(try integer(reader, "SELECT count(*) FROM FileNode") == 0)
        try reader.execute("COMMIT")
        #expect(try integer(reader, "SELECT count(*) FROM FileNode") == 3)
        try reader.close()
        try await left.close()
        try await right.close()
    }

    @Test func failedFileBatchRollsBackButPreservesCommittedRowsAndParentScope() async throws {
        let f = try Fixture()
        defer { f.clean() }
        let store = try StorageActor(databaseURL: f.databaseURL)
        let id = try await store.beginScan(rootPath: "/fixture/first", startedAt: instant)
        let other = try await store.beginScan(rootPath: "/fixture/second", startedAt: instant)
        let first = file("/fixture/first/anchor")
        let previous = try #require(await store.appendFileNodes([first], scanID: id).first)
        await #expect(throws: SpaceGuardError.self) {
            try await store.appendFileNodes([file("/fixture/first/good-before-failure"), first], scanID: id)
        }
        await #expect(throws: SpaceGuardError.self) {
            try await store.appendFileNodes(
                [file("/fixture/second/good-before-failure"), file("/fixture/second/cross-scan", parentID: previous)],
                scanID: other
            )
        }
        // 当前唯一节点的后一行 ID 是待插入的行号；自引用不能绕过父节点外键。
        await #expect(throws: SpaceGuardError.self) {
            try await store.appendFileNodes(
                [file("/fixture/first/self-parent", parentID: previous + 1)], scanID: id
            )
        }
        #expect(try await store.fileNodes(scanID: id).map(\.node) == [first])
        #expect(try await store.fileNodes(scanID: other).isEmpty)
        try await store.close()
    }

    @Test func fileNodesRoundtripHighBitsSeparateDatesAndKeepHardLinkPaths() async throws {
        let f = try Fixture()
        defer { f.clean() }
        let store = try StorageActor(databaseURL: f.databaseURL)
        let id = try await store.beginScan(rootPath: "/fixture/files", startedAt: instant)
        let parent = try #require(await store.appendFileNodes([file("/fixture/files")], scanID: id).first)
        let nodes = [
            file("/fixture/files/资料's📁", parentID: parent),
            file(
                "/fixture/files/硬链接", parentID: parent,
                size: SizeMetrics(logicalBytes: .max, allocatedBytes: .max, estimatedReclaimableBytes: 0)
            )
        ]
        let rowIDs = try await store.appendFileNodes(nodes, scanID: id)
        let firstID = try #require(rowIDs.first)
        let secondID = try #require(rowIDs.last)
        #expect(rowIDs.count == 2 && firstID < secondID)
        let page1 = try await store.fileNodes(scanID: id, parentID: parent, limit: 1)
        let page2 = try await store.fileNodes(scanID: id, parentID: parent, afterID: firstID, limit: 1)
        #expect((page1 + page2).map(\.id) == rowIDs)
        #expect((page1 + page2).map(\.node) == nodes)
        let raw = try f.database()
        #expect(try integer(raw, "SELECT volume_id FROM FileNode LIMIT 1") == -1)
        #expect(try integer(raw, "SELECT file_id FROM FileNode LIMIT 1") == Int64.min + 3)
        try raw.close()
        try await store.close()
    }

    @Test func compactAndClearAreExactIdentityScopedAndPreserveIndexRecords() async throws {
        let f = try Fixture()
        defer { f.clean() }
        let store = try StorageActor(databaseURL: f.databaseURL)
        let scan = try await store.beginScan(rootPath: "/fixture", startedAt: instant)
        let node = file("/fixture/同名目录")
        try await store.appendFileNodes([node], scanID: scan)
        let other = FileIdentity(volumeID: identity.volumeID - 1, fileID: identity.fileID)
        let older = snapshot(0)
        let tiedThen = snapshot(10, size: 1)
        let tiedLatest = snapshot(10, size: 2)
        let cutoff = snapshot(20)
        let independent = snapshot(0, id: other)
        try await store.appendSnapshots([older, tiedThen, tiedLatest, cutoff, independent])
        await #expect(throws: SpaceGuardError.self) {
            try await store.appendSnapshots([snapshot(30), snapshot(31, size: -1)])
        }
        #expect(try await store.snapshots(for: identity) == [cutoff, tiedLatest, tiedThen, older])
        #expect(try await store.compactSnapshots(for: identity, before: cutoff.capturedAt, keepingLatest: 1) == 2)
        #expect(try await store.snapshots(for: identity) == [cutoff, tiedLatest])
        #expect(try await store.clearSnapshots(for: identity) == 2)
        #expect(try await store.clearSnapshots(for: identity) == 0)
        #expect(try await store.snapshots(for: other) == [independent])
        #expect(try await store.scan(id: scan)?.status == .running)
        #expect(try await store.fileNodes(scanID: scan).map(\.node) == [node])
        try await store.close()
    }

    @Test func syntheticFiveThousandRowBatchBaseline() async throws {
        let f = try Fixture()
        defer { f.clean() }
        let store = try StorageActor(databaseURL: f.databaseURL)
        let id = try await store.beginScan(rootPath: "/fixture/baseline", startedAt: instant)
        let fixtures = (0..<5_000).map { file("/fixture/baseline/file-\($0)") }
        let clock = ContinuousClock()
        let started = clock.now
        let inserted = try await store.appendFileNodes(fixtures, scanID: id)
        let duration = started.duration(to: clock.now).components
        let elapsedMS = Double(duration.seconds) * 1_000 + Double(duration.attoseconds) / 1e15
        print("storage_batch_baseline rows=\(fixtures.count) elapsed_ms=\(elapsedMS)")
        #expect(inserted.count == fixtures.count)
        #expect(try await store.fileNodes(scanID: id, limit: fixtures.count).count == fixtures.count)
        try await store.close()
    }
}
