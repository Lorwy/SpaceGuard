import Foundation
import SpaceGuardCore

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
