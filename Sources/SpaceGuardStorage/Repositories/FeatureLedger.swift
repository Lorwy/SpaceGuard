import Darwin
import Foundation
import os
import SpaceGuardCore

private final class LedgerInodeRegistry: @unchecked Sendable {
    static let shared = LedgerInodeRegistry()

    private struct Entry {
        var writerCount: Int = 0
        var readerCount: Int = 0
    }

    private let lock = OSAllocatedUnfairLock<[FileIdentity: Entry]>(initialState: [:])

    func acquireWriter(for identity: FileIdentity) -> Bool {
        lock.withLock { entries in
            var entry = entries[identity] ?? Entry()
            guard entry.readerCount == 0 else {
                return false
            }
            entry.writerCount += 1
            entries[identity] = entry
            return true
        }
    }

    func releaseWriter(for identity: FileIdentity) {
        lock.withLock { entries in
            guard var entry = entries[identity] else { return }
            entry.writerCount = max(0, entry.writerCount - 1)
            if entry.writerCount == 0 && entry.readerCount == 0 {
                entries.removeValue(forKey: identity)
            } else {
                entries[identity] = entry
            }
        }
    }

    func acquireReadOnlyIfIdle(for identity: FileIdentity) -> Bool {
        lock.withLock { entries in
            var entry = entries[identity] ?? Entry()
            guard entry.writerCount == 0 else {
                return false
            }
            entry.readerCount += 1
            entries[identity] = entry
            return true
        }
    }

    func releaseReader(for identity: FileIdentity) {
        lock.withLock { entries in
            guard var entry = entries[identity] else { return }
            entry.readerCount = max(0, entry.readerCount - 1)
            if entry.writerCount == 0 && entry.readerCount == 0 {
                entries.removeValue(forKey: identity)
            } else {
                entries[identity] = entry
            }
        }
    }
}

package final class LedgerReadOnlyLease: @unchecked Sendable {
    private let identity: FileIdentity

    fileprivate init(identity: FileIdentity) {
        self.identity = identity
    }

    deinit {
        LedgerInodeRegistry.shared.releaseReader(for: identity)
    }
}

/// 账本连接与扫描连接复用同一磁盘 WAL 和迁移骨架。单次账本事务不跨 actor，
/// 对扫描 actor 和账本 actor 发出的两次调用不构成一个事务。
public actor FeatureLedger {
    let database: SQLiteDatabase
    private var trackedWriterIdentity: FileIdentity?

    public init(databaseURL: URL) throws {
        var preStat = stat()
        let existedBeforeOpen = (Darwin.lstat(databaseURL.path, &preStat) == 0)
        if existedBeforeOpen, (preStat.st_mode & S_IFMT) == S_IFREG {
            let preIdentity = FileIdentity(
                volumeID: UInt64(UInt32(bitPattern: preStat.st_dev)),
                fileID: UInt64(preStat.st_ino)
            )
            // 仅在只读租约未持有时允许打开读写连接，避免破坏内存快照读门禁
            guard LedgerInodeRegistry.shared.acquireWriter(for: preIdentity) else {
                throw invalid("feature ledger file is currently locked by an active read-only audit")
            }
            do {
                let connection = try SQLiteDatabase(url: databaseURL)
                try StorageSchema.prepare(connection)
                database = connection
                trackedWriterIdentity = preIdentity
                return
            } catch {
                LedgerInodeRegistry.shared.releaseWriter(for: preIdentity)
                throw error
            }
        }

        let connection = try SQLiteDatabase(url: databaseURL)
        try StorageSchema.prepare(connection)
        database = connection

        var postStat = stat()
        if Darwin.lstat(databaseURL.path, &postStat) == 0, (postStat.st_mode & S_IFMT) == S_IFREG {
            let postIdentity = FileIdentity(
                volumeID: UInt64(UInt32(bitPattern: postStat.st_dev)),
                fileID: UInt64(postStat.st_ino)
            )
            guard LedgerInodeRegistry.shared.acquireWriter(for: postIdentity) else {
                try? database.close()
                throw invalid("feature ledger file is currently locked by an active read-only audit")
            }
            trackedWriterIdentity = postIdentity
        }
    }

    /// 仅从已锚定的只读文件描述符反序列化内存只读账本，不创建任何 sidecar、锁或迁移写入。
    package init(readOnlyLedgerFrom descriptor: Int32) throws {
        let connection = try SQLiteDatabase(readOnlyHistoryFrom: descriptor)
        let version = try connection.query("PRAGMA user_version", decode: { try $0.integer(0) }).first
        guard version == StorageSchema.currentVersion else {
            throw invalid("unsupported read-only feature ledger schema")
        }
        database = connection
        trackedWriterIdentity = nil
    }

    /// 在打开文件描述符前申请同进程只读租约；若存在任何本进程活跃 `FeatureLedger` 连接则返回 `nil`。
    package static func acquireReadOnlyLeaseIfIdle(for identity: FileIdentity) -> LedgerReadOnlyLease? {
        guard LedgerInodeRegistry.shared.acquireReadOnlyIfIdle(for: identity) else {
            return nil
        }
        return LedgerReadOnlyLease(identity: identity)
    }

    deinit {
        if let identity = trackedWriterIdentity {
            LedgerInodeRegistry.shared.releaseWriter(for: identity)
        }
    }

    public func close() throws {
        try database.close()
        if let identity = trackedWriterIdentity {
            trackedWriterIdentity = nil
            LedgerInodeRegistry.shared.releaseWriter(for: identity)
        }
    }
}

