import Foundation
import SpaceGuardCore
@testable import SpaceGuardStorage
import Testing

private struct FeatureFixture {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("SpaceGuard-FeatureSchema-\(UUID())", isDirectory: true)
    var url: URL { directory.appendingPathComponent("ledger.sqlite3") }
    let v3Receipt = UUID()
    let v3Journal = UUID()

    init() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    }

    func remove() {
        // 只清理这一测试创建的专属数据库目录。
        try? FileManager.default.removeItem(at: directory)
    }

    func versionOne(adding statement: String? = nil) throws {
        let db = try SQLiteDatabase(url: url)
        try db.enableConnectionOptions()
        try db.enableWAL()
        try db.transaction {
            try db.execute(StorageSchema.createVersion1)
            try db.execute(
                """
                INSERT INTO Scan (id, root_path, started_at, status) VALUES (7, '/fixture/v1', 1700000000, 'running');
                INSERT INTO FileNode (id, scan_id, volume_id, file_id, name, path, file_type, logical_size,
                    allocated_size, first_seen_at, last_seen_at, flags, permission_state) VALUES
                    (19, 7, -1, -2, 'old', '/fixture/v1/old', 'regularFile', 23, 4096, 1700000000, 1700000000, 0, 'accessible');
                INSERT INTO DirectorySnapshot (id, volume_id, file_id, path, captured_at, allocated_size, file_count)
                    VALUES (5, -1, -2, '/fixture/v1', 1700000000, 4096, 3);
                PRAGMA user_version = 1;
                """
            )
            if let statement { try db.execute(statement) }
        }
        try db.close()
    }

    func versionTwo(adding statement: String? = nil) throws {
        try versionOne()
        let db = try openRaw()
        try db.enableConnectionOptions()
        try db.transaction {
            try db.execute(StorageSchema.createVersion2)
            try db.run(
                """
                INSERT INTO FileEvent (id, kind, event_id, volume_id, path, observed_at, resolution_state)
                VALUES (42, 'change', -1, -1, '/fixture/legacy', ?, 'pending')
                """, [try .ledgerTime(clock)]
            )
            try db.execute("PRAGMA user_version = 2")
            if let statement { try db.execute(statement) }
        }
        try db.close()
    }

    func versionThree(adding statement: String? = nil) throws {
        try versionTwo()
        let db = try openRaw()
        try db.enableConnectionOptions()
        try db.transaction {
            try db.execute(StorageSchema.createVersion3)
            try db.run(
                """
                INSERT INTO FileEvent (id, kind, volume_id, path, observed_at,
                    delta_bytes, window_started_at, process_pid, process_name)
                VALUES (43, 'burstWrite', 7, '/fixture/retained-burst', ?, 350000000, ?, 19, 'fixture-hint')
                """, [try .ledgerTime(clock), try .ledgerTime(clock.addingTimeInterval(-1))]
            )
            try db.run(
                "INSERT INTO FileEventReplayReceipt (id, journal_id, volume_id, event_count) VALUES (?, ?, -1, 1)",
                [.text(v3Receipt.uuidString), .text(v3Journal.uuidString)]
            )
            try db.run(
                """
                INSERT INTO FileEvent (id, kind, event_id, volume_id, path, observed_at, resolution_state,
                    replay_receipt_id, replay_journal_id, replay_position, replay_initial_resolution)
                VALUES (44, 'change', 19, -1, '/fixture/replayed', ?, 'pending', ?, ?, 0, 'pending')
                """, [try .ledgerTime(clock), .text(v3Receipt.uuidString), .text(v3Journal.uuidString)]
            )
            try db.execute("PRAGMA user_version = 3")
            if let statement { try db.execute(statement) }
        }
        try db.close()
    }

    func versionFiveWithUntimedApp() throws {
        try versionThree()
        let db = try openRaw()
        try db.enableConnectionOptions()
        try db.transaction {
            try db.execute(StorageSchema.createVersion4)
            try db.execute(StorageSchema.createVersion5)
            try db.execute("""
                INSERT INTO AppIdentity (id, bundle_id, team_id, app_name, version, signature_state, volume_id, file_id)
                VALUES (60, 'com.fixture.legacy-app', 'TEAMOLD', 'Legacy App', '5', 'signed', 1, 9);
                PRAGMA user_version = 5;
                """)
        }
        try db.close()
    }

    func openRaw() throws -> SQLiteDatabase { try SQLiteDatabase(url: url) }
}

private let clock = Date(timeIntervalSince1970: 1_700_000_000)
private let installation = FileIdentity(volumeID: UInt64.max, fileID: UInt64.max - 1)

private func sqliteNumber(_ db: SQLiteDatabase, _ sql: String) throws -> Int64 {
    try #require(db.query(sql, decode: { try $0.integer(0) }).first)
}

private func tableNames(_ db: SQLiteDatabase) throws -> [String] {
    try db.query("SELECT name FROM sqlite_master WHERE type = 'table' ORDER BY name", decode: { try $0.text(0) })
}

private func appFixture(_ inode: UInt64 = .max - 1) -> AppIdentity {
    AppIdentity(
        installation: FileIdentity(volumeID: .max, fileID: inode),
        bundleID: "com.fixture.账本", name: "合成 App", version: "1", signatureState: .unknown
    )
}

private func manifestItem(
    id: UUID = UUID(), name: String, risk: RiskLevel = .r1
) -> OperationManifestItem {
    OperationManifestItem(
        id: id, identity: installation, canonicalPath: "/fixture/\(name)", fileType: .regularFile, logicalBytes: 23,
        modifiedAt: Date(timeIntervalSinceReferenceDate: 721_692_800.1234567), riskLevel: risk, ruleID: "fixture.rule"
    )
}

private func replayChange(
    _ path: String, eventID: UInt64 = .max, volumeID: UInt64 = .max,
    time: Date = clock, resolution: FileEventResolution = .pending
) -> FileEvent {
    FileEvent(volumeID: volumeID, path: path, observedAt: time, detail: .change(eventID: eventID, resolution: resolution))
}

