import AppKit
import Foundation
import Observation
import SpaceGuardCore
import SpaceGuardStorage
import SpaceGuardUninstaller
import SwiftUI

/// 残留治理只读宿主页数据来源类型。
package enum LeftoversSnapshotSourceKind: Sendable, Equatable {
    /// 外部注入的只读观测快照，未经本机实时全盘复核，禁止参与高置信推荐。
    case injectedUnverified
}

/// 主窗口 `.leftovers` 只读残留展示条目。
package struct LeftoversReadOnlyEntry: Identifiable, Sendable, Equatable {
    package let id: UUID
    package let displayName: String
    package let path: String
    package let targetKind: CandidateTargetKind
    package let decision: LeftoverDecision
    package let estimatedBytes: Int64?
    package let evidenceSummary: String

    package init(
        id: UUID,
        displayName: String,
        path: String,
        targetKind: CandidateTargetKind,
        decision: LeftoverDecision,
        estimatedBytes: Int64?,
        evidenceSummary: String
    ) {
        self.id = id
        self.displayName = displayName
        self.path = path
        self.targetKind = targetKind
        self.decision = decision
        self.estimatedBytes = estimatedBytes
        self.evidenceSummary = evidenceSummary
    }

    /// 使用真实 `LeftoverClassifier` 对注入候选与历史账本执行只读分类并构造展示条目。
    package static func classified(
        id: UUID = UUID(),
        displayName: String,
        candidate: LeftoverCandidate,
        using classifier: LeftoverClassifier,
        history: LeftoverTrashHistory,
        estimatedBytes: Int64?,
        evidenceSummary: String
    ) -> LeftoversReadOnlyEntry {
        let decision = classifier.classify(candidate, against: history)
        return LeftoversReadOnlyEntry(
            id: id,
            displayName: displayName,
            path: candidate.target.path,
            targetKind: candidate.target.kind,
            decision: decision,
            estimatedBytes: estimatedBytes,
            evidenceSummary: evidenceSummary
        )
    }
}

/// 主窗口 `.leftovers` 只读证据快照。
package struct LeftoversReadOnlySnapshot: Sendable, Equatable {
    package let sourceKind: LeftoversSnapshotSourceKind
    package let sourceLabel: String
    package let entries: [LeftoversReadOnlyEntry]
    package let hasHistoryOverflow: Bool
    package let hasGraphCoverageGap: Bool

    package init(
        sourceKind: LeftoversSnapshotSourceKind,
        sourceLabel: String,
        entries: [LeftoversReadOnlyEntry],
        hasHistoryOverflow: Bool = false,
        hasGraphCoverageGap: Bool = false
    ) {
        self.sourceKind = sourceKind
        self.sourceLabel = sourceLabel
        self.entries = entries
        self.hasHistoryOverflow = hasHistoryOverflow
        self.hasGraphCoverageGap = hasGraphCoverageGap
    }
}

/// 主窗口 `.leftovers` 只读快照数据源协议（禁止扫描目录、访问 `~/.Trash` 或打开磁盘 SQLite）。
package protocol LeftoversReadOnlySnapshotProviding: Sendable {
    var sourceLabel: String { get }
    func loadReadOnlySnapshot() async throws -> LeftoversReadOnlySnapshot
}

/// 纯内存注入式只读残留证据数据源。
package struct InjectedLeftoversReadOnlySnapshotProvider: LeftoversReadOnlySnapshotProviding, Sendable {
    package let sourceLabel: String
    private let loader: @Sendable () async throws -> LeftoversReadOnlySnapshot

    package init(snapshot: LeftoversReadOnlySnapshot) {
        self.sourceLabel = snapshot.sourceLabel
        self.loader = { snapshot }
    }

    package init(
        sourceLabel: String,
        loader: @escaping @Sendable () async throws -> LeftoversReadOnlySnapshot
    ) {
        self.sourceLabel = sourceLabel
        self.loader = loader
    }

    package func loadReadOnlySnapshot() async throws -> LeftoversReadOnlySnapshot {
        try await loader()
    }
}

