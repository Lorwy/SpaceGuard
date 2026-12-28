import AppKit
import Darwin
import Foundation
import Observation
import SpaceGuardCore
import SpaceGuardScanner
import SpaceGuardUninstaller
import SwiftUI

/// 单条残留清理执行结果。
struct LeftoverRemovalOutcome: Identifiable, Sendable, Equatable {
    let id: String
    let path: String
    let displayName: String
    let bytes: Int64?
    let succeeded: Bool
    let message: LocalizedMessage
}

/// 残留清理执行汇总。
struct LeftoverRemovalReport: Sendable, Equatable {
    let results: [LeftoverRemovalOutcome]
    let finishedAt: Date

    var movedCount: Int { results.filter(\.succeeded).count }
    var failedCount: Int { results.filter { !$0.succeeded }.count }
    var cleanedBytes: Int64 {
        results.reduce(0) { sum, item in
            guard item.succeeded, let b = item.bytes, b > 0 else { return sum }
            let (next, overflow) = sum.addingReportingOverflow(b)
            return overflow ? Int64.max : next
        }
    }
}

/// 清理残留前对本机已安装应用与运行中进程的实时核验快照：
/// - 区分「根目录级不可读/截断（`hasIncompleteCoverage` 硬阻断）」与「个别未核验应用包身份证据（`unverifiedSkippedEvidence`）」；
/// - 完整携带已安装/运行应用 Bundle ID、应用名及替身名（`activeAppNames`），供逐目标复核拦截新增或同路径变更的未知应用包及同名替身。
struct LiveAppPresenceSnapshot: Sendable, Equatable {
    let activeBundleIDs: Set<String>
    let activeAppNames: Set<String>
    let unverifiedSkippedEvidence: Set<UnverifiedAppEvidence>
    let hasIncompleteCoverage: Bool
    let coverageIssues: [String]

    init(
        activeBundleIDs: Set<String>,
        activeAppNames: Set<String> = [],
        unverifiedSkippedEvidence: Set<UnverifiedAppEvidence> = [],
        hasIncompleteCoverage: Bool = false,
        coverageIssues: [String] = []
    ) {
        self.activeBundleIDs = Set(activeBundleIDs.map { $0.lowercased() })
        self.activeAppNames = Set(activeAppNames.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }.filter { $0.count >= 2 })
        self.unverifiedSkippedEvidence = unverifiedSkippedEvidence
        self.hasIncompleteCoverage = hasIncompleteCoverage
        self.coverageIssues = coverageIssues
    }
}

/// 残留清理执行器（逐目标复核最新安装/运行应用、同名替身与新增未核验包 + `lstat` TOCTOU + `HardcodedDenylist` + 移入系统废纸篓）。
struct LocalLeftoverCleaner: Sendable {
    let denylist: HardcodedDenylist
    let trashMover: any AppTrashMoving
    /// 执行前逐目标实时核验当前已安装与运行中应用状态（含目录覆盖完整性、替身名称与未核验应用包路径）。
    let liveAppPresenceProvider: @Sendable () -> LiveAppPresenceSnapshot

    /// 按指定应用根目录与当前运行进程构造实时存在性快照：
    /// - 根目录不可读、截断或零有效根标记 `hasIncompleteCoverage = true` 硬阻断；
    /// - 同时带回 `activeAppNames`（含应用名与非目录 `.app` 替身名）与 `unverifiedSkippedPaths`，
    ///   使清理器能在不锁死已核对旧替身的前提下，精准拦截扫描后新出现的同名替身或未知 `.app`。
    static func defaultLiveAppPresence(
        roots: [URL] = LocalInstalledAppCatalog.defaultApplicationRoots()
    ) -> LiveAppPresenceSnapshot {
        let snapshot = LocalInstalledAppCatalog(roots: roots).scan()
        var active = Set<String>()
        var activeNames = Set<String>()
        for app in snapshot.apps {
            if !app.info.bundleID.isEmpty {
                active.insert(app.info.bundleID.lowercased())
            }
            let appName = app.info.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if appName.count >= 2 { activeNames.insert(appName) }
            let stem = URL(fileURLWithPath: app.path).deletingPathExtension().lastPathComponent.lowercased()
            if stem.count >= 2 { activeNames.insert(stem) }
        }
        for aliasName in snapshot.skippedAliasNames {
            let trimmed = aliasName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if trimmed.count >= 2 { activeNames.insert(trimmed) }
        }
        for unverifiedPath in snapshot.unverifiedSkippedPaths {
            let stem = URL(fileURLWithPath: unverifiedPath).deletingPathExtension().lastPathComponent
                .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if stem.count >= 2 { activeNames.insert(stem) }
        }
        for running in NSWorkspace.shared.runningApplications {
            if let bid = running.bundleIdentifier, !bid.isEmpty {
                active.insert(bid.lowercased())
            }
            if let localized = running.localizedName?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
               localized.count >= 2 {
                activeNames.insert(localized)
            }
        }
        var issues: [String] = snapshot.rootIssues.map { issue in
            "\(issue.rootPath) (\(issue.reason))"
        }
        if snapshot.wasTruncated {
            issues.append("application-catalog-truncated")
        }
        if snapshot.scannedRoots.isEmpty {
            issues.append("no-scanned-app-roots")
        }
        return LiveAppPresenceSnapshot(
            activeBundleIDs: active,
            activeAppNames: activeNames,
            unverifiedSkippedEvidence: snapshot.unverifiedSkippedEvidence,
            hasIncompleteCoverage: !issues.isEmpty,
            coverageIssues: issues
        )
    }

