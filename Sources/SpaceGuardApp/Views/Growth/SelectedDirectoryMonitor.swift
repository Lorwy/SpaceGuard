import Darwin
import Foundation
import Observation
import SpaceGuardCore
import SpaceGuardRadar
import SpaceGuardScanner
import SpaceGuardStorage

/// 菜单栏和所有窗口共享一次明确开启的会话。事件只提示重新采样，绝不据此计算字节。
@MainActor @Observable
final class SelectedDirectoryMonitor {
    enum Phase { case idle, reading, selected, sampling, watching, stopped, unknown, storageFailure }
    private(set) var phase: Phase = .idle
    private(set) var path: String?
    private(set) var latest: ScanSnapshotBatch?
    private(set) var comparison: ScanSnapshotHistoryRead?
    private(set) var revealRequest = UUID()
    var active: Bool { phase == .sampling || phase == .watching }
    var canSelect: Bool { !active && phase != .reading && worker == nil }
    var canStart: Bool { phase == .selected && !gate.isInFlight }
    var changes: SelectedDirectoryGrowthRanking.Changes? {
        SelectedDirectoryGrowthRanking.changes(comparison, mode: .recent)
    }

    private let gate: GrowthHistoryCommitGate
    private let support: URL?
    private let prepare: @Sendable (SelectedDirectoryHistoryCapture, SelectedDirectoryVolumeIdentity) async -> SelectedDirectoryHistoryCapture.Preparation
    private var selection: MonitorSelection?
    private var baseline: ScanSnapshotBatch?
    private var events: RadarFSEventSubscription?
    private var listener: Task<Void, Never>?
    private var worker: Task<Void, Never>?
    private var generation = UUID()
    private var schedule = MonitorSchedule()
    private var timer: Task<Void, Never>?

    init(
        support: URL? = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first,
        gate: GrowthHistoryCommitGate = .pageWrites,
        prepare: @escaping @Sendable (SelectedDirectoryHistoryCapture, SelectedDirectoryVolumeIdentity) async -> SelectedDirectoryHistoryCapture.Preparation = {
            await $0.prepare(expectedScope: $1)
        }
    ) {
        self.support = support
        self.gate = gate
        self.prepare = prepare
    }

    func reveal() { revealRequest = UUID() }

    /// 重选仅读取已有本地账本，不自动监听，也不因缺少历史而建库。
    func select(_ url: URL) async {
        guard canSelect else { return }
        guard let support else { finish(.storageFailure); return }
        finish(.reading)
        path = url.path
        let session = generation
        do {
            let selected = try MonitorSelection(url: url, support: support)
            let saved = try await selected.read()
            guard generation == session else { return }
            selection = selected
            if case let .comparison(current, prior, _) = saved,
               SelectedDirectoryGrowthRanking.verifiedRoot(prior), prior.hasSameComparisonScope(as: current) {
                comparison = saved
                latest = current
            } else if case let .baselineUnavailable(current, _) = saved {
                latest = current
            }
            phase = .selected
        } catch {
            if generation == session { finish(.unknown) }
        }
    }

    func start() {
        guard canStart, let selection else { return }
        do {
            let source = try selection.subscribe()
            let session = generation
            events = source
            listener = Task { [weak self] in
                for await signal in source.signals {
                    guard let self, self.generation == session else { return }
                    self.receive(signal)
                }
                if let self, self.generation == session { self.finish(.unknown) }
            }
            latest = nil
            comparison = nil
            sample()
        } catch { finish(.unknown) }
    }

    func stop() { finish(.stopped) }

    private func finish(_ terminal: Phase) {
        generation = UUID()
        listener?.cancel()
        listener = nil
        events?.cancel()
        events = nil
        worker?.cancel()
        timer?.cancel()
        timer = nil
        schedule = MonitorSchedule()
        selection = nil
        baseline = nil
        if terminal != .stopped {
            latest = nil
            comparison = nil
        }
        phase = terminal
    }

    func receive(_ signal: RadarSignal) {
        guard active, let path else { return }
        guard case let .changes(batch) = signal, !batch.isEmpty,
              batch.allSatisfy({ $0.path.utf8.elementsEqual(path.utf8) || $0.path.utf8.starts(with: (path + "/").utf8) })
        else { finish(.unknown); return }
        schedule.note(at: .now)
        armTimer()
    }

