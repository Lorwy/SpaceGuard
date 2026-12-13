import AppKit
import Darwin
import Foundation
import Observation
import SpaceGuardCore
import SpaceGuardScanner
import SpaceGuardStorage
import SwiftUI

/// 正式入口默认展示目录守护，手动快照与示例显式分开。
struct GrowthExamplePage: View {
    let fdaChecker: FDAChecker
    let localization: LocalizationController

    @State private var scenario: InsightExampleScenario = .standard
    @State private var viewModel: GrowthDiffViewModel
    let monitor: SelectedDirectoryMonitor
    private enum Tab { case monitor, manual, example }
    @State private var tab = Tab.monitor
    @State private var history = GrowthHistoryController(commitGate: .pageWrites)
    @State private var folderPanel: NSOpenPanel?

    init(
        monitor: SelectedDirectoryMonitor = SelectedDirectoryMonitor(),
        fdaChecker: FDAChecker,
        localization: LocalizationController
    ) {
        self.monitor = monitor
        self.fdaChecker = fdaChecker
        self.localization = localization
        let initial = InsightExampleDataset.payload(for: .standard)
        _viewModel = State(
            initialValue: GrowthDiffViewModel(
                historicalBatches: initial.historicalBatches,
                currentBatch: initial.currentBatch,
                recentItems: initial.recentItems,
                selectedWindow: .twentyFourHours,
                referenceDate: initial.referenceDate
            )
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            let english = localization.effectiveLocaleIdentifier.hasPrefix("en")
            Picker("", selection: $tab) {
                Text(english ? "Monitor" : "空间守护").tag(Tab.monitor)
                Text(text("title")).tag(Tab.manual)
                Text(text("example")).tag(Tab.example)
            }.pickerStyle(.segmented).labelsHidden().padding(12)
            switch tab {
            case .monitor:
                SelectedDirectoryMonitorView(monitor: monitor, english: english)
                if let fdaNoticeSection { fdaNoticeSection.padding(.horizontal, 20) }
            case .manual: liveHistory
            case .example: exampleContent
            }
        }
        .onChange(of: monitor.revealRequest) { _, _ in tab = .monitor }
        .onChange(of: tab) { _, next in if next != .manual { dismissSelection() } }
        .onDisappear { dismissSelection() }
    }

    /// 示例增长页固定使用被动只读说明模式，不暴露 FDA 操作入口。
    static let fdaPresentationMode: LocalFDAPresentationMode = .passiveNoticeOnly

    /// 生产渲染实际消费的本机权限被动说明组件（无覆盖缺口时为 `nil`）。
    var fdaNoticeSection: LocalFDAGuideSection? {
        guard MainWindowView.shouldShowFDAGuide(for: .growth, fdaChecker: fdaChecker) else {
            return nil
        }
        return LocalFDAGuideSection(
            fdaChecker: fdaChecker,
            localization: localization,
            mode: Self.fdaPresentationMode
        )
    }

    private var exampleContent: some View {
        VStack(alignment: .leading, spacing: 0) {
            InsightExampleBanner(
                title: localization.text(AppDestination.growth.titleKey),
                scenario: $scenario
            )

            if let fdaNoticeSection {
                fdaNoticeSection
                    .padding(.horizontal, 20)
                    .padding(.top, 12)
                Divider()
                    .padding(.top, 10)
            }

            GrowthDiffView(viewModel: viewModel, presentation: .example)
        }
        .onChange(of: scenario) { _, nextScenario in
            let payload = InsightExampleDataset.payload(for: nextScenario)
            viewModel.updateData(
                historicalBatches: payload.historicalBatches,
                currentBatch: payload.currentBatch,
                recentItems: payload.recentItems,
                referenceDate: payload.referenceDate
            )
        }
    }

    private var liveHistory: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text(text("title")).font(.title2.bold())
                Text(text("privacy")).foregroundStyle(.secondary)
                HStack {
                    Button(text("select")) { chooseDirectory() }
                        .disabled(folderPanel != nil || !history.canSelect)
                    Button(text("viewSaved")) { Task { await history.viewSavedHistory() } }
                        .disabled(!history.canUseSelection)
                    Button(text("save")) { Task { await history.captureAndSave() } }
                        .buttonStyle(.borderedProminent)
                        .disabled(!history.canUseSelection || monitor.active)
                    if history.canCancel {
                        Button(text("cancel")) { history.cancel() }
                    }
                }
                if let path = history.selectedRootPath {
                    Text(path).textSelection(.enabled).font(.callout.monospaced())
                }
                Text(text(history.phase.rawValue)).foregroundStyle(.secondary)
                if history.phase == .capturing || history.phase == .cancelling || history.isCommitInFlight || history.phase == .readingSaved {
                    ProgressView().controlSize(.small)
                }
                if history.isCommitInFlight, history.phase != .saving {
                    Text(localization.effectiveLocaleIdentifier.hasPrefix("en")
                         ? "A previous save is finishing. New history operations are paused."
                         : "上一笔保存正在收尾，暂不能开始新的历史操作。")
                        .foregroundStyle(.secondary)
                }

