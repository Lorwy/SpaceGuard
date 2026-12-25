import AppKit
import Darwin
import Foundation
import Observation
import SpaceGuardUninstaller
import SwiftUI
import UniformTypeIdentifiers

/// 应用列表中的单个已核实本机应用条目（包含运行态、保护态与同标识多副本标记）。
struct InstalledAppListItem: Sendable, Equatable, Identifiable {
    let entry: LocalInstalledAppCatalog.Entry
    let lastUseRow: AppLastUseRow
    let isRunning: Bool
    let isSystemProtected: Bool
    let isCurrentApp: Bool
    var hasExactDuplicateBundleID: Bool
    var hasCaseOnlyDuplicateBundleID: Bool

    var id: String { entry.path }

    var url: URL {
        URL(fileURLWithPath: entry.path, isDirectory: true)
    }

    var isUninstallEligible: Bool {
        !isSystemProtected && !isCurrentApp && !isRunning
    }

    var asLastUseInstallation: AppLastUseInstallation {
        AppLastUseInstallation(
            installation: entry.installation,
            displayName: entry.info.name,
            path: entry.path
        )
    }
}

/// 仅为已出现的列表行按安装副本读取系统图标，不参与卸载判断。
@MainActor
struct InstalledAppRowIcon: View {
    let entry: LocalInstalledAppCatalog.Entry
    @State private var icon: NSImage?

    var body: some View {
        Group {
            if let icon {
                Image(nsImage: icon)
                    .resizable()
                    .scaledToFit()
            } else {
                Image(systemName: "app")
                    .font(.system(size: 22))
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: 32, height: 32)
        .accessibilityHidden(true)
        .task {
            if icon == nil, !Task.isCancelled {
                icon = Self.loadIcon(for: entry)
            }
        }
    }

    static func loadIcon(
        for entry: LocalInstalledAppCatalog.Entry,
        workspaceIcon: (String) -> NSImage = { NSWorkspace.shared.icon(forFile: $0) }
    ) -> NSImage? {
        var info = stat()
        // 列表可能过期：不要向系统请求已消失、已替换或已变成符号链接的应用。
        guard lstat(entry.path, &info) == 0,
              info.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR),
              info.st_flags & UInt32(SF_DATALESS) == 0,
              UInt64(UInt32(bitPattern: info.st_dev)) == entry.installation.volumeID,
              UInt64(info.st_ino) == entry.installation.fileID else { return nil }

        return workspaceIcon(entry.path)
    }
}

/// 自动读取本机 `/Applications` 与 `~/Applications` 的列表状态机。
@MainActor
@Observable
final class InstalledAppsListController {
    enum Phase: Equatable {
        case idle
        case loading
        case loaded
        case failed(String)
    }

    enum SortMode: String, CaseIterable, Identifiable {
        case nameAscending
        case leastRecentlyOpened
        case removableFirst

        var id: String { rawValue }
    }

    enum FilterMode: String, CaseIterable, Identifiable {
        case all
        case removable
        case running
        case lastRecordedOpen90DaysAgo

        var id: String { rawValue }
    }

    var selectedCatalogItem: InstalledAppListItem?
    var cacheSelection = ManualCacheSelection()
    var cacheGeneration: UUID? { cacheSelection.generation }
    private(set) var phase: Phase = .idle
    private(set) var items: [InstalledAppListItem] = []
    private(set) var rootIssues: [LocalInstalledAppCatalog.RootIssue] = []
    private(set) var skippedCount = 0
    private(set) var skippedReferences = Set<LocalInstalledAppCatalog.SkippedReference>()
    private(set) var hasUnverifiedSkips = false
    private(set) var scannedRoots: [String] = []
    private(set) var wasTruncated = false

    var searchText = ""
    var sortMode: SortMode = .nameAscending
    var filterMode: FilterMode = .all
    var duplicateFocusBundleID: String?

    @ObservationIgnored private var loadGeneration = UUID()
    @ObservationIgnored private var worker: Task<Void, Never>?

    let catalog: LocalInstalledAppCatalog
    private let spotlightReader: SelectedAppSpotlightReader
    private let runningBundleIDsProvider: @Sendable () -> Set<String>
    private let currentBundleID: String?
    private let currentBundlePath: String?
    private let referenceDate: @Sendable () -> (Date, Calendar)

    init(
        catalog: LocalInstalledAppCatalog = LocalInstalledAppCatalog(),
        spotlightReader: SelectedAppSpotlightReader = SelectedAppSpotlightReader(),
        runningBundleIDsProvider: @escaping @Sendable () -> Set<String> = InstalledAppsListController.defaultRunningBundleIDs,
        currentBundleID: String? = Bundle.main.bundleIdentifier,
        currentBundlePath: String? = Bundle.main.bundleURL.path,
        referenceDate: @escaping @Sendable () -> (Date, Calendar) = { (.now, .current) }
    ) {
        self.catalog = catalog
        self.spotlightReader = spotlightReader
        self.runningBundleIDsProvider = runningBundleIDsProvider
        self.currentBundleID = currentBundleID
        self.currentBundlePath = currentBundlePath
        self.referenceDate = referenceDate
    }

    private nonisolated static func defaultRunningBundleIDs() -> Set<String> {
        Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
    }

    /// 首次进入页面时自动触发读取；若已加载或正在加载则直接返回。
    @discardableResult
    func loadIfNeeded() -> Task<Void, Never>? {
        guard phase == .idle else { return nil }
        return reload()
    }