    private func armTimer() {
        guard worker == nil, timer == nil, let deadline = schedule.deadline else { return }
        timer = Task { [weak self] in
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            guard let self, !Task.isCancelled, let due = self.schedule.deadline else { return }
            self.timer = nil
            if due > .now { self.armTimer() } else { self.sample() }
        }
    }

    private func sample() {
        guard let selection, worker == nil else { return }
        schedule.consume()
        phase = .sampling
        let session = generation
        worker = Task {
            defer {
                worker = nil
                if generation == session, active {
                    schedule.finished(at: .now)
                    armTimer()
                }
            }
            do {
                let capture = try SelectedDirectoryHistoryCapture(selectedDirectoryURL: selection.url)
                let result = await prepare(capture, selection.scope)
                guard generation == session, !Task.isCancelled else { return }
                guard case let .ready(observation) = result, observation.scope == selection.scope,
                      selection.matches() else { finish(.unknown); return }
                if let latest, Self.unchanged(latest, observation) {
                    phase = .watching
                    return
                }
                guard let token = gate.acquire() else {
                    schedule.note(at: .now)
                    phase = .watching
                    return
                }
                defer { gate.release(token) }
                let current = try await selection.write(observation)
                guard generation == session, !Task.isCancelled else { return }
                if let baseline, let start = baseline.scan.finishedAt, let end = current.scan.finishedAt {
                    guard end.timeIntervalSince(start) >= 1, current.hasSameComparisonScope(as: baseline)
                    else { finish(.unknown); return }
                    comparison = .comparison(current: current, baseline: baseline, actualSpan: end.timeIntervalSince(start))
                } else {
                    baseline = current
                }
                latest = current
                phase = .watching
            } catch {
                if generation == session { finish(error is MonitorStorageFailure ? .storageFailure : .unknown) }
            }
        }
    }

    private static func unchanged(_ previous: ScanSnapshotBatch, _ next: SelectedDirectoryHistoryCapture.Observation) -> Bool {
        guard previous.coverage.rootAllocatedBytes == next.coverage.rootAllocatedBytes,
              previous.directories.count == next.directories.count,
              previous.snapshots.count == next.snapshots.count,
              next.snapshots.count == next.directories.count else { return false }
        var prior = [Data: DirectorySnapshot]()
        for item in previous.snapshots { prior[Data(item.path.utf8)] = item }
        return next.snapshots.allSatisfy { item in
            guard let old = prior[Data(item.path.utf8)] else { return false }
            return old.identity == item.identity && old.allocatedBytes == item.allocatedBytes
        }
    }
}

/// 事件合并最多等 5 秒。每轮结束至少 2 秒后才允许下一轮，采样期间最多保留一轮尾随。
struct MonitorSchedule {
    private var earliest = ContinuousClock.Instant.now
    private var first: ContinuousClock.Instant?
    private(set) var deadline: ContinuousClock.Instant?

    mutating func note(at now: ContinuousClock.Instant) {
        let start = first ?? now
        first = start
        deadline = max(earliest, min(now + .milliseconds(750), start + .seconds(5)))
    }

    mutating func consume() {
        first = nil
        deadline = nil
    }

    mutating func finished(at now: ContinuousClock.Instant) {
        earliest = now + .seconds(2)
        if let deadline { self.deadline = max(earliest, deadline) }
    }
}

private struct MonitorStorageFailure: Error {}

/// 固定原始句柄；同时重开同名路径，避免将改名后仍存活的句柄当作当前目录。
private struct MonitorSelection: Sendable {
    let url: URL
    let support: URL
    let scope: SelectedDirectoryVolumeIdentity
    private let sampler: SelectedDirectorySampler
    private var unavailable: SpaceGuardError { .storageError(reason: "monitor scope unavailable") }

    init(url: URL, support: URL) throws {
        self.url = url
        self.support = support
        sampler = try SelectedDirectorySampler(selectedDirectoryURL: url)
        guard let identity = sampler.historyVolumeIdentity() else {
            throw SpaceGuardError.storageError(reason: "monitor identity unavailable")
        }
        scope = identity
        guard matches() else { throw unavailable }
    }

