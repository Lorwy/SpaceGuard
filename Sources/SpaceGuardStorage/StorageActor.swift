import Foundation
import SpaceGuardCore

/// 完整目录覆盖仅由本次生产扫描显式提供；默认无证明，不历史回填。
package struct ScanSnapshotCoverage: Sendable {
    package let volumeUUID: UUID
    package let rootIdentity: FileIdentity
    /// 普通文件按物理身份去重后的已分配块量；不代表 APFS 共享块去重或可释放量。
    package let rootAllocatedBytes: Int64
    package let minimumAllocatedBytes: Int64
    package let directoryCount: Int

    package init(
        volumeUUID: UUID, rootIdentity: FileIdentity, rootAllocatedBytes: Int64,
        minimumAllocatedBytes: Int64, directoryCount: Int
    ) {
        self.volumeUUID = volumeUUID
        self.rootIdentity = rootIdentity
        self.rootAllocatedBytes = rootAllocatedBytes
        self.minimumAllocatedBytes = minimumAllocatedBytes
        self.directoryCount = directoryCount
    }
}

/// 同一扫描内独立于体积过滤门槛的目录存在观测。
package struct ScanSnapshotDirectory: Sendable {
    package let path: String
    package let identity: FileIdentity
}

/// 完整、未裁剪的已提交扫描观察批次，不是文件系统的原子快照。
/// 某个目录未达阈值时仍可有存在证明，但其大小未知。
package struct ScanSnapshotBatch: Sendable {
    package let scan: Scan
    package let coverage: ScanSnapshotCoverage
    package let directories: [ScanSnapshotDirectory]
    package let snapshots: [DirectorySnapshot]

    /// 路径逐字节匹配；设备号重分配、换卷/根或比较口径不同均保持未知。
    package func hasSameComparisonScope(as previous: ScanSnapshotBatch) -> Bool {
        coverage.volumeUUID == previous.coverage.volumeUUID
            && coverage.rootIdentity == previous.coverage.rootIdentity
            && coverage.minimumAllocatedBytes == previous.coverage.minimumAllocatedBytes
            && scan.rootPath.utf8.elementsEqual(previous.scan.rootPath.utf8)
    }
}

/// 查到扫描却不能提供完整对比证据时，仍返回该扫描，杜绝回退至更旧的完整记录。
package enum ScanSnapshotBatchRead: Sendable {
    case noScan
    case unverified(Scan)
    case incomplete(Scan)
    case overLimit(Scan)
    case complete(ScanSnapshotBatch)
}

/// 历史不可比较的原因不同于有效比较得到的零增长。
package enum ScanSnapshotBaselineUnavailable: Sendable, Equatable {
    case noAttemptAtCutoff
    case noVerifiedComparableScope
    case retentionOrCoverageLost
    case priorAttemptLimit
    case proofAttemptLimit
    case batchMemberLimit
}

/// 当前与历史端点来自同一数据库读快照，调用方不得自行拿旧完整扫描替代当前。
package enum ScanSnapshotHistoryRead: Sendable {
    case currentUnavailable(ScanSnapshotBatchRead)
    case baselineUnavailable(current: ScanSnapshotBatch, reason: ScanSnapshotBaselineUnavailable)
    case comparison(current: ScanSnapshotBatch, baseline: ScanSnapshotBatch, actualSpan: TimeInterval)
}