    init(
        denylist: HardcodedDenylist = HardcodedDenylist(),
        trashMover: any AppTrashMoving = SystemAppTrashMover(),
        liveAppPresenceProvider: (@Sendable () -> LiveAppPresenceSnapshot)? = nil
    ) {
        self.denylist = denylist
        self.trashMover = trashMover
        self.liveAppPresenceProvider = liveAppPresenceProvider ?? {
            Self.defaultLiveAppPresence()
        }
    }

    func remove(
        items: [LocalLeftoverItem],
        acknowledgedUnverifiedEvidence: Set<UnverifiedAppEvidence> = []
    ) -> LeftoverRemovalReport {
        var outcomes: [LeftoverRemovalOutcome] = []
        outcomes.reserveCapacity(items.count)

        for item in items {
            if Task.isCancelled { break }
            // 逐目标实时复核：根目录完整性 + 未核验应用包物理身份/状态变化 + 复活/运行应用及同名替身
            let presence = liveAppPresenceProvider()
            if presence.hasIncompleteCoverage {
                outcomes.append(LeftoverRemovalOutcome(
                    id: item.id,
                    path: item.path,
                    displayName: item.displayName,
                    bytes: item.allocatedBytes,
                    succeeded: false,
                    message: LocalizedMessage(
                        key: "leftovers.error.coverage_incomplete",
                        fallback: "当前无法完整核验本机已安装应用目录，已按安全原则拒绝清理，请授权并重新扫描确认"
                    )
                ))
                continue
            }

            // 仅当未核验项具备可核实身份证据且与扫描期已确认证据完全一致时才允许放行无关孤儿；
            // 证据不可取得、新增路径或同路径覆盖安装/更新导致身份或失败原因变更时一律暂停并要求重新扫描。
            let unacknowledgedEvidence = presence.unverifiedSkippedEvidence.filter { evidence in
                !evidence.hasVerifiableIdentity || !acknowledgedUnverifiedEvidence.contains(evidence)
            }
            if !unacknowledgedEvidence.isEmpty {
                outcomes.append(LeftoverRemovalOutcome(
                    id: item.id,
                    path: item.path,
                    displayName: item.displayName,
                    bytes: item.allocatedBytes,
                    succeeded: false,
                    message: LocalizedMessage(
                        key: "leftovers.error.new_unverified_app",
                        fallback: "扫描后应用安装目录出现新增或已变更的未核验应用包，已暂停清理，请重新扫描确认"
                    )
                ))
                continue
            }

            if Self.matchesActiveAppOrAlias(item: item, presence: presence) {
                outcomes.append(LeftoverRemovalOutcome(
                    id: item.id,
                    path: item.path,
                    displayName: item.displayName,
                    bytes: item.allocatedBytes,
                    succeeded: false,
                    message: LocalizedMessage(
                        key: "leftovers.error.app_now_active",
                        fallback: "检测到对应应用已重新安装、存在同名替身或正在运行，已跳过清理"
                    )
                ))
                continue
            }

            let verification = SafeTrashPathVerifier.verify(
                path: item.path,
                expectedIdentity: item.identity,
                expectDirectory: item.isDirectory,
                denylist: denylist
            )
            let verified: SafeTrashPathVerifier.VerifiedTarget
            switch verification {
            case let .verified(target):
                verified = target
            case let .blocked(message):
                outcomes.append(LeftoverRemovalOutcome(
                    id: item.id, path: item.path, displayName: item.displayName,
                    bytes: item.allocatedBytes, succeeded: false, message: message
                ))
                continue
            }

            do {
                _ = try trashMover.moveToTrash(at: URL(fileURLWithPath: verified.realPath, isDirectory: item.isDirectory))
                outcomes.append(LeftoverRemovalOutcome(
                    id: item.id, path: verified.realPath, displayName: item.displayName,
                    bytes: item.allocatedBytes, succeeded: true,
                    message: LocalizedMessage(key: "cleaner.success.moved_to_trash", fallback: "已移入系统废纸篓")
                ))
            } catch {
                outcomes.append(LeftoverRemovalOutcome(
                    id: item.id, path: verified.realPath, displayName: item.displayName,
                    bytes: item.allocatedBytes, succeeded: false, message: .literal(error.localizedDescription)
                ))
            }
        }
        return LeftoverRemovalReport(results: outcomes, finishedAt: Date())
    }