/// L1 体积汇总状态：显式区分未加载/已拦截、有界字节合计、未知体积、溢出不可用与未核验来源不统计。
package enum L1BytesTotalState: Sendable, Equatable {
    case noVerifiedSnapshot
    case notApplicableForUnverifiedSource
    case unknownOnly
    case bounded(bytes: Int64, hasUnknown: Bool)
    case overflowUnavailable
}

/// 主窗口 `.leftovers` 只读加载状态。
package enum LeftoversReadOnlyLoadState: Sendable, Equatable {
    case unselected
    case loading(sourceLabel: String)
    case verified(LeftoversReadOnlySnapshot)
    case failed(sourceLabel: String, message: String)
}

/// 主窗口 `.leftovers` 只读状态机与统计 ViewModel（严禁执行目录扫描、废纸篓读取或文件删除）。
@MainActor
@Observable
package final class LeftoversReadOnlyHostViewModel {
    package private(set) var loadState: LeftoversReadOnlyLoadState = .unselected
    package var confidenceFilter: LeftoverConfidence?
    package var selectedEntryID: UUID?

    @ObservationIgnored private var loadEpoch: UInt64 = 0
    @ObservationIgnored private var activeLoadTask: Task<LeftoversReadOnlySnapshot, Error>?

    package init() {}

    /// 从显式注入数据源异步加载只读证据，协同取消被替代的旧加载任务并以递增代次丢弃过期异步结果；
    /// 进入前已取消的调用立即无副作用返回（绝不抢占活的加载），当前最新代次在途中被外层取消时退出 `.loading` 回到 `.unselected`。
    package func load(from provider: any LeftoversReadOnlySnapshotProviding) async {
        guard !Task.isCancelled else { return }
        loadEpoch &+= 1
        let capturedEpoch = loadEpoch
        activeLoadTask?.cancel()
        activeLoadTask = nil
        confidenceFilter = nil
        selectedEntryID = nil
        loadState = .loading(sourceLabel: provider.sourceLabel)

        let loadTask = Task {
            try await provider.loadReadOnlySnapshot()
        }
        activeLoadTask = loadTask
        defer {
            if capturedEpoch == loadEpoch {
                activeLoadTask = nil
            }
        }

        do {
            let snapshot = try await withTaskCancellationHandler {
                try await loadTask.value
            } onCancel: {
                loadTask.cancel()
            }
            guard capturedEpoch == loadEpoch else { return }
            guard !Task.isCancelled else {
                loadState = .unselected
                return
            }
            if let failureReason = Self.validateFailClosed(snapshot) {
                loadState = .failed(sourceLabel: provider.sourceLabel, message: failureReason)
                return
            }
            loadState = .verified(snapshot)
        } catch {
            guard capturedEpoch == loadEpoch else { return }
            if Task.isCancelled || error is CancellationError {
                loadState = .unselected
                return
            }
            loadState = .failed(
                sourceLabel: provider.sourceLabel,
                message: "只读残留证据加载失败，已中止展示：\(error.localizedDescription)"
            )
        }
    }

    /// 清除当前预览并立即取消在途加载任务，避免旧证据跨状态残留。
    package func clearSelection() {
        loadEpoch &+= 1
        activeLoadTask?.cancel()
        activeLoadTask = nil
        confidenceFilter = nil
        selectedEntryID = nil
        loadState = .unselected
    }

    /// 当前已核验的只读快照（未加载或 fail-closed 失败时返回 `nil`）。
    package var currentSnapshot: LeftoversReadOnlySnapshot? {
        guard case let .verified(snapshot) = loadState else { return nil }
        return snapshot
    }

    /// 对未核验来源保留观测顺序，不让分级或历史筛选暗示优先级。
    package var filteredEntries: [LeftoversReadOnlyEntry] {
        guard let snapshot = currentSnapshot else { return [] }
        return snapshot.entries
    }

    /// 未核验外部数据不按供应方置信度计数。
    package func count(for _: LeftoverConfidence) -> Int {
        0
    }

    /// `.injectedUnverified` 与 `L2–L4` 永不计入推荐。
    package var l1PreviewCandidateCount: Int {
        0
    }

    /// L1 体积统计状态：未核验来源不统计。
    package var l1BytesTotalState: L1BytesTotalState {
        guard currentSnapshot != nil else { return .noVerifiedSnapshot }
        return .notApplicableForUnverifiedSource
    }

    /// 仅在存在有界 L1 合计字节数时返回非空值；溢出、全未知或未核验来源均返回 `nil`。
    package var l1KnownBytes: Int64? {
        guard case let .bounded(bytes, _) = l1BytesTotalState else { return nil }
        return bytes
    }

    /// 是否存在缺少字节统计的 `L1` 条目。
    package var l1HasUnknownBytes: Bool {
        switch l1BytesTotalState {
        case .unknownOnly:
            return true
        case let .bounded(_, hasUnknown):
            return hasUnknown
        case .noVerifiedSnapshot, .notApplicableForUnverifiedSource, .overflowUnavailable:
            return false
        }
    }

    private static func confidenceSortOrder(_ confidence: LeftoverConfidence) -> Int {
        switch confidence {
        case .l1: return 0
        case .l2: return 1
        case .l3: return 2
        case .l4: return 3
        }
    }

    private static func validateFailClosed(_ snapshot: LeftoversReadOnlySnapshot) -> String? {
        var seenIDs = Set<UUID>()
        for entry in snapshot.entries {
            if !seenIDs.insert(entry.id).inserted {
                return "检测到重复条目标识，已拒绝展示存在冲突的快照。"
            }
            if let bytes = entry.estimatedBytes, bytes < 0 {
                return "检测到非法负体积统计，已拒绝展示损坏的快照。"
            }
            if entry.decision.defaultSelected {
                return "检测到非法默认勾选标记，已触发 fail-closed 拦截。"
            }
            if entry.decision.confidence == .l1 && entry.decision.reason != .verifiedHistoricalOwner {
                return "L1 置信度必须对应已核验历史归属，当前快照存在矛盾判定。"
            }
        }
        if (snapshot.hasHistoryOverflow || snapshot.hasGraphCoverageGap)
            && snapshot.entries.contains(where: { $0.decision.confidence == .l1 }) {
            return "历史账本溢出或归属图存在覆盖缺口时禁止出现 L1 推荐，快照已 fail-closed 拒绝。"
        }
        return nil
    }
}

