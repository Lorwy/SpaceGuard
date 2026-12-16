import CryptoKit
import Darwin
import Foundation
import SpaceGuardCore
@testable import SpaceGuardStorage
import SQLite3
import Testing

struct OperationLedgerColdReaderTests {
    private let fm = FileManager.default

    private struct Stamp: Equatable {
        let inode: UInt64
        let bytes: Int64
        let seconds: Int
        let nanoseconds: Int
        let digest: Data
    }

    private func makeSupport() throws -> URL {
        let area = URL(fileURLWithPath: "/private/tmp").appendingPathComponent("sg-ops-cold-\(UUID().uuidString)")
        try fm.createDirectory(at: area, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return area
    }

    private func folder(_ area: URL, scope: LocalOperationLedgerScope) -> URL {
        area.appendingPathComponent(scope.directoryName, isDirectory: true)
    }

    private func file(_ area: URL, scope: LocalOperationLedgerScope, _ suffix: String = "") -> URL {
        folder(area, scope: scope).appendingPathComponent(LocalOperationLedgerScope.databaseFileName + suffix)
    }

    private func inventory(_ directory: URL) throws -> [String: Stamp] {
        var stamps = [String: Stamp]()
        for name in [""] + (try fm.contentsOfDirectory(atPath: directory.path)) {
            let url = name.isEmpty ? directory : directory.appendingPathComponent(name)
            var meta = stat()
            guard lstat(url.path, &meta) == 0 else { throw invalid("missing item") }
            let isRegular = meta.st_mode & S_IFMT == S_IFREG
            let data = isRegular ? try Data(contentsOf: url) : Data()
            stamps[name] = Stamp(
                inode: meta.st_ino,
                bytes: meta.st_size,
                seconds: meta.st_mtimespec.tv_sec,
                nanoseconds: meta.st_mtimespec.tv_nsec,
                digest: Data(SHA256.hash(data: data))
            )
        }
        return stamps
    }

    private func makeOperation(
        id: UUID,
        itemID: UUID,
        at date: Date,
        type: OperationType,
        path: String
    ) -> OperationManifest {
        OperationManifest(
            id: id,
            createdAt: date,
            operationType: type,
            items: [
                OperationManifestItem(
                    id: itemID,
                    identity: FileIdentity(volumeID: 1, fileID: 1001),
                    canonicalPath: path,
                    fileType: .directory,
                    logicalBytes: 4_096,
                    modifiedAt: date,
                    riskLevel: .r2,
                    ruleID: type == .uninstall ? "uninstall.app" : "xcode.cache"
                )
            ],
            estimatedReclaimableBytes: 4_096
        )
    }

    @Test func missingAndEmptyDirectoriesReturnNotCreatedWithoutWritingFiles() throws {
        let area = try makeSupport()
        defer { try? fm.removeItem(at: area) }

        let beforeRoot = try inventory(area)
        for scope in LocalOperationLedgerScope.allCases {
            let result = try OperationLedgerColdReader.read(scope: scope, in: area)
            #expect(result == .notCreated)
        }
        #expect(try inventory(area) == beforeRoot)

        // 空的 0o700 私有子目录也应返回 .notCreated 且零写入
        let uninstallDir = folder(area, scope: .uninstall)
        try fm.createDirectory(at: uninstallDir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let beforeDir = try inventory(uninstallDir)
        let emptyResult = try OperationLedgerColdReader.read(scope: .uninstall, in: area)
        #expect(emptyResult == .notCreated)
        #expect(try inventory(uninstallDir) == beforeDir)
    }

    @Test func flushedUninstallAndXcodeCacheLedgersLoadReadOnlyWithoutTouchingDisk() async throws {
        let area = try makeSupport()
        defer { try? fm.removeItem(at: area) }

        let fixedDate = Date(timeIntervalSince1970: 1_765_000_000)
        for scope in LocalOperationLedgerScope.allCases {
            let dir = folder(area, scope: scope)
            try fm.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            let dbURL = file(area, scope: scope)
            let ledger = try FeatureLedger(databaseURL: dbURL)

            let op1 = UUID()
            let item1 = UUID()
            let op2 = UUID()
            let item2 = UUID()
            let type: OperationType = scope == .uninstall ? .uninstall : .cleanup

            try await ledger.storeOperationManifest(
                makeOperation(id: op1, itemID: item1, at: fixedDate, type: type, path: "/tmp/first")
            )
            try await ledger.recordOperationProgress(
                id: op1,
                outcomes: [OperationItemOutcome(itemID: item1, status: .completed, trashPath: "/tmp/.Trash/first", error: nil)],
                finalStatus: .completed,
                measuredFreedBytes: 4_096
            )
            try await ledger.storeOperationManifest(
                makeOperation(id: op2, itemID: item2, at: fixedDate.addingTimeInterval(15), type: type, path: "/tmp/second")
            )
            try await ledger.recordOperationProgress(
                id: op2,
                outcomes: [OperationItemOutcome(itemID: item2, status: .completed, trashPath: "/tmp/.Trash/second", error: nil)],
                finalStatus: .completed,
                measuredFreedBytes: 4_096
            )
            try await ledger.close()

            // 模拟默认 umask 0o022 生成的 0o644 数据库文件与空 .lock 锁文件
            #expect(chmod(dbURL.path, 0o644) == 0)
            let lockURL = file(area, scope: scope, ".reconciliation.json.lock")
            try Data().write(to: lockURL)
            #expect(chmod(lockURL.path, 0o600) == 0)

            let before = try inventory(dir)
            let result = try OperationLedgerColdReader.read(scope: scope, in: area)
            #expect(try inventory(dir) == before)

            guard case let .loaded(snapshot) = result else {
                Issue.record("预期冷读成功，实际：\(result)")
                return
            }
            #expect(snapshot.reconciliationData == nil)
            #expect(snapshot.operations.map(\.manifest.id) == [op2, op1])
            #expect(snapshot.operations.allSatisfy { $0.manifest.operationType == type })
        }
    }

    @Test func readsFlushedReconciliationBytesAlongsideDatabaseWithoutModifyingFiles() async throws {
        let area = try makeSupport()
        defer { try? fm.removeItem(at: area) }

        let dir = folder(area, scope: .uninstall)
        try fm.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let dbURL = file(area, scope: .uninstall)
        let ledger = try FeatureLedger(databaseURL: dbURL)
        let opID = UUID()
        let itemID = UUID()
        try await ledger.storeOperationManifest(
            makeOperation(id: opID, itemID: itemID, at: Date(timeIntervalSince1970: 1_765_000_000), type: .uninstall, path: "/tmp/app")
        )
        try await ledger.close()

        let reconPayload = Data("[{\"operationID\":\"\(opID.uuidString)\"}]".utf8)
        let reconURL = file(area, scope: .uninstall, ".reconciliation.json")
        try reconPayload.write(to: reconURL)
        #expect(chmod(reconURL.path, 0o600) == 0)

        let before = try inventory(dir)
        let result = try OperationLedgerColdReader.read(scope: .uninstall, in: area)
        #expect(try inventory(dir) == before)
        guard case let .loaded(snapshot) = result else {
            Issue.record("预期冷读成功")
            return
        }
        #expect(snapshot.reconciliationData == reconPayload)
        #expect(snapshot.operations.map(\.manifest.id) == [opID])
    }

    @Test func hotWalRollbackJournalActiveLockAndInvalidShmFailClosed() async throws {
        let area = try makeSupport()
        defer { try? fm.removeItem(at: area) }

        let dir = folder(area, scope: .xcodeCache)
        try fm.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let dbURL = file(area, scope: .xcodeCache)

        // 1. 活跃未关闭连接写入产生非空 -wal -> fail-closed
        let liveLedger = try FeatureLedger(databaseURL: dbURL)
        try await liveLedger.storeOperationManifest(
            makeOperation(id: UUID(), itemID: UUID(), at: Date(timeIntervalSince1970: 1_765_000_000), type: .cleanup, path: "/tmp/live")
        )
        #expect(throws: SpaceGuardError.self) {
            try OperationLedgerColdReader.read(scope: .xcodeCache, in: area)
        }
        try await liveLedger.close()

        // 2. 存在 -journal -> fail-closed
        let journalURL = file(area, scope: .xcodeCache, "-journal")
        try Data([1, 2, 3]).write(to: journalURL)
        #expect(throws: SpaceGuardError.self) {
            try OperationLedgerColdReader.read(scope: .xcodeCache, in: area)
        }
        try fm.removeItem(at: journalURL)

        // 3. .reconciliation.json.lock 被排他锁占用 -> fail-closed
        let lockURL = file(area, scope: .xcodeCache, ".reconciliation.json.lock")
        let lockFD = Darwin.open(lockURL.path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
        #expect(lockFD >= 0)
        #expect(flock(lockFD, LOCK_EX | LOCK_NB) == 0)
        #expect(throws: SpaceGuardError.self) {
            try OperationLedgerColdReader.read(scope: .xcodeCache, in: area)
        }
        _ = flock(lockFD, LOCK_UN)
        Darwin.close(lockFD)
        try fm.removeItem(at: lockURL)

        // 4. 空 -wal 配非法大小 -shm -> fail-closed
        let walURL = file(area, scope: .xcodeCache, "-wal")
        let shmURL = file(area, scope: .xcodeCache, "-shm")
        try Data().write(to: walURL)
        try Data(repeating: 0, count: 16).write(to: shmURL)
        #expect(throws: SpaceGuardError.self) {
            try OperationLedgerColdReader.read(scope: .xcodeCache, in: area)
        }
        try fm.removeItem(at: walURL)