/// 本地磁盘索引的单连接所有者。SQLite 操作和事务在 actor 内连续执行，
/// 不通过 await 交出未提交的事务，也不遍历、不修改被索引的文件。
public actor StorageActor {
    private struct HistoryAttempt: Equatable {
        let rootBytes: [UInt8]
        let volumeUUID: UUID
        let startedAt: Date
        let finishedAt: Date
    }

    private let database: SQLiteDatabase
    // 页面提交失败后可能在同一连接补写失败标记；容量拒绝不能由该标记覆盖旧历史。
    private var capacityRejectedAttempt: HistoryAttempt?

    /// 使用明确指定的本地磁盘数据库；调用者管理其父目录。
    public init(databaseURL: URL) throws {
        let database = try SQLiteDatabase(url: databaseURL)
        try StorageSchema.prepare(database)
        self.database = database
    }

    /// 只供私有增长历史写库使用；借据必须与 SQLite 连接同寿命。
    package init(
        databaseURL: URL, historyWriterLease: any Sendable, historyWriteLimitBytes: Int64? = nil
    ) throws {
        let database = try SQLiteDatabase(
            url: databaseURL, historyWriterLease: historyWriterLease,
            historyWriteLimitBytes: historyWriteLimitBytes ?? SQLiteDatabase.maximumReadOnlyHistoryBytes
        )
        try StorageSchema.prepare(database)
        self.database = database
    }

    /// 使用独立只读内存副本；不迁移历史版本，也不创建磁盘数据库或日志。
    package init(readOnlyHistoryFrom descriptor: Int32) throws {
        let database = try SQLiteDatabase(readOnlyHistoryFrom: descriptor)
        let version = try database.query("PRAGMA user_version", decode: { try $0.integer(0) }).first
        guard version == StorageSchema.currentVersion else {
            throw invalid("unsupported read-only growth history schema")
        }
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
        try database.query(Self.selectScan + " WHERE id = ?", [.integer(id)], decode: Self.decodeScan).first
    }

    /// 同一事务更新扫描终态、目录覆盖证明和快照。无覆盖证明时仍可写兼容快照，但不可用于判断缺失。
    package func finishScanWithSnapshots(
        id: Int64, status: ScanStatus, finishedAt: Date, inaccessibleCount: Int64,
        snapshots: [DirectorySnapshot], coverage: ScanSnapshotCoverage?
    ) throws {
        try database.transaction {
            try writeScanWithSnapshots(
                id: id, status: status, finishedAt: finishedAt, inaccessibleCount: inaccessibleCount,
                snapshots: snapshots, coverage: coverage
            )
        }
    }

    /// 显式目录采集已完成取证；事务只索引本次目录，不流式保存普通文件。
    package func saveSelectedHistory(
        rootPath: String, startedAt: Date, finishedAt: Date, coverage: ScanSnapshotCoverage,
        directories: [FileNode], snapshots: [DirectorySnapshot]
    ) throws -> Int64 {
        guard !directories.isEmpty, directories.count <= 8_192, directories.count == coverage.directoryCount,
              snapshots.count <= directories.count else { throw invalid("selected history directory budget is invalid") }
        let attempt = HistoryAttempt(
            rootBytes: Array(rootPath.utf8), volumeUUID: coverage.volumeUUID, startedAt: startedAt, finishedAt: finishedAt
        )
        do {
            let id = try database.transaction {
                try Task.checkCancellation()
                let scanID = try beginScan(rootPath: rootPath, volumeUUID: coverage.volumeUUID, startedAt: startedAt)
                try insertSelectedHistoryDirectories(directories, rootPath: rootPath, scanID: scanID)
                try writeScanWithSnapshots(
                    id: scanID, status: .completed, finishedAt: finishedAt, inaccessibleCount: 0,
                    snapshots: snapshots, coverage: coverage
                )
                return scanID
            }
            if capacityRejectedAttempt == attempt { capacityRejectedAttempt = nil }
            return id
        } catch let error as SpaceGuardError where error == SQLiteDatabase.historyCapacityExceeded {
            capacityRejectedAttempt = attempt
            throw error
        }
    }

    /// 已明确保存、同根仍能核实，但扫描不可用：只写失败尝试，不伪装成功数据。
    package func recordSelectedHistoryFailure(
        rootPath: String, volumeUUID: UUID, startedAt: Date, finishedAt: Date
    ) throws {
        let attempt = HistoryAttempt(
            rootBytes: Array(rootPath.utf8), volumeUUID: volumeUUID, startedAt: startedAt, finishedAt: finishedAt
        )
        guard attempt != capacityRejectedAttempt else { throw SQLiteDatabase.historyCapacityExceeded }
        try database.transaction {
            let scanID = try beginScan(rootPath: rootPath, volumeUUID: volumeUUID, startedAt: startedAt)
            try finishScan(id: scanID, status: .failed, finishedAt: finishedAt, inaccessibleCount: 0)
        }
    }

    /// 按扫描分配顺序读取原始根路径的最新一次尝试，不因失败/运行/深度截断而回退。
    package func latestSnapshotBatch(rootPath: String, limit: Int = 10_000) throws -> ScanSnapshotBatchRead {
        try Self.requirePath(rootPath)
        try Self.requireSnapshotLimit(limit)
        return try readSnapshotTransaction { try readLatestSnapshotBatch(rootPath: rootPath, limit: limit) }
    }

    /// 读取指定批次，适合可信历史时间窗口的调用者；不凭邻近时间或全局快照补齐缺失。
    package func snapshotBatch(scanID: Int64, limit: Int = 10_000) throws -> ScanSnapshotBatchRead {
        try Self.requireSnapshotLimit(limit)
        return try readSnapshotTransaction {
            guard let scan = try scan(id: scanID) else { return .noScan }
            return try readSnapshotBatch(scan: scan, limit: limit)
        }
    }

    /// 按最新已认证扫描的完成时间，定位指定秒数之前最近的可比较、仍保留的历史批次。
    /// 不查询/修改磁盘文件。若超出有界搜索，返回上限而不是猜测日期或报告无历史。
    package func snapshotHistory(
        rootPath: String, windowSeconds: TimeInterval, memberLimit: Int = 10_000,
        priorAttemptLimit: Int = 4_096, proofAttemptLimit: Int = 4
    ) throws -> ScanSnapshotHistoryRead {
        try Self.requirePath(rootPath)
        guard windowSeconds.isFinite, windowSeconds > 0, windowSeconds <= 30 * 86_400,
              (1...20_000).contains(memberLimit), (1...16_384).contains(priorAttemptLimit),
              (1...8).contains(proofAttemptLimit) else {
            throw invalid("snapshot history window or read limit is out of range")
        }
        return try readSnapshotTransaction {
            let latest = try readLatestSnapshotBatch(rootPath: rootPath, limit: memberLimit)
            guard case let .complete(current) = latest else { return .currentUnavailable(latest) }
            return try readSnapshotHistory(
                current: current, windowSeconds: windowSeconds, memberLimit: memberLimit,
                priorAttemptLimit: priorAttemptLimit, proofAttemptLimit: proofAttemptLimit
            )
        }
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

    /// 在一个事务内保存一组未绑定扫描的兼容目录聚合值。
    public func appendSnapshots(_ snapshots: [DirectorySnapshot]) throws {
        try database.transaction { try insertSnapshots(snapshots, scanID: nil) }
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

    private func writeScanWithSnapshots(
        id: Int64, status: ScanStatus, finishedAt: Date, inaccessibleCount: Int64,
        snapshots: [DirectorySnapshot], coverage: ScanSnapshotCoverage?
    ) throws {
        if status == .completed { try Task.checkCancellation() }
        guard status == .completed || (snapshots.isEmpty && coverage == nil) else {
            throw invalid("only completed scans can publish snapshots")
        }
        if let coverage {
            guard inaccessibleCount == 0, let scan = try scan(id: id), scan.status == .running,
                  scan.volumeUUID == coverage.volumeUUID else {
                throw invalid("snapshot coverage requires an active scan on the same verified volume")
            }
            try insertSnapshotCoverage(coverage, scan: scan, snapshotCount: snapshots.count)
        }
        try insertSnapshots(snapshots, scanID: coverage == nil ? nil : id)
        if let coverage, try !snapshotRowsMatchCoverage(id: id, coverage: coverage, capturedAt: finishedAt) {
            throw invalid("snapshots do not match the recorded scan and observed directories")
        }
        try finishScan(id: id, status: status, finishedAt: finishedAt, inaccessibleCount: inaccessibleCount)
        if status == .completed { try Task.checkCancellation() }
    }

    private func insertSelectedHistoryDirectories(_ directories: [FileNode], rootPath: String, scanID: Int64) throws {
        // 按原始字节排序，父目录总在其子目录之前。以同一扫描内的精确父路径关联，不复用遗留行号。
        let ordered = directories.sorted { $0.path.utf8.lexicographicallyPrecedes($1.path.utf8) }
        _ = try database.batchInsert(
            """
            INSERT INTO FileNode (
                scan_id, volume_id, file_id, parent_id, name, path, file_type, logical_size, allocated_size,
                first_seen_at, last_seen_at, flags, permission_state
            ) VALUES (
                ?, ?, ?, (SELECT id FROM FileNode WHERE scan_id = ? AND path = ? COLLATE BINARY),
                ?, ?, 'directory', ?, ?, ?, ?, ?, 'accessible'
            )
            """,
            records: ordered
        ) { node in
            try Task.checkCancellation()
            try Self.requirePath(node.path)
            guard node.fileType == .directory, node.permissionState == .accessible, !node.name.utf8.contains(0) else {
                throw invalid("selected history accepts only observed accessible directories")
            }
            let parent: SQLValue
            if node.path.utf8.elementsEqual(rootPath.utf8) {
                parent = .null
            } else if let separator = node.path.utf8.lastIndex(of: UInt8(ascii: "/")) {
                parent = .text(String(decoding: node.path.utf8[..<separator], as: UTF8.self))
            } else {
                throw invalid("selected history requires a literal directory parent")
            }
            return try [.integer(scanID)] + Self.identityValues(node.identity) + [
                .integer(scanID), parent, .text(node.name), .text(node.path), .integer(node.size.logicalBytes),
                .integer(node.size.allocatedBytes), .date(node.timestamps.firstSeenAt), .date(node.lastSeenAt),
                .integer(Int64(bitPattern: node.flags))
            ]
        }
    }

    private func insertSnapshots(_ snapshots: [DirectorySnapshot], scanID: Int64?) throws {
        guard !snapshots.isEmpty else { return }
        _ = try database.batchInsert(
            """
            INSERT INTO DirectorySnapshot (volume_id, file_id, path, captured_at, allocated_size, file_count, scan_id)
            VALUES (?, ?, ?, ?, ?, ?, ?)
            """,
            records: snapshots
        ) { snapshot in
            try Self.requirePath(snapshot.path)
            return try Self.identityValues(snapshot.identity) + [
                .text(snapshot.path), .date(snapshot.capturedAt), .integer(snapshot.allocatedBytes),
                .integer(snapshot.fileCount), .optionalInteger(scanID)
            ]
        }
    }

    private func insertSnapshotCoverage(_ coverage: ScanSnapshotCoverage, scan: Scan, snapshotCount: Int) throws {
        guard coverage.rootIdentity.volumeID != 0, coverage.rootIdentity.fileID != 0,
              coverage.minimumAllocatedBytes > 0 || coverage.directoryCount == snapshotCount,
              try directoryRowsMatchCoverage(scan: scan, coverage: coverage) else {
            throw invalid("complete coverage does not match the recorded directory set")
        }
        try database.run(
            """
            INSERT INTO ScanSnapshotBatch
                (scan_id, root_volume_id, root_file_id, root_allocated_bytes, minimum_allocated_bytes,
                 directory_count, snapshot_count)
            VALUES (?, ?, ?, ?, ?, ?, ?)
            """,
            [.integer(scan.id)] + Self.identityValues(coverage.rootIdentity) + [
                .integer(coverage.rootAllocatedBytes), .integer(coverage.minimumAllocatedBytes),
                .integer(Int64(coverage.directoryCount)), .integer(Int64(snapshotCount))
            ]
        )
    }

    private func directoryRowsMatchCoverage(scan: Scan, coverage: ScanSnapshotCoverage) throws -> Bool {
        let prefix = scan.rootPath == "/" ? "/" : scan.rootPath + "/"
        let facts = try database.query(
            """
            SELECT COUNT(*), COUNT(DISTINCT file_id),
                   COALESCE(SUM(CASE WHEN path = ? COLLATE BINARY AND parent_id IS NULL AND file_id = ? THEN 1 ELSE 0 END), 0),
                   COALESCE(SUM(CASE WHEN volume_id <> ? OR file_id = 0 OR permission_state <> 'accessible'
                      OR (parent_id IS NULL AND path <> ? COLLATE BINARY)
                      OR (parent_id IS NOT NULL AND instr(CAST(path AS BLOB), CAST(? AS BLOB)) <> 1)
                      THEN 1 ELSE 0 END), 0)
            FROM FileNode WHERE scan_id = ? AND file_type = 'directory'
            """,
            [
                .text(scan.rootPath), .integer(Int64(bitPattern: coverage.rootIdentity.fileID)),
                .integer(Int64(bitPattern: coverage.rootIdentity.volumeID)), .text(scan.rootPath),
                .text(prefix), .integer(scan.id)
            ],
            decode: { try [$0.integer(0), $0.integer(1), $0.integer(2), $0.integer(3)] }
        ).first
        let count = Int64(coverage.directoryCount)
        return count > 0 && facts == [count, count, 1, 0]
    }

    private func snapshotRowsMatchCoverage(id: Int64, coverage: ScanSnapshotCoverage, capturedAt: Date) throws -> Bool {
        let mismatch = try database.query(
            """
            SELECT 1 FROM DirectorySnapshot AS snapshot WHERE snapshot.scan_id = ?
              AND (snapshot.allocated_size < ? OR snapshot.allocated_size > ? OR snapshot.captured_at <> ?
                   OR NOT EXISTS (
                      SELECT 1 FROM FileNode AS node
                      WHERE node.scan_id = snapshot.scan_id AND node.path = snapshot.path COLLATE BINARY
                        AND node.volume_id = snapshot.volume_id AND node.file_id = snapshot.file_id
                        AND node.file_type = 'directory'
                   ))
              LIMIT 1
            """,
            try [
                .integer(id), .integer(coverage.minimumAllocatedBytes), .integer(coverage.rootAllocatedBytes),
                .date(capturedAt)
            ],
            decode: { try $0.integer(0) }
        ).first
        guard mismatch == nil else { return false }
        let rootBytes = try database.query(
            """
            SELECT allocated_size FROM DirectorySnapshot
            WHERE scan_id = ? AND volume_id = ? AND file_id = ?
            """,
            [.integer(id)] + Self.identityValues(coverage.rootIdentity),
            decode: { try $0.integer(0) }
        )
        return coverage.rootAllocatedBytes < coverage.minimumAllocatedBytes ? rootBytes.isEmpty
            : rootBytes == [coverage.rootAllocatedBytes]
    }

    private func readSnapshotTransaction<T>(_ read: () throws -> T) throws -> T {
        // WAL 读快照不会抢写锁；所有查询检查同一个版本，正常结束也无任何变更待提交。
        try database.execute("BEGIN DEFERRED")
        let result = Result { try read() }
        do {
            try database.execute("ROLLBACK")
        } catch {
            try? database.close()
            throw invalid("snapshot read transaction could not be released; connection closed")
        }
        return try result.get()
    }

    private func readLatestSnapshotBatch(rootPath: String, limit: Int) throws -> ScanSnapshotBatchRead {
        guard let latest = try database.query(
            Self.selectScan + " WHERE root_path = ? COLLATE BINARY ORDER BY id DESC LIMIT 1",
            [.text(rootPath)], decode: Self.decodeScan
        ).first else { return .noScan }
        return try readSnapshotBatch(scan: latest, limit: limit)
    }

    private struct HistoricalAttempt {
        let scanID: Int64
        let finishedAt: Date?
        let scopeVerified: Bool
    }

    private func readSnapshotHistory(
        current: ScanSnapshotBatch, windowSeconds: TimeInterval, memberLimit: Int,
        priorAttemptLimit: Int, proofAttemptLimit: Int
    ) throws -> ScanSnapshotHistoryRead {
        guard let currentDate = current.scan.finishedAt else { return .currentUnavailable(.unverified(current.scan)) }
        let cutoff = currentDate.addingTimeInterval(-windowSeconds)
        let attempts = try historicalAttempts(before: current, limit: priorAttemptLimit + 1)
        guard attempts.count <= priorAttemptLimit else {
            // 扫描启动顺序不代表完成时间；未观察的更旧 ID 仍可能有更合适的时间。
            return .baselineUnavailable(current: current, reason: .priorAttemptLimit)
        }
        let atCutoff = attempts.compactMap { attempt -> (scanID: Int64, date: Date, scopeVerified: Bool)? in
            guard let date = attempt.finishedAt, date <= cutoff,
                  currentDate.timeIntervalSince(date).isFinite,
                  currentDate.timeIntervalSince(date) >= windowSeconds else { return nil }
            return (attempt.scanID, date, attempt.scopeVerified)
        }
        guard !atCutoff.isEmpty else { return .baselineUnavailable(current: current, reason: .noAttemptAtCutoff) }
        let candidates = atCutoff.filter(\.scopeVerified).sorted { lhs, rhs in
            lhs.date == rhs.date ? lhs.scanID > rhs.scanID : lhs.date > rhs.date
        }
        guard !candidates.isEmpty else {
            return .baselineUnavailable(current: current, reason: .noVerifiedComparableScope)
        }
        for candidate in candidates.prefix(proofAttemptLimit) {
            guard let scan = try scan(id: candidate.scanID) else {
                throw invalid("historical scan disappeared from the read snapshot")
            }
            switch try readSnapshotBatch(scan: scan, limit: memberLimit) {
            case let .complete(baseline) where current.hasSameComparisonScope(as: baseline):
                return .comparison(
                    current: current, baseline: baseline, actualSpan: currentDate.timeIntervalSince(candidate.date)
                )
            case .overLimit:
                // 该端点可能仍有效，只是读不全；不能静默跳到更旧端点并称其最近。
                return .baselineUnavailable(current: current, reason: .batchMemberLimit)
            default:
                continue
            }
        }
        let reason: ScanSnapshotBaselineUnavailable =
            candidates.count > proofAttemptLimit ? .proofAttemptLimit : .retentionOrCoverageLost
        return .baselineUnavailable(current: current, reason: reason)
    }

    private func historicalAttempts(before current: ScanSnapshotBatch, limit: Int) throws -> [HistoricalAttempt] {
        // 先用 v5 的原路径/ID 索引有界读取，再检查头部。目录与快照不参与候选枚举。
        try database.query(
            """
            WITH prior AS MATERIALIZED (
                SELECT id, finished_at, volume_uuid, status, inaccessible_count
                FROM Scan WHERE root_path = ? COLLATE BINARY AND id < ?
                ORDER BY id DESC LIMIT ?
            )
            SELECT prior.id, prior.finished_at,
                   CASE WHEN prior.status = 'completed' AND prior.inaccessible_count = 0 AND prior.volume_uuid = ?
                     AND batch.root_volume_id = ? AND batch.root_file_id = ? AND batch.minimum_allocated_bytes = ?
                     THEN 1 ELSE 0 END
            FROM prior LEFT JOIN ScanSnapshotBatch AS batch ON batch.scan_id = prior.id
            """,
            [
                .text(current.scan.rootPath), .integer(current.scan.id), .integer(Int64(limit)),
                .text(current.coverage.volumeUUID.uuidString)
            ] + Self.identityValues(current.coverage.rootIdentity) + [.integer(current.coverage.minimumAllocatedBytes)]
        ) { row in
            try HistoricalAttempt(scanID: row.integer(0), finishedAt: row.optionalDate(1), scopeVerified: row.integer(2) == 1)
        }
    }

    private func readSnapshotBatch(scan: Scan, limit: Int) throws -> ScanSnapshotBatchRead {
        guard scan.status == .completed, scan.inaccessibleCount == 0,
              let volume = scan.volumeUUID, let capturedAt = scan.finishedAt else { return .unverified(scan) }
        let header = try database.query(
            """
            SELECT root_volume_id, root_file_id, root_allocated_bytes, minimum_allocated_bytes, directory_count, snapshot_count
            FROM ScanSnapshotBatch WHERE scan_id = ?
            """,
            [.integer(scan.id)]
        ) { row in
            try (
                ScanSnapshotCoverage(
                    volumeUUID: volume, rootIdentity: row.fileIdentity(0), rootAllocatedBytes: row.integer(2),
                    minimumAllocatedBytes: row.integer(3), directoryCount: Int(row.integer(4))
                ),
                Int(row.integer(5))
            )
        }.first
        guard let (coverage, expectedSnapshotCount) = header else { return .unverified(scan) }
        guard max(coverage.directoryCount, expectedSnapshotCount) <= limit else { return .overLimit(scan) }

        let args: [SQLValue] = [.integer(scan.id), .integer(Int64(limit + 1))]
        let snapshots = try database.query(
            """
            SELECT volume_id, file_id, path, captured_at, allocated_size, file_count
            FROM DirectorySnapshot WHERE scan_id = ? ORDER BY path LIMIT ?
            """,
            args
        ) { row in
            try DirectorySnapshot(
                identity: row.fileIdentity(0), path: row.text(2), capturedAt: row.date(3),
                allocatedBytes: row.integer(4), fileCount: row.integer(5)
            )
        }
        guard snapshots.count == expectedSnapshotCount else { return .incomplete(scan) }
        let directories = try database.query(
            """
            SELECT volume_id, file_id, path FROM FileNode
            WHERE scan_id = ? AND file_type = 'directory' ORDER BY path LIMIT ?
            """,
            args
        ) { row in
            try ScanSnapshotDirectory(path: row.text(2), identity: row.fileIdentity(0))
        }
        // 先核对有界行数，再运行结构验证，避免不可信旧计数触发无界整批验证。
        guard directories.count == coverage.directoryCount,
              try directoryRowsMatchCoverage(scan: scan, coverage: coverage),
              try snapshotRowsMatchCoverage(id: scan.id, coverage: coverage, capturedAt: capturedAt) else {
            return .incomplete(scan)
        }
        return .complete(ScanSnapshotBatch(scan: scan, coverage: coverage, directories: directories, snapshots: snapshots))
    }

    private static let selectScan =
        "SELECT id, root_path, volume_uuid, started_at, finished_at, inaccessible_count, status FROM Scan"

    private static func decodeScan(_ row: SQLRow) throws -> Scan {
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
    }

    private static func requireSnapshotLimit(_ limit: Int) throws {
        guard (1...100_000).contains(limit) else { throw invalid("snapshot batch read limit is out of range") }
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
