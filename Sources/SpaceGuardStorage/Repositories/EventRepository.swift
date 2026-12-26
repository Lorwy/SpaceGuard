import Foundation
import SpaceGuardCore

/// Radar 原始观测编号和净增长事实；此入口不接受写入者或进程归因。
public struct RadarBurstObservation: Sendable {
    public let id: UUID
    public let path: String
    public let observedAt: Date
    public let windowStartedAt: Date
    public let deltaBytes: Int64

    public init(id: UUID, path: String, observedAt: Date, windowStartedAt: Date, deltaBytes: Int64) {
        self.id = id
        self.path = path
        self.observedAt = observedAt
        self.windowStartedAt = windowStartedAt
        self.deltaBytes = deltaBytes
    }
}

/// 保留原始观测编号和一般账本查询所用的同一条 FileEvent 行。
public struct StoredRadarBurstObservation: Equatable, Sendable {
    public let observationID: UUID
    public let entry: StoredFileEvent
}

extension FeatureLedger {
    /// 将文件系统变化和突发观察按批次入库；不主动读取目标路径或采集进程。
    @discardableResult
    public func appendFileEvents(_ events: [FileEvent]) throws -> [Int64] {
        try database.transaction {
            try database.batchInsert(
                """
                INSERT INTO FileEvent (kind, event_id, volume_id, path, observed_at, resolution_state,
                    delta_bytes, window_started_at, process_pid, process_name, parent_chain)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """, records: events, values: Self.encodeFileEvent
            )
        }
    }

    /// 写入同卷日志的一批突增事实。卷号和日志 UUID 必须由调用方先核实并在重试时保留原值。
    /// 每项可独立重试，返回原行号；同编号的范围或事实冲突时整批不写，不确认 Radar 待办或推进游标。
    @discardableResult
    public func recordRadarBursts(
        _ observations: [RadarBurstObservation], journalID: UUID, volumeID: UInt64
    ) throws -> [Int64] {
        try Task.checkCancellation()
        guard volumeID != 0, journalID.uuidString != "00000000-0000-0000-0000-000000000000" else {
            throw invalid("radar burst requires a known volume log")
        }
        let records = try EncodedRadarBurst.encode(observations)
        let journal = SQLValue.text(journalID.uuidString)
        let volume = Int64(bitPattern: volumeID)
        return try database.transaction {
            let ids = try records.map { record in
                try Task.checkCancellation()
                return try recordRadarBurst(record, journal: journal, volume: volume)
            }
            try Task.checkCancellation()
            return ids
        }
    }

    private func recordRadarBurst(
        _ record: EncodedRadarBurst, journal: SQLValue, volume: Int64
    ) throws -> Int64 {
        let key = SQLValue.text(record.id.uuidString)
        let inserted = try database.query(
            """
            INSERT INTO FileEvent (kind, volume_id, path, observed_at, delta_bytes, window_started_at,
                radar_burst_id, radar_burst_journal_id)
            VALUES ('burstWrite', ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(radar_burst_id) WHERE radar_burst_id IS NOT NULL DO NOTHING
            RETURNING id
            """,
            [.integer(volume), .text(record.path), .integer(record.observedAt), .integer(record.deltaBytes),
             .integer(record.windowStartedAt), key, journal], decode: { try $0.integer(0) }
        )
        if let id = inserted.first { return id }
        // 只解决具有相同稳定编号的冲突；按真实字节和原始观测值核对，不借旧值覆盖。
        let existing = try database.query(
            """
            SELECT id, path, observed_at, delta_bytes, window_started_at
            FROM FileEvent WHERE radar_burst_id = ? AND radar_burst_journal_id = ? AND volume_id = ?
                AND kind = 'burstWrite' AND process_pid IS NULL
            """,
            [key, journal, .integer(volume)]
        ) { row in
            guard try record.matches(row) else { throw invalid("radar burst conflicts with original observation") }
            return try row.integer(0)
        }
        guard let id = existing.first else { throw invalid("radar burst conflicts with original observation") }
        return id
    }