    private static func matchesActiveAppOrAlias(
        item: LocalLeftoverItem,
        presence: LiveAppPresenceSnapshot
    ) -> Bool {
        let loweredGroup = item.groupKey.lowercased()
        let loweredName = item.displayName.lowercased()
        if presence.activeBundleIDs.contains(where: { bid in
            loweredGroup == bid
                || loweredGroup.hasPrefix(bid + ".")
                || loweredName == bid
                || loweredName.hasPrefix(bid + ".")
        }) {
            return true
        }
        guard !presence.activeAppNames.isEmpty else { return false }
        let strippedName = loweredName.hasPrefix(".") ? String(loweredName.dropFirst()) : loweredName
        let groupTail = loweredGroup.split(separator: ".").last.map(String.init) ?? loweredGroup
        let candidates = Set([
            loweredGroup,
            loweredName,
            strippedName,
            item.groupDisplayName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
            groupTail
        ].filter { $0.count >= 2 })
        if !candidates.isDisjoint(with: presence.activeAppNames) {
            return true
        }
        let compactActive = Set(presence.activeAppNames.map(compactToken).filter { $0.count >= 3 })
        guard !compactActive.isEmpty else { return false }
        return candidates.contains { candidate in
            let compact = compactToken(candidate)
            return compact.count >= 3 && compactActive.contains(compact)
        }
    }

    private static func compactToken(_ raw: String) -> String {
        String(raw.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }).lowercased()
    }
}

/// 忽略名单持久化存储（让用户可以把确实需要的目录标为忽略，后续扫描不再打扰）。
@MainActor
@Observable
final class LeftoverIgnoreListStore {
    private let defaultsKey = "spaceguard.leftovers.ignoredKeys.v1"
    private let defaults: UserDefaults
    private(set) var ignoredKeys: Set<String>

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let saved = defaults.stringArray(forKey: defaultsKey) ?? []
        self.ignoredKeys = Set(saved.map { $0.lowercased() })
    }

    func ignore(_ key: String) {
        let normalized = key.lowercased()
        guard !normalized.isEmpty else { return }
        ignoredKeys.insert(normalized)
        defaults.set(Array(ignoredKeys).sorted(), forKey: defaultsKey)
    }

    func remove(_ key: String) {
        ignoredKeys.remove(key.lowercased())
        defaults.set(Array(ignoredKeys).sorted(), forKey: defaultsKey)
    }

    func clearAll() {
        ignoredKeys.removeAll()
        defaults.removeObject(forKey: defaultsKey)
    }
}

/// 1.0 软件残留清理会话状态机（两阶段：毫秒级出分组清单 + 后台并发 `getattrlistbulk` 算体积）。
@MainActor
@Observable
final class AppLeftoverCleanupController {
    enum Phase: Equatable {
        case idle
        case scanning
        case ready
        case confirming
        case cleaning
        case finished
    }

    enum ConfidenceFilter: String, CaseIterable, Identifiable {
        case all
        case highOnly
        case hiddenOnly
        case reviewOnly

        var id: String { rawValue }
    }

    private(set) var phase: Phase = .idle
    private(set) var scanResult: LocalLeftoverScanResult?
    private(set) var isCalculatingSizes = false
    private(set) var report: LeftoverRemovalReport?
    var selectedItemIDs: Set<String> = []
    var collapsedGroupIDs: Set<String> = []
    var filter: ConfidenceFilter = .all
    var searchText: String = ""

    let ignoreStore: LeftoverIgnoreListStore
    private let scanner: LocalLeftoverScanner
    private let cleaner: LocalLeftoverCleaner

    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var scanTask: Task<Void, Never>?
    @ObservationIgnored private var sizingTask: Task<Void, Never>?

    init(
        scanner: LocalLeftoverScanner = LocalLeftoverScanner(),
        cleaner: LocalLeftoverCleaner = LocalLeftoverCleaner(),
        ignoreStore: LeftoverIgnoreListStore = LeftoverIgnoreListStore()
    ) {
        self.scanner = scanner
        self.cleaner = cleaner
        self.ignoreStore = ignoreStore
    }

    func loadIfNeeded() {
        guard phase == .idle else { return }
        scan()
    }

