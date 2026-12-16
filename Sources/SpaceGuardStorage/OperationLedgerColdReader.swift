import Darwin
import Foundation
import SpaceGuardCore

/// 应用私有操作账本固定作用域（仅允许已登记的本应用私有子目录，绝不接受用户任意路径）。
package enum LocalOperationLedgerScope: String, CaseIterable, Sendable, Equatable {
    case uninstall
    case xcodeCache

    /// 私有子目录名称。
    package var directoryName: String {
        switch self {
        case .uninstall: return "SpaceGuard-Uninstall"
        case .xcodeCache: return "SpaceGuard-XcodeCache"
        }
    }

    package static let databaseFileName = "operations.sqlite3"
    package static let reconciliationFileName = "operations.sqlite3.reconciliation.json"
    package static let reconciliationLockFileName = "operations.sqlite3.reconciliation.json.lock"
}

/// 纯只读内存冷读结果（严格区分「账本尚未创建」与「已核验快照」）。
package enum OperationLedgerColdReadResult: Sendable, Equatable {
    case notCreated
    case loaded(OperationLedgerColdSnapshot)
}

/// 同一次目录一致性快照中加载的操作账本与未决对账原始数据。
package struct OperationLedgerColdSnapshot: Sendable, Equatable {
    package let operations: [StoredOperation]
    /// 同次目录一致性快照中读取到的未决对账原始字节；不存在且已核验时为 `nil`。
    package let reconciliationData: Data?
}