                if history.phase == .saved || history.phase == .historyLoaded {
                    GrowthHistoryModePicker(
                        history: history, title: text("window"),
                        isEnglish: localization.effectiveLocaleIdentifier.hasPrefix("en")
                    )
                    historyResult
                }
                Divider()
                SelectedDirectoryFileObservationView(
                    isEnglish: localization.effectiveLocaleIdentifier.hasPrefix("en")
                )
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder private var historyResult: some View {
        switch history.result {
        case let .comparison(current, baseline, span):
            captured(current)
            if let date = baseline.scan.finishedAt {
                LabeledContent(text("baseline")) { observationTime(date) }
            }
            LabeledContent(text("span")) { Text(elapsed(span)) }
            LabeledContent(text("delta")) {
                Text(GrowthDiffViewModel.formatDeltaBytes(
                    current.coverage.rootAllocatedBytes - baseline.coverage.rootAllocatedBytes
                ))
            }
            if let changes = history.directoryChanges {
                SelectedDirectoryGrowthRankingView(
                    changes: changes, isEnglish: localization.effectiveLocaleIdentifier.hasPrefix("en")
                )
            }
        case let .baselineUnavailable(current, _):
            captured(current)
            unavailableNotice
        case .currentUnavailable:
            unavailableNotice
        case nil:
            if history.savedReadFailed {
                GrowthSavedReadFeedback(isEnglish: localization.effectiveLocaleIdentifier.hasPrefix("en")) {
                    Task { await history.retrySavedRead() }
                }
            } else {
                Text(text("reading"))
            }
        }
        if let changes = history.presenceChanges {
            SelectedDirectoryPresenceChangesView(
                changes: changes, isEnglish: localization.effectiveLocaleIdentifier.hasPrefix("en")
            )
        }
    }

    private var unavailableNotice: some View {
        GrowthHistoryUnavailableNotice(
            result: history.result, isEnglish: localization.effectiveLocaleIdentifier.hasPrefix("en"),
            recent: history.recent
        )
    }

    private func captured(_ batch: ScanSnapshotBatch) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if let date = batch.scan.finishedAt {
                LabeledContent(text("captured")) { observationTime(date) }
            }
            LabeledContent(text("rootBytes")) {
                Text(GrowthDiffViewModel.formatBytes(batch.coverage.rootAllocatedBytes))
            }
        }
    }

    private func observationTime(_ date: Date) -> Text {
        if history.recent {
            return Text(date, format: .dateTime.year().month().day().hour().minute().second())
        }
        return Text(date, format: .dateTime)
    }

    private func elapsed(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds > 0, seconds < 100 * 365 * 86_400 else { return text("unknownBaseline") }
        if history.recent {
            return GrowthHistoryModePicker.spanText(seconds, isEnglish: localization.effectiveLocaleIdentifier.hasPrefix("en"))
        }
        let formatter = DateComponentsFormatter()
        var calendar = Calendar.current
        calendar.locale = localization.locale
        formatter.calendar = calendar
        formatter.allowedUnits = [.day, .hour, .minute]
        formatter.unitsStyle = .abbreviated
        return formatter.string(from: seconds) ?? text("unknownBaseline")
    }

    private func chooseDirectory() {
        guard folderPanel == nil, history.canSelect else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.resolvesAliases = false
        panel.prompt = text("select")
        folderPanel = panel
        panel.begin { response in
            guard folderPanel === panel else { return }
            folderPanel = nil
            guard response == .OK, let url = panel.url else { return }
            history.select(url)
        }
    }

    private func dismissSelection() {
        let presentedPanel = folderPanel
        folderPanel = nil
        presentedPanel?.cancel(nil)
        history.leaveHistory()
    }

    private func text(_ key: String) -> String { localization.text("growth.history." + key) }
}

/// 保存成功后的回读异常，与缺少历史快照分开显示。
struct GrowthSavedReadFeedback: View {
    let isEnglish: Bool
    let onRetry: () -> Void

    var message: String {
        isEnglish ? "Snapshot saved, but it could not be read." : "快照已保存，暂时无法读取。"
    }

    var retryTitle: String { isEnglish ? "Retry reading" : "重试读取" }

    var body: some View {
        Text(message).foregroundStyle(.secondary)
        Button(retryTitle, action: onRetry)
    }
}

/// 最近模式仅改变已有历史查询的截止时间，不扩展通用窗口或接入采集。
enum GrowthHistoryMode: Equatable {
    case fixed(GrowthTimeWindow)
    case recent

    var minimumSpan: TimeInterval {
        switch self {
        case .fixed(let window): window.timeInterval
        case .recent: 1
        }
    }
}

struct GrowthHistoryModePicker: View {
    @Bindable var history: GrowthHistoryController
    let title: String
    let isEnglish: Bool