/// 主窗口 `.leftovers` 导航目标的纯只读残留治理宿主页（无扫描、无废纸篓读取、无勾选/删除按钮）。
/// 只将允许展示的观测投影到界面；外部行无法携带供应方归属详情。
struct LeftoversReadOnlyRowPresentation: Identifiable, Equatable {
    let id: UUID
    let displayName: String
    let path: String
    let reportedBytes: Int64?

    init(entry: LeftoversReadOnlyEntry, sourceKind _: LeftoversSnapshotSourceKind) {
        id = entry.id
        displayName = entry.displayName
        path = entry.path
        reportedBytes = entry.estimatedBytes
    }
}

/// 本页专用的双确认协调器。仅显示同名观察，不向分类快照写入。
@MainActor @Observable
final class LeftoversCachePreviewController {
    struct Selection: Equatable {
        let appGeneration: UUID
        let directoryGeneration: UUID
        let root: URL
    }

    /// 仅把本次观测关联到当时确认的快照。没有当前归属结论、候选状态或执行入口。
    struct NameEvidence: Equatable {
        let app: SelectedLocalAppPreviewController.Snapshot
        let selection: Selection
        let match: SelectedCacheNameObservation.NameObservation

        init?(
            app: SelectedLocalAppPreviewController.Snapshot?,
            selection: Selection,
            match: SelectedCacheNameObservation.NameObservation
        ) {
            guard let app, app.generation == selection.appGeneration, app.installation.isValid,
                  app.installation.bundleID.utf8.elementsEqual(match.name.utf8),
                  selection.root.path.utf8.elementsEqual(match.root.path.utf8),
                  match.path.utf8.elementsEqual((match.root.path + "/" + match.name).utf8),
                  match.identity.fileID != 0, match.identity.volumeID == match.root.identity.volumeID,
                  match.identity != match.root.identity else { return nil }
            self.app = app
            self.selection = selection
            self.match = match
        }
    }