    /// 按卷日志 UUID 读取有明确来源的突增。设备号重用不混入不同日志世代，旧未知来源不回填。
    public func radarBurstEvents(
        journalID: UUID, from: Date, before: Date, limit: Int = 1_000
    ) throws -> [StoredRadarBurstObservation] {
        guard from < before, (1...10_000).contains(limit) else {
            throw invalid("invalid radar burst query window or limit")
        }
        return try database.query(
            """
            SELECT id, radar_burst_id, volume_id, path, observed_at, delta_bytes, window_started_at
            FROM FileEvent WHERE radar_burst_journal_id = ? AND observed_at >= ? AND observed_at < ?
            ORDER BY observed_at DESC, id DESC LIMIT ?
            """,
            [.text(journalID.uuidString), .ledgerTime(from), .ledgerTime(before), .integer(Int64(limit))]
        ) { row in
            let event = try FileEvent(
                volumeID: UInt64(bitPattern: row.integer(2)), path: row.text(3), observedAt: row.ledgerTime(4),
                detail: .burstWrite(deltaBytes: row.integer(5), windowStartedAt: row.ledgerTime(6), process: nil)
            )
            return try StoredRadarBurstObservation(
                observationID: row.ledgerUUID(1), entry: StoredFileEvent(id: row.integer(0), event: event)
            )
        }
    }

    /// 原子写入已由调用者验证的日志世代及有序变化。重试须沿用同一收据 ID 和原始批次，
    /// 返回原行号；新收据与已有事件重叠时整批拒绝。此收据不是游标、范围或日志完整性证明。
    /// 每批 1–1024 项、每路径最多 4096 UTF-8 字节，合计最多 128 KiB 路径字节。
    @discardableResult
    public func recordFileEventReplay(
        receiptID: UUID, journalID: UUID, volumeID: UInt64, changes: [FileEvent]
    ) throws -> [Int64] {
        let records = try ReplayChange.encode(changes, for: volumeID)
        let receipt = SQLValue.text(receiptID.uuidString)
        let journal = SQLValue.text(journalID.uuidString)
        let volume = SQLValue.ledgerBits(volumeID)
        return try database.transaction {
            if let existing = try replayReceiptRows(
                receipt, journalID: journalID, volumeID: volumeID, matching: records
            ) {
                return existing
            }
            try database.run(
                "INSERT INTO FileEventReplayReceipt (id, journal_id, volume_id, event_count) VALUES (?, ?, ?, ?)",
                [receipt, journal, volume, .integer(Int64(records.count))]
            )
            return try records.enumerated().map { index, record in
                // 仅捕获同日志事件冲突；其他约束错误必须使事务失败。
                let ids = try database.query(
                    """
                    INSERT INTO FileEvent (kind, event_id, volume_id, path, observed_at, resolution_state,
                        replay_receipt_id, replay_journal_id, replay_position, replay_initial_resolution)
                    VALUES ('change', ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    ON CONFLICT(replay_journal_id, event_id, path COLLATE BINARY)
                        WHERE replay_journal_id IS NOT NULL DO NOTHING
                    RETURNING id
                    """,
                    [.integer(record.eventID), volume, .text(record.path), .integer(record.observedAt),
                     .text(record.initialResolution), receipt, journal, .integer(Int64(index)),
                     .text(record.initialResolution)],
                    decode: { try $0.integer(0) }
                )
                guard let id = ids.first else { throw invalid("replayed change overlaps a recorded identity") }
                return id
            }
        }
    }