    /// 立即重新扫描本机应用列表，并以代次令牌丢弃过期异步结果。
    @discardableResult
    func reload() -> Task<Void, Never> {
        cacheSelection = ManualCacheSelection()
        let captured = UUID()
        loadGeneration = captured
        worker?.cancel()
        phase = .loading

        let catalog = self.catalog
        let spotlightReader = self.spotlightReader
        let runningProvider = self.runningBundleIDsProvider
        let currentBundleID = self.currentBundleID
        let currentBundlePath = self.currentBundlePath
        let referenceDate = self.referenceDate

        let operation = Task { [weak self] in
            let background = Task.detached(priority: .userInitiated) {
                let snapshot = catalog.scan()
                if Task.isCancelled { return (snapshot, [InstalledAppListItem]()) }

                let runningIDs = runningProvider()
                var installations: [AppLastUseInstallation] = []
                var evidences: [AppLastUseEvidence] = []
                installations.reserveCapacity(snapshot.apps.count)
                evidences.reserveCapacity(snapshot.apps.count)

                for entry in snapshot.apps {
                    if Task.isCancelled { break }
                    let appURL = URL(fileURLWithPath: entry.path, isDirectory: true)
                    let isRunning = runningIDs.contains(entry.info.bundleID)
                    installations.append(
                        AppLastUseInstallation(
                            installation: entry.installation,
                            displayName: entry.info.name,
                            path: entry.path
                        )
                    )
                    if isRunning {
                        evidences.append(AppLastUseEvidence(installation: entry.installation, kind: .running))
                    } else if let result = spotlightReader.read(appURL),
                              result.installation.installation == entry.installation,
                              result.installation.installation.bundleID.utf8.elementsEqual(entry.installation.bundleID.utf8),
                              result.installation.path.utf8.elementsEqual(entry.path.utf8),
                              result.installation.displayName.utf8.elementsEqual(entry.info.name.utf8),
                              result.version.map({ Data($0.utf8) }) == entry.info.version.map({ Data($0.utf8) }),
                              let date = result.date {
                        evidences.append(
                            AppLastUseEvidence(
                                installation: entry.installation,
                                kind: .lastOpened(date)
                            )
                        )
                    } else {
                        evidences.append(AppLastUseEvidence(installation: entry.installation, kind: .unavailable))
                    }
                }

                let (now, calendar) = referenceDate()
                let directory = AppLastUsePresenter.build(
                    installations: installations,
                    evidences: evidences,
                    now: now,
                    calendar: calendar
                )
                let rowsByKey = Dictionary(
                    (directory.recordedOldestFirst + directory.running + directory.unknown).map { ($0.installation, $0) },
                    uniquingKeysWith: { first, _ in first }
                )

                var built: [InstalledAppListItem] = []
                built.reserveCapacity(snapshot.apps.count)
                for entry in snapshot.apps {
                    let isRunning = runningIDs.contains(entry.info.bundleID)
                    let fallbackRow = AppLastUseRow(
                        installation: entry.installation,
                        displayName: entry.info.name,
                        path: entry.path,
                        state: isRunning ? .running : .unknown(.noRecord),
                        elapsedDays: nil,
                        formattedDate: nil
                    )
                    let row = rowsByKey[entry.installation] ?? fallbackRow
                    let isSystem = entry.info.bundleID.lowercased().hasPrefix("com.apple.")
                    let isCurrentByID = currentBundleID.map {
                        entry.info.bundleID.utf8.elementsEqual($0.utf8)
                    } ?? false
                    let isCurrentByPath = currentBundlePath.map {
                        entry.path.utf8.elementsEqual($0.utf8)
                    } ?? false
                    built.append(
                        InstalledAppListItem(
                            entry: entry,
                            lastUseRow: row,
                            isRunning: isRunning,
                            isSystemProtected: isSystem,
                            isCurrentApp: isCurrentByID || isCurrentByPath,
                            hasExactDuplicateBundleID: false,
                            hasCaseOnlyDuplicateBundleID: false
                        )
                    )
                }

                Self.recomputeDuplicateFlags(&built)
                return (snapshot, built)
            }

            let (snapshot, builtItems) = await withTaskCancellationHandler {
                await background.value
            } onCancel: {
                background.cancel()
            }

            guard let self, self.loadGeneration == captured, !Task.isCancelled else { return }
            self.items = builtItems
            self.rootIssues = snapshot.rootIssues
            self.skippedCount = snapshot.skippedCount
            self.skippedReferences = snapshot.skippedReferences
            self.hasUnverifiedSkips = snapshot.hasUnverifiedSkips
            self.scannedRoots = snapshot.scannedRoots
            self.wasTruncated = snapshot.wasTruncated
            self.phase = .loaded
            if let focused = self.duplicateFocusBundleID,
               !self.items.contains(where: { $0.entry.info.bundleID == focused && ($0.hasExactDuplicateBundleID || $0.hasCaseOnlyDuplicateBundleID) }) {
                self.duplicateFocusBundleID = nil
            }
            self.worker = nil
        }

        worker = operation
        return operation
    }

    /// 取消当前正在进行的扫描任务，不影响已展示的历史快照。
    func cancelLoading() {
        loadGeneration = UUID()
        worker?.cancel()
        worker = nil
        if phase == .loading {
            phase = items.isEmpty ? .idle : .loaded
        }
    }

    /// 切换安装副本时丢弃旧的缓存选择与待确认项。
    @discardableResult
    func open(_ item: InstalledAppListItem, detail: SelectedLocalAppPreviewController,
              uninstall: SingleAppUninstallController) -> Task<Void, Never>? {
        guard !uninstall.isSubmitting, phase == .loaded, items.contains(item) else { return nil }
        uninstall.invalidate()
        cacheSelection = ManualCacheSelection()
        selectedCatalogItem = item
        return detail.selectFromCatalog(item.asLastUseInstallation)
    }

    /// 筛选隐藏了所选安装副本时，清空缓存选择及未确认的卸载目标。
    func applyFilter(_ mode: FilterMode, detail: SelectedLocalAppPreviewController,
                     uninstall: SingleAppUninstallController) {
        guard mode != filterMode, !uninstall.isSubmitting else { return }
        filterMode = mode
        guard let selectedCatalogItem, !filteredItems.contains(selectedCatalogItem) else { return }
        self.selectedCatalogItem = nil
        cacheSelection = ManualCacheSelection()
        uninstall.invalidate()
        detail.cancel()
    }

    func requestRemoval(_ detail: SelectedLocalAppPreviewController, uninstall: SingleAppUninstallController) {
        uninstall.request(detail, selectedCache: cacheGeneration == nil ? nil : self)
        cacheSelection = ManualCacheSelection()
    }

    /// 卸载确认成功后，立即从列表中移除精确匹配的副本并重算多副本冲突提示。
    func removeItem(atPath path: String) {
        let before = items.count
        items.removeAll { $0.entry.path.utf8.elementsEqual(path.utf8) }
        guard items.count != before else { return }
        Self.recomputeDuplicateFlags(&items)
        if let focused = duplicateFocusBundleID,
           !items.contains(where: { $0.entry.info.bundleID == focused && ($0.hasExactDuplicateBundleID || $0.hasCaseOnlyDuplicateBundleID) }) {
            duplicateFocusBundleID = nil
        }
    }

    /// 按当前筛选、搜索关键词与排序规则返回要渲染的应用列表。
    var filteredItems: [InstalledAppListItem] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let filtered = items.filter { item in
            switch filterMode {
            case .all:
                break
            case .removable:
                guard item.isUninstallEligible else { return false }
            case .running:
                guard item.isRunning else { return false }
            case .lastRecordedOpen90DaysAgo:
                guard !item.isRunning, case .recordedLastOpened = item.lastUseRow.state,
                      let days = item.lastUseRow.elapsedDays, days >= 90 else { return false }
            }
            if let duplicateFocusBundleID {
                let targetFolded = Self.asciiLowercasedBundleID(duplicateFocusBundleID)
                let itemFolded = Self.asciiLowercasedBundleID(item.entry.info.bundleID)
                let matchesExact = item.entry.info.bundleID.utf8.elementsEqual(duplicateFocusBundleID.utf8)
                let matchesCase = targetFolded != nil && targetFolded == itemFolded
                guard matchesExact || matchesCase else { return false }
            }
            if !query.isEmpty {
                let matchesName = item.entry.info.name.lowercased().contains(query)
                let matchesBundle = item.entry.info.bundleID.lowercased().contains(query)
                let matchesPath = item.entry.path.lowercased().contains(query)
                guard matchesName || matchesBundle || matchesPath else { return false }
            }
            return true
        }