    func matches() -> Bool {
        guard sampler.historyVolumeIdentity() == scope,
              let current = try? SelectedDirectorySampler(selectedDirectoryURL: url),
              current.historyVolumeIdentity() == scope else { return false }
        // 用设备和 inode 排除历史库及其祖先，覆盖大小写别名和 Data 卷映射。
        var ancestor = GrowthHistoryLocalStore.databaseURL(in: support).deletingLastPathComponent()
        while ancestor.path != "/" {
            var info = stat()
            if stat(ancestor.path, &info) == 0 {
                if sameRoot(info) { return false }
            } else if errno != ENOENT { return false }
            ancestor.deleteLastPathComponent()
        }
        return true
    }

    private func sameRoot(_ info: stat) -> Bool {
        UInt64(UInt32(bitPattern: info.st_dev)) == scope.rootIdentity.volumeID &&
            UInt64(info.st_ino) == scope.rootIdentity.fileID
    }

    func subscribe() throws -> RadarFSEventSubscription {
        let root = scope.rootPath
        var mount = statfs()
        var info = stat()
        guard matches(), lstat(root, &info) == 0, sameRoot(info), statfs(root, &mount) == 0 else { throw unavailable }
        let prefix = withUnsafeBytes(of: &mount.f_mntonname) {
            String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
        }
        let relative: String
        if prefix == "/" { relative = root }
        else if root.utf8.starts(with: (prefix + "/").utf8) {
            relative = String(decoding: root.utf8.dropFirst(prefix.utf8.count), as: UTF8.self)
        } else {
            var mapped = stat()
            guard !prefix.isEmpty, lstat(prefix + root, &mapped) == 0, sameRoot(mapped) else { throw unavailable }
            relative = root
        }
        let radar = try RadarVolumeScope(
            volumeID: RadarFSEvents.journalID(for: info.st_dev), rootPath: root, deviceRelativePath: relative
        )
        return try RadarFSEvents.start(scope: radar, device: info.st_dev, resume: .fromNow)
    }

    func read() async throws -> ScanSnapshotHistoryRead? {
        guard let storage = try GrowthHistoryLocalStore.openReadOnly(in: support) else { return nil }
        let result = try await storage.snapshotHistory(rootPath: scope.rootPath, windowSeconds: 1)
        guard matches() else { throw unavailable }
        switch result {
        case .comparison(let batch, _, _), .baselineUnavailable(let batch, _):
            guard verified(batch) else { return nil }
            return result
        case .currentUnavailable: return nil
        }
    }

    func write(_ observation: SelectedDirectoryHistoryCapture.Observation) async throws -> ScanSnapshotBatch {
        try Task.checkCancellation()
        guard matches() else { throw unavailable }
        let current: ScanSnapshotBatch
        do {
            // 在历史库事务的 128 MiB 硬上限前先暂停；主库和 WAL 保守合计，预留 8 MiB。
            var remaining: Int64 = 120 * 1_048_576
            for suffix in ["", "-wal"] {
                var info = stat()
                let name = GrowthHistoryLocalStore.databaseURL(in: support).path + suffix
                if lstat(name, &info) == 0 {
                    guard info.st_mode & S_IFMT == S_IFREG, info.st_size >= 0, info.st_size < remaining else {
                        throw MonitorStorageFailure()
                    }
                    remaining -= info.st_size
                } else if errno != ENOENT { throw MonitorStorageFailure() }
            }
            let storage = try GrowthHistoryLocalStore.open(in: support)
            try Task.checkCancellation()
            let id = try await storage.saveSelectedHistory(
                rootPath: scope.rootPath, startedAt: observation.startedAt, finishedAt: observation.finishedAt,
                coverage: observation.coverage, directories: observation.directories, snapshots: observation.snapshots
            )
            guard case let .complete(batch) = try await storage.latestSnapshotBatch(rootPath: scope.rootPath),
                  batch.scan.id == id, verified(batch) else { throw unavailable }
            current = batch
        } catch { throw MonitorStorageFailure() }
        guard matches() else { throw unavailable }
        return current
    }

    private func verified(_ batch: ScanSnapshotBatch) -> Bool {
        batch.coverage.rootIdentity == scope.rootIdentity && batch.coverage.volumeUUID == scope.volumeUUID
            && batch.scan.rootPath.utf8.elementsEqual(scope.rootPath.utf8)
            && SelectedDirectoryGrowthRanking.verifiedRoot(batch)
    }
}