private func burstObservation(
    id: UUID = UUID(), path: String = "/fixture/burst", observed: Date = clock,
    started: Date = clock.addingTimeInterval(-1), bytes: Int64 = 350_000_000
) -> RadarBurstObservation {
    RadarBurstObservation(id: id, path: path, observedAt: observed, windowStartedAt: started, deltaBytes: bytes)
}

@Suite
struct FeatureSchemaTests {
    @Test func v6MigrationRollsBackFirstColumnIfSecondCannotBeAdded() throws {
        let fixture = try FeatureFixture()
        defer { fixture.remove() }
        try fixture.versionFiveWithUntimedApp()
        let before = try fixture.openRaw()
        try before.execute("ALTER TABLE AppIdentity ADD COLUMN identity_conflicted INTEGER NOT NULL DEFAULT 0")
        try before.close()

        #expect(throws: SpaceGuardError.self) { _ = try FeatureLedger(databaseURL: fixture.url) }

        let after = try fixture.openRaw()
        #expect(try sqliteNumber(after, "PRAGMA user_version") == 5)
        #expect(try sqliteNumber(after, """
            SELECT COUNT(*) FROM pragma_table_info('AppIdentity') WHERE name = 'identity_observed_at'
            """) == 0)
        #expect(try sqliteNumber(after, "SELECT COUNT(*) FROM AppIdentity WHERE id = 60 AND version = '5'") == 1)
        try after.close()
    }

    @Test func v6KeepsLegacyAppWithoutInventingAnObservationTime() async throws {
        let fixture = try FeatureFixture()
        defer { fixture.remove() }
        try fixture.versionFiveWithUntimedApp()
        let ledger = try FeatureLedger(databaseURL: fixture.url)
        let legacy = try #require(await ledger.appIdentities(bundleID: "com.fixture.legacy-app").first)
        #expect(legacy.id == 60)
        #expect(legacy.app.teamID == "TEAMOLD")
        #expect(legacy.app.version == "5")
        #expect(legacy.app.signatureState == .signed)

        let raw = try fixture.openRaw()
        #expect(try sqliteNumber(raw, "PRAGMA user_version") == 6)
        #expect(try sqliteNumber(raw, """
            SELECT COUNT(*) FROM AppIdentity
            WHERE id = 60 AND identity_observed_at IS NULL AND identity_conflicted = 0
            """) == 1)
        try raw.close()

        let timelessWrite = AppIdentity(
            installation: legacy.app.installation, bundleID: legacy.app.bundleID,
            teamID: "TEAMFRESH", name: "Fixture App", version: "6", signatureState: .signed
        )
        _ = try await ledger.recordOwnershipSnapshot(
            apps: [AppIdentityObservation(identity: timelessWrite, observedAt: clock)],
            makeEdges: { _ in [] }
        )
        #expect(try await ledger.recordAppIdentity(legacy.app) == legacy.id)
        #expect(try await ledger.appIdentities(bundleID: legacy.app.bundleID).first?.app == timelessWrite)
        try await ledger.close()
    }

    @Test func upgradesActualV1AndPreservesCommittedIndexAcrossBothActors() async throws {
        let fixture = try FeatureFixture()
        defer { fixture.remove() }
        try fixture.versionOne()
        let before = try fixture.openRaw()
        #expect(try sqliteNumber(before, "PRAGMA user_version") == 1)
        #expect(try tableNames(before) == ["DirectorySnapshot", "FileNode", "Scan"])
        try before.close()

        let url = fixture.url
        async let openingLedger = FeatureLedger(databaseURL: url)
        async let openingStorage = StorageActor(databaseURL: url)
        let (ledger, storage) = try await (openingLedger, openingStorage)
        let scan = try #require(await storage.scan(id: 7))
        let oldFile = try #require(await storage.fileNodes(scanID: scan.id).first)
        let oldSnapshot = try #require(await storage.snapshots(for: installation).first)
        #expect(scan.rootPath == "/fixture/v1" && scan.startedAt == clock)
        #expect(oldFile.id == 19 && oldFile.node.identity == installation && oldFile.node.size.logicalBytes == 23)
        #expect(oldSnapshot.path == "/fixture/v1" && oldSnapshot.fileCount == 3 && oldSnapshot.allocatedBytes == 4096)

        async let appID = ledger.recordAppIdentity(appFixture())
        async let newScan = storage.beginScan(rootPath: "/fixture/new", startedAt: clock)
        let (app, scanID) = try await (appID, newScan)
        let evidence = OwnershipEdge(
            fileNodeID: oldFile.id, appIdentityID: app, evidence: .references, confidence: 0.75,
            firstSeenAt: clock, lastVerifiedAt: clock
        )
        try await ledger.recordOwnershipEdges([evidence])
        #expect(try await ledger.ownershipEdges(fileNodeID: oldFile.id) == [evidence])
        #expect(try await storage.scan(id: scanID)?.rootPath == "/fixture/new")
        try await ledger.close()
        #expect(try await storage.scan(id: 7) == scan)
        try await storage.close()

        let reopened = try FeatureLedger(databaseURL: fixture.url)
        #expect(try await reopened.ownershipEdges(fileNodeID: oldFile.id) == [evidence])
        try await reopened.close()
        let after = try fixture.openRaw()
        #expect(try sqliteNumber(after, "PRAGMA user_version") == StorageSchema.currentVersion)
        #expect(try after.query("PRAGMA journal_mode", decode: { try $0.text(0) }) == ["wal"])
        #expect(try after.query("PRAGMA integrity_check", decode: { try $0.text(0) }) == ["ok"])
        #expect(try tableNames(after) == [
            "AppIdentity", "CleanupRule", "DirectorySnapshot", "FileEvent", "FileEventReplayReceipt", "FileNode",
            "Operation", "OperationItem", "OwnershipEdge", "RulePackVersion", "Scan", "ScanSnapshotBatch"
        ])
        try after.close()
    }

    @Test func lateMigrationFailureRollsBackNewTablesAndRetainsV1Rows() async throws {
        let fixture = try FeatureFixture()
        defer { fixture.remove() }
        try fixture.versionOne(adding: "CREATE TABLE FileEvent (sentinel INTEGER); INSERT INTO FileEvent VALUES (61);")
        #expect(throws: SpaceGuardError.self) { try FeatureLedger(databaseURL: fixture.url) }
        let failed = try fixture.openRaw()
        #expect(try sqliteNumber(failed, "PRAGMA user_version") == 1)
        #expect(try tableNames(failed) == ["DirectorySnapshot", "FileEvent", "FileNode", "Scan"])
        #expect(try sqliteNumber(failed, "SELECT sentinel FROM FileEvent") == 61)
        #expect(try sqliteNumber(failed, "SELECT logical_size FROM FileNode WHERE id = 19") == 23)
        #expect(try sqliteNumber(failed, "SELECT allocated_size FROM DirectorySnapshot") == 4096)
        try failed.execute("DROP TABLE FileEvent")
        try failed.close()
        let repaired = try FeatureLedger(databaseURL: fixture.url)
        try await repaired.close()
    }

    @Test func invalidV1PredecessorDoesNotBecomeV2() throws {
        let fixture = try FeatureFixture()
        defer { fixture.remove() }
        let raw = try fixture.openRaw()
        try raw.execute("CREATE TABLE Sentinel (value INTEGER); PRAGMA user_version = 1")
        #expect(throws: SpaceGuardError.storageError(reason: "incomplete storage schema")) {
            try FeatureLedger(databaseURL: fixture.url)
        }
        #expect(try sqliteNumber(raw, "PRAGMA user_version") == 1)
        #expect(try tableNames(raw) == ["Sentinel"])
        try raw.close()
    }

    @Test func ownershipSeparatesInstalledCopiesAndRejectsOrphanEvidenceAtomically() async throws {
        let fixture = try FeatureFixture()
        defer { fixture.remove() }
        try fixture.versionOne()
        let ledger = try FeatureLedger(databaseURL: fixture.url)
        let firstCopy = appFixture()
        let secondCopy = appFixture(512)
        let first = try await ledger.recordAppIdentity(firstCopy)
        let second = try await ledger.recordAppIdentity(secondCopy)
        #expect(first != second)
        #expect(try await ledger.recordAppIdentity(firstCopy) == first)
        #expect(try await ledger.appIdentities(bundleID: firstCopy.bundleID).map(\.app) == [firstCopy, secondCopy])

        let strong = OwnershipEdge(
            fileNodeID: 19, appIdentityID: first, evidence: .ownedBy, confidence: 0.834567891234567,
            firstSeenAt: clock, lastVerifiedAt: clock.addingTimeInterval(2)
        )
        let orphan = OwnershipEdge(
            fileNodeID: 100, appIdentityID: second, evidence: .sharedBy, confidence: 0.5,
            firstSeenAt: clock, lastVerifiedAt: clock
        )
        await #expect(throws: SpaceGuardError.self) { try await ledger.recordOwnershipEdges([strong, orphan]) }
        #expect(try await ledger.ownershipEdges(fileNodeID: 19).isEmpty)
        try await ledger.recordOwnershipEdges([strong])
        let late = OwnershipEdge(
            fileNodeID: 19, appIdentityID: first, evidence: .ownedBy, confidence: 0.5,
            firstSeenAt: clock.addingTimeInterval(-5), lastVerifiedAt: clock
        )
        try await ledger.recordOwnershipEdges([late])
        let latest = try #require(await ledger.ownershipEdges(fileNodeID: 19).first)
        #expect(latest.confidence == strong.confidence)
        #expect(latest.lastVerifiedAt == strong.lastVerifiedAt && latest.firstSeenAt == late.firstSeenAt)
        try await ledger.close()
    }

    @Test func rulePackRollbackKeepsOtherSourcesAndFailedUpdatesAreAtomic() async throws {
        let fixture = try FeatureFixture()
        defer { fixture.remove() }
        let ledger = try FeatureLedger(databaseURL: fixture.url)
        let builtin = RulePackVersion(
            version: "1", source: .builtin, installedAt: clock, isActive: true, rollbackEligible: false
        )
        let first = RulePackVersion(
            version: "1", source: .ota, signatureEd25519: Data(repeating: 0x12, count: 64),
            installedAt: clock, isActive: true, rollbackEligible: true
        )
        let second = RulePackVersion(
            version: "2", source: .ota, signatureEd25519: Data(repeating: 0x34, count: 64),
            installedAt: clock.addingTimeInterval(10), isActive: true, rollbackEligible: false
        )
        let rule = CleanupRule(id: "fixture", definitionJSON: "{ \"标题\": \"目录's\" }", enabled: false)
        try await ledger.storeRulePack(builtin, rules: [rule])
        try await ledger.storeRulePack(first, rules: [rule])
        await #expect(throws: SpaceGuardError.self) { try await ledger.storeRulePack(second, rules: [rule, rule]) }
        #expect(try await ledger.activeRulePack(source: .ota) == first)
        #expect(try await ledger.cleanupRules(source: .ota, version: "2").isEmpty)
        try await ledger.storeRulePack(second, rules: [rule])
        #expect(try await ledger.activeRulePack(source: .ota) == second)
        #expect(try await ledger.activeRulePack(source: .builtin) == builtin)
        await #expect(throws: SpaceGuardError.self) {
            try await ledger.recordRulePackRollback(source: .ota, to: "missing")
        }
        #expect(try await ledger.activeRulePack(source: .ota) == second)
        try await ledger.recordRulePackRollback(source: .ota, to: "1")
        #expect(try await ledger.activeRulePack(source: .ota) == first)
        #expect(try await ledger.cleanupRules(source: .ota, version: "1") == [rule])
        #expect(try await ledger.rulePackVersion(source: .ota, version: "1") == first)
        #expect(try await ledger.rulePackVersion(source: .ota, version: "missing") == nil)
        let allVersions = try await ledger.allRulePackVersions(source: .ota)
        #expect(allVersions.map(\.version) == ["1", "2"])

        try await ledger.deactivateRulePack(source: .ota)
        #expect(try await ledger.activeRulePack(source: .ota) == nil)
        #expect(try await ledger.allRulePackVersions(source: .ota).count == 2)
        try await ledger.close()

        let reopened = try FeatureLedger(databaseURL: fixture.url)
        #expect(try await reopened.activeRulePack(source: .ota) == nil)
        #expect(try await reopened.rulePackVersion(source: .ota, version: "1")?.rollbackEligible == true)
        try await reopened.close()
    }

    @Test func operationAndOrderedItemsCommitTogetherAndRetainExactManifest() async throws {
        let fixture = try FeatureFixture()
        defer { fixture.remove() }
        let ledger = try FeatureLedger(databaseURL: fixture.url)
        let first = manifestItem(name: "A")
        let second = manifestItem(name: "B", risk: .r3)
        let created = Date(timeIntervalSinceReferenceDate: 721_692_801.1234567)
        let duplicate = OperationManifest(
            createdAt: created, operationType: .trash, items: [first, manifestItem(id: first.id, name: "C")]
        )
        let protected = OperationManifest(createdAt: created, operationType: .trash, items: [manifestItem(name: "R4", risk: .r4)])
        await #expect(throws: SpaceGuardError.self) { try await ledger.storeOperationManifest(duplicate) }
        await #expect(throws: SpaceGuardError.self) { try await ledger.storeOperationManifest(protected) }
        let raw = try fixture.openRaw()
        for table in ["Operation", "OperationItem"] {
            #expect(try sqliteNumber(raw, "SELECT count(*) FROM \(table)") == 0)
        }
        try raw.close()
        let manifest = OperationManifest(
            createdAt: created, operationType: .cleanup, items: [second, first], estimatedReclaimableBytes: 8192
        )
        try await ledger.storeOperationManifest(manifest)
        let record = try #require(await ledger.operation(id: manifest.id))
        #expect(record.manifest == manifest)
        #expect(record.status == .pending && record.actualFreedBytes == nil)
        #expect(record.outcomes == [OperationItemOutcome(itemID: second.id, status: .pending),
                                    OperationItemOutcome(itemID: first.id, status: .pending)])
        try await ledger.close()
    }

    @Test func operationProgressFailureRollsBackAndIndependentConnectionSeesTerminalResults() async throws {
        let fixture = try FeatureFixture()
        defer { fixture.remove() }
        let writer = try FeatureLedger(databaseURL: fixture.url)
        let reader = try FeatureLedger(databaseURL: fixture.url)
        let one = manifestItem(name: "A")
        let two = manifestItem(name: "B")
        let manifest = OperationManifest(operationType: .trash, items: [one, two], estimatedReclaimableBytes: 8192)
        try await writer.storeOperationManifest(manifest)
        let completed = OperationItemOutcome(itemID: one.id, status: .completed, trashPath: "/fixture/trash/A")
        let invalid = OperationItemOutcome(itemID: UUID(), status: .failed)
        let skipped = OperationItemOutcome(itemID: two.id, status: .toctouMismatch, error: "fixture mismatch")
        await #expect(throws: SpaceGuardError.self) {
            try await writer.recordOperationProgress(id: manifest.id, outcomes: [completed, invalid])
        }
        await #expect(throws: SpaceGuardError.self) {
            try await writer.recordOperationProgress(id: manifest.id, outcomes: [completed], finalStatus: .completed)
        }
        #expect(try await reader.operation(id: manifest.id)?.outcomes.map(\.status) == [.pending, .pending])
        try await writer.recordOperationProgress(id: manifest.id, outcomes: [completed])
        #expect(try await reader.operation(id: manifest.id)?.outcomes.map(\.status) == [.completed, .pending])
        try await writer.recordOperationProgress(id: manifest.id, outcomes: [skipped], finalStatus: .partiallyCompleted)
        let result = try #require(await reader.operation(id: manifest.id))
        #expect(result.status == .partiallyCompleted)
        #expect(result.actualFreedBytes == nil && result.manifest.estimatedReclaimableBytes == 8192)
        #expect(result.outcomes == [completed, skipped])
        try await writer.recordRestoredOperationItem(operationID: manifest.id, itemID: one.id)
        let restored = try #require(await reader.operation(id: manifest.id)?.outcomes.first)
        #expect(restored.status == .restored && restored.trashPath == completed.trashPath)
        try await writer.close()
        try await reader.close()
    }

    @Test func finalStateCannotOverstateResultsAndFailedFinalizationRollsBackOutcomes() async throws {
        let fixture = try FeatureFixture()
        defer { fixture.remove() }
        let ledger = try FeatureLedger(databaseURL: fixture.url)
        let item = manifestItem(name: "status")
        let manifest = OperationManifest(operationType: .trash, items: [item])
        try await ledger.storeOperationManifest(manifest)
        let failed = OperationItemOutcome(itemID: item.id, status: .failed, error: "fixture")
        for overstated in [OperationStatus.completed, .partiallyCompleted] {
            await #expect(throws: SpaceGuardError.self) {
                try await ledger.recordOperationProgress(id: manifest.id, outcomes: [failed], finalStatus: overstated)
            }
            #expect(try await ledger.operation(id: manifest.id)?.status == .pending)
            #expect(try await ledger.operation(id: manifest.id)?.outcomes.first?.status == .pending)
        }
        try await ledger.recordOperationProgress(id: manifest.id, outcomes: [failed], finalStatus: .failed)
        #expect(try await ledger.operation(id: manifest.id)?.status == .failed)
        try await ledger.close()
    }

    @Test func adjacentRepresentableTimestampsAreNotMergedAcrossWindowBoundary() async throws {
        let fixture = try FeatureFixture()
        defer { fixture.remove() }
        let ledger = try FeatureLedger(databaseURL: fixture.url)
        let reference = 721_692_800.0
        let first = Date(timeIntervalSinceReferenceDate: reference)
        let next = Date(timeIntervalSinceReferenceDate: reference.nextUp)
        let inside = FileEvent(
            volumeID: 1, path: "/fixture/inside", observedAt: first, detail: .change(eventID: 7, resolution: .pending)
        )
        let outside = FileEvent(
            volumeID: 1, path: "/fixture/outside", observedAt: next, detail: .change(eventID: 8, resolution: .pending)
        )
        try await ledger.appendFileEvents([inside, outside])
        let window = try await ledger.fileEvents(volumeID: 1, from: first, before: next)
        #expect(window.map(\.event) == [inside])
        let early = FileEvent(
            volumeID: 1, path: "/fixture/before-epoch", observedAt: Date(timeIntervalSinceReferenceDate: -5.25),
            detail: outside.detail
        )
        let justBefore = FileEvent(
            volumeID: 1, path: "/fixture/recent-before-epoch", observedAt: Date(timeIntervalSinceReferenceDate: -0.25),
            detail: inside.detail
        )
        try await ledger.appendFileEvents([justBefore, early])
        let earlyWindow = try await ledger.fileEvents(
            volumeID: 1, from: early.observedAt, before: Date(timeIntervalSinceReferenceDate: 0)
        )
        #expect(earlyWindow.map(\.event) == [justBefore, early])
        try await ledger.close()
    }

    @Test func eventKindsHalfOpenWindowAndProcessUnknownRemainDistinct() async throws {
        let fixture = try FeatureFixture()
        defer { fixture.remove() }
        let ledger = try FeatureLedger(databaseURL: fixture.url)
        let path = "/fixture/radar"
        let volume = UInt64.max
        let change = FileEvent(volumeID: volume, path: path, observedAt: clock, detail: .change(eventID: .max, resolution: .pending))
        let start = clock.addingTimeInterval(-30)
        let unknown = FileEvent(
            volumeID: volume, path: path, observedAt: clock,
            detail: .burstWrite(deltaBytes: 4_096, windowStartedAt: start, process: nil)
        )
        let observed = FileEvent(
            volumeID: volume, path: path, observedAt: clock.addingTimeInterval(1),
            detail: .burstWrite(
                deltaBytes: 8192, windowStartedAt: start,
                process: WritingProcess(pid: 71, parentChain: [.init(pid: 6, name: "fixture-parent")])
            )
        )
        let boundary = FileEvent(volumeID: volume, path: path, observedAt: clock.addingTimeInterval(2), detail: observed.detail)
        let otherVolume = FileEvent(volumeID: 8, path: path, observedAt: clock, detail: change.detail)
        let ids = try await ledger.appendFileEvents([change, unknown, observed, boundary, otherVolume])
        let results = try await ledger.fileEvents(volumeID: volume, from: clock, before: boundary.observedAt)
        #expect(results.map(\.event) == [observed, unknown, change])
        #expect(try await ledger.fileEvents(volumeID: volume, from: clock, before: boundary.observedAt, kind: .burstWrite)
            .map(\.event) == [observed, unknown])
        let changeID = try #require(ids.first)
        try await ledger.updateFileEventResolution(id: changeID, to: .needsRescan)
        let updated = try #require(await ledger.fileEvents(
            volumeID: volume, from: clock, before: boundary.observedAt, kind: .change
        ).first)
        #expect(updated.event.detail == .change(eventID: .max, resolution: .needsRescan))
        let knownID = try #require(results.first?.id)
        await #expect(throws: SpaceGuardError.self) {
            try await ledger.updateFileEventResolution(id: knownID, to: .resolved)
        }
        await #expect(throws: SpaceGuardError.self) { try await ledger.appendFileEvents([unknown, change]) }
        #expect(try await ledger.fileEvents(volumeID: volume, from: clock, before: boundary.observedAt).count == 3)
        try await ledger.close()
    }

    @Test func upgradesRealV2KeepingUnknownLegacySeparateFromReplayJournals() async throws {
        let fixture = try FeatureFixture()
        defer { fixture.remove() }
        try fixture.versionTwo()
        let before = try fixture.openRaw()
        #expect(try sqliteNumber(before, "PRAGMA user_version") == 2)
        #expect(try sqliteNumber(before, "SELECT id FROM FileEvent") == 42)
        try before.close()

        let ledger = try FeatureLedger(databaseURL: fixture.url)
        let storage = try StorageActor(databaseURL: fixture.url)
        #expect(try await storage.scan(id: 7)?.rootPath == "/fixture/v1")
        let event = replayChange("/fixture/legacy")
        await #expect(throws: SpaceGuardError.self) { try await ledger.appendFileEvents([event]) }
        let first = try await ledger.recordFileEventReplay(
            receiptID: UUID(), journalID: UUID(), volumeID: .max, changes: [event]
        )
        let second = try await ledger.recordFileEventReplay(
            receiptID: UUID(), journalID: UUID(), volumeID: .max, changes: [event]
        )
        let visible = try await ledger.fileEvents(volumeID: .max, from: clock, before: clock.addingTimeInterval(1))
        #expect(visible.map(\.id) == second + first + [42])
        #expect(visible.map(\.event) == [event, event, event])
        try await ledger.close()
        try await storage.close()

        let after = try fixture.openRaw()
        #expect(try sqliteNumber(after, "PRAGMA user_version") == StorageSchema.currentVersion)
        #expect(try sqliteNumber(after, "SELECT id FROM FileEvent WHERE replay_journal_id IS NULL") == 42)
        #expect(try after.query("PRAGMA foreign_key_check", decode: { try $0.text(0) }).isEmpty)
        #expect(try after.query("PRAGMA integrity_check", decode: { try $0.text(0) }) == ["ok"])
        try after.close()
    }

    @Test func lateV3MigrationFailureLeavesV2RowsVersionAndUniqueIndex() async throws {
        let fixture = try FeatureFixture()
        defer { fixture.remove() }
        try fixture.versionTwo(adding: "CREATE INDEX FileEvent_replay_order ON FileEvent(volume_id)")
        #expect(throws: SpaceGuardError.self) { try FeatureLedger(databaseURL: fixture.url) }
        let after = try fixture.openRaw()
        #expect(try sqliteNumber(after, "PRAGMA user_version") == 2)
        #expect(try sqliteNumber(after, "SELECT id FROM FileEvent") == 42)
        #expect(try sqliteNumber(after, "SELECT count(*) FROM pragma_table_info('FileEvent')") == 12)
        #expect(try sqliteNumber(after, "SELECT count(*) FROM sqlite_master WHERE name = 'FileEventReplayReceipt'") == 0)
        #expect(try after.query(
            "SELECT sql FROM sqlite_master WHERE name = 'FileEvent_change_identity'", decode: { try $0.text(0) }
        ).first?.contains("replay_journal_id") == false)
        try after.execute("DROP INDEX FileEvent_replay_order")
        try after.close()
        let repaired = try FeatureLedger(databaseURL: fixture.url)
        try await repaired.close()
    }

    @Test func sameReceiptIsExactAcrossConcurrentConnectionsAndReopenAfterResolution() async throws {
        let fixture = try FeatureFixture()
        defer { fixture.remove() }
        let writer = try FeatureLedger(databaseURL: fixture.url)
        let rival = try FeatureLedger(databaseURL: fixture.url)
        let journal = UUID()
        let receipt = UUID()
        let changes = [replayChange("/fixture/first"), replayChange("/fixture/second", eventID: 5)]
        async let left = writer.recordFileEventReplay(
            receiptID: receipt, journalID: journal, volumeID: .max, changes: changes
        )
        async let right = rival.recordFileEventReplay(
            receiptID: receipt, journalID: journal, volumeID: .max, changes: changes
        )
        let (first, retry) = try await (left, right)
        #expect(first.count == 2 && first == retry)
        let resolvedID = try #require(first.first)
        try await rival.updateFileEventResolution(id: resolvedID, to: .resolved)
        try await writer.close()
        try await rival.close()

        let reopened = try FeatureLedger(databaseURL: fixture.url)
        #expect(try await reopened.recordFileEventReplay(
            receiptID: receipt, journalID: journal, volumeID: .max, changes: changes
        ) == first)
        let visible = try await reopened.fileEvents(volumeID: .max, from: clock, before: clock.addingTimeInterval(1))
        #expect(visible.map(\.id) == first.reversed())
        #expect(visible.last?.event.detail == .change(eventID: .max, resolution: .resolved))
        let raw = try fixture.openRaw()
        #expect(try sqliteNumber(raw, "SELECT count(*) FROM FileEventReplayReceipt") == 1)
        try raw.close()
        try await reopened.close()
    }

    @Test func receiptChecksScopeOrderObservedTimeAndInitialState() async throws {
        let fixture = try FeatureFixture()
        defer { fixture.remove() }
        let ledger = try FeatureLedger(databaseURL: fixture.url)
        let receipt = UUID()
        let journal = UUID()
        let first = replayChange("/fixture/start")
        let second = replayChange("/fixture/end", eventID: 2)
        let original = try await ledger.recordFileEventReplay(
            receiptID: receipt, journalID: journal, volumeID: .max, changes: [first, second]
        )
        let conflicts: [(UUID, UInt64, [FileEvent])] = [
            (UUID(), .max, [first, second]),
            (journal, 5, [replayChange(first.path, volumeID: 5), replayChange(second.path, eventID: 2, volumeID: 5)]),
            (journal, .max, [first]),
            (journal, .max, [second, first]),
            (journal, .max, [first, replayChange(second.path, eventID: 3)]),
            (journal, .max, [first, replayChange(second.path, eventID: 2, time: clock.addingTimeInterval(1))]),
            (journal, .max, [first, replayChange(second.path, eventID: 2, resolution: .needsRescan)])
        ]
        for (otherJournal, volume, batch) in conflicts {
            await #expect(throws: SpaceGuardError.storageError(reason: "replay receipt conflicts with original batch")) {
                try await ledger.recordFileEventReplay(
                    receiptID: receipt, journalID: otherJournal, volumeID: volume, changes: batch
                )
            }
        }
        #expect(try await ledger.recordFileEventReplay(
            receiptID: receipt, journalID: journal, volumeID: .max, changes: [first, second]
        ) == original)
        try await ledger.close()
    }

    @Test func byteDistinctPathsCanShareEventIDButCannotReplaceOriginalPath() async throws {
        let fixture = try FeatureFixture()
        defer { fixture.remove() }
        let ledger = try FeatureLedger(databaseURL: fixture.url)
        let receipt = UUID()
        let journal = UUID()
        let precomposed = replayChange("/fixture/caf\u{E9}")
        let decomposed = replayChange("/fixture/cafe\u{301}")
        #expect(precomposed.path == decomposed.path)
        #expect(Array(precomposed.path.utf8) != Array(decomposed.path.utf8))
        let original = try await ledger.recordFileEventReplay(
            receiptID: receipt, journalID: journal, volumeID: .max, changes: [precomposed, decomposed]
        )
        #expect(Set(original).count == 2)
        await #expect(throws: SpaceGuardError.storageError(reason: "replay receipt conflicts with original batch")) {
            try await ledger.recordFileEventReplay(
                receiptID: receipt, journalID: journal, volumeID: .max, changes: [decomposed, precomposed]
            )
        }
        let visible = try await ledger.fileEvents(volumeID: .max, from: clock, before: clock.addingTimeInterval(1))
        #expect(visible.map { Array($0.event.path.utf8) } == [decomposed, precomposed].map { Array($0.path.utf8) })
        try await ledger.close()
    }

    @Test func overlappingChangeRollsBackEarlierEventAndDoesNotConsumeReceipt() async throws {
        let fixture = try FeatureFixture()
        defer { fixture.remove() }
        let ledger = try FeatureLedger(databaseURL: fixture.url)
        let receipt = UUID()
        let journal = UUID()
        let old = replayChange("/fixture/old")
        let new = replayChange("/fixture/new")
        let initial = try await ledger.recordFileEventReplay(
            receiptID: UUID(), journalID: journal, volumeID: .max, changes: [old]
        )
        await #expect(throws: SpaceGuardError.storageError(reason: "replayed change overlaps a recorded identity")) {
            try await ledger.recordFileEventReplay(
                receiptID: receipt, journalID: journal, volumeID: .max, changes: [new, old]
            )
        }
        let raw = try fixture.openRaw()
        #expect(try sqliteNumber(raw, "SELECT count(*) FROM FileEventReplayReceipt") == 1)
        #expect(try sqliteNumber(raw, "SELECT count(*) FROM FileEvent") == 1)
        let appended = try await ledger.recordFileEventReplay(
            receiptID: receipt, journalID: journal, volumeID: .max, changes: [new]
        )
        #expect(appended.count == 1 && initial != appended)
        try raw.close()
        try await ledger.close()
    }

    @Test func rejectsEmptyOversizedOrMixedReplayBatchesBeforePersisting() async throws {
        let fixture = try FeatureFixture()
        defer { fixture.remove() }
        let ledger = try FeatureLedger(databaseURL: fixture.url)
        let change = replayChange("/fixture/Radar")
        let long = replayChange("/" + String(repeating: "a", count: 4_096))
        let within = replayChange("/" + String(repeating: "界", count: 1_365))
        let burst = FileEvent(
            volumeID: .max, path: change.path, observedAt: clock,
            detail: .burstWrite(deltaBytes: 32, windowStartedAt: clock.addingTimeInterval(-1), process: nil)
        )
        let batches: [([FileEvent], String)] = [
            ([], "invalid replay batch size"),
            (Array(repeating: change, count: 1_025), "invalid replay batch size"),
            ([long], "invalid replay change or batch path budget"),
            (Array(repeating: within, count: 33), "invalid replay change or batch path budget"),
            ([burst], "invalid replay change or batch path budget"),
            ([replayChange(change.path, volumeID: 2)], "invalid replay change or batch path budget")
        ]
        for (batch, reason) in batches {
            await #expect(throws: SpaceGuardError.storageError(reason: reason)) {
                try await ledger.recordFileEventReplay(receiptID: UUID(), journalID: UUID(), volumeID: .max, changes: batch)
            }
        }
        let reader = try fixture.openRaw()
        #expect(try sqliteNumber(reader, "SELECT count(*) FROM FileEventReplayReceipt") == 0)
        #expect(try sqliteNumber(reader, "SELECT count(*) FROM FileEvent") == 0)
        try reader.close()
        try await ledger.close()
    }
}

extension FeatureSchemaTests {
    @Test func radarBurstRetryUsesStableRowAcrossConcurrentConnectionsAndReopen() async throws {
        let fixture = try FeatureFixture()
        defer { fixture.remove() }
        let journal = UUID()
        let observation = burstObservation()
        let writer = try FeatureLedger(databaseURL: fixture.url)
        let other = try FeatureLedger(databaseURL: fixture.url)
        async let firstWrite = writer.recordRadarBursts([observation], journalID: journal, volumeID: 7)
        async let concurrentRetry = other.recordRadarBursts([observation], journalID: journal, volumeID: 7)
        let (first, retry) = try await (firstWrite, concurrentRetry)
        #expect(first.count == 1 && first == retry)
        try await writer.close()
        try await other.close()

        let reopened = try FeatureLedger(databaseURL: fixture.url)
        #expect(try await reopened.recordRadarBursts([observation], journalID: journal, volumeID: 7) == first)
        let visible = try await reopened.radarBurstEvents(journalID: journal, from: clock, before: clock.addingTimeInterval(1))
        #expect(visible.map(\.observationID) == [observation.id])
        #expect(visible.map(\.entry.id) == first)
        let stored = try #require(visible.first?.entry.event)
        #expect(stored.volumeID == 7 && stored.path == observation.path && stored.observedAt == clock)
        #expect(stored.detail == .burstWrite(
            deltaBytes: observation.deltaBytes, windowStartedAt: observation.windowStartedAt, process: nil
        ))
        #expect(try await reopened.fileEvents(volumeID: 7, from: clock, before: clock.addingTimeInterval(1),
                                             kind: .burstWrite) == visible.map(\.entry))
        try await reopened.close()
    }

    @Test func actualV3UpgradeKeepsLegacyBurstAndPriorReplayWithoutInventingScope() async throws {
        let fixture = try FeatureFixture()
        defer { fixture.remove() }
        try fixture.versionThree()
        let before = try fixture.openRaw()
        #expect(try sqliteNumber(before, "PRAGMA user_version") == 3)
        #expect(try sqliteNumber(before, "SELECT count(*) FROM FileEvent") == 3)
        try before.close()

        let ledger = try FeatureLedger(databaseURL: fixture.url)
        let replayed = replayChange("/fixture/replayed", eventID: 19)
        #expect(try await ledger.recordFileEventReplay(
            receiptID: fixture.v3Receipt, journalID: fixture.v3Journal, volumeID: .max, changes: [replayed]
        ) == [44])
        let journal = UUID()
        let from = clock
        let beforeClock = clock.addingTimeInterval(1)
        #expect(try await ledger.radarBurstEvents(journalID: journal, from: from, before: beforeClock).isEmpty)
        let new = burstObservation(path: "/fixture/retained-burst")
        let inserted = try await ledger.recordRadarBursts([new], journalID: journal, volumeID: 7)
        let legacyAndNew = try await ledger.fileEvents(volumeID: 7, from: from, before: beforeClock, kind: .burstWrite)
        #expect(legacyAndNew.map(\.id) == inserted + [43])
        #expect(try legacyAndNew.last?.event.detail == .burstWrite(
            deltaBytes: new.deltaBytes, windowStartedAt: new.windowStartedAt, process: WritingProcess(pid: 19, name: "fixture-hint")
        ))
        #expect(try await ledger.radarBurstEvents(journalID: journal, from: from, before: beforeClock).map(\.observationID)
            == [new.id])
        try await ledger.close()
        let after = try fixture.openRaw()
        #expect(try sqliteNumber(after, "PRAGMA user_version") == StorageSchema.currentVersion)
        #expect(try after.query(
            "SELECT id FROM FileEvent WHERE radar_burst_id IS NULL AND radar_burst_journal_id IS NULL ORDER BY id",
            decode: { try $0.integer(0) }
        ) == [42, 43, 44])
        #expect(try after.query("PRAGMA integrity_check", decode: { try $0.text(0) }) == ["ok"])
        try after.close()
    }

    @Test func lateV4MigrationFailureRollsBackBothColumnsAndKeepsOriginalFacts() async throws {
        let fixture = try FeatureFixture()
        defer { fixture.remove() }
        try fixture.versionThree(adding: "CREATE INDEX FileEvent_radar_burst_history ON FileEvent(volume_id)")
        #expect(throws: SpaceGuardError.self) { try FeatureLedger(databaseURL: fixture.url) }
        let raw = try fixture.openRaw()
        #expect(try sqliteNumber(raw, "PRAGMA user_version") == 3)
        #expect(try sqliteNumber(raw, "SELECT count(*) FROM pragma_table_info('FileEvent') WHERE name LIKE 'radar_burst_%'") == 0)
        #expect(try sqliteNumber(raw, "SELECT count(*) FROM sqlite_master WHERE name = 'FileEvent_radar_burst_identity'") == 0)
        #expect(try sqliteNumber(raw, "SELECT process_pid FROM FileEvent WHERE id = 43") == 19)
        #expect(try sqliteNumber(raw, "SELECT count(*) FROM FileEventReplayReceipt") == 1)
        try raw.execute("DROP INDEX FileEvent_radar_burst_history")
        try raw.close()
        let repaired = try FeatureLedger(databaseURL: fixture.url)
        try await repaired.close()
    }

    @Test func sameBurstIDCannotChangeJournalVolumeOrExactFactAndConflictRollsBackEarlierInsert() async throws {
        let fixture = try FeatureFixture()
        defer { fixture.remove() }
        let ledger = try FeatureLedger(databaseURL: fixture.url)
        let journal = UUID()
        let old = burstObservation(path: "/fixture/caf\u{E9}")
        let first = try await ledger.recordRadarBursts([old], journalID: journal, volumeID: 7)
        let sameSpelling = burstObservation(id: old.id, path: "/fixture/cafe\u{301}")
        #expect(old.path == sameSpelling.path && !old.path.utf8.elementsEqual(sameSpelling.path.utf8))
        let shifted = Date(timeIntervalSinceReferenceDate: clock.timeIntervalSinceReferenceDate.nextUp)
        let conflicts: [(UUID, UInt64, RadarBurstObservation)] = [
            (UUID(), 7, old), (journal, 8, old),
            (journal, 7, sameSpelling),
            (journal, 7, burstObservation(id: old.id, path: old.path, observed: shifted)),
            (journal, 7, burstObservation(id: old.id, path: old.path, started: clock.addingTimeInterval(-2))),
            (journal, 7, burstObservation(id: old.id, path: old.path, bytes: old.deltaBytes + 1))
        ]
        for (log, volume, observation) in conflicts {
            await #expect(throws: SpaceGuardError.storageError(reason: "radar burst conflicts with original observation")) {
                try await ledger.recordRadarBursts([observation], journalID: log, volumeID: volume)
            }
        }

        let new = burstObservation()
        await #expect(throws: SpaceGuardError.storageError(reason: "radar burst conflicts with original observation")) {
            try await ledger.recordRadarBursts([new, sameSpelling], journalID: journal, volumeID: 7)
        }
        let visible = try await ledger.radarBurstEvents(journalID: journal, from: clock, before: clock.addingTimeInterval(1))
        #expect(visible.map(\.entry.id) == first)
        #expect(visible.first?.entry.event.path.utf8.elementsEqual(old.path.utf8) == true)
        let retried = try await ledger.recordRadarBursts([new, old], journalID: journal, volumeID: 7)
        #expect(retried.count == 2 && retried.last == first.first && Set(retried).count == 2)
        try await ledger.close()
    }

    @Test func scopedBurstReadsDistinguishLogsOnReusedDeviceAndPreserveEachNumericVolume() async throws {
        let fixture = try FeatureFixture()
        defer { fixture.remove() }
        let ledger = try FeatureLedger(databaseURL: fixture.url)
        let earlierLog = UUID()
        let laterLog = UUID()
        let first = burstObservation()
        let secondTime = clock.addingTimeInterval(1)
        let afterMove = burstObservation(observed: secondTime)
        let sameFactOtherLog = burstObservation()
        try await ledger.recordRadarBursts([first], journalID: earlierLog, volumeID: .max)
        try await ledger.recordRadarBursts([afterMove], journalID: earlierLog, volumeID: 8)
        try await ledger.recordRadarBursts([sameFactOtherLog], journalID: laterLog, volumeID: .max)

        let limitTime = secondTime.addingTimeInterval(1)
        let earlier = try await ledger.radarBurstEvents(journalID: earlierLog, from: clock, before: limitTime)
        #expect(earlier.map(\.observationID) == [afterMove.id, first.id])
        #expect(earlier.map(\.entry.event.volumeID) == [8, .max])
        #expect(try await ledger.radarBurstEvents(journalID: earlierLog, from: clock, before: secondTime)
            .map(\.observationID) == [first.id])
        #expect(try await ledger.radarBurstEvents(journalID: laterLog, from: clock, before: limitTime)
            .map(\.observationID) == [sameFactOtherLog.id])
        #expect(try await ledger.radarBurstEvents(journalID: earlierLog, from: clock, before: limitTime, limit: 1)
            .map(\.observationID) == [afterMove.id])
        try await ledger.close()
    }

    @Test func cancelledOrInvalidBurstBatchDoesNotCreateLedgerRows() async throws {
        let fixture = try FeatureFixture()
        defer { fixture.remove() }
        let ledger = try FeatureLedger(databaseURL: fixture.url)
        let journal = UUID()
        let observation = burstObservation()
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await ledger.recordRadarBursts([observation], journalID: journal, volumeID: 7)
        }
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        let validLength = "/" + String(repeating: "界", count: 1_365)
        let cases: [([RadarBurstObservation], String)] = [
            ([], "invalid radar burst batch size"),
            (Array(repeating: observation, count: 129), "invalid radar burst batch size"),
            ([observation, observation], "duplicate radar burst ID in batch"),
            ([burstObservation(path: "/" + String(repeating: "a", count: 4_096))], "invalid radar burst observation or batch path budget"),
            ((0..<33).map { _ in burstObservation(path: validLength) }, "invalid radar burst observation or batch path budget"),
            ([burstObservation(started: clock)], "invalid radar burst observation or batch path budget"),
            ([burstObservation(bytes: 0)], "invalid radar burst observation or batch path budget")
        ]
        for (observations, why) in cases {
            await #expect(throws: SpaceGuardError.storageError(reason: why)) {
                try await ledger.recordRadarBursts(observations, journalID: journal, volumeID: 7)
            }
        }
        await #expect(throws: SpaceGuardError.storageError(reason: "radar burst requires a known volume log")) {
            try await ledger.recordRadarBursts([observation], journalID: journal, volumeID: 0)
        }
        let raw = try fixture.openRaw()
        #expect(try sqliteNumber(raw, "SELECT count(*) FROM FileEvent") == 0)
        try raw.close()
        try await ledger.close()
    }
}