/// 本机私有操作账本纯只读冷读器：
/// - 绝不创建目录、数据库或 `.lock` 锁文件，也不执行任何 WAL checkpoint 或写前迁移；
/// - 在持有共享目录锁与可选对账锁锁片期间，通过 `pread` 复制到纯内存只读 SQLite 镜像并复核前后端一致；
/// - 任一权限异常、热 WAL、回滚日志、活跃排他锁、孤立侧文件、陌生文件、Schema 篡改或孤儿行均 fail-closed 抛错。
package enum OperationLedgerColdReader {
    package static let maximumOperationLimit = 500
    package static let maximumDatabaseBytes: Int64 = 64 * 1_024 * 1_024
    package static let defaultMaximumReconciliationBytes = 4 * 1_024 * 1_024
    package static let maximumReconciliationBytesCap = 16 * 1_024 * 1_024

    private static var unavailable: SpaceGuardError {
        invalid("operation ledger unavailable or busy")
    }

    /// 按固定私有作用域从指定 `Application Support` 父目录执行纯只读内存冷读。
    package static func read(
        scope: LocalOperationLedgerScope,
        in support: URL,
        operationLimit: Int = 50,
        maxReconciliationBytes: Int = defaultMaximumReconciliationBytes
    ) throws -> OperationLedgerColdReadResult {
        try Task.checkCancellation()
        guard (1...maximumOperationLimit).contains(operationLimit),
              (1...maximumReconciliationBytesCap).contains(maxReconciliationBytes) else {
            throw unavailable
        }
        guard support.isFileURL, support.host == nil || support.host == "",
              support.path.hasPrefix("/"), !support.path.utf8.contains(0) else {
            throw unavailable
        }

        let dirFlags = O_RDONLY | O_CLOEXEC | O_DIRECTORY
        let base = Darwin.open(support.path, dirFlags | O_NOFOLLOW_ANY)
        guard base >= 0 else { throw unavailable }
        defer { Darwin.close(base) }

        let parentInfo = try metadata(base)
        var mount = statfs()
        guard parentInfo.st_mode & 0o022 == 0,
              fstatfs(base, &mount) == 0,
              mount.f_flags & UInt32(MNT_LOCAL) != 0 else {
            throw unavailable
        }

        var dirInfo = stat()
        if fstatat(base, scope.directoryName, &dirInfo, AT_SYMLINK_NOFOLLOW) != 0 {
            guard errno == ENOENT else { throw unavailable }
            try verifyNotCreated(supportPath: support.path, directoryName: scope.directoryName, parentInfo: parentInfo)
            return .notCreated
        }
        guard dirInfo.st_mode & S_IFMT == S_IFDIR,
              dirInfo.st_dev == parentInfo.st_dev,
              dirInfo.st_uid == geteuid(),
              dirInfo.st_mode & 0o077 == 0,
              dirInfo.st_flags & UInt32(SF_DATALESS) == 0 else {
            throw unavailable
        }

        let folder = openat(base, scope.directoryName, dirFlags | O_NOFOLLOW)
        guard folder >= 0 else { throw unavailable }
        defer { Darwin.close(folder) }
        guard flock(folder, LOCK_SH | LOCK_NB) == 0 else { throw unavailable }
        let anchor = try metadata(folder)
        guard same(dirInfo, anchor) else { throw unavailable }

        let before = try entries(folder, device: anchor.st_dev)
        if before.isEmpty {
            try verifyEmptyDirectoryStable(
                supportPath: support.path,
                directoryName: scope.directoryName,
                parentInfo: parentInfo,
                anchor: anchor,
                folder: folder
            )
            return .notCreated
        }

        guard let primary = before[LocalOperationLedgerScope.databaseFileName],
              (100...maximumDatabaseBytes).contains(primary.st_size) else {
            throw unavailable
        }

        // 若存在 .reconciliation.json.lock，只读打开并尝试非阻塞共享锁以排除正在进行的排他写。
        var lockFD: Int32 = -1
        defer { if lockFD >= 0 { Darwin.close(lockFD) } }
        if let lockStat = before[LocalOperationLedgerScope.reconciliationLockFileName] {
            let fd = openat(folder, LocalOperationLedgerScope.reconciliationLockFileName, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
            guard fd >= 0 else { throw unavailable }
            lockFD = fd
            guard try same(lockStat, metadata(fd)), flock(fd, LOCK_SH | LOCK_NB) == 0 else {
                throw unavailable
            }
        }

        var reconData: Data?
        if let reconStat = before[LocalOperationLedgerScope.reconciliationFileName] {
            reconData = try readReconciliationBytes(
                folder: folder,
                expected: reconStat,
                maxBytes: maxReconciliationBytes
            )
        }

        let dbFD = openat(folder, LocalOperationLedgerScope.databaseFileName, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard dbFD >= 0 else { throw unavailable }
        defer { Darwin.close(dbFD) }
        guard try same(primary, metadata(dbFD)) else { throw unavailable }

        var modes = [UInt8](repeating: 0, count: 2)
        guard pread(dbFD, &modes, 2, 18) == 2, modes == [1, 1] || modes == [2, 2] else {
            throw unavailable
        }

        let database = try SQLiteDatabase(readOnlyHistoryFrom: dbFD)
        defer { try? database.close() }

        // 读后双重复核：确保同一目录快照期间无文件被替换或并发写入。
        let after = try entries(folder, device: anchor.st_dev)
        guard after.count == before.count else { throw unavailable }
        for (key, value) in before {
            guard let other = after[key], same(value, other) else { throw unavailable }
        }

        let again = Darwin.open(support.path, dirFlags | O_NOFOLLOW_ANY)
        guard again >= 0 else { throw unavailable }
        defer { Darwin.close(again) }
        let end = try metadata(again)
        guard end.st_dev == parentInfo.st_dev,
              end.st_ino == parentInfo.st_ino,
              end.st_mode & 0o022 == 0,
              try same(anchor, child(again, scope.directoryName, device: end.st_dev, kind: S_IFDIR, modeMask: 0o077)),
              try same(anchor, metadata(folder)),
              try same(primary, metadata(dbFD)) else {
            throw unavailable
        }

        try Task.checkCancellation()
        try verifyMemorySchemaAndIntegrity(database)
        let operations = try FeatureLedger.readRecentOperations(
            from: database,
            limit: operationLimit,
            verifyNoOrphanOperations: true
        )
        return .loaded(OperationLedgerColdSnapshot(operations: operations, reconciliationData: reconData))
    }

    private static func verifyNotCreated(supportPath: String, directoryName: String, parentInfo: stat) throws {
        let again = Darwin.open(supportPath, O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW_ANY)
        guard again >= 0 else { throw unavailable }
        defer { Darwin.close(again) }
        let end = try metadata(again)
        guard end.st_dev == parentInfo.st_dev,
              end.st_ino == parentInfo.st_ino,
              end.st_mode & 0o022 == 0 else {
            throw unavailable
        }
        var info = stat()
        guard fstatat(again, directoryName, &info, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT else {
            throw unavailable
        }
    }

    private static func verifyEmptyDirectoryStable(
        supportPath: String,
        directoryName: String,
        parentInfo: stat,
        anchor: stat,
        folder: Int32
    ) throws {
        let after = try entries(folder, device: anchor.st_dev)
        guard after.isEmpty else { throw unavailable }
        let again = Darwin.open(supportPath, O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW_ANY)
        guard again >= 0 else { throw unavailable }
        defer { Darwin.close(again) }
        let end = try metadata(again)
        guard end.st_dev == parentInfo.st_dev,
              end.st_ino == parentInfo.st_ino,
              end.st_mode & 0o022 == 0,
              try same(anchor, child(again, directoryName, device: end.st_dev, kind: S_IFDIR, modeMask: 0o077)),
              try same(anchor, metadata(folder)) else {
            throw unavailable
        }
    }

    private static func readReconciliationBytes(
        folder: Int32,
        expected: stat,
        maxBytes: Int
    ) throws -> Data {
        guard (0...Int64(maxBytes)).contains(expected.st_size) else {
            throw unavailable
        }
        let fd = openat(folder, LocalOperationLedgerScope.reconciliationFileName, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw unavailable }
        defer { Darwin.close(fd) }
        guard try same(expected, metadata(fd)) else { throw unavailable }

        let byteCount = Int(expected.st_size)
        var buffer = [UInt8](repeating: 0, count: byteCount)
        var offset = 0
        while offset < byteCount {
            try Task.checkCancellation()
            let readCount = buffer.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return pread(fd, base.advanced(by: offset), min(byteCount - offset, 65_536), off_t(offset))
            }
            if readCount < 0 && errno == EINTR { continue }
            guard readCount > 0 else { throw unavailable }
            offset += readCount
        }
        guard try same(expected, metadata(fd)) else { throw unavailable }
        return Data(buffer)
    }

    private static func verifyMemorySchemaAndIntegrity(_ database: SQLiteDatabase) throws {
        let version = try database.query("PRAGMA user_version") { try $0.integer(0) }.first
        guard let version, (2...StorageSchema.currentVersion).contains(version) else {
            throw unavailable
        }

        let strictTables = Set(try database.query(
            "SELECT name FROM pragma_table_list WHERE schema = 'main' AND type = 'table' AND strict = 1"
        ) { try $0.text(0) })
        guard strictTables.contains("Operation"), strictTables.contains("OperationItem") else {
            throw unavailable
        }

        let expectedSchemas: [(String, String)] = [
            ("Operation", "id:TEXT created_at:INTEGER type:TEXT status:TEXT estimated_freed_bytes:INTEGER actual_freed_bytes:INTEGER"),
            ("OperationItem", "id:TEXT operation_id:TEXT position:INTEGER volume_id:INTEGER file_id:INTEGER original_path:TEXT trash_path:TEXT file_type:TEXT size:INTEGER modified_at:INTEGER risk_level:TEXT rule_id:TEXT status:TEXT error:TEXT")
        ]
        for (tableName, expectedFields) in expectedSchemas {
            let fields = try database.query("PRAGMA table_xinfo(\(tableName))") { row in
                try row.text(1) + ":" + row.text(2)
            }
            guard fields.joined(separator: " ") == expectedFields else {
                throw unavailable
            }
        }

        try Task.checkCancellation()
        let health = try database.query("PRAGMA quick_check(1)") { try $0.text(0) }
        guard health == ["ok"] else {
            throw unavailable
        }
    }

    private static func metadata(_ fd: Int32) throws -> stat {
        var info = stat()
        guard fstat(fd, &info) == 0,
              info.st_uid == geteuid(),
              info.st_flags & UInt32(SF_DATALESS) == 0 else {
            throw unavailable
        }
        return info
    }

    private static func child(
        _ parent: Int32,
        _ name: String,
        device: dev_t,
        kind: mode_t,
        modeMask: mode_t
    ) throws -> stat {
        var info = stat()
        guard fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
              info.st_mode & S_IFMT == kind,
              info.st_dev == device,
              info.st_uid == geteuid(),
              info.st_mode & modeMask == 0,
              info.st_flags & UInt32(SF_DATALESS) == 0,
              kind == S_IFDIR || info.st_nlink == 1 else {
            throw unavailable
        }
        return info
    }

    /// 严格枚举白名单目录项，绝不接受热 WAL、回滚日志、孤立共享内存或陌生文件。
    private static func entries(_ folder: Int32, device: dev_t) throws -> [String: stat] {
        let db = LocalOperationLedgerScope.databaseFileName
        let wal = db + "-wal"
        let shm = db + "-shm"
        let journal = db + "-journal"
        let recon = LocalOperationLedgerScope.reconciliationFileName
        let lock = LocalOperationLedgerScope.reconciliationLockFileName
        let allowed: Set<String> = [db, wal, shm, journal, recon, lock]

        let copy = openat(folder, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard copy >= 0 else { throw unavailable }
        guard let stream = fdopendir(copy) else {
            Darwin.close(copy)
            throw unavailable
        }
        defer { _ = closedir(stream) }

        var items: [String: stat] = [:]
        while true {
            errno = 0
            guard let entry = readdir(stream) else {
                guard errno == 0 else { throw unavailable }
                break
            }
            let length = Int(entry.pointee.d_namlen)
            let key = withUnsafeBytes(of: &entry.pointee.d_name) {
                String(bytes: $0.prefix(length), encoding: .ascii)
            }
            guard let key else { throw unavailable }
            if key == "." || key == ".." { continue }
            guard allowed.contains(key), items[key] == nil else { throw unavailable }

            let file = try child(folder, key, device: device, kind: S_IFREG, modeMask: 0o022)
            if key == journal { throw unavailable }
            if key == wal, file.st_size != 0 { throw unavailable }
            if key == shm, file.st_size != 32_768 { throw unavailable }
            items[key] = file
        }

        if items[shm] != nil, items[wal]?.st_size != 0 {
            throw unavailable
        }
        return items
    }

    private static func same(_ a: stat, _ b: stat) -> Bool {
        a.st_dev == b.st_dev &&
            a.st_ino == b.st_ino &&
            a.st_size == b.st_size &&
            a.st_mode == b.st_mode &&
            a.st_uid == b.st_uid &&
            a.st_nlink == b.st_nlink &&
            a.st_flags == b.st_flags &&
            a.st_mtimespec.tv_sec == b.st_mtimespec.tv_sec &&
            a.st_mtimespec.tv_nsec == b.st_mtimespec.tv_nsec &&
            a.st_ctimespec.tv_sec == b.st_ctimespec.tv_sec &&
            a.st_ctimespec.tv_nsec == b.st_ctimespec.tv_nsec
    }
}