    var body: some View {
        VStack(alignment: .leading) {
            Toggle(isEnglish ? "Most recent comparable snapshot" : "最近可比较快照", isOn: $history.recent)
            if history.recent {
                Text(isEnglish
                     ? "At least 1 second apart. Unverified snapshots may be skipped."
                     : "两次观察至少相隔 1 秒，无法核实的快照可能被跳过。")
                    .foregroundStyle(.secondary)
            } else {
                Picker(title, selection: $history.window) {
                    ForEach(GrowthTimeWindow.allCases) { window in Text(window.shortLabel).tag(window) }
                }
                .pickerStyle(.segmented)
            }
        }
        .onChange(of: history.mode) { _, _ in Task { await history.refresh() } }
    }

    static func spanText(_ seconds: TimeInterval, isEnglish: Bool) -> String {
        let value = seconds.formatted(.number.precision(.fractionLength(0...3)).locale(Locale(identifier: isEnglish ? "en" : "zh_CN")))
        return value + (isEnglish ? " s" : " 秒")
    }
}

/// 历史已读出的结构化证据，不等于账本打不开。这里只解释比较状态，不修改读取流程。
struct GrowthHistoryUnavailableNotice: View {
    let result: ScanSnapshotHistoryRead?
    let isEnglish: Bool
    var recent = false

    var body: some View {
        if let message { Text(message).foregroundStyle(.secondary) }
    }

    var message: String? {
        switch result {
        case .currentUnavailable(let current):
            switch current {
            case .noScan:
                word("没有可用的当前快照，无法比较。若还未采集，可先采集一次。",
                     "No current snapshot is available to compare. If none has been captured, capture one first.")
            case .unverified:
                word("最新快照的目录、卷或覆盖证据无法核验；未回退到旧快照。可重新选择当前本机目录，再采集。",
                     "The latest snapshot's folder, volume or coverage could not be verified; no older snapshot was substituted. You can reselect the local folder and capture again.")
            case .incomplete:
                word("最新快照的覆盖不完整；未回退到旧快照。可选覆盖范围更小的本机目录，采集能完整覆盖的快照。",
                     "The latest snapshot has incomplete coverage; no older snapshot was substituted. Try a smaller local folder you can capture completely.")
            case .overLimit:
                word("最新快照超过读取上限，无法完整比较；未回退到旧快照。可选较小的本机目录重新建立基线。",
                     "The latest snapshot exceeds the read limit; no older snapshot was substituted. Start a new baseline with a smaller local folder.")
            case .complete:
                word("当前快照没有可用的比较结果。", "No comparison result is available for the current snapshot.")
            }
        case .baselineUnavailable(_, let reason):
            switch reason {
            case .noAttemptAtCutoff:
                if recent {
                    word("尚无与当前快照至少相隔 1 秒的旧快照。请稍后再为同一目录采集一次。",
                         "No earlier snapshot is at least 1 second apart. Capture this folder again later.")
                } else {
                    word("尚无早于所选窗口的有效快照。可缩短窗口，或经过所选时长后再采集。",
                         "No snapshot is old enough for this window. Choose a shorter window, or capture again after the selected interval.")
                }
            case .noVerifiedComparableScope:
                word("历史快照的目录、卷或测量范围与当前无法核验为一致。请对同一目录和卷建立新的比较基线。",
                     "Historical snapshots could not be verified against the current folder, volume or scope. Start a new baseline for the same folder and volume.")
            case .retentionOrCoverageLost:
                word("旧快照的记录或覆盖证据不完整。当前占用仍可信，但需新的完整快照才能做之后的比较。",
                     "The older snapshot lacks records or complete coverage. Current usage is verified, but a new complete snapshot is needed for a future comparison.")
            case .priorAttemptLimit, .proofAttemptLimit, .batchMemberLimit:
                word("历史记录超过本次可核验的读取上限。当前占用仍可信；可切换比较窗口，或为较小目录建立新基线。",
                     "The historical records exceed this comparison's verification limit. Current usage is verified. Try another window or start a baseline for a smaller folder.")
            }
        case .comparison, nil:
            nil
        }
    }

    private func word(_ chinese: String, _ english: String) -> String { isEnglish ? english : chinese }
}

/// 只协调真实增长历史页跨重挂载的单飞提交，不改变账本或其它宿主的权限。
@MainActor @Observable
final class GrowthHistoryCommitGate {
    static let pageWrites = GrowthHistoryCommitGate()
    private var owner: UUID?

    var isInFlight: Bool { owner != nil }

    func acquire() -> UUID? {
        guard owner == nil else { return nil }
        let token = UUID()
        owner = token
        return token
    }

    func release(_ token: UUID) {
        if owner == token { owner = nil }
    }
}

@MainActor @Observable
final class GrowthHistoryController {
    enum Phase: String {
        case idle, opening, selected, capturing, cancelling, saving, saved, unavailable, failed, cancelled
        case readingSaved, historyLoaded, historyNoRecords, historyUnavailable, historyPermissionDenied
    }

