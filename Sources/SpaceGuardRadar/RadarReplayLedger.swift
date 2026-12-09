import CryptoKit
import Foundation
import SpaceGuardStorage

/// 仅供明确发起的暂存交接使用。生产监听入口不启动这条交接路径。
protocol RadarReplayLedgerWriting: Sendable {
    func recordFileEventReplay(
        receiptID: UUID, journalID: UUID, volumeID: UInt64, changes: [FileEvent]
    ) async throws -> [Int64]
}

extension FeatureLedger: RadarReplayLedgerWriting {}

struct RadarReplayLedgerReceipt: Equatable, Sendable {
    let id: UUID
    let rowIDs: [Int64]
}

struct RadarReplayLedgerPlan: Sendable {
    let receiptID: UUID
    let journalID: UUID
    let volumeID: UInt64
    let changes: [FileEvent]

    // 只能使用 tracker 刚重新确认的暂存正文；不能把磁盘上的任意历史文件重新授权。
    init?(stage: RadarStagedReplay) {
        guard let observedAt = stage.observedAt, observedAt.timeIntervalSinceReferenceDate.isFinite,
              stage.device != 0, !stage.changes.isEmpty else { return nil }
        // RadarVolumeScope 中的 UUID 是卷日志世代，不是流 ID；FileEvent 的数字卷号沿用 Scanner st_dev 口径。
        journalID = stage.scope.volumeID
        let numericVolume = UInt64(UInt32(bitPattern: stage.device))
        volumeID = numericVolume
        changes = stage.changes.map {
            FileEvent(volumeID: numericVolume, path: $0.path, observedAt: observedAt,
                      detail: .change(eventID: $0.eventID, resolution: .needsRescan))
        }
        receiptID = Self.receiptID(for: stage)
    }

    private static func receiptID(for stage: RadarStagedReplay) -> UUID {
        var hash = SHA256()
        // 固定域和长度前缀；排除临时流/尝试 ID。同一份历史证据重新收束仍用原收据。
        // 观察时间不是证据身份：精确重试须保留原时间，不同时间应由账本识别为冲突。
        for text in [
            "spaceguard-radar-replay-ledger-v1", stage.scope.volumeID.uuidString, stage.ownerGeneration.uuidString,
            stage.scope.rootPath, stage.scope.deviceRelativePath, stage.originalLoss.rawValue
        ] {
            let bytes = Data(text.utf8)
            feed(UInt64(bytes.count), to: &hash)
            hash.update(data: bytes)
        }
        for number in [stage.originalCursor, stage.requestedAfter, UInt64(stage.changes.count)] {
            feed(number, to: &hash)
        }
        hash.update(data: stage.fingerprint)
        let bytes = Array(hash.finalize())
        // UUIDv8 自定义内容，使用标准 variant，截取 SHA-256 前 128 位。
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], (bytes[6] & 0x0f) | 0x80, bytes[7],
            (bytes[8] & 0x3f) | 0x80, bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }

    private static func feed(_ value: UInt64, to hash: inout SHA256) {
        var encoded = value.bigEndian
        withUnsafeBytes(of: &encoded) { hash.update(bufferPointer: $0) }
    }
}
