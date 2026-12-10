import Foundation
import SpaceGuardStorage

/// 显式调用才工作。FSEvents 提供待复查路径，调用方提供已确认的目录样本；没有监听、采集或通知的默认副作用。
public actor RadarLiveTracker {
    let scope: RadarVolumeScope
    private let journal: RadarPrivateJournal
    private let settings: RadarWindowConfiguration
    private var state: RadarJournalState
    private var window: RadarGrowthWindow
    private var replayAttempt: RadarReplayStagingAttempt?
    private var verifiedReplay: RadarReplayStagingReceipt?

    public init(
        scope: RadarVolumeScope, journalDirectory: URL, configuration: RadarWindowConfiguration = .standard,
        expectExistingCheckpoint: Bool = false
    ) throws {
        self.scope = scope
        let storage = try RadarPrivateJournal(directoryURL: journalDirectory)
        var loaded = try storage.load(scope: scope, expectExisting: expectExistingCheckpoint)
        if loaded.captureOpen {
            loaded.loss = loaded.loss ?? .unexpectedStop
            loaded.captureOpen = false
            try storage.commit(loaded)
        } else if expectExistingCheckpoint, loaded.loss == .checkpointMissing {
            try storage.commit(loaded)
        }
        journal = storage
        settings = configuration
        state = loaded
        window = RadarGrowthWindow(configuration)
    }

    public func progress() -> RadarProgress { state.progress }

    /// 先等采集任务和输入收束；故障或丢失标记已存在时，才允许本地只读重扫。
    func stoppedRecoveryContext() -> RadarRecoveryContext? {
        guard !state.captureOpen, let loss = state.loss else { return nil }
        return RadarRecoveryContext(generation: state.generation, loss: loss, lastEventID: state.cursor?.eventID)
    }

    /// 先登记本次未开始读取的独占来源；同个 journal 世代换一次尝试，也不能接受已退役邮箱。
    func beginReplayStaging(mailbox: RadarSignalMailbox, expected: RadarRecoveryContext) throws -> RadarReplayStagingAttempt? {
        try Task.checkCancellation()
        guard stoppedRecoveryContext() == expected,
              let reservation = mailbox.reserveReplayForStaging(),
              replayLowerBound(source: reservation.source, context: expected) != nil else { return nil }
        let attempt = RadarReplayStagingAttempt(context: expected, reservation: reservation)
        replayAttempt = attempt
        verifiedReplay = nil
        return attempt
    }

    /// 仅验证并保存历史记录，不调用正常采集、确认或恢复入口；回执是当时观察，不是后续授权。
    func stageReplay(
        mailbox: RadarSignalMailbox, attempt: RadarReplayStagingAttempt, processed: [RadarChange], observedAt: Date? = nil
    ) throws -> RadarReplayStagingReceipt? {
        try Task.checkCancellation()
        guard replayAttempt == attempt, let old = state.cursor,
              let seal = mailbox.sealedReplayForStaging, seal.reservation == attempt.reservation,
              let lower = replayLowerBound(source: seal.reservation.source, context: attempt.context),
              processed.count == seal.digest.count,
              observedAt.map({ $0.timeIntervalSinceReferenceDate.isFinite }) != false else { return nil }
        let source = seal.reservation.source
        let expected = attempt.context

        var manifest = RadarReplayHasher()
        var previous = lower
        var observedFrontier: Set<Data> = []
        for change in processed {
            guard change.eventID > lower, change.eventID >= previous, change.eventID < UInt64.max,
                  scope.contains(change.path), manifest.append(change) else { return nil }
            previous = change.eventID
            if change.eventID == old.eventID { observedFrontier.insert(Data(change.path.utf8)) }
        }
        // 对排除式 rewind 的同 ID 前沿，保守要求本次至少看回已记录身份；不证明日志其余部分完整。
        guard old.sealedByScan || old.frontierPaths.allSatisfy({ observedFrontier.contains(Data($0.utf8)) }),
              manifest.digest == seal.digest, mailbox.sealedReplayForStaging == seal else { return nil }
        try Task.checkCancellation()
        if let verifiedReplay {
            // 同一尝试第一次确认后固定输入时间和文件；重试只回读，不重写来源记录。
            guard verifiedReplay.observedAt == observedAt,
                  try replayStageIsCurrent(verifiedReplay, mailbox: mailbox) else { return nil }
            return verifiedReplay
        }

        let stage = RadarStagedReplay(
            scope: scope, device: source.device, sourceID: source.id, reservationID: attempt.reservation.id,
            ownerGeneration: expected.generation, originalLoss: expected.loss, originalCursor: old.eventID, requestedAfter: lower,
            observedAt: observedAt, changes: processed, fingerprint: seal.digest.fingerprint
        )
        let written = try journal.storeReplayStage(stage)
        // 期间状态由 Radar actor 独占。输入锁不跨磁盘 I/O；若末尾收到迟到数据或丢失，就不能报成功。
        let reopened = try journal.readReplayStage()
        try Task.checkCancellation()
        guard reopened == written, mailbox.sealedReplayForStaging == seal else { return nil }
        let receipt = RadarReplayStagingReceipt(
            generation: expected.generation, source: source, reservationID: attempt.reservation.id,
            records: seal.digest, observedAt: observedAt, sidecarBytes: written
        )
        verifiedReplay = receipt
        return receipt
    }

    /// 只交接当前仍有效的历史观察；成功也不确认 pending、不清除 loss、不推进游标。
    /// SQLite 与主 journal 不是同一事务。等待账本期间证据过期时不返回回执；
    /// 已提交的行仍只是备查事实，可按原始输入幂等重试。
    func recordStagedReplay(
        _ receipt: RadarReplayStagingReceipt, mailbox: RadarSignalMailbox, ledger: any RadarReplayLedgerWriting
    ) async throws -> RadarReplayLedgerReceipt? {
        try Task.checkCancellation()
        guard try replayStageIsCurrent(receipt, mailbox: mailbox),
              let stage = try? JSONDecoder().decode(RadarStagedReplay.self, from: receipt.sidecarBytes),
              let plan = RadarReplayLedgerPlan(stage: stage) else { return nil }
        try Task.checkCancellation()
        let ids = try await ledger.recordFileEventReplay(
            receiptID: plan.receiptID, journalID: plan.journalID, volumeID: plan.volumeID, changes: plan.changes
        )
        try Task.checkCancellation()
        guard try replayStageIsCurrent(receipt, mailbox: mailbox),
              ids.count == plan.changes.count, Set(ids).count == ids.count, ids.allSatisfy({ $0 > 0 }) else { return nil }
        return RadarReplayLedgerReceipt(id: plan.receiptID, rowIDs: ids)
    }

    private func replayStageIsCurrent(_ receipt: RadarReplayStagingReceipt, mailbox: RadarSignalMailbox) throws -> Bool {
        guard verifiedReplay == receipt, let attempt = replayAttempt,
              let seal = mailbox.sealedReplayForStaging, seal.reservation == attempt.reservation,
              receipt.reservationID == seal.reservation.id, receipt.records == seal.digest,
              receipt.generation == attempt.context.generation,
              replayLowerBound(source: seal.reservation.source, context: attempt.context) != nil,
              try journal.readReplayStage() == receipt.sidecarBytes else { return false }
        // 在磁盘回读后再看一次：邮箱锁不跨 I/O，迟到的真实变化/丢失可否决封口。
        return mailbox.sealedReplayForStaging == seal
    }

    private func replayLowerBound(source: RadarHistoryStream, context: RadarRecoveryContext) -> UInt64? {
        guard stoppedRecoveryContext() == context,
              context.loss != .checkpointUnwritable, context.loss != .eventIDsWrapped,
              context.loss != .volumeInterrupted, context.loss != .rootChanged,
              let old = state.cursor, old.eventID > 0, source.device != 0,
              source.scope.volumeID == scope.volumeID,
              source.scope.rootPath.utf8.elementsEqual(scope.rootPath.utf8),
              source.scope.deviceRelativePath.utf8.elementsEqual(scope.deviceRelativePath.utf8),
              case let .after(lower) = source.resume,
              lower > 0, lower == (old.sealedByScan ? old.eventID : old.eventID - 1) else { return nil }
        return lower
    }

    /// 打开原生监听前必须持久记录采集开始。若上次未留正常停止证据，初始化会要求重扫。
    @discardableResult
    public func beginCapture() throws -> RadarProgress {
        guard state.loss == nil, !state.captureOpen else { throw radarFailure("radar capture is blocked or already open") }
        var next = state
        next.captureOpen = true
        try persist(next)
        return state.progress
    }

    /// 原生订阅和消费任务收束后，把 cancelAndWait 返回的缺口与停止标记一并保存。
    public func finishCapture(terminalLoss: RadarLossReason? = nil) throws {
        guard state.captureOpen else { return }
        var next = state
        next.captureOpen = false
        next.loss = next.loss ?? terminalLoss
        try persist(next)
        // 即使正常停止，会话间也缺少连续测量证据；仅清空内存窗口，不改已提交的事实。
        window = RadarGrowthWindow(settings)
    }

    /// 绑定显式测量作为本进程增长窗口的起点，不推进游标、不声明已有扫描覆盖。
    public func seedGrowthBaseline(_ samples: [RadarDirectorySample]) throws {
        guard state.loss == nil else { throw radarFailure("radar baseline requires a scope rescan") }
        try validateSamples(samples)
        window = freshWindow(samples)
    }

    /// 只有待复查路径和新增突发记录同一次写入成功，才会向调用方发布新的事件游标。
    public func ingest(
        _ signal: RadarSignal, samples: [RadarDirectorySample] = [], processHints: [String: RadarProcessHint] = [:]
    ) throws -> RadarIngestResult {
        try ingest(signal, samples: samples, processHints: processHints, originalDevice: nil)
    }

    func ingestCaptured(
        _ signal: RadarSignal, samples: [RadarDirectorySample], originalDevice: Int32?
    ) throws -> RadarIngestResult {
        try ingest(signal, samples: samples, processHints: [:], originalDevice: originalDevice)
    }

    private func ingest(
        _ signal: RadarSignal, samples: [RadarDirectorySample], processHints: [String: RadarProcessHint],
        originalDevice: Int32?
    ) throws -> RadarIngestResult {
        guard state.loss == nil else { return result() }
        guard state.captureOpen else { throw radarFailure("radar capture has not started") }
        do {
            switch signal {
            case let .historyLost(reason):
                return try markLoss(reason)
            case let .changes(batch):
                return try ingest(batch, samples: samples, processHints: processHints, originalDevice: originalDevice)
            }
        } catch {
            // 未保存的信号不能被后来批次跨过。写盘失败会由 persist 直接关闸。
            if state.loss == nil { _ = try? markLoss(.invalidEvent) }
            throw error
        }
    }

    /// 用完整范围重扫后的已核实边界重建游标。调用方应在取得快照前捕获日志边界，
    /// 重扫完整且一致才允许提交；再以返回的 resumeMode 开新监听，不能把失败或局部结果当基线。
    public func installVerifiedRetainedBaseline(through eventID: UInt64, samples: [RadarDirectorySample]) throws {
        guard eventID > 0, eventID < UInt64.max, !state.captureOpen, state.loss != nil || state.cursor == nil else {
            throw radarFailure("invalid radar scope rescan checkpoint")
        }
        if let old = state.cursor, state.loss != .eventIDsWrapped, eventID < old.eventID {
            throw radarFailure("radar rescan checkpoint would go backwards")
        }
        try validateSamples(samples)
        var next = state
        next.generation = UUID()
        next.loss = nil
        next.cursor = RadarCheckpoint(eventID: eventID, sealedByScan: true, frontierPaths: [])
        next.pending.removeAll()
        try persist(next)
        window = freshWindow(samples)
    }

    /// 正式扫描/账本未来须先持久保存复查结果，再按世代、路径和事件 ID 确认。
    /// 迟到或重复回执不能删除更新的待复查记录，也不影响游标。
    @discardableResult
    public func acknowledgeVerifiedChanges(generation: UUID, changes: [RadarChange]) throws -> Int {
        guard state.generation == generation, state.loss == nil, changes.count <= RadarJournalState.maximumPending else {
            return 0
        }
        let receipts = Set(changes.map(EventKey.init))
        var next = state
        next.pending.removeAll { receipts.contains(EventKey($0)) }
        let removed = state.pending.count - next.pending.count
        if removed > 0 {
            try persist(next)
        }
        return removed
    }

    /// 正式账本将来按 UUID 幂等落盘并确认后，才可移除暂存突发记录；未确认的记录不会被新事件挤掉。
    @discardableResult
    public func acknowledgePersistedBursts(ids: [UUID]) throws -> Int {
        guard ids.count <= RadarJournalState.maximumBursts else { return 0 }
        let saved = Set(ids)
        var next = state
        next.bursts.removeAll { saved.contains($0.id) }
        let removed = state.bursts.count - next.bursts.count
        if removed > 0 {
            for id in saved { next.burstOriginalDevices?.removeValue(forKey: id.uuidString) }
            if next.burstOriginalDevices?.isEmpty == true { next.burstOriginalDevices = nil }
            try persist(next)
        }
        return removed
    }

    /// 仅导出停稳时已有明确来源的记录。不确认、不移除或改写主 journal。
    func exportStoppedBursts(to ledger: any RadarBurstLedgerWriting) async throws -> [RadarExportedBurst] {
        try Task.checkCancellation()
        guard !state.captureOpen else { throw radarFailure("radar burst export requires stopped capture") }
        let generation = state.generation
        let journal = state.scope.volumeID
        let candidates = state.bursts.compactMap { burst -> PendingBurst? in
            guard burst.attribution == .unknown, let device = state.burstOriginalDevices?[burst.id.uuidString] else { return nil }
            return PendingBurst(burst: burst, device: device)
        }
        var result: [RadarExportedBurst] = []
        let byDevice = Dictionary(grouping: candidates, by: { $0.device })
        for (device, entries) in byDevice.sorted(by: { $0.key < $1.key }) {
            try Task.checkCancellation()
            let ids = try await ledger.recordRadarBursts(
                entries.map { $0.observation }, journalID: journal, volumeID: UInt64(UInt32(bitPattern: device))
            )
            try Task.checkCancellation()
            guard ids.count == entries.count, Set(ids).count == ids.count, ids.allSatisfy({ $0 > 0 }) else {
                throw radarFailure("radar burst export did not receive complete row IDs")
            }
            // await 后，旧代/并发的其他确认使回执失效。已提交事实仍可按原身份重试。
            guard !state.captureOpen, state.generation == generation,
                  candidates.allSatisfy(pendingBurstStillMatches) else {
                throw radarFailure("radar burst export no longer matches stopped observations")
            }
            result += zip(entries, ids).map { RadarExportedBurst(observationID: $0.burst.id, rowID: $1) }
        }
        return result
    }

    private struct PendingBurst {
        let burst: RadarBurstWrite
        let device: Int32

        var observation: RadarBurstObservation {
            RadarBurstObservation(id: burst.id, path: burst.path, observedAt: burst.observedAt,
                                  windowStartedAt: burst.windowStartedAt, deltaBytes: burst.increaseBytes)
        }
    }

    private func pendingBurstStillMatches(_ entry: PendingBurst) -> Bool {
        guard state.burstOriginalDevices?[entry.burst.id.uuidString] == entry.device,
              let stored = state.bursts.first(where: { $0.id == entry.burst.id }) else { return false }
        return stored == entry.burst && stored.path.utf8.elementsEqual(entry.burst.path.utf8)
    }

    private struct EventKey: Hashable {
        let path: Data
        let id: UInt64

        init(_ change: RadarChange) {
            path = Data(change.path.utf8)
            id = change.eventID
        }
    }

    private func ingest(
        _ batch: [RadarChange], samples: [RadarDirectorySample], processHints: [String: RadarProcessHint],
        originalDevice: Int32?
    ) throws -> RadarIngestResult {
        guard !batch.isEmpty else { return result() }
        guard batch.count <= 1_024 else { return try markLoss(.consumerBackpressure) }
        var next = state
        var pending = Dictionary(uniqueKeysWithValues: next.pending.map { (Data($0.path.utf8), $0) })
        var accepted: [String] = []
        var previousID: UInt64 = 0
        for event in batch {
            guard event.eventID > 0, event.eventID < UInt64.max, event.eventID >= previousID,
                  scope.contains(event.path) else {
                return try markLoss(.invalidEvent)
            }
            previousID = event.eventID
            if let cursor = next.cursor {
                if event.eventID < cursor.eventID { continue }
                if event.eventID == cursor.eventID {
                    if cursor.sealedByScan || cursor.frontierPaths.contains(where: { $0.utf8.elementsEqual(event.path.utf8) }) {
                        continue
                    }
                    next.cursor?.frontierPaths.append(event.path)
                } else {
                    next.cursor = RadarCheckpoint(eventID: event.eventID, sealedByScan: false, frontierPaths: [event.path])
                }
            } else {
                next.cursor = RadarCheckpoint(eventID: event.eventID, sealedByScan: false, frontierPaths: [event.path])
            }
            pending[Data(event.path.utf8)] = event
            accepted.append(event.path)
            guard pending.count <= RadarJournalState.maximumPending,
                  (next.cursor?.frontierPaths.count ?? 0) <= RadarJournalState.maximumFrontier else {
                return try markLoss(.consumerBackpressure)
            }
        }
        guard !accepted.isEmpty else { return result() }

        try validateSamples(samples)
        let samplePaths = Set(samples.map { Data($0.path.utf8) })
        guard processHints.count <= samplePaths.count else {
            throw radarFailure("radar process evidence does not match measured paths")
        }
        // 验证与查找都使用原字节；只确认当前样本路径的线索，不借用规范等价路径的线索。
        let hintsByPath = Dictionary(uniqueKeysWithValues: processHints.map { (Data($0.key.utf8), $0.value) })
        guard hintsByPath.allSatisfy({ samplePaths.contains($0.key) && $0.value.isValid }) else {
            throw radarFailure("radar process evidence does not match measured paths")
        }
        var nextWindow = window
        var bursts: [RadarBurstWrite] = []
        for sample in samples where accepted.contains(where: { RadarPath.contains($0, under: sample.path) }) {
            let attribution = hintsByPath[Data(sample.path.utf8)].map(RadarAttribution.openHandleObserved) ?? .unknown
            if let burst = nextWindow.add(sample, attribution: attribution, originalDevice: originalDevice) {
                bursts.append(burst)
            }
        }
        next.pending = pending.values.sorted { lhs, rhs in
            lhs.eventID == rhs.eventID ? lhs.path.utf8.lexicographicallyPrecedes(rhs.path.utf8) : lhs.eventID < rhs.eventID
        }
        guard next.bursts.count + bursts.count <= RadarJournalState.maximumBursts else {
            return try markLoss(.consumerBackpressure)
        }
        next.bursts += bursts
        if let originalDevice, !bursts.isEmpty {
            var devices = next.burstOriginalDevices ?? [:]
            for burst in bursts { devices[burst.id.uuidString] = originalDevice }
            next.burstOriginalDevices = devices
        }
        try persist(next)
        window = nextWindow
        return RadarIngestResult(progress: next.progress, newBursts: bursts)
    }

    private func markLoss(_ reason: RadarLossReason) throws -> RadarIngestResult {
        var next = state
        next.loss = reason
        try persist(next)
        window = RadarGrowthWindow(settings)
        return result()
    }

    private func persist(_ next: RadarJournalState) throws {
        do {
            try journal.commit(next)
        } catch {
            // 仍报告旧的已提交游标。已落盘的采集标记在异常重启时触发重扫，不冒充丢失已写入。
            state.loss = state.loss ?? .checkpointUnwritable
            window = RadarGrowthWindow(settings)
            throw error
        }
        state = next
    }

    private func validateSamples(_ samples: [RadarDirectorySample]) throws {
        guard samples.count <= settings.maximumPaths,
              Set(samples.map { Data($0.path.utf8) }).count == samples.count,
              samples.allSatisfy({ scope.contains($0.path) && $0.allocatedBytes >= 0
                  && $0.time.timeIntervalSinceReferenceDate.isFinite }) else {
            throw radarFailure("invalid scoped radar measurements")
        }
    }

    private func freshWindow(_ samples: [RadarDirectorySample]) -> RadarGrowthWindow {
        var newWindow = RadarGrowthWindow(settings)
        for sample in samples { _ = newWindow.add(sample, attribution: .unknown) }
        return newWindow
    }

    private func result() -> RadarIngestResult {
        RadarIngestResult(progress: state.progress, newBursts: [])
    }
}
