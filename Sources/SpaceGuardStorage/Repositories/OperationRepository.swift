import Foundation
import SpaceGuardCore

extension FeatureLedger {
    /// 原子登记清单和有序明细。仅记录不可变数据，不能作为执行授权。
    public func storeOperationManifest(_ manifest: OperationManifest) throws {
        guard !manifest.items.isEmpty else { throw invalid("operation manifest has no items") }
        try database.transaction {
            try database.run(
                """
                INSERT INTO Operation (id, created_at, type, status, estimated_freed_bytes)
                VALUES (?, ?, ?, 'pending', ?)
                """,
                [.text(manifest.id.uuidString), .ledgerTime(manifest.createdAt), .text(manifest.operationType.rawValue),
                 .optionalInteger(manifest.estimatedReclaimableBytes)]
            )
            _ = try database.batchInsert(
                """
                INSERT INTO OperationItem (id, operation_id, position, volume_id, file_id, original_path,
                    file_type, size, modified_at, risk_level, rule_id, status)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'pending')
                """, records: Array(manifest.items.enumerated())
            ) { position, item in
                try [.text(item.id.uuidString), .text(manifest.id.uuidString), .integer(Int64(position)),
                     .ledgerBits(item.identity.volumeID), .ledgerBits(item.identity.fileID),
                     .ledgerPath(item.canonicalPath), .text(item.fileType.rawValue), .integer(item.logicalBytes),
                     .ledgerTime(item.modifiedAt), .text(item.riskLevel.rawValue), .ledgerText(item.ruleID)]
            }
        }
    }

    /// 通过一条读语句获取已提交的完整清单和状态，不会混合另一个连接在读取期间的写入。
    public func operation(id: UUID) throws -> StoredOperation? {
        let rows = try database.query(
            """
            SELECT o.created_at, o.type, o.status, o.estimated_freed_bytes, o.actual_freed_bytes,
                i.id, i.volume_id, i.file_id, i.original_path, i.file_type, i.size,
                i.modified_at, i.risk_level, i.rule_id, i.status, i.trash_path, i.error
            FROM Operation AS o JOIN OperationItem AS i ON i.operation_id = o.id
            WHERE o.id = ? ORDER BY i.position
            """, [.text(id.uuidString)]
        ) { row in
            let itemID = try row.ledgerUUID(5)
            return try (
                at: row.ledgerTime(0), type: row.ledgerCode(1, as: OperationType.self),
                status: row.ledgerCode(2, as: OperationStatus.self),
                estimated: row.optionalInteger(3), freed: row.optionalInteger(4),
                item: OperationManifestItem(
                    id: itemID, identity: row.fileIdentity(6), canonicalPath: row.text(8), fileType: row.ledgerCode(9),
                    logicalBytes: row.integer(10), modifiedAt: row.optionalLedgerTime(11), riskLevel: row.ledgerCode(12),
                    ruleID: row.optionalText(13)
                ),
                outcome: OperationItemOutcome(
                    itemID: itemID, status: row.ledgerCode(14), trashPath: row.optionalText(15), error: row.optionalText(16)
                )
            )
        }
        guard let header = rows.first else { return nil }
        return StoredOperation(
            manifest: OperationManifest(
                id: id, createdAt: header.at, operationType: header.type, items: rows.map(\.item),
                estimatedReclaimableBytes: header.estimated
            ),
            status: header.status, actualFreedBytes: header.freed, outcomes: rows.map(\.outcome)
        )
    }

    /// 可分批登记已发生的条目结果；可在最后一批同时关闭操作。任何非法更新都回滚整批。
    /// 结束时须已明确所有条目结果；实测字节未知时保持 nil，不用估算值填充。
    public func recordOperationProgress(
        id: UUID, outcomes: [OperationItemOutcome], finalStatus: OperationStatus? = nil, measuredFreedBytes: Int64? = nil
    ) throws {
        guard finalStatus != .pending, finalStatus != nil || measuredFreedBytes == nil,
              finalStatus != nil || !outcomes.isEmpty else { throw invalid("invalid operation progress") }
        let key = SQLValue.text(id.uuidString)
        try database.transaction {
            let running = try database.query(
                "SELECT 1 FROM Operation WHERE id = ? AND status = 'pending'", [key]
            ) { try $0.integer(0) }
            guard running == [1] else { throw invalid("operation is not pending") }
            for outcome in outcomes {
                guard outcome.status != .pending, outcome.status != .restored,
                      (outcome.status == .completed) == (outcome.trashPath != nil) else {
                    throw invalid("invalid operation item outcome")
                }
                let changed = try database.run(
                    """
                    UPDATE OperationItem SET status = ?, trash_path = ?, error = ?
                    WHERE operation_id = ? AND id = ? AND status = 'pending'
                    """,
                    [.text(outcome.status.rawValue), outcome.trashPath.map { try .ledgerPath($0) } ?? .null,
                     .ledgerText(outcome.error), key, .text(outcome.itemID.uuidString)]
                )
                guard changed == 1 else { throw invalid("operation item is missing or already finalized") }
            }
            if let finalStatus {
                try finalizeOperation(key: key, status: finalStatus, measuredFreedBytes: measuredFreedBytes)
            }
        }
    }

