import Foundation
import SpaceGuardCore

extension FeatureLedger {
    /// 兼容只提供身份的调用：不虚构观测时间，也不能覆盖已带时点的观测。
    @discardableResult
    public func recordAppIdentity(_ app: AppIdentity) throws -> Int64 {
        try database.transaction {
            try storeAppObservation(AppIdentityObservation(identity: app, observedAt: nil))
        }
    }

    private func storeAppObservation(_ incoming: AppIdentityObservation) throws -> Int64 {
        let app = incoming.identity
        let key: [SQLValue] = [
            .ledgerBits(app.installation.volumeID), .ledgerBits(app.installation.fileID), try .ledgerText(app.bundleID)
        ]
        let time = try SQLValue.ledgerTime(incoming.observedAt)
        let previous = try storedAppObservations(
            where: "volume_id = ? AND file_id = ? AND bundle_id = ?", values: key
        ).first
        var conflicted = incoming.isConflicted
        if let previous, let observedAt = previous.observation.observedAt {
            guard let next = incoming.observedAt, next >= observedAt else {
                return previous.id
            }
            if next == observedAt {
                if previous.observation.isConflicted { return previous.id }
                conflicted = conflicted || previous.observation.identity != app
            }
        }

        let written = conflicted ? incoming.conservativeIdentity : app
        let rows = try database.query(
            """
            INSERT INTO AppIdentity (volume_id, file_id, bundle_id, team_id, app_name, version,
                signature_state, identity_observed_at, identity_conflicted)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(volume_id, file_id, bundle_id) DO UPDATE SET
                team_id = excluded.team_id, app_name = excluded.app_name, version = excluded.version,
                signature_state = excluded.signature_state, identity_observed_at = excluded.identity_observed_at,
                identity_conflicted = excluded.identity_conflicted
            RETURNING id
            """,
            key + [.ledgerText(written.teamID), .ledgerText(written.name), .ledgerText(written.version),
                   .text(written.signatureState.rawValue), time, .ledgerFlag(conflicted)]
        ) { try $0.integer(0) }
        guard let id = rows.first else { throw invalid("app identity row was not recorded") }
        return id
    }

    /// 获取指定 Bundle ID 的已存安装副本；不会查询系统中实际已安装的应用。
    public func appIdentities(bundleID: String, limit: Int = 100) throws -> [(id: Int64, app: AppIdentity)] {
        guard (1...10_000).contains(limit) else { throw invalid("invalid ledger query limit") }
        return try storedAppObservations(
            where: "bundle_id = ? ORDER BY id LIMIT ?", values: [.ledgerText(bundleID), .integer(Int64(limit))]
        ).map { ($0.id, $0.observation.identity) }
    }

    /// 两个固定查询入口共享解码；条件由内部常量提供，不接受用户输入。
    private func storedAppObservations(
        where clause: String, values: [SQLValue]
    ) throws -> [(id: Int64, observation: AppIdentityObservation)] {
        try database.query(
            """
            SELECT id, volume_id, file_id, bundle_id, team_id, app_name, version, signature_state,
                   identity_observed_at, identity_conflicted
            FROM AppIdentity WHERE \(clause)
            """, values
        ) { row in
            let identity = try AppIdentity(
                installation: row.fileIdentity(1), bundleID: row.text(3), teamID: row.optionalText(4),
                name: row.text(5), version: row.optionalText(6), signatureState: row.ledgerCode(7)
            )
            return try (row.integer(0), AppIdentityObservation(
                identity: identity, observedAt: row.optionalLedgerTime(8), isConflicted: row.integer(9) != 0
            ))
        }
    }

    /// 获取锁后才比较观测时点；身份和独立保留历史的归属边共享一个 SQLite 事务。
    package func recordOwnershipSnapshot(
        apps: [AppIdentityObservation], makeEdges: @Sendable ([Int64]) -> [OwnershipEdge]
    ) throws -> [Int64] {
        try database.transaction {
            let appIDs = try apps.map { try storeAppObservation($0) }
            try insertOwnershipEdges(makeEdges(appIDs))
            return appIDs
        }
    }

    /// 将一组归属证据原子写入；迟到的证据不能覆盖较新的置信度或最后确认时间。
    public func recordOwnershipEdges(_ edges: [OwnershipEdge]) throws {
        try database.transaction {
            try insertOwnershipEdges(edges)
        }
    }

    /// 调用方须已开启事务，不能在快照批次中再嵌套事务。
    private func insertOwnershipEdges(_ edges: [OwnershipEdge]) throws {
        guard !edges.isEmpty else { return }
        _ = try database.batchInsert(
            """
            INSERT INTO OwnershipEdge
                (file_node_id, app_identity_id, evidence_type, confidence, first_seen_at, last_verified_at)
            VALUES (?, ?, ?, ?, ?, ?)
            ON CONFLICT(file_node_id, app_identity_id, evidence_type) DO UPDATE SET
                confidence = CASE WHEN excluded.last_verified_at >= OwnershipEdge.last_verified_at
                    THEN excluded.confidence ELSE OwnershipEdge.confidence END,
                first_seen_at = MIN(excluded.first_seen_at, OwnershipEdge.first_seen_at),
                last_verified_at = MAX(excluded.last_verified_at, OwnershipEdge.last_verified_at)
            """,
            records: edges
        ) { edge in
            guard (0...1).contains(edge.confidence) else { throw invalid("invalid ownership confidence") }
            return try [.integer(edge.fileNodeID), .integer(edge.appIdentityID), .text(edge.evidence.rawValue),
                        .ledgerBits(edge.confidence == 0 ? 0 : edge.confidence.bitPattern),
                        .ledgerTime(edge.firstSeenAt), .ledgerTime(edge.lastVerifiedAt)]
        }
    }

    /// 读取指定节点的归属证据。证据仅作上层判断输入。
    public func ownershipEdges(fileNodeID: Int64, limit: Int = 1_000) throws -> [OwnershipEdge] {
        guard (1...10_000).contains(limit) else { throw invalid("invalid ledger query limit") }
        return try database.query(
            """
            SELECT file_node_id, app_identity_id, evidence_type, confidence, first_seen_at, last_verified_at
            FROM OwnershipEdge WHERE file_node_id = ? ORDER BY app_identity_id, evidence_type LIMIT ?
            """,
            [.integer(fileNodeID), .integer(Int64(limit))]
        ) { row in
            try OwnershipEdge(
                fileNodeID: row.integer(0), appIdentityID: row.integer(1), evidence: row.ledgerCode(2),
                confidence: Double(bitPattern: UInt64(bitPattern: row.integer(3))),
                firstSeenAt: row.ledgerTime(4), lastVerifiedAt: row.ledgerTime(5)
            )
        }
    }
}