    private(set) var phase: Phase = .idle
    private(set) var selectedRootPath: String?
    private(set) var result: ScanSnapshotHistoryRead?
    private(set) var savedReadFailed = false
    var isCommitInFlight: Bool { commitGate.isInFlight }
    var window: GrowthTimeWindow = .oneHour {
        didSet { if oldValue != window { invalidateComparison() } }
    }
    var recent = false {
        didSet { if oldValue != recent { invalidateComparison() } }
    }
    var mode: GrowthHistoryMode { recent ? .recent : .fixed(window) }

    private func invalidateComparison() {
        refreshGeneration &+= 1
        result = nil
        savedReadFailed = false
    }

    /// 与现有已选目录/窗口的结果共用同一状态，不另存可能过期的排行。
    var directoryChanges: SelectedDirectoryGrowthRanking.Changes? {
        SelectedDirectoryGrowthRanking.changes(result, mode: mode)
    }

    var directoryRanking: SelectedDirectoryGrowthRanking? { directoryChanges?.growth }

    var presenceChanges: SelectedDirectoryPresenceChanges? {
        SelectedDirectoryPresenceChanges.from(result, mode: mode)
    }

    private let openStore: @Sendable () throws -> StorageActor
    private let openReadOnlyStore: @Sendable () throws -> StorageActor?
    private let prepareCapture: @Sendable (SelectedDirectoryHistoryCapture) async -> SelectedDirectoryHistoryCapture.Preparation
    private let readHistory: @Sendable (StorageActor, String, TimeInterval) async throws -> ScanSnapshotHistoryRead
    private let commitGate: GrowthHistoryCommitGate
    @ObservationIgnored private var selection: SelectedDirectoryHistoryCapture?
    @ObservationIgnored private var activeCapture: Task<SelectedDirectoryHistoryCapture.Preparation, Never>?
    @ObservationIgnored private var activeCaptureID: UUID?
    @ObservationIgnored private var store: StorageActor?
    @ObservationIgnored private var savedScope: SelectedDirectoryVolumeIdentity?
    @ObservationIgnored private var inFlightWriterReads = 0
    @ObservationIgnored private var writerReleaseWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    @ObservationIgnored private var historySampler: SelectedDirectorySampler?
    @ObservationIgnored private var historyStore: StorageActor?
    @ObservationIgnored private var activeHistoryRead: Task<(SelectedDirectoryVolumeIdentity, StorageActor?), any Error>?
    @ObservationIgnored private var refreshGeneration: UInt64 = 0
    @ObservationIgnored private var generation: UInt64 = 0

    init(
        openStore: @escaping @Sendable () throws -> StorageActor = { try GrowthHistoryLocalStore.open() },
        openReadOnlyStore: @escaping @Sendable () throws -> StorageActor? = { try GrowthHistoryLocalStore.openReadOnly() },
        prepareCapture: @escaping @Sendable (SelectedDirectoryHistoryCapture) async -> SelectedDirectoryHistoryCapture.Preparation = {
            await $0.prepare()
        },
        readHistory: @escaping @Sendable (StorageActor, String, TimeInterval) async throws -> ScanSnapshotHistoryRead =
            GrowthHistoryController.readSnapshotHistory,
        commitGate: GrowthHistoryCommitGate = GrowthHistoryCommitGate()
    ) {
        self.openStore = openStore
        self.openReadOnlyStore = openReadOnlyStore
        self.prepareCapture = prepareCapture
        self.readHistory = readHistory
        self.commitGate = commitGate
    }

    private nonisolated static func readSnapshotHistory(
        _ store: StorageActor, _ rootPath: String, _ windowSeconds: TimeInterval
    ) async throws -> ScanSnapshotHistoryRead {
        try await store.snapshotHistory(rootPath: rootPath, windowSeconds: windowSeconds)
    }

    var canSelect: Bool { phase != .opening && phase != .capturing && phase != .cancelling && phase != .saving }
    var canCancel: Bool {
        phase == .opening || phase == .selected || phase == .capturing || phase == .readingSaved || phase == .historyLoaded
    }
    var canUseSelection: Bool {
        !isCommitInFlight && selection != nil
            && [.selected, .historyLoaded, .historyNoRecords, .historyUnavailable, .historyPermissionDenied].contains(phase)
    }

    func select(_ url: URL?) {
        guard let url, canSelect else { return }
        generation &+= 1
        refreshGeneration &+= 1
        savedReadFailed = false
        activeHistoryRead?.cancel()
        activeHistoryRead = nil
        selection = nil
        historySampler = nil
        historyStore = nil
        store = nil
        savedScope = nil
        result = nil
        selectedRootPath = nil
        phase = .opening
        do {
            // 与选择确认同一同步步骤持有根句柄；保存时不再用路径打开该目录。
            selection = try SelectedDirectoryHistoryCapture(selectedDirectoryURL: url)
            historySampler = try? SelectedDirectorySampler(selectedDirectoryURL: url)
            selectedRootPath = url.path
            phase = .selected
        } catch {
            phase = .unavailable
        }
    }

    func cancel() {
        guard canCancel else { return }
        generation &+= 1
        refreshGeneration &+= 1
        savedReadFailed = false
        activeCapture?.cancel()
        activeHistoryRead?.cancel()
        activeHistoryRead = nil
        selection = nil
        historySampler = nil
        historyStore = nil
        store = nil
        savedScope = nil
        result = nil
        phase = activeCapture == nil ? .cancelled : .cancelling
    }

