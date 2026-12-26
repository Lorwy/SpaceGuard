import AppKit
import Foundation
import Observation
import SpaceGuardCore
import SpaceGuardScanner
import SwiftUI

/// SpaceGuard 1.0「空间释放」控制器：
/// 管理存量分类清理、大文件与直属文件密集大目录的扫描、阈值切换、勾选状态与安全清理。
@MainActor
@Observable
final class SpaceReclaimController {
    enum Phase: Equatable {
        case idle
        case scanning
        case ready
        case confirming
        case cleaning
        case finished
    }

    enum SectionTab: String, CaseIterable, Identifiable {
        case categorized
        case largeFiles
        case heavyDirectories

        var id: String { rawValue }
    }

    enum ThresholdPreset: Int64, CaseIterable, Identifiable {
        case mb50 = 50_000_000
        case mb100 = 100_000_000
        case mb500 = 500_000_000

        var id: Int64 { rawValue }

        func label(isEnglish: Bool) -> String {
            switch self {
            case .mb50: return "≥ 50 MB"
            case .mb100: return "≥ 100 MB"
            case .mb500: return "≥ 500 MB"
            }
        }
    }

    enum LargeFileSort: String, CaseIterable, Identifiable {
        case largestFirst
        case oldestFirst

        var id: String { rawValue }
    }

    private(set) var phase: Phase = .idle
    private(set) var scanResult: SpaceReclaimScanResult?
    private(set) var visitedEntries: Int = 0
    private(set) var report: SpaceReclaimRemovalReport?

    var activeTab: SectionTab = .categorized
    var thresholdPreset: ThresholdPreset = .mb100
    var largeFileSort: LargeFileSort = .largestFirst
    var categoryFilter: ReclaimCategory? = nil
    var searchText: String = ""
    var customLargeScanRoot: URL? = nil

    var selectedReclaimIDs: Set<String> = []
    var selectedLargeFileIDs: Set<String> = []
    var selectedHeavyDirIDs: Set<String> = []

    let scanner: SpaceReclaimScanner
    let cleaner: SpaceReclaimCleaner

    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var activeTask: Task<Void, Never>?

    init(
        scanner: SpaceReclaimScanner = SpaceReclaimScanner(),
        cleaner: SpaceReclaimCleaner = SpaceReclaimCleaner()
    ) {
        self.scanner = scanner
        self.cleaner = cleaner
    }

    func loadIfNeeded() {
        guard phase == .idle else { return }
        scan()
    }

    func updateThreshold(_ preset: ThresholdPreset) {
        guard preset != thresholdPreset else { return }
        thresholdPreset = preset
        scan()
    }

    func chooseCustomScanRoot(_ url: URL?) {
        customLargeScanRoot = url
        scan()
    }