    private func replayReceiptRows(
        _ receipt: SQLValue, journalID: UUID, volumeID: UInt64, matching records: [ReplayChange]
    ) throws -> [Int64]? {
        let header = try database.query(
            "SELECT journal_id, volume_id, event_count FROM FileEventReplayReceipt WHERE id = ?", [receipt]
        ) { row in
            try (row.ledgerUUID(0), UInt64(bitPattern: row.integer(1)), row.integer(2))
        }.first
        guard let (storedJournal, storedVolume, count) = header else { return nil }
        guard storedJournal == journalID, storedVolume == volumeID, count == Int64(records.count) else {
            throw invalid("replay receipt conflicts with original batch")
        }
        // 核对原始事实而非当前解析状态；解析可以在第一次提交后独立变化。
        var index = 0
        let ids = try database.query(
            """
            SELECT id, replay_position, event_id, path, observed_at, replay_initial_resolution
            FROM FileEvent
            WHERE replay_receipt_id = ? AND replay_journal_id = ? AND volume_id = ? ORDER BY replay_position
            """,
            [receipt, .text(journalID.uuidString), .ledgerBits(volumeID)]
        ) { row in
            guard records.indices.contains(index), try row.integer(1) == Int64(index),
                  try records[index].matches(row) else {
                throw invalid("replay receipt conflicts with original batch")
            }
            index += 1
            return try row.integer(0)
        }
        guard ids.count == records.count else { throw invalid("replay receipt has missing change rows") }
        return ids
    }

    /// 半开观察时间窗口 [from, before)，按观察时间和行号倒序，不跨卷合并。
    public func fileEvents(
        volumeID: UInt64, from: Date, before: Date, kind: FileEventKind? = nil, limit: Int = 1_000
    ) throws -> [StoredFileEvent] {
        guard from < before, (1...10_000).contains(limit) else { throw invalid("invalid event query window or limit") }
        let filter = kind == nil ? "" : "AND kind = ?"
        var values = try [SQLValue.ledgerBits(volumeID), .ledgerTime(from), .ledgerTime(before)]
        if let kind { values.append(.text(kind.rawValue)) }
        values.append(.integer(Int64(limit)))
        return try database.query(
            """
            SELECT id, kind, event_id, path, observed_at, resolution_state, delta_bytes,
                window_started_at, process_pid, process_name, parent_chain
            FROM FileEvent WHERE volume_id = ? AND observed_at >= ? AND observed_at < ? \(filter)
            ORDER BY observed_at DESC, id DESC LIMIT ?
            """, values
        ) { row in
            let kind: FileEventKind = try row.ledgerCode(1)
            let detail: FileEvent.Detail
            switch kind {
            case .change:
                detail = try .change(eventID: UInt64(bitPattern: row.integer(2)), resolution: row.ledgerCode(5))
            case .burstWrite:
                detail = try .burstWrite(
                    deltaBytes: row.integer(6), windowStartedAt: row.ledgerTime(7), process: Self.decodeProcess(row)
                )
            }
            return try StoredFileEvent(id: row.integer(0), event: FileEvent(
                volumeID: volumeID, path: row.text(3), observedAt: row.ledgerTime(4), detail: detail
            ))
        }
    }

    /// 更新指定变化的解析状态，不会错写同时间或同路径的突发观察。
    public func updateFileEventResolution(id: Int64, to state: FileEventResolution) throws {
        let changed = try database.run(
            "UPDATE FileEvent SET resolution_state = ? WHERE id = ? AND kind = 'change'",
            [.text(state.rawValue), .integer(id)]
        )
        guard changed == 1 else { throw invalid("no stored change for resolution update") }
    }

    private static func encodeFileEvent(_ event: FileEvent) throws -> [SQLValue] {
        let location = try [
            SQLValue.ledgerBits(event.volumeID), .ledgerPath(event.path), .ledgerTime(event.observedAt)
        ]
        switch event.detail {
        case let .change(eventID, resolution):
            return [.text(FileEventKind.change.rawValue), .ledgerBits(eventID)] + location
                + [.text(resolution.rawValue), .null, .null, .null, .null, .null]
        case let .burstWrite(bytes, start, process):
            var ancestorJSON: String?
            if let ancestors = process?.parentChain {
                guard ancestors.count <= 256, ancestors.allSatisfy({ $0.pid > 0 }) else {
                    throw invalid("invalid recorded process ancestry")
                }
                do {
                    ancestorJSON = try String(decoding: JSONEncoder().encode(ancestors), as: UTF8.self)
                } catch {
                    throw invalid("could not encode recorded process ancestry")
                }
            }
            return try [.text(FileEventKind.burstWrite.rawValue), .null] + location
                + [.null, .integer(bytes), .ledgerTime(start), .optionalInteger(process.map { Int64($0.pid) }),
                   .ledgerText(process?.name), .ledgerText(ancestorJSON)]
        }
    }

