import AppKit
import Darwin
import Foundation
import Observation
import SpaceGuardCore
import SpaceGuardScanner
import SpaceGuardStorage
import SwiftUI

/// 主窗口增长与近期新增页只读示例容器（在存在权限/覆盖缺口时保留本机 FDA 权限引导，并与合成快照区隔）。
struct GrowthExamplePage: View {
    let fdaChecker: FDAChecker
    let localization: LocalizationController

    @State private var scenario: InsightExampleScenario = .standard
    @State private var viewModel: GrowthDiffViewModel
    @State private var showingHistory = false
    @State private var history = GrowthHistoryController()
    @State private var folderPanel: NSOpenPanel?

    init(
        fdaChecker: FDAChecker,
        localization: LocalizationController
    ) {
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
            HStack {
                Button(text("example")) { showingHistory = false }
                    .disabled(!showingHistory || history.phase == .saving)
                Button(text("title")) { showingHistory = true }
                    .disabled(showingHistory)
            }
            .padding(12)
            if showingHistory {
                liveHistory
            } else {
                exampleContent
            }
        }
        .onChange(of: showingHistory) { _, showing in
            if !showing { dismissSelection() }
        }
        .onDisappear { dismissSelection() }
    }

    private var exampleContent: some View {
        VStack(alignment: .leading, spacing: 0) {
            InsightExampleBanner(
                title: localization.text(AppDestination.growth.titleKey),
                scenario: $scenario
            )

            if MainWindowView.shouldShowFDAGuide(for: .growth, fdaChecker: fdaChecker) {
                LocalFDAGuideSection(
                    fdaChecker: fdaChecker,
                    localization: localization
                )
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
                    Button(text("save")) { Task { await history.captureAndSave() } }
                        .buttonStyle(.borderedProminent)
                        .disabled(history.phase != .selected)
                    if history.canCancel {
                        Button(text("cancel")) { history.cancel() }
                    }
                }
                if let path = history.selectedRootPath {
                    Text(path).textSelection(.enabled).font(.callout.monospaced())
                }
                Text(text(history.phase.rawValue)).foregroundStyle(.secondary)
                if history.phase == .capturing || history.phase == .cancelling || history.phase == .saving {
                    ProgressView().controlSize(.small)
                }

                if history.phase == .saved {
                    Picker(text("window"), selection: $history.window) {
                        ForEach(GrowthTimeWindow.allCases) { window in Text(window.shortLabel).tag(window) }
                    }
                    .pickerStyle(.segmented)
                    .onChange(of: history.window) { _, _ in Task { await history.refresh() } }
                    historyResult
                }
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
                LabeledContent(text("baseline")) { Text(date, format: .dateTime) }
            }
            LabeledContent(text("span")) { Text(elapsed(span)) }
            LabeledContent(text("delta")) {
                Text(GrowthDiffViewModel.formatDeltaBytes(
                    current.coverage.rootAllocatedBytes - baseline.coverage.rootAllocatedBytes
                ))
            }
        case let .baselineUnavailable(current, reason):
            captured(current)
            Text(text(reason == .noAttemptAtCutoff ? "firstBaseline" : "unknownBaseline"))
        case .currentUnavailable:
            Text(text("unknownCurrent"))
        case nil:
            Text(text("reading"))
        }
    }

    private func captured(_ batch: ScanSnapshotBatch) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if let date = batch.scan.finishedAt {
                LabeledContent(text("captured")) { Text(date, format: .dateTime) }
            }
            LabeledContent(text("rootBytes")) {
                Text(GrowthDiffViewModel.formatBytes(batch.coverage.rootAllocatedBytes))
            }
        }
    }

    private func elapsed(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds > 0, seconds < 100 * 365 * 86_400 else { return text("unknownBaseline") }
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
        history.cancel()
    }

    private func text(_ key: String) -> String { localization.text("growth.history." + key) }
}

@MainActor @Observable
final class GrowthHistoryController {
    enum Phase: String {
        case idle, opening, selected, capturing, cancelling, saving, saved, unavailable, failed, cancelled
    }

