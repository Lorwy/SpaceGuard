import Darwin
import Foundation
import SpaceGuardCore

/// 受限的独立磁盘历史。旧单目录账本没有深度/文件覆盖信息，不能充当基线。
package actor DiskDepthHistory {
    package struct Record: Sendable {
        package let id: Int64
        package let volumeUUID: UUID
        package let rootIdentity: FileIdentity
        package let rootPath: String
        package let depth: Int
        package let exclusionRevision: Int
        package let startedAt: Date
        package let finishedAt: Date
        package let rowCount: Int
    }

    package static let directoryName = "SpaceGuard-DiskDepthHistory"
    private static let filename = "depth.sqlite3"
    private static let format = 0x53474431
    private let database: SQLiteDatabase
    private let now: @Sendable () -> Date

    /// 自动清理较早批次；超过逻辑页限额时事务整体回滚，原始历史不会被破坏。
    package init(applicationSupport: URL) throws {
        database = try Self.open(in: applicationSupport)
        now = { Date() }
    }

    /// 定向测试使用可推进的写入时钟，不影响生产采集的起止时间。
    init(applicationSupport: URL, clock: @escaping @Sendable () -> Date) throws {
        database = try Self.open(in: applicationSupport)
        now = clock
    }

    package func close() throws { try database.close() }

    /// 仅清理当前专用库的快照，不移除磁盘文件，不涉及单目录历史。
    package func clear() throws {
        try database.transaction {
            try Task.checkCancellation()
            try database.execute("DELETE FROM observations")
        }
    }

    /// 写限额独立于扫描时间，进程重新启动也不能通过伪造采集时间绕开。
    package func append(_ snapshot: DiskDepthSnapshot) throws -> Int64 {
        try database.transaction {
            try Task.checkCancellation()
            let time = now()
            if let last = try database.query(
                "SELECT written FROM observations ORDER BY id DESC LIMIT 1", decode: { try $0.date(0) }
            ).first, time.timeIntervalSince(last) < 10 {
                throw invalid("disk history writes are rate limited")
            }
            guard snapshot.finishedAt <= time else { throw invalid("future disk observation") }
            // 先按路径及行开销估算保留量，再由 SQLite 提交前的实际页面数硬限额兜底。
            let cost = snapshot.rows.reduce(0) { $0 + 48 + $1.relativePath.utf8.count }
            let previous = try database.query(
                "SELECT id, cost FROM observations ORDER BY id DESC LIMIT 33"
            ) { (try $0.integer(0), try $0.integer(1)) }
            guard previous.count <= 32 else { throw invalid("invalid disk history retention") }
            var budget = Int64(56 * 1_024 * 1_024 - cost)
            for (offset, pair) in previous.enumerated() {
                guard pair.1 > 0 else { throw invalid("invalid disk history cost") }
                if offset >= 31 || pair.1 > budget {
                    try database.run("DELETE FROM observations WHERE id <= ?", [.integer(pair.0)])
                    break
                }
                budget -= pair.1
            }
            try database.run("""
                INSERT INTO observations(volume, device, inode, root, depth, revision, started, finished, written, n, cost)
                VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """, [
                    .text(snapshot.volumeUUID.uuidString), .integer(Int64(bitPattern: snapshot.rootIdentity.volumeID)),
                    .integer(Int64(bitPattern: snapshot.rootIdentity.fileID)), .text(snapshot.rootPath),
                    .integer(Int64(snapshot.depth)), .integer(Int64(snapshot.exclusionRevision)),
                    try .date(snapshot.startedAt), try .date(snapshot.finishedAt), try .date(time),
                    .integer(Int64(snapshot.rows.count)), .integer(Int64(cost))
                ])
            guard let id = try database.query("SELECT last_insert_rowid()", decode: { try $0.integer(0) }).first else {
                throw invalid("missing disk history key")
            }
            _ = try database.batchInsert(
                "INSERT INTO members(batch, path, inode, kind, bytes) VALUES(?, ?, ?, ?, ?)", records: snapshot.rows
            ) { row in
                try Task.checkCancellation()
                return [.integer(id), .text(row.relativePath), .integer(Int64(bitPattern: row.identity.fileID)),
                        .integer(row.kind.rawValue), .optionalInteger(row.allocatedBytes)]
            }
            try Task.checkCancellation()
            return id
        }
    }

    /// 列出时间与比较范围，不为列表解码所有明细。
    package func records() throws -> [Record] {
        let items = try database.query("""
            SELECT id, volume, device, inode, root, depth, revision, started, finished, n
            FROM observations ORDER BY id DESC LIMIT 33
            """) { row -> Record in
            let count = try row.integer(9)
            guard (1...Int64(DiskDepthSnapshot.maximumRows)).contains(count),
                  let uuid = UUID(uuidString: try row.text(1)) else { throw invalid("invalid disk history header") }
            return try Record(
                id: row.integer(0), volumeUUID: uuid, rootIdentity: row.fileIdentity(2), rootPath: row.text(4),
                depth: Int(row.integer(5)), exclusionRevision: Int(row.integer(6)),
                startedAt: row.date(7), finishedAt: row.date(8), rowCount: Int(count)
            )
        }
        guard items.count <= 32 else { throw invalid("invalid disk history retention") }
        return items
    }

    /// 只读取指定批次，找不到或范围不符时明确失败，不自动回退到更早的记录。
    package func snapshot(id: Int64) throws -> DiskDepthSnapshot {
        guard let header = try records().first(where: { $0.id == id }) else {
            throw invalid("disk history selection no longer available")
        }
        var pathBytes = 0
        let rows = try database.query(
            "SELECT path, inode, kind, bytes FROM members WHERE batch = ? LIMIT ?",
            [.integer(id), .integer(Int64(header.rowCount + 1))]
        ) { row -> DiskDepthSnapshot.Row in
            try Task.checkCancellation()
            let path = try row.text(0)
            pathBytes += path.utf8.count
            guard pathBytes <= DiskDepthSnapshot.maximumPathBytes,
                  let kind = DiskDepthSnapshot.Kind(rawValue: try row.integer(2)) else {
                throw invalid("invalid disk history member")
            }
            return try DiskDepthSnapshot.Row(
                relativePath: path,
                identity: FileIdentity(volumeID: header.rootIdentity.volumeID, fileID: UInt64(bitPattern: row.integer(1))),
                kind: kind, allocatedBytes: row.optionalInteger(3)
            )
        }
        guard rows.count == header.rowCount else { throw invalid("incomplete disk history batch") }
        return try DiskDepthSnapshot(
            volumeUUID: header.volumeUUID, rootIdentity: header.rootIdentity, rootPath: header.rootPath,
            depth: header.depth, exclusionRevision: header.exclusionRevision,
            startedAt: header.startedAt, finishedAt: header.finishedAt, rows: rows
        )
    }

    /// 从同一 SQLite 事务读取指定两端，调用者可按展示需要逐级查看变化。
    package func difference(from earlier: Int64, to later: Int64) throws -> DiskDepthSnapshot.Difference {
        try database.transaction {
            try snapshot(id: later).difference(from: snapshot(id: earlier))
        }
    }

    private static func open(in support: URL) throws -> SQLiteDatabase {
        let lease = try DiskDepthLease(parent: support, directory: directoryName, name: filename)
        let database = try SQLiteDatabase(
            url: support.appendingPathComponent(directoryName, isDirectory: true).appendingPathComponent(filename),
            historyWriterLease: lease, historyWriteLimitBytes: 120 * 1_024 * 1_024
        )
        try lease.verify(directory: directoryName, in: support)
        try database.enableConnectionOptions()
        try database.execute("PRAGMA trusted_schema = OFF; PRAGMA temp_store = MEMORY; PRAGMA secure_delete = ON")
        let stamp = try database.query("PRAGMA application_id", decode: { try $0.integer(0) }).first
        let version = try database.query("PRAGMA user_version", decode: { try $0.integer(0) }).first
        let empty = try database.query("SELECT count(*) FROM sqlite_master", decode: { try $0.integer(0) }).first == 0
        let create = stamp == 0 && version == 0 && empty
        guard create || (stamp == Int64(format) && version == 1) else { throw invalid("unexpected disk history format") }
        try database.enableWAL()
        try database.execute("PRAGMA wal_autocheckpoint = 512; PRAGMA journal_size_limit = 2097152")
        if create {
            try database.transaction {
                try database.execute("""
                    PRAGMA application_id = \(format);
                    PRAGMA user_version = 1;
                    CREATE TABLE observations(
                        id INTEGER PRIMARY KEY AUTOINCREMENT, volume TEXT NOT NULL, device INTEGER NOT NULL,
                        inode INTEGER NOT NULL, root TEXT NOT NULL, depth INTEGER NOT NULL, revision INTEGER NOT NULL,
                        started REAL NOT NULL, finished REAL NOT NULL, written REAL NOT NULL,
                        n INTEGER NOT NULL, cost INTEGER NOT NULL
                    ) STRICT;
                    CREATE TABLE members(
                        batch INTEGER NOT NULL REFERENCES observations(id) ON DELETE CASCADE,
                        path TEXT NOT NULL, inode INTEGER NOT NULL, kind INTEGER NOT NULL, bytes INTEGER
                    ) STRICT;
                    CREATE INDEX disk_members ON members(batch);
                    """)
            }
        }
        return database
    }
}