        return filtered.sorted(by: { lhs, rhs in
            switch sortMode {
            case .nameAscending:
                return Self.compareByNameAndPath(lhs, rhs)
            case .leastRecentlyOpened:
                let lhsTier = Self.lastOpenedTier(lhs.lastUseRow.state)
                let rhsTier = Self.lastOpenedTier(rhs.lastUseRow.state)
                if lhsTier != rhsTier { return lhsTier < rhsTier }
                if case let (.recordedLastOpened(lDate), .recordedLastOpened(rDate)) = (lhs.lastUseRow.state, rhs.lastUseRow.state),
                   lDate != rDate {
                    return lDate < rDate
                }
                return Self.compareByNameAndPath(lhs, rhs)
            case .removableFirst:
                let lhsTier = Self.removableTier(lhs)
                let rhsTier = Self.removableTier(rhs)
                if lhsTier != rhsTier { return lhsTier < rhsTier }
                return Self.compareByNameAndPath(lhs, rhs)
            }
        })
    }

    private static func lastOpenedTier(_ state: AppLastUseState) -> Int {
        switch state {
        case .recordedLastOpened: return 0
        case .running: return 1
        case .unknown: return 2
        }
    }

    private static func removableTier(_ item: InstalledAppListItem) -> Int {
        if item.isUninstallEligible { return 0 }
        if item.isRunning { return 1 }
        return 2
    }

    private static func compareByNameAndPath(_ lhs: InstalledAppListItem, _ rhs: InstalledAppListItem) -> Bool {
        let comparison = lhs.entry.info.name.localizedStandardCompare(rhs.entry.info.name)
        if comparison != .orderedSame {
            return comparison == .orderedAscending
        }
        return lhs.entry.path.utf8.lexicographicallyPrecedes(rhs.entry.path.utf8)
    }

    /// 仅基于不同物理对象计算同标识多副本及仅 ASCII 大小写不同的副本提示，不合并条目。
    private nonisolated static func recomputeDuplicateFlags(_ list: inout [InstalledAppListItem]) {
        for index in list.indices {
            let current = list[index]
            let currentKey = current.entry.installation
            let currentID = currentKey.bundleID
            let currentFolded = asciiLowercasedBundleID(currentID)
            var hasExact = false
            var hasCaseDiff = false

            for otherIndex in list.indices where otherIndex != index {
                let otherKey = list[otherIndex].entry.installation
                guard currentKey.volumeID != otherKey.volumeID || currentKey.fileID != otherKey.fileID else {
                    continue
                }
                if currentID.utf8.elementsEqual(otherKey.bundleID.utf8) {
                    hasExact = true
                } else if let currentFolded,
                          let otherFolded = asciiLowercasedBundleID(otherKey.bundleID),
                          currentFolded == otherFolded {
                    hasCaseDiff = true
                }
            }

            list[index].hasExactDuplicateBundleID = hasExact
            list[index].hasCaseOnlyDuplicateBundleID = hasCaseDiff
        }
    }

    /// 仅接受符合 Apple CFBundleIdentifier 规范的 ASCII 标识用于大小写冲突比对。
    private nonisolated static func asciiLowercasedBundleID(_ bundleID: String) -> [UInt8]? {
        let bytes = Array(bundleID.utf8)
        guard (1...255).contains(bytes.count), bytes.first != 46, bytes.last != 46 else {
            return nil
        }
        var folded: [UInt8] = []
        folded.reserveCapacity(bytes.count)
        var previousWasDot = false
        for byte in bytes {
            if byte == 46 {
                if previousWasDot { return nil }
                previousWasDot = true
                folded.append(byte)
            } else if (65...90).contains(byte) {
                previousWasDot = false
                folded.append(byte + 32)
            } else if (97...122).contains(byte) || (48...57).contains(byte) || byte == 45 {
                previousWasDot = false
                folded.append(byte)
            } else {
                return nil
            }
        }
        return folded
    }
}

/// 主窗口「软件卸载」页：打开即自动读取并展示全部本机应用列表，点击任意应用即可查看详情并执行两步确认卸载。
struct InstalledAppsUninstallPage: View {
    @Environment(\.locale) private var locale
    @State private var catalogController: InstalledAppsListController
    @State private var detailController: SelectedLocalAppPreviewController
    @State private var uninstall: SingleAppUninstallController
    @State private var completeSession: AppCompleteUninstallSession
    @State private var panel: NSOpenPanel?
    @State private var recovery = UninstallAccessRecovery()
    private let ruleCacheReader: SelectedAppRuleCacheDetails.Reader?

    init(
        catalogController: InstalledAppsListController = InstalledAppsListController(),
        detailController: SelectedLocalAppPreviewController = SelectedLocalAppPreviewController(),
        uninstall: SingleAppUninstallController = SingleAppUninstallController(),
        completeSession: AppCompleteUninstallSession = AppCompleteUninstallSession(),
        ruleCacheReader: SelectedAppRuleCacheDetails.Reader? = nil
    ) {
        _catalogController = State(initialValue: catalogController)
        _detailController = State(initialValue: detailController)
        _uninstall = State(initialValue: uninstall)
        _completeSession = State(initialValue: completeSession)
        self.ruleCacheReader = ruleCacheReader
    }

    private var isEnglish: Bool {
        locale.language.languageCode?.identifier == "en"
    }