    private static func decodeProcess(_ row: SQLRow) throws -> WritingProcess? {
        guard let rawPID = try row.optionalInteger(8) else { return nil }
        guard let pid = Int32(exactly: rawPID), pid > 0 else { throw invalid("invalid recorded process ID") }
        var chain: [WritingProcess.Ancestor]?
        if let data = try row.optionalText(10) {
            do {
                chain = try JSONDecoder().decode([WritingProcess.Ancestor].self, from: Data(data.utf8))
            } catch {
                throw invalid("invalid recorded process ancestry")
            }
        }
        return try WritingProcess(pid: pid, name: row.optionalText(9), parentChain: chain)
    }
}

private struct ReplayChange {
    let eventID: Int64
    let path: String
    let observedAt: Int64
    let initialResolution: String

    static func encode(_ changes: [FileEvent], for volumeID: UInt64) throws -> [Self] {
        guard (1...1024).contains(changes.count) else { throw invalid("invalid replay batch size") }
        var remainingBytes = 128 * 1024
        return try changes.map { event in
            let bytes = event.path.utf8.count
            guard bytes <= 4_096, bytes <= remainingBytes, event.volumeID == volumeID,
                  case let .change(eventID, resolution) = event.detail,
                  case let .text(path) = try SQLValue.ledgerPath(event.path),
                  case let .integer(time) = try SQLValue.ledgerTime(event.observedAt) else {
                throw invalid("invalid replay change or batch path budget")
            }
            remainingBytes -= bytes
            return Self(
                eventID: Int64(bitPattern: eventID), path: path, observedAt: time,
                initialResolution: resolution.rawValue
            )
        }
    }

    func matches(_ row: SQLRow) throws -> Bool {
        // Swift String 相等会折叠规范等价字符；与 SQLite BINARY 一致按原 UTF-8 核对。
        try eventID == row.integer(2) && path.utf8.elementsEqual(row.text(3).utf8)
            && observedAt == row.integer(4) && initialResolution == row.text(5)
    }
}

private struct EncodedRadarBurst {
    let id: UUID
    let path: String
    let observedAt: Int64
    let deltaBytes: Int64
    let windowStartedAt: Int64

    static func encode(_ observations: [RadarBurstObservation]) throws -> [Self] {
        guard (1...128).contains(observations.count) else { throw invalid("invalid radar burst batch size") }
        var seen: Set<UUID> = []
        var remainingBytes = 128 * 1024
        return try observations.map { observation in
            guard seen.insert(observation.id).inserted else { throw invalid("duplicate radar burst ID in batch") }
            let bytes = observation.path.utf8.count
            guard bytes <= 4_096, bytes <= remainingBytes, observation.deltaBytes > 0,
                  observation.windowStartedAt < observation.observedAt,
                  case let .text(path) = try SQLValue.ledgerPath(observation.path),
                  case let .integer(observedAt) = try SQLValue.ledgerTime(observation.observedAt),
                  case let .integer(startedAt) = try SQLValue.ledgerTime(observation.windowStartedAt) else {
                throw invalid("invalid radar burst observation or batch path budget")
            }
            remainingBytes -= bytes
            return Self(id: observation.id, path: path, observedAt: observedAt, deltaBytes: observation.deltaBytes,
                        windowStartedAt: startedAt)
        }
    }

    func matches(_ row: SQLRow) throws -> Bool {
        try path.utf8.elementsEqual(row.text(1).utf8) && observedAt == row.integer(2)
            && deltaBytes == row.integer(3) && windowStartedAt == row.integer(4)
    }
}