    func scan() {
        let token = UUID()
        generation = token
        activeTask?.cancel()
        report = nil
        visitedEntries = 0
        phase = .scanning

        let scanner = self.scanner
        let threshold = thresholdPreset.rawValue
        let targetRoot = customLargeScanRoot

        activeTask = Task { [weak self] in
            let worker = Task.detached(priority: .userInitiated) { [weak self] in
                scanner.scanAll(
                    largeScanRoot: targetRoot,
                    thresholdBytes: threshold
                ) { [weak self] count in
                    Task { @MainActor [weak self] in
                        guard let self, self.generation == token, self.phase == .scanning else { return }
                        self.visitedEntries = count
                    }
                }
            }
            let result = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }
            guard let self, self.generation == token, !Task.isCancelled else { return }
            self.scanResult = result
            self.visitedEntries = result.visitedEntries
            self.selectedReclaimIDs = result.defaultSelectedReclaimIDs
            self.selectedLargeFileIDs.removeAll()
            self.selectedHeavyDirIDs.removeAll()
            self.phase = .ready
            self.activeTask = nil
        }
    }

    func setReclaimSelected(_ id: String, isSelected: Bool) {
        guard phase == .ready else { return }
        if isSelected { selectedReclaimIDs.insert(id) }
        else { selectedReclaimIDs.remove(id) }
    }

    func setCategorySelected(_ category: ReclaimCategory, isSelected: Bool) {
        guard phase == .ready, let result = scanResult else { return }
        let ids = result.items(in: category).map(\.id)
        if isSelected { selectedReclaimIDs.formUnion(ids) }
        else { selectedReclaimIDs.subtract(ids) }
    }

    func selectRecommendedOnly() {
        guard phase == .ready, let result = scanResult else { return }
        selectedReclaimIDs = result.defaultSelectedReclaimIDs
        selectedLargeFileIDs.removeAll()
        selectedHeavyDirIDs.removeAll()
    }

    func clearAllSelection() {
        guard phase == .ready else { return }
        selectedReclaimIDs.removeAll()
        selectedLargeFileIDs.removeAll()
        selectedHeavyDirIDs.removeAll()
    }

    func setLargeFileSelected(_ id: String, isSelected: Bool) {
        guard phase == .ready else { return }
        if isSelected { selectedLargeFileIDs.insert(id) }
        else { selectedLargeFileIDs.remove(id) }
    }

    func setHeavyDirSelected(_ id: String, isSelected: Bool) {
        guard phase == .ready else { return }
        if isSelected { selectedHeavyDirIDs.insert(id) }
        else { selectedHeavyDirIDs.remove(id) }
    }

    func requestCleanConfirmation() {
        guard phase == .ready, totalSelectedCount > 0 else { return }
        phase = .confirming
    }

    func cancelConfirmation() {
        guard phase == .confirming else { return }
        phase = .ready
    }

    func confirmCleanSelected(isEnglish: Bool = false) {
        guard phase == .confirming else { return }
        let reclaimItems = selectedReclaimItems
        let largeFiles = selectedLargeFiles
        let heavyDirs = selectedHeavyDirectories
        guard !reclaimItems.isEmpty || !largeFiles.isEmpty || !heavyDirs.isEmpty else {
            phase = .ready
            return
        }

        let token = UUID()
        generation = token
        phase = .cleaning
        let cleaner = self.cleaner

        activeTask = Task { [weak self] in
            let worker = Task.detached(priority: .userInitiated) {
                cleaner.remove(
                    reclaimItems: reclaimItems,
                    largeFiles: largeFiles,
                    heavyDirectories: heavyDirs,
                    isEnglish: isEnglish
                )
            }
            let executionReport = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }
            guard let self, self.generation == token else { return }
            self.report = executionReport
            let succeededIDs = Set(executionReport.results.filter(\.succeeded).map(\.id))
            self.selectedReclaimIDs.subtract(succeededIDs)
            self.selectedLargeFileIDs.subtract(succeededIDs)
            self.selectedHeavyDirIDs.subtract(succeededIDs)

            if let current = self.scanResult {
                self.scanResult = SpaceReclaimScanResult(
                    reclaimItems: current.reclaimItems.filter { !succeededIDs.contains($0.id) },
                    largeFiles: current.largeFiles.filter { !succeededIDs.contains($0.id) },
                    heavyDirectories: current.heavyDirectories.filter { !succeededIDs.contains($0.id) },
                    scannedRootPath: current.scannedRootPath,
                    thresholdBytes: current.thresholdBytes,
                    visitedEntries: current.visitedEntries,
                    scannedAt: current.scannedAt
                )
            }
            self.phase = .finished
            self.activeTask = nil
        }
    }

    func dismissReport() {
        report = nil
        phase = .ready
    }

    func cancelTasks() {
        generation = UUID()
        activeTask?.cancel()
        activeTask = nil
    }

    // MARK: - 过滤与统计派生

    var selectedReclaimItems: [ReclaimCandidateItem] {
        scanResult?.reclaimItems.filter { selectedReclaimIDs.contains($0.id) } ?? []
    }

    var selectedLargeFiles: [LargeFileItem] {
        scanResult?.largeFiles.filter { selectedLargeFileIDs.contains($0.id) } ?? []
    }

    var selectedHeavyDirectories: [FileHeavyDirectoryItem] {
        scanResult?.heavyDirectories.filter { selectedHeavyDirIDs.contains($0.id) } ?? []
    }

    var totalSelectedCount: Int {
        selectedReclaimItems.count + selectedLargeFiles.count + selectedHeavyDirectories.count
    }

    var estimatedSelectedBytes: Int64 {
        var total: Int64 = 0
        func add(_ bytes: Int64) {
            guard bytes > 0 else { return }
            let (next, overflow) = total.addingReportingOverflow(bytes)
            total = overflow ? Int64.max : next
        }
        for item in selectedReclaimItems { add(item.allocatedBytes) }
        for file in selectedLargeFiles { add(file.allocatedBytes) }
        for dir in selectedHeavyDirectories {
            let mode = cleaner.cleanMode(for: dir)
            add(mode == .wholeDirectory ? dir.totalSubtreeBytes : dir.directFileBytes)
        }
        return total
    }

    var filteredReclaimCategories: [(category: ReclaimCategory, items: [ReclaimCandidateItem])] {
        guard let result = scanResult else { return [] }
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let categories = categoryFilter.map { [$0] } ?? ReclaimCategory.allCases
        return categories.compactMap { cat in
            let list = result.items(in: cat).filter { item in
                guard !query.isEmpty else { return true }
                return item.displayName.lowercased().contains(query)
                    || item.localizedDisplayName(isEnglish: true).lowercased().contains(query)
                    || item.path.lowercased().contains(query)
                    || item.reason.lowercased().contains(query)
                    || item.localizedReason(isEnglish: true).lowercased().contains(query)
            }
            return list.isEmpty ? nil : (cat, list)
        }
    }

    var filteredLargeFiles: [LargeFileItem] {
        guard let list = scanResult?.largeFiles else { return [] }
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let matched = list.filter { file in
            guard !query.isEmpty else { return true }
            return file.name.lowercased().contains(query)
                || file.path.lowercased().contains(query)
                || file.fileExtension.lowercased().contains(query)
        }
        switch largeFileSort {
        case .largestFirst:
            return matched
        case .oldestFirst:
            return matched.sorted { lhs, rhs in
                let lDate = lhs.modifiedAt ?? .distantFuture
                let rDate = rhs.modifiedAt ?? .distantFuture
                if lDate != rDate { return lDate < rDate }
                return lhs.allocatedBytes > rhs.allocatedBytes
            }
        }
    }

    var filteredHeavyDirectories: [FileHeavyDirectoryItem] {
        guard let list = scanResult?.heavyDirectories else { return [] }
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return list.filter { dir in
            guard !query.isEmpty else { return true }
            return dir.name.lowercased().contains(query) || dir.path.lowercased().contains(query)
        }
    }
}

