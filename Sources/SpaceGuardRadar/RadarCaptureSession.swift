import Foundation
import SpaceGuardStorage

/// 会话独占的单消费者输入。取消必须使 read 最终返回，并等待输入方释放资源、报告尚未交付的缺口。
/// 注入的打开、读取与取消必须配合收束；没有用固定超时替代实际释放或强制写入干净停止标记。
struct RadarCaptureInput: Sendable {
    /// 已开输入核实的原范围和设备号；不是携带旧突增回放时查询的当前设备号。
    struct BurstOrigin: Sendable {
        let scope: RadarVolumeScope
        let device: Int32
    }

    /// 输入方随同批变化提供已取得的根目录测量。消费端不启动测量，不接收进程归因。
    struct Measurement: Sendable {
        let generation: UUID
        let scope: RadarVolumeScope
        let trigger: RadarChange
        let sample: RadarDirectorySample
        var originalDevice: Int32? = nil
    }

    enum Read: Sendable {
        case signal(RadarSignal)
        /// 读取/停机仍遵守同一协作收束约定，不从这里另起后台采样。
        case observedChanges([RadarChange], Measurement)
        /// 仅表示输入响应会话的取消请求并已停止交付，不等于没有缺口。
        case stopped
        /// 未解释的 EOF，即使与显式停机并发也不能视为正常停止。
        case ended
    }

    let read: @Sendable () async throws -> Read
    let cancelAndWait: @Sendable () async -> RadarLossReason?
    var burstOrigin: BurstOrigin? = nil
}

protocol RadarBurstLedgerWriting: Sendable {
    func recordRadarBursts(_ observations: [RadarBurstObservation], journalID: UUID, volumeID: UInt64) async throws -> [Int64]
}

extension FeatureLedger: RadarBurstLedgerWriting {}

struct RadarExportedBurst: Equatable, Sendable {
    let observationID: UUID
    let rowID: Int64
}