    enum Phase {
        case idle, awaiting(Selection), observing(Selection), observed(SelectedCacheNameObservation.Outcome)
        case matched(NameEvidence)
    }

    let app: SelectedLocalAppPreviewController
    private var currentPhase: Phase = .idle
    private var selectedAppGeneration: UUID?
    var phase: Phase {
        guard let selectedAppGeneration, selectedAppGeneration == confirmedApp?.generation else { return .idle }
        return currentPhase
    }
    private var generation = UUID()
    @ObservationIgnored private var worker: Task<Void, Never>?
    @ObservationIgnored private let observe: @Sendable (String, URL) async -> SelectedCacheNameObservation.Outcome

    init(
        app: SelectedLocalAppPreviewController = .init(),
        observe: @escaping @Sendable (String, URL) async -> SelectedCacheNameObservation.Outcome = LeftoversCachePreviewController.observeNames
    ) {
        self.app = app
        self.observe = observe
    }

    private nonisolated static func observeNames(
        bundleID: String, root: URL
    ) async -> SelectedCacheNameObservation.Outcome {
        let source = SelectedCacheNameObservation(confirmedBundleID: bundleID, confirmedDirectory: root)
        return await source.observe()
    }

    private var confirmedApp: SelectedLocalAppPreviewController.Snapshot? {
        // 沿用确认位置的同代、有效安装键与原始标识字节检查；显示字段不能授权观察。
        guard app.confirmedLocation != nil else { return nil }
        return app.snapshot
    }

    func prepareDirectorySelection() -> UUID? {
        clear()
        guard let appGeneration = confirmedApp?.generation else { return nil }
        selectedAppGeneration = appGeneration
        return generation
    }

    func chooseDirectory(_ root: URL?, request: UUID) {
        guard request == generation, let selectedAppGeneration, selectedAppGeneration == confirmedApp?.generation,
              case .idle = phase else { return }
        guard let root else { currentPhase = .observed(.cancelled); return }
        // 选择回调只记录 URL；实际限定根的核验与元数据读取仅在确认后的来源执行。
        currentPhase = .awaiting(.init(appGeneration: selectedAppGeneration, directoryGeneration: request, root: root))
    }

    @discardableResult
    func confirm(_ selection: Selection) -> Task<Void, Never>? {
        guard case let .awaiting(displayed) = phase, displayed == selection,
              let snapshot = confirmedApp, snapshot.generation == selection.appGeneration,
              generation == selection.directoryGeneration else { return nil }
        currentPhase = .observing(selection)
        let task = Task { [weak self, observe] in
            // 确认与任务实际启动之间也可能已经换了 App。
            guard !Task.isCancelled, self?.confirmedApp?.generation == snapshot.generation else { return }
            let result = await observe(snapshot.installation.bundleID, selection.root)
            guard !Task.isCancelled, let self, self.generation == selection.directoryGeneration,
                  self.confirmedApp?.generation == snapshot.generation else { return }
            self.worker = nil
            if case let .unverifiedNameMatch(match) = result {
                guard let evidence = NameEvidence(app: snapshot, selection: selection, match: match) else {
                    self.currentPhase = .observed(.invalidated)
                    return
                }
                self.currentPhase = .matched(evidence)
            } else {
                self.currentPhase = .observed(result)
            }
        }
        worker = task
        return task
    }