        // 5. 无 -wal 的孤立 32 KiB -shm -> fail-closed
        try Data(repeating: 0, count: 32_768).write(to: shmURL)
        #expect(throws: SpaceGuardError.self) {
            try OperationLedgerColdReader.read(scope: .xcodeCache, in: area)
        }
    }

    @Test func orphanSideFilesUnknownEntriesSymlinksHardlinksAndLooseModesFailClosed() async throws {
        let area = try makeSupport()
        defer { try? fm.removeItem(at: area) }

        let dir = folder(area, scope: .uninstall)
        try fm.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])

        // 1. 仅有孤立 .reconciliation.json 而无主库 -> fail-closed（绝不返 .notCreated）
        let reconURL = file(area, scope: .uninstall, ".reconciliation.json")
        try Data("[]".utf8).write(to: reconURL)
        #expect(throws: SpaceGuardError.self) {
            try OperationLedgerColdReader.read(scope: .uninstall, in: area)
        }
        try fm.removeItem(at: reconURL)

        // 建立合法已落盘库
        let dbURL = file(area, scope: .uninstall)
        let ledger = try FeatureLedger(databaseURL: dbURL)
        try await ledger.close()

        // 2. 陌生文件 -> fail-closed
        let extraURL = dir.appendingPathComponent("stranger.txt")
        try Data("x".utf8).write(to: extraURL)
        #expect(throws: SpaceGuardError.self) {
            try OperationLedgerColdReader.read(scope: .uninstall, in: area)
        }
        try fm.removeItem(at: extraURL)

        // 3. 主库硬链接 nlink == 2 -> fail-closed
        let outsideLink = area.appendingPathComponent("hardlink.sqlite3")
        #expect(link(dbURL.path, outsideLink.path) == 0)
        #expect(throws: SpaceGuardError.self) {
            try OperationLedgerColdReader.read(scope: .uninstall, in: area)
        }
        try fm.removeItem(at: outsideLink)

        // 4. 主库权限放宽至 0o664（组可写）-> fail-closed
        #expect(chmod(dbURL.path, 0o664) == 0)
        #expect(throws: SpaceGuardError.self) {
            try OperationLedgerColdReader.read(scope: .uninstall, in: area)
        }
        #expect(chmod(dbURL.path, 0o644) == 0)

        // 5. 私有目录权限放宽至 0o755 -> fail-closed
        #expect(chmod(dir.path, 0o755) == 0)
        #expect(throws: SpaceGuardError.self) {
            try OperationLedgerColdReader.read(scope: .uninstall, in: area)
        }
        #expect(chmod(dir.path, 0o700) == 0)

        // 6. 私有目录为符号链接 -> fail-closed
        let movedDir = area.appendingPathComponent("moved-dir")
        try fm.moveItem(at: dir, to: movedDir)
        try fm.createSymbolicLink(at: dir, withDestinationURL: movedDir)
        #expect(throws: SpaceGuardError.self) {
            try OperationLedgerColdReader.read(scope: .uninstall, in: area)
        }
    }

    @Test func corruptedDatabaseUnsupportedVersionViewReplacementAndOrphanOperationFailClosed() async throws {
        let area = try makeSupport()
        defer { try? fm.removeItem(at: area) }

        let dir = folder(area, scope: .uninstall)
        try fm.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let dbURL = file(area, scope: .uninstall)

        // 1. 损坏字节流 -> fail-closed
        try Data(repeating: 0x41, count: 4_096).write(to: dbURL)
        #expect(throws: SpaceGuardError.self) {
            try OperationLedgerColdReader.read(scope: .uninstall, in: area)
        }
        try fm.removeItem(at: dbURL)

        // 2. 不支持的 user_version (1) -> fail-closed
        do {
            var handle: OpaquePointer?
            #expect(sqlite3_open_v2(dbURL.path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK)
            let sql = "PRAGMA user_version = 1; CREATE TABLE legacy (id INTEGER PRIMARY KEY);"
            #expect(sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK)
            sqlite3_close_v2(handle)
        }
        #expect(throws: SpaceGuardError.self) {
            try OperationLedgerColdReader.read(scope: .uninstall, in: area)
        }
        try fm.removeItem(at: dbURL)

        // 3. 合法库内插入孤儿 Operation（无 OperationItem）-> fail-closed
        let ledger = try FeatureLedger(databaseURL: dbURL)
        let validID = UUID()
        let itemID = UUID()
        try await ledger.storeOperationManifest(
            makeOperation(id: validID, itemID: itemID, at: Date(timeIntervalSince1970: 1_765_000_000), type: .uninstall, path: "/tmp/valid")
        )
        try await ledger.close()

        do {
            var handle: OpaquePointer?
            #expect(sqlite3_open_v2(dbURL.path, &handle, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK)
            let orphanSQL = """
            INSERT INTO Operation(id, created_at, type, status, estimated_freed_bytes, actual_freed_bytes)
            VALUES ('\(UUID().uuidString)', 999999999, 'uninstall', 'completed', 0, 0);
            """
            #expect(sqlite3_exec(handle, orphanSQL, nil, nil, nil) == SQLITE_OK)
            sqlite3_close_v2(handle)
        }
        #expect(throws: SpaceGuardError.self) {
            try OperationLedgerColdReader.read(scope: .uninstall, in: area)
        }
        try fm.removeItem(at: dbURL)

        // 4. VIEW 替换 Operation 表 -> fail-closed
        let freshLedger = try FeatureLedger(databaseURL: dbURL)
        try await freshLedger.close()
        do {
            var handle: OpaquePointer?
            #expect(sqlite3_open_v2(dbURL.path, &handle, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK)
            let viewSQL = """
            PRAGMA foreign_keys = OFF;
            DROP TABLE Operation;
            CREATE VIEW Operation AS
                SELECT '' AS id, 0 AS created_at, 'uninstall' AS type, 'completed' AS status,
                       0 AS estimated_freed_bytes, 0 AS actual_freed_bytes;
            """
            #expect(sqlite3_exec(handle, viewSQL, nil, nil, nil) == SQLITE_OK)
            sqlite3_close_v2(handle)
        }
        #expect(throws: SpaceGuardError.self) {
            try OperationLedgerColdReader.read(scope: .uninstall, in: area)
        }
    }
}