/// SpaceGuard 1.0「空间释放」主页面：
/// 梳理历史存量中的分类缓存/构建产物、单一大文件与直属文件密集大目录，勾选即可安全移入废纸篓释放空间。
struct SpaceReclaimPage: View {
    let localization: LocalizationController
    @State private var controller = SpaceReclaimController()
    @State private var folderPanel: NSOpenPanel?

    private var isEnglish: Bool {
        localization.effectiveLocaleIdentifier.hasPrefix("en")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            headerBar
            summaryTiles
            controlsBar

            if controller.phase == .finished, let report = controller.report {
                cleanupReportView(report)
            } else {
                contentBody
            }

            if controller.phase == .ready || controller.phase == .confirming,
               controller.scanResult != nil {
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
            let active = folderPanel
            folderPanel = nil
            active?.cancel(nil)
            MemoryFootprintRelief.releaseUnusedHeapPages()
        }
    }

    // MARK: - 顶部标题与概览指标

    private var headerBar: some View {
        HStack(alignment: .center, spacing: 12) {
            FreshIconBadge(
                systemName: "externaldrive.badge.minus",
                color: SpaceGuardTheme.brandTeal,
                size: 38,
                iconSize: 18
            )
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Text(word("空间释放", "Space Reclaim"))
                        .font(.system(.title2, design: .rounded, weight: .bold))
                    if let result = controller.scanResult {
                        FreshPillBadge(
                            title: word("可释放 \(ByteFormatters.formatBytes(result.totalReclaimableBytes))",
                                        "Reclaimable \(ByteFormatters.formatBytes(result.totalReclaimableBytes))"),
                            color: SpaceGuardTheme.brandTeal
                        )
                    }
                }
                Text(word("梳理存量缓存、构建产物、大文件与直属文件密集目录",
                          "Review build caches, temp files, large files, and file-heavy folders."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                controller.scan()
            } label: {
                Label(word("重新体检", "Rescan"), systemImage: "arrow.clockwise")
            }
            .buttonStyle(.borderedProminent)
            .tint(SpaceGuardTheme.brandTeal)
            .disabled(controller.phase == .scanning || controller.phase == .cleaning)
        }
    }