    /// 退场清除整段页面会话，比用户取消单次任务覆盖更多状态。
    func leaveHistory() {
        generation &+= 1
        refreshGeneration &+= 1
        savedReadFailed = false
        activeCapture?.cancel()
        activeCapture = nil
        activeCaptureID = nil
        activeHistoryRead?.cancel()
        activeHistoryRead = nil
        selection = nil
        historySampler = nil
        historyStore = nil
        savedScope = nil
        store = nil
        result = nil
        selectedRootPath = nil
        phase = .idle
    }

    func viewSavedHistory() async {
        guard canUseSelection else { return }
        guard let sampler = historySampler else { phase = .historyUnavailable; return }
        generation &+= 1
        let current = generation
        historyStore = nil
        savedScope = nil
        result = nil
        phase = .readingSaved
        // 若本页仍有在途旧刷新借用自有写连接，先等待其释放租约，避免同页重选后的首次只读打开被自己挡住。
        await waitForOwnWriterRelease()
        guard current == generation, phase == .readingSaved else { return }
        if Task.isCancelled { cancel(); return }
        let open = openReadOnlyStore
        do {
            let worker = Task.detached {
                try Task.checkCancellation()
                guard let scope = sampler.historyVolumeIdentity() else {
                    throw GrowthHistoryLocalStore.ReadFailure.unavailable
                }
                let database = try open()
                guard sampler.historyVolumeIdentity() == scope else {
                    throw GrowthHistoryLocalStore.ReadFailure.unavailable
                }
                return (scope, database)
            }
            activeHistoryRead = worker
            let (scope, database) = try await withTaskCancellationHandler {
                try await worker.value
            } onCancel: {
                worker.cancel()
            }
            guard current == generation, phase == .readingSaved else { return }
            activeHistoryRead = nil
            if Task.isCancelled { cancel(); return }
            guard let database else { phase = .historyNoRecords; return }
            historyStore = database
            savedScope = scope
            phase = .historyLoaded
            await refresh()
        } catch {
            guard current == generation, phase == .readingSaved else { return }
            activeHistoryRead = nil
            if Task.isCancelled { cancel(); return }
            phase = (error as? GrowthHistoryLocalStore.ReadFailure) == .permissionDenied
                ? .historyPermissionDenied : .historyUnavailable
        }
    }

    func captureAndSave() async {
        guard canUseSelection, let selection else { return }
        historyStore = nil
        historySampler = nil
        savedScope = nil
        result = nil
        let current = generation
        self.selection = nil
        phase = .capturing
        let worker = Task { await prepareCapture(selection) }
        let captureID = UUID()
        activeCapture = worker
        activeCaptureID = captureID
        let preparation = await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
        }
        guard activeCaptureID == captureID else { return }
        activeCapture = nil
        activeCaptureID = nil
        guard generation == current else {
            if phase == .cancelling { phase = .cancelled }
            return
        }
        guard !Task.isCancelled else { cancel(); return }