/// 每个 Tracker 由一个宿主会话独占启停和 ingest；恢复基线由调用方在会话停稳后另行核实。
actor RadarCaptureSession {
    typealias OpenInput = @Sendable (RadarVolumeScope, RadarResumeMode) async throws -> RadarCaptureInput
    private typealias Completion = Result<RadarProgress, any Error>

    private struct Run: Sendable {
        let id: UUID
        let shutdown: RadarCaptureShutdown
        let task: Task<Completion, Never>
    }

    private struct Outcome: Sendable {
        let completion: Completion
        /// 未向 start 返回成功时，由完成阶段在释放当前世代之后回报启动错误。
        let startError: (any Error)?
    }

    private let tracker: RadarLiveTracker
    private let openInput: OpenInput
    private var run: Run?
    private var last: Completion?
    private var exportingBursts = false

    init(tracker: RadarLiveTracker, openInput: @escaping OpenInput) {
        self.tracker = tracker
        self.openInput = openInput
    }

    deinit {
        // 兜底仍关闭输入；丢弃宿主不是显式的干净停机，也不会让任务强持有宿主。
        if let shutdown = run?.shutdown {
            Task { await shutdown.request(.abandoned) }
        }
    }

    @discardableResult
    func start() async throws -> RadarProgress {
        try Task.checkCancellation()
        guard !exportingBursts else { throw radarFailure("radar capture cannot start during burst export") }
        guard run == nil else { throw radarFailure("radar capture session already active") }
        let id = UUID()
        let shutdown = RadarCaptureShutdown()
        last = nil
        return try await withCheckedThrowingContinuation { started in
            let task = Task { [weak self, tracker, openInput] in
                let outcome = await Self.drive(tracker, openInput, shutdown, started)
                await self?.complete(outcome.completion, for: id)
                if let error = outcome.startError { started.resume(throwing: error) }
                return outcome.completion
            }
            run = Run(id: id, shutdown: shutdown, task: task)
        }
    }

    /// 共享同一停止回执；等待输入停稳、单消费者退出和持久停止记录，不取消消费任务。
    /// 正常停止依赖输入履行协作契约，不承诺硬截止时间。
    @discardableResult
    func stop() async throws -> RadarProgress? {
        guard let run else { return try last?.get() }
        await run.shutdown.request(.explicit)
        return try await run.task.value.get()
    }

    /// 显式在会话停稳后导出，不在采集或停机路径等待账本；成功也不移除主 journal 待办。
    func exportStoppedBursts(to ledger: any RadarBurstLedgerWriting) async throws -> [RadarExportedBurst] {
        try Task.checkCancellation()
        guard run == nil, !exportingBursts else { throw radarFailure("radar burst export requires an idle session") }
        exportingBursts = true
        defer { exportingBursts = false }
        return try await tracker.exportStoppedBursts(to: ledger)
    }

    /// 观察自主结束和异步错误，不会触发停机。调用绑定于观察时的当前世代。
    func waitForEnd() async throws -> RadarProgress? {
        guard let run else { return try last?.get() }
        return try await run.task.value.get()
    }

    private func complete(_ completion: Completion, for id: UUID) {
        guard run?.id == id else { return }
        last = completion
        run = nil
    }

    private static func drive(
        _ tracker: RadarLiveTracker, _ open: OpenInput, _ shutdown: RadarCaptureShutdown,
        _ started: CheckedContinuation<RadarProgress, any Error>
    ) async -> Outcome {
        let checkpoint: RadarProgress
        do {
            checkpoint = try await tracker.beginCapture()
        } catch {
            return Outcome(completion: .failure(error), startError: error)
        }

        if let intent = await shutdown.intent {
            let completion = await finish(tracker, loss: intent.loss)
            return Outcome(completion: completion, startError: CancellationError())
        }

        let input: RadarCaptureInput
        do {
            guard let resume = checkpoint.resumeMode else { throw radarFailure("radar capture checkpoint cannot resume") }
            input = try await open(tracker.scope, resume)
        } catch {
            let completion = await finish(tracker, loss: .unexpectedStop, error: error)
            return Outcome(completion: completion, startError: error)
        }

        let stoppingAtOpen = await shutdown.bind(input.cancelAndWait)
        if !stoppingAtOpen { started.resume(returning: checkpoint) }
        var readLoss: RadarLossReason?
        var readError: (any Error)?
        do {
            readLoss = try await consume(input, using: tracker, checkpoint: checkpoint, shutdown: shutdown)
        } catch {
            readLoss = .unexpectedStop
            readError = error
        }
        let tailLoss = await shutdown.join()
        let loss = readLoss == .unexpectedStop ? tailLoss ?? readLoss : readLoss ?? tailLoss
        let completion = await finish(tracker, loss: loss, error: readError)
        return Outcome(completion: completion, startError: stoppingAtOpen ? CancellationError() : nil)
    }

    private static func consume(
        _ input: RadarCaptureInput, using tracker: RadarLiveTracker, checkpoint: RadarProgress,
        shutdown: RadarCaptureShutdown
    ) async throws -> RadarLossReason? {
        while true {
            let signal: RadarSignal
            let measured: (samples: [RadarDirectorySample], device: Int32?)
            switch try await input.read() {
            case let .signal(received):
                signal = received
                measured = ([], nil)
            case let .observedChanges(batch, observation):
                signal = .changes(batch)
                measured = await eligibleMeasurement(
                    observation, from: batch, origin: input.burstOrigin, using: tracker,
                    checkpoint: checkpoint, shutdown: shutdown
                )
            case .stopped:
                // 输入未经会话请求停止，或宿主丢弃了会话，不能留下正常停机证据。
                return await shutdown.intent == .explicit ? nil : .unexpectedStop
            case .ended:
                return .unexpectedStop
            }
            let result = try await tracker.ingestCaptured(signal, samples: measured.samples, originalDevice: measured.device)
            if let loss = result.progress.requiresRescan { return loss }
        }
    }

    private static func eligibleMeasurement(
        _ observation: RadarCaptureInput.Measurement, from batch: [RadarChange], origin: RadarCaptureInput.BurstOrigin?,
        using tracker: RadarLiveTracker, checkpoint: RadarProgress, shutdown: RadarCaptureShutdown
    ) async -> (samples: [RadarDirectorySample], device: Int32?) {
        // 续读批可能混有历史事件；没有可供消费端证明的实时分界时，整次续读不做增量测量。
        let scope = tracker.scope
        guard checkpoint.resumeMode == .fromNow, checkpoint.generation == observation.generation,
              identicalScope(scope, observation.scope),
              observation.sample.path.utf8.elementsEqual(scope.rootPath.utf8),
              observation.sample.allocatedBytes >= 0, observation.sample.time.timeIntervalSinceReferenceDate.isFinite,
              (1...1024).contains(batch.count), batch.last?.eventID == observation.trigger.eventID else { return ([], nil) }
        let originalDevice: Int32?
        if let origin {
            guard origin.device != 0, origin.device == observation.originalDevice,
                  identicalScope(scope, origin.scope) else { return ([], nil) }
            originalDevice = origin.device
        } else {
            guard observation.originalDevice == nil else { return ([], nil) }
            originalDevice = nil
        }
        let current = await tracker.progress()
        let prior = current.lastEventID ?? 0
        guard current.generation == checkpoint.generation, current.requiresRescan == nil,
              batch.allSatisfy({ $0.eventID > prior }), batch.lazy.filter({
                  $0.eventID == observation.trigger.eventID && $0.path.utf8.elementsEqual(observation.trigger.path.utf8)
              }).prefix(2).count == 1, await shutdown.intent == nil else { return ([], nil) }
        // 仍由 Tracker 一起校验变化与测量；无关联的可选测量不能抹去已交付的文件事实。
        return ([observation.sample], originalDevice)
    }

    private static func identicalScope(_ lhs: RadarVolumeScope, _ rhs: RadarVolumeScope) -> Bool {
        lhs.volumeID == rhs.volumeID && lhs.rootPath.utf8.elementsEqual(rhs.rootPath.utf8)
            && lhs.deviceRelativePath.utf8.elementsEqual(rhs.deviceRelativePath.utf8)
    }

    private static func finish(
        _ tracker: RadarLiveTracker, loss: RadarLossReason?, error: (any Error)? = nil
    ) async -> Completion {
        do {
            try await tracker.finishCapture(terminalLoss: loss)
            if let error { return .failure(error) }
            return .success(await tracker.progress())
        } catch {
            // 无法保存停止证据时必须报告持久化故障，不能返回干净的停止回执。
            return .failure(error)
        }
    }
}

/// 停机意图可在输入创建时到达。输入退出或任何数量的停机调用者共享同一底层取消任务。
private actor RadarCaptureShutdown {
    enum Intent: Equatable, Sendable {
        case explicit, abandoned

        var loss: RadarLossReason? { self == .explicit ? nil : .unexpectedStop }
    }

    private(set) var intent: Intent?
    private var cancelInput: (@Sendable () async -> RadarLossReason?)?
    private var closing: Task<RadarLossReason?, Never>?

    func bind(_ cancel: @escaping @Sendable () async -> RadarLossReason?) -> Bool {
        cancelInput = cancel
        if intent != nil { closeIfNeeded() }
        return intent != nil
    }

    func request(_ requested: Intent) {
        if intent == nil { intent = requested }
        closeIfNeeded()
    }

    func join() async -> RadarLossReason? {
        closeIfNeeded()
        return await closing?.value
    }

    private func closeIfNeeded() {
        guard let cancelInput else { return }
        self.cancelInput = nil
        closing = Task { await cancelInput() }
    }
}