    private func finalizeOperation(key: SQLValue, status: OperationStatus, measuredFreedBytes: Int64?) throws {
        let rows = try database.query(
            """
            SELECT count(*), count(CASE WHEN status = 'completed' THEN 1 END),
                count(CASE WHEN status = 'pending' THEN 1 END)
            FROM OperationItem WHERE operation_id = ?
            """,
            [key]
        ) { try (total: $0.integer(0), completed: $0.integer(1), pending: $0.integer(2)) }
        guard let counts = rows.first, counts.total > 0, counts.pending == 0 else {
            throw invalid("cannot finalize operation with incomplete outcomes")
        }
        // 汇总不得比条目的实测结果更乐观。取消前已完成部分条目也按部分完成记账。
        let consistent = switch status {
        case .completed: counts.completed == counts.total
        case .partiallyCompleted: counts.completed > 0 && counts.completed < counts.total
        case .cancelled, .failed: counts.completed == 0 && (measuredFreedBytes ?? 0) == 0
        case .pending: false
        }
        guard consistent else { throw invalid("operation status conflicts with recorded outcomes") }
        try database.run(
            "UPDATE Operation SET status = ?, actual_freed_bytes = ? WHERE id = ?",
            [.text(status.rawValue), .optionalInteger(measuredFreedBytes), key]
        )
    }

    /// 登记调用者已经完成的还原，仅更新明细状态并保留原废纸篓路径作为审计证据。
    public func recordRestoredOperationItem(operationID: UUID, itemID: UUID) throws {
        let count = try database.run(
            """
            UPDATE OperationItem SET status = 'restored'
            WHERE operation_id = ? AND id = ? AND status = 'completed' AND trash_path IS NOT NULL
                AND EXISTS (SELECT 1 FROM Operation WHERE id = OperationItem.operation_id AND status <> 'pending')
            """,
            [.text(operationID.uuidString), .text(itemID.uuidString)]
        )
        guard count == 1 else { throw invalid("no restorable operation item to record") }
    }

    /// 通过单条读语句按创建时间倒序批量加载最近事务及其明细（绝不跨连接撕裂读）。
    public func recentOperations(limit: Int = 50) throws -> [StoredOperation] {
        try Self.readRecentOperations(from: database, limit: limit)
    }

    /// 供同模块账本读取与只读冷读共用的最近事务查询实现；冷读可开启孤儿主表行核验。
    static func readRecentOperations(
        from database: SQLiteDatabase,
        limit: Int,
        verifyNoOrphanOperations: Bool = false
    ) throws -> [StoredOperation] {
        guard limit > 0 else { throw invalid("recentOperations limit must be positive") }

        let expectedIDs: [UUID]?
        if verifyNoOrphanOperations {
            expectedIDs = try database.query(
                "SELECT id FROM Operation ORDER BY created_at DESC, rowid DESC LIMIT ?",
                [.integer(Int64(limit))]
            ) { try $0.ledgerUUID(0) }
        } else {
            expectedIDs = nil
        }

        let rows = try database.query(
            """
            SELECT o.id, o.created_at, o.type, o.status, o.estimated_freed_bytes, o.actual_freed_bytes,
                i.id, i.volume_id, i.file_id, i.original_path, i.file_type, i.size,
                i.modified_at, i.risk_level, i.rule_id, i.status, i.trash_path, i.error
            FROM (
                SELECT id, created_at, type, status, estimated_freed_bytes, actual_freed_bytes, rowid
                FROM Operation
                ORDER BY created_at DESC, rowid DESC
                LIMIT ?
            ) AS o
            JOIN OperationItem AS i ON i.operation_id = o.id
            ORDER BY o.created_at DESC, o.rowid DESC, i.position ASC
            """,
            [.integer(Int64(limit))]
        ) { row in
            let opID = try row.ledgerUUID(0)
            let itemID = try row.ledgerUUID(6)
            return try (
                opID: opID,
                at: row.ledgerTime(1),
                type: row.ledgerCode(2, as: OperationType.self),
                status: row.ledgerCode(3, as: OperationStatus.self),
                estimated: row.optionalInteger(4),
                freed: row.optionalInteger(5),
                item: OperationManifestItem(
                    id: itemID,
                    identity: row.fileIdentity(7),
                    canonicalPath: row.text(9),
                    fileType: row.ledgerCode(10),
                    logicalBytes: row.integer(11),
                    modifiedAt: row.optionalLedgerTime(12),
                    riskLevel: row.ledgerCode(13),
                    ruleID: row.optionalText(14)
                ),
                outcome: OperationItemOutcome(
                    itemID: itemID,
                    status: row.ledgerCode(15),
                    trashPath: row.optionalText(16),
                    error: row.optionalText(17)
                )
            )
        }

        var orderedIDs: [UUID] = []
        var groupedRows: [UUID: [ (
            opID: UUID,
            at: Date,
            type: OperationType,
            status: OperationStatus,
            estimated: Int64?,
            freed: Int64?,
            item: OperationManifestItem,
            outcome: OperationItemOutcome
        ) ]] = [:]

        for row in rows {
            if groupedRows[row.opID] == nil {
                orderedIDs.append(row.opID)
                groupedRows[row.opID] = [row]
            } else {
                groupedRows[row.opID]?.append(row)
            }
        }

        if let expectedIDs, orderedIDs != expectedIDs {
            throw invalid("operation ledger contains orphan operations")
        }

        return orderedIDs.compactMap { opID in
            guard let group = groupedRows[opID], let header = group.first else { return nil }
            return StoredOperation(
                manifest: OperationManifest(
                    id: opID,
                    createdAt: header.at,
                    operationType: header.type,
                    items: group.map(\.item),
                    estimatedReclaimableBytes: header.estimated
                ),
                status: header.status,
                actualFreedBytes: header.freed,
                outcomes: group.map(\.outcome)
            )
        }
    }
}