    /// 仅当详情页已完成核验且安装键与原始路径字节均与点击时锁定的列表条目完全一致，才允许复用列表衍生提示。
    private var verifiedSelectedCatalogItem: InstalledAppListItem? {
        guard let item = catalogController.selectedCatalogItem,
              let snapshot = detailController.snapshot,
              let confirmedPath = detailController.confirmedLocation,
              snapshot.installation == item.entry.installation,
              confirmedPath.utf8.elementsEqual(item.entry.path.utf8),
              snapshot.installation.bundleID.utf8.elementsEqual(item.entry.installation.bundleID.utf8) else {
            return nil
        }
        return item
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            headerBar
            controlsBar
            if catalogController.filterMode == .lastRecordedOpen90DaysAgo {
                Text(word("只显示系统上次记录打开已满 90 天的应用；不包含运行中或没有记录的应用。",
                          "Only apps last recorded opened at least 90 days ago. Running apps and missing records are excluded."))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if recovery.failedToOpen {
                Text(word("未能打开系统设置。请手动前往「隐私与安全性」，然后刷新列表并重新选择应用。",
                          "Could not open System Settings. Check Privacy & Security, refresh the list and reselect the app."))
                    .font(.caption).foregroundStyle(.orange)
            }
            if hasDiscoveryNotice {
                discoveryNoticeBanner
            }
            Divider()
            contentArea
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task {
            await catalogController.loadIfNeeded()?.value
        }
        .onChange(of: completeSession.phase) { _, phase in
            if phase == .finished, let report = completeSession.report, report.appBundleMoved {
                catalogController.removeItem(atPath: report.appPath)
                catalogController.selectedCatalogItem = nil
            }
        }
        .onChange(of: uninstall.outcome) { _, outcome in
            if outcome == .movedToSystemTrash, let item = catalogController.selectedCatalogItem {
                catalogController.removeItem(atPath: item.entry.path)
                catalogController.selectedCatalogItem = nil
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            recovery.recheck(catalog: catalogController, preview: detailController, uninstall: uninstall)
        }
        .onDisappear {
            catalogController.cacheSelection = ManualCacheSelection()
            catalogController.selectedCatalogItem = nil
            recovery.cancel()
            catalogController.cancelLoading()
            uninstall.invalidate()
            completeSession.reset()
            let active = panel
            panel = nil
            active?.cancel(nil)
            detailController.cancel()
        }
    }

    private var headerBar: some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Text(word("已安装应用", "Installed Apps"))
                        .font(.title2.bold())
                    if catalogController.phase == .loaded {
                        Text("\(catalogController.items.count)")
                            .font(.caption.bold().monospacedDigit())
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Color.accentColor.opacity(0.14), in: Capsule())
                    }
                    if catalogController.phase == .loading {
                        ProgressView().controlSize(.small)
                    }
                }
                Text(word("自动扫描 /Applications 与 ~/Applications（含一级子目录）应用；选中后自动发现全部关联缓存与配置，一键彻底卸载。",
                          "Automatically lists apps in /Applications and ~/Applications (including top-level subfolders). Select any app to inspect all caches & data and uninstall cleanly."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button(word("刷新列表", "Refresh")) {
                recovery.cancel()
                if let prompt = uninstall.prompt { uninstall.cancel(prompt) }
                completeSession.reset()
                catalogController.cacheSelection = ManualCacheSelection()
                catalogController.reload()
            }
            .disabled(catalogController.phase == .loading || uninstall.isSubmitting || completeSession.isBusy)

            Button(word("选择其他位置…", "Choose Other Location…"), action: pickCustomApp)
                .disabled(panel != nil || uninstall.isSubmitting || completeSession.isBusy)
        }
    }

    private var controlsBar: some View {
        HStack(spacing: 10) {
            TextField(word("搜索应用名称、Bundle ID 或路径", "Search name, Bundle ID, or path"), text: $catalogController.searchText)
                .textFieldStyle(.roundedBorder)
                .frame(minWidth: 200, maxWidth: 320)

            Picker(word("筛选", "Filter"), selection: Binding(
                get: { catalogController.filterMode },
                set: { catalogController.applyFilter($0, detail: detailController, uninstall: uninstall) }
            )) {
                Text(word("全部", "All")).tag(InstalledAppsListController.FilterMode.all)
                Text(word("可卸载", "Removable")).tag(InstalledAppsListController.FilterMode.removable)
                Text(word("上次记录打开 ≥90 天", "Last recorded open ≥90 days"))
                    .tag(InstalledAppsListController.FilterMode.lastRecordedOpen90DaysAgo)
                Text(word("运行中", "Running")).tag(InstalledAppsListController.FilterMode.running)
            }
            .pickerStyle(.menu)
            .labelsHidden()
            .frame(maxWidth: 220)
            .disabled(uninstall.isSubmitting)

            Spacer()

            Picker(word("排序", "Sort"), selection: $catalogController.sortMode) {
                Text(word("按名称", "Name")).tag(InstalledAppsListController.SortMode.nameAscending)
                Text(word("最久未打开", "Least Recently Opened")).tag(InstalledAppsListController.SortMode.leastRecentlyOpened)
                Text(word("可卸载优先", "Removable First")).tag(InstalledAppsListController.SortMode.removableFirst)
            }
            .frame(width: 190)

            if catalogController.duplicateFocusBundleID != nil {
                Button(word("清除副本筛选", "Clear Copy Filter")) {
                    catalogController.duplicateFocusBundleID = nil
                }
            }
        }
    }

    private var hasDiscoveryNotice: Bool {
        catalogController.wasTruncated || catalogController.skippedCount > 0 || !catalogController.rootIssues.isEmpty
    }

