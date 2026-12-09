import Foundation

/// 每次真正开始订阅时单独生成，不能把同一卷或同一下界的旧回调当成新流。
struct RadarHistoryStream: Equatable, Sendable {
    let id = UUID()
    let scope: RadarVolumeScope
    let device: Int32
    let resume: RadarResumeMode
}

/// 一次原生回调，保留哨兵在真实事件之间的位置。哨兵自己的 ID 和路径从未进入此类型。
struct RadarNativeBatch: Sendable {
    enum Boundary: Sendable {
        case absent, afterChanges(Int), duplicate
    }

    var changes: [RadarChange] = []
    private(set) var boundary: Boundary = .absent

    var hasBoundary: Bool {
        if case .absent = boundary { return false }
        return true
    }

    mutating func appendHistoryDone() {
        if hasBoundary { boundary = .duplicate }
        else { boundary = .afterChanges(changes.count) }
    }
}

struct RadarHistoryEvidence: Equatable, Sendable {
    enum Reason: Equatable, Sendable {
        case loss(RadarLossReason), unexpectedMarker, duplicateMarker, eventOrder, deliveryOrder, stoppedWithoutMarker
    }

    enum Status: Equatable, Sendable {
        case notRequested
        case awaitingMarker
        /// 已见原生哨兵，但同批或更早的事件还未从邮箱交出去。
        case awaitingDelivery
        /// 仅证明本流已把哨兵之前的事件交给唯一消费者；计数不是事件 ID，也不证明它们已处理或落盘。
        case boundaryDelivered(historicalChanges: Int)
        case unknown(Reason)
    }

    let stream: RadarHistoryStream
    let status: Status
}

/// 仅在同一原生邮箱锁内读写。即使状态到达 boundaryDelivered，也不能作为安装恢复基线或提交游标的依据。
struct RadarHistoryDelivery {
    let stream: RadarHistoryStream
    private var reason: RadarHistoryEvidence.Reason?
    private var offeredBatches = 0
    private var deliveredBatches = 0
    private var historicalChanges = 0
    private var markerAfterBatch: Int?
    private var lastEvent: UInt64?
    private var stagingHasher: RadarReplayHasher?
    private var observedLiveTail = false

    init(stream: RadarHistoryStream, retainStagingDigest: Bool = false) {
        self.stream = stream
        self.stagingHasher = retainStagingDigest ? RadarReplayHasher() : nil
    }

    /// 有后续实时数据、上游不完整或超出暂存容量时不封口，但不改变原有邮箱传输。
    var pristineForStaging: Bool {
        stagingHasher != nil && offeredBatches == 0 && markerAfterBatch == nil && reason == nil
    }

    var stagedDigest: RadarReplayDigest? {
        guard !observedLiveTail,
              case let .boundaryDelivered(total) = evidence.status,
              let digest = stagingHasher?.digest, digest.count == total, total > 0 else { return nil }
        return digest
    }

    var evidence: RadarHistoryEvidence {
        let status: RadarHistoryEvidence.Status
        if let reason { status = .unknown(reason) }
        else if stream.resume == .fromNow { status = .notRequested }
        else if let markerAfterBatch {
            status = deliveredBatches >= markerAfterBatch
                ? .boundaryDelivered(historicalChanges: historicalChanges) : .awaitingDelivery
        } else { status = .awaitingMarker }
        return RadarHistoryEvidence(stream: stream, status: status)
    }

    /// 只约束续读：已知传输故障不得继续交给采集消费者。没有故障不等于历史留存完整。
    var continuationLoss: RadarLossReason? {
        guard case .after = stream.resume, let reason else { return nil }
        switch reason {
        case let .loss(loss): return loss
        case .stoppedWithoutMarker: return .unexpectedStop
        case .duplicateMarker, .unexpectedMarker, .eventOrder, .deliveryOrder: return .invalidEvent
        }
    }

    mutating func offer(_ batch: RadarNativeBatch) -> Int? {
        guard reason == nil else { return nil }
        guard case let .after(lowerBound) = stream.resume else {
            if batch.hasBoundary { invalidate(.unexpectedMarker) }
            return nil
        }

        for change in batch.changes {
            guard change.eventID > lowerBound, change.eventID < UInt64.max,
                  lastEvent.map({ $0 <= change.eventID }) ?? true else {
                invalidate(.eventOrder)
                return nil
            }
            lastEvent = change.eventID
        }
        if !batch.changes.isEmpty {
            guard offeredBatches < Int.max else { invalidate(.deliveryOrder); return nil }
            offeredBatches += 1
        }

        switch batch.boundary {
        case .absent:
            if markerAfterBatch == nil { countHistorical(batch.changes[...]) }
            else if !batch.changes.isEmpty { observedLiveTail = true }
        case let .afterChanges(count):
            guard markerAfterBatch == nil, (0...batch.changes.count).contains(count) else {
                invalidate(.duplicateMarker)
                return nil
            }
            countHistorical(batch.changes.prefix(count))
            if count < batch.changes.count { observedLiveTail = true }
            // 同一回调的真实事件保持原有单批投递，因此保守等整批交出再报告。
            markerAfterBatch = offeredBatches
        case .duplicate:
            invalidate(.duplicateMarker)
        }

        return batch.changes.isEmpty || reason != nil ? nil : offeredBatches
    }

    mutating func deliver(_ batch: Int?) {
        guard reason == nil, let batch else { return }
        guard batch > 0, batch <= offeredBatches, batch - 1 == deliveredBatches else {
            invalidate(.deliveryOrder)
            return
        }
        deliveredBatches = batch
    }

    mutating func invalidate(_ error: RadarHistoryEvidence.Reason) {
        if reason == nil { reason = error }
    }

    mutating func finish() {
        if stream.resume != .fromNow, markerAfterBatch == nil { invalidate(.stoppedWithoutMarker) }
    }

    private mutating func countHistorical(_ changes: ArraySlice<RadarChange>) {
        let (total, overflow) = historicalChanges.addingReportingOverflow(changes.count)
        if overflow { invalidate(.deliveryOrder); return }
        historicalChanges = total
        guard var stagingHasher else { return }
        for event in changes {
            if !stagingHasher.append(event) {
                self.stagingHasher = nil
                return
            }
        }
        self.stagingHasher = stagingHasher
    }
}
