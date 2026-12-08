import Foundation
import SpaceGuardCore
@testable import SpaceGuardStorage
import Testing

private struct FeatureFixture {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("SpaceGuard-FeatureSchema-\(UUID())", isDirectory: true)
    var url: URL { directory.appendingPathComponent("ledger.sqlite3") }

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

@Suite
struct FeatureSchemaTests {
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
        #expect(try sqliteNumber(after, "PRAGMA user_version") == 2)
        #expect(try after.query("PRAGMA journal_mode", decode: { try $0.text(0) }) == ["wal"])
        #expect(try after.query("PRAGMA integrity_check", decode: { try $0.text(0) }) == ["ok"])
        #expect(try tableNames(after) == [
            "AppIdentity", "CleanupRule", "DirectorySnapshot", "FileEvent", "FileNode", "Operation",
            "OperationItem", "OwnershipEdge", "RulePackVersion", "Scan"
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
        try await ledger.close()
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
}