/// 只在应用自己的本地私有子目录使用固定库名。保存目录句柄至连接关闭，排斥并行写连接。
private final class DiskDepthLease: Sendable {
    private let descriptor: Int32

    init(parent: URL, directory: String, name: String) throws {
        let failure = invalid("private disk history directory unavailable")
        guard parent.isFileURL, parent.host == nil || parent.host == "",
              !parent.path.utf8.contains(0) else { throw failure }
        let flags = O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
        let base = Darwin.open(parent.path, flags)
        guard base >= 0 else { throw failure }
        defer { Darwin.close(base) }
        var info = stat()
        var mount = statfs()
        guard fstat(base, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o022 == 0,
              info.st_flags & UInt32(SF_DATALESS) == 0,
              fstatfs(base, &mount) == 0, mount.f_flags & UInt32(MNT_LOCAL) != 0,
              mkdirat(base, directory, 0o700) == 0 || errno == EEXIST else { throw failure }
        let folder = openat(base, directory, flags)
        guard folder >= 0 else { throw failure }
        do {
            var actual = stat()
            guard fstat(folder, &actual) == 0, actual.st_uid == geteuid(), actual.st_mode & 0o077 == 0,
                  actual.st_flags & UInt32(SF_DATALESS) == 0,
                  actual.st_dev == info.st_dev, flock(folder, LOCK_EX | LOCK_NB) == 0 else { throw failure }
            let reserved = openat(folder, name, O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC | O_RDWR, 0o600)
            if reserved >= 0 { Darwin.close(reserved) } else if errno != EEXIST { throw failure }
            for suffix in ["", "-wal", "-shm", "-journal"] {
                var file = stat()
                if fstatat(folder, name + suffix, &file, AT_SYMLINK_NOFOLLOW) != 0 {
                    if errno == ENOENT && !suffix.isEmpty { continue }
                    throw failure
                }
                guard file.st_uid == geteuid(), file.st_dev == info.st_dev, file.st_nlink == 1,
                      file.st_mode & S_IFMT == S_IFREG, file.st_mode & 0o077 == 0,
                      file.st_flags & UInt32(SF_DATALESS) == 0 else { throw failure }
            }
            var linked = stat()
            guard lstat(parent.appendingPathComponent(directory).path, &linked) == 0,
                  linked.st_dev == actual.st_dev, linked.st_ino == actual.st_ino else { throw failure }
            descriptor = folder
        } catch {
            Darwin.close(folder)
            throw error
        }
    }

    func verify(directory: String, in parent: URL) throws {
        var actual = stat()
        var linked = stat()
        guard fstat(descriptor, &actual) == 0,
              lstat(parent.appendingPathComponent(directory).path, &linked) == 0,
              linked.st_dev == actual.st_dev, linked.st_ino == actual.st_ino else {
            throw invalid("disk history directory changed")
        }
    }

    deinit { Darwin.close(descriptor) }
}
