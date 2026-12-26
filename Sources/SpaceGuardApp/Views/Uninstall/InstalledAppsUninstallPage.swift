import AppKit
import Darwin
import Foundation
import Observation
import SpaceGuardUninstaller
import SwiftUI
import UniformTypeIdentifiers

/// 应用所在位置的三类归属（标准应用程序目录、便携/外部目录、以及可放心清理的临时/构建产物）。
enum AppLocationGroup: String, CaseIterable, Sendable, Equatable, Hashable {
    /// 位于标准应用程序目录（`/Applications`、`~/Applications` 及其一级子目录）
    case applicationsDirectory
    /// 位于非应用程序目录的独立/便携软件（如用户自定义目录、`~/Downloads`、`~/Desktop`、外接盘等）
    case externalLocation
    /// 临时目录或开发编译构建产物（如 `/private/tmp`、`DerivedData`、`.build`、`Caskroom` 等，通常可放心清理）
    case temporaryOrBuild
}

/// 应用列表中的单个已核实本机应用条目（包含位置分类、运行态、保护态与同标识多副本标记）。
struct InstalledAppListItem: Sendable, Equatable, Identifiable {
    let entry: LocalInstalledAppCatalog.Entry
    let lastUseRow: AppLastUseRow
    let isRunning: Bool
    let isSystemProtected: Bool
    let isCurrentApp: Bool
    var hasExactDuplicateBundleID: Bool
    var hasCaseOnlyDuplicateBundleID: Bool
    let locationGroup: AppLocationGroup

    init(
        entry: LocalInstalledAppCatalog.Entry,
        lastUseRow: AppLastUseRow,
        isRunning: Bool,
        isSystemProtected: Bool,
        isCurrentApp: Bool,
        hasExactDuplicateBundleID: Bool,
        hasCaseOnlyDuplicateBundleID: Bool,
        locationGroup: AppLocationGroup = .applicationsDirectory
    ) {
        self.entry = entry
        self.lastUseRow = lastUseRow
        self.isRunning = isRunning
        self.isSystemProtected = isSystemProtected
        self.isCurrentApp = isCurrentApp
        self.hasExactDuplicateBundleID = hasExactDuplicateBundleID
        self.hasCaseOnlyDuplicateBundleID = hasCaseOnlyDuplicateBundleID
        self.locationGroup = locationGroup
    }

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

/// 仅限主线程的有界应用图标缓存：统一将 1024px 系统大图标下采样为 64×64（32pt @2x），总内存封顶 4 MB。
@MainActor
private enum InstalledAppIconCache {
    static let storage: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 128
        cache.totalCostLimit = 4 * 1024 * 1024
        return cache
    }()

    static func cacheKey(for entry: LocalInstalledAppCatalog.Entry) -> NSString {
        "\(entry.installation.volumeID)-\(entry.installation.fileID)-\(entry.path)" as NSString
    }