    private var summaryTiles: some View {
        let result = controller.scanResult
        return HStack(spacing: 10) {
            selectableSummaryTile(
                tab: .categorized,
                title: word("分类缓存与构建产物", "Caches & Build Artifacts"),
                value: result.map { ByteFormatters.formatBytes($0.totalReclaimableBytes) } ?? "—",
                detail: result.map { word("\($0.reclaimItems.count) 项可评估", "\($0.reclaimItems.count) item(s)") } ?? "",
                accent: SpaceGuardTheme.brandTeal,
                symbol: "hammer.fill"
            )
            selectableSummaryTile(
                tab: .largeFiles,
                title: word("大文件 (\(controller.thresholdPreset.label(isEnglish: isEnglish)))",
                            "Large Files (\(controller.thresholdPreset.label(isEnglish: isEnglish)))"),
                value: result.map { ByteFormatters.formatBytes($0.totalLargeFilesBytes) } ?? "—",
                detail: result.map { word("\($0.largeFiles.count) 个文件", "\($0.largeFiles.count) file(s)") } ?? "",
                accent: SpaceGuardTheme.warmAmber,
                symbol: "doc.fill"
            )
            selectableSummaryTile(
                tab: .heavyDirectories,
                title: word("直属文件密集大目录", "File-Heavy Directories"),
                value: result.map { ByteFormatters.formatBytes($0.totalHeavyDirectoriesBytes) } ?? "—",
                detail: result.map { word("\($0.heavyDirectories.count) 个目录", "\($0.heavyDirectories.count) folder(s)") } ?? "",
                accent: SpaceGuardTheme.brandSky,
                symbol: "folder.fill.badge.gearshape"
            )
        }
    }