// 这些编解码帮助方法不向其他模块暴露 SQLite 句柄。
extension SQLValue {
    static func ledgerText(_ value: String?) throws -> Self {
        guard let value else { return .null }
        guard !value.isEmpty, !value.utf8.contains(0) else { throw invalid("invalid ledger text") }
        return .text(value)
    }

    static func ledgerPath(_ value: String) throws -> Self {
        guard value.hasPrefix("/") else { throw invalid("ledger path must be absolute") }
        return try ledgerText(value)
    }

    static func ledgerTime(_ value: Date?) throws -> Self {
        guard let value else { return .null }
        let seconds = value.timeIntervalSinceReferenceDate
        guard seconds.isFinite else { throw invalid("non-finite ledger timestamp") }
        // 正值直接使用位模式；负值反转低 63 位，令 SQLite INTEGER 的顺序等同时间顺序。
        // 归一化正负零。使用 Date 自身参考纪元，不经 Unix 纪元转换损失相邻时间精度。
        let bits = Int64(bitPattern: seconds.bitPattern)
        return .integer(seconds == 0 ? 0 : (bits < 0 ? bits ^ Int64.max : bits))
    }

    static func ledgerBits(_ value: UInt64) -> Self { .integer(Int64(bitPattern: value)) }
    static func ledgerFlag(_ value: Bool) -> Self { .integer(value ? 1 : 0) }
}

extension SQLRow {
    func ledgerCode<T: RawRepresentable>(_ column: Int32, as: T.Type = T.self) throws -> T
        where T.RawValue == String {
        guard let result = try T(rawValue: text(column)) else { throw invalid("unknown ledger code at \(column)") }
        return result
    }

    func optionalLedgerTime(_ index: Int32) throws -> Date? {
        guard let ordered = try optionalInteger(index) else { return nil }
        let bits = ordered < 0 ? ordered ^ Int64.max : ordered
        let seconds = Double(bitPattern: UInt64(bitPattern: bits))
        guard seconds.isFinite else { throw invalid("invalid persisted ledger timestamp") }
        return Date(timeIntervalSinceReferenceDate: seconds)
    }

    func ledgerTime(_ index: Int32) throws -> Date {
        guard let time = try optionalLedgerTime(index) else { throw invalid("unexpected NULL ledger timestamp") }
        return time
    }

    func ledgerUUID(_ column: Int32) throws -> UUID {
        guard let id = try UUID(uuidString: text(column)) else { throw invalid("invalid ledger ID") }
        return id
    }
}
