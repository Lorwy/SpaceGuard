import Darwin
import Foundation
import SQLite3
import SpaceGuardCore

enum SQLValue {
    case null
    case integer(Int64)
    case real(Double)
    case text(String)

    static func optionalInteger(_ value: Int64?) -> Self {
        value.map(Self.integer) ?? .null
    }

    static func date(_ value: Date?) throws -> Self {
        guard let value else { return .null }
        let seconds = value.timeIntervalSince1970
        guard seconds.isFinite else { throw invalid("non-finite timestamp") }
        return .real(seconds)
    }
}

func invalid(_ message: String) -> SpaceGuardError {
    .storageError(reason: message)
}

struct SQLRow {
    fileprivate let statement: OpaquePointer

    func integer(_ index: Int32) throws -> Int64 {
        guard let value = try optionalInteger(index) else {
            throw invalid("unexpected NULL integer column \(index)")
        }
        return value
    }

    func optionalInteger(_ index: Int32) throws -> Int64? {
        switch sqlite3_column_type(statement, index) {
        case SQLITE_NULL: return nil
        case SQLITE_INTEGER: return sqlite3_column_int64(statement, index)
        default: throw invalid("unexpected integer column type at \(index)")
        }
    }

    func optionalText(_ index: Int32) throws -> String? {
        let type = sqlite3_column_type(statement, index)
        if type == SQLITE_NULL { return nil }
        guard type == SQLITE_TEXT, let pointer = sqlite3_column_text(statement, index) else {
            throw invalid("unexpected text column type at \(index)")
        }
        let buffer = UnsafeBufferPointer(start: pointer, count: Int(sqlite3_column_bytes(statement, index)))
        guard let string = String(bytes: buffer, encoding: .utf8) else {
            throw invalid("invalid UTF-8 in column \(index)")
        }
        return string
    }

    func text(_ index: Int32) throws -> String {
        guard let value = try optionalText(index) else {
            throw invalid("unexpected NULL text column \(index)")
        }
        return value
    }

    func optionalDate(_ index: Int32) throws -> Date? {
        let type = sqlite3_column_type(statement, index)
        if type == SQLITE_NULL { return nil }
        guard type == SQLITE_FLOAT || type == SQLITE_INTEGER else {
            throw invalid("unexpected timestamp column type at \(index)")
        }
        let seconds = sqlite3_column_double(statement, index)
        guard seconds.isFinite else { throw invalid("non-finite persisted timestamp") }
        return Date(timeIntervalSince1970: seconds)
    }

    func date(_ index: Int32) throws -> Date {
        guard let value = try optionalDate(index) else {
            throw invalid("unexpected NULL timestamp column \(index)")
        }
        return value
    }

    func fileIdentity(_ firstColumn: Int32) throws -> FileIdentity {
        try FileIdentity(
            volumeID: UInt64(bitPattern: integer(firstColumn)),
            fileID: UInt64(bitPattern: integer(firstColumn + 1))
        )
    }
}

/// 仅由 StorageActor 访问；句柄和预编译语句从不跨 actor 传递。
final class SQLiteDatabase {
    static let maximumReadOnlyHistoryBytes: Int64 = 128 * 1024 * 1024
    static let historyCapacityExceeded = invalid("directory history database exceeds its write capacity")

    private var handle: OpaquePointer?
    private var lastErrorCode: Int32?
    private var historyWriterLease: (any Sendable)?
    private let historyWriteLimitBytes: Int64?

    init(
        url: URL, historyWriterLease: (any Sendable)? = nil, historyWriteLimitBytes: Int64? = nil
    ) throws {
        self.historyWriterLease = historyWriterLease
        self.historyWriteLimitBytes = historyWriteLimitBytes
        if let historyWriteLimitBytes {
            guard historyWriterLease != nil, (100...Self.maximumReadOnlyHistoryBytes).contains(historyWriteLimitBytes) else {
                throw invalid("invalid directory history database write capacity")
            }
        }
        guard url.isFileURL, url.path.hasPrefix("/"), !url.hasDirectoryPath,
              !url.path.utf8.contains(0) else {
            throw invalid("storage requires an absolute local database file URL")
        }
        // macOS 的 /var 等目录别名需先解析，只解析父目录，SQLite 仍禁止跟随数据库文件本身的链接。
        guard let resolvedParent = realpath(url.deletingLastPathComponent().path, nil) else {
            throw invalid("cannot resolve SQLite database parent (errno=\(errno))")
        }
        defer { free(resolvedParent) }
        let path = String(cString: resolvedParent) + "/" + url.lastPathComponent
        var pointer: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOFOLLOW
        let code = sqlite3_open_v2(path, &pointer, flags, nil)
        guard code == SQLITE_OK, let pointer else {
            let detail = pointer.map(sqlite3_extended_errcode) ?? code
            if let pointer { sqlite3_close_v2(pointer) }
            throw Self.failure("open", detail)
        }
        handle = pointer
    }

