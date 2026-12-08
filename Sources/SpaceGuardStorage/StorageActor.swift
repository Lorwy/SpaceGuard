import Foundation
import SpaceGuardCore

/// 本地磁盘索引的单连接所有者。SQLite 操作和事务在 actor 内连续执行，
/// 不通过 await 交出未提交的事务，也不遍历、不修改被索引的文件。
public actor StorageActor {
    private let database: SQLiteDatabase

    /// 使用明确指定的本地磁盘数据库；调用者管理其父目录。
    public init(databaseURL: URL) throws {
        let database = try SQLiteDatabase(url: databaseURL)
        try StorageSchema.prepare(database)
        self.database = database
    }

    /// 关闭自己的连接，不删除数据库或快照；重复调用没有副作用。
    public func close() throws {
        try database.close()
    }

    /// 创建一条进行中的扫描记录。
    @discardableResult
    public func beginScan(rootPath: String, volumeUUID: UUID? = nil, startedAt: Date = Date()) throws -> Int64 {
        try Self.requirePath(rootPath)
        let ids = try database.batchInsert(
            "INSERT INTO Scan (root_path, volume_uuid, started_at, status) VALUES (?, ?, ?, 'running')",
            records: [rootPath]
        ) { path in
            try [.text(path), volumeUUID.map { .text($0.uuidString) } ?? .null, .date(startedAt)]
        }
        guard let id = ids.first else { throw invalid("scan row was not inserted") }
        return id
    }

    /// 以指定终态结束一条进行中的扫描，不允许覆盖已经完成的扫描。
    public func finishScan(
        id: Int64, status: ScanStatus, finishedAt: Date = Date(), inaccessibleCount: Int64
    ) throws {
        guard status != .running else { throw invalid("scan requires a terminal status") }
        let changed = try database.run(
            "UPDATE Scan SET status = ?, finished_at = ?, inaccessible_count = ? WHERE id = ? AND status = 'running'",
            [.text(status.rawValue), .date(finishedAt), .integer(inaccessibleCount), .integer(id)]
        )
        guard changed == 1 else { throw invalid("scan does not exist or is already finished") }
    }

    /// 查询一条扫描及其权限缺口。
    public func scan(id: Int64) throws -> Scan? {
        try database.query(
            "SELECT id, root_path, volume_uuid, started_at, finished_at, inaccessible_count, status FROM Scan WHERE id = ?",
            [.integer(id)]
        ) { row in
            guard let status = try ScanStatus(rawValue: row.text(6)) else {
                throw invalid("invalid stored scan status")
            }
            var volumeUUID: UUID?
            if let text = try row.optionalText(2) {
                guard let decoded = UUID(uuidString: text) else { throw invalid("invalid stored volume UUID") }
                volumeUUID = decoded
            }
            return try Scan(
                id: row.integer(0), rootPath: row.text(1), volumeUUID: volumeUUID,
                startedAt: row.date(3), finishedAt: row.optionalDate(4),
                inaccessibleCount: row.integer(5), status: status
            )
        }.first
    }

    /// 全批成功才提交；返回与传入顺序一致的全局节点行号。
    @discardableResult
    public func appendFileNodes(_ nodes: [FileNode], scanID: Int64) throws -> [Int64] {
        try database.transaction {
            let running = try database.query(
                "SELECT 1 FROM Scan WHERE id = ? AND status = 'running'", [.integer(scanID)],
                decode: { try $0.integer(0) }
            ).first
            guard running == 1 else { throw invalid("file nodes require an active scan") }
            return try database.batchInsert(Self.insertNode, records: nodes) { node in
                try Self.requirePath(node.path)
                guard !node.name.utf8.contains(0), node.size.actualFreedBytes == nil else {
                    throw invalid("invalid file name or deletion-only size metric")
                }
                return try [
                    .integer(scanID), .integer(Int64(bitPattern: node.identity.volumeID)),
                    .integer(Int64(bitPattern: node.identity.fileID)), .optionalInteger(node.parentID),
                    .text(node.name), .text(node.path), .text(node.fileType.rawValue),
                    .integer(node.size.logicalBytes), .integer(node.size.allocatedBytes),
                    .optionalInteger(node.size.estimatedReclaimableBytes),
                    .date(node.timestamps.createdAt), .date(node.timestamps.modifiedAt),
                    .date(node.timestamps.accessedAt), .date(node.timestamps.firstSeenAt),
                    .date(node.lastSeenAt), .integer(Int64(bitPattern: node.flags)),
                    .text(node.permissionState.rawValue)
                ]
            }
        }
    }

    /// 查询一个父节点的子节点；用上一页的末尾行号继续读取。nil 父节点仅匹配根条目。
    public func fileNodes(
        scanID: Int64, parentID: Int64? = nil, afterID: Int64 = 0, limit: Int = 1_000
    ) throws -> [IndexedFileNode] {
        try Self.requireLimit(limit)
        return try database.query(
            Self.selectNodes,
            [.integer(scanID), .optionalInteger(parentID), .integer(afterID), .integer(Int64(limit))],
            decode: Self.decodeNode
        )
    }

    /// 在一个事务内保存一组目录聚合值。
    public func appendSnapshots(_ snapshots: [DirectorySnapshot]) throws {
        try database.transaction {
            _ = try database.batchInsert(
                """
                INSERT INTO DirectorySnapshot (volume_id, file_id, path, captured_at, allocated_size, file_count)
                VALUES (?, ?, ?, ?, ?, ?)
                """,
                records: snapshots
            ) { snapshot in
                try Self.requirePath(snapshot.path)
                return try Self.identityValues(snapshot.identity) + [
                    .text(snapshot.path), .date(snapshot.capturedAt),
                    .integer(snapshot.allocatedBytes), .integer(snapshot.fileCount)
                ]
            }
        }
    }

    /// 按目录身份取最新的快照，路径变化不打断历史。
    public func snapshots(for identity: FileIdentity, limit: Int = 1_000) throws -> [DirectorySnapshot] {
        try Self.requireLimit(limit)
        return try database.query(
            """
            SELECT path, captured_at, allocated_size, file_count FROM DirectorySnapshot
            WHERE volume_id = ? AND file_id = ? ORDER BY captured_at DESC, id DESC LIMIT ?
            """,
            Self.identityValues(identity) + [.integer(Int64(limit))]
        ) { row in
            try DirectorySnapshot(
                identity: identity, path: row.text(0), capturedAt: row.date(1),
                allocatedBytes: row.integer(2), fileCount: row.integer(3)
            )
        }
    }

    /// 仅压缩指定目录在 cutoff 之前的历史，留其中最新的 keep 条；
    /// 较新的快照和其他目录不动，SQLite 可复用释放的页，不强制重写数据库。
    @discardableResult
    public func compactSnapshots(
        for identity: FileIdentity, before cutoff: Date, keepingLatest keep: Int
    ) throws -> Int {
        guard keep > 0 else { throw invalid("snapshot compaction must retain at least one row") }
        return try database.run(
            """
            DELETE FROM DirectorySnapshot WHERE id IN (
                SELECT id FROM DirectorySnapshot WHERE volume_id = ? AND file_id = ? AND captured_at < ?
                ORDER BY captured_at DESC, id DESC LIMIT -1 OFFSET ?
            )
            """,
            Self.identityValues(identity) + [.date(cutoff), .integer(Int64(keep))]
        )
    }

    /// 仅清空指定目录的快照表记录，不删除扫描、文件节点或任何本地文件。
    @discardableResult
    public func clearSnapshots(for identity: FileIdentity) throws -> Int {
        try database.run(
            "DELETE FROM DirectorySnapshot WHERE volume_id = ? AND file_id = ?", Self.identityValues(identity)
        )
    }

    private static func requirePath(_ path: String) throws {
        guard path.hasPrefix("/"), !path.utf8.contains(0) else {
            throw invalid("storage requires an absolute path without NUL bytes")
        }
    }

    private static func requireLimit(_ limit: Int) throws {
        guard (1...10_000).contains(limit) else { throw invalid("storage page size is out of range") }
    }

    private static func identityValues(_ identity: FileIdentity) -> [SQLValue] {
        // SQLite INTEGER 是 Int64；位重解释能完整保留 UInt64 高位，不使用 REAL 或溢出截断。
        [.integer(Int64(bitPattern: identity.volumeID)), .integer(Int64(bitPattern: identity.fileID))]
    }

    private static let insertNode = """
        INSERT INTO FileNode (
            scan_id, volume_id, file_id, parent_id, name, path, file_type, logical_size,
            allocated_size, estimated_reclaimable_size, created_at, modified_at, accessed_at,
            first_seen_at, last_seen_at, flags, permission_state
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        """

    private static let selectNodes = """
        SELECT id, scan_id, volume_id, file_id, parent_id, name, path, file_type, logical_size, allocated_size,
               estimated_reclaimable_size, created_at, modified_at, accessed_at, first_seen_at, last_seen_at,
               flags, permission_state FROM FileNode
        WHERE scan_id = ? AND parent_id IS ? AND id > ? ORDER BY id LIMIT ?
        """

    private static func decodeNode(_ row: SQLRow) throws -> IndexedFileNode {
        guard let type = try FileEntryType(rawValue: row.text(7)),
              let permission = try PermissionState(rawValue: row.text(17)) else {
            throw invalid("invalid stored file type or permission state")
        }
        return try IndexedFileNode(
            id: row.integer(0), scanID: row.integer(1),
            node: FileNode(
                parentID: row.optionalInteger(4), name: row.text(5), path: row.text(6),
                identity: row.fileIdentity(2), fileType: type,
                size: SizeMetrics(
                    logicalBytes: row.integer(8), allocatedBytes: row.integer(9),
                    estimatedReclaimableBytes: row.optionalInteger(10)
                ),
                timestamps: TimestampSet(
                    createdAt: row.optionalDate(11), modifiedAt: row.optionalDate(12),
                    accessedAt: row.optionalDate(13), firstSeenAt: row.date(14)
                ),
                lastSeenAt: row.date(15), flags: UInt64(bitPattern: row.integer(16)), permissionState: permission
            )
        )
    }
}
