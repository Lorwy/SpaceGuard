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

/// 残留清理执行器（`lstat` TOCTOU 复核 + `HardcodedDenylist` 护栏 + 移入系统废纸篓，不提供应用内撤销）。
struct LocalLeftoverCleaner: Sendable {
    let denylist: HardcodedDenylist
    let trashMover: any AppTrashMoving

    init(
        denylist: HardcodedDenylist = HardcodedDenylist(),
        trashMover: any AppTrashMoving = SystemAppTrashMover()
    ) {
        self.denylist = denylist
        self.trashMover = trashMover
    }

    func remove(items: [LocalLeftoverItem]) -> LeftoverRemovalReport {
        var outcomes: [LeftoverRemovalOutcome] = []
        outcomes.reserveCapacity(items.count)

        for item in items {
            if Task.isCancelled { break }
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

        scanTask = Task { [weak self] in
            let worker = Task.detached(priority: .userInitiated) {
                cleaner.remove(items: itemsToClean)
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
            .buttonStyle(.bordered)
            .controlSize(.small)

            Button {
                controller.scan()
            } label: {
                Label(localization.text("leftovers.action.rescan"), systemImage: "arrow.clockwise")
            }
            .buttonStyle(.borderedProminent)
            .tint(SpaceGuardTheme.brandTeal)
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
                    .controlSize(.small)
                    .buttonStyle(.bordered)
                }

                if controller.phase == .ready {
                    Button(localization.text("leftovers.action.high_only")) {
                        controller.selectHighConfidenceOnly()
                    }
                    .controlSize(.small)
                    .buttonStyle(.bordered)

                    Button(localization.text("leftovers.action.clear_selection")) {
                        controller.clearSelection()
                    }
                    .controlSize(.small)
                    .buttonStyle(.bordered)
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
                        .buttonStyle(.borderless)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(SpaceGuardTheme.brandTeal)

                        Button(localization.text("leftovers.action.ignore")) {
                            controller.ignoreGroup(group)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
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
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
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
                        .buttonStyle(.bordered)
                        Spacer()
                        Button(localization.text("common.confirm_move_to_trash"), role: .destructive) {
                            controller.confirmCleanSelected()
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(SpaceGuardTheme.alertCoral)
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
                    .buttonStyle(.borderedProminent)
                    .tint(SpaceGuardTheme.alertCoral)
                    .controlSize(.large)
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
                    .buttonStyle(.borderedProminent)
                    .tint(SpaceGuardTheme.brandTeal)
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
                    .controlSize(.small)
                }
                Button(localization.text("leftovers.ignore_sheet.close")) {
                    showIgnoreSheet = false
                }
                .buttonStyle(.borderedProminent)
                .tint(SpaceGuardTheme.brandTeal)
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
                        .controlSize(.small)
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
