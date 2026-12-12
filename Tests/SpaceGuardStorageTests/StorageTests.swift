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
    @Test func versionFourUpgradeDoesNotCertifyLegacySnapshots() async throws {
        let f = try Fixture()
        defer { f.clean() }
        let previous = try f.database()
        try previous.transaction {
            for migration in [StorageSchema.createVersion1, StorageSchema.createVersion2,
                              StorageSchema.createVersion3, StorageSchema.createVersion4] {
                try previous.execute(migration)
            }
            try previous.execute("""
                INSERT INTO Scan (root_path, started_at, finished_at, status)
                    VALUES ('/fixture/old-root', 1700000000, 1700000001, 'completed');
                INSERT INTO DirectorySnapshot (captured_at, volume_id, file_id, path, allocated_size, file_count)
                    VALUES (1700000001, 42, 9, '/fixture/old-root', 4096, 1);
                PRAGMA user_version = 4;
                """)
        }
        try previous.close()

        let store = try StorageActor(databaseURL: f.databaseURL)
        let old = try await store.snapshots(for: FileIdentity(volumeID: 42, fileID: 9))
        #expect(old.first?.allocatedBytes == 4096)
        if case let .unverified(scan) = try await store.latestSnapshotBatch(rootPath: "/fixture/old-root") {
            #expect(scan.id == 1 && scan.status == .completed)
        } else {
            Issue.record("旧 v4 快照必须保持未认证")
        }
        let db = try f.database()
        #expect(try integer(db, "PRAGMA user_version") == StorageSchema.currentVersion)
        #expect(try integer(db, "SELECT COUNT(*) FROM DirectorySnapshot WHERE scan_id IS NULL") == 1)
        #expect(try integer(db, "SELECT COUNT(*) FROM ScanSnapshotBatch") == 0)
        try db.close()
        try await store.close()
    }

    @Test func invalidScopeRollsBackAndLatestNeverFallsBackAfterRunningOrFailed() async throws {
        let f = try Fixture()
        defer { f.clean() }
        let store = try StorageActor(databaseURL: f.databaseURL)
        let root = "/fixture/batch"
        let volume = UUID()
        let scan = try await store.beginScan(rootPath: root, volumeUUID: volume, startedAt: instant)
        let target = FileIdentity(volumeID: identity.volumeID, fileID: 2)
        let rows = try await store.appendFileNodes([directory(root, identity: identity)], scanID: scan)
        let rootRow = try #require(rows.first)
        _ = try await store.appendFileNodes([directory(root + "/child", identity: target, parent: rootRow)], scanID: scan)
        let end = instant.addingTimeInterval(1)
        let coverage = ScanSnapshotCoverage(
            volumeUUID: volume, rootIdentity: identity, rootAllocatedBytes: 4096,
            minimumAllocatedBytes: 0, directoryCount: 2
        )
        let rootSnapshot = DirectorySnapshot(identity: identity, path: root, capturedAt: end, allocatedBytes: 4096, fileCount: 1)
        let badSnapshot = DirectorySnapshot(
            identity: target, path: root + "/other", capturedAt: end, allocatedBytes: 1024, fileCount: 1
        )
        await #expect(throws: SpaceGuardError.self) {
            try await store.finishScanWithSnapshots(
                id: scan, status: .completed, finishedAt: end, inaccessibleCount: 0,
                snapshots: [rootSnapshot, badSnapshot], coverage: coverage
            )
        }
        let raw = try f.database()
        #expect(try integer(raw, "SELECT COUNT(*) FROM ScanSnapshotBatch") == 0)
        #expect(try await store.scan(id: scan)?.status == .running)
        #expect(try await store.snapshots(for: identity).isEmpty)
        try raw.close()

        let child = DirectorySnapshot(
            identity: target, path: root + "/child", capturedAt: end, allocatedBytes: 1024, fileCount: 1
        )
        try await store.finishScanWithSnapshots(
            id: scan, status: .completed, finishedAt: end, inaccessibleCount: 0,
            snapshots: [rootSnapshot, child], coverage: coverage
        )
        if case let .overLimit(record) = try await store.latestSnapshotBatch(rootPath: root, limit: 1) {
            #expect(record.id == scan)
        } else {
            Issue.record("读取上限不得截断并冒充完整")
        }
        let writer = try f.database()
        // 另一连接占有写锁时，WAL 读仍可核实完整批次，不等待写连接释放。
        try writer.execute("BEGIN IMMEDIATE")
        if case let .complete(batch) = try await store.latestSnapshotBatch(rootPath: root) {
            #expect(batch.snapshots == [rootSnapshot, child])
            #expect(batch.directories.map(\.identity) == [identity, target])
        } else {
            Issue.record("应读回完整快照以及目录观测")
        }

        try writer.execute("ROLLBACK")
        try writer.close()

        // 新尝试的时间偏移不影响以开始顺序确定的最新记录。
        let latest = try await store.beginScan(rootPath: root, volumeUUID: volume, startedAt: instant.addingTimeInterval(-1))
        if case let .unverified(record) = try await store.latestSnapshotBatch(rootPath: root) {
            #expect(record.id == latest && record.status == .running)
        } else {
            Issue.record("进行中的较新尝试不得被较旧批次覆盖")
        }
        try await store.finishScan(id: latest, status: .failed, finishedAt: end, inaccessibleCount: 1)
        if case let .unverified(record) = try await store.latestSnapshotBatch(rootPath: root) {
            #expect(record.id == latest && record.status == .failed)
        } else {
            Issue.record("失败的较新尝试不得被较旧批次覆盖")
        }

        // 仍允许既有保留策略压缩同一身份；缺了批次成员则保守拒绝。
        try await store.appendSnapshots([DirectorySnapshot(
            identity: target, path: child.path, capturedAt: end.addingTimeInterval(1), allocatedBytes: 2048, fileCount: 1
        )])
        let removed = try await store.compactSnapshots(for: target, before: end.addingTimeInterval(2), keepingLatest: 1)
        #expect(removed == 1)
        if case let .incomplete(record) = try await store.snapshotBatch(scanID: scan) {
            #expect(record.id == scan)
        } else {
            Issue.record("旧快照压缩不得被当成真实目录变化")
        }
        try await store.close()
    }

    @Test func historyWindowsChooseClosestCompletionWithExactScopeAndTieBreaker() async throws {
        let f = try Fixture()
        defer { f.clean() }
        let store = try StorageActor(databaseURL: f.databaseURL)
        let root = "/fixture/caf\u{00E9}"
        let equivalentSpelling = "/fixture/cafe\u{0301}"
        #expect(root == equivalentSpelling && !root.utf8.elementsEqual(equivalentSpelling.utf8))
        let volume = UUID()
        let now = instant.addingTimeInterval(45 * 86_400)
        let windows: [TimeInterval] = [3_600, 86_400, 7 * 86_400, 30 * 86_400]
        var expected: [TimeInterval: Int64] = [:]
        for window in windows {
            let cutoff = now.addingTimeInterval(-window)
            _ = try await certifiedHistoryScan(store, root: root, volume: volume, finished: cutoff.addingTimeInterval(1))
            _ = try await certifiedHistoryScan(store, root: root, volume: volume, finished: cutoff)
            expected[window] = try await certifiedHistoryScan(store, root: root, volume: volume, finished: cutoff)
            _ = try await certifiedHistoryScan(store, root: root, volume: UUID(), finished: cutoff)
            _ = try await certifiedHistoryScan(
                store, root: root, volume: volume, finished: cutoff,
                rootID: FileIdentity(volumeID: identity.volumeID, fileID: 5)
            )
            _ = try await certifiedHistoryScan(store, root: root, volume: volume, finished: cutoff, minimum: 1)
        }
        let currentID = try await certifiedHistoryScan(store, root: root, volume: volume, finished: now)
        _ = try await certifiedHistoryScan(store, root: equivalentSpelling, volume: volume, finished: now)
        try await store.close()

        let reopened = try StorageActor(databaseURL: f.databaseURL)
        for window in windows {
            let result = try await reopened.snapshotHistory(rootPath: root, windowSeconds: window)
            guard case let .comparison(current, baseline, span) = result else {
                Issue.record("应为该时间窗读取经验证的精确批次")
                continue
            }
            #expect(current.scan.id == currentID)
            #expect(baseline.scan.id == expected[window])
            #expect(span == window)
            #expect(current.hasSameComparisonScope(as: baseline))
        }
        try await reopened.close()
    }

    @Test func historyDoesNotSubstituteFailedRunningOrPrunedCurrent() async throws {
        let f = try Fixture()
        defer { f.clean() }
        let store = try StorageActor(databaseURL: f.databaseURL)
        let root = "/fixture/current-attempt"
        let volume = UUID()
        let now = instant.addingTimeInterval(8_000)
        let baseline = try await certifiedHistoryScan(store, root: root, volume: volume, finished: instant)
        let current = try await certifiedHistoryScan(store, root: root, volume: volume, finished: now)
        let writer = try f.database()
        try writer.execute("BEGIN IMMEDIATE")
        try writer.run(
            "INSERT INTO Scan (root_path, volume_uuid, started_at, status) VALUES (?, ?, ?, 'running')",
            try [.text(root), .text(volume.uuidString), .date(now.addingTimeInterval(-1))]
        )
        if case let .comparison(tip, base, span) = try await store.snapshotHistory(rootPath: root, windowSeconds: 3_600) {
            #expect(tip.scan.id == current && base.scan.id == baseline && span == 8_000)
        } else {
            Issue.record("WAL 读应在写锁期间只看到一致的已提交端点")
        }
        try writer.execute("COMMIT")
        let latest = try integer(writer, "SELECT MAX(id) FROM Scan")
        try writer.close()
        if case let .currentUnavailable(.unverified(scan)) =
            try await store.snapshotHistory(rootPath: root, windowSeconds: 3_600) {
            #expect(scan.id == latest && scan.status == .running)
        } else {
            Issue.record("新运行记录不能降级到旧完整当前")
        }
        try await store.finishScan(id: latest, status: .failed, finishedAt: now, inaccessibleCount: 1)
        if case let .currentUnavailable(.unverified(scan)) =
            try await store.snapshotHistory(rootPath: root, windowSeconds: 3_600) {
            #expect(scan.id == latest && scan.status == .failed)
        } else {
            Issue.record("新失败记录不能降级到旧完整当前")
        }
        let ahead = try await certifiedHistoryScan(store, root: root, volume: volume, finished: now.addingTimeInterval(2))
        try removeSnapshotFromTempDatabase(f, scanID: ahead)
        if case let .currentUnavailable(.incomplete(scan)) =
            try await store.snapshotHistory(rootPath: root, windowSeconds: 3_600) {
            #expect(scan.id == ahead)
        } else {
            Issue.record("当前批次缺少留存成员时不得回退")
        }
        try await store.close()
    }

    @Test func historyDistinguishesLegacyRetentionLossAndBoundedFallback() async throws {
        let f = try Fixture()
        defer { f.clean() }
        let store = try StorageActor(databaseURL: f.databaseURL)
        let root = "/fixture/retained"
        let volume = UUID()
        let now = instant.addingTimeInterval(10_000)
        let old = try await store.beginScan(rootPath: root, volumeUUID: volume, startedAt: instant)
        try await store.appendSnapshots([DirectorySnapshot(
            identity: identity, path: root, capturedAt: instant, allocatedBytes: 4096, fileCount: 1
        )])
        try await store.finishScan(id: old, status: .completed, finishedAt: instant, inaccessibleCount: 0)
        let firstTip = try await certifiedHistoryScan(store, root: root, volume: volume, finished: now)
        if case let .baselineUnavailable(current, reason) = try await store.snapshotHistory(rootPath: root, windowSeconds: 3_600) {
            #expect(reason == .noVerifiedComparableScope && current.scan.id == firstTip)
        } else {
            Issue.record("兼容接口旧历史不能成为已认证端点")
        }
        if case let .baselineUnavailable(_, reason) = try await store.snapshotHistory(rootPath: root, windowSeconds: 86_400) {
            #expect(reason == .noAttemptAtCutoff)
        } else {
            Issue.record("窗口外没有更早记录应区别于缺少证明")
        }

        let nearest = try await certifiedHistoryScan(store, root: root, volume: volume, finished: instant.addingTimeInterval(6_000))
        let nextTip = try await certifiedHistoryScan(store, root: root, volume: volume, finished: now)
        try removeSnapshotFromTempDatabase(f, scanID: nearest)
        if case let .baselineUnavailable(current, reason) = try await store.snapshotHistory(rootPath: root, windowSeconds: 3_600) {
            #expect(reason == .retentionOrCoverageLost && current.scan.id == nextTip)
        } else {
            Issue.record("只有已失去留存的历史不能冒充可比较")
        }

        let kept = try await certifiedHistoryScan(store, root: root, volume: volume, finished: instant.addingTimeInterval(1_000))
        // 更早完成的有效观察可能后分配，不应用 ID 替代捕获时间排序。
        _ = try await certifiedHistoryScan(store, root: root, volume: volume, finished: now)
        if case let .baselineUnavailable(_, reason) = try await store.snapshotHistory(
            rootPath: root, windowSeconds: 3_600, proofAttemptLimit: 1
        ) {
            #expect(reason == .proofAttemptLimit)
        } else {
            Issue.record("耗尽证明预算不能宣称历史不存在")
        }
        if case let .comparison(_, baseline, span) = try await store.snapshotHistory(rootPath: root, windowSeconds: 3_600) {
            #expect(baseline.scan.id == kept && span == 9_000)
        } else {
            Issue.record("完整搜索可回退到较早保留基线，跨度必须按实际时间")
        }
        try await store.close()
    }

    @Test func historyCapsDoNotPromiseTheNearestOrParseUnboundedMembers() async throws {
        let f = try Fixture()
        defer { f.clean() }
        let store = try StorageActor(databaseURL: f.databaseURL)
        let root = "/fixture/bounded"
        let volume = UUID()
        let now = instant.addingTimeInterval(10_000)
        let child = FileIdentity(volumeID: identity.volumeID, fileID: 2)
        let larger = try await certifiedHistoryScan(
            store, root: root, volume: volume, finished: instant.addingTimeInterval(6_000), child: child
        )
        _ = try await certifiedHistoryScan(store, root: root, volume: volume, finished: instant.addingTimeInterval(1_000))
        let latest = try await certifiedHistoryScan(store, root: root, volume: volume, finished: now)

        if case let .baselineUnavailable(current, reason) = try await store.snapshotHistory(
            rootPath: root, windowSeconds: 3_600, priorAttemptLimit: 1
        ) {
            #expect(current.scan.id == latest && reason == .priorAttemptLimit)
        } else {
            Issue.record("没有扫描完整的有界历史不能猜测最近端点")
        }
        if case let .baselineUnavailable(_, reason) = try await store.snapshotHistory(
            rootPath: root, windowSeconds: 3_600, memberLimit: 1
        ) {
            #expect(reason == .batchMemberLimit)
        } else {
            Issue.record("最近有效端点行数受限时不能默默退到尺寸较小的旧端点")
        }
        if case let .comparison(_, baseline, span) = try await store.snapshotHistory(
            rootPath: root, windowSeconds: 3_600, memberLimit: 2, priorAttemptLimit: 2
        ) {
            #expect(baseline.scan.id == larger && baseline.directories.count == 2 && span == 4_000)
        } else {
            Issue.record("恰好到上限时仍可验证有界批次")
        }
        let latestLarger = try await certifiedHistoryScan(
            store, root: root, volume: volume, finished: now.addingTimeInterval(1), child: child
        )
        if case let .currentUnavailable(.overLimit(scan)) = try await store.snapshotHistory(
            rootPath: root, windowSeconds: 3_600, memberLimit: 1
        ) {
            #expect(scan.id == latestLarger)
        } else {
            Issue.record("超限当前不得回退至较小的旧批次")
        }
        try await store.close()
    }

    @Test func historyRejectsInvalidWindowsAndLimitsWithoutConsultingHistory() async throws {
        let f = try Fixture()
        defer { f.clean() }
        let store = try StorageActor(databaseURL: f.databaseURL)
        for invalid: TimeInterval in [0, -1, .nan, .infinity, 30 * 86_400 + 1] {
            await #expect(throws: SpaceGuardError.self) {
                _ = try await store.snapshotHistory(rootPath: "/fixture/empty", windowSeconds: invalid)
            }
        }
        await #expect(throws: SpaceGuardError.self) {
            _ = try await store.snapshotHistory(rootPath: "/fixture/empty", windowSeconds: 1, priorAttemptLimit: 16_385)
        }
        await #expect(throws: SpaceGuardError.self) {
            _ = try await store.snapshotHistory(rootPath: "/fixture/empty", windowSeconds: 1, proofAttemptLimit: 0)
        }
        await #expect(throws: SpaceGuardError.self) {
            _ = try await store.snapshotHistory(rootPath: "/fixture/empty", windowSeconds: 1, memberLimit: 20_001)
        }
        if case .currentUnavailable(.noScan) = try await store.snapshotHistory(rootPath: "/fixture/empty", windowSeconds: 1) {
            // 正常的空库状态与无效请求错误分开。
        } else {
            Issue.record("空库不得给出零增长或凭空产生端点")
        }
        try await store.close()
    }

    private func certifiedHistoryScan(
        _ store: StorageActor, root: String, volume: UUID, finished: Date, rootID: FileIdentity = identity,
        minimum: Int64 = 0, child: FileIdentity? = nil
    ) async throws -> Int64 {
        let scanID = try await store.beginScan(rootPath: root, volumeUUID: volume, startedAt: instant)
        let rows = try await store.appendFileNodes([directory(root, identity: rootID)], scanID: scanID)
        let parent = try #require(rows.first)
        var snapshots = [DirectorySnapshot(
            identity: rootID, path: root, capturedAt: finished, allocatedBytes: 4096, fileCount: 1
        )]
        if let child {
            let path = root + "/child"
            _ = try await store.appendFileNodes([directory(path, identity: child, parent: parent)], scanID: scanID)
            snapshots.append(DirectorySnapshot(
                identity: child, path: path, capturedAt: finished, allocatedBytes: 2048, fileCount: 1
            ))
        }
        try await store.finishScanWithSnapshots(
            id: scanID, status: .completed, finishedAt: finished, inaccessibleCount: 0, snapshots: snapshots,
            coverage: ScanSnapshotCoverage(
                volumeUUID: volume, rootIdentity: rootID, rootAllocatedBytes: 4096,
                minimumAllocatedBytes: minimum, directoryCount: snapshots.count
            )
        )
        return scanID
    }

    private func removeSnapshotFromTempDatabase(_ fixture: Fixture, scanID: Int64) throws {
        // 仅删除临时数据库内部的夹具行，模拟留存裁剪，不操作文件系统中的被索引路径。
        let raw = try fixture.database()
        let removed = try raw.run("DELETE FROM DirectorySnapshot WHERE scan_id = ?", [.integer(scanID)])
        #expect(removed == 1)
        try raw.close()
    }

    @Test func selectedHistoryPublishesOnlyDirectoriesAndHonorsRollbackAndLatestFailure() async throws {
        let f = try Fixture()
        defer { f.clean() }
        let store = try StorageActor(databaseURL: f.databaseURL)
        let raw = try f.database()
        try raw.execute("""
            CREATE TRIGGER FixtureRejectSelectedHistory BEFORE UPDATE OF status ON Scan
            WHEN NEW.status = 'completed' BEGIN SELECT RAISE(ABORT, 'fixture update failure'); END;
            """)
        let volume = UUID()
        let root = "/fixture/selected"
        let childPath = root + "/child"
        let childID = FileIdentity(volumeID: identity.volumeID, fileID: 8)
        let end = instant.addingTimeInterval(1)
        let coverage = ScanSnapshotCoverage(
            volumeUUID: volume, rootIdentity: identity, rootAllocatedBytes: 8192,
            minimumAllocatedBytes: 0, directoryCount: 2
        )
        let nodes = [directory(childPath, identity: childID), directory(root, identity: identity)]
        let snapshots = [
            DirectorySnapshot(identity: identity, path: root, capturedAt: end, allocatedBytes: 8192, fileCount: 1),
            DirectorySnapshot(identity: childID, path: childPath, capturedAt: end, allocatedBytes: 8192, fileCount: 1)
        ]
        await #expect(throws: SpaceGuardError.self) {
            _ = try await store.saveSelectedHistory(
                rootPath: root, startedAt: instant, finishedAt: end, coverage: coverage, directories: nodes, snapshots: snapshots
            )
        }
        for table in ["Scan", "FileNode", "DirectorySnapshot", "ScanSnapshotBatch"] {
            #expect(try integer(raw, "SELECT COUNT(*) FROM \(table)") == 0)
        }
        try raw.execute("DROP TRIGGER FixtureRejectSelectedHistory")
        let scanID = try await store.saveSelectedHistory(
            rootPath: root, startedAt: instant, finishedAt: end, coverage: coverage, directories: nodes, snapshots: snapshots
        )
        let rootNode = try #require(try await store.fileNodes(scanID: scanID).first)
        #expect(rootNode.node.path == root)
        #expect(try await store.fileNodes(scanID: scanID, parentID: rootNode.id).map(\.node.path) == [childPath])
        await #expect(throws: SpaceGuardError.self) {
            _ = try await store.saveSelectedHistory(
                rootPath: root, startedAt: instant, finishedAt: end, coverage: coverage,
                directories: [directory(root, identity: identity), file(childPath)], snapshots: snapshots
            )
        }
        #expect(try integer(raw, "SELECT COUNT(*) FROM Scan") == 1)
        #expect(try integer(raw, "SELECT COUNT(*) FROM FileNode WHERE file_type <> 'directory'") == 0)
        try await store.recordSelectedHistoryFailure(
            rootPath: root, volumeUUID: volume, startedAt: end, finishedAt: end.addingTimeInterval(1)
        )
        if case let .unverified(latest) = try await store.latestSnapshotBatch(rootPath: root) {
            #expect(latest.id > scanID && latest.status == .failed)
            #expect(try await store.fileNodes(scanID: latest.id).isEmpty)
        } else {
            Issue.record("已确认失败的最新尝试不得回退成旧快照")
        }
        #expect(try integer(raw, "SELECT COUNT(*) FROM FileNode") == 2)
        #expect(try integer(raw, "SELECT COUNT(*) FROM ScanSnapshotBatch") == 1)
        try raw.close()
        try await store.close()
    }

    @Test func privateHistoryCapacityRollsBackLargeSaveAndKeepsBothRootsReadableAfterReopen() async throws {
        let f = try Fixture()
        defer { f.clean() }
        let root = "/fixture/capped"
        let other = "/fixture/previously-saved"
        let volume = UUID()
        let end = instant.addingTimeInterval(1)
        let writer = try StorageActor(databaseURL: f.databaseURL, historyWriterLease: true, historyWriteLimitBytes: 4 * 1024 * 1024)
        let first = try await writeCapacityFixture(to: writer, root: root, volume: volume, end: end)
        let second = try await writeCapacityFixture(to: writer, root: other, volume: volume, end: end)
        try await writer.close()

        let bytes = try historyFileBytes(f)
        let capped = try StorageActor(databaseURL: f.databaseURL, historyWriterLease: true, historyWriteLimitBytes: bytes)
        // 既有库恰好等于上限；同一根新增长目录项必然新增页，回滚整个写事务。
        let overflowEnd = end.addingTimeInterval(1)
        let endState = await #expect(throws: SpaceGuardError.self) {
            _ = try await writeCapacityFixture(to: capped, root: root, volume: volume, end: overflowEnd, children: 96)
        }
        #expect(endState == SQLiteDatabase.historyCapacityExceeded)
        // 与生产失败分支一样，尝试补写本次失败行；不能遮住同一根的旧快照。
        let fallback = await #expect(throws: SpaceGuardError.self) {
            try await capped.recordSelectedHistoryFailure(
                rootPath: root, volumeUUID: volume, startedAt: end, finishedAt: overflowEnd
            )
        }
        #expect(fallback == SQLiteDatabase.historyCapacityExceeded)
        try await capped.close()
        #expect(try historyFileBytes(f) == bytes)

        let raw = try f.database()
        for table in ["Scan", "FileNode", "DirectorySnapshot", "ScanSnapshotBatch"] {
            #expect(try integer(raw, "SELECT COUNT(*) FROM \(table)") == 2)
        }
        try raw.close()
        let descriptor = open(f.databaseURL.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        try #require(descriptor >= 0)
        defer { close(descriptor) }
        let reopened = try StorageActor(readOnlyHistoryFrom: descriptor)
        for (path, id) in [(root, first), (other, second)] {
            if case let .complete(batch) = try await reopened.latestSnapshotBatch(rootPath: path) {
                #expect(batch.scan.id == id)
            } else {
                Issue.record("超限后已保存的两根目录均须可读取")
            }
        }
        try await reopened.close()
    }

    @Test func ordinaryHistoryFailuresRespectCapacityAndDoNotChangeOrdinaryStorage() async throws {
        let f = try Fixture()
        defer { f.clean() }
        let seed = try StorageActor(databaseURL: f.databaseURL)
        try await seed.close()
        let bytes = try historyFileBytes(f)
        let capped = try StorageActor(databaseURL: f.databaseURL, historyWriterLease: true, historyWriteLimitBytes: bytes)
        let end = instant.addingTimeInterval(1)
        let volume = UUID()
        try await capped.recordSelectedHistoryFailure(
            rootPath: "/fixture/small", volumeUUID: volume, startedAt: instant, finishedAt: end
        )
        let large = "/fixture/" + String(repeating: "x", count: 24_000)
        let failure = await #expect(throws: SpaceGuardError.self) {
            try await capped.recordSelectedHistoryFailure(
                rootPath: large, volumeUUID: volume, startedAt: instant, finishedAt: end
            )
        }
        #expect(failure == SQLiteDatabase.historyCapacityExceeded)
        try await capped.close()
        #expect(try historyFileBytes(f) == bytes)

        let general = try StorageActor(databaseURL: f.databaseURL)
        guard case .noScan = try await general.latestSnapshotBatch(rootPath: large),
              case let .unverified(small) = try await general.latestSnapshotBatch(rootPath: "/fixture/small") else {
            Issue.record("只保留限额内的普通失败记录")
            return
        }
        #expect(small.status == .failed)
        let id = try await general.beginScan(rootPath: large, startedAt: instant)
        #expect(try await general.scan(id: id)?.rootPath == large)
        try await general.close()
        #expect(try historyFileBytes(f) > bytes)
    }

    private func historyFileBytes(_ fixture: Fixture) throws -> Int64 {
        let info = try FileManager.default.attributesOfItem(atPath: fixture.databaseURL.path)
        return try #require((info[.size] as? NSNumber)?.int64Value)
    }

    private func writeCapacityFixture(
        to store: StorageActor, root: String, volume: UUID, end: Date, children: Int = 0
    ) async throws -> Int64 {
        let base = directory(root, identity: identity)
        let prefix = root + "/" + String(repeating: "d", count: 180)
        let childNodes: [FileNode] = (0..<children).map { index in
            let childIdentity = FileIdentity(volumeID: identity.volumeID, fileID: UInt64(index + 100))
            return directory("\(prefix)\(index)", identity: childIdentity)
        }
        let nodes: [FileNode] = [base] + childNodes
        let coverage = ScanSnapshotCoverage(
            volumeUUID: volume, rootIdentity: identity, rootAllocatedBytes: 1, minimumAllocatedBytes: 0,
            directoryCount: nodes.count
        )
        let snapshots = nodes.map {
            DirectorySnapshot(identity: $0.identity, path: $0.path, capturedAt: end, allocatedBytes: 1, fileCount: 0)
        }
        return try await store.saveSelectedHistory(
            rootPath: root, startedAt: end.addingTimeInterval(-1), finishedAt: end,
            coverage: coverage, directories: nodes, snapshots: snapshots
        )
    }

    private func directory(_ path: String, identity: FileIdentity, parent: Int64? = nil) -> FileNode {
        FileNode(
            parentID: parent, name: (path as NSString).lastPathComponent, path: path, identity: identity,
            fileType: .directory, size: SizeMetrics(logicalBytes: 0, allocatedBytes: 0),
            timestamps: TimestampSet(firstSeenAt: instant), lastSeenAt: instant, permissionState: .accessible
        )
    }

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

