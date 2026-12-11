import Foundation
import SpaceGuardCore

/// 账本连接与扫描连接复用同一磁盘 WAL 和迁移骨架。单次账本事务不跨 actor，
/// 对扫描 actor 和账本 actor 发出的两次调用不构成一个事务。
public actor FeatureLedger {
    let database: SQLiteDatabase

    public init(databaseURL: URL) throws {
        let connection = try SQLiteDatabase(url: databaseURL)
        try StorageSchema.prepare(connection)
        database = connection
    }

    /// 仅从已锚定的只读文件描述符反序列化内存只读账本，不创建任何 sidecar、锁或迁移写入。
    package init(readOnlyLedgerFrom descriptor: Int32) throws {
        let connection = try SQLiteDatabase(readOnlyHistoryFrom: descriptor)
        let version = try connection.query("PRAGMA user_version", decode: { try $0.integer(0) }).first
        guard version == StorageSchema.currentVersion else {
            throw invalid("unsupported read-only feature ledger schema")
        }
        database = connection
    }

    public func close() throws {
        try database.close()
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