    /// 从已校验且无活动日志的数据库句柄读取有界内存副本。SQLite 永不接触原文件路径。
    init(readOnlyHistoryFrom descriptor: Int32) throws {
        self.historyWriteLimitBytes = nil
        var before = stat()
        guard fstat(descriptor, &before) == 0, before.st_mode & S_IFMT == S_IFREG,
              (100...Self.maximumReadOnlyHistoryBytes).contains(before.st_size),
              let buffer = sqlite3_malloc64(UInt64(before.st_size))?.assumingMemoryBound(to: UInt8.self) else {
            throw invalid("growth history database is unavailable or exceeds its read limit")
        }
        let count = Int(before.st_size)
        var ownsBuffer = true
        defer { if ownsBuffer { sqlite3_free(buffer) } }
        var offset = 0
        while offset < count {
            try Task.checkCancellation()
            let copied = pread(descriptor, buffer.advanced(by: offset), min(count - offset, 1 << 20), off_t(offset))
            if copied < 0 && errno == EINTR { continue }
            guard copied > 0 else { throw invalid("could not copy growth history database") }
            offset += copied
        }
        var after = stat()
        guard fstat(descriptor, &after) == 0,
              after.st_size == before.st_size,
              after.st_mtimespec.tv_sec == before.st_mtimespec.tv_sec,
              after.st_mtimespec.tv_nsec == before.st_mtimespec.tv_nsec,
              after.st_ctimespec.tv_sec == before.st_ctimespec.tv_sec,
              after.st_ctimespec.tv_nsec == before.st_ctimespec.tv_nsec,
              UnsafeBufferPointer(start: buffer, count: 16).elementsEqual("SQLite format 3\0".utf8),
              buffer[18] == buffer[19], buffer[18] == 1 || buffer[18] == 2 else {
            throw invalid("growth history database changed or has an invalid header")
        }

        // SQLite 内存反序列化不支持 WAL：只将独立、已确认无活动日志的副本切到 rollback 文件头。
        // 不触碰原库，亦不对活跃 WAL 选择跳过或回退。
        buffer[18] = 1
        buffer[19] = 1
        var pointer: OpaquePointer?
        let code = sqlite3_open_v2(":memory:", &pointer, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil)
        guard code == SQLITE_OK, let pointer else {
            if let pointer { sqlite3_close_v2(pointer) }
            throw Self.failure("open memory", code)
        }
        ownsBuffer = false // FREEONCLOSE 也负责反序列化失败时释放缓冲区。
        let status = sqlite3_deserialize(
            pointer, "main", buffer, Int64(count), Int64(count),
            UInt32(SQLITE_DESERIALIZE_FREEONCLOSE | SQLITE_DESERIALIZE_READONLY)
        )
        guard status == SQLITE_OK else {
            sqlite3_close_v2(pointer)
            throw Self.failure("deserialize history", status)
        }
        handle = pointer
        try execute("PRAGMA query_only = ON; PRAGMA trusted_schema = OFF; PRAGMA temp_store = MEMORY")
    }

    deinit {
        if let handle { sqlite3_close_v2(handle) }
    }

    func close() throws {
        guard let handle else { return }
        try check(sqlite3_close(handle), "close")
        self.handle = nil
        historyWriterLease = nil
    }

    func enableConnectionOptions() throws {
        let handle = try liveHandle()
        try check(sqlite3_extended_result_codes(handle, 1), "extended_result_codes")
        try check(sqlite3_busy_timeout(handle, 3_000), "busy_timeout")
        try execute("PRAGMA foreign_keys = ON")
        guard try query("PRAGMA foreign_keys", decode: { try $0.integer(0) }).first == 1 else {
            throw invalid("could not enable SQLite foreign keys")
        }
    }