@Suite
struct ReadOnlyGrowthDatabaseTests {
    @Test func checkpointedWALImageOpensWithoutDiskWritesAndRejectsMutations() async throws {
        let f = try Fixture()
        defer { f.clean() }
        let writer = try StorageActor(databaseURL: f.databaseURL)
        let id = try await writer.beginScan(rootPath: "/fixture", startedAt: instant)
        try await writer.finishScan(id: id, status: .completed, finishedAt: instant, inaccessibleCount: 0)
        try await writer.close()
        let bytes = try Data(contentsOf: f.databaseURL)
        #expect(bytes[18] == 2)
        #expect(bytes[19] == 2)
        let names = try FileManager.default.contentsOfDirectory(atPath: f.directory.path).sorted()
        let descriptor = open(f.databaseURL.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        try #require(descriptor >= 0)
        defer { close(descriptor) }
        let reader = try StorageActor(readOnlyHistoryFrom: descriptor)
        #expect(try await reader.scan(id: id)?.rootPath == "/fixture")
        await #expect(throws: SpaceGuardError.self) {
            _ = try await reader.beginScan(rootPath: "/must-not-write")
        }
        try await reader.close()
        #expect(try Data(contentsOf: f.databaseURL) == bytes)
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.directory.path).sorted() == names)
    }

    @Test func oldVersionIsNotMigratedByReadOnlyHistory() throws {
        let f = try Fixture()
        defer { f.clean() }
        let seed = try f.database()
        try seed.execute(StorageSchema.createVersion1)
        try seed.execute("PRAGMA user_version = 1")
        try seed.close()
        let before = try Data(contentsOf: f.databaseURL)
        let descriptor = open(f.databaseURL.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        try #require(descriptor >= 0)
        defer { close(descriptor) }
        #expect(throws: SpaceGuardError.self) {
            _ = try StorageActor(readOnlyHistoryFrom: descriptor)
        }
        #expect(try Data(contentsOf: f.databaseURL) == before)
    }
}
