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
    enum Phase { case idle, reading, selected, sampling, watching, stopped, unknown, storageFailure, resumeUnavailable }

    /// 退出期间的中断断档对比：仅包含上次退出前已核验快照与本次重开新基线之间的两端净差。
    struct InterruptionGap {
        let prior: ScanSnapshotBatch
        let resumedBaseline: ScanSnapshotBatch
        let comparison: ScanSnapshotHistoryRead?
    }

    static let maximumEventLossRebuilds = 2

    private(set) var phase: Phase = .idle
    private(set) var path: String?
    private(set) var latest: ScanSnapshotBatch?
    private(set) var comparison: ScanSnapshotHistoryRead?
    private(set) var interruptionGap: InterruptionGap?
    private(set) var rememberOnNextLaunch = false
    private(set) var eventLossOccurred = false
    private(set) var revealRequest = UUID()
    var active: Bool { phase == .sampling || phase == .watching }
    var canSelect: Bool { !active && phase != .reading && worker == nil }
    var canStart: Bool { phase == .selected && !gate.isInFlight }
    var canToggleRemember: Bool { phase == .selected || active }
    var changes: SelectedDirectoryGrowthRanking.Changes? {
        SelectedDirectoryGrowthRanking.changes(comparison, mode: .recent)
    }
    var gapChanges: SelectedDirectoryGrowthRanking.Changes? {
        SelectedDirectoryGrowthRanking.changes(interruptionGap?.comparison, mode: .recent)
    }
    var gapPresence: SelectedDirectoryPresenceChanges? {
        SelectedDirectoryPresenceChanges.from(interruptionGap?.comparison, mode: .recent)
    }

    private let gate: GrowthHistoryCommitGate
    private let support: URL?
    private let prepare: @Sendable (SelectedDirectoryHistoryCapture, SelectedDirectoryVolumeIdentity) async -> SelectedDirectoryHistoryCapture.Preparation
    private var selection: MonitorSelection?
    private var baseline: ScanSnapshotBatch?
    private var pendingResumePrior: ScanSnapshotBatch?
    private var events: RadarFSEventSubscription?
    private var listener: Task<Void, Never>?
    private var subscriptionID = UUID()
    private var worker: Task<Void, Never>?
    private var generation = UUID()
    private var schedule = MonitorSchedule()
    private var timer: Task<Void, Never>?
    private var eventLossRebuildCount = 0
    private var didAttemptResume = false
    private var hasPendingSavedResume = false
    private(set) var resumeRevocationFailed = false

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
            // 替换已选目录前以磁盘确认不存在或成功撤销为准，不依赖内存标志。
            guard clearResumeConfig() else {
                resumeRevocationFailed = true
                finish(.storageFailure)
                return
            }
            rememberOnNextLaunch = false
            resumeRevocationFailed = false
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

    /// 显式勾选或取消「下次打开继续」。
    /// 取消会立即撤销磁盘配置；若撤销失败则如实报告失败，绝不显示为已撤销。
    func setRememberOnNextLaunch(_ enabled: Bool) {
        if !enabled {
            let cleared = clearResumeConfig()
            if cleared {
                rememberOnNextLaunch = false
                resumeRevocationFailed = false
            } else {
                resumeRevocationFailed = true
            }
            return
        }
        guard canToggleRemember else { return }
        rememberOnNextLaunch = true
        resumeRevocationFailed = false
        guard active, baseline != nil, let selection, let latest else { return }
        guard selection.matches() else {
            let cleared = clearResumeConfig()
            if cleared {
                finish(.unknown)
            } else {
                resumeRevocationFailed = true
                finish(.storageFailure)
            }
            return
        }
        guard persistResumeConfig(selection: selection, batch: latest) else {
            let cleared = clearResumeConfig()
            resumeRevocationFailed = !cleared
            finish(.storageFailure)
            return
        }
    }

    /// 撤销此前未能成功删除的续跑配置；成功才清除失败提示并转入已停止状态。
    func retryRevokeResumeConfig() {
        guard clearResumeConfig() else {
            resumeRevocationFailed = true
            return
        }
        rememberOnNextLaunch = false
        hasPendingSavedResume = false
        resumeRevocationFailed = false
        if phase == .storageFailure {
            phase = .stopped
        }
    }

    /// App 启动时最多执行一次的单目录续跑复核；任一校验失败均零遍历并提示重新选择。
    func resumeIfRemembered() async {
        guard !didAttemptResume, phase == .idle, canSelect else { return }
        didAttemptResume = true
        guard let support else { return }

        let loaded = SelectedDirectoryMonitorResumeStore.load(in: support)
        let record: SelectedDirectoryMonitorResumeRecord
        switch loaded {
        case .absent:
            return
        case .invalid:
            finish(.resumeUnavailable)
            return
        case .loaded(let value):
            hasPendingSavedResume = true
            record = value
        }

        finish(.reading)
        let session = generation
        do {
            guard let resolvedURL = SelectedDirectoryMonitorResumeStore.resolveBookmark(record.bookmarkData),
                  Data(resolvedURL.path.utf8) == record.rootPathUTF8 else {
                finish(.resumeUnavailable)
                return
            }
            let selected = try MonitorSelection(url: resolvedURL, support: support)
            guard selected.scope.volumeUUID == record.volumeUUID,
                  selected.scope.rootIdentity.volumeID == record.deviceID,
                  selected.scope.rootIdentity.fileID == record.rootFileID,
                  selected.birthTime == record.rootBirthTime,
                  Data(selected.scope.rootPath.utf8) == record.rootPathUTF8 else {
                finish(.resumeUnavailable)
                return
            }
            guard let prior = try await selected.readVerifiedSnapshot(
                scanID: record.baselineScanID,
                expectedFinishedAt: record.baselineFinishedAt
            ) else {
                if generation == session { finish(.resumeUnavailable) }
                return
            }
            guard generation == session else { return }
            guard selected.matches(), !gate.isInFlight else {
                finish(.resumeUnavailable)
                return
            }
            let source = try selected.subscribe()
            selection = selected
            path = selected.scope.rootPath
            rememberOnNextLaunch = true
            pendingResumePrior = prior
            interruptionGap = nil
            eventLossOccurred = false
            eventLossRebuildCount = 0
            latest = nil
            comparison = nil
            baseline = nil
            attach(source, session: session)
            sample()
        } catch {
            if generation == session { finish(.resumeUnavailable) }
        }
    }

    func start() {
        guard canStart, let selection else { return }
        do {
            let source = try selection.subscribe()
            let session = generation
            interruptionGap = nil
            pendingResumePrior = nil
            eventLossOccurred = false
            eventLossRebuildCount = 0
            attach(source, session: session)
            latest = nil
            comparison = nil
            baseline = nil
            sample()
        } catch { finish(.unknown) }
    }

    func stop() {
        let cleared = clearResumeConfig()
        if cleared {
            rememberOnNextLaunch = false
            resumeRevocationFailed = false
            finish(.stopped)
        } else {
            // 撤销未落盘时不得显示已安全撤销，转入存储失败状态并保留真实记忆标志。
            resumeRevocationFailed = true
            finish(.storageFailure)
        }
    }

    private func attach(_ source: RadarFSEventSubscription, session: UUID) {
        let token = UUID()
        subscriptionID = token
        events = source
        listener = Task { [weak self] in
            for await signal in source.signals {
                guard let self, self.generation == session, self.subscriptionID == token else { return }
                self.receive(signal)
            }
            if let self, self.generation == session, self.subscriptionID == token {
                self.finish(.unknown)
            }
        }
    }

    private func finish(_ terminal: Phase) {
        generation = UUID()
        subscriptionID = UUID()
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
        pendingResumePrior = nil
        eventLossRebuildCount = 0
        if terminal != .stopped {
            latest = nil
            comparison = nil
            interruptionGap = nil
            eventLossOccurred = false
        }
        if terminal == .unknown || terminal == .storageFailure {
            if rememberOnNextLaunch || hasPendingSavedResume || resumeRevocationFailed {
                let cleared = clearResumeConfig()
                if cleared {
                    rememberOnNextLaunch = false
                    resumeRevocationFailed = false
                } else {
                    resumeRevocationFailed = true
                }
            } else {
                rememberOnNextLaunch = false
            }
        } else if terminal == .resumeUnavailable {
            rememberOnNextLaunch = false
        }
        phase = terminal
    }

    @discardableResult
    private func clearResumeConfig() -> Bool {
        guard let support else { return false }
        switch SelectedDirectoryMonitorResumeStore.clear(in: support) {
        case .cleared:
            hasPendingSavedResume = false
            return true
        case .failed:
            return false
        }
    }

    private func persistResumeConfig(selection: MonitorSelection, batch: ScanSnapshotBatch) -> Bool {
        guard let support,
              let finishedAt = batch.scan.finishedAt,
              finishedAt.timeIntervalSince1970.isFinite,
              let bookmarkData = try? SelectedDirectoryMonitorResumeStore.createMinimalBookmark(for: selection.url) else {
            return false
        }
        let record = SelectedDirectoryMonitorResumeRecord(
            version: SelectedDirectoryMonitorResumeRecord.currentVersion,
            bookmarkData: bookmarkData,
            rootPathUTF8: Data(selection.scope.rootPath.utf8),
            volumeUUID: selection.scope.volumeUUID,
            deviceID: selection.scope.rootIdentity.volumeID,
            rootFileID: selection.scope.rootIdentity.fileID,
            rootBirthTime: selection.birthTime,
            baselineScanID: batch.scan.id,
            baselineFinishedAtSince1970: finishedAt.timeIntervalSince1970
        )
        do {
            try SelectedDirectoryMonitorResumeStore.save(record, in: support)
            hasPendingSavedResume = true
            return true
        } catch {
            return false
        }
    }

    func receive(_ signal: RadarSignal) {
        guard active, let path else { return }
        switch signal {
        case .historyLost:
            handleEventLoss()
        case let .changes(batch):
            guard !batch.isEmpty,
                  batch.allSatisfy({ $0.path.utf8.elementsEqual(path.utf8) || $0.path.utf8.starts(with: (path + "/").utf8) })
            else { finish(.unknown); return }
            schedule.note(at: .now)
            armTimer()
        }
    }

    /// 已有完整基线且未超出重建上限时，明确标记事件丢失并有限次重新订阅重测；否则停止并标为未知。
    private func handleEventLoss() {
        guard baseline != nil,
              let selection,
              eventLossRebuildCount < Self.maximumEventLossRebuilds,
              selection.matches() else {
            finish(.unknown)
            return
        }
        eventLossOccurred = true
        eventLossRebuildCount += 1
        let oldListener = listener
        let oldEvents = events
        listener = nil
        events = nil
        // 先轮换订阅身份，确保旧流结束回调绝不会误停即将安装的新订阅。
        subscriptionID = UUID()
        oldListener?.cancel()
        oldEvents?.cancel()
        do {
            let source = try selection.subscribe()
            attach(source, session: generation)
            schedule.note(at: .now)
            armTimer()
        } catch {
            finish(.unknown)
        }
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
                if let prior = pendingResumePrior, let priorEnd = prior.scan.finishedAt {
                    let elapsed = Date().timeIntervalSince(priorEnd)
                    if elapsed >= 0 && elapsed < 1.05 {
                        let remainingMilliseconds = Int(((1.05 - elapsed) * 1_000).rounded(.up))
                        try await Task.sleep(for: .milliseconds(max(1, remainingMilliseconds)))
                    }
                    guard generation == session, !Task.isCancelled else { return }
                    guard selection.matches() else { finish(.unknown); return }
                }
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
                if let prior = pendingResumePrior {
                    pendingResumePrior = nil
                    let gapComparison: ScanSnapshotHistoryRead?
                    if let start = prior.scan.finishedAt,
                       let end = current.scan.finishedAt,
                       current.hasSameComparisonScope(as: prior),
                       end.timeIntervalSince(start) >= 1 {
                        gapComparison = .comparison(current: current, baseline: prior, actualSpan: end.timeIntervalSince(start))
                    } else {
                        gapComparison = nil
                    }
                    interruptionGap = InterruptionGap(
                        prior: prior,
                        resumedBaseline: current,
                        comparison: gapComparison
                    )
                    baseline = current
                    comparison = nil
                } else if let baseline, let start = baseline.scan.finishedAt, let end = current.scan.finishedAt {
                    guard end.timeIntervalSince(start) >= 1, current.hasSameComparisonScope(as: baseline)
                    else { finish(.unknown); return }
                    comparison = .comparison(current: current, baseline: baseline, actualSpan: end.timeIntervalSince(start))
                } else {
                    baseline = current
                }
                latest = current
                if rememberOnNextLaunch && generation == session && !Task.isCancelled {
                    guard persistResumeConfig(selection: selection, batch: current) else {
                        let cleared = clearResumeConfig()
                        resumeRevocationFailed = !cleared
                        finish(.storageFailure)
                        return
                    }
                }
                phase = .watching
            } catch {
                if error is CancellationError { return }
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
    let birthTime: MonitorRootBirthTime
    private let sampler: SelectedDirectorySampler
    private var unavailable: SpaceGuardError { .storageError(reason: "monitor scope unavailable") }

    init(url: URL, support: URL) throws {
        self.url = url
        self.support = support
        sampler = try SelectedDirectorySampler(selectedDirectoryURL: url)
        guard let identity = sampler.historyVolumeIdentity(),
              let birth = Self.readRootBirthTime(at: identity.rootPath, expected: identity.rootIdentity) else {
            throw SpaceGuardError.storageError(reason: "monitor identity unavailable")
        }
        scope = identity
        birthTime = birth
        guard matches() else { throw unavailable }
    }

    func matches() -> Bool {
        guard sampler.historyVolumeIdentity() == scope,
              let current = try? SelectedDirectorySampler(selectedDirectoryURL: url),
              current.historyVolumeIdentity() == scope,
              Self.readRootBirthTime(at: scope.rootPath, expected: scope.rootIdentity) == birthTime else { return false }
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

    private static func readRootBirthTime(at path: String, expected: FileIdentity) -> MonitorRootBirthTime? {
        let fd = Darwin.open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0,
              info.st_mode & S_IFMT == S_IFDIR,
              UInt64(UInt32(bitPattern: info.st_dev)) == expected.volumeID,
              UInt64(info.st_ino) == expected.fileID else {
            return nil
        }
        let birth = MonitorRootBirthTime(
            seconds: Int64(info.st_birthtimespec.tv_sec),
            nanoseconds: Int64(info.st_birthtimespec.tv_nsec)
        )
        return birth.isValid ? birth : nil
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

    /// 续跑前只读核验上次保存的基线快照 ID、完成时间、根身份与最新批次一致性。
    func readVerifiedSnapshot(scanID: Int64, expectedFinishedAt: Date) async throws -> ScanSnapshotBatch? {
        guard let storage = try GrowthHistoryLocalStore.openReadOnly(in: support) else { return nil }
        guard case let .complete(batch) = try await storage.snapshotBatch(scanID: scanID),
              verified(batch),
              batch.scan.id == scanID,
              batch.scan.finishedAt?.timeIntervalSince1970 == expectedFinishedAt.timeIntervalSince1970,
              case let .complete(latest) = try await storage.latestSnapshotBatch(rootPath: scope.rootPath),
              latest.scan.id == scanID,
              matches() else {
            return nil
        }
        return batch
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

/// 页面独占一次查询，不持有采集或提交能力；主窗口关闭后不影响菜单中的守护。
@MainActor @Observable
final class MonitorHistory {
    struct Anchor: Equatable {
        let generation: UUID
        let subscription: UUID
        let scope: SelectedDirectoryVolumeIdentity
        let id: Int64
        let end: Date
        let bytes: Int64
        let minimum: Int64
    }

    struct Report {
        let period: SelectedDirectoryOverviewController.ComparisonPeriod
        let end: Date
        let branches: MonitorGrowthBranches?
        let laterOnly: [SelectedDirectoryPresenceChanges.Row]?

        /// 缺少完整存在性证据时不能把未知当作空列表；也不拿后次占用补作净差。
        static func laterRows(
            from result: ScanSnapshotHistoryRead, window: GrowthTimeWindow
        ) -> [SelectedDirectoryPresenceChanges.Row]? {
            guard case let .compared(changes) = SelectedDirectoryPresenceChanges.from(result, window: window)
            else { return nil }
            return Array(changes.appeared(in: .allocated).prefix(5))
        }
    }

    enum State {
        case closed, loading, unavailable, stale, ready(Report)
    }

    typealias Reader = @Sendable (StorageActor, String, TimeInterval) async throws -> ScanSnapshotHistoryRead
    private let reader: Reader
    private var anchor: Anchor?
    private var answer: State = .closed
    private(set) var window = GrowthTimeWindow.oneHour
    @ObservationIgnored private var token = UUID()
    @ObservationIgnored private var pending: Task<Void, Never>?

    init(reader: @escaping Reader = MonitorHistory.read) { self.reader = reader }

    private nonisolated static func read(
        _ storage: StorageActor, _ root: String, _ seconds: TimeInterval
    ) async throws -> ScanSnapshotHistoryRead {
        try await storage.snapshotHistory(rootPath: root, windowSeconds: seconds)
    }

    var expanded: Bool { anchor != nil }

    func state(on monitor: SelectedDirectoryMonitor) -> State {
        guard let anchor else { return .closed }
        guard monitor.historyAnchor == anchor else { return .stale }
        return answer
    }

    @discardableResult
    func request(_ choice: GrowthTimeWindow, on monitor: SelectedDirectoryMonitor) -> Task<Void, Never>? {
        close()
        guard monitor.canReadHistory, let start = monitor.historyAnchor else { return nil }
        window = choice
        anchor = start
        answer = .loading
        let requestID = token
        let operation = Task { [weak self, reader] in
            let report = await monitor.historyReport(for: start, window: choice, reader: reader)
            guard let self, token == requestID else { return }
            pending = nil
            guard !Task.isCancelled, monitor.historyAnchor == start, monitor.canReadHistory else {
                answer = .stale
                return
            }
            answer = report.map(State.ready) ?? .unavailable
        }
        pending = operation
        return operation
    }

    func close() {
        pending?.cancel()
        pending = nil
        token = UUID()
        anchor = nil
        answer = .closed
    }
}

extension SelectedDirectoryMonitor {
    var historyAnchor: MonitorHistory.Anchor? {
        guard active, let selection, let latest, let end = latest.scan.finishedAt else { return nil }
        return .init(generation: generation, subscription: subscriptionID, scope: selection.scope,
                     id: latest.scan.id, end: end, bytes: latest.coverage.rootAllocatedBytes,
                     minimum: latest.coverage.minimumAllocatedBytes)
    }

    var canReadHistory: Bool { phase == .watching && historyAnchor != nil && !gate.isInFlight }

    fileprivate func historyReport(
        for anchor: MonitorHistory.Anchor, window: GrowthTimeWindow, reader: MonitorHistory.Reader
    ) async -> MonitorHistory.Report? {
        guard !Task.isCancelled, canReadHistory, anchor == historyAnchor, let selection else { return nil }
        return try? await selection.history(anchor: anchor, window: window, reader: reader)
    }
}

private extension MonitorSelection {
    /// 在界面线程外核验当前选根、只读账本及两端度量，不重选目录或准备采集。
    func history(
        anchor: MonitorHistory.Anchor, window: GrowthTimeWindow, reader: MonitorHistory.Reader
    ) async throws -> MonitorHistory.Report? {
        guard !Task.isCancelled, matches(), let store = try GrowthHistoryLocalStore.openReadOnly(in: support)
        else { return nil }
        try Task.checkCancellation()
        let result = try await reader(store, scope.rootPath, window.timeInterval)
        guard !Task.isCancelled, case let .comparison(current, baseline, span) = result,
              verified(current), verified(baseline),
              current.scan.id == anchor.id, current.scan.finishedAt == anchor.end,
              current.coverage.rootAllocatedBytes == anchor.bytes,
              current.coverage.minimumAllocatedBytes == anchor.minimum,
              current.hasSameComparisonScope(as: baseline),
              let time = baseline.scan.finishedAt,
              span.isFinite, span >= window.timeInterval, anchor.end.timeIntervalSince(time) == span
        else { return nil }

        let period = SelectedDirectoryOverviewController.ComparisonPeriod(
            rootDeltaBytes: anchor.bytes - baseline.coverage.rootAllocatedBytes,
            baselineAt: time, actualSpan: span,
            isOlderThanWindow: span > window.timeInterval * SnapshotDiffEngine.staleBaselineRatioThreshold
        )
        let branches = MonitorGrowthBranches(result)
        let laterOnly = MonitorHistory.Report.laterRows(from: result, window: window)
        guard !Task.isCancelled, matches() else { return nil }
        return .init(period: period, end: anchor.end, branches: branches, laterOnly: laterOnly)
    }
}