    /// 把系统返回的多分辨率巨型 `NSImage` 缩为紧凑 32pt 位图，单张内存从 ~1 MB 骤降至 ~16 KB。
    static func downsample(_ image: NSImage, targetPointSize: CGFloat = 32) -> NSImage {
        let target = NSSize(width: targetPointSize, height: targetPointSize)
        let small = NSImage(size: target)
        small.lockFocus()
        defer { small.unlockFocus() }
        NSGraphicsContext.current?.imageInterpolation = .high
        image.draw(in: NSRect(origin: .zero, size: target), from: .zero, operation: .copy, fraction: 1.0)
        return small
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
                let key = InstalledAppIconCache.cacheKey(for: entry)
                if let cached = InstalledAppIconCache.storage.object(forKey: key) {
                    icon = cached
                } else if let loaded = Self.loadIcon(for: entry) {
                    let compact = InstalledAppIconCache.downsample(loaded)
                    InstalledAppIconCache.storage.setObject(compact, forKey: key, cost: 16 * 1024)
                    icon = compact
                }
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

    enum LocationFilter: String, CaseIterable, Identifiable {
        case all
        case applicationsDirectory
        case externalLocation
        case temporaryOrBuild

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
    var locationFilter: LocationFilter = .all
    var duplicateFocusBundleID: String?

    @ObservationIgnored private var loadGeneration = UUID()
    @ObservationIgnored private var worker: Task<Void, Never>?

    let catalog: LocalInstalledAppCatalog
    private let spotlightReader: SelectedAppSpotlightReader
    private let runningBundleIDsProvider: @Sendable () -> Set<String>
    private let externalAppsProvider: @Sendable () -> [LocalInstalledAppCatalog.Entry]
    private let currentBundleID: String?
    private let currentBundlePath: String?
    private let referenceDate: @Sendable () -> (Date, Calendar)

    init(
        catalog: LocalInstalledAppCatalog? = nil,
        spotlightReader: SelectedAppSpotlightReader = SelectedAppSpotlightReader(),
        runningBundleIDsProvider: @escaping @Sendable () -> Set<String> = InstalledAppsListController.defaultRunningBundleIDs,
        externalAppsProvider: (@Sendable () -> [LocalInstalledAppCatalog.Entry])? = nil,
        currentBundleID: String? = Bundle.main.bundleIdentifier,
        currentBundlePath: String? = Bundle.main.bundleURL.path,
        referenceDate: @escaping @Sendable () -> (Date, Calendar) = { (.now, .current) }
    ) {
        let resolvedCatalog = catalog ?? LocalInstalledAppCatalog()
        self.catalog = resolvedCatalog
        self.spotlightReader = spotlightReader
        self.runningBundleIDsProvider = runningBundleIDsProvider
        // 生产默认调用（未传自定义测试目录）自动启用非应用目录发现（含运行中独立应用与 SpaceGuard 自身）；
        // 单测若传入自定义测试目录且未显式提供 externalAppsProvider，则保持隔离不扫宿主机。
        if let externalAppsProvider {
            self.externalAppsProvider = externalAppsProvider
        } else if catalog == nil {
            let currentURL = Bundle.main.bundleURL
            self.externalAppsProvider = {
                InstalledAppsListController.defaultDiscoverExternalApps(currentBundleURL: currentURL)
            }
        } else {
            self.externalAppsProvider = { [] }
        }
        self.currentBundleID = currentBundleID
        self.currentBundlePath = currentBundlePath
        self.referenceDate = referenceDate
    }

    private nonisolated static func defaultRunningBundleIDs() -> Set<String> {
        var ids = Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
        if let selfID = Bundle.main.bundleIdentifier, !selfID.isEmpty {
            ids.insert(selfID)
        }
        return ids
    }

    /// 通用发现非应用程序目录的独立/便携 `.app` 与临时/构建产物：
    /// 1) 当前正在运行的本应用（SpaceGuard 自身，无论处于何种路径）；
    /// 2) 当前正在运行的其他非系统顶层 `.app`；
    /// 3) 原生 Spotlight `MDQuery` 全局索引（毫秒级，零扫盘，覆盖任意自定义目录与编译构建产物）；
    /// 4) Spotlight 默认不索引的临时区（`/private/tmp` 限 3 层补漏）及常见用户目录（`Downloads` / `Desktop` 等）。
    nonisolated static func defaultDiscoverExternalApps(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        currentBundleURL: URL? = Bundle.main.bundleURL,
        runningAppURLs: [URL]? = nil,
        spotlightAppURLs: [URL]? = nil,
        temporaryRoots: [URL] = [URL(fileURLWithPath: "/private/tmp", isDirectory: true)]
    ) -> [LocalInstalledAppCatalog.Entry] {
        var discovered: [LocalInstalledAppCatalog.Entry] = []
        var seenIdentities = Set<AppInstallationKey>()
        let homeAppsPath = homeDirectory.appendingPathComponent("Applications", isDirectory: true).path

        func isInsideStandardApplications(_ path: String) -> Bool {
            path.hasPrefix("/Applications/") || path.hasPrefix(homeAppsPath + "/")
        }

        func appendIfNew(_ entry: LocalInstalledAppCatalog.Entry?) {
            guard let entry else { return }
            guard seenIdentities.insert(entry.installation).inserted else { return }
            discovered.append(entry)
        }

        // 1. 当前正在运行的自身应用（即使位于 /private/tmp 或任意目录）
        if let currentBundleURL {
            appendIfNew(LocalInstalledAppCatalog.inspectStandaloneApp(at: currentBundleURL))
        }

        // 2. 当前正在运行的非系统顶层 .app
        let activeURLs = runningAppURLs ?? NSWorkspace.shared.runningApplications.compactMap(\.bundleURL)
        for appURL in activeURLs {
            if Task.isCancelled { break }
            appendIfNew(LocalInstalledAppCatalog.inspectStandaloneApp(at: appURL))
        }

        // 3. 原生 Spotlight MDQuery 全局毫秒级检索（跳过标准 /Applications 与噪声路径）
        let indexedURLs = spotlightAppURLs ?? LocalInstalledAppCatalog.discoverSpotlightAppURLs(limit: 1500)
        for appURL in indexedURLs {
            if Task.isCancelled { break }
            if isInsideStandardApplications(appURL.path) { continue }
            appendIfNew(LocalInstalledAppCatalog.inspectStandaloneApp(at: appURL))
        }

        // 4. Spotlight 天然盲区补漏：/private/tmp（最多 3 层，遇到 .app 即止）
        if !temporaryRoots.isEmpty {
            let tempEntries = LocalInstalledAppCatalog.discoverTemporaryApps(roots: temporaryRoots, maxDepth: 3)
            for entry in tempEntries {
                if Task.isCancelled { break }
                appendIfNew(entry)
            }
        }

        // 5. 常见用户便携目录浅层补漏（防刚解压尚未入 Spotlight 索引）
        let externalRoots = LocalInstalledAppCatalog.defaultExternalApplicationRoots(homeDirectory: homeDirectory)
        let externalSnapshot = LocalInstalledAppCatalog(roots: externalRoots, maxEntriesPerRoot: 256).scan()
        for entry in externalSnapshot.apps {
            if Task.isCancelled { break }
            appendIfNew(entry)
        }

        return discovered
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
        let externalProvider = self.externalAppsProvider
        let currentBundleID = self.currentBundleID
        let currentBundlePath = self.currentBundlePath
        let canonicalCurrentPath: String? = currentBundlePath.map { raw in
            if let ptr = Darwin.realpath(raw, nil) {
                defer { free(ptr) }
                return String(cString: ptr)
            }
            return raw
        }
        let referenceDate = self.referenceDate

        let operation = Task { [weak self] in
            let background = Task.detached(priority: .userInitiated) {
                let snapshot = catalog.scan()
                if Task.isCancelled { return (snapshot, [InstalledAppListItem]()) }

                // 合并标准应用目录与非应用目录应用（按物理身份 volumeID+fileID 去重，标准目录优先归类）
                var taggedEntries: [(entry: LocalInstalledAppCatalog.Entry, group: AppLocationGroup)] = []
                taggedEntries.reserveCapacity(snapshot.apps.count + 16)
                var seenPhysicalIDs = Set<String>()
                for entry in snapshot.apps {
                    let physKey = "\(entry.installation.volumeID):\(entry.installation.fileID)"
                    if seenPhysicalIDs.insert(physKey).inserted {
                        taggedEntries.append((entry, .applicationsDirectory))
                    }
                }
                let externalApps = externalProvider()
                for entry in externalApps {
                    if Task.isCancelled { break }
                    let physKey = "\(entry.installation.volumeID):\(entry.installation.fileID)"
                    if seenPhysicalIDs.insert(physKey).inserted {
                        let group: AppLocationGroup = LocalInstalledAppCatalog.isTemporaryOrBuildArtifactPath(entry.path)
                            ? .temporaryOrBuild
                            : .externalLocation
                        taggedEntries.append((entry, group))
                    }
                }

                let runningIDs = runningProvider()
                var installations: [AppLastUseInstallation] = []
                var evidences: [AppLastUseEvidence] = []
                installations.reserveCapacity(taggedEntries.count)
                evidences.reserveCapacity(taggedEntries.count)

                for (entry, _) in taggedEntries {
                    if Task.isCancelled { break }
                    let isCurrent = Self.matchesCurrentApp(
                        entry: entry,
                        currentBundleID: currentBundleID,
                        currentBundlePath: currentBundlePath,
                        canonicalCurrentPath: canonicalCurrentPath
                    )
                    let isRunning: Bool
                    if isCurrent {
                        isRunning = true
                    } else if let currentBundleID, !currentBundleID.isEmpty,
                              entry.info.bundleID.utf8.elementsEqual(currentBundleID.utf8),
                              let canonicalCurrentPath, canonicalCurrentPath.lowercased().hasSuffix(".app") {
                        // 与当前应用同 Bundle ID 但路径不同的历史副本（例如 /private/tmp 下的旧打包版本）：
                        // 不应因自身运行而被误判为运行中，从而允许用户放心清理旧版 .app 本体（共享数据已由多副本锁保护）
                        isRunning = false
                    } else {
                        isRunning = runningIDs.contains(entry.info.bundleID)
                    }
                    installations.append(
                        AppLastUseInstallation(
                            installation: entry.installation,
                            displayName: entry.info.name,
                            path: entry.path
                        )
                    )
                    if isRunning {
                        evidences.append(AppLastUseEvidence(installation: entry.installation, kind: .running))
                    } else if let date = spotlightReader.readLastOpened(for: entry) {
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
                built.reserveCapacity(taggedEntries.count)
                for (entry, group) in taggedEntries {
                    let isCurrent = Self.matchesCurrentApp(
                        entry: entry,
                        currentBundleID: currentBundleID,
                        currentBundlePath: currentBundlePath,
                        canonicalCurrentPath: canonicalCurrentPath
                    )
                    let isRunning: Bool
                    if isCurrent {
                        isRunning = true
                    } else if let currentBundleID, !currentBundleID.isEmpty,
                              entry.info.bundleID.utf8.elementsEqual(currentBundleID.utf8),
                              let canonicalCurrentPath, canonicalCurrentPath.lowercased().hasSuffix(".app") {
                        // 与当前应用同 Bundle ID 但路径不同的历史副本（例如 /private/tmp 下的旧打包版本）：
                        // 不应因自身运行而被误判为运行中，从而允许用户放心清理旧版 .app 本体（共享数据已由多副本锁保护）
                        isRunning = false
                    } else {
                        isRunning = runningIDs.contains(entry.info.bundleID)
                    }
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
                    built.append(
                        InstalledAppListItem(
                            entry: entry,
                            lastUseRow: row,
                            isRunning: isRunning,
                            isSystemProtected: isSystem,
                            isCurrentApp: isCurrent,
                            hasExactDuplicateBundleID: false,
                            hasCaseOnlyDuplicateBundleID: false,
                            locationGroup: group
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
        clearSelectionIfFilteredOut(detail: detail, uninstall: uninstall)
    }

    func applyLocationFilter(_ location: LocationFilter, detail: SelectedLocalAppPreviewController,
                             uninstall: SingleAppUninstallController) {
        guard location != locationFilter, !uninstall.isSubmitting else { return }
        locationFilter = location
        clearSelectionIfFilteredOut(detail: detail, uninstall: uninstall)
    }

    private func clearSelectionIfFilteredOut(detail: SelectedLocalAppPreviewController,
                                             uninstall: SingleAppUninstallController) {
        guard let selectedCatalogItem, !filteredItems.contains(selectedCatalogItem) else { return }
        self.selectedCatalogItem = nil
        cacheSelection = ManualCacheSelection()
        uninstall.invalidate()
        detail.cancel()
    }

    var applicationsDirectoryCount: Int {
        items.filter { $0.locationGroup == .applicationsDirectory }.count
    }

    var externalLocationCount: Int {
        items.filter { $0.locationGroup == .externalLocation }.count
    }

    var temporaryOrBuildCount: Int {
        items.filter { $0.locationGroup == .temporaryOrBuild }.count
    }

    private nonisolated static func matchesCurrentApp(
        entry: LocalInstalledAppCatalog.Entry,
        currentBundleID: String?,
        currentBundlePath: String?,
        canonicalCurrentPath: String?
    ) -> Bool {
        // 当存在明确的当前 .app 路径时，精确按路径识别当前运行副本，
        // 让位于其他路径（如 /private/tmp 旧打包版本）的同 Bundle ID 副本可以被正常清理。
        if let currentBundlePath, currentBundlePath.lowercased().hasSuffix(".app") {
            if entry.path.utf8.elementsEqual(currentBundlePath.utf8) {
                return true
            }
            if let canonicalCurrentPath, entry.path.utf8.elementsEqual(canonicalCurrentPath.utf8) {
                return true
            }
            return false
        }
        if let currentBundleID, !currentBundleID.isEmpty,
           entry.info.bundleID.utf8.elementsEqual(currentBundleID.utf8) {
            return true
        }
        return false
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
            switch locationFilter {
            case .all:
                break
            case .applicationsDirectory:
                guard item.locationGroup == .applicationsDirectory else { return false }
            case .externalLocation:
                guard item.locationGroup == .externalLocation else { return false }
            case .temporaryOrBuild:
                guard item.locationGroup == .temporaryOrBuild else { return false }
            }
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
            if catalogController.locationFilter == .temporaryOrBuild {
                FreshCard(padding: 9, cornerRadius: 10, tint: SpaceGuardTheme.warmAmber) {
                    HStack(spacing: 8) {
                        Image(systemName: "hammer.fill")
                            .font(.caption)
                            .foregroundStyle(SpaceGuardTheme.warmAmber)
                        Text(word("此分类汇聚临时目录（/private/tmp）与编译构建产物（DerivedData、.build 等），除运行中的自身外通常均可放心清理。",
                                  "Collects apps in temporary folders (/private/tmp) and build outputs (DerivedData, .build). Safe to remove except the running app itself."))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                    }
                }
            }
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
        HStack(alignment: .center, spacing: 12) {
            FreshIconBadge(
                systemName: "trash.slash.fill",
                color: SpaceGuardTheme.brandTeal,
                size: 38,
                iconSize: 18
            )
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Text(word("已安装应用", "Installed Apps"))
                        .font(.system(.title2, design: .rounded, weight: .bold))
                    if catalogController.phase == .loaded {
                        FreshPillBadge(
                            title: "\(catalogController.items.count)",
                            color: SpaceGuardTheme.brandTeal
                        )
                    }
                    if catalogController.phase == .loading {
                        ProgressView().controlSize(.small)
                    }
                }
                Text(word("连同关联缓存与配置，干干净净移除应用",
                          "Remove apps along with their caches and support files."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                recovery.cancel()
                if let prompt = uninstall.prompt { uninstall.cancel(prompt) }
                completeSession.reset()
                catalogController.cacheSelection = ManualCacheSelection()
                catalogController.reload()
            } label: {
                Label(word("刷新列表", "Refresh"), systemImage: "arrow.clockwise")
            }
            .buttonStyle(.bordered)
            .disabled(catalogController.phase == .loading || uninstall.isSubmitting || completeSession.isBusy)

            Button(word("选择其他位置…", "Choose Other Location…"), action: pickCustomApp)
                .buttonStyle(.bordered)
                .disabled(panel != nil || uninstall.isSubmitting || completeSession.isBusy)
        }
    }

    private var controlsBar: some View {
        FreshCard(padding: 10, cornerRadius: 12) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                    Picker(word("来源分类", "Location"), selection: Binding(
                        get: { catalogController.locationFilter },
                        set: { catalogController.applyLocationFilter($0, detail: detailController, uninstall: uninstall) }
                    )) {
                        Text(word("全部 (\(catalogController.items.count))",
                                  "All (\(catalogController.items.count))"))
                            .tag(InstalledAppsListController.LocationFilter.all)
                        Text(word("应用程序 (\(catalogController.applicationsDirectoryCount))",
                                  "Applications (\(catalogController.applicationsDirectoryCount))"))
                            .tag(InstalledAppsListController.LocationFilter.applicationsDirectory)
                        Text(word("便携/其他 (\(catalogController.externalLocationCount))",
                                  "Portable (\(catalogController.externalLocationCount))"))
                            .tag(InstalledAppsListController.LocationFilter.externalLocation)
                        Text(word("临时/构建 (\(catalogController.temporaryOrBuildCount))",
                                  "Temp & Build (\(catalogController.temporaryOrBuildCount))"))
                            .tag(InstalledAppsListController.LocationFilter.temporaryOrBuild)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(maxWidth: 580)
                    .disabled(uninstall.isSubmitting)

                    Spacer()

                    if catalogController.duplicateFocusBundleID != nil {
                        Button(word("清除副本筛选", "Clear Copy Filter")) {
                            catalogController.duplicateFocusBundleID = nil
                        }
                        .controlSize(.small)
                    }
                }

                HStack(spacing: 10) {
                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextField(word("搜索应用名称、Bundle ID 或路径", "Search name, Bundle ID, or path"), text: $catalogController.searchText)
                            .textFieldStyle(.plain)
                        if !catalogController.searchText.isEmpty {
                            Button {
                                catalogController.searchText = ""
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.caption)
                                    .foregroundStyle(.tertiary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .frame(minWidth: 200, maxWidth: 320)

                    Picker(word("筛选", "Filter"), selection: Binding(
                        get: { catalogController.filterMode },
                        set: { catalogController.applyFilter($0, detail: detailController, uninstall: uninstall) }
                    )) {
                        Text(word("全部状态", "All Status")).tag(InstalledAppsListController.FilterMode.all)
                        Text(word("可卸载", "Removable")).tag(InstalledAppsListController.FilterMode.removable)
                        Text(word("≥90 天未打开", "≥90 days unused"))
                            .tag(InstalledAppsListController.FilterMode.lastRecordedOpen90DaysAgo)
                        Text(word("运行中", "Running")).tag(InstalledAppsListController.FilterMode.running)
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .frame(maxWidth: 165)
                    .disabled(uninstall.isSubmitting)

                    Spacer()

                    Picker(word("排序", "Sort"), selection: $catalogController.sortMode) {
                        Text(word("按名称", "Name")).tag(InstalledAppsListController.SortMode.nameAscending)
                        Text(word("最久未打开", "Least Recently Opened")).tag(InstalledAppsListController.SortMode.leastRecentlyOpened)
                        Text(word("可卸载优先", "Removable First")).tag(InstalledAppsListController.SortMode.removableFirst)
                    }
                    .frame(width: 175)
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
                let inApps = rows.filter { $0.locationGroup == .applicationsDirectory }
                let externalApps = rows.filter { $0.locationGroup == .externalLocation }
                let tempBuildApps = rows.filter { $0.locationGroup == .temporaryOrBuild }
                let activeGroupCount = [inApps, externalApps, tempBuildApps].filter { !$0.isEmpty }.count
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        if catalogController.locationFilter == .all && activeGroupCount > 1 {
                            if !inApps.isEmpty {
                                appSectionHeader(
                                    title: word("应用程序目录", "Applications"),
                                    subtitle: "/Applications · ~/Applications",
                                    count: inApps.count,
                                    color: SpaceGuardTheme.brandTeal
                                )
                                ForEach(inApps) { item in
                                    appRowButton(item)
                                }
                            }
                            if !externalApps.isEmpty {
                                appSectionHeader(
                                    title: word("便携 / 其他位置", "Portable & Custom Folders"),
                                    subtitle: word("非应用目录中的独立软件", "Standalone apps outside Applications"),
                                    count: externalApps.count,
                                    color: SpaceGuardTheme.brandSky
                                )
                                .padding(.top, inApps.isEmpty ? 0 : 8)
                                ForEach(externalApps) { item in
                                    appRowButton(item)
                                }
                            }
                            if !tempBuildApps.isEmpty {
                                appSectionHeader(
                                    title: word("临时 / 构建产物", "Temp & Build Outputs"),
                                    subtitle: word("临时目录与编译产物，通常可放心清理", "Temp & build artifacts, generally safe to clean"),
                                    count: tempBuildApps.count,
                                    color: SpaceGuardTheme.warmAmber
                                )
                                .padding(.top, (inApps.isEmpty && externalApps.isEmpty) ? 0 : 8)
                                ForEach(tempBuildApps) { item in
                                    appRowButton(item)
                                }
                            }
                        } else {
                            ForEach(rows) { item in
                                appRowButton(item)
                            }
                        }
                    }
                    .padding(.trailing, 4)
                }
            }
        }
    }

    private func appSectionHeader(title: String, subtitle: String, count: Int, color: Color) -> some View {
        HStack(spacing: 6) {
            Circle()
                .fill(color)
                .frame(width: 7, height: 7)
            Text(verbatim: title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.primary)
            FreshPillBadge(title: "\(count)", color: color)
            Spacer()
            Text(verbatim: subtitle)
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .lineLimit(1)
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 4)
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
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text("·").foregroundStyle(.secondary)
                        Text(verbatim: item.lastUseRow.label(isEnglish: isEnglish))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }
            .padding(11)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                isSelected ? SpaceGuardTheme.selectedRowFill : SpaceGuardTheme.cardFill,
                in: RoundedRectangle(cornerRadius: 11, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .stroke(
                        isSelected ? SpaceGuardTheme.selectedRowBorder : SpaceGuardTheme.hairlineBorder,
                        lineWidth: isSelected ? 1.1 : 1
                    )
            )
        }
        .buttonStyle(.plain)
        .disabled(uninstall.isSubmitting)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func statusBadges(for item: InstalledAppListItem) -> some View {
        HStack(spacing: 4) {
            if item.isCurrentApp {
                badge(word("当前应用（自身）", "Current App"), color: SpaceGuardTheme.brandSky)
            } else if item.isSystemProtected {
                badge(word("系统内置", "System"), color: .secondary)
            } else if item.isRunning {
                badge(word("运行中", "Running"), color: SpaceGuardTheme.healthyGreen)
            }
            if item.locationGroup == .externalLocation {
                badge(word("便携/其他", "Portable"), color: SpaceGuardTheme.softIndigo)
            } else if item.locationGroup == .temporaryOrBuild {
                badge(word("临时/构建", "Temp/Build"), color: SpaceGuardTheme.warmAmber)
            }
            if item.hasExactDuplicateBundleID || item.hasCaseOnlyDuplicateBundleID {
                badge(word("多副本", "Copies"), color: SpaceGuardTheme.warmAmber)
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
        let homePath = FileManager.default.homeDirectoryForCurrentUser.path
        if rootPath == homePath + "/Applications" {
            return "~/Applications"
        }
        if rootPath.hasPrefix(homePath + "/") {
            return "~" + String(rootPath.dropFirst(homePath.count))
        }
        return rootPath
    }

    private var detailPanel: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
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
                        FreshCard(padding: 28, cornerRadius: 14) {
                            VStack(alignment: .center, spacing: 10) {
                                FreshIconBadge(
                                    systemName: "app.badge.checkmark",
                                    color: SpaceGuardTheme.brandTeal,
                                    size: 46,
                                    iconSize: 22
                                )
                                Text(word("选择左侧应用查看全部关联缓存并卸载", "Select an app to inspect all caches and uninstall"))
                                    .font(.headline)
                                Text(word("点击任意应用将自动扫描缓存、日志、偏好设置、Application Support 与容器，默认勾选所有可安全清理项，一键彻底移入系统废纸篓。",
                                          "Select any app to scan caches, logs, preferences, Application Support, and containers, then move them cleanly to Trash."))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .multilineTextAlignment(.center)
                                    .frame(maxWidth: 380)
                            }
                            .frame(maxWidth: .infinity)
                        }
                    }
                }
                .padding(.bottom, 12)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            if let selectedItem = catalogController.selectedCatalogItem,
               (completeSession.phase == .ready || completeSession.phase == .confirming),
               let result = completeSession.scanResult {
                completeUninstallPinnedFooter(result: result, item: selectedItem)
            }
        }
    }

    @ViewBuilder
    private func completeUninstallDetailView(for item: InstalledAppListItem) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            // 清新应用 Hero 卡片
            FreshCard(padding: 15, cornerRadius: 14) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .center, spacing: 14) {
                        InstalledAppRowIcon(entry: item.entry)
                            .id(item.entry.installation)
                            .scaleEffect(1.35)
                            .frame(width: 48, height: 48)
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 8) {
                                Text(verbatim: item.entry.info.name)
                                    .font(.system(.title3, design: .rounded, weight: .bold))
                                if let version = item.entry.info.version {
                                    FreshPillBadge(title: "v\(version)", color: .secondary)
                                }
                                statusBadges(for: item)
                            }
                            Text(verbatim: item.entry.info.bundleID)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                            Text(verbatim: item.entry.path)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .textSelection(.enabled)
                        }
                        Spacer()
                        Button {
                            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: item.entry.path)])
                        } label: {
                            Label(word("访达", "Finder"), systemImage: "folder")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }

                    HStack(spacing: 10) {
                        FreshMetricTile(
                            title: word("最近打开", "Last Opened"),
                            value: item.lastUseRow.label(isEnglish: isEnglish)
                        )
                        if let appBytes = completeSession.scanResult?.appAllocatedBytes {
                            FreshMetricTile(
                                title: word("应用本体", "App Bundle"),
                                value: formatBytes(appBytes)
                            )
                        } else if completeSession.isCalculatingSizes {
                            FreshMetricTile(
                                title: word("应用本体", "App Bundle"),
                                value: word("计算中…", "Sizing…")
                            )
                        }
                        if completeSession.phase == .ready || completeSession.phase == .confirming {
                            FreshMetricTile(
                                title: word("预计共清理", "Total Selected"),
                                value: completeSession.isCalculatingSizes && completeSession.estimatedTotalSelectedBytes == 0
                                    ? word("计算中…", "Sizing…")
                                    : formatBytes(completeSession.estimatedTotalSelectedBytes),
                                accent: SpaceGuardTheme.brandTeal
                            )
                        }
                    }
                }
            }

            if item.hasExactDuplicateBundleID || item.hasCaseOnlyDuplicateBundleID {
                FreshCard(padding: 11, cornerRadius: 12, tint: SpaceGuardTheme.warmAmber) {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(SpaceGuardTheme.warmAmber)
                        Text(word("检测到同 Bundle ID 的其他副本，为避免误伤，关联共享数据已自动锁定保留。",
                                  "Another copy with this Bundle ID exists. Shared data is automatically locked to prevent data loss."))
                            .font(.caption)
                            .foregroundStyle(SpaceGuardTheme.warmAmber)
                        Spacer()
                        Button(word("只看这些副本", "Show Copies")) {
                            catalogController.duplicateFocusBundleID = item.entry.info.bundleID
                        }
                        .controlSize(.small)
                        .buttonStyle(.bordered)
                    }
                }
            }

            if let quitError = completeSession.quitFailedMessage {
                FreshCard(padding: 11, cornerRadius: 12, tint: SpaceGuardTheme.alertCoral) {
                    Text(verbatim: quitError)
                        .font(.caption)
                        .foregroundStyle(SpaceGuardTheme.alertCoral)
                }
            }

            switch completeSession.phase {
            case .scanning:
                FreshCard(padding: 18, cornerRadius: 14) {
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        Text(word("正在深度扫描关联缓存、日志、偏好设置与容器…",
                                  "Scanning associated caches, logs, preferences, and containers…"))
                            .foregroundStyle(.secondary)
                    }
                }

            case .quittingApp:
                FreshCard(padding: 18, cornerRadius: 14) {
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        Text(word("正在优雅退出运行中的应用…", "Quitting running app…"))
                    }
                }

            case .uninstalling:
                FreshCard(padding: 18, cornerRadius: 14) {
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        Text(word("正在将应用本体及所选关联缓存移入系统废纸篓…",
                                  "Moving app bundle and selected caches/data to Trash…"))
                    }
                }

            case .ready, .confirming:
                if let result = completeSession.scanResult {
                    completeArtifactsSection(result: result, item: item)
                }

            case let .failed(message):
                FreshCard(padding: 14, cornerRadius: 12, tint: SpaceGuardTheme.alertCoral) {
                    Text(verbatim: message)
                        .foregroundStyle(SpaceGuardTheme.alertCoral)
                }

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
                Text(word("关联缓存与数据（共 \(result.artifacts.count) 项）",
                          "Associated Caches & Data (\(result.artifacts.count))"))
                    .font(.headline)
                Spacer()
                if completeSession.selectableArtifactsCount > 0, completeSession.phase == .ready {
                    Button(word("全选", "Select All")) {
                        completeSession.setAllSelectable(true)
                    }
                    .controlSize(.small)
                    .buttonStyle(.bordered)
                    Button(word("全不选", "None")) {
                        completeSession.setAllSelectable(false)
                    }
                    .controlSize(.small)
                    .buttonStyle(.bordered)
                }
            }

            if grouped.isEmpty {
                FreshCard(padding: 14, cornerRadius: 12) {
                    Text(word("未在 ~/Library 标准目录发现额外缓存或配置文件；卸载将仅移除应用本体。",
                              "No additional caches or configuration files were found in ~/Library; uninstall will remove the app bundle only."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else {
                ForEach(grouped, id: \.0) { category, list in
                    artifactGroupBox(category: category, items: list)
                }
            }
        }
    }

    private func categoryStyle(_ category: AppUninstallArtifactCategory) -> (icon: String, color: Color) {
        switch category {
        case .caches: return ("sparkles.rectangle.stack.fill", SpaceGuardTheme.brandSky)
        case .logs: return ("doc.text.fill", SpaceGuardTheme.brandTeal)
        case .preferences: return ("slider.horizontal.3", SpaceGuardTheme.softIndigo)
        case .applicationSupport: return ("shippingbox.fill", .blue)
        case .containers: return ("cube.box.fill", SpaceGuardTheme.healthyGreen)
        case .groupContainers: return ("square.stack.3d.up.fill", .purple)
        case .launchAgents: return ("bolt.circle.fill", SpaceGuardTheme.warmAmber)
        }
    }

    private func artifactGroupBox(category: AppUninstallArtifactCategory, items: [AppUninstallArtifact]) -> some View {
        let selectable = items.filter(\.isSelectable)
        let allSelected = !selectable.isEmpty && selectable.allSatisfy { completeSession.selectedArtifactIDs.contains($0.id) }
        let style = categoryStyle(category)
        return FreshCard(padding: 13, cornerRadius: 13) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    FreshIconBadge(systemName: style.icon, color: style.color, size: 26, iconSize: 12)
                    Text(verbatim: category.title(isEnglish: isEnglish))
                        .font(.subheadline.weight(.semibold))
                    FreshPillBadge(title: "\(items.count)", color: style.color)
                    Spacer()
                    if !selectable.isEmpty, completeSession.phase == .ready {
                        Button(allSelected ? word("取消本组", "Uncheck") : word("全选本组", "Check All")) {
                            completeSession.setCategorySelected(category, isSelected: !allSelected)
                        }
                        .buttonStyle(.borderless)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(SpaceGuardTheme.brandTeal)
                    }
                }

                Divider().opacity(0.6)

                ForEach(items) { artifact in
                    HStack(alignment: .top, spacing: 9) {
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
                                .font(.caption)
                                .foregroundStyle(SpaceGuardTheme.warmAmber)
                                .frame(width: 16)
                        }

                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(verbatim: artifact.displayName)
                                    .font(.callout.weight(.medium))
                                    .lineLimit(1)
                                Spacer()
                                Text(verbatim: artifact.allocatedBytes.map(formatBytes)
                                     ?? (completeSession.isCalculatingSizes ? word("计算中…", "Sizing…") : word("大小未知", "Unknown")))
                                    .font(.caption.monospacedDigit().weight(.medium))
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
                                    .foregroundStyle(SpaceGuardTheme.warmAmber)
                            case let .sharedConflict(reason):
                                Text(word("共享冲突已锁定：\(reason)", "Shared conflict: \(reason)"))
                                    .font(.caption2)
                                    .foregroundStyle(SpaceGuardTheme.warmAmber)
                            case .permissionDenied:
                                Text(word("权限不足已锁定", "Permission denied"))
                                    .font(.caption2)
                                    .foregroundStyle(SpaceGuardTheme.warmAmber)
                            }
                        }
                    }
                    if artifact.id != items.last?.id {
                        Divider().opacity(0.35)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func completeUninstallPinnedFooter(result: AppUninstallScanResult, item: InstalledAppListItem) -> some View {
        let totalCount = 1 + completeSession.selectedArtifactsCount
        let totalBytes = completeSession.estimatedTotalSelectedBytes

        FreshCard(
            padding: 13,
            cornerRadius: 14,
            tint: completeSession.phase == .confirming ? SpaceGuardTheme.alertCoral : nil
        ) {
            if item.isCurrentApp {
                HStack(spacing: 8) {
                    Image(systemName: "shield.fill").foregroundStyle(SpaceGuardTheme.brandSky)
                    Text(word("这是当前正在运行的 SpaceGuard 本身，运行中不支持自行卸载（仍可在上方查看安装路径与关联缓存）。",
                              "This is the currently running SpaceGuard app itself and cannot be uninstalled while running."))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            } else if item.isSystemProtected {
                HStack(spacing: 8) {
                    Image(systemName: "lock.shield.fill").foregroundStyle(.secondary)
                    Text(word("这是系统内置应用（com.apple.*），受保护不可卸载。",
                              "This is a system app (com.apple.*) and is protected from uninstall."))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            } else if completeSession.phase == .confirming {
                VStack(alignment: .leading, spacing: 10) {
                    Text(word("确认彻底卸载「\(result.appName)」？", "Confirm uninstalling \"\(result.appName)\"?"))
                        .font(.headline)
                    Text(word("共 \(totalCount) 项（本体 + \(completeSession.selectedArtifactsCount) 项关联缓存与配置），预计清理 \(formatBytes(totalBytes))。将直接移入系统废纸篓，不提供应用内撤销。",
                              "\(totalCount) item(s) total (app + \(completeSession.selectedArtifactsCount) associated caches/data), estimated \(formatBytes(totalBytes)). Moves directly to macOS Trash with no in-app undo."))
                        .font(.caption)
                        .foregroundStyle(SpaceGuardTheme.alertCoral)
                    if item.isRunning {
                        Text(word("该应用当前正在运行，确认后将先自动优雅退出再执行卸载。",
                                  "This app is currently running and will be quit gracefully before uninstalling."))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    HStack(spacing: 10) {
                        Button(word("取消", "Cancel")) {
                            completeSession.cancelConfirmation()
                        }
                        .keyboardShortcut(.cancelAction)
                        .buttonStyle(.bordered)
                        Spacer()
                        Button(word("确认彻底卸载", "Confirm Uninstall"), role: .destructive) {
                            completeSession.confirmAndUninstall(isRunning: item.isRunning)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(SpaceGuardTheme.alertCoral)
                    }
                }
            } else {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(word("已选 \(totalCount) 项 · 预计清理 \(formatBytes(totalBytes))",
                                  "\(totalCount) item(s) · ~\(formatBytes(totalBytes))"))
                            .font(.system(.callout, design: .rounded, weight: .semibold))
                            .monospacedDigit()
                        Text(word("应用本体 + \(completeSession.selectedArtifactsCount) 项关联缓存与配置，直接移入系统废纸篓",
                                  "App bundle + \(completeSession.selectedArtifactsCount) caches/data, moves to Trash"))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(role: .destructive) {
                        completeSession.requestConfirmation()
                    } label: {
                        Label(
                            item.isRunning
                                ? word("退出并彻底卸载", "Quit & Uninstall")
                                : word("一键彻底卸载", "Uninstall Completely"),
                            systemImage: "trash.fill"
                        )
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(SpaceGuardTheme.alertCoral)
                    .controlSize(.large)
                }
            }
        }
        .padding(.top, 8)
    }

    private func completeUninstallReportView(_ report: AppUninstallExecutionReport) -> some View {
        let allOk = report.failedOrSkippedResults.isEmpty
        return VStack(alignment: .leading, spacing: 12) {
            FreshCard(padding: 15, cornerRadius: 14, tint: allOk ? SpaceGuardTheme.healthyGreen : SpaceGuardTheme.warmAmber) {
                HStack(spacing: 12) {
                    FreshIconBadge(
                        systemName: allOk ? "checkmark.circle.fill" : "exclamationmark.triangle.fill",
                        color: allOk ? SpaceGuardTheme.healthyGreen : SpaceGuardTheme.warmAmber,
                        size: 38,
                        iconSize: 19
                    )
                    VStack(alignment: .leading, spacing: 2) {
                        Text(word("「\(report.appName)」卸载完成", "Finished uninstalling \"\(report.appName)\""))
                            .font(.headline)
                        Text(word("已移入废纸篓 \(report.movedCount)/\(report.itemResults.count) 项 · 清理约 \(formatBytes(report.estimatedCleanedBytes))",
                                  "Moved \(report.movedCount)/\(report.itemResults.count) item(s) to Trash · ~\(formatBytes(report.estimatedCleanedBytes))"))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(word("刷新列表", "Refresh List")) {
                        completeSession.reset()
                        catalogController.reload()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }

            FreshCard(padding: 13, cornerRadius: 13) {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(report.itemResults) { item in
                        HStack(alignment: .top, spacing: 9) {
                            Image(systemName: item.succeeded ? "checkmark.circle.fill" : "xmark.circle.fill")
                                .foregroundStyle(item.succeeded ? SpaceGuardTheme.healthyGreen : SpaceGuardTheme.warmAmber)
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
                                        .foregroundStyle(SpaceGuardTheme.healthyGreen)
                                case let .skipped(reason):
                                    Text(word("已跳过：\(reason)", "Skipped: \(reason)"))
                                        .font(.caption2)
                                        .foregroundStyle(SpaceGuardTheme.warmAmber)
                                case let .failed(reason):
                                    Text(word("失败：\(reason)", "Failed: \(reason)"))
                                        .font(.caption2)
                                        .foregroundStyle(SpaceGuardTheme.alertCoral)
                                }
                            }
                            Spacer()
                            if !item.succeeded {
                                Button(word("在访达中显示", "Reveal")) {
                                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: item.path)])
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                            }
                        }
                        if item.id != report.itemResults.last?.id {
                            Divider().opacity(0.35)
                        }
                    }
                }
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
        uninstall.invalidate()
        detailController.cancel()
        catalogController.cacheSelection = ManualCacheSelection()
        catalogController.selectedCatalogItem = item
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