    func cancel(_ selection: Selection) {
        switch phase {
        case let .awaiting(current), let .observing(current):
            guard current == selection else { return }
        case .idle, .observed, .matched:
            return
        }
        clear()
        selectedAppGeneration = confirmedApp?.generation
        currentPhase = .observed(.cancelled)
    }

    func clear() {
        generation = UUID()
        worker?.cancel()
        worker = nil
        selectedAppGeneration = nil
        currentPhase = .idle
    }

    func leave() {
        clear()
        app.cancel()
    }
}

struct LeftoversReadOnlyHostPage: View {
    let localization: LocalizationController

    @State private var viewModel: LeftoversReadOnlyHostViewModel
    @State private var cachePreview: LeftoversCachePreviewController
    @State private var cachePanel: NSOpenPanel?

    init(
        fdaChecker _: FDAChecker, // 保留原入口兼容；离线残留页不读取或请求权限。
        localization: LocalizationController,
        viewModel: LeftoversReadOnlyHostViewModel = LeftoversReadOnlyHostViewModel(),
        cachePreview: LeftoversCachePreviewController = .init()
    ) {
        self.localization = localization
        self._viewModel = State(initialValue: viewModel)
        self._cachePreview = State(initialValue: cachePreview)
    }

    private var isEnglish: Bool {
        localization.effectiveLocaleIdentifier.hasPrefix("en")
    }

    var showsConfidenceFilters: Bool {
        false
    }

    var visibleRows: [LeftoversReadOnlyRowPresentation] {
        guard let snapshot = viewModel.currentSnapshot else { return [] }
        return viewModel.filteredEntries.map { .init(entry: $0, sourceKind: snapshot.sourceKind) }
    }

    var externalOwnershipDisclosure: String {
        isEnglish ? "File ownership not verified." : "文件归属未经核验。"
    }

