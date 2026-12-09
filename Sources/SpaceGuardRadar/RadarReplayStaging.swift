import CryptoKit
import Foundation

struct RadarReplayDigest: Equatable, Sendable {
    let count: Int
    let fingerprint: Data
}

/// 有界、带边界的顺序摘要。相同 ID 的不同路径均各自保留，路径比较使用原 UTF-8 字节。
struct RadarReplayHasher {
    private var hasher = SHA256()
    private var count = 0
    private var pathBytes = 0

    mutating func append(_ change: RadarChange) -> Bool {
        let bytes = Data(change.path.utf8)
        guard count < RadarJournalState.maximumPending, bytes.count <= 4_096,
              pathBytes <= 128 * 1024 - bytes.count else { return false }
        Self.feed(change.eventID, to: &hasher)
        Self.feed(UInt64(bytes.count), to: &hasher)
        hasher.update(data: bytes)
        count += 1
        pathBytes += bytes.count
        return true
    }

    var digest: RadarReplayDigest { RadarReplayDigest(count: count, fingerprint: Data(hasher.finalize())) }

    private static func feed(_ value: UInt64, to hasher: inout SHA256) {
        var encoded = value.bigEndian
        withUnsafeBytes(of: &encoded) { hasher.update(bufferPointer: $0) }
    }
}

/// 仅内部邮箱已收束的历史前缀证据；指纹非日志游标，不具备任何存储授权。
struct RadarReplayReservation: Equatable, Sendable {
    let id = UUID()
    let source: RadarHistoryStream
}

struct RadarReplaySeal: Equatable, Sendable {
    let reservation: RadarReplayReservation
    let digest: RadarReplayDigest
}

struct RadarReplayStagingAttempt: Equatable, Sendable {
    let context: RadarRecoveryContext
    let reservation: RadarReplayReservation
}

/// 单份暂存候选正文，不是主状态、不在启动时装载，也不能凭磁盘文件授权恢复。
struct RadarStagedReplay: Codable {
    let scope: RadarVolumeScope
    let device: Int32
    let sourceID: UUID
    let reservationID: UUID
    let ownerGeneration: UUID
    let originalLoss: RadarLossReason
    let originalCursor: UInt64
    let requestedAfter: UInt64
    // 观察时间由调用者提供；不是原生事件时刻，也不是恢复证据。
    let observedAt: Date?
    let changes: [RadarChange]
    let fingerprint: Data
}

/// 本轮已校验写文件、同步并回读的观察回执。不能确认待复查项、推进游标或开启监听。
struct RadarReplayStagingReceipt: Equatable, Sendable {
    let generation: UUID
    let source: RadarHistoryStream
    let reservationID: UUID
    let records: RadarReplayDigest
    let observedAt: Date?
    let sidecarBytes: Data
}