    private func selectableSummaryTile(
        tab: SpaceReclaimController.SectionTab,
        title: String,
        value: String,
        detail: String,
        accent: Color,
        symbol: String
    ) -> some View {
        let isSelected = controller.activeTab == tab
        return Button {
            controller.activeTab = tab
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 5) {
                    Image(systemName: symbol)
                        .font(.caption2)
                        .foregroundStyle(accent)
                    Text(verbatim: title)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer()
                }
                HStack(alignment: .firstTextBaseline) {
                    Text(verbatim: value)
                        .font(.system(.title3, design: .rounded, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(isSelected ? accent : .primary)
                    Spacer()
                    if !detail.isEmpty {
                        Text(verbatim: detail)
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                isSelected ? SpaceGuardTheme.selectedRowFill : SpaceGuardTheme.cardFill,
                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(
                        isSelected ? SpaceGuardTheme.selectedRowBorder : SpaceGuardTheme.hairlineBorder,
                        lineWidth: isSelected ? 1.2 : 1
                    )
            )
        }
        .buttonStyle(.plain)
    }

    // MARK: - 筛选与控制栏

    private var controlsBar: some View {
        FreshCard(padding: 10, cornerRadius: 12) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                    Picker("", selection: $controller.activeTab) {
                        Text(word("分类清理", "Categorized")).tag(SpaceReclaimController.SectionTab.categorized)
                        Text(word("大文件", "Large Files")).tag(SpaceReclaimController.SectionTab.largeFiles)
                        Text(word("密集大目录", "Heavy Folders")).tag(SpaceReclaimController.SectionTab.heavyDirectories)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(maxWidth: 320)

                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextField(word("搜索目录名、文件名或路径", "Search name or path"), text: $controller.searchText)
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
                    .padding(.vertical, 5)
                    .background(SpaceGuardTheme.subtleSurface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .frame(minWidth: 160, maxWidth: 280)

                    Spacer()

                    if controller.activeTab == .categorized {
                        if controller.phase == .ready {
                            Button(word("仅选推荐", "Recommended")) {
                                controller.selectRecommendedOnly()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)

                            Button(word("清空勾选", "Clear")) {
                                controller.clearAllSelection()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    } else {
                        Picker("", selection: Binding(
                            get: { controller.thresholdPreset },
                            set: { controller.updateThreshold($0) }
                        )) {
                            ForEach(SpaceReclaimController.ThresholdPreset.allCases) { preset in
                                Text(preset.label(isEnglish: isEnglish)).tag(preset)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(maxWidth: 230)
                        .disabled(controller.phase == .scanning || controller.phase == .cleaning)
                    }
                }

                if controller.activeTab != .categorized {
                    HStack(spacing: 8) {
                        Image(systemName: "folder")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(word("扫描范围：\(controller.scanResult?.scannedRootPath ?? controller.scanner.homeDirectory.path)",
                                  "Scope: \(controller.scanResult?.scannedRootPath ?? controller.scanner.homeDirectory.path)"))
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                        if controller.activeTab == .largeFiles {
                            Picker("", selection: $controller.largeFileSort) {
                                Text(word("按大小", "Largest")).tag(SpaceReclaimController.LargeFileSort.largestFirst)
                                Text(word("按最久未改", "Oldest")).tag(SpaceReclaimController.LargeFileSort.oldestFirst)
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            .frame(maxWidth: 160)
                        }
                        Button(word("更换扫描目录…", "Choose Folder…")) {
                            presentFolderPicker()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                        .disabled(controller.phase == .scanning || controller.phase == .cleaning)

                        if controller.customLargeScanRoot != nil {
                            Button(word("恢复主目录", "Reset Home")) {
                                controller.chooseCustomScanRoot(nil)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                        }
                    }
                }
            }
        }
    }

    // MARK: - 内容主体

    @ViewBuilder
    private var contentBody: some View {
        switch controller.phase {
        case .idle, .scanning:
            FreshCard(padding: 24, cornerRadius: 14) {
                HStack(spacing: 12) {
                    ProgressView().controlSize(.small)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(word("正在体检存量构建缓存、临时目录、大文件与直属文件密集目录…",
                                  "Scanning build caches, temp folders, large files, and file-heavy directories…"))
                            .font(.callout.weight(.medium))
                        Text(word("已扫描 \(controller.visitedEntries) 个条目 · 自动跳过 iCloud 云占位、系统核心与受保护隐私目录",
                                  "Visited \(controller.visitedEntries) entries · Skips iCloud placeholders and protected system areas"))
                            .font(.caption.monospacedDigit())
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
                    Text(word("正在将所选项目安全移入系统废纸篓…", "Safely moving selected items to macOS Trash…"))
                        .font(.callout.weight(.medium))
                    Spacer()
                }
            }
            Spacer()

        case .ready, .confirming, .finished:
            switch controller.activeTab {
            case .categorized:
                categorizedListView
            case .largeFiles:
                largeFilesListView
            case .heavyDirectories:
                heavyDirectoriesListView
            }
        }
    }

    @ViewBuilder
    private var categorizedListView: some View {
        let grouped = controller.filteredReclaimCategories
        if grouped.isEmpty {
            emptyStateCard(
                symbol: "checkmark.seal.fill",
                color: SpaceGuardTheme.healthyGreen,
                title: word("当前分类非常干净", "No reclaimable cache items matched"),
                subtitle: word("没有发现超过 1 MB 的匹配缓存、日志或构建产物。", "No caches, logs, or build outputs over 1 MB matched your filter.")
            )
            Spacer()
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(grouped, id: \.category) { section in
                        reclaimCategoryCard(category: section.category, items: section.items)
                    }
                }
                .padding(.bottom, 8)
            }
        }
    }

    private func reclaimCategoryCard(category: ReclaimCategory, items: [ReclaimCandidateItem]) -> some View {
        let allChecked = !items.isEmpty && items.allSatisfy { controller.selectedReclaimIDs.contains($0.id) }
        let totalBytes = items.reduce(Int64(0)) { partial, item in
            let (next, overflow) = partial.addingReportingOverflow(item.allocatedBytes)
            return overflow ? Int64.max : next
        }
        return FreshCard(padding: 14, cornerRadius: 13) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 9) {
                    FreshIconBadge(
                        systemName: categoryIcon(category),
                        color: categoryColor(category),
                        size: 30,
                        iconSize: 14
                    )
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(verbatim: categoryTitle(category))
                                .font(.callout.weight(.semibold))
                            FreshPillBadge(
                                title: "\(items.count)",
                                color: categoryColor(category)
                            )
                        }
                        Text(word("合计 \(ByteFormatters.formatBytes(totalBytes))",
                                  "Total \(ByteFormatters.formatBytes(totalBytes))"))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if controller.phase == .ready {
                        Button(allChecked ? word("取消本类", "Uncheck All") : word("全选本类", "Check All")) {
                            controller.setCategorySelected(category, isSelected: !allChecked)
                        }
                        .buttonStyle(.borderless)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(SpaceGuardTheme.brandTeal)
                    }
                }

                Divider().opacity(0.45)

                ForEach(items) { item in
                    HStack(alignment: .top, spacing: 9) {
                        Toggle(isOn: Binding(
                            get: { controller.selectedReclaimIDs.contains(item.id) },
                            set: { controller.setReclaimSelected(item.id, isSelected: $0) }
                        )) {
                            EmptyView()
                        }
                        .toggleStyle(.checkbox)
                        .labelsHidden()
                        .disabled(controller.phase != .ready)

                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(verbatim: item.localizedDisplayName(isEnglish: isEnglish))
                                    .font(.callout.weight(.medium))
                                    .lineLimit(1)
                                FreshPillBadge(
                                    title: item.safety == .safeRecommended
                                        ? word("推荐清理", "Safe")
                                        : word("需核对", "Review"),
                                    color: item.safety == .safeRecommended
                                        ? SpaceGuardTheme.healthyGreen
                                        : SpaceGuardTheme.warmAmber
                                )
                                Spacer()
                                Text(verbatim: ByteFormatters.formatBytes(item.allocatedBytes))
                                    .font(.caption.monospacedDigit().weight(.semibold))
                                    .foregroundStyle(.primary)
                            }
                            Text(verbatim: item.path)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .help(item.path)
                            Text(verbatim: item.localizedReason(isEnglish: isEnglish))
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }

                        Button {
                            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: item.path)])
                        } label: {
                            Image(systemName: "folder")
                                .font(.caption)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                        .help(word("在访达中显示", "Reveal in Finder"))
                    }
                    if item.id != items.last?.id {
                        Divider().opacity(0.28)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var largeFilesListView: some View {
        let files = controller.filteredLargeFiles
        if files.isEmpty {
            emptyStateCard(
                symbol: "doc.text.magnifyingglass",
                color: SpaceGuardTheme.warmAmber,
                title: word("未发现达到阈值的大文件", "No large files above threshold"),
                subtitle: word("可调低上方阈值（例如切换为 ≥ 50 MB）或更换扫描目录。",
                               "Try lowering the threshold (e.g. ≥ 50 MB) or choosing another folder.")
            )
            Spacer()
        } else {
            FreshCard(padding: 0, cornerRadius: 14) {
                List(files) { file in
                    HStack(spacing: 10) {
                        Toggle(isOn: Binding(
                            get: { controller.selectedLargeFileIDs.contains(file.id) },
                            set: { controller.setLargeFileSelected(file.id, isSelected: $0) }
                        )) {
                            EmptyView()
                        }
                        .toggleStyle(.checkbox)
                        .labelsHidden()
                        .disabled(controller.phase != .ready)

                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(verbatim: file.name)
                                    .font(.callout.weight(.medium))
                                    .lineLimit(1)
                                if !file.fileExtension.isEmpty {
                                    FreshPillBadge(
                                        title: ".\(file.fileExtension)",
                                        color: SpaceGuardTheme.softIndigo
                                    )
                                }
                                Spacer()
                                Text(verbatim: ByteFormatters.formatBytes(file.allocatedBytes))
                                    .font(.callout.monospacedDigit().weight(.semibold))
                                    .foregroundStyle(SpaceGuardTheme.warmAmber)
                            }
                            HStack(spacing: 8) {
                                Text(verbatim: file.parentDirectory)
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .help(file.path)
                                if let mod = file.modifiedAt {
                                    Text(word("· 更新于 \(mod.formatted(date: .abbreviated, time: .omitted))",
                                              "· Modified \(mod.formatted(date: .abbreviated, time: .omitted))"))
                                        .font(.caption2)
                                        .foregroundStyle(.tertiary)
                                }
                            }
                        }

                        Button {
                            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: file.path)])
                        } label: {
                            Image(systemName: "folder")
                                .font(.caption)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                        .help(word("在访达中显示", "Reveal in Finder"))
                    }
                    .padding(.vertical, 4)
                }
                .listStyle(.inset)
                .scrollContentBackground(.hidden)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder
    private var heavyDirectoriesListView: some View {
        let dirs = controller.filteredHeavyDirectories
        if dirs.isEmpty {
            emptyStateCard(
                symbol: "folder.badge.questionmark",
                color: SpaceGuardTheme.brandSky,
                title: word("未发现直属文件密集大目录", "No file-heavy directories above threshold"),
                subtitle: word("这里专门统计单个目录下直属非目录普通文件合计达到阈值的目录；可调低阈值或更换目录重扫。",
                               "Lists folders whose direct regular files sum above the threshold. Lower the threshold or pick another folder.")
            )
            Spacer()
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    FreshCard(padding: 10, cornerRadius: 11, tint: SpaceGuardTheme.brandSky) {
                        HStack(spacing: 8) {
                            Image(systemName: "info.circle.fill")
                                .font(.caption)
                                .foregroundStyle(SpaceGuardTheme.brandSky)
                            Text(word("仅统计目录直属普通文件合计占用（排除壳父目录）。若目录下仍有子目录，勾选清理时会自动「仅移出直属文件、完整保留子目录」。",
                                      "Ranks folders by direct regular files only. Folders with subfolders automatically trash direct files only and preserve subfolders."))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                        }
                    }

                    ForEach(dirs) { dir in
                        heavyDirectoryRow(dir)
                    }
                }
                .padding(.bottom, 8)
            }
        }
    }