    var emptyEntriesMessage: String {
        isEnglish
            ? "The external snapshot reports no entries. Leftovers on this Mac are unknown."
            : "外部快照未报告条目。本机是否有残留仍未知。"
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                headerSection

                if case .unselected = viewModel.loadState {
                    localCacheSection
                } else {
                    contentSection
                }
            }
            .padding(24)
        }
        .onDisappear { leaveLocalCache() }
    }

    private func leaveLocalCache() {
        closeCachePanel()
        cachePreview.leave()
    }

    private func closeCachePanel() {
        let active = cachePanel
        cachePanel = nil
        active?.cancel(nil)
    }

    static let localCacheFolderHint = "~/Library/Caches"

    var cacheFolderNavigationMessage: String {
        isEnglish ? "In the folder picker, press ⌘⇧G, enter the path below, and choose that folder."
                  : "在目录选择框按 ⌘⇧G，输入下方路径并选择该文件夹。"
    }

    private var localCacheSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(isEnglish ? "Read only: confirm the app and your own cache folder to inspect one level of names. No file contents, ownership check or cleanup."
                 : "只读：分别确认应用与当前用户的缓存目录后，仅查看一层名称。不读取文件内容，不判断归属，不提供清理。")
                .foregroundStyle(.secondary)

            SelectedLocalAppPreviewPage(controller: cachePreview.app, embedded: true) {
                closeCachePanel()
                cachePreview.clear()
            }
            if cachePreview.app.confirmedLocation != nil {
                Text(verbatim: cacheFolderNavigationMessage).foregroundStyle(.secondary)
                Text(verbatim: Self.localCacheFolderHint).font(.body.monospaced()).textSelection(.enabled)
                Button(isEnglish ? "Choose local cache folder" : "选择本机缓存目录", action: pickCache)
                    .disabled(cachePanel != nil)
                switch cachePreview.phase {
                case .idle: EmptyView()
                case let .awaiting(selection):
                    Text(verbatim: selection.root.path).textSelection(.enabled)
                    HStack {
                        Button(isEnglish ? "Confirm read-only name check" : "确认只读名称检查") {
                            cachePreview.confirm(selection)
                        }
                        Button(isEnglish ? "Cancel" : "取消") { cachePreview.cancel(selection) }
                    }
                case let .observing(selection):
                    ProgressView().controlSize(.small)
                    Button(isEnglish ? "Cancel check" : "取消检查") { cachePreview.cancel(selection) }
                case let .matched(evidence):
                    Text(isEnglish ? "Previously confirmed app snapshot" : "上次确认的 App 快照")
                        .font(.caption.bold())
                    Text(verbatim: evidence.app.path).textSelection(.enabled)
                    Text(isEnglish ? "The app was not rechecked. Shared or unverified items cannot be selected."
                         : "本次未重新核验 App，无法排除其他副本。共享或归属未知的项目不可选。")
                        .foregroundStyle(.secondary)
                    localCacheEvidence(.unverifiedNameMatch(evidence.match))
                case let .observed(outcome):
                    localCacheEvidence(outcome)
                }
            }
        }
    }

    func cacheEvidenceMessage(_ outcome: SelectedCacheNameObservation.Outcome) -> String {
        switch outcome {
        case .unverifiedNameMatch:
            isEnglish ? "Matching name only. Ownership and whether this is a leftover are unverified."
                      : "仅名称匹配，未核实归属或是否为残留。"
        case .empty: isEnglish ? "No matching folder was shown in this check." : "本次未显示匹配目录"
        case .protected:
            isEnglish ? "Skipped by protection rules; whether a related folder exists is unknown."
                      : "按保护规则跳过；是否有相关目录未知"
        case .incomplete: isEnglish ? "The folder could not be checked completely." : "目录观测不完整"
        case .cancelled: isEnglish ? "Check cancelled." : "已取消检查"
        case .invalidated: isEnglish ? "The selection changed. Confirm the app and folder again." : "所选范围已失效，请重新确认 App 与目录"
        case .unavailable: isEnglish ? "This check could not be completed. You can choose the folder again." : "本次检查未完成，可以重新选择目录"
        }
    }

    @ViewBuilder
    private func localCacheEvidence(_ outcome: SelectedCacheNameObservation.Outcome) -> some View {
        InstalledAppDataReviewSection(
            source: .localCache(message: cacheEvidenceMessage(outcome), matchingPath: matchingCachePath),
            isEnglish: isEnglish
        )
        Button(isEnglish ? "Clear check result" : "清除检查结果") { cachePreview.clear() }
    }

    // 不保存第二份结果。取消、重选或离开来源时，控制器立即撤下旧线索。
    var matchingCachePath: String? {
        guard case let .matched(evidence) = cachePreview.phase else { return nil }
        return evidence.match.path
    }

    private func pickCache() {
        guard cachePanel == nil, let request = cachePreview.prepareDirectorySelection() else { return }
        let picker = NSOpenPanel()
        picker.canChooseDirectories = true
        picker.canChooseFiles = false
        picker.treatsFilePackagesAsDirectories = false
        picker.resolvesAliases = false
        picker.allowsMultipleSelection = false
        cachePanel = picker
        picker.begin { response in
            guard cachePanel === picker else { return }
            cachePanel = nil
            cachePreview.chooseDirectory(response == .OK ? picker.url : nil, request: request)
        }
    }

    private var headerSection: some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: AppDestination.leftovers.symbolName)
                .font(.title2)
                .foregroundStyle(.tint)
                .frame(width: 36, height: 36)
                .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))

            VStack(alignment: .leading, spacing: 2) {
                Text(localization.text(AppDestination.leftovers.titleKey))
                    .font(.title2.bold())
                Text(localization.text(AppDestination.leftovers.subtitleKey))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            if case .unselected = viewModel.loadState {
                EmptyView()
            } else {
                Button(isEnglish ? "Clear" : "清除快照") {
                    viewModel.clearSelection()
                }
                .buttonStyle(.bordered)
            }
        }
    }

    @ViewBuilder
    private var contentSection: some View {
        switch viewModel.loadState {
        case .unselected:
            EmptyView()

        case let .loading(sourceLabel):
            HStack(spacing: 10) {
                ProgressView()
                Text((isEnglish ? "Verifying read-only snapshot: " : "正在核验只读残留快照：") + sourceLabel)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.22), in: RoundedRectangle(cornerRadius: 12))

        case let .failed(sourceLabel, message):
            VStack(alignment: .leading, spacing: 6) {
                Label(
                    isEnglish ? "Snapshot verification failed (fail-closed)" : "残留快照核验失败（已 fail-closed 拦截）",
                    systemImage: "exclamationmark.triangle.fill"
                )
                .font(.headline)
                .foregroundStyle(.red)
                Text(sourceLabel)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                Text(message)
                    .font(.subheadline)
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.red.opacity(0.1), in: RoundedRectangle(cornerRadius: 12))

        case let .verified(snapshot):
            verifiedContent(snapshot)
        }
    }

    private func verifiedContent(_ snapshot: LeftoversReadOnlySnapshot) -> some View {
        let rows = visibleRows
        return VStack(alignment: .leading, spacing: 14) {
            sourceBanner(snapshot)

            if snapshot.hasHistoryOverflow || snapshot.hasGraphCoverageGap {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.circle.fill")
                        .foregroundStyle(.orange)
                    Text(coverageGapMessage())
                    .font(.caption)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
            }

            summaryAndFilters(snapshot)

            if rows.isEmpty {
                Text(verbatim: emptyEntriesMessage)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .padding(12)
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(rows) { row in
                        entryRow(row)
                    }
                }
            }
        }
    }

    private func coverageGapMessage() -> String {
        isEnglish
            ? "The external source reports missing coverage or ledger overflow; ownership remains unverified."
            : "外部来源报告覆盖缺口或账本溢出；文件归属仍未经核验。"
    }

    private func sourceBanner(_ snapshot: LeftoversReadOnlySnapshot) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "doc.text.magnifyingglass")
                .foregroundStyle(.orange)
            Text(
                isEnglish
                    ? "Injected external observations — unverified against live disk state."
                    : "外部注入观测快照 —— 未经本机实时磁盘核验。"
            )
            .font(.caption.weight(.medium))
            Spacer()
            Text(verbatim: snapshot.sourceLabel)
                .font(.caption2.monospaced())
                .foregroundStyle(.secondary)
        }
        .padding(10)
        .background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
    }

    private func summaryAndFilters(_ snapshot: LeftoversReadOnlySnapshot) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 16) {
                Text(
                    isEnglish
                        ? "Unverified source: observations only, with no ownership ratings or recommendations."
                        : "外部来源未经核验：仅展示观测记录，不提供归属分级或推荐。"
                )
                .font(.caption.weight(.medium))
                .foregroundStyle(.orange)

                Spacer()

                Text(
                    isEnglish
                        ? "Total entries: \(snapshot.entries.count)"
                        : "总观测条目：\(snapshot.entries.count)"
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .background(.quaternary.opacity(0.2), in: RoundedRectangle(cornerRadius: 10))
    }

    @ViewBuilder
    private func entryRow(_ row: LeftoversReadOnlyRowPresentation) -> some View {
        rowContent(row)
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
    }

    private func rowContent(_ row: LeftoversReadOnlyRowPresentation) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 8) {
                Text(verbatim: row.displayName).font(.headline)
                Spacer()
                Text(verbatim: displayedSize(for: row))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            Text(verbatim: row.path)
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .textSelection(.enabled)

            Text(verbatim: externalOwnershipDisclosure)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func displayedSize(for row: LeftoversReadOnlyRowPresentation) -> String {
        guard let bytes = row.reportedBytes else { return isEnglish ? "Unknown size" : "体积未知" }
        let formatted = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
        return isEnglish ? "Reported size: \(formatted)" : "来源报告体积：\(formatted)"
    }
}
