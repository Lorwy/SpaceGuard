import AppKit
import Combine
import Observation
import SpaceGuardScanner
import SpaceGuardStorage

/// 每个应用外壳仅拥有一份卷守护；关闭或切换页面不撤掉用户主动开启的订阅。
@MainActor @Observable
final class VolumeGrowthSession {
    enum Failure { case listener, history, scan, incomplete, identity }
    /// 只在守护已打开历史库后保留实际采样口径。停止后可查原范围，不跟随下次扫描的预选深度。
    struct HistoryEntry: Identifiable {
        let id = UUID()
        let history: DiskDepthHistory
        let target: VolumeScanTarget
        let depth: Int
    }

    private(set) var historyEntry: HistoryEntry?
    let model = VolumeScanModel()
    var depth = 5
    private(set) var running = false
    private(set) var paused = false
    private(set) var interrupted = false
    private(set) var writing = false
    private(set) var queued = false
    private(set) var failure: Failure? {
        didSet {
            if failure == .identity || failure == .listener { historyEntry = nil }
        }
    }
    private(set) var summary: VolumeSnapshotBridge.Summary?
    private(set) var previous: Date?
    var busy: Bool { model.busy || writing }

    private let origin = ContinuousClock.now
    private var now: Duration { origin.duration(to: .now) }
    private var current: VolumeSamplingCadence.Ticket?
    private var cadence = VolumeSamplingCadence()
    private var signals: VolumeRootSignals?
    /// 当前库仍由本会话持有；只读查看不得关闭或二次打开它。
    var savedHistoryRequest: VolumeColdHistory.Request? {
        guard !running, !busy, historyEntry == nil, let target = model.target else { return nil }
        return VolumeColdHistory.Request(id: generation, target: target, existing: history)
    }

    private var history: DiskDepthHistory?
    private var baseline: DiskDepthSnapshot?
    private var ticker: Task<Void, Never>?
    private var worker: Task<Void, Never>?
    private var wakeEvents = Set<AnyCancellable>()
    private let support: URL?
    private var generation = UUID()
    private var sleeping = false
    private var lastCheck: Duration = .zero
    private var firstWriteAfter: Duration = .zero

    init(support: URL? = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first) {
        self.support = support
    }

    func choose(_ url: URL) {
        guard !running, !writing else { return }
        summary = nil
        previous = nil
        historyEntry = nil
        failure = nil
        interrupted = false
        generation = UUID()
        model.choose(url)
    }

    func scanOnce(depth: Int) {
        guard !running, !busy else { return }
        summary = nil
        previous = nil
        historyEntry = nil
        failure = nil
        interrupted = false
        self.depth = depth
        model.start(depth: depth)
    }

    func start() {
        guard !running, !busy, let target = model.target else { return }
        guard let support else { failure = .history; return }
        model.clearOutput()
        generation = UUID()
        let token = generation
        cadence = VolumeSamplingCadence()
        interrupted = false
        previous = nil
        historyEntry = nil
        summary = nil
        failure = nil
        running = true
        writing = true
        let existing = history
        worker = Task { [weak self] in
            do {
                let store: DiskDepthHistory
                if let existing { store = existing }
                else { store = try await Task.detached { try DiskDepthHistory(applicationSupport: support) }.value }
                let records = try await store.records()
                guard let self, self.generation == token else { return }
                self.history = store
                // 重新选卷或换深度不绕开同库最近一次写入的下限；最终约束仍由存储事务执行。
                if let latest = records.first?.finishedAt {
                    let delay = min(11, max(0, 11 + latest.timeIntervalSinceNow))
                    self.firstWriteAfter = max(self.firstWriteAfter, self.now + .seconds(delay))
                }
                self.previous = records.first {
                    $0.volumeUUID == target.volumeUUID && $0.rootIdentity == target.rootIdentity &&
                    $0.depth == self.depth && $0.rootPath.utf8.elementsEqual(target.rootPath.utf8) &&
                    $0.exclusionRevision == 1
                }?.finishedAt
                self.writing = false
                self.worker = nil
                self.observeSleep()
                self.listen()
                if self.running, target.volumeUUID != nil {
                    self.historyEntry = HistoryEntry(history: store, target: target, depth: self.depth)
                }
            } catch {
                if let self, self.generation == token { self.stop(); self.failure = .history }
            }
        }
    }