    func scan() {
        let token = UUID()
        generation = token
        scanTask?.cancel()
        sizingTask?.cancel()
        sizingTask = nil
        report = nil
        isCalculatingSizes = false
        phase = .scanning

        let scanner = self.scanner
        let ignored = ignoreStore.ignoredKeys
        let runningIDs = Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))

        scanTask = Task { [weak self] in
            let fastWorker = Task.detached(priority: .userInitiated) {
                defer { MemoryFootprintRelief.releaseUnusedHeapPages() }
                return autoreleasepool {
                    scanner.scan(runningBundleIDs: runningIDs, ignoredKeys: ignored, includeSizes: false)
                }
            }
            let fastResult = await withTaskCancellationHandler {
                await fastWorker.value
            } onCancel: {
                fastWorker.cancel()
            }
            guard let self, self.generation == token, !Task.isCancelled else { return }
            self.scanResult = fastResult
            self.selectedItemIDs = fastResult.defaultSelectedIDs
            self.phase = .ready
            self.scanTask = nil

            let pendingPaths = fastResult.allItems
                .filter { $0.allocatedBytes == nil }
                .map { (id: $0.id, path: $0.path) }
            guard !pendingPaths.isEmpty else { return }

            self.isCalculatingSizes = true
            self.sizingTask = Task { [weak self] in
                let sizeWorker = Task.detached(priority: .background) { () -> [String: Int64?] in
                    defer { MemoryFootprintRelief.releaseUnusedHeapPages() }
                    return await withTaskGroup(of: (String, Int64?).self) { group in
                        var nextIndex = 0
                        let concurrency = min(2, pendingPaths.count)
                        func enqueueNext() {
                            guard nextIndex < pendingPaths.count, !Task.isCancelled else { return }
                            let pair = pendingPaths[nextIndex]
                            nextIndex += 1
                            group.addTask(priority: .background) {
                                guard !Task.isCancelled else { return (pair.id, nil) }
                                return (pair.id, BurstVolumeScanner.fastAllocatedBytes(atPath: pair.path))
                            }
                        }
                        for _ in 0..<concurrency { enqueueNext() }
                        var map: [String: Int64?] = [:]
                        map.reserveCapacity(pendingPaths.count)
                        while let (id, bytes) = await group.next() {
                            enqueueNext()
                            map[id] = bytes
                        }
                        return map
                    }
                }
                let sizeMap = await withTaskCancellationHandler {
                    await sizeWorker.value
                } onCancel: {
                    sizeWorker.cancel()
                }
                guard let self, self.generation == token, !Task.isCancelled else { return }
                if let current = self.scanResult {
                    self.scanResult = current.updatingSizes(sizeMap)
                }
                self.isCalculatingSizes = false
                self.sizingTask = nil
            }
        }
    }

    func ignoreGroup(_ group: LocalLeftoverGroup) {
        ignoreStore.ignore(group.id)
        for item in group.items {
            selectedItemIDs.remove(item.id)
        }
        if let current = scanResult {
            let remaining = current.groups.filter { $0.id != group.id }
            scanResult = LocalLeftoverScanResult(
                groups: remaining,
                installedAppCount: current.installedAppCount,
                trashedAppBundleIDs: current.trashedAppBundleIDs,
                scannedAt: current.scannedAt
            )
        }
    }

    func setItemSelected(_ id: String, isSelected: Bool) {
        guard phase == .ready else { return }
        if isSelected { selectedItemIDs.insert(id) }
        else { selectedItemIDs.remove(id) }
    }

    func setGroupSelected(_ group: LocalLeftoverGroup, isSelected: Bool) {
        guard phase == .ready else { return }
        let ids = group.items.map(\.id)
        if isSelected { selectedItemIDs.formUnion(ids) }
        else { selectedItemIDs.subtract(ids) }
    }

    func toggleGroupCollapsed(_ groupID: String) {
        if collapsedGroupIDs.contains(groupID) {
            collapsedGroupIDs.remove(groupID)
        } else {
            collapsedGroupIDs.insert(groupID)
        }
    }

    func setAllGroupsCollapsed(_ collapsed: Bool, visibleGroupIDs: [String]) {
        if collapsed {
            collapsedGroupIDs.formUnion(visibleGroupIDs)
        } else {
            collapsedGroupIDs.subtract(visibleGroupIDs)
        }
    }

    func selectHighConfidenceOnly() {
        guard phase == .ready, let result = scanResult else { return }
        selectedItemIDs = result.defaultSelectedIDs
    }

    func clearSelection() {
        guard phase == .ready else { return }
        selectedItemIDs.removeAll()
    }

    func requestCleanConfirmation() {
        guard phase == .ready, !selectedItems.isEmpty else { return }
        phase = .confirming
    }

    func cancelConfirmation() {
        guard phase == .confirming else { return }
        phase = .ready
    }

    func confirmCleanSelected() {
        guard phase == .confirming else { return }
        let itemsToClean = selectedItems
        guard !itemsToClean.isEmpty else {
            phase = .ready
            return
        }
        let token = UUID()
        generation = token
        sizingTask?.cancel()
        isCalculatingSizes = false
        phase = .cleaning
        let cleaner = self.cleaner
        let acknowledgedUnverified = scanResult?.unverifiedAppEvidence ?? []

        scanTask = Task { [weak self] in
            let worker = Task.detached(priority: .userInitiated) {
                cleaner.remove(items: itemsToClean, acknowledgedUnverifiedEvidence: acknowledgedUnverified)
            }
            let result = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }
            guard let self, self.generation == token else { return }
            self.report = result
            let removedIDs = Set(result.results.filter(\.succeeded).map(\.id))
            self.selectedItemIDs.subtract(removedIDs)
            if let current = self.scanResult {
                let updatedGroups: [LocalLeftoverGroup] = current.groups.compactMap { group in
                    let left = group.items.filter { !removedIDs.contains($0.id) }
                    guard !left.isEmpty else { return nil }
                    return LocalLeftoverGroup(
                        id: group.id,
                        displayName: group.displayName,
                        confidence: group.confidence,
                        foundMatchingAppInTrash: group.foundMatchingAppInTrash,
                        items: left
                    )
                }
                self.scanResult = LocalLeftoverScanResult(
                    groups: updatedGroups,
                    installedAppCount: current.installedAppCount,
                    trashedAppBundleIDs: current.trashedAppBundleIDs,
                    hasIncompleteAppCoverage: current.hasIncompleteAppCoverage,
                    coverageIssues: current.coverageIssues,
                    coverageIssueMessages: current.coverageIssueMessages,
                    unverifiedAppEvidence: current.unverifiedAppEvidence,
                    scannedAt: current.scannedAt
                )
            }
            self.phase = .finished
            self.scanTask = nil
        }
    }

    func dismissReport() {
        report = nil
        phase = .ready
    }

    func cancelTasks() {
        generation = UUID()
        scanTask?.cancel()
        sizingTask?.cancel()
        scanTask = nil
        sizingTask = nil
    }

    var filteredGroups: [LocalLeftoverGroup] {
        guard let groups = scanResult?.groups else { return [] }
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return groups.filter { group in
            switch filter {
            case .all: break
            case .highOnly: guard group.confidence == .high else { return false }
            case .hiddenOnly:
                let hasHidden = group.items.contains {
                    $0.displayName.hasPrefix(".") || $0.locationLabel.hasPrefix("~")
                }
                guard hasHidden else { return false }
            case .reviewOnly: guard group.confidence == .reviewNeeded else { return false }
            }
            if !query.isEmpty {
                let matchesGroup = group.displayName.lowercased().contains(query) || group.id.lowercased().contains(query)
                let matchesItem = group.items.contains {
                    $0.displayName.lowercased().contains(query) || $0.path.lowercased().contains(query)
                }
                return matchesGroup || matchesItem
            }
            return true
        }
    }

    var selectedItems: [LocalLeftoverItem] {
        guard let all = scanResult?.allItems else { return [] }
        return all.filter { selectedItemIDs.contains($0.id) }
    }

    var selectedTotalBytes: Int64 {
        selectedItems.reduce(0) { partial, item in
            guard let bytes = item.allocatedBytes, bytes > 0 else { return partial }
            let (next, overflow) = partial.addingReportingOverflow(bytes)
            return overflow ? Int64.max : next
        }
    }
}