    /// 只重试启动阶段的锁冲突；SQLite 在 journal mode 锁升级时可能跳过 busy handler。
    func retryStartupLocks(_ body: () throws -> Void) throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(3))
        var delay: TimeInterval = 0.005
        while true {
            lastErrorCode = nil
            do {
                try body()
                return
            } catch {
                guard let code = lastErrorCode.map({ $0 & 0xff }),
                      code == SQLITE_BUSY || code == SQLITE_LOCKED,
                      clock.now < deadline else {
                    throw error
                }
                Thread.sleep(forTimeInterval: delay)
                delay = min(delay * 2, 0.05)
            }
        }
    }

    func enableWAL() throws {
        if try journalMode() != "wal" {
            let modes = try query("PRAGMA journal_mode = WAL", decode: { try $0.text(0).lowercased() })
            guard modes.first == "wal" else { throw invalid("SQLite WAL was not enabled") }
        }
    }

    private func journalMode() throws -> String? {
        try query("PRAGMA journal_mode", decode: { try $0.text(0).lowercased() }).first
    }

    func execute(_ sql: String) throws {
        try check(sqlite3_exec(liveHandle(), sql, nil, nil, nil), "execute")
    }

    /// 对私有历史写连接，在同一事务中检查主库在 WAL 回写后的逻辑尺寸。
    /// 先除以页面大小，避免乘法溢出；已释放但仍占用主库空间的页不能减计。
    private func checkHistoryWriteCapacity() throws {
        guard let limit = historyWriteLimitBytes else { return }
        let pageSize = try query("PRAGMA main.page_size", decode: { try $0.integer(0) }).first
        let pageCount = try query("PRAGMA main.page_count", decode: { try $0.integer(0) }).first
        guard let pageSize, pageSize > 0, let pageCount, pageCount >= 0 else {
            throw invalid("directory history database page accounting unavailable")
        }
        guard pageCount <= limit / pageSize else { throw Self.historyCapacityExceeded }
    }

    func transaction<T>(_ body: () throws -> T) throws -> T {
        let handle = try liveHandle()
        try execute("BEGIN IMMEDIATE")
        do {
            try checkHistoryWriteCapacity()
            let result = try body()
            try checkHistoryWriteCapacity()
            try execute("COMMIT")
            return result
        } catch {
            // SQLite 的部分错误已自动回滚；只有事务仍打开时才显式回滚。
            if sqlite3_get_autocommit(handle) == 0 {
                do {
                    try execute("ROLLBACK")
                } catch {
                    // 无法确定连接状态时永久关闭，不能让下一次写入继续使用未结束事务。
                    sqlite3_close_v2(handle)
                    self.handle = nil
                    lastErrorCode = nil
                    throw invalid("SQLite rollback failed; connection closed")
                }
            }
            throw error
        }
    }

    func query<T>(
        _ sql: String, _ values: [SQLValue] = [], decode: (SQLRow) throws -> T
    ) throws -> [T] {
        try withStatement(sql) { statement in
            try bind(values, to: statement)
            var rows: [T] = []
            while true {
                switch sqlite3_step(statement) {
                case SQLITE_ROW: rows.append(try decode(SQLRow(statement: statement)))
                case SQLITE_DONE: return rows
                case let code: throw rememberFailure("step query", code)
                }
            }
        }
    }

    @discardableResult
    func run(_ sql: String, _ values: [SQLValue]) throws -> Int {
        let handle = try liveHandle()
        try withStatement(sql) { statement in
            try bind(values, to: statement)
            try check(sqlite3_step(statement), "step mutation", expected: SQLITE_DONE)
        }
        return Int(sqlite3_changes64(handle))
    }

    func batchInsert<Record>(
        _ sql: String, records: [Record], values: (Record) throws -> [SQLValue]
    ) throws -> [Int64] {
        let handle = try liveHandle()
        return try withStatement(sql) { statement in
            var ids: [Int64] = []
            ids.reserveCapacity(records.count)
            for record in records {
                try bind(values(record), to: statement)
                try check(sqlite3_step(statement), "step batch insert", expected: SQLITE_DONE)
                ids.append(sqlite3_last_insert_rowid(handle))
                try check(sqlite3_reset(statement), "reset statement")
                try check(sqlite3_clear_bindings(statement), "clear bindings")
            }
            return ids
        }
    }

    private func withStatement<T>(_ sql: String, _ body: (OpaquePointer) throws -> T) throws -> T {
        var statement: OpaquePointer?
        let code = try sqlite3_prepare_v2(liveHandle(), sql, -1, &statement, nil)
        defer { if let statement { sqlite3_finalize(statement) } }
        try check(code, "prepare")
        guard let statement else { throw invalid("SQLite prepared an empty statement") }
        return try body(statement)
    }

    private func bind(_ values: [SQLValue], to statement: OpaquePointer) throws {
        guard Int(sqlite3_bind_parameter_count(statement)) == values.count else {
            throw invalid("unexpected SQLite bind parameter count")
        }
        for (offset, value) in values.enumerated() {
            let index = Int32(offset + 1)
            let result: Int32
            switch value {
            case .null:
                result = sqlite3_bind_null(statement, index)
            case let .integer(value):
                result = sqlite3_bind_int64(statement, index, value)
            case let .real(value):
                result = sqlite3_bind_double(statement, index, value)
            case let .text(value):
                guard let length = Int32(exactly: value.utf8.count) else {
                    throw invalid("SQLite text exceeds the supported byte length")
                }
                // SQLITE_TRANSIENT 让 SQLite 在 withCString 离开作用域前复制 UTF-8。
                let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
                result = value.withCString { sqlite3_bind_text(statement, index, $0, length, transient) }
            }
            try check(result, "bind")
        }
    }

    private func liveHandle() throws -> OpaquePointer {
        guard let handle else { throw invalid("SQLite connection is closed") }
        return handle
    }

    private func check(_ code: Int32, _ operation: String, expected: Int32 = SQLITE_OK) throws {
        if code != expected { throw rememberFailure(operation, code) }
    }

    private func rememberFailure(_ operation: String, _ code: Int32) -> SpaceGuardError {
        lastErrorCode = code
        return Self.failure(operation, code)
    }

    private static func failure(_ operation: String, _ code: Int32) -> SpaceGuardError {
        // 保留扩展错误码以供诊断，不将数据库路径或条目文本带入日志错误。
        invalid("SQLite \(operation) failed (result=\(code))")
    }
}