        switch preparation {
        case .unavailable:
            phase = .unavailable
        case .cancelled:
            phase = .cancelled
        case let .failed(scope, startedAt, finishedAt):
            // 在仍持有同一可信作用域时，只记录非取消的失败尝试。
            await commit(scope: scope, ready: false) { store in
                try await store.recordSelectedHistoryFailure(
                    rootPath: scope.rootPath, volumeUUID: scope.volumeUUID, startedAt: startedAt, finishedAt: finishedAt
                )
            }
        case let .ready(observation):
            await commit(scope: observation.scope, ready: true) { store in
                do {
                    _ = try await store.saveSelectedHistory(
                        rootPath: observation.scope.rootPath, startedAt: observation.startedAt,
                        finishedAt: observation.finishedAt, coverage: observation.coverage,
                        directories: observation.directories, snapshots: observation.snapshots
                    )
                } catch {
                    // 数据库尚可写时记录这次不可用尝试；原失败的事务永远不留下目录条目。
                    try? await store.recordSelectedHistoryFailure(
                        rootPath: observation.scope.rootPath, volumeUUID: observation.scope.volumeUUID,
                        startedAt: observation.startedAt, finishedAt: observation.finishedAt
                    )
                    throw error
                }
            }
        }
    }

    private func commit(
        scope: SelectedDirectoryVolumeIdentity, ready: Bool,
        change: @escaping @Sendable (StorageActor) async throws -> Void
    ) async {
        // 提交进入不可取消点后才允许创建数据库；退场只撤销 UI 会话，锁仍守住这一笔写入。
        // 另一个页面可能在本次准备期间拿到槽位；不排队重用已消费的目录令牌。
        guard let token = commitGate.acquire() else { phase = .failed; return }
        let session = generation
        phase = .saving
        let open = openStore
        var keepStore: StorageActor?
        var succeeded = false
        do {
            // 非 ready（失败记录）或会话已切换时，在释放单飞闸门前退出作用域销毁临时写连接，避免阻塞后续只读打开。
            let existing = self.store
            let committed = try await Task.detached {
                let target = try existing ?? open()
                try await change(target)
                return target
            }.value
            if ready, session == generation, phase == .saving {
                keepStore = committed
            }
            succeeded = true
        } catch {
            succeeded = false
        }
        guard succeeded else {
            keepStore = nil
            if session == generation, phase == .saving {
                self.store = nil
                self.savedScope = nil
                phase = .failed
            }
            commitGate.release(token)
            return
        }
        guard session == generation, phase == .saving else {
            keepStore = nil
            commitGate.release(token)
            return
        }
        let shouldRefresh = ready && keepStore != nil
        if shouldRefresh {
            self.store = keepStore
            self.savedScope = scope
            phase = .saved
        } else {
            self.store = nil
            self.savedScope = nil
            phase = .failed
        }
        // 在挂起于 await refresh() 之前显式清空局部引用，避免保存自带首次刷新结束唤醒重选只读时写租约仍被本栈帧持有。
        keepStore = nil
        commitGate.release(token)
        if shouldRefresh {
            await refresh()
        }
    }

    /// 重试只重新查询已经保存的快照，不重新采集、打开写库或提交。
    func retrySavedRead() async {
        guard phase == .saved, savedReadFailed else { return }
        await refresh()
    }

    func refresh() async {
        guard phase == .saved || phase == .historyLoaded, let savedScope else { return }
        let isWriterBacked = phase == .saved
        guard (isWriterBacked ? store : historyStore) != nil else { return }
        let current = generation
        let expectedPhase = phase
        refreshGeneration &+= 1
        let reading = refreshGeneration
        let requested = mode
        result = nil
        // refresh() 本身不跨 await 持有写连接引用，确保 executeRefresh 返回后写租约立即释放再唤醒等待的只读打开。
        if isWriterBacked {
            savedReadFailed = false
            inFlightWriterReads += 1
        }
        await executeRefresh(
            savedScope: savedScope,
            current: current,
            expectedPhase: expectedPhase,
            reading: reading,
            requested: requested,
            isWriterBacked: isWriterBacked
        )
        if isWriterBacked {
            finishWriterRead()
            // 取消的读取不复活旧目录；同一会话仍可重试，不悬在“读取中”。
            if current == generation, reading == refreshGeneration, phase == .saved, Task.isCancelled {
                savedReadFailed = true
            }
        }
    }

    private func executeRefresh(
        savedScope: SelectedDirectoryVolumeIdentity,
        current: UInt64,
        expectedPhase: Phase,
        reading: UInt64,
        requested: GrowthHistoryMode,
        isWriterBacked: Bool
    ) async {
        guard let targetStore = isWriterBacked ? store : historyStore else { return }
        do {
            let read = try await readHistory(targetStore, savedScope.rootPath, requested.minimumSpan)
            guard current == generation, reading == refreshGeneration, requested == mode,
                  phase == expectedPhase, !Task.isCancelled else { return }
            if expectedPhase == .historyLoaded {
                guard historySampler?.historyVolumeIdentity() == savedScope else {
                    phase = .historyUnavailable
                    return
                }
                if case .currentUnavailable(.noScan) = read { phase = .historyNoRecords; return }
            }
            switch read {
            case let .comparison(batch, _, _), let .baselineUnavailable(batch, _):
                guard batch.coverage.rootIdentity == savedScope.rootIdentity,
                      batch.coverage.volumeUUID == savedScope.volumeUUID,
                      batch.scan.rootPath.utf8.elementsEqual(savedScope.rootPath.utf8),
                      requested != .recent || SelectedDirectoryGrowthRanking.verifiedRoot(batch) else {
                    result = .currentUnavailable(.unverified(batch.scan))
                    return
                }
            case .currentUnavailable:
                break
            }
            if requested == .recent, case let .comparison(current, baseline, span) = read {
                guard current.hasSameComparisonScope(as: baseline),
                      SelectedDirectoryGrowthRanking.verifiedRoot(baseline),
                      let end = current.scan.finishedAt, let start = baseline.scan.finishedAt,
                      span.isFinite, span >= requested.minimumSpan, end.timeIntervalSince(start) == span else {
                    result = .baselineUnavailable(current: current, reason: .noVerifiedComparableScope)
                    return
                }
            }
            result = read
        } catch {
            if current == generation, reading == refreshGeneration, requested == mode,
               phase == expectedPhase, !Task.isCancelled {
                if expectedPhase == .historyLoaded { phase = .historyUnavailable }
                else { savedReadFailed = true }
            }
        }
    }

    private func waitForOwnWriterRelease() async {
        guard inFlightWriterReads > 0 else { return }
        let waiterID = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard inFlightWriterReads > 0, !Task.isCancelled else {
                    continuation.resume()
                    return
                }
                writerReleaseWaiters[waiterID] = continuation
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.writerReleaseWaiters.removeValue(forKey: waiterID)?.resume()
            }
        }
    }

    private func finishWriterRead() {
        inFlightWriterReads = max(0, inFlightWriterReads - 1)
        guard inFlightWriterReads == 0, !writerReleaseWaiters.isEmpty else { return }
        let waiters = writerReleaseWaiters.values
        writerReleaseWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }
}

