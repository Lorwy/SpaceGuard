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
    private let readOnly: Bool
    private let database: SQLiteDatabase
    private let now: @Sendable () -> Date

    /// 自动清理较早批次；超过逻辑页限额时事务整体回滚，原始历史不会被破坏。
    package init(applicationSupport: URL) throws {
        readOnly = false
        database = try Self.open(in: applicationSupport)
        now = { Date() }
    }

    /// 定向测试使用可推进的写入时钟，不影响生产采集的起止时间。
    init(applicationSupport: URL, clock: @escaping @Sendable () -> Date) throws {
        readOnly = false
        database = try Self.open(in: applicationSupport)
        now = clock
    }

    /// 只在用户明确打开历史时，从固定私有目录复制已经落盘的时点副本。调用方应避开主线程。
    package static func openExisting() throws -> DiskDepthHistory {
        guard let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            throw invalid("application support unavailable")
        }
        return try DiskDepthHistory(readOnlySupport: support)
    }

    /// 自建目录仅供模块内验证；包外不能传入自选数据库或扫描目标。
    init(readOnlySupport support: URL) throws {
        let copy = try DiskDepthColdReader.copy(parent: support, directory: Self.directoryName, name: Self.filename)
        let stamp = try copy.query("PRAGMA application_id") { try $0.integer(0) }.first
        let version = try copy.query("PRAGMA user_version") { try $0.integer(0) }.first
        guard stamp == Int64(Self.format), version == 1 else { throw invalid("unsupported disk history version") }
        // 仅接受当前写方的两张严格表和索引。先核实实际对象类型，杜绝用视图替换表。
        let objects = try copy.query("""
            SELECT type, name, tbl_name FROM sqlite_schema ORDER BY name LIMIT 5
            """) { row in
            try [row.text(0), row.text(1), row.text(2)]
        }
        guard objects == [["index", "disk_members", "members"], ["table", "members", "members"],
                          ["table", "observations", "observations"], ["table", "sqlite_sequence", "sqlite_sequence"]]
        else { throw invalid("unexpected disk history objects") }
        let tables = try copy.query("""
            SELECT name FROM pragma_table_list WHERE schema='main' AND type='table' AND strict=1 ORDER BY name
            """) { try $0.text(0) }
        guard tables == ["members", "observations"] else { throw invalid("invalid disk history tables") }
        for (name, expected) in [
            ("observations", "id:INTEGER volume:TEXT device:INTEGER inode:INTEGER root:TEXT depth:INTEGER revision:INTEGER started:REAL finished:REAL written:REAL n:INTEGER cost:INTEGER"),
            ("members", "batch:INTEGER path:TEXT inode:INTEGER kind:INTEGER bytes:INTEGER")
        ] {
            let fields = try copy.query("PRAGMA table_xinfo(\(name))") { row in
                try row.text(1) + ":" + row.text(2)
            }
            guard fields.joined(separator: " ") == expected else { throw invalid("unexpected disk history fields") }
        }
        try Task.checkCancellation()
        let health = try copy.query("PRAGMA quick_check(1)") { try $0.text(0) }
        guard health == ["ok"] else { throw invalid("invalid disk history image") }
        try Task.checkCancellation()
        database = copy
        readOnly = true
        now = { Date() }
    }

    package func close() throws { try database.close() }

    /// 仅清理当前专用库的快照，不移除磁盘文件，不涉及单目录历史。
    package func clear() throws {
        guard !readOnly else { throw invalid("read-only disk history") }
        try database.transaction {
            try Task.checkCancellation()
            try database.execute("DELETE FROM observations")
        }
    }

    /// 写限额独立于扫描时间，进程重新启动也不能通过伪造采集时间绕开。
    package func append(_ snapshot: DiskDepthSnapshot) throws -> Int64 {
        guard !readOnly else { throw invalid("read-only disk history") }
        return try database.transaction {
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
        if readOnly { return try snapshot(id: later).difference(from: snapshot(id: earlier)) }
        return try database.transaction {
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

/// 冷启动不走写连接构造器。仅在持有共享目录锁期间获取一份一致的落盘图像。
private enum DiskDepthColdReader {
    private static var unavailable: SpaceGuardError { invalid("disk history unavailable or busy") }

    static func copy(parent: URL, directory: String, name: String) throws -> SQLiteDatabase {
        try Task.checkCancellation()
        guard parent.isFileURL, parent.host == nil || parent.host == "",
              parent.path.hasPrefix("/"), !parent.path.utf8.contains(0) else { throw unavailable }
        let flags = O_RDONLY | O_CLOEXEC | O_DIRECTORY
        let base = Darwin.open(parent.path, flags | O_NOFOLLOW_ANY)
        guard base >= 0 else { throw unavailable }
        defer { Darwin.close(base) }
        let parentInfo = try metadata(base)
        var mount = statfs()
        guard parentInfo.st_mode & 0o022 == 0, fstatfs(base, &mount) == 0,
              mount.f_flags & UInt32(MNT_LOCAL) != 0 else { throw unavailable }

        let expected = try child(base, directory, device: parentInfo.st_dev, kind: S_IFDIR)
        let folder = openat(base, directory, flags | O_NOFOLLOW)
        guard folder >= 0 else { throw unavailable }
        defer { Darwin.close(folder) }
        guard flock(folder, LOCK_SH | LOCK_NB) == 0 else { throw unavailable }
        let anchor = try metadata(folder)
        guard same(expected, anchor) else { throw unavailable }
        let before = try entries(folder, name: name, device: anchor.st_dev)
        guard let primary = before[name], (100...120 * 1_024 * 1_024).contains(primary.st_size) else {
            throw unavailable
        }
        let fd = openat(folder, name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw unavailable }
        defer { Darwin.close(fd) }
        guard try same(primary, metadata(fd)) else { throw unavailable }
        var modes = [UInt8](repeating: 0, count: 2)
        guard pread(fd, &modes, 2, 18) == 2, modes == [2, 2] else { throw unavailable }
        let database = try SQLiteDatabase(readOnlyHistoryFrom: fd)

        // 在锁内再次对照文件、目录项及从原始路径重新取得的父目录，防止同名替换或新日志。
        let after = try entries(folder, name: name, device: anchor.st_dev)
        guard after.count == before.count else { throw unavailable }
        for (key, value) in before {
            guard let other = after[key], same(value, other) else { throw unavailable }
        }
        let again = Darwin.open(parent.path, flags | O_NOFOLLOW_ANY)
        guard again >= 0 else { throw unavailable }
        defer { Darwin.close(again) }
        let end = try metadata(again)
        guard end.st_dev == parentInfo.st_dev, end.st_ino == parentInfo.st_ino, end.st_mode & 0o022 == 0,
              try same(anchor, child(again, directory, device: end.st_dev, kind: S_IFDIR)),
              try same(anchor, metadata(folder)), try same(primary, metadata(fd)) else { throw unavailable }
        try Task.checkCancellation()
        return database
    }

    private static func metadata(_ fd: Int32) throws -> stat {
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_flags & UInt32(SF_DATALESS) == 0
        else { throw unavailable }
        return info
    }

    private static func child(_ parent: Int32, _ name: String, device: dev_t, kind: mode_t) throws -> stat {
        var info = stat()
        guard fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
              info.st_mode & S_IFMT == kind, info.st_dev == device, info.st_uid == geteuid(),
              info.st_mode & 0o077 == 0, info.st_flags & UInt32(SF_DATALESS) == 0,
              kind == S_IFDIR || info.st_nlink == 1 else { throw unavailable }
        return info
    }

    /// 不接受热日志、孤立索引、陌生文件或不完整枚举；不做 checkpoint，也不清理任何侧文件。
    private static func entries(_ folder: Int32, name: String, device: dev_t) throws -> [String: stat] {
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
            guard [name, name + "-wal", name + "-shm"].contains(key), items[key] == nil else { throw unavailable }
            let file = try child(folder, key, device: device, kind: S_IFREG)
            if key == name + "-wal", file.st_size != 0 { throw unavailable }
            if key == name + "-shm", file.st_size != 32_768 { throw unavailable }
            items[key] = file
        }
        // macOS 正常关闭 WAL 库后可能留下空 WAL 和 32 KiB 共享索引；不读取或信任索引内容。
        if items[name + "-shm"] != nil, items[name + "-wal"]?.st_size != 0 { throw unavailable }
        return items
    }

    private static func same(_ a: stat, _ b: stat) -> Bool {
        a.st_dev == b.st_dev && a.st_ino == b.st_ino && a.st_size == b.st_size &&
            a.st_mode == b.st_mode && a.st_uid == b.st_uid && a.st_nlink == b.st_nlink &&
            a.st_flags == b.st_flags && a.st_mtimespec.tv_sec == b.st_mtimespec.tv_sec &&
            a.st_mtimespec.tv_nsec == b.st_mtimespec.tv_nsec && a.st_ctimespec.tv_sec == b.st_ctimespec.tv_sec &&
            a.st_ctimespec.tv_nsec == b.st_ctimespec.tv_nsec
    }
}
