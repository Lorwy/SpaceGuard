import Darwin
import Foundation
import SQLite3
import SpaceGuardCore
import SpaceGuardScanner

/// 每次访问在同一线程的 SQLite 连接内完成，写事务中断时保留上一个提交的目录边界。
struct ReclaimIndex: Sendable {
    let url: URL
    let scanner: SpaceReclaimScanner

    func access<T>(_ body: (ReclaimSQL) throws -> T) throws -> T {
        try ReclaimHistory(url: url).access(write: true) { connection in
            let db = ReclaimSQL(connection)
            defer { db.close() }
            return try body(db)
        }
    }
}

/// 只允许绑定参数；缓存固定的单行写语句，临时排序和去重使用文件。
final class ReclaimSQL {
    private let db: OpaquePointer
    private var statements: [String: OpaquePointer] = [:]
    init(_ db: OpaquePointer) { self.db = db }
    func close() { for statement in statements.values { sqlite3_finalize(statement) } }
    var failure: SpaceGuardError {
        .systemCallFailed(operation: "sqlite.reclaim", path: "", errnoCode: sqlite3_errcode(db))
    }
    func exec(_ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw failure }
    }
    func transaction<T>(_ body: () throws -> T) throws -> T {
        try exec("BEGIN IMMEDIATE")
        do {
            let result = try body()
            try exec("COMMIT")
            return result
        } catch {
            try? exec("ROLLBACK")
            throw error
        }
    }
    func rows(_ sql: String, _ values: [String] = []) throws -> [[String]] {
        let stmt: OpaquePointer
        if let ready = statements[sql] { stmt = ready }
        else {
            var raw: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &raw, nil) == SQLITE_OK, let raw else { throw failure }
            stmt = raw
            statements[sql] = stmt
        }
        defer { sqlite3_reset(stmt); sqlite3_clear_bindings(stmt) }
        guard sqlite3_bind_parameter_count(stmt) == values.count else { throw failure }
        for (i, value) in values.enumerated() {
            let copy = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            guard sqlite3_bind_text(stmt, Int32(i + 1), value, -1, copy) == SQLITE_OK else { throw failure }
        }
        var result: [[String]] = []
        while true {
            switch sqlite3_step(stmt) {
            case SQLITE_DONE: return result
            case SQLITE_ROW:
                result.append((0..<sqlite3_column_count(stmt)).map { col in
                    sqlite3_column_text(stmt, col).map { String(cString: $0) } ?? ""
                })
            default: throw failure
            }
        }
    }
    func run(_ sql: String, _ values: [String]) throws { _ = try rows(sql, values) }
    func number(_ sql: String, _ values: [String] = []) throws -> Int {
        Int(try rows(sql, values).first?.first ?? "") ?? 0
    }
    func setup() throws {
        try exec("""
        PRAGMA busy_timeout=3000; PRAGMA cache_size=-4096; PRAGMA temp_store=FILE; PRAGMA trusted_schema=OFF;
        CREATE TABLE IF NOT EXISTS job(root TEXT,device INTEGER,inode TEXT,uuid TEXT,threshold INTEGER,phase TEXT,stamp REAL);
        CREATE TABLE IF NOT EXISTS dirs(scope TEXT,path TEXT,parent TEXT,device INTEGER,inode TEXT,depth INTEGER,
          pending INTEGER DEFAULT 1,seen INTEGER DEFAULT 0,skipped INTEGER DEFAULT 0,direct INTEGER DEFAULT 0,
          total INTEGER DEFAULT 0,n INTEGER DEFAULT 0,children INTEGER DEFAULT 0,eligible INTEGER DEFAULT 0,
          PRIMARY KEY(scope,path));
        CREATE INDEX IF NOT EXISTS todo ON dirs(pending,scope,path);
        CREATE INDEX IF NOT EXISTS parents ON dirs(scope,parent);
        CREATE INDEX IF NOT EXISTS levels ON dirs(depth);
        CREATE TABLE IF NOT EXISTS files(scope TEXT,parent TEXT,path TEXT,device INTEGER,inode TEXT,
          size INTEGER,logical INTEGER,seconds INTEGER,nanos INTEGER,PRIMARY KEY(scope,path));
        CREATE INDEX IF NOT EXISTS folders ON files(scope,parent);
        CREATE INDEX IF NOT EXISTS large ON files(scope,size DESC,path);
        CREATE TABLE IF NOT EXISTS linkedFolders(path TEXT PRIMARY KEY);
        CREATE TABLE IF NOT EXISTS links(scope TEXT,device INTEGER,inode TEXT,PRIMARY KEY(scope,device,inode));
        CREATE TABLE IF NOT EXISTS cats(path TEXT PRIMARY KEY,payload TEXT,bytes INTEGER DEFAULT 0,incomplete INTEGER DEFAULT 0);
        CREATE TABLE IF NOT EXISTS plan(path TEXT PRIMARY KEY,owner TEXT,device INTEGER,inode TEXT,size INTEGER,
          logical INTEGER,seconds INTEGER,nanos INTEGER,dirDevice INTEGER,dirInode TEXT,status INTEGER DEFAULT 0);
        CREATE INDEX IF NOT EXISTS remaining ON plan(status,path);
        """)
    }
}