    private func observeSleep() {
        let center = NSWorkspace.shared.notificationCenter
        center.publisher(for: NSWorkspace.willSleepNotification).sink { [weak self] _ in
            Task { @MainActor in self?.sleep() }
        }.store(in: &wakeEvents)
        center.publisher(for: NSWorkspace.didWakeNotification).sink { [weak self] _ in
            Task { @MainActor in self?.wake() }
        }.store(in: &wakeEvents)
        NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification).sink { [weak self] _ in
            Task { @MainActor in self?.stop() }
        }.store(in: &wakeEvents)
    }

    private func listen() {
        guard running, !paused, !sleeping, let target = model.target, let support else { return }
        do { signals = try VolumeRootSignals(target: target, support: support) }
        catch { stop(); failure = .listener; return }
        lastCheck = now
        ticker = Task { [weak self] in
            while !Task.isCancelled, self != nil {
                self?.tick()
                do { try await Task.sleep(for: .seconds(1)) } catch { break }
            }
        }
    }

    func manual() {
        guard running, !paused, !sleeping, !busy else { return }
        cadence.requestManual(at: now)
        tick()
    }

    private func consume() {
        switch signals?.take() {
        case .dirty: cadence.signal(at: now)
        case .gap: gap()
        default: break
        }
    }

    private func tick() {
        guard running, !paused, !sleeping, let signals else { return }
        consume()
        if now - lastCheck >= .seconds(30) {
            lastCheck = now
            guard signals.valid() else { stop(); failure = .identity; return }
        }
        queued = cadence.nextDeadline != nil
        guard !busy, now >= firstWriteAfter, let ticket = cadence.begin(at: now) else { return }
        queued = false
        failure = nil
        guard signals.valid() else { stop(); failure = .identity; return }
        let token = generation
        current = ticket
        model.start(depth: depth) { [weak self] output in
            guard let self, self.generation == token else { return }
            guard let output else { self.stop(); self.failure = .scan; return }
            self.store(output.report, token: token, ticket: ticket)
        }
    }

    private func store(_ report: VolumeScanReport, token: UUID, ticket: VolumeSamplingCadence.Ticket) {
        guard let history else { stop(); failure = .history; return }
        writing = true
        let prior = ticket.requiresRevalidation ? nil : baseline
        worker = Task { [weak self] in
            let prepare = Task.detached(priority: .utility) {
                let snapshot = try VolumeSnapshotBridge.snapshot(report)
                return (snapshot, try VolumeSnapshotBridge.Summary(snapshot, prior: prior))
            }
            do {
                let (snapshot, summary) = try await withTaskCancellationHandler {
                    try await prepare.value
                } onCancel: { prepare.cancel() }
                guard let self, self.generation == token else { return }
                self.consume()
                guard self.generation == token, self.cadence.canCommit(ticket) else { return }
                guard self.signals?.valid() == true else { self.stop(); self.failure = .identity; return }
                _ = try await history.append(snapshot)
                guard self.generation == token else { return }
                self.consume()
                guard self.generation == token, self.cadence.finish(ticket, at: self.now, committed: true) else { return }
                self.firstWriteAfter = self.now + .seconds(10)
                self.current = nil
                self.baseline = snapshot
                self.summary = summary
                self.writing = false
                self.worker = nil
            } catch {
                guard let self, self.generation == token else { return }
                self.stop()
                self.failure = error is VolumeSnapshotBridge.Failure ? .incomplete : .history
            }
        }
    }

    private func gap() {
        interrupted = true
        model.clearOutput()
        generation = UUID()
        model.cancel()
        worker?.cancel()
        worker = nil
        writing = false
        baseline = nil
        summary = nil
        queued = false
        cadence.markGap(at: now)
        if let current {
            cadence.finish(current, at: now, committed: false)
            self.current = nil
        }
    }

    private func detach() {
        ticker?.cancel()
        ticker = nil
        signals?.stop()
        signals = nil
    }

    func pause() {
        guard running, !paused, !writing else { return }
        paused = true
        detach()
        gap()
        cadence.pause(at: now)
    }

    func resume() {
        guard running, paused else { return }
        paused = false
        cadence.resume(at: now)
        listen()
    }

    func sleep() {
        guard running, !sleeping else { return }
        sleeping = true
        detach()
        gap()
    }

    func wake() {
        guard running, sleeping else { return }
        sleeping = false
        listen()
    }

    func closeHistory() async throws {
        guard !running else { return }
        let store = history
        generation = UUID()
        history = nil
        historyEntry = nil
        try await store?.close()
    }

    func stop() {
        detach()
        wakeEvents.removeAll()
        generation = UUID()
        worker?.cancel()
        worker = nil
        model.cancel()
        writing = false
        current = nil
        cadence.stop()
        baseline = nil
        running = false
        paused = false
        queued = false
        sleeping = false
    }
}