enum GrowthHistoryLocalStore {
    private static let directoryName = "SpaceGuard-GrowthHistory"
    private static let databaseName = "directory-history.sqlite3"
    private static let directoryFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
    private static let accessGate = HistoryDatabaseAccessGate()

    static func databaseURL(in support: URL) -> URL {
        support.appendingPathComponent(directoryName, isDirectory: true).appendingPathComponent(databaseName)
    }

    static func open() throws -> StorageActor {
        guard let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            throw unavailable()
        }
        return try open(in: support)
    }

    /// 生产调用使用系统给出的本用户 Application Support；测试只注入一次性普通目录。
    static func open(in support: URL) throws -> StorageActor {
        guard support.isFileURL, !support.path.utf8.contains(0) else { throw unavailable() }
        let parent = Darwin.open(support.path, directoryFlags)
        guard parent >= 0 else { throw unavailable() }
        defer { Darwin.close(parent) }
        guard let parentInfo = ownership(of: parent), parentInfo.st_mode & mode_t(0o022) == 0 else { throw unavailable() }
        var mount = statfs()
        guard fstatfs(parent, &mount) == 0, mount.f_flags & UInt32(MNT_LOCAL) != 0 else { throw unavailable() }
        let lease = accessGate.writer(under: parentInfo)
        guard mkdirat(parent, directoryName, mode_t(0o700)) == 0 || errno == EEXIST else { throw unavailable() }
        let directory = openat(parent, directoryName, directoryFlags)
        guard directory >= 0 else { throw unavailable() }
        defer { Darwin.close(directory) }
        guard let selected = ownership(of: directory),
              selected.st_dev == parentInfo.st_dev, selected.st_mode & mode_t(0o077) == 0 else { throw unavailable() }

        try reservePrivateDatabase(in: directory)
        for suffix in ["-wal", "-shm"] { try checkPrivateFile(databaseName + suffix, in: directory, mayBeAbsent: true) }
        let folder = support.appendingPathComponent(directoryName, isDirectory: true)
        guard matches(directory: selected, at: folder.path) else { throw unavailable() }
        let storage = try StorageActor(
            databaseURL: folder.appendingPathComponent(databaseName), historyWriterLease: lease
        )
        guard matches(directory: selected, at: folder.path) else { throw unavailable() }
        return storage
    }

    enum ReadFailure: Error { case permissionDenied, unavailable }

    static func openReadOnly() throws -> StorageActor? {
        guard let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            throw ReadFailure.unavailable
        }
        return try openReadOnly(in: support)
    }

    /// 仅打开已有本机私有库；不建目录、数据库或 SQLite sidecar。
    static func openReadOnly(in support: URL) throws -> StorageActor? {
        guard support.isFileURL, !support.path.utf8.contains(0) else { throw ReadFailure.unavailable }
        let parent = Darwin.open(support.path, directoryFlags)
        if parent < 0 { return try missingOrReadFailure(errno) }
        defer { Darwin.close(parent) }
        guard let parentInfo = ownership(of: parent), parentInfo.st_mode & mode_t(0o022) == 0 else {
            throw ReadFailure.unavailable
        }
        var mount = statfs()
        guard fstatfs(parent, &mount) == 0, mount.f_flags & UInt32(MNT_LOCAL) != 0 else {
            throw ReadFailure.unavailable
        }

        guard let lease = accessGate.reader(under: parentInfo) else { throw ReadFailure.unavailable }
        defer { withExtendedLifetime(lease) {} }

        let folder = openat(parent, directoryName, directoryFlags)
        if folder < 0 { return try missingOrReadFailure(errno) }
        defer { Darwin.close(folder) }
        guard let before = ownership(of: folder), before.st_dev == parentInfo.st_dev,
              before.st_mode & mode_t(0o077) == 0 else { throw ReadFailure.unavailable }
        let beforeLogs = try checkpointedLogs(in: folder)
        let source = openat(folder, databaseName, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if source < 0 { return try missingOrReadFailure(errno) }
        defer { Darwin.close(source) }
        var initial = stat()
        guard fstat(source, &initial) == 0, initial.st_mode & S_IFMT == S_IFREG,
              initial.st_dev == before.st_dev, initial.st_uid == geteuid(),
              initial.st_mode & mode_t(0o077) == 0, initial.st_nlink == 1 else {
            throw ReadFailure.unavailable
        }

        let snapshot = try StorageActor(readOnlyHistoryFrom: source)
        let afterLogs = try checkpointedLogs(in: folder)
        guard beforeLogs.count == afterLogs.count, beforeLogs.allSatisfy({ name, before in
            afterLogs[name].map { sameObservation(before, $0) } == true
        }) else { throw ReadFailure.unavailable }
        var named = stat()
        var namedFolder = stat()
        guard let after = ownership(of: folder), sameObservation(before, after),
              fstatat(parent, directoryName, &namedFolder, AT_SYMLINK_NOFOLLOW) == 0,
              sameObservation(before, namedFolder),
              fstatat(folder, databaseName, &named, AT_SYMLINK_NOFOLLOW) == 0,
              sameObservation(initial, named) else { throw ReadFailure.unavailable }
        return snapshot
    }

    private static func missingOrReadFailure(_ error: Int32) throws -> StorageActor? {
        if error == ENOENT { return nil }
        throw readFailure(error)
    }

    private static func readFailure(_ error: Int32) -> ReadFailure {
        error == EACCES || error == EPERM ? .permissionDenied : .unavailable
    }

    private static func checkpointedLogs(in directory: Int32) throws -> [String: stat] {
        var existing: [String: stat] = [:]
        for suffix in ["-wal", "-shm", "-journal"] {
            var info = stat()
            if fstatat(directory, databaseName + suffix, &info, AT_SYMLINK_NOFOLLOW) != 0 {
                let error = errno
                guard error == ENOENT else { throw readFailure(error) }
                continue
            }
            // Apple SQLite 关库可能保留已截断 WAL 和 SHM。仅稳定的零字节 WAL 可以证明没有待合并帧。
            guard suffix != "-journal", info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
                  info.st_mode & mode_t(0o077) == 0, info.st_nlink == 1,
                  suffix != "-wal" || info.st_size == 0 else { throw ReadFailure.unavailable }
            existing[suffix] = info
        }
        return existing
    }

    private static func sameObservation(_ lhs: stat, _ rhs: stat) -> Bool {
        lhs.st_ino == rhs.st_ino && lhs.st_dev == rhs.st_dev && lhs.st_uid == rhs.st_uid
            && lhs.st_mode == rhs.st_mode && lhs.st_nlink == rhs.st_nlink && lhs.st_size == rhs.st_size
            && lhs.st_mtimespec.tv_sec == rhs.st_mtimespec.tv_sec && lhs.st_mtimespec.tv_nsec == rhs.st_mtimespec.tv_nsec
            && lhs.st_ctimespec.tv_sec == rhs.st_ctimespec.tv_sec && lhs.st_ctimespec.tv_nsec == rhs.st_ctimespec.tv_nsec
    }

    private static func reservePrivateDatabase(in directory: Int32) throws {
        let fd = openat(directory, databaseName, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        if fd >= 0 {
            Darwin.close(fd)
        } else if errno != EEXIST {
            throw unavailable()
        }
        try checkPrivateFile(databaseName, in: directory, mayBeAbsent: false)
    }

    private static func checkPrivateFile(_ name: String, in directory: Int32, mayBeAbsent: Bool) throws {
        var info = stat()
        if fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) != 0 {
            if mayBeAbsent && errno == ENOENT { return }
            throw unavailable()
        }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
              info.st_mode & mode_t(0o077) == 0, info.st_nlink == 1 else { throw unavailable() }
    }

    private static func ownership(of fd: Int32) -> stat? {
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid() else { return nil }
        return info
    }

    private static func matches(directory: stat, at path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR
            && info.st_uid == directory.st_uid && info.st_dev == directory.st_dev && info.st_ino == directory.st_ino
    }

    private static func unavailable() -> SpaceGuardError {
        .storageError(reason: "private growth history store is unavailable")
    }
}