    private(set) var phase: Phase = .idle
    private(set) var selectedRootPath: String?
    private(set) var result: ScanSnapshotHistoryRead?
    var window: GrowthTimeWindow = .oneHour {
        didSet {
            if oldValue != window { result = nil }
        }
    }

    private let openStore: @Sendable () throws -> StorageActor
    private let prepareCapture: @Sendable (SelectedDirectoryHistoryCapture) async -> SelectedDirectoryHistoryCapture.Preparation
    @ObservationIgnored private var selection: SelectedDirectoryHistoryCapture?
    @ObservationIgnored private var activeCapture: Task<SelectedDirectoryHistoryCapture.Preparation, Never>?
    @ObservationIgnored private var store: StorageActor?
    @ObservationIgnored private var savedScope: SelectedDirectoryVolumeIdentity?
    @ObservationIgnored private var generation: UInt64 = 0

    init(
        openStore: @escaping @Sendable () throws -> StorageActor = { try GrowthHistoryLocalStore.open() },
        prepareCapture: @escaping @Sendable (SelectedDirectoryHistoryCapture) async -> SelectedDirectoryHistoryCapture.Preparation = {
            await $0.prepare()
        }
    ) {
        self.openStore = openStore
        self.prepareCapture = prepareCapture
    }

    var canSelect: Bool { phase != .opening && phase != .capturing && phase != .cancelling && phase != .saving }
    var canCancel: Bool { phase == .opening || phase == .selected || phase == .capturing }

    func select(_ url: URL?) {
        guard let url, canSelect else { return }
        generation &+= 1
        selection = nil
        savedScope = nil
        result = nil
        selectedRootPath = nil
        phase = .opening
        do {
            // 与选择确认同一同步步骤持有根句柄；保存时不再用路径打开该目录。
            selection = try SelectedDirectoryHistoryCapture(selectedDirectoryURL: url)
            selectedRootPath = url.path
            phase = .selected
        } catch {
            phase = .unavailable
        }
    }

    func cancel() {
        guard canCancel else { return }
        generation &+= 1
        activeCapture?.cancel()
        selection = nil
        result = nil
        phase = activeCapture == nil ? .cancelled : .cancelling
    }

    func captureAndSave() async {
        guard phase == .selected, let selection else { return }
        let current = generation
        self.selection = nil
        phase = .capturing
        let worker = Task { await prepareCapture(selection) }
        activeCapture = worker
        let preparation = await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
        }
        activeCapture = nil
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
        // 提交进入不可取消点后才允许创建数据库；切页不冒充已撤销。
        phase = .saving
        let existing = self.store
        let open = openStore
        do {
            let store = try await Task.detached {
                let target = try existing ?? open()
                try await change(target)
                return target
            }.value
            self.store = store
            self.savedScope = ready ? scope : nil
            phase = ready ? .saved : .failed
            if ready { await refresh() }
        } catch {
            phase = .failed
        }
    }

    func refresh() async {
        guard phase == .saved, let savedScope, let store else { return }
        let current = generation
        let requested = window
        result = nil
        do {
            let read = try await store.snapshotHistory(rootPath: savedScope.rootPath, windowSeconds: requested.timeInterval)
            guard current == generation, requested == window, phase == .saved else { return }
            switch read {
            case let .comparison(batch, _, _), let .baselineUnavailable(batch, _):
                guard batch.coverage.rootIdentity == savedScope.rootIdentity,
                      batch.coverage.volumeUUID == savedScope.volumeUUID,
                      batch.scan.rootPath.utf8.elementsEqual(savedScope.rootPath.utf8) else {
                    result = .currentUnavailable(.unverified(batch.scan))
                    return
                }
            case .currentUnavailable:
                break
            }
            result = read
        } catch {
            if current == generation, requested == window, phase == .saved {
                result = .currentUnavailable(.noScan)
            }
        }
    }
}

enum GrowthHistoryLocalStore {
    private static let directoryName = "SpaceGuard-GrowthHistory"
    private static let databaseName = "directory-history.sqlite3"
    private static let directoryFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC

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
        let storage = try StorageActor(databaseURL: folder.appendingPathComponent(databaseName))
        guard matches(directory: selected, at: folder.path) else { throw unavailable() }
        return storage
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