extension ReclaimIndex {
    struct Job: Sendable {
        let root: String
        let threshold: Int64
        let phase: String
        let stamp: Date
        let anchor: FileIdentity
        let uuid: String
    }
    enum Refresh: Sendable {
        case full, resume, changes(Set<String>)
    }

    func job() throws -> Job? {
        try access { db in
            try db.setup()
            return try job(db)
        }
    }

    func job(_ db: ReclaimSQL) throws -> Job? {
        // 旧验收版的全盘任务可能包含受保护路径，禁止将其恢复为可执行清单。
        let version = try db.number("PRAGMA user_version")
        guard version <= 1 else { throw db.failure }
        guard version == 1, let r = try db.rows("SELECT * FROM job LIMIT 1").first,
              let device = UInt64(r[1]), let inode = UInt64(r[2]), let threshold = Int64(r[4]),
              let stamp = Double(r[6]) else { return nil }
        return Job(root: r[0], threshold: threshold, phase: r[5], stamp: Date(timeIntervalSince1970: stamp),
                   anchor: FileIdentity(volumeID: device, fileID: inode), uuid: r[3])
    }

    func anchor(_ path: String) throws -> (FileIdentity, String) {
        let fd = Darwin.open(path, O_DIRECTORY | O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else { throw SpaceGuardError.systemCallFailed(operation: "open", path: path, errnoCode: errno) }
        defer { _ = Darwin.close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_flags & UInt32(SF_DATALESS) == 0 else {
            throw SpaceGuardError.invalidPath(path: path, reason: "Unavailable volume")
        }
        let uuid = try URL(fileURLWithPath: path).resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
        return (FileIdentity(volumeID: UInt64(UInt32(bitPattern: st.st_dev)), fileID: st.st_ino), uuid ?? "")
    }

    func verify(_ job: Job) throws {
        let current = try anchor(job.root)
        guard current.0 == job.anchor, current.1 == job.uuid else {
            throw SpaceGuardError.toctouMismatch(path: job.root, reason: "Scan root changed")
        }
    }

    private func enqueue(_ db: ReclaimSQL, scope: String, path: String, parent: String, key: FileIdentity, depth: Int) throws {
        try db.run("INSERT OR IGNORE INTO dirs(scope,path,parent,device,inode,depth) VALUES(?,?,?,?,?,?)",
                   [scope, path, parent, String(key.volumeID), String(key.fileID), String(depth)])
    }

    private func store(_ db: ReclaimSQL, _ file: DirectFileSnapshot, scope: String, parent: String) throws {
        try db.run("INSERT OR REPLACE INTO files VALUES(?,?,?,?,?,?,?,?,?)",
                   [scope,parent,file.path,String(file.identity.volumeID),String(file.identity.fileID),
                    String(file.allocatedBytes),String(file.logicalBytes ?? -1),
                    String(file.modifiedStamp?.seconds ?? 0),String(file.modifiedStamp?.nanoseconds ?? 0)])
    }

    private func categories(_ db: ReclaimSQL, reuse dirty: Set<String>?) throws {
        try db.exec("CREATE TEMP TABLE currentCats(path TEXT PRIMARY KEY)")
        for item in scanner.classified(minItemBytes: 0, rootsOnly: true) {
            try Task.checkCancellation()
            try db.run("INSERT OR IGNORE INTO currentCats VALUES(?)",[item.path])
            if let dirty, item.isDirectory,
               !dirty.contains(where: { $0 == item.path || $0.hasPrefix(item.path + "/") || item.path.hasPrefix($0 + "/") }),
               try db.number("SELECT count(*) FROM dirs WHERE scope=? AND depth=0 AND device=? AND inode=? AND skipped=0",
                             [item.path, String(item.identity.volumeID), String(item.identity.fileID)]) == 1 { continue }
            if dirty != nil {
                for table in ["dirs","files","links"] { try db.run("DELETE FROM \(table) WHERE scope=?", [item.path]) }
            }
            let encoded = try JSONEncoder().encode(item).base64EncodedString()
            try db.run("INSERT OR REPLACE INTO cats(path,payload,bytes) VALUES(?,?,?)", [item.path,encoded,String(item.allocatedBytes)])
            if item.isDirectory {
                try enqueue(db, scope: item.path, path: item.path, parent: "", key: item.identity, depth: 0)
            } else {
                try store(db, DirectFileSnapshot(name: item.displayName, path: item.path, identity: item.identity,
                                                allocatedBytes: item.allocatedBytes, logicalBytes: item.logicalBytes,
                                                modifiedStamp: item.modifiedStamp), scope: item.path, parent: "")
            }
        }
        if dirty != nil {
            for table in ["dirs","files","links"] {
                try db.exec("DELETE FROM \(table) WHERE scope<>'' AND scope NOT IN (SELECT path FROM currentCats)")
            }
            try db.exec("DELETE FROM cats WHERE path NOT IN (SELECT path FROM currentCats)")
        }
    }

    /// 事件仅作为失效信号。向上找到已知目录后重新枚举，未命中、日志缺口及跨分支硬链接走全量。
    private func invalidate(_ db: ReclaimSQL, _ dirty: Set<String>, root: String) throws -> Bool {
        guard dirty.count <= 128, try db.number("SELECT EXISTS(SELECT 1 FROM dirs WHERE skipped=1 AND scope='' AND depth=0)") == 0 else { return false }
        for path in dirty.sorted(by: { $0.count < $1.count }) {
            guard path.hasPrefix("/"), !path.split(separator: "/").contains("..") else { return false }
            var current = path
            while current != root {
                if let row = try db.rows("SELECT pending,device,inode FROM dirs WHERE scope='' AND path=?", [current]).first {
                    if row[0] == "1" { break }
                    if let live = try? anchor(current), String(live.0.volumeID) == row[1], String(live.0.fileID) == row[2] {
                        let bounds = [current + "/", current + "0"]
                        if try db.number("SELECT EXISTS(SELECT 1 FROM linkedFolders WHERE path=? OR (path>=? AND path<?))", [current] + bounds) != 0 { return false }
                        try db.run("DELETE FROM files WHERE scope='' AND path>=? AND path<?", bounds)
                        try db.run("DELETE FROM dirs WHERE scope='' AND path>=? AND path<?", bounds)
                        try db.run("UPDATE dirs SET pending=1,seen=0,skipped=0 WHERE scope='' AND path=?", [current])
                        break
                    }
                }
                if current == "/" || current.isEmpty { return false }
                current = (current as NSString).deletingLastPathComponent
            }
            if current == root { return false }
        }
        return true
    }

    private func prepare(_ db: ReclaimSQL, root: String, threshold: Int64, mode: Refresh) throws {
        let previous = try job(db)
        if case .resume = mode {
            guard let previous, previous.phase == "scan", previous.root == root, previous.threshold == threshold else { throw db.failure }
            try verify(previous)
            return
        }
        let (key, uuid) = try anchor(root)
        try db.transaction {
            var reuse = false
            if case .changes(let paths) = mode, let previous, previous.phase == "ready", previous.root == root,
               previous.threshold == threshold, previous.anchor == key, previous.uuid == uuid {
                reuse = try invalidate(db, paths.filter { !scanner.excludesLargeScan($0) }, root: root)
            }
            if let previous, previous.phase == "clean" || previous.phase == "confirm" {
                throw SpaceGuardError.invalidPath(path: previous.root, reason: "Unfinished plan requires confirmation")
            }
            try db.exec("DELETE FROM plan; DELETE FROM job; PRAGMA user_version=1;")
            if !reuse { try db.exec("DELETE FROM cats; DELETE FROM files; DELETE FROM dirs; DELETE FROM links; DELETE FROM linkedFolders") }
            try db.run("INSERT INTO job VALUES(?,?,?,?,?,'scan',?)",
                       [root,String(key.volumeID),String(key.fileID),uuid,String(threshold),String(Date().timeIntervalSince1970)])
            if reuse, root == VolumeScanTarget.startupData, case .changes(let dirty) = mode {
                try categories(db, reuse: dirty)
            } else {
                if reuse { try db.exec("DELETE FROM cats; DELETE FROM files WHERE scope<>''; DELETE FROM dirs WHERE scope<>''; DELETE FROM links WHERE scope<>''") }
                try categories(db, reuse: nil)
            }
            if !reuse { try enqueue(db, scope: "", path: root, parent: "", key: key, depth: 0) }
        }
    }

    /// 目录条目和完成标记在同一事务内写入，意外退出只需重读尚未提交的目录。
    private func visit(_ row: [String], _ db: ReclaimSQL, threshold: Int64, tick: (Int) -> Void) throws -> Int {
        let scope = row[0], path = row[1]
        guard let dev = UInt64(row[2]), let inode = UInt64(row[3]), let depth = Int(row[4]) else { throw db.failure }
        let key = FileIdentity(volumeID: dev, fileID: inode)
        var bytes: Int64 = 0, count = 0, children = 0, visited = 0, failed = false, hasLinks = false
        do {
            let result = try scanner.enumerateReclaimFolder(path, identity: key, category: !scope.isEmpty, folder: { sub, id in
                try enqueue(db, scope: scope, path: sub, parent: path, key: id, depth: depth + 1)
            }, file: { file, linked in
                var firstLink = true
                if linked {
                    if scope.isEmpty && !hasLinks { try db.run("INSERT OR IGNORE INTO linkedFolders VALUES(?)", [path]) }
                    hasLinks = true
                    try db.run("INSERT OR IGNORE INTO links VALUES(?,?,?)", [scope,String(dev),String(file.identity.fileID)])
                    firstLink = try db.number("SELECT changes()") != 0
                }
                let (sum, overflow) = bytes.addingReportingOverflow(firstLink ? file.allocatedBytes : 0)
                bytes = overflow ? .max : sum
                count += 1
                try store(db, file, scope: scope, parent: path)
            }, tick: tick)
            children = result.subdirectories
            visited = result.count
            failed = result.incomplete
        } catch let error as SpaceGuardError {
            switch error {
            case .permissionDenied, .toctouMismatch: failed = true
            case .systemCallFailed(let op, _, _) where op == "open": failed = true
            default: throw error
            }
        }
        try Task.checkCancellation()
        let eligible = !failed && path != VolumeScanTarget.startupData && path != scanner.homeDirectory.path && path != "/" && !scanner.denylist.isBlocked(path: path)
        if scope.isEmpty && !hasLinks && bytes < threshold {
            try db.run("DELETE FROM files WHERE scope='' AND parent=?", [path])
        }
        try db.run("""
            UPDATE dirs SET pending=0,seen=?,skipped=?,direct=?,n=?,children=?,eligible=? WHERE scope=? AND path=?
            """, [String(visited),failed ? "1":"0",String(bytes),String(count),String(children),eligible ? "1":"0",scope,path])
        return visited
    }

    func scan(root: String, threshold: Int64, mode: Refresh, progress: (Int) -> Void, categoriesReady: ((Page) -> Void)? = nil) throws {
        try DiskIOPolicyGuard.withThrottledDiskIO(enabled: scanner.throttled) {
            try DatalessPolicyGuard.withMaterializationDisabled {
                try access { db in
                    try db.setup()
                    try prepare(db, root: root, threshold: threshold, mode: mode)
                    guard let active = try job(db) else { throw db.failure }
                    var visited = try db.number("SELECT sum(seen) FROM dirs")
                    var last = visited
                    var announced = false
                    while true {
                        try Task.checkCancellation()
                        let rows = try db.rows("SELECT scope,path,device,inode,depth FROM dirs WHERE pending=1 ORDER BY scope DESC,path DESC LIMIT 128")
                        if rows.isEmpty { break }
                        if !announced && rows.first?.first == "" {
                            announced = true
                            try db.exec("""
                              UPDATE cats SET bytes=coalesce((SELECT sum(direct) FROM dirs WHERE scope=cats.path),bytes),
                                incomplete=EXISTS(SELECT 1 FROM dirs WHERE scope=cats.path AND skipped=1)
                              """)
                            if let categoriesReady { categoriesReady(try page(tab: 0)) }
                        }
                        try verify(active)
                        try db.transaction {
                            let batchStart = visited
                            for row in rows {
                                scanner.checkpoint()
                                try Task.checkCancellation()
                                visited += try visit(row, db, threshold: threshold) { tick in progress(visited + tick) }
                                if visited - last >= 4096 { last = visited; progress(visited) }
                                if visited - batchStart >= 20_000 { break }
                            }
                        }
                    }
                    try verify(active)
                    try db.transaction {
                        try db.exec("UPDATE dirs SET total=direct")
                        let depth = try db.number("SELECT max(depth) FROM dirs")
                        for level in stride(from: depth - 1, through: 0, by: -1) {
                            try Task.checkCancellation()
                            try db.run("""
                              UPDATE dirs AS d SET total=direct+coalesce((SELECT sum(c.total) FROM dirs c
                                WHERE c.scope=d.scope AND c.parent=d.path),0) WHERE depth=? AND children>0
                              """, [String(level)])
                        }
                        try db.exec("""
                          UPDATE cats SET bytes=coalesce((SELECT total FROM dirs WHERE scope=cats.path AND depth=0),bytes),
                            incomplete=EXISTS(SELECT 1 FROM dirs WHERE scope=cats.path AND skipped=1);
                          UPDATE job SET phase='ready';
                          """)
                    }
                    progress(visited)
                }
            }
        }
    }
}