/// SpaceGuard 1.0 软件残留清理页面：
/// 找出直接将 App 拖进废纸篓后残留在 `~/Library` 的孤儿文件，按应用归组并说明置信原因，支持一键清理与忽略名单。
struct AppLeftoverCleanupPage: View {
    let localization: LocalizationController
    @State private var controller = AppLeftoverCleanupController()
    @State private var showIgnoreSheet = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            headerBar
            controlsBar

            if (controller.phase == .ready || controller.phase == .confirming),
               let result = controller.scanResult,
               result.hasIncompleteAppCoverage {
                FreshCard(padding: 10, cornerRadius: 11, tint: SpaceGuardTheme.warmAmber) {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(SpaceGuardTheme.warmAmber)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(localization.text("leftovers.coverage.incomplete_title"))
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(SpaceGuardTheme.warmAmber)
                            let issueDetails = result.coverageIssueMessages.isEmpty
                                ? result.coverageIssues
                                : result.coverageIssueMessages.map { localization.resolve($0) }
                            Text(verbatim: issueDetails.joined(separator: " · "))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                        Spacer(minLength: 0)
                    }
                }
            }

            if controller.phase == .finished, let report = controller.report {
                cleanupReportView(report)
            } else {
                contentBody
            }

            if (controller.phase == .ready || controller.phase == .confirming),
               let result = controller.scanResult,
               !result.groups.isEmpty {
                pinnedFooterBar
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear {
            controller.loadIfNeeded()
        }
        .onDisappear {
            controller.cancelTasks()
            MemoryFootprintRelief.releaseUnusedHeapPages()
        }
        .sheet(isPresented: $showIgnoreSheet) {
            ignoreListSheet
        }
    }

    private var headerBar: some View {
        HStack(alignment: .center, spacing: 12) {
            FreshIconBadge(
                systemName: "sparkles.rectangle.stack.fill",
                color: SpaceGuardTheme.brandSky,
                size: 38,
                iconSize: 18
            )
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Text(localization.text("leftovers.title"))
                        .font(.system(.title2, design: .rounded, weight: .bold))
                    if let groups = controller.scanResult?.groups {
                        FreshPillBadge(
                            title: localization.text("leftovers.groups_count", "\(groups.count)"),
                            color: SpaceGuardTheme.brandSky
                        )
                    }
                    if controller.isCalculatingSizes {
                        ProgressView().controlSize(.mini)
                    }
                }
                Text(localization.text("leftovers.subtitle"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                showIgnoreSheet = true
            } label: {
                Label(
                    localization.text("leftovers.action.ignored_list", "\(controller.ignoreStore.ignoredKeys.count)"),
                    systemImage: "eye.slash"
                )
            }
            .buttonStyle(.fresh(.secondary, size: .compact))

            Button {
                controller.scan()
            } label: {
                Label(localization.text("leftovers.action.rescan"), systemImage: "arrow.clockwise")
            }
            .buttonStyle(.fresh(.primary, size: .regular))
            .disabled(controller.phase == .scanning || controller.phase == .cleaning)
        }
    }

    private var controlsBar: some View {
        let visibleGroupIDs = controller.filteredGroups.map(\.id)
        let allCollapsed = !visibleGroupIDs.isEmpty && visibleGroupIDs.allSatisfy { controller.collapsedGroupIDs.contains($0) }
        let isSearching = !controller.searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        return FreshCard(padding: 10, cornerRadius: 12) {
            HStack(spacing: 10) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField(localization.text("leftovers.search.placeholder"), text: $controller.searchText)
                        .textFieldStyle(.plain)
                    if !controller.searchText.isEmpty {
                        Button { controller.searchText = "" } label: {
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
                .frame(minWidth: 180, maxWidth: 280)

                Picker("", selection: $controller.filter) {
                    Text(localization.text("leftovers.filter.all")).tag(AppLeftoverCleanupController.ConfidenceFilter.all)
                    Text(localization.text("leftovers.filter.high")).tag(AppLeftoverCleanupController.ConfidenceFilter.highOnly)
                    Text(localization.text("leftovers.filter.hidden")).tag(AppLeftoverCleanupController.ConfidenceFilter.hiddenOnly)
                    Text(localization.text("leftovers.filter.review")).tag(AppLeftoverCleanupController.ConfidenceFilter.reviewOnly)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: 380)

                Spacer()

                if !visibleGroupIDs.isEmpty && !isSearching {
                    Button {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            controller.setAllGroupsCollapsed(!allCollapsed, visibleGroupIDs: visibleGroupIDs)
                        }
                    } label: {
                        Label(
                            localization.text(allCollapsed ? "common.expand_all" : "common.collapse_all"),
                            systemImage: allCollapsed ? "rectangle.expand.vertical" : "rectangle.compress.vertical"
                        )
                    }
                    .buttonStyle(.fresh(.secondary, size: .compact))
                }

                if controller.phase == .ready {
                    Button(localization.text("leftovers.action.high_only")) {
                        controller.selectHighConfidenceOnly()
                    }
                    .buttonStyle(.fresh(.secondary, size: .compact))

                    Button(localization.text("leftovers.action.clear_selection")) {
                        controller.clearSelection()
                    }
                    .buttonStyle(.fresh(.secondary, size: .compact))
                }
            }
        }
    }

    @ViewBuilder
    private var contentBody: some View {
        switch controller.phase {
        case .idle, .scanning:
            FreshCard(padding: 24, cornerRadius: 14) {
                HStack(spacing: 12) {
                    ProgressView().controlSize(.small)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(localization.text("leftovers.scanning.title"))
                            .font(.callout.weight(.medium))
                        Text(localization.text("leftovers.scanning.hint"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
            }
            Spacer()

        case .cleaning:
            FreshCard(padding: 24, cornerRadius: 14) {
                HStack(spacing: 12) {
                    ProgressView().controlSize(.small)
                    Text(localization.text("leftovers.cleaning.title"))
                        .font(.callout.weight(.medium))
                    Spacer()
                }
            }
            Spacer()

        case .ready, .confirming, .finished:
            let groups = controller.filteredGroups
            if groups.isEmpty {
                FreshCard(padding: 30, cornerRadius: 14) {
                    VStack(spacing: 10) {
                        FreshIconBadge(
                            systemName: "checkmark.seal.fill",
                            color: SpaceGuardTheme.healthyGreen,
                            size: 46,
                            iconSize: 22
                        )
                        Text(localization.text("leftovers.empty.title"))
                            .font(.headline)
                        Text(localization.text("leftovers.empty.hint"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 420)
                    }
                    .frame(maxWidth: .infinity)
                }
                Spacer()
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        ForEach(groups) { group in
                            leftoverGroupCard(group)
                        }
                    }
                    .padding(.bottom, 8)
                }
            }
        }
    }

    private func leftoverGroupCard(_ group: LocalLeftoverGroup) -> some View {
        let selectedCount = group.items.filter { controller.selectedItemIDs.contains($0.id) }.count
        let allSelected = !group.items.isEmpty && selectedCount == group.items.count
        let isSearching = !controller.searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let isExpanded = isSearching || !controller.collapsedGroupIDs.contains(group.id)

        return FreshCard(
            padding: 14,
            cornerRadius: 13,
            tint: group.foundMatchingAppInTrash ? SpaceGuardTheme.alertCoral : (group.confidence == .high ? SpaceGuardTheme.brandTeal : nil)
        ) {
            VStack(alignment: .leading, spacing: isExpanded ? 10 : 0) {
                HStack(spacing: 8) {
                    Button {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            controller.toggleGroupCollapsed(group.id)
                        }
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .frame(width: 14)
                            FreshIconBadge(
                                systemName: group.foundMatchingAppInTrash ? "trash.circle.fill" : (group.confidence == .high ? "sparkles" : "questionmark.folder.fill"),
                                color: group.foundMatchingAppInTrash ? SpaceGuardTheme.alertCoral : (group.confidence == .high ? SpaceGuardTheme.brandTeal : SpaceGuardTheme.warmAmber),
                                size: 30,
                                iconSize: 14
                            )
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(verbatim: group.displayName)
                                        .font(.callout.bold().monospaced())
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    if group.foundMatchingAppInTrash {
                                        FreshPillBadge(title: localization.text("leftovers.badge.in_trash"), color: SpaceGuardTheme.alertCoral)
                                    }
                                    FreshPillBadge(
                                        title: localization.text(group.confidence.labelKey),
                                        color: group.confidence == .high ? SpaceGuardTheme.brandTeal : SpaceGuardTheme.warmAmber
                                    )
                                    if selectedCount > 0 {
                                        FreshPillBadge(
                                            title: localization.text("common.selected_ratio", "\(selectedCount)", "\(group.items.count)"),
                                            color: SpaceGuardTheme.brandTeal
                                        )
                                    }
                                }
                                Text(localization.text("leftovers.group.summary", "\(group.items.count)", formatBytes(group.totalKnownBytes)))
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 8)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    if controller.phase == .ready {
                        Button(allSelected ? localization.text("uninstall.action.uncheck_group") : localization.text("uninstall.action.check_group")) {
                            controller.setGroupSelected(group, isSelected: !allSelected)
                        }
                        .buttonStyle(.fresh(.subtle(SpaceGuardTheme.brandTeal), size: .mini))

                        Button(localization.text("leftovers.action.ignore")) {
                            controller.ignoreGroup(group)
                        }
                        .buttonStyle(.fresh(.secondary, size: .mini))
                    }
                }

                if isExpanded {
                    Divider().opacity(0.5)

                    ForEach(group.items) { item in
                        HStack(alignment: .top, spacing: 9) {
                            Toggle(isOn: Binding(
                                get: { controller.selectedItemIDs.contains(item.id) },
                                set: { controller.setItemSelected(item.id, isSelected: $0) }
                            )) {
                                EmptyView()
                            }
                            .toggleStyle(.checkbox)
                            .labelsHidden()
                            .disabled(controller.phase != .ready)

                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(verbatim: item.displayName)
                                        .font(.callout.weight(.medium))
                                        .lineLimit(1)
                                    Text(verbatim: localization.resolve(item.locationMessage))
                                        .font(.caption2)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 1)
                                        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 4))
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                    Text(verbatim: item.allocatedBytes.map(formatBytes)
                                         ?? (controller.isCalculatingSizes ? localization.text("common.sizing") : localization.text("common.unknown")))
                                        .font(.caption.monospacedDigit().weight(.medium))
                                        .foregroundStyle(.secondary)
                                }
                                Text(verbatim: item.path)
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .help(item.path)
                                HStack(spacing: 8) {
                                    Text(verbatim: localization.resolve(item.reasonMessage))
                                        .font(.caption2)
                                        .foregroundStyle(.tertiary)
                                    if let mod = item.modifiedAt {
                                        Text(localization.text("common.modified_at", mod.formatted(date: .abbreviated, time: .omitted)))
                                            .font(.caption2)
                                            .foregroundStyle(.tertiary)
                                    }
                                }
                            }

                            Button {
                                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: item.path)])
                            } label: {
                                Image(systemName: "folder")
                                    .font(.caption)
                            }
                            .buttonStyle(.fresh(.subtle(), size: .mini))
                            .help(localization.text("common.reveal_in_finder"))
                        }
                        if item.id != group.items.last?.id {
                            Divider().opacity(0.3)
                        }
                    }
                }
            }
        }
    }

    private var pinnedFooterBar: some View {
        let count = controller.selectedItems.count
        let bytes = controller.selectedTotalBytes
        return FreshCard(
            padding: 13,
            cornerRadius: 14,
            tint: controller.phase == .confirming ? SpaceGuardTheme.alertCoral : nil
        ) {
            if controller.phase == .confirming {
                VStack(alignment: .leading, spacing: 10) {
                    Text(localization.text("leftovers.confirm.title", "\(count)"))
                        .font(.headline)
                    Text(localization.text("leftovers.confirm.body", formatBytes(bytes)))
                        .font(.caption)
                        .foregroundStyle(SpaceGuardTheme.alertCoral)
                    HStack {
                        Button(localization.text("common.cancel")) {
                            controller.cancelConfirmation()
                        }
                        .buttonStyle(.fresh(.secondary, size: .regular))
                        Spacer()
                        Button(localization.text("common.confirm_move_to_trash"), role: .destructive) {
                            controller.confirmCleanSelected()
                        }
                        .buttonStyle(.fresh(.destructive, size: .regular))
                    }
                }
            } else {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(localization.text("leftovers.footer.summary", "\(count)", formatBytes(bytes)))
                            .font(.system(.callout, design: .rounded, weight: .semibold))
                            .monospacedDigit()
                        Text(localization.text("leftovers.footer.hint"))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(role: .destructive) {
                        controller.requestCleanConfirmation()
                    } label: {
                        Label(localization.text("leftovers.action.clean_selected"), systemImage: "trash.fill")
                    }
                    .buttonStyle(.fresh(.destructive, size: .large))
                    .disabled(count == 0)
                }
            }
        }
    }

    private func cleanupReportView(_ report: LeftoverRemovalReport) -> some View {
        let allOk = report.failedCount == 0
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
                        Text(localization.text("leftovers.report.title"))
                            .font(.headline)
                        Text(localization.text("leftovers.report.summary", "\(report.movedCount)", "\(report.results.count)", formatBytes(report.cleanedBytes)))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(localization.text("common.back_to_list")) {
                        controller.dismissReport()
                    }
                    .buttonStyle(.fresh(.primary, size: .regular))
                }
            }

            ScrollView {
                FreshCard(padding: 13, cornerRadius: 13) {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(report.results) { outcome in
                            HStack(spacing: 8) {
                                Image(systemName: outcome.succeeded ? "checkmark.circle.fill" : "xmark.circle.fill")
                                    .foregroundStyle(outcome.succeeded ? SpaceGuardTheme.healthyGreen : SpaceGuardTheme.alertCoral)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(verbatim: outcome.displayName).font(.callout.weight(.medium))
                                    Text(verbatim: outcome.path).font(.caption2.monospaced()).foregroundStyle(.secondary)
                                    Text(verbatim: localization.resolve(outcome.message))
                                        .font(.caption2)
                                        .foregroundStyle(outcome.succeeded ? SpaceGuardTheme.healthyGreen : SpaceGuardTheme.alertCoral)
                                }
                                Spacer()
                            }
                            if outcome.id != report.results.last?.id {
                                Divider().opacity(0.3)
                            }
                        }
                    }
                }
            }
        }
    }

    private var ignoreListSheet: some View {
        let keys = Array(controller.ignoreStore.ignoredKeys).sorted()
        return VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(localization.text("leftovers.ignore_sheet.title"))
                    .font(.headline)
                Spacer()
                if !keys.isEmpty {
                    Button(localization.text("leftovers.ignore_sheet.reset_all")) {
                        controller.ignoreStore.clearAll()
                        controller.scan()
                    }
                    .buttonStyle(.fresh(.secondary, size: .compact))
                }
                Button(localization.text("leftovers.ignore_sheet.close")) {
                    showIgnoreSheet = false
                }
                .buttonStyle(.fresh(.primary, size: .compact))
            }
            if keys.isEmpty {
                Text(localization.text("leftovers.ignore_sheet.empty"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 20)
            } else {
                List(keys, id: \.self) { key in
                    HStack {
                        Text(verbatim: key).font(.callout.monospaced())
                        Spacer()
                        Button(localization.text("leftovers.ignore_sheet.restore")) {
                            controller.ignoreStore.remove(key)
                            controller.scan()
                        }
                        .buttonStyle(.fresh(.secondary, size: .mini))
                    }
                }
            }
        }
        .padding(20)
        .frame(width: 440, height: 320)
    }

    private func formatBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: max(0, bytes), countStyle: .file)
    }
}
