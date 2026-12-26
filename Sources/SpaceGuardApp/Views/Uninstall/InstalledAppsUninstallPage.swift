import AppKit
import Darwin
import Foundation
import Observation
import SpaceGuardCore
import SpaceGuardScanner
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

/// 仅限主线程的有界应用图标缓存：统一将 1024px 系统大图标通过 `CGContext` 下采样为 64×64（32pt @2x），总内存封顶 2 MB。
@MainActor
private enum InstalledAppIconCache {
    static let storage: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 64
        cache.totalCostLimit = 2 * 1024 * 1024
        return cache
    }()

    static func cacheKey(for entry: LocalInstalledAppCatalog.Entry) -> NSString {
        "\(entry.installation.volumeID)-\(entry.installation.fileID)-\(entry.path)" as NSString
    }

    static func clear() {
        storage.removeAllObjects()
    }

    /// 使用纯 `CGContext` 把系统返回的多分辨率巨型 `NSImage` 光栅化为紧凑 64×64（32pt @2x）`CGImage`，
    /// 彻底避免 `NSImage.lockFocus()` 产生的 AppKit 离屏缓存，单张占用 ~16 KB。
    static func downsample(_ image: NSImage, targetPointSize: CGFloat = 32) -> NSImage {
        let pixelSide = max(16, Int((targetPointSize * 2).rounded()))
        let targetRect = CGRect(x: 0, y: 0, width: pixelSide, height: pixelSide)
        let rendered: CGImage? = autoreleasepool {
            guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(
                      data: nil,
                      width: pixelSide,
                      height: pixelSide,
                      bitsPerComponent: 8,
                      bytesPerRow: 0,
                      space: colorSpace,
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                  ) else {
                return nil
            }
            context.interpolationQuality = .high
            var proposed = targetRect
            if let cgSource = image.cgImage(forProposedRect: &proposed, context: nil, hints: nil) {
                context.draw(cgSource, in: targetRect)
                return context.makeImage()
            }
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
            image.draw(in: targetRect, from: .zero, operation: .copy, fraction: 1.0)
            NSGraphicsContext.restoreGraphicsState()
            return context.makeImage()
        }
        guard let rendered else { return image }
        return NSImage(cgImage: rendered, size: NSSize(width: targetPointSize, height: targetPointSize))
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
                } else {
                    let compact: NSImage? = autoreleasepool {
                        guard let loaded = Self.loadIcon(for: entry) else { return nil }
                        return InstalledAppIconCache.downsample(loaded)
                    }
                    if let compact {
                        InstalledAppIconCache.storage.setObject(compact, forKey: key, cost: 16 * 1024)
                        icon = compact
                    }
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
            let background = Task.detached(priority: .userInitiated) { () -> (LocalInstalledAppCatalog.Snapshot, [InstalledAppListItem]) in
                defer { MemoryFootprintRelief.releaseUnusedHeapPages() }
                return autoreleasepool {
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
                    let externalApps = autoreleasepool { externalProvider() }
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

                    let runningIDs = autoreleasepool { runningProvider() }
                    var installations: [AppLastUseInstallation] = []
                    var evidences: [AppLastUseEvidence] = []
                    installations.reserveCapacity(taggedEntries.count)
                    evidences.reserveCapacity(taggedEntries.count)

                    for (entry, _) in taggedEntries {
                        if Task.isCancelled { break }
                        autoreleasepool {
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

    /// 筛选隐藏了所选安装副本时清空当前选中项。
    func applyFilter(_ mode: FilterMode) {
        guard mode != filterMode else { return }
        filterMode = mode
        clearSelectionIfFilteredOut()
    }

    func applyLocationFilter(_ location: LocationFilter) {
        guard location != locationFilter else { return }
        locationFilter = location
        clearSelectionIfFilteredOut()
    }

    private func clearSelectionIfFilteredOut() {
        guard let selectedCatalogItem, !filteredItems.contains(selectedCatalogItem) else { return }
        self.selectedCatalogItem = nil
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

/// 主窗口「软件卸载」页：打开即自动读取并展示三类本机应用列表，选中任意应用即可彻底清理本体与全部关联缓存。
struct InstalledAppsUninstallPage: View {
    @Environment(\.locale) private var locale
    @State private var catalogController: InstalledAppsListController
    @State private var completeSession: AppCompleteUninstallSession
    @State private var panel: NSOpenPanel?

    init(
        catalogController: InstalledAppsListController = InstalledAppsListController(),
        completeSession: AppCompleteUninstallSession = AppCompleteUninstallSession()
    ) {
        _catalogController = State(initialValue: catalogController)
        _completeSession = State(initialValue: completeSession)
    }

    private var localeID: String {
        LocalizedCatalog.normalizedLocaleIdentifier(from: locale)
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
                        Text(t("uninstall.temp_build.notice"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                    }
                }
            }
            if catalogController.filterMode == .lastRecordedOpen90DaysAgo {
                Text(t("uninstall.filter.ninety_days_notice"))
                    .font(.caption).foregroundStyle(.secondary)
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
        .onDisappear {
            catalogController.selectedCatalogItem = nil
            catalogController.cancelLoading()
            completeSession.reset()
            let active = panel
            panel = nil
            active?.cancel(nil)
            InstalledAppIconCache.clear()
            MemoryFootprintRelief.releaseUnusedHeapPages()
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
                    Text(t("uninstall.title"))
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
                Text(t("uninstall.subtitle"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                completeSession.reset()
                catalogController.reload()
            } label: {
                Label(t("uninstall.action.refresh_list"), systemImage: "arrow.clockwise")
            }
            .buttonStyle(.bordered)
            .disabled(catalogController.phase == .loading || completeSession.isBusy)

            Button(t("uninstall.action.choose_other"), action: pickCustomApp)
                .buttonStyle(.bordered)
                .disabled(panel != nil || completeSession.isBusy)
        }
    }

    private var controlsBar: some View {
        FreshCard(padding: 10, cornerRadius: 12) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                    Picker(t("uninstall.location.label"), selection: Binding(
                        get: { catalogController.locationFilter },
                        set: {
                            catalogController.applyLocationFilter($0)
                            if catalogController.selectedCatalogItem == nil { completeSession.reset() }
                        }
                    )) {
                        Text(t("uninstall.location.all", "\(catalogController.items.count)"))
                            .tag(InstalledAppsListController.LocationFilter.all)
                        Text(t("uninstall.location.applications", "\(catalogController.applicationsDirectoryCount)"))
                            .tag(InstalledAppsListController.LocationFilter.applicationsDirectory)
                        Text(t("uninstall.location.external", "\(catalogController.externalLocationCount)"))
                            .tag(InstalledAppsListController.LocationFilter.externalLocation)
                        Text(t("uninstall.location.temp_build", "\(catalogController.temporaryOrBuildCount)"))
                            .tag(InstalledAppsListController.LocationFilter.temporaryOrBuild)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(maxWidth: 580)
                    .disabled(completeSession.isBusy)

                    Spacer()

                    if catalogController.duplicateFocusBundleID != nil {
                        Button(t("uninstall.action.clear_copy_filter")) {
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
                        TextField(t("uninstall.search.placeholder"), text: $catalogController.searchText)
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
                    .background(SpaceGuardTheme.subtleSurface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .frame(minWidth: 200, maxWidth: 320)

                    Picker(t("uninstall.filter.label"), selection: Binding(
                        get: { catalogController.filterMode },
                        set: {
                            catalogController.applyFilter($0)
                            if catalogController.selectedCatalogItem == nil { completeSession.reset() }
                        }
                    )) {
                        Text(t("uninstall.filter.all")).tag(InstalledAppsListController.FilterMode.all)
                        Text(t("uninstall.filter.removable")).tag(InstalledAppsListController.FilterMode.removable)
                        Text(t("uninstall.filter.unused_90d"))
                            .tag(InstalledAppsListController.FilterMode.lastRecordedOpen90DaysAgo)
                        Text(t("uninstall.filter.running")).tag(InstalledAppsListController.FilterMode.running)
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .frame(maxWidth: 165)
                    .disabled(completeSession.isBusy)

                    Spacer()

                    Picker(t("uninstall.sort.label"), selection: $catalogController.sortMode) {
                        Text(t("uninstall.sort.name")).tag(InstalledAppsListController.SortMode.nameAscending)
                        Text(t("uninstall.sort.least_recent")).tag(InstalledAppsListController.SortMode.leastRecentlyOpened)
                        Text(t("uninstall.sort.removable_first")).tag(InstalledAppsListController.SortMode.removableFirst)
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
            parts.append(t("uninstall.notice.skipped_references", "\(references)"))
        }
        let unknown = catalogController.skippedCount - references
        if unknown > 0 {
            parts.append(t("uninstall.notice.unverified", "\(unknown)"))
        }
        if catalogController.wasTruncated {
            parts.append(t("uninstall.notice.truncated"))
        }
        if !catalogController.rootIssues.isEmpty {
            parts.append(t("uninstall.notice.root_issues", "\(catalogController.rootIssues.count)"))
        }
        return parts.joined(separator: " · ")
    }

    private var contentArea: some View {
        HStack(alignment: .top, spacing: 14) {
            appListPanel
                .frame(minWidth: 295, idealWidth: 330, maxWidth: 360, maxHeight: .infinity, alignment: .topLeading)
            Divider()
            detailPanel
                .frame(minWidth: 380, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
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
                ProgressView(t("uninstall.loading.title"))
                Text(t("uninstall.loading.hint"))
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
                    Text(t("uninstall.empty.title"))
                        .font(.headline)
                    Text(t("uninstall.empty.hint"))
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
                                    title: t("uninstall.section.applications"),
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
                                    title: t("uninstall.section.external"),
                                    subtitle: t("uninstall.section.external_sub"),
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
                                    title: t("uninstall.section.temp_build"),
                                    subtitle: t("uninstall.section.temp_build_sub"),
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
            HStack(spacing: 9) {
                InstalledAppRowIcon(entry: item.entry)
                    .id(item.entry.installation)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 5) {
                        Text(verbatim: item.entry.info.name)
                            .font(.callout.weight(.semibold))
                            .lineLimit(1)
                        if let version = item.entry.info.version {
                            Text(verbatim: version)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 4)
                        statusBadges(for: item)
                    }
                    Text(verbatim: item.entry.info.bundleID)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    HStack(spacing: 5) {
                        Text(verbatim: compactRootLabel(item.entry.rootPath))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text("·").foregroundStyle(.secondary)
                        Text(verbatim: resolve(item.lastUseRow.labelMessage))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 9)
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
        .disabled(completeSession.isBusy)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func statusBadges(for item: InstalledAppListItem) -> some View {
        HStack(spacing: 4) {
            if item.isCurrentApp {
                badge(t("uninstall.badge.current_app"), color: SpaceGuardTheme.brandSky)
            } else if item.isSystemProtected {
                badge(t("uninstall.badge.system"), color: .secondary)
            } else if item.isRunning {
                badge(t("uninstall.badge.running"), color: SpaceGuardTheme.healthyGreen)
            }
            if item.locationGroup == .externalLocation {
                badge(t("uninstall.badge.external"), color: SpaceGuardTheme.softIndigo)
            } else if item.locationGroup == .temporaryOrBuild {
                badge(t("uninstall.badge.temp_build"), color: SpaceGuardTheme.warmAmber)
            }
            if item.hasExactDuplicateBundleID || item.hasCaseOnlyDuplicateBundleID {
                badge(t("uninstall.badge.copies"), color: SpaceGuardTheme.warmAmber)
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
                    } else {
                        FreshCard(padding: 28, cornerRadius: 14) {
                            VStack(alignment: .center, spacing: 10) {
                                FreshIconBadge(
                                    systemName: "app.badge.checkmark",
                                    color: SpaceGuardTheme.brandTeal,
                                    size: 46,
                                    iconSize: 22
                                )
                                Text(t("uninstall.detail.empty_title"))
                                    .font(.headline)
                                Text(t("uninstall.detail.empty_hint"))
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
                            Label(t("uninstall.action.finder"), systemImage: "folder")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }

                    HStack(spacing: 10) {
                        FreshMetricTile(
                            title: t("uninstall.metric.last_opened"),
                            value: resolve(item.lastUseRow.labelMessage)
                        )
                        if let appBytes = completeSession.scanResult?.appAllocatedBytes {
                            FreshMetricTile(
                                title: t("uninstall.metric.app_bundle"),
                                value: formatBytes(appBytes)
                            )
                        } else if completeSession.isCalculatingSizes {
                            FreshMetricTile(
                                title: t("uninstall.metric.app_bundle"),
                                value: t("common.sizing")
                            )
                        }
                        if completeSession.phase == .ready || completeSession.phase == .confirming {
                            FreshMetricTile(
                                title: t("uninstall.metric.total_selected"),
                                value: completeSession.isCalculatingSizes && completeSession.estimatedTotalSelectedBytes == 0
                                    ? t("common.sizing")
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
                        Text(t("uninstall.duplicate.notice"))
                            .font(.caption)
                            .foregroundStyle(SpaceGuardTheme.warmAmber)
                        Spacer()
                        Button(t("uninstall.action.show_copies")) {
                            catalogController.duplicateFocusBundleID = item.entry.info.bundleID
                        }
                        .controlSize(.small)
                        .buttonStyle(.bordered)
                    }
                }
            }

            if let quitError = completeSession.quitFailedMessage {
                FreshCard(padding: 11, cornerRadius: 12, tint: SpaceGuardTheme.alertCoral) {
                    Text(verbatim: resolve(quitError))
                        .font(.caption)
                        .foregroundStyle(SpaceGuardTheme.alertCoral)
                }
            }

            switch completeSession.phase {
            case .scanning:
                FreshCard(padding: 18, cornerRadius: 14) {
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        Text(t("uninstall.phase.scanning"))
                            .foregroundStyle(.secondary)
                    }
                }

            case .quittingApp:
                FreshCard(padding: 18, cornerRadius: 14) {
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        Text(t("uninstall.phase.quitting"))
                    }
                }

            case .uninstalling:
                FreshCard(padding: 18, cornerRadius: 14) {
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        Text(t("uninstall.phase.uninstalling"))
                    }
                }

            case .ready, .confirming:
                if let result = completeSession.scanResult {
                    completeArtifactsSection(result: result, item: item)
                }

            case let .failed(message):
                FreshCard(padding: 14, cornerRadius: 12, tint: SpaceGuardTheme.alertCoral) {
                    Text(verbatim: resolve(message))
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
                Text(t("uninstall.artifacts.title", "\(result.artifacts.count)"))
                    .font(.headline)
                Spacer()
                if completeSession.selectableArtifactsCount > 0, completeSession.phase == .ready {
                    Button(t("uninstall.action.select_all")) {
                        completeSession.setAllSelectable(true)
                    }
                    .controlSize(.small)
                    .buttonStyle(.bordered)
                    Button(t("uninstall.action.select_none")) {
                        completeSession.setAllSelectable(false)
                    }
                    .controlSize(.small)
                    .buttonStyle(.bordered)
                }
            }

            if grouped.isEmpty {
                FreshCard(padding: 14, cornerRadius: 12) {
                    Text(t("uninstall.artifacts.empty"))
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
                    Text(verbatim: t(category.titleKey))
                        .font(.subheadline.weight(.semibold))
                    FreshPillBadge(title: "\(items.count)", color: style.color)
                    Spacer()
                    if !selectable.isEmpty, completeSession.phase == .ready {
                        Button(allSelected ? t("uninstall.action.uncheck_group") : t("uninstall.action.check_group")) {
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
                                     ?? (completeSession.isCalculatingSizes ? t("common.sizing") : t("uninstall.size_unknown")))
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
                                Text(verbatim: resolve(artifact.reasonMessage))
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                            case .denylistProtected:
                                let detail = artifact.protectionMessage.map(resolve) ?? ""
                                Text(t("uninstall.protection.denylist", detail))
                                    .font(.caption2)
                                    .foregroundStyle(SpaceGuardTheme.warmAmber)
                            case .sharedConflict:
                                let detail = artifact.protectionMessage.map(resolve) ?? ""
                                Text(t("uninstall.protection.shared", detail))
                                    .font(.caption2)
                                    .foregroundStyle(SpaceGuardTheme.warmAmber)
                            case .permissionDenied:
                                Text(t("uninstall.protection.permission"))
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
                    Text(t("uninstall.footer.current_app_notice"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            } else if item.isSystemProtected {
                HStack(spacing: 8) {
                    Image(systemName: "lock.shield.fill").foregroundStyle(.secondary)
                    Text(t("uninstall.footer.system_app_notice"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            } else if completeSession.phase == .confirming {
                VStack(alignment: .leading, spacing: 10) {
                    Text(t("uninstall.confirm.title", result.appName))
                        .font(.headline)
                    Text(t("uninstall.confirm.body", "\(totalCount)", "\(completeSession.selectedArtifactsCount)", formatBytes(totalBytes)))
                        .font(.caption)
                        .foregroundStyle(SpaceGuardTheme.alertCoral)
                    if item.isRunning {
                        Text(t("uninstall.confirm.running_notice"))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    HStack(spacing: 10) {
                        Button(t("common.cancel")) {
                            completeSession.cancelConfirmation()
                        }
                        .keyboardShortcut(.cancelAction)
                        .buttonStyle(.bordered)
                        Spacer()
                        Button(t("uninstall.confirm.button"), role: .destructive) {
                            completeSession.confirmAndUninstall(isRunning: item.isRunning)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(SpaceGuardTheme.alertCoral)
                    }
                }
            } else {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(t("uninstall.footer.summary", "\(totalCount)", formatBytes(totalBytes)))
                            .font(.system(.callout, design: .rounded, weight: .semibold))
                            .monospacedDigit()
                        Text(t("uninstall.footer.subsummary", "\(completeSession.selectedArtifactsCount)"))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(role: .destructive) {
                        completeSession.requestConfirmation()
                    } label: {
                        Label(
                            item.isRunning
                                ? t("uninstall.action.quit_and_uninstall")
                                : t("uninstall.action.uninstall_completely"),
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
                        Text(t("uninstall.report.title", report.appName))
                            .font(.headline)
                        Text(t("uninstall.report.summary", "\(report.movedCount)", "\(report.itemResults.count)", formatBytes(report.estimatedCleanedBytes)))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(t("uninstall.action.refresh_list")) {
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
                                    Text(t("cleaner.success.moved_to_trash"))
                                        .font(.caption2)
                                        .foregroundStyle(SpaceGuardTheme.healthyGreen)
                                case let .skipped(message):
                                    Text(t("uninstall.report.skipped", resolve(message)))
                                        .font(.caption2)
                                        .foregroundStyle(SpaceGuardTheme.warmAmber)
                                case let .failed(message):
                                    Text(t("uninstall.report.failed", resolve(message)))
                                        .font(.caption2)
                                        .foregroundStyle(SpaceGuardTheme.alertCoral)
                                }
                            }
                            Spacer()
                            if !item.succeeded {
                                Button(t("common.reveal_in_finder")) {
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
        ByteFormatters.formatBytes(bytes)
    }

    private func selectApp(_ item: InstalledAppListItem) {
        guard !completeSession.isBusy else { return }
        catalogController.selectedCatalogItem = item
        completeSession.inspect(item: item, allItems: catalogController.items)
    }

    private func pickCustomApp() {
        guard panel == nil, !completeSession.isBusy else { return }
        completeSession.reset()
        let picker = NSOpenPanel()
        picker.canChooseFiles = true
        picker.canChooseDirectories = false
        picker.treatsFilePackagesAsDirectories = false
        picker.resolvesAliases = false
        picker.allowsMultipleSelection = false
        picker.allowedContentTypes = [.applicationBundle]
        picker.prompt = t("uninstall.panel.select")
        panel = picker
        picker.begin { response in
            guard panel === picker else { return }
            panel = nil
            guard response == .OK, let url = picker.url,
                  let entry = LocalInstalledAppCatalog.inspectStandaloneApp(at: url, allowSystemBundle: true) else {
                return
            }
            let isCurrent = entry.path == Bundle.main.bundleURL.path
            let isRunning = isCurrent || NSWorkspace.shared.runningApplications.contains {
                $0.bundleIdentifier == entry.info.bundleID && $0.bundleURL?.path == entry.path
            }
            let group: AppLocationGroup = LocalInstalledAppCatalog.isTemporaryOrBuildArtifactPath(entry.path)
                ? .temporaryOrBuild
                : .externalLocation
            let customItem = InstalledAppListItem(
                entry: entry,
                lastUseRow: AppLastUseRow(
                    installation: entry.installation,
                    displayName: entry.info.name,
                    path: entry.path,
                    state: isRunning ? .running : .unknown(.noRecord),
                    elapsedDays: nil,
                    formattedDate: nil
                ),
                isRunning: isRunning,
                isSystemProtected: entry.info.bundleID.lowercased().hasPrefix("com.apple."),
                isCurrentApp: isCurrent,
                hasExactDuplicateBundleID: catalogController.items.contains {
                    $0.entry.info.bundleID == entry.info.bundleID && $0.entry.path != entry.path
                },
                hasCaseOnlyDuplicateBundleID: false,
                locationGroup: group
            )
            selectApp(customItem)
        }
    }

    private func t(_ key: String, _ args: String...) -> String {
        LocalizedCatalog.shared.format(key: key, arguments: args, localeIdentifier: localeID)
    }

    private func resolve(_ message: LocalizedMessage) -> String {
        LocalizedCatalog.shared.resolve(message, localeIdentifier: localeID)
    }
}