    private var discoveryNoticeBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "info.circle")
                .foregroundStyle(.secondary)
            if catalogController.rootIssues.contains(where: { $0.reason == .permissionDenied }) {
                diagnosisGuidance(.readDenied(.applications))
            }
            Text(discoveryNoticeText)
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
    }

    private var discoveryNoticeText: String {
        var parts: [String] = []
        let references = catalogController.skippedReferences.count
        if references > 0 {
            parts.append(word("已跳过 \(references) 个系统链接或应用替身，未访问目标",
                              "Skipped \(references) system links or app aliases without opening their targets"))
        }
        let unknown = catalogController.skippedCount - references
        if unknown > 0 {
            parts.append(word("另有 \(unknown) 项无法核实，卸载时将保留缓存",
                              "\(unknown) unverified entries. Caches will be kept during uninstall."))
        }
        if catalogController.wasTruncated {
            parts.append(word("达到单目录扫描上限，列表可能未包含全部应用",
                              "Reached per-folder scan limit; list may be incomplete"))
        }
        if !catalogController.rootIssues.isEmpty {
            parts.append(word("有 \(catalogController.rootIssues.count) 个应用目录受限或不可读",
                              "\(catalogController.rootIssues.count) application folder(s) were restricted or unreadable"))
        }
        return parts.joined(separator: isEnglish ? " · " : " · ")
    }

    private var contentArea: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .top, spacing: 16) {
                appListPanel
                    .frame(minWidth: 320, idealWidth: 390, maxWidth: 460, maxHeight: .infinity, alignment: .topLeading)
                Divider()
                detailPanel
                    .frame(minWidth: 340, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
            VStack(alignment: .leading, spacing: 12) {
                appListPanel
                    .frame(maxWidth: .infinity, minHeight: 220, maxHeight: 320, alignment: .topLeading)
                Divider()
                detailPanel
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    @ViewBuilder
    private var appListPanel: some View {
        let rows = catalogController.filteredItems
        switch catalogController.phase {
        case .idle where catalogController.items.isEmpty,
             .loading where catalogController.items.isEmpty:
            VStack(alignment: .leading, spacing: 8) {
                ProgressView(word("正在自动读取本机应用列表…", "Reading installed apps…"))
                Text(word("仅读取 /Applications 与 ~/Applications 直属应用的元数据，不会扫描用户文档或自动删除任何文件。",
                          "Reads metadata only for apps directly inside /Applications and ~/Applications."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(8)
        case let .failed(message):
            Text(verbatim: message)
                .foregroundStyle(.red)
                .padding(8)
        default:
            if rows.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text(word("没有匹配的应用", "No matching apps"))
                        .font(.headline)
                    Text(word("可调整搜索词、筛选条件或点击右上角“刷新列表”。",
                              "Try adjusting your search or filter, or click Refresh."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(8)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(rows) { item in
                            appRowButton(item)
                        }
                    }
                    .padding(.trailing, 4)
                }
            }
        }
    }

    private func appRowButton(_ item: InstalledAppListItem) -> some View {
        let isSelected = catalogController.selectedCatalogItem?.entry.path.utf8.elementsEqual(item.entry.path.utf8) == true
        return Button {
            selectApp(item)
        } label: {
            HStack(spacing: 10) {
                InstalledAppRowIcon(entry: item.entry)
                    .id(item.entry.installation)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(verbatim: item.entry.info.name)
                            .font(.headline)
                            .lineLimit(1)
                        if let version = item.entry.info.version {
                            Text(verbatim: version)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer()
                        statusBadges(for: item)
                    }
                    Text(verbatim: item.entry.info.bundleID)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    HStack(spacing: 6) {
                        Text(verbatim: compactRootLabel(item.entry.rootPath))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Text("·").foregroundStyle(.secondary)
                        Text(verbatim: item.lastUseRow.label(isEnglish: isEnglish))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                isSelected ? Color.accentColor.opacity(0.14) : Color.secondary.opacity(0.06),
                in: RoundedRectangle(cornerRadius: 8)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(isSelected ? Color.accentColor.opacity(0.5) : Color.clear, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .disabled(uninstall.isSubmitting)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func statusBadges(for item: InstalledAppListItem) -> some View {
        HStack(spacing: 4) {
            if item.isCurrentApp {
                badge(word("当前应用", "Current"), color: .blue)
            } else if item.isSystemProtected {
                badge(word("系统内置", "System"), color: .secondary)
            } else if item.isRunning {
                badge(word("运行中", "Running"), color: .green)
            }
            if item.hasExactDuplicateBundleID || item.hasCaseOnlyDuplicateBundleID {
                badge(word("多副本", "Copies"), color: .orange)
            }
        }
    }

    private func badge(_ title: String, color: Color) -> some View {
        Text(verbatim: title)
            .font(.caption2.weight(.medium))
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(color.opacity(0.16), in: Capsule())
            .foregroundStyle(color)
    }

    private func compactRootLabel(_ rootPath: String) -> String {
        if rootPath == "/Applications" {
            return "/Applications"
        }
        let homeApps = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications").path
        if rootPath == homeApps {
            return "~/Applications"
        }
        return URL(fileURLWithPath: rootPath).lastPathComponent
    }

    private var detailPanel: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if completeSession.phase == .finished, let report = completeSession.report {
                    completeUninstallReportView(report)
                } else if let selectedItem = catalogController.selectedCatalogItem {
                    completeUninstallDetailView(for: selectedItem)
                } else if case .reading = detailController.phase {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(word("正在读取应用详情与关联线索…", "Loading app details…"))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button(word("取消读取", "Cancel")) {
                            detailController.cancel()
                        }
                    }
                } else if case .unavailable = detailController.phase {
                    Text(word("无法核实该应用包的本地范围或读取必要信息。",
                              "Could not verify the local bundle or read its required info."))
                        .foregroundStyle(.secondary)
                } else if let info = detailController.appInfo {
                    detailContent(info)
                } else if uninstall.outcome == .movedToSystemTrash {
                    removalReport
                } else {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(word("选择左侧应用查看全部关联缓存并卸载", "Select an app to inspect all caches and uninstall"))
                            .font(.headline)
                        Text(word("应用列表已自动加载。点击任意应用将自动扫描缓存、日志、偏好设置、Application Support 与容器，默认勾选所有可安全清理项，一键移入系统废纸篓。",
                                  "Your apps are loaded automatically. Select any app to scan caches, logs, preferences, Application Support, and containers, then move them to Trash."))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder
    private func completeUninstallDetailView(for item: InstalledAppListItem) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            // 应用顶部概览卡片
            HStack(alignment: .center, spacing: 12) {
                InstalledAppRowIcon(entry: item.entry)
                    .id(item.entry.installation)
                    .scaleEffect(1.25)
                    .frame(width: 44, height: 44)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Text(verbatim: item.entry.info.name)
                            .font(.title3.bold())
                        if let version = item.entry.info.version {
                            Text(verbatim: version)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        statusBadges(for: item)
                    }
                    Text(verbatim: item.entry.info.bundleID)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                    Text(verbatim: item.entry.path)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .textSelection(.enabled)
                }
                Spacer()
                Button(word("在访达中显示", "Reveal in Finder")) {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: item.entry.path)])
                }
                .controlSize(.small)
            }
            .padding(12)
            .background(.quaternary.opacity(0.28), in: RoundedRectangle(cornerRadius: 10))

            HStack(spacing: 16) {
                Text(verbatim: item.lastUseRow.label(isEnglish: isEnglish))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let appBytes = completeSession.scanResult?.appAllocatedBytes {
                    Text(word("本体占用：\(formatBytes(appBytes))", "App bundle: \(formatBytes(appBytes))"))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }

            if item.hasExactDuplicateBundleID || item.hasCaseOnlyDuplicateBundleID {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(word("检测到同 Bundle ID 的其他副本，为避免误伤，关联共享数据已自动锁定保留。",
                              "Another copy with this Bundle ID exists. Shared data is automatically locked to prevent data loss."))
                        .font(.caption)
                        .foregroundStyle(.orange)
                    Spacer()
                    Button(word("只看这些副本", "Show Copies")) {
                        catalogController.duplicateFocusBundleID = item.entry.info.bundleID
                    }
                    .controlSize(.small)
                }
                .padding(8)
                .background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
            }

            if let quitError = completeSession.quitFailedMessage {
                Text(verbatim: quitError)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.red.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
            }

            switch completeSession.phase {
            case .scanning:
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(word("正在深度扫描关联缓存、日志、偏好设置与容器…",
                              "Scanning associated caches, logs, preferences, and containers…"))
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 8)

            case .quittingApp:
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(word("正在优雅退出运行中的应用…", "Quitting running app…"))
                }
                .padding(.vertical, 8)

            case .uninstalling:
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(word("正在将应用本体及所选关联缓存移入系统废纸篓…",
                              "Moving app bundle and selected caches/data to Trash…"))
                }
                .padding(.vertical, 8)

            case .ready, .confirming:
                if let result = completeSession.scanResult {
                    completeArtifactsSection(result: result, item: item)
                    completeUninstallActionSection(result: result, item: item)
                }

            case let .failed(message):
                Text(verbatim: message)
                    .foregroundStyle(.red)

            default:
                EmptyView()
            }
        }
    }

    @ViewBuilder
    private func completeArtifactsSection(result: AppUninstallScanResult, item: InstalledAppListItem) -> some View {
        let grouped = AppUninstallArtifactCategory.allCases.compactMap { category -> (AppUninstallArtifactCategory, [AppUninstallArtifact])? in
            let list = result.artifacts.filter { $0.category == category }
            return list.isEmpty ? nil : (category, list)
        }

        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(word("关联缓存与数据（共发现 \(result.artifacts.count) 项）",
                          "Associated Caches & Data (\(result.artifacts.count) found)"))
                    .font(.headline)
                Spacer()
                if completeSession.selectableArtifactsCount > 0, completeSession.phase == .ready {
                    Button(word("全选可清理项", "Select All")) {
                        completeSession.setAllSelectable(true)
                    }
                    .controlSize(.small)
                    Button(word("全不选", "Deselect All")) {
                        completeSession.setAllSelectable(false)
                    }
                    .controlSize(.small)
                }
            }

            if grouped.isEmpty {
                Text(word("未在 ~/Library 标准目录发现额外缓存或配置文件；卸载将仅移除应用本体。",
                          "No additional caches or configuration files were found in ~/Library; uninstall will remove the app bundle only."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.quaternary.opacity(0.2), in: RoundedRectangle(cornerRadius: 8))
            } else {
                ForEach(grouped, id: \.0) { category, list in
                    artifactGroupBox(category: category, items: list)
                }
            }
        }
    }

    private func artifactGroupBox(category: AppUninstallArtifactCategory, items: [AppUninstallArtifact]) -> some View {
        let selectable = items.filter(\.isSelectable)
        let allSelected = !selectable.isEmpty && selectable.allSatisfy { completeSession.selectedArtifactIDs.contains($0.id) }
        return GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(items) { artifact in
                    HStack(alignment: .top, spacing: 8) {
                        if artifact.isSelectable {
                            Toggle(isOn: Binding(
                                get: { completeSession.selectedArtifactIDs.contains(artifact.id) },
                                set: { completeSession.setSelected(artifact.id, isSelected: $0) }
                            )) {
                                EmptyView()
                            }
                            .toggleStyle(.checkbox)
                            .labelsHidden()
                            .disabled(completeSession.phase != .ready)
                        } else {
                            Image(systemName: "lock.fill")
                                .foregroundStyle(.orange)
                                .frame(width: 16)
                        }

                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(verbatim: artifact.displayName)
                                    .font(.callout.weight(.medium))
                                    .lineLimit(1)
                                Spacer()
                                Text(verbatim: artifact.allocatedBytes.map(formatBytes) ?? word("大小未知", "Unknown"))
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            Text(verbatim: artifact.path)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .help(artifact.path)
                            switch artifact.protection {
                            case .none:
                                Text(verbatim: artifact.reason)
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                            case let .denylistProtected(reason):
                                Text(word("红线保护已锁定：\(reason)", "Protected: \(reason)"))
                                    .font(.caption2)
                                    .foregroundStyle(.orange)
                            case let .sharedConflict(reason):
                                Text(word("共享冲突已锁定：\(reason)", "Shared conflict: \(reason)"))
                                    .font(.caption2)
                                    .foregroundStyle(.orange)
                            case .permissionDenied:
                                Text(word("权限不足已锁定", "Permission denied"))
                                    .font(.caption2)
                                    .foregroundStyle(.orange)
                            }
                        }
                    }
                    if artifact.id != items.last?.id {
                        Divider()
                    }
                }
            }
            .padding(4)
        } label: {
            HStack {
                Text(verbatim: category.title(isEnglish: isEnglish))
                    .font(.subheadline.weight(.semibold))
                Text("(\(items.count))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                if !selectable.isEmpty, completeSession.phase == .ready {
                    Button(allSelected ? word("取消本组", "Uncheck Group") : word("全选本组", "Check Group")) {
                        completeSession.setCategorySelected(category, isSelected: !allSelected)
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                }
            }
        }
    }

    @ViewBuilder
    private func completeUninstallActionSection(result: AppUninstallScanResult, item: InstalledAppListItem) -> some View {
        let totalCount = 1 + completeSession.selectedArtifactsCount
        let totalBytes = completeSession.estimatedTotalSelectedBytes

        Divider()
        if item.isCurrentApp {
            Text(word("这是当前正在运行的 SpaceGuard 应用，受保护不可卸载。",
                      "This is the currently running SpaceGuard app and cannot be uninstalled here."))
                .foregroundStyle(.secondary)
        } else if item.isSystemProtected {
            Text(word("这是系统内置应用（com.apple.*），受保护不可卸载。",
                      "This is a system app (com.apple.*) and is protected from uninstall."))
                .foregroundStyle(.secondary)
        } else if completeSession.phase == .confirming {
            VStack(alignment: .leading, spacing: 10) {
                Text(word("确认彻底卸载「\(result.appName)」？", "Confirm uninstalling \"\(result.appName)\"?"))
                    .font(.headline)
                Text(word("共 \(totalCount) 项（应用本体 + \(completeSession.selectedArtifactsCount) 项关联缓存与配置），预计清理 \(formatBytes(totalBytes))。将直接移入系统废纸篓，不提供应用内撤销。",
                          "\(totalCount) item(s) total (app bundle + \(completeSession.selectedArtifactsCount) associated caches/data), estimated \(formatBytes(totalBytes)). Items will be moved to macOS Trash with no in-app undo."))
                    .font(.callout)
                    .foregroundStyle(.orange)
                if item.isRunning {
                    Text(word("该应用当前正在运行，确认后将先自动退出该应用再执行卸载。",
                              "This app is currently running and will be quit gracefully before uninstalling."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                HStack(spacing: 10) {
                    Button(word("取消", "Cancel")) {
                        completeSession.cancelConfirmation()
                    }
                    .keyboardShortcut(.cancelAction)
                    Button(word("确认移入废纸篓", "Confirm Move to Trash"), role: .destructive) {
                        completeSession.confirmAndUninstall(isRunning: item.isRunning)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                }
            }
            .padding(12)
            .background(Color.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
        } else {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(word("已选 \(totalCount) 项（本体 + \(completeSession.selectedArtifactsCount) 项关联缓存与数据）",
                              "Selected \(totalCount) item(s) (app + \(completeSession.selectedArtifactsCount) associated item(s))"))
                        .font(.callout.weight(.medium))
                    Text(word("预计清理体积：\(formatBytes(totalBytes)) · 直接移入系统废纸篓",
                              "Estimated size: \(formatBytes(totalBytes)) · Moves directly to Trash"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button(
                    item.isRunning
                        ? word("退出并彻底卸载…", "Quit & Uninstall…")
                        : word("一键彻底卸载…", "Uninstall Completely…"),
                    role: .destructive
                ) {
                    completeSession.requestConfirmation()
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
            }
        }
    }

    private func completeUninstallReportView(_ report: AppUninstallExecutionReport) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: report.failedOrSkippedResults.isEmpty ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .font(.title2)
                    .foregroundStyle(report.failedOrSkippedResults.isEmpty ? .green : .orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text(word("「\(report.appName)」卸载完成", "Finished uninstalling \"\(report.appName)\""))
                        .font(.headline)
                    Text(word("已移入废纸篓 \(report.movedCount)/\(report.itemResults.count) 项 · 清理约 \(formatBytes(report.estimatedCleanedBytes))",
                              "Moved \(report.movedCount)/\(report.itemResults.count) item(s) to Trash · ~\(formatBytes(report.estimatedCleanedBytes))"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button(word("刷新列表", "Refresh List")) {
                    completeSession.reset()
                    catalogController.reload()
                }
                .controlSize(.small)
            }
            .padding(12)
            .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 10))

            ForEach(report.itemResults) { item in
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: item.succeeded ? "checkmark.circle.fill" : "xmark.circle.fill")
                        .foregroundStyle(item.succeeded ? .green : .orange)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: item.displayName)
                            .font(.callout.weight(.medium))
                        Text(verbatim: item.path)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        switch item.outcome {
                        case .movedToTrash:
                            Text(word("已移入系统废纸篓", "Moved to Trash"))
                                .font(.caption2)
                                .foregroundStyle(.green)
                        case let .skipped(reason):
                            Text(word("已跳过：\(reason)", "Skipped: \(reason)"))
                                .font(.caption2)
                                .foregroundStyle(.orange)
                        case let .failed(reason):
                            Text(word("失败：\(reason)", "Failed: \(reason)"))
                                .font(.caption2)
                                .foregroundStyle(.red)
                        }
                    }
                    Spacer()
                    if !item.succeeded {
                        Button(word("在访达中显示", "Reveal")) {
                            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: item.path)])
                        }
                        .controlSize(.mini)
                    }
                }
                Divider()
            }
        }
    }

    private func formatBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: max(0, bytes), countStyle: .file)
    }

    private func detailContent(_ info: SelectedLocalAppInfo) -> some View {
        let report = SelectedLocalAppPreviewReport(info: info, isEnglish: isEnglish)
        return VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: report.title)
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            LabeledContent(report.nameLabel) { Text(verbatim: report.info.name).textSelection(.enabled) }
            LabeledContent("Bundle ID") { Text(verbatim: report.info.bundleID).textSelection(.enabled) }
            LabeledContent(report.versionLabel) { Text(verbatim: report.version).textSelection(.enabled) }
            if let path = detailController.confirmedLocation {
                Text(word("已确认位置（上次读取）", "Confirmed location (last read)")).font(.caption.bold())
                Text(verbatim: path)
                    .font(.callout.monospaced())
                    .lineLimit(nil)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            } else {
                Text(word("位置未知", "Location unknown")).foregroundStyle(.secondary)
            }
            Text(verbatim: report.signatureStatus).foregroundStyle(.secondary)

            if let item = verifiedSelectedCatalogItem, (item.hasExactDuplicateBundleID || item.hasCaseOnlyDuplicateBundleID) {
                HStack(spacing: 8) {
                    Text(item.hasExactDuplicateBundleID
                         ? word("检测到同 Bundle ID 的其他副本，共享数据归属未核实。",
                                "Another copy with this Bundle ID exists. Shared data ownership is unverified.")
                         : word("检测到仅大小写不同的 Bundle ID 副本，相关数据归属未核实。",
                                "Another copy has a Bundle ID differing only in case. Related data ownership is unverified."))
                        .font(.caption.bold())
                        .foregroundStyle(.orange)
                    Button(word("只看这些副本", "Show Copies")) {
                        catalogController.duplicateFocusBundleID = item.entry.info.bundleID
                    }
                    .controlSize(.small)
                }
            }

            if let automatic = detailController.automatic {
                SelectedAppAutomaticDetails(preview: automatic, isEnglish: isEnglish, manual: true)
                if let reader = ruleCacheReader, let snapshot = detailController.snapshot,
                   verifiedSelectedCatalogItem != nil {
                    SelectedAppRuleCacheDetails(snapshot: snapshot, cache: automatic.cache, reader: reader,
                                                isEnglish: isEnglish)
                        .id(snapshot.generation)
                }
                if case .unverified = automatic.cache, uninstall.prompt == nil,
                   !uninstall.isSubmitting, uninstall.outcome == nil {
                    if let item = verifiedSelectedCatalogItem, let snapshot = detailController.snapshot,
                       let proof = automatic.manualCache, ManualCacheRemoval.eligible(snapshot, list: catalogController),
                       item.isUninstallEligible {
                        let row = ManualCacheSelection.Row(proof)
                        let scope = ManualCacheSelection.Scope(snapshot)
                        Toggle(word("同时移入这个缓存目录及其中所有项目（默认保留）",
                                    "Also move this cache folder and everything inside to Trash (off by default)"),
                               isOn: Binding(get: { catalogController.cacheSelection.contains(row, in: scope) }, set: { checked in
                                   guard detailController.snapshot == snapshot, uninstall.prompt == nil else { return }
                                   catalogController.cacheSelection.set(row, checked: checked, in: scope)
                               }))
                        Text(verbatim: ManualCacheRemoval.usageText(proof.allocatedBytes, isEnglish: isEnglish))
                            .font(.caption).foregroundStyle(.secondary)
                        Text(word("归属未核实，可能影响其他应用。不能确定时请保留。", "Ownership is uncertain. Other apps may be affected. Keep it if unsure."))
                            .font(.caption).foregroundStyle(.orange)
                    } else {
                        Text(word("保留此目录：无法完整排除副本冲突、受保护项目或未识别数据。",
                                  "Kept: copies, protected items or unrecognized data cannot be ruled out."))
                    }
                }
                if automatic.cache == .readDenied, uninstall.outcome == nil {
                    settingsButton(.readDenied(.cache))
                }
            } else {
                Text(verbatim: report.ownershipStatus).foregroundStyle(.secondary)
            }

            uninstallSection
        }
    }

    @ViewBuilder
    private var removalReport: some View {
        Text(word("应用已移入系统废纸篓。", "App moved to Trash."))
        switch uninstall.cacheOutcome {
        case .movedToSystemTrash:
            Text(word("已勾选的缓存目录已移入废纸篓。", "Selected cache folder moved to Trash."))
        case .notExecuted:
            Text(word("勾选的缓存未移动：复核未通过。", "Selected cache not moved: verification failed."))
        case .unknown:
            Text(word("缓存结果未知，请检查原位置和废纸篓，不要重试。", "Cache result unknown. Check its location and Trash. Do not retry."))
        case nil:
            Text(word("保留缓存、设置和用户数据。", "Caches, preferences and user data were kept."))
        }
    }

    @ViewBuilder
    private var uninstallSection: some View {
        Divider()
        if uninstall.isSubmitting {
            ProgressView(word("正在卸载…", "Uninstalling…"))
        } else if let result = uninstall.outcome {
            switch result {
            case .movedToSystemTrash:
                removalReport
            case .notExecuted:
                Text(word("未卸载。应用和关联数据均保留。", "Not uninstalled. The app and related data were kept."))
                if uninstall.cacheRequest != nil || uninstall.cacheOutcome != nil {
                    Text(word("已选缓存未执行。请刷新并重新核对应用和目录。", "Selected cache not moved. Refresh and check the app and folder again."))
                }
                diagnosisGuidance(uninstall.diagnosis ?? .preflightUnverified)
            case .unknown:
                Text(word("卸载结果未确认。缓存、设置和用户数据均保留。",
                          "Uninstall unconfirmed. Caches, preferences and user data were kept."))
                    .foregroundStyle(.orange)
                if let diagnosis = uninstall.diagnosis, diagnosis != .trashUnconfirmed {
                    diagnosisGuidance(diagnosis)
                }
                if uninstall.diagnosis != .trashAccessDenied {
                    diagnosisGuidance(.trashUnconfirmed)
                }
            }
        } else if let prompt = uninstall.prompt {
            Text(word("确认卸载这 1 个应用？", "Uninstall this one app?")).font(.headline)
            Text(verbatim: prompt.path).font(.body.monospaced()).textSelection(.enabled)
                .lineLimit(nil).fixedSize(horizontal: false, vertical: true)
            Text(verbatim: prompt.bundleID).textSelection(.enabled)
            if let cache = uninstall.cacheRequest {
                Text(word("本体卸载成功后，同时将以下目录及全部内容移入废纸篓。归属不确定，可能影响其他应用。无应用内撤销，60 秒内确认。",
                          "After the app, move this folder and all contents to Trash. Ownership uncertain; other apps may be affected. No in-app undo. Confirm within 60 seconds."))
                    .foregroundStyle(.orange)
                Text(verbatim: cache.path).font(.body.monospaced()).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                Text(verbatim: cache.usageText(isEnglish: isEnglish)).foregroundStyle(.secondary)
            } else {
                Text(verbatim: prompt.warning(isEnglish: isEnglish))
                Text(word("保留缓存、设置和用户数据。确认在 60 秒内有效。",
                          "Caches, preferences and user data are kept. Confirm within 60 seconds."))
            }
            HStack {
                Button(word("取消", "Cancel")) { uninstall.cancel(prompt) }.keyboardShortcut(.cancelAction)
                Button(word("确认移入废纸篓", "Confirm Move to Trash"), role: .destructive) {
                    uninstall.confirm(prompt)
                }
            }
        } else if isConfirmedCurrentApp {
            Text(word("这是当前正在运行的 SpaceGuard 应用，受保护不可卸载。",
                      "This is the currently running SpaceGuard app and cannot be uninstalled here."))
                .foregroundStyle(.secondary)
        } else if isConfirmedSystemApp {
            Text(word("这是系统内置应用（com.apple.*），受保护不可卸载。",
                      "This is a system app (com.apple.*) and is protected from uninstall."))
                .foregroundStyle(.secondary)
        } else if let item = verifiedSelectedCatalogItem, item.isRunning {
            HStack(spacing: 8) {
                Text(word("该应用当前正在运行，请先退出后再点击“刷新列表”卸载。",
                          "This app is currently running. Quit it and refresh the list before uninstalling."))
                    .foregroundStyle(.orange)
            }
        } else {
            Button(word("卸载这个应用…", "Uninstall This App…"), role: .destructive) {
                catalogController.requestRemoval(detailController, uninstall: uninstall)
            }
            .disabled(detailController.confirmedLocation == nil)
        }
    }

    private var isConfirmedCurrentApp: Bool {
        if let item = verifiedSelectedCatalogItem {
            return item.isCurrentApp
        }
        guard let snapshot = detailController.snapshot else { return false }
        let byID = Bundle.main.bundleIdentifier.map {
            snapshot.installation.bundleID.utf8.elementsEqual($0.utf8)
        } ?? false
        let byPath = snapshot.path.utf8.elementsEqual(Bundle.main.bundleURL.path.utf8)
        return byID || byPath
    }

    private var isConfirmedSystemApp: Bool {
        if let item = verifiedSelectedCatalogItem {
            return item.isSystemProtected
        }
        guard let snapshot = detailController.snapshot else { return false }
        return snapshot.installation.bundleID.lowercased().hasPrefix("com.apple.")
    }

    private func diagnosisGuidance(_ diagnosis: UninstallAccessDiagnosis) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: diagnosis.message(isEnglish: isEnglish))
                .font(.caption)
                .fixedSize(horizontal: false, vertical: true)
            if diagnosis.settings != nil { settingsButton(diagnosis) }
        }
    }

    private func settingsButton(_ diagnosis: UninstallAccessDiagnosis) -> some View {
        Button(word("打开系统设置…", "Open System Settings…")) {
            if let prompt = uninstall.prompt { uninstall.cancel(prompt) }
            recovery.open(diagnosis)
        }
        .disabled(uninstall.isSubmitting || panel != nil)
    }

    private func selectApp(_ item: InstalledAppListItem) {
        guard !uninstall.isSubmitting, !completeSession.isBusy else { return }
        recovery.cancel()
        catalogController.open(item, detail: detailController, uninstall: uninstall)
        completeSession.inspect(item: item, allItems: catalogController.items)
    }

    private func pickCustomApp() {
        guard panel == nil, !uninstall.isSubmitting, !completeSession.isBusy else { return }
        uninstall.invalidate()
        completeSession.reset()
        catalogController.cacheSelection = ManualCacheSelection()
        recovery.cancel()
        let picker = NSOpenPanel()
        picker.canChooseFiles = true
        picker.canChooseDirectories = false
        picker.treatsFilePackagesAsDirectories = false
        picker.resolvesAliases = false
        picker.allowsMultipleSelection = false
        picker.allowedContentTypes = [.applicationBundle]
        picker.prompt = word("选择", "Select")
        panel = picker
        picker.begin { response in
            guard panel === picker else { return }
            panel = nil
            guard response == .OK, let url = picker.url else { return }
            catalogController.selectedCatalogItem = nil
            detailController.pickerCompleted(url, embedded: false)
        }
    }

    private func word(_ chinese: String, _ english: String) -> String {
        isEnglish ? english : chinese
    }
}