    private func heavyDirectoryRow(_ dir: FileHeavyDirectoryItem) -> some View {
        let mode = controller.cleaner.cleanMode(for: dir)
        let ratioPct = Int((dir.directFileRatio * 100).rounded())
        return FreshCard(padding: 13, cornerRadius: 12) {
            HStack(alignment: .top, spacing: 10) {
                Toggle(isOn: Binding(
                    get: { controller.selectedHeavyDirIDs.contains(dir.id) },
                    set: { controller.setHeavyDirSelected(dir.id, isSelected: $0) }
                )) {
                    EmptyView()
                }
                .toggleStyle(.checkbox)
                .labelsHidden()
                .disabled(controller.phase != .ready)

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(verbatim: dir.name)
                            .font(.callout.weight(.semibold))
                            .lineLimit(1)
                        FreshPillBadge(
                            title: word("直属 \(dir.directFileCount) 文件 · 占本目录 \(ratioPct)%",
                                        "\(dir.directFileCount) direct files · \(ratioPct)%"),
                            color: SpaceGuardTheme.brandSky
                        )
                        FreshPillBadge(
                            title: mode == .directFilesOnly
                                ? word("仅清直属文件（保留子目录）", "Direct Files Only")
                                : word("纯叶目录 · 整目录移入废纸篓", "Whole Leaf Folder"),
                            color: mode == .directFilesOnly ? SpaceGuardTheme.softIndigo : SpaceGuardTheme.brandTeal
                        )
                        Spacer()
                        Text(verbatim: ByteFormatters.formatBytes(dir.directFileBytes))
                            .font(.callout.monospacedDigit().weight(.bold))
                            .foregroundStyle(SpaceGuardTheme.brandSky)
                    }

                    Text(verbatim: dir.path)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(dir.path)

                    HStack(spacing: 10) {
                        Text(word("目录总大小：\(ByteFormatters.formatBytes(dir.totalSubtreeBytes))",
                                  "Folder total: \(ByteFormatters.formatBytes(dir.totalSubtreeBytes))"))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.tertiary)
                        if dir.subdirectoryCount > 0 {
                            Text(word("含 \(dir.subdirectoryCount) 个子目录（不会被删）",
                                      "\(dir.subdirectoryCount) subfolder(s) preserved"))
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                    }
                }

                Button {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: dir.path)])
                } label: {
                    Image(systemName: "folder")
                        .font(.caption)
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .help(word("在访达中打开查看", "Reveal in Finder"))
            }
        }
    }

    // MARK: - 底部确认与清理报告

    private var pinnedFooterBar: some View {
        let count = controller.totalSelectedCount
        let bytes = controller.estimatedSelectedBytes
        return FreshCard(
            padding: 13,
            cornerRadius: 14,
            tint: controller.phase == .confirming ? SpaceGuardTheme.alertCoral : nil
        ) {
            if controller.phase == .confirming {
                VStack(alignment: .leading, spacing: 10) {
                    Text(word("确认释放这 \(count) 项空间？", "Confirm moving \(count) selected item(s) to Trash?"))
                        .font(.headline)
                    Text(word("预计释放约 \(ByteFormatters.formatBytes(bytes))。所有目标将安全移入系统废纸篓（可在系统废纸篓找回）；含子目录的密集目录仅移走直属普通文件。",
                              "Estimated ~\(ByteFormatters.formatBytes(bytes)). Items move to macOS Trash; directories with subfolders only trash direct regular files."))
                        .font(.caption)
                        .foregroundStyle(SpaceGuardTheme.alertCoral)
                    HStack {
                        Button(word("取消", "Cancel")) {
                            controller.cancelConfirmation()
                        }
                        .buttonStyle(.bordered)
                        Spacer()
                        Button(word("确认移入废纸篓", "Move to Trash"), role: .destructive) {
                            controller.confirmCleanSelected(isEnglish: isEnglish)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(SpaceGuardTheme.alertCoral)
                    }
                }
            } else {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(word("已选 \(count) 项 · 预计释放 \(ByteFormatters.formatBytes(bytes))",
                                  "\(count) selected · ~\(ByteFormatters.formatBytes(bytes))"))
                            .font(.system(.callout, design: .rounded, weight: .semibold))
                            .monospacedDigit()
                        Text(word("推荐清理项已默认勾选；大文件与文件密集目录默认不选，请核对后再勾选。",
                                  "Recommended caches are pre-selected; large files and heavy folders stay unchecked until selected."))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(role: .destructive) {
                        controller.requestCleanConfirmation()
                    } label: {
                        Label(word("移入废纸篓", "Move to Trash"), systemImage: "trash")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(SpaceGuardTheme.alertCoral)
                    .disabled(count == 0)
                }
            }
        }
    }

    private func cleanupReportView(_ report: SpaceReclaimRemovalReport) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                FreshCard(
                    padding: 16,
                    cornerRadius: 14,
                    tint: report.failedCount == 0 ? SpaceGuardTheme.healthyGreen : SpaceGuardTheme.warmAmber
                ) {
                    HStack(spacing: 12) {
                        FreshIconBadge(
                            systemName: report.failedCount == 0 ? "checkmark.seal.fill" : "exclamationmark.triangle.fill",
                            color: report.failedCount == 0 ? SpaceGuardTheme.healthyGreen : SpaceGuardTheme.warmAmber,
                            size: 40,
                            iconSize: 20
                        )
                        VStack(alignment: .leading, spacing: 3) {
                            Text(word("已将 \(report.movedCount) 项移入系统废纸篓，预计释放 \(ByteFormatters.formatBytes(report.cleanedBytes))",
                                      "Moved \(report.movedCount) item(s) to Trash (~\(ByteFormatters.formatBytes(report.cleanedBytes)))"))
                                .font(.headline)
                            Text(word("如需彻底腾出可用空间，请在系统废纸篓中清空废纸篓。",
                                      "Empty macOS Trash to finalize reclaiming disk space."))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button(word("返回列表", "Back")) {
                            controller.dismissReport()
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(SpaceGuardTheme.brandTeal)
                    }
                }

                FreshCard(padding: 12, cornerRadius: 13) {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(report.results) { outcome in
                            HStack(spacing: 8) {
                                Image(systemName: outcome.succeeded ? "checkmark.circle.fill" : "xmark.circle.fill")
                                    .foregroundStyle(outcome.succeeded ? SpaceGuardTheme.healthyGreen : SpaceGuardTheme.alertCoral)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(verbatim: outcome.displayName)
                                        .font(.callout.weight(.medium))
                                    Text(verbatim: outcome.message)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Text(verbatim: ByteFormatters.formatBytes(outcome.bytes))
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            if outcome.id != report.results.last?.id {
                                Divider().opacity(0.35)
                            }
                        }
                    }
                }
            }
        }
    }

    private func emptyStateCard(symbol: String, color: Color, title: String, subtitle: String) -> some View {
        FreshCard(padding: 30, cornerRadius: 14) {
            VStack(spacing: 10) {
                FreshIconBadge(systemName: symbol, color: color, size: 46, iconSize: 22)
                Text(verbatim: title).font(.headline)
                Text(verbatim: subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 440)
            }
            .frame(maxWidth: .infinity)
        }
    }

    private func presentFolderPicker() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = word("扫描此目录", "Scan Folder")
        folderPanel = panel
        panel.begin { response in
            Task { @MainActor in
                folderPanel = nil
                guard response == .OK, let url = panel.url else { return }
                controller.chooseCustomScanRoot(url)
            }
        }
    }

    private func categoryTitle(_ category: ReclaimCategory) -> String {
        switch category {
        case .buildAndDevCache: return word("Xcode 与开发构建缓存", "Xcode & Dev Build Caches")
        case .appAndTempCache: return word("应用缓存与临时文件", "App & Temporary Caches")
        case .logsAndDiagnostics: return word("日志与崩溃诊断报告", "Logs & Crash Reports")
        case .downloadsInstallers: return word("下载安装包与磁盘镜像", "Download Installers & Images")
        }
    }

    private func categoryIcon(_ category: ReclaimCategory) -> String {
        switch category {
        case .buildAndDevCache: return "hammer.fill"
        case .appAndTempCache: return "tray.full.fill"
        case .logsAndDiagnostics: return "doc.text.fill"
        case .downloadsInstallers: return "opticaldiscdrive.fill"
        }
    }

    private func categoryColor(_ category: ReclaimCategory) -> Color {
        switch category {
        case .buildAndDevCache: return SpaceGuardTheme.brandTeal
        case .appAndTempCache: return SpaceGuardTheme.brandSky
        case .logsAndDiagnostics: return SpaceGuardTheme.softIndigo
        case .downloadsInstallers: return SpaceGuardTheme.warmAmber
        }
    }

    private func word(_ zh: String, _ en: String) -> String {
        isEnglish ? en : zh
    }
}