// SQLite 的 POSIX 锁属于进程。持有同进程写连接时，禁止再由 POSIX 读取并关闭同一数据库描述符。
private final class HistoryDatabaseAccessGate: @unchecked Sendable {
    private struct Scope: Hashable { let device: dev_t; let inode: ino_t }
    private struct Counts { var readers = 0; var writers = 0 }
    private let condition = NSCondition()
    private var counts: [Scope: Counts] = [:]

    final class Lease: Sendable {
        private let release: @Sendable () -> Void
        init(release: @escaping @Sendable () -> Void) { self.release = release }
        deinit { release() }
    }

    func writer(under parent: stat) -> Lease {
        let scope = Scope(device: parent.st_dev, inode: parent.st_ino)
        condition.lock()
        while (counts[scope]?.readers ?? 0) > 0 { condition.wait() }
        counts[scope, default: Counts()].writers += 1
        condition.unlock()
        return Lease { self.release(scope, writer: true) }
    }

    func reader(under parent: stat) -> Lease? {
        let scope = Scope(device: parent.st_dev, inode: parent.st_ino)
        condition.lock()
        defer { condition.unlock() }
        guard (counts[scope]?.writers ?? 0) == 0 else { return nil }
        counts[scope, default: Counts()].readers += 1
        return Lease { self.release(scope, writer: false) }
    }

    private func release(_ scope: Scope, writer: Bool) {
        condition.lock()
        defer { condition.unlock() }
        if var count = counts[scope] {
            if writer { count.writers -= 1 } else { count.readers -= 1 }
            counts[scope] = count.readers == 0 && count.writers == 0 ? nil : count
        }
        condition.broadcast()
    }
}
