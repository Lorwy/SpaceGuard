import AppKit
import Foundation
import Observation
import SpaceGuardCore
import SpaceGuardScanner
import SwiftUI

/// 仅后台工作线程等待；取消时即使暂停也能退出。
private final class ReclaimPause: @unchecked Sendable {
    private let condition = NSCondition()
    private var paused = false

    func set(_ value: Bool) {
        condition.lock()
        paused = value
        condition.broadcast()
        condition.unlock()
    }

    func wait() {
        condition.lock()
        while paused && !Task.isCancelled {
            _ = condition.wait(until: Date(timeIntervalSinceNow: 0.2))
        }
        condition.unlock()
    }
}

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

        var label: String {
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
    private(set) var scanResult: SpaceReclaimScanResult? { didSet { cachedSelection = nil } }
    private(set) var visitedEntries: Int = 0
    private(set) var report: SpaceReclaimRemovalReport?
    /// 当前页面展示的是否为从磁盘恢复的历史快照（仅供查看，禁止直接清理，必须先执行一次新的实时扫描获取最新证据）。
    private(set) var isRestoredHistoricalSnapshot: Bool = false

    var activeTab: SectionTab = .categorized
    var thresholdPreset: ThresholdPreset = .mb100
    var largeFileSort: LargeFileSort = .largestFirst
    var categoryFilter: ReclaimCategory? = nil
    var searchText: String = ""
    var customLargeScanRoot: URL? = nil

    var selectedReclaimIDs: Set<String> = [] { didSet { cachedSelection = nil } }
    var selectedLargeFileIDs: Set<String> = [] { didSet { cachedSelection = nil } }
    var selectedHeavyDirIDs: Set<String> = [] { didSet { cachedSelection = nil } }
    var collapsedCategories: Set<ReclaimCategory> = []

    @ObservationIgnored private var live: ReclaimIndex?
    @ObservationIgnored private var signals: VolumeRootSignals?
    @ObservationIgnored private var watching: String?
    @ObservationIgnored private var pageToken = UUID()
    private(set) var page: ReclaimIndex.Page?
    private(set) var planOffset = 0
    private(set) var planPaths: [String] = []
    private(set) var preview: ReclaimIndex.Plan?
    private(set) var indexFailure = false
    private(set) var preparing = false
    private(set) var canResume = false
    var indexed: Bool { live != nil }
    var picks: ReclaimIndex.Selection {
        .init(categories: selectedReclaimIDs, large: selectedLargeFileIDs, directories: selectedHeavyDirIDs)
    }

    let scanner: SpaceReclaimScanner
    let cleaner: SpaceReclaimCleaner

    @ObservationIgnored private let stateStore: any SpaceReclaimStateStoring
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var activeTask: Task<Void, Never>?

    init(
        scanner: SpaceReclaimScanner = SpaceReclaimScanner(),
        cleaner: SpaceReclaimCleaner = SpaceReclaimCleaner(),
        stateStore: (any SpaceReclaimStateStoring)? = nil,
        indexURL: URL? = nil
    ) {
        self.scanner = scanner
        self.cleaner = cleaner
        self.stateStore = stateStore ?? LocalStateStorageLayout.defaultSpaceReclaimStore()
        if let indexURL {
            live = ReclaimIndex(url: indexURL, scanner: scanner)
        } else if stateStore == nil, !LocalStateStorageLayout.isRunningUnderUnitTests,
                  ProcessInfo.processInfo.processName != "xctest",
                  let dir = LocalStateStorageLayout.defaultStateDirectory() {
            live = ReclaimIndex(url: dir.appendingPathComponent("reclaim-index.sqlite"), scanner: scanner)
        }
    }

    /// 尝试从本地落盘缓存恢复上次空间释放扫描结果（保留真实扫描时间与冻结直属文件清单），避免重启后被迫重扫。
    @discardableResult
    func restorePersistedStateIfAvailable() -> Bool {
        if let live, !preparing, phase == .idle, scanResult == nil, let job = try? live.job() {
            thresholdPreset = ThresholdPreset(rawValue: job.threshold) ?? .mb100
            customLargeScanRoot = job.root == VolumeScanTarget.startupData ? nil : URL(fileURLWithPath: job.root)
            if job.phase == "scan" { startIndex(live, resume: true) }
            else if job.phase == "clean" || job.phase == "confirm" { recoverPlan(live) }
            else {
                isRestoredHistoricalSnapshot = true
                phase = .ready
                refreshPage()
            }
            return true
        }
        guard phase == .idle, scanResult == nil,
              let saved = stateStore.load() else {
            return false
        }
        if let preset = ThresholdPreset(rawValue: saved.thresholdBytes) {
            thresholdPreset = preset
        }
        if let customPath = saved.customLargeScanRootPath,
           FileManager.default.fileExists(atPath: customPath) {
            customLargeScanRoot = URL(fileURLWithPath: customPath, isDirectory: true)
        } else {
            customLargeScanRoot = nil
        }
        collapsedCategories = Set(saved.collapsedCategories)
        scanResult = saved.scanResult
        visitedEntries = saved.scanResult.visitedEntries
        isRestoredHistoricalSnapshot = true
        // 历史落盘快照仅供只读展示，禁止预选或直接清理，必须先重新扫描核验最新磁盘证据
        selectedReclaimIDs.removeAll()
        selectedLargeFileIDs.removeAll()
        selectedHeavyDirIDs.removeAll()
        phase = .ready
        return true
    }

    func loadIfNeeded() {
        guard !preparing, phase == .idle, scanResult == nil else { return }
        if restorePersistedStateIfAvailable() {
            return
        }
        scan()
    }

    func toggleCategoryCollapsed(_ category: ReclaimCategory) {
        if collapsedCategories.contains(category) {
            collapsedCategories.remove(category)
        } else {
            collapsedCategories.insert(category)
        }
        persistCurrentState(synchronously: false)
    }

    func setAllCategoriesCollapsed(_ collapsed: Bool, visibleCategories: [ReclaimCategory]) {
        if collapsed {
            collapsedCategories.formUnion(visibleCategories)
        } else {
            collapsedCategories.subtract(visibleCategories)
        }
        persistCurrentState(synchronously: false)
    }

    func updateThreshold(_ preset: ThresholdPreset) {
        guard !preparing, phase != .cleaning, phase != .confirming, preset != thresholdPreset else { return }
        thresholdPreset = preset
        canResume = false
        scan()
    }

    func chooseCustomScanRoot(_ url: URL?) {
        guard !preparing, phase != .cleaning, phase != .confirming else { return }
        customLargeScanRoot = url
        canResume = false
        scan()
    }

    @ObservationIgnored private let gate = ReclaimPause()
    private(set) var isPaused = false
    private(set) var processed = 0
    private(set) var planned = 0

    func togglePause() {
        isPaused.toggle()
        gate.set(isPaused)
    }

    func stop() {
        activeTask?.cancel()
        gate.set(false)
        isPaused = false
        if phase == .scanning {
            generation = UUID()
            scanResult = nil
            canResume = indexed
            phase = .idle
        }
    }

    func scan() {
        guard phase != .cleaning, phase != .confirming, !preparing else { return }
        if let live {
            if canResume && report != nil { recoverPlan(live); return }
            startIndex(live, resume: canResume)
            return
        }
        isPaused = false
        gate.set(false)
        let token = UUID()
        generation = token
        activeTask?.cancel()
        report = nil
        visitedEntries = 0
        phase = .scanning

        var configured = self.scanner
        configured.checkpoint = { [gate] in gate.wait() }
        let threshold = thresholdPreset.rawValue
        let targetRoot = customLargeScanRoot ?? URL(fileURLWithPath: VolumeScanTarget.startupData)

        scanResult = nil
        selectedReclaimIDs.removeAll()
        selectedLargeFileIDs.removeAll()
        selectedHeavyDirIDs.removeAll()
        isRestoredHistoricalSnapshot = false
        configured.onCategoryProgress = { [weak self] count in
            Task { @MainActor [weak self] in
                guard let self, self.generation == token, self.phase == .scanning, self.scanResult == nil else { return }
                self.visitedEntries = count
            }
        }
        configured.onCategories = { [weak self] items in
            Task { @MainActor [weak self] in
                guard let self, self.generation == token, self.phase == .scanning else { return }
                self.scanResult = SpaceReclaimScanResult(
                    reclaimItems: items, largeFiles: [], heavyDirectories: [], scannedRootPath: targetRoot.path,
                    thresholdBytes: threshold, visitedEntries: 0, wasTruncated: true, scannedAt: Date()
                )
                self.visitedEntries = 0
            }
        }
        let scanner = configured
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
            self.isRestoredHistoricalSnapshot = false
            self.selectedReclaimIDs = result.defaultSelectedReclaimIDs
            self.selectedLargeFileIDs.removeAll()
            self.selectedHeavyDirIDs.removeAll()
            self.phase = .ready
            self.activeTask = nil
            self.persistCurrentState(synchronously: false)
            // 扫描完成后立即回收扫描过程产生的临时堆页，仅保留轻量结果快照
            MemoryFootprintRelief.releaseUnusedHeapPages()
        }
    }

    func setReclaimSelected(_ id: String, isSelected: Bool) {
        guard phase == .ready, !isRestoredHistoricalSnapshot else { return }
        if isSelected { selectedReclaimIDs.insert(id) }
        else { selectedReclaimIDs.remove(id) }
    }

    func setCategorySelected(_ category: ReclaimCategory, isSelected: Bool) {
        guard phase == .ready, !isRestoredHistoricalSnapshot, let result = scanResult else { return }
        if let live { selectIndexed(live, category: category, selected: isSelected); return }
        let ids = result.items(in: category).map(\.id)
        if isSelected { selectedReclaimIDs.formUnion(ids) }
        else { selectedReclaimIDs.subtract(ids) }
    }

    func selectRecommendedOnly() {
        guard phase == .ready, !isRestoredHistoricalSnapshot, let result = scanResult else { return }
        if let live { selectIndexed(live, category: nil, selected: true); return }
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
        guard phase == .ready, !isRestoredHistoricalSnapshot else { return }
        if isSelected { selectedLargeFileIDs.insert(id) }
        else { selectedLargeFileIDs.remove(id) }
    }

    func setHeavyDirSelected(_ id: String, isSelected: Bool) {
        guard phase == .ready, !isRestoredHistoricalSnapshot else { return }
        if isSelected { selectedHeavyDirIDs.insert(id) }
        else { selectedHeavyDirIDs.remove(id) }
    }

    func requestCleanConfirmation() {
        if let live, phase == .ready, !isRestoredHistoricalSnapshot, !preparing {
            recoverPlan(live, selection: picks)
            return
        }
        guard phase == .ready, !isRestoredHistoricalSnapshot, totalSelectedCount > 0 else { return }
        phase = .confirming
    }

    func cancelConfirmation() {
        guard phase == .confirming else { return }
        if let live {
            do { try live.discardPlan() } catch { indexFailure = true; return }
            preview = nil
            if scanResult == nil { startIndex(live); return }
        }
        phase = .ready
    }

    func confirmCleanSelected() {
        guard phase == .confirming, !isRestoredHistoricalSnapshot else {
            if phase == .confirming { phase = .ready }
            return
        }
        if let live, let preview {
            cleanIndex(live, preview)
            return
        }
        let selection = deduplicatedSelection
        guard selection.effectiveItemCount > 0 else {
            phase = .ready
            return
        }

        let token = UUID()
        generation = token
        phase = .cleaning
        processed = 0
        planned = selection.plannedFilePathCount
        isPaused = false
        gate.set(false)
        var configured = self.cleaner
        configured.checkpoint = { [gate] in gate.wait() }
        configured.progress = { [weak self] count in
            Task { @MainActor [weak self] in
                guard let self, self.generation == token, self.phase == .cleaning else { return }
                self.processed = max(self.processed, count)
            }
        }
        let cleaner = configured

        activeTask = Task { [weak self] in
            let worker = Task.detached(priority: .userInitiated) {
                cleaner.remove(
                    reclaimItems: selection.reclaimItems,
                    largeFiles: selection.largeFiles,
                    heavyDirectories: selection.heavyDirectories
                )
            }
            let executionReport = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }
            guard let self, self.generation == token else { return }
            self.applyCleanupReport(executionReport)
            self.phase = .finished
            self.activeTask = nil
            self.persistCurrentState(synchronously: false)
            MemoryFootprintRelief.releaseUnusedHeapPages()
        }
    }

    /// 供单元测试注入当前扫描快照以直接验证报表同步（非历史只读状态）。
    func setLiveScanResultForTesting(_ result: SpaceReclaimScanResult) {
        scanResult = result
        visitedEntries = result.visitedEntries
        isRestoredHistoricalSnapshot = false
        phase = .ready
    }

    /// 按本次真实移入废纸篓的「规范化路径 + 物理 FileIdentity」复合记录同步全部列表（含未选中但存在路径重叠的条目）：
    /// - 绝不仅凭同路径 `id` 成功就跨视图隐藏其他条目（例如大目录视图只移走直属文件时，同路径分类视图中未移走的子目录文件必须保留）；
    /// - 绝不因硬链接共享同一 `FileIdentity` 而隐藏另一未移动路径。
    func applyCleanupReport(_ executionReport: SpaceReclaimRemovalReport) {
        report = executionReport
        let denylist = cleaner.denylist
        let moved = executionReport.removalLookup(denylist: denylist)

        if let current = scanResult {
            let updatedReclaimItems: [ReclaimCandidateItem] = current.reclaimItems.compactMap { item in
                if !item.isDirectory {
                    if moved(item.path, item.identity) {
                        return nil
                    }
                    return item
                }
                guard let frozen = item.frozenEntries, !frozen.isEmpty else {
                    return item
                }
                let remainingFrozen = frozen.filter { entry in
                    !moved(entry.path, entry.identity)
                }
                if remainingFrozen.count == frozen.count {
                    return item
                }
                if remainingFrozen.isEmpty && item.isMeasurementComplete {
                    return nil
                }
                let remainingBytes = remainingFrozen.reduce(Int64(0)) { sum, entry in
                    let (next, overflow) = sum.addingReportingOverflow(entry.allocatedBytes)
                    return overflow ? Int64.max : next
                }
                return ReclaimCandidateItem(
                    id: item.id,
                    category: item.category,
                    safety: item.safety,
                    displayName: item.displayName,
                    displayNameMessage: item.displayNameMessage,
                    path: item.path,
                    reason: item.reason,
                    reasonMessage: item.reasonMessage,
                    identity: item.identity,
                    isDirectory: item.isDirectory,
                    allocatedBytes: remainingBytes,
                    logicalBytes: item.logicalBytes,
                    modifiedAt: item.modifiedAt,
                    modifiedStamp: item.modifiedStamp,
                    frozenEntries: remainingFrozen,
                    isMeasurementComplete: item.isMeasurementComplete,
                    measurementStopReason: item.measurementStopReason
                )
            }

            let updatedLargeFiles = current.largeFiles.filter { file in
                !moved(file.path, file.identity)
            }

            let updatedHeavyDirs: [FileHeavyDirectoryItem] = current.heavyDirectories.compactMap { dir in
                guard !dir.directFiles.isEmpty else { return dir }
                let remainingDirect = dir.directFiles.filter { entry in
                    !moved(entry.path, entry.identity)
                }
                if remainingDirect.count == dir.directFiles.count {
                    return dir
                }
                if remainingDirect.isEmpty && !dir.directFilesTruncated {
                    return nil
                }
                let remainingBytes = remainingDirect.reduce(Int64(0)) { sum, entry in
                    let (next, overflow) = sum.addingReportingOverflow(entry.allocatedBytes)
                    return overflow ? Int64.max : next
                }
                let removedBytes = max(0, dir.frozenDirectFileBytes - remainingBytes)
                return FileHeavyDirectoryItem(
                    id: dir.id,
                    name: dir.name,
                    path: dir.path,
                    identity: dir.identity,
                    directFileBytes: remainingBytes,
                    directFileCount: remainingDirect.count,
                    subdirectoryCount: dir.subdirectoryCount,
                    totalSubtreeBytes: max(remainingBytes, dir.totalSubtreeBytes - removedBytes),
                    directFileRatio: dir.directFileRatio,
                    modifiedAt: dir.modifiedAt,
                    directFiles: remainingDirect,
                    directFilesTruncated: dir.directFilesTruncated
                )
            }

            let remainingReclaimIDs = Set(updatedReclaimItems.map(\.id))
            let remainingLargeIDs = Set(updatedLargeFiles.map(\.id))
            let remainingHeavyIDs = Set(updatedHeavyDirs.map(\.id))
            selectedReclaimIDs = selectedReclaimIDs.intersection(remainingReclaimIDs)
            selectedLargeFileIDs = selectedLargeFileIDs.intersection(remainingLargeIDs)
            selectedHeavyDirIDs = selectedHeavyDirIDs.intersection(remainingHeavyIDs)

            scanResult = SpaceReclaimScanResult(
                reclaimItems: updatedReclaimItems,
                largeFiles: updatedLargeFiles,
                heavyDirectories: updatedHeavyDirs,
                scannedRootPath: current.scannedRootPath,
                thresholdBytes: current.thresholdBytes,
                visitedEntries: current.visitedEntries,
                wasTruncated: current.wasTruncated,
                skippedDirectoryCount: current.skippedDirectoryCount,
                scannedAt: current.scannedAt
            )
        } else {
            let completelySucceededIDs = Set(executionReport.results.filter(\.succeeded).map(\.id))
            selectedReclaimIDs.subtract(completelySucceededIDs)
            selectedLargeFileIDs.subtract(completelySucceededIDs)
            selectedHeavyDirIDs.subtract(completelySucceededIDs)
        }
    }

    /// 应用退出前同步刷新空间释放快照，确保最新清理结果与折叠偏好不丢失。
    func flushPersistenceForTermination() {
        persistCurrentState(synchronously: true)
    }

    private func persistCurrentState(synchronously: Bool) {
        guard live == nil, phase != .scanning, let result = scanResult else { return }
        let payload = PersistedSpaceReclaimState(
            thresholdBytes: thresholdPreset.rawValue,
            customLargeScanRootPath: customLargeScanRoot?.path,
            collapsedCategories: Array(collapsedCategories),
            scanResult: result
        )
        if synchronously {
            stateStore.saveSynchronously(payload)
        } else {
            stateStore.saveAsync(payload)
        }
    }

    func dismissReport() {
        report = nil
        if let live {
            if canResume { recoverPlan(live) } else { startIndex(live) }
            return
        }
        phase = .ready
    }

    func cancelTasks() {
        generation = UUID()
        activeTask?.cancel()
        activeTask = nil
    }

    // MARK: - 可恢复扫描、按页查询与冻结清单

    private func startIndex(_ live: ReclaimIndex, resume: Bool = false) {
        let token = UUID()
        generation = token
        activeTask?.cancel()
        pageToken = UUID()
        isPaused = false
        gate.set(false)
        indexFailure = false
        canResume = false
        page = nil
        preview = nil
        report = nil
        scanResult = nil
        isRestoredHistoricalSnapshot = false
        visitedEntries = 0
        selectedReclaimIDs = []
        selectedLargeFileIDs = []
        selectedHeavyDirIDs = []
        phase = .scanning
        let requested = customLargeScanRoot?.path ?? VolumeScanTarget.startupData
        let root = requested == "/" ? VolumeScanTarget.startupData : requested
        let threshold = thresholdPreset.rawValue
        var mode: ReclaimIndex.Refresh = .full
        if resume {
            mode = .resume
        } else if watching == root, let dirty = signals?.changesForReclaim() {
            mode = .changes(dirty)
        }
        if case .full = mode {
            signals?.stop()
            signals = nil
            watching = nil
            if let target = try? VolumeScanTarget.select(URL(fileURLWithPath: root)),
               let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
                signals = try? VolumeRootSignals(target: target, support: support, maxDepth: 64)
                watching = root
            }
        }
        var configured = scanner
        configured.checkpoint = { [gate] in gate.wait() }
        let work = ReclaimIndex(url: live.url, scanner: configured)
        let refresh = mode
        activeTask = Task { [weak self] in
            let worker = Task.detached(priority: .utility) { [weak self] in
                try work.scan(root: root, threshold: threshold, mode: refresh, progress: { [weak self] count in
                    Task { @MainActor [weak self] in
                        guard let self, self.generation == token, self.phase == .scanning else { return }
                        self.visitedEntries = max(self.visitedEntries, count)
                    }
                }, categoriesReady: { [weak self] result in
                    Task { @MainActor [weak self] in
                        guard let self, self.generation == token, self.phase == .scanning else { return }
                        self.page = result
                        self.scanResult = result.result
                    }
                })
            }
            let outcome = await withTaskCancellationHandler { await worker.result } onCancel: { worker.cancel() }
            guard let self, generation == token else { return }
            activeTask = nil
            if case .failure = outcome {
                indexFailure = true
                canResume = (try? live.job()?.phase) == "scan"
                signals?.stop()
                signals = nil
                phase = .idle
                return
            }
            phase = .ready
            refreshPage()
        }
    }

    func refreshPage(_ offset: Int = 0) {
        guard let live, phase == .ready, !preparing else { return }
        let token = UUID()
        pageToken = token
        let tab = activeTab == .categorized ? 0 : activeTab == .largeFiles ? 1 : 2
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let oldest = largeFileSort == .oldestFirst
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(80))
            guard self?.pageToken == token else { return }
            let outcome = await Task.detached {
                try live.page(tab: tab, offset: offset, search: query, oldest: oldest)
            }.result
            guard let self, pageToken == token, phase == .ready else { return }
            switch outcome {
            case .success(let value):
                page = value
                scanResult = value.result
                visitedEntries = value.result.visitedEntries
            case .failure: indexFailure = true
            }
        }
    }

    private func selectIndexed(_ live: ReclaimIndex, category: ReclaimCategory?, selected: Bool) {
        guard !preparing else { return }
        preparing = true
        Task {
            defer { preparing = false }
            do {
                let ids = try await Task.detached { try live.categoryIDs(category) }.value
                guard phase == .ready else { return }
                if category == nil { clearAllSelection() }
                if selected { selectedReclaimIDs.formUnion(ids) }
                else { selectedReclaimIDs.subtract(ids) }
            } catch { indexFailure = true }
        }
    }

    func showPlanPage(_ offset: Int) {
        guard let live, let preview, phase == .confirming, !preparing, offset >= 0, offset < preview.count else { return }
        preparing = true
        Task {
            defer { preparing = false }
            do {
                let paths = try await Task.detached { try live.pendingPaths(offset: offset) }.value
                guard phase == .confirming else { return }
                planPaths = paths
                planOffset = offset
            } catch { indexFailure = true }
        }
    }

    private func recoverPlan(_ live: ReclaimIndex, selection: ReclaimIndex.Selection? = nil) {
        guard !preparing else { return }
        preparing = true
        canResume = false
        report = nil
        let token = generation
        Task { [weak self] in
            let result = await Task.detached {
                if let selection { return try live.freeze(selection) }
                return try live.pending()
            }.result
            guard let self, generation == token else { return }
            preparing = false
            guard case .success(let plan) = result, plan.count > 0 else {
                indexFailure = true
                phase = scanResult == nil ? .idle : .ready
                return
            }
            planPaths = plan.paths
            planOffset = 0
            preview = plan
            isRestoredHistoricalSnapshot = false
            phase = .confirming
        }
    }

    private func cleanIndex(_ live: ReclaimIndex, _ plan: ReclaimIndex.Plan) {
        let token = UUID()
        generation = token
        indexFailure = false
        phase = .cleaning
        planned = plan.count
        processed = 0
        isPaused = false
        gate.set(false)
        var configured = cleaner
        configured.checkpoint = { [gate] in gate.wait() }
        let executor = configured
        activeTask = Task { [weak self] in
            let worker = Task.detached(priority: .userInitiated) { [weak self] in
                try live.clean(using: executor) { [weak self] count in
                    Task { @MainActor [weak self] in
                        guard let self, self.generation == token, self.phase == .cleaning else { return }
                        self.processed = max(self.processed, count)
                    }
                }
            }
            let result = await withTaskCancellationHandler { await worker.result } onCancel: { worker.cancel() }
            guard let self, generation == token else { return }
            activeTask = nil
            switch result {
            case .success(let value):
                report = value
                canResume = (try? live.job()?.phase) == "clean"
                phase = .finished
            case .failure:
                indexFailure = true
                recoverPlan(live)
            }
        }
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

    // 同一选择的页脚、确认弹窗和执行入口复用预览，避免视图重绘反复遍历超大清单。
    @ObservationIgnored private var cachedSelection: SpaceReclaimDeduplicatedSelection?

    var deduplicatedSelection: SpaceReclaimDeduplicatedSelection {
        _ = (scanResult, selectedReclaimIDs, selectedLargeFileIDs, selectedHeavyDirIDs)
        if let cachedSelection { return cachedSelection }
        let selection = cleaner.deduplicatedSelection(
            reclaimItems: selectedReclaimItems,
            largeFiles: selectedLargeFiles,
            heavyDirectories: selectedHeavyDirectories
        )
        cachedSelection = selection
        return selection
    }

    var totalSelectedCount: Int {
        deduplicatedSelection.effectiveItemCount
    }

    var estimatedSelectedBytes: Int64 {
        deduplicatedSelection.estimatedTrashBytes
    }

    func filteredReclaimCategories(using localization: LocalizationController) -> [(category: ReclaimCategory, items: [ReclaimCandidateItem])] {
        guard let result = scanResult else { return [] }
        let query = indexed ? "" : searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let categories = categoryFilter.map { [$0] } ?? ReclaimCategory.allCases
        return categories.compactMap { cat in
            let list = result.items(in: cat).filter { item in
                guard !query.isEmpty else { return true }
                return localization.resolve(item.displayNameMessage).lowercased().contains(query)
                    || item.displayName.lowercased().contains(query)
                    || item.path.lowercased().contains(query)
                    || localization.resolve(item.reasonMessage).lowercased().contains(query)
            }
            return list.isEmpty ? nil : (cat, list)
        }
    }

    var filteredLargeFiles: [LargeFileItem] {
        guard let list = scanResult?.largeFiles else { return [] }
        let query = indexed ? "" : searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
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
        let query = indexed ? "" : searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return list.filter { dir in
            guard !query.isEmpty else { return true }
            return dir.name.lowercased().contains(query) || dir.path.lowercased().contains(query)
        }
    }
}

/// SpaceGuard 1.0「空间释放」主页面：
/// 梳理历史存量中的分类缓存/构建产物、单一大文件与直属文件密集大目录，勾选即可安全移入废纸篓释放空间。
struct SpaceReclaimPage: View {
    @Bindable var controller: SpaceReclaimController
    let localization: LocalizationController
    @State private var folderPanel: NSOpenPanel?

    init(
        controller: SpaceReclaimController = SpaceReclaimController(),
        localization: LocalizationController
    ) {
        self.controller = controller
        self.localization = localization
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            headerBar
            summaryTiles.disabled(controller.preparing || controller.phase == .confirming)
            controlsBar
                .disabled(controller.preparing || controller.phase == .confirming || controller.phase == .finished)
            if controller.preparing { ProgressView().controlSize(.small) }
            if controller.indexFailure {
                Text(localization.text("reclaim.index.error")).foregroundStyle(.orange)
            }
            if let page = controller.page, page.matches > ReclaimIndex.pageSize, controller.phase == .ready {
                pagination(page.offset, page.matches) { controller.refreshPage($0) }
            }

            if (controller.phase == .ready || controller.phase == .confirming),
               controller.isRestoredHistoricalSnapshot {
                FreshCard(padding: 11, cornerRadius: 12, tint: SpaceGuardTheme.warmAmber) {
                    HStack(spacing: 10) {
                        Image(systemName: "clock.arrow.circlepath")
                            .foregroundStyle(SpaceGuardTheme.warmAmber)
                        Text(localization.text("reclaim.banner.historical_readonly"))
                            .font(.caption)
                        Spacer()
                        Button {
                            controller.scan()
                        } label: {
                            Label(localization.text("reclaim.action.rescan"), systemImage: "arrow.clockwise")
                        }
                        .buttonStyle(.fresh(.primary, size: .compact))
                    }
                }
            }

            if (controller.phase == .ready || controller.phase == .confirming),
               let result = controller.scanResult,
               result.hasCoverageNotice {
                coverageNoticeBanner(for: result)
            }

            if let plan = controller.preview, controller.phase == .confirming {
                Text(localization.text("reclaim.index.scope", "\(plan.count)", "\(plan.processed)"))
                if plan.count > ReclaimIndex.pageSize {
                    pagination(controller.planOffset, plan.count) { controller.showPlanPage($0) }
                }
                ScrollView {
                    LazyVStack(alignment: .leading) {
                        ForEach(controller.planPaths, id: \.self) { path in
                            Text(verbatim: path).font(.caption.monospaced()).textSelection(.enabled)
                        }
                    }
                }.id(controller.planOffset)
            } else if controller.phase == .finished, let report = controller.report {
                cleanupReportView(report)
            } else if controller.isRestoredHistoricalSnapshot && controller.phase == .ready {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(localization.text("reclaim.footer.historical_rescan_required"))
                            .font(.system(.callout, design: .rounded, weight: .semibold))
                        Text(localization.text("reclaim.banner.historical_readonly"))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button {
                        controller.scan()
                    } label: {
                        Label(localization.text("reclaim.action.rescan"), systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(.fresh(.primary, size: .regular))
                }
            } else {
                contentBody.disabled(controller.preparing)
            }

            if controller.phase == .ready || controller.phase == .confirming,
               controller.scanResult != nil || controller.preview != nil {
                pinnedFooterBar.disabled(controller.preparing)
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onChange(of: controller.activeTab) { controller.refreshPage() }
        .onChange(of: controller.largeFileSort) { controller.refreshPage() }
        .onChange(of: controller.searchText) { controller.refreshPage() }
        .onAppear {
            controller.loadIfNeeded()
        }
        .onDisappear {
            // 离开页面时允许正在进行的扫描在后台自然跑完（切回来无需重扫），扫描结束后会自动回收扫描临时资源；
            // 此处仅关闭未完成的选目录面板，并在非扫描/清理阶段顺手释放空闲堆页。
            let active = folderPanel
            folderPanel = nil
            active?.cancel(nil)
            if controller.phase != .scanning && controller.phase != .cleaning {
                MemoryFootprintRelief.releaseUnusedHeapPages()
            }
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
                    Text(localization.text("reclaim.title"))
                        .font(.system(.title2, design: .rounded, weight: .bold))
                    if let result = controller.scanResult {
                        FreshPillBadge(
                            title: localization.text("reclaim.pill.reclaimable", ByteFormatters.formatBytes(controller.page?.bytes[0] ?? result.totalReclaimableBytes)),
                            color: SpaceGuardTheme.brandTeal
                        )
                        FreshPillBadge(
                            title: localization.text("reclaim.pill.last_scanned", formattedScanTime(result.scannedAt)),
                            color: .secondary,
                            systemImage: "clock"
                        )
                    }
                }
                Text(localization.text("reclaim.subtitle"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                controller.scan()
            } label: {
                Label(localization.text("reclaim.action.rescan"), systemImage: "arrow.clockwise")
            }
            .buttonStyle(.fresh(.primary, size: .regular))
            .disabled(controller.phase == .scanning || controller.phase == .cleaning || controller.phase == .confirming || controller.preparing || controller.canResume && controller.phase == .finished)
        }
    }

    private func formattedScanTime(_ date: Date) -> String {
        if Calendar.current.isDateInToday(date) {
            return date.formatted(date: .omitted, time: .standard)
        }
        return date.formatted(date: .abbreviated, time: .shortened)
    }

    private var summaryTiles: some View {
        let result = controller.scanResult
        return HStack(spacing: 10) {
            selectableSummaryTile(
                tab: .categorized,
                title: localization.text("reclaim.tile.categorized"),
                subtitle: localization.text("reclaim.tile.categorized_desc"),
                value: result.map { ByteFormatters.formatBytes(controller.page?.bytes[0] ?? $0.totalReclaimableBytes) } ?? "—",
                detail: result.map { localization.text("reclaim.tile.items_count", "\(controller.page?.counts[0] ?? $0.reclaimItems.count)") } ?? "",
                accent: SpaceGuardTheme.brandTeal,
                symbol: "hammer.fill"
            )
            selectableSummaryTile(
                tab: .largeFiles,
                title: localization.text("reclaim.tile.large_files", controller.thresholdPreset.label),
                subtitle: localization.text("reclaim.tile.large_files_desc"),
                value: result.map { ByteFormatters.formatBytes(controller.page?.bytes[1] ?? $0.totalLargeFilesBytes) } ?? "—",
                detail: result.map { localization.text("reclaim.tile.files_count", "\(controller.page?.counts[1] ?? $0.largeFiles.count)") } ?? "",
                accent: SpaceGuardTheme.warmAmber,
                symbol: "doc.fill"
            )
            selectableSummaryTile(
                tab: .heavyDirectories,
                title: localization.text("reclaim.tile.heavy_dirs"),
                subtitle: localization.text("reclaim.tile.heavy_dirs_desc"),
                value: result.map { ByteFormatters.formatBytes(controller.page?.bytes[2] ?? $0.totalHeavyDirectoriesBytes) } ?? "—",
                detail: result.map { localization.text("reclaim.tile.dirs_count", "\(controller.page?.counts[2] ?? $0.heavyDirectories.count)") } ?? "",
                accent: SpaceGuardTheme.brandSky,
                symbol: "folder.fill.badge.gearshape"
            )
        }
    }

    private func selectableSummaryTile(
        tab: SpaceReclaimController.SectionTab,
        title: String,
        subtitle: String,
        value: String,
        detail: String,
        accent: Color,
        symbol: String
    ) -> some View {
        let isSelected = controller.activeTab == tab
        return Button {
            controller.activeTab = tab
        } label: {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Image(systemName: symbol)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(accent)
                    Text(verbatim: title)
                        .font(.callout.weight(isSelected ? .semibold : .medium))
                        .foregroundStyle(isSelected ? .primary : .secondary)
                        .lineLimit(1)
                    Spacer()
                    if !detail.isEmpty {
                        FreshPillBadge(title: detail, color: isSelected ? accent : .secondary)
                    }
                }
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(verbatim: value)
                        .font(.system(.title3, design: .rounded, weight: .bold))
                        .monospacedDigit()
                        .foregroundStyle(isSelected ? accent : .primary)
                    Spacer(minLength: 4)
                    Text(verbatim: subtitle)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            .padding(.horizontal, 13)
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
                        lineWidth: isSelected ? 1.3 : 1
                    )
            )
            .overlay(alignment: .bottom) {
                if isSelected {
                    Capsule()
                        .fill(accent)
                        .frame(width: 44, height: 3)
                        .padding(.bottom, 3)
                }
            }
        }
        .buttonStyle(.plain)
    }

    // MARK: - 筛选与控制栏

    private var controlsBar: some View {
        let visibleCategories = controller.filteredReclaimCategories(using: localization).map(\.category)
        let allCollapsed = !visibleCategories.isEmpty && visibleCategories.allSatisfy { controller.collapsedCategories.contains($0) }

        return FreshCard(padding: 10, cornerRadius: 12) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextField(localization.text("reclaim.search.placeholder"), text: $controller.searchText)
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
                    .frame(minWidth: 220, maxWidth: 360)

                    Spacer()

                    if controller.activeTab == .categorized {
                        if !visibleCategories.isEmpty && controller.searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            Button {
                                withAnimation(.easeInOut(duration: 0.18)) {
                                    controller.setAllCategoriesCollapsed(!allCollapsed, visibleCategories: visibleCategories)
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
                            Button(localization.text("reclaim.action.select_recommended")) {
                                controller.selectRecommendedOnly()
                            }
                            .buttonStyle(.fresh(.secondary, size: .compact))

                            Button(localization.text("reclaim.action.clear_selection")) {
                                controller.clearAllSelection()
                            }
                            .buttonStyle(.fresh(.secondary, size: .compact))
                        }
                    } else if controller.isRestoredHistoricalSnapshot && controller.phase == .ready {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(localization.text("reclaim.footer.historical_rescan_required"))
                            .font(.system(.callout, design: .rounded, weight: .semibold))
                        Text(localization.text("reclaim.banner.historical_readonly"))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button {
                        controller.scan()
                    } label: {
                        Label(localization.text("reclaim.action.rescan"), systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(.fresh(.primary, size: .regular))
                }
            } else {
                        Picker("", selection: Binding(
                            get: { controller.thresholdPreset },
                            set: { controller.updateThreshold($0) }
                        )) {
                            ForEach(SpaceReclaimController.ThresholdPreset.allCases) { preset in
                                Text(preset.label).tag(preset)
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
                        Text(localization.text("reclaim.scope.label", controller.customLargeScanRoot?.path ?? VolumeScanTarget.startupData))
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                        if controller.activeTab == .largeFiles {
                            Picker("", selection: $controller.largeFileSort) {
                                Text(localization.text("reclaim.sort.largest")).tag(SpaceReclaimController.LargeFileSort.largestFirst)
                                Text(localization.text("reclaim.sort.oldest")).tag(SpaceReclaimController.LargeFileSort.oldestFirst)
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            .frame(maxWidth: 160)
                        }
                        Button(localization.text("reclaim.action.choose_folder")) {
                            presentFolderPicker()
                        }
                        .buttonStyle(.fresh(.secondary, size: .mini))
                        .disabled(controller.phase == .scanning || controller.phase == .cleaning)

                        if controller.customLargeScanRoot != nil && controller.phase == .ready {
                            Button(localization.text("reclaim.action.reset_home")) {
                                controller.chooseCustomScanRoot(nil)
                            }
                            .buttonStyle(.fresh(.secondary, size: .mini))
                        }
                    }
                }
            }
        }
    }

    private func coverageNoticeBanner(for result: SpaceReclaimScanResult) -> some View {
        var segments: [String] = []
        if result.wasTruncated {
            segments.append(localization.text("reclaim.coverage.truncated"))
        }
        if result.skippedDirectoryCount > 0 {
            segments.append(localization.text("reclaim.coverage.skipped_dirs", "\(result.skippedDirectoryCount)"))
        }
        if result.hasTruncatedHeavyDirectories || result.hasIncompleteCategoryMeasurements {
            segments.append(localization.text("reclaim.coverage.heavy_dirs_capped"))
        }
        // 仅当存在权限受限目录时使用琥珀色提醒；纯性能/安全分批保护使用柔和信息提示，避免让用户误以为发生异常。
        let hasPermissionGap = result.skippedDirectoryCount > 0
        let accentColor = hasPermissionGap ? SpaceGuardTheme.warmAmber : SpaceGuardTheme.brandTeal
        let iconName = hasPermissionGap ? "exclamationmark.triangle.fill" : "info.circle.fill"
        return FreshCard(padding: 9, cornerRadius: 11, tint: accentColor) {
            HStack(spacing: 8) {
                Image(systemName: iconName)
                    .font(.caption)
                    .foregroundStyle(accentColor)
                Text(verbatim: segments.joined(separator: " · "))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
        }
    }

    // MARK: - 内容主体

    @ViewBuilder
    private var taskButtons: some View {
        Button(localization.text(controller.isPaused ? "reclaim.resume" : "radar.action.pause")) {
            controller.togglePause()
        }
        Button(localization.text("common.cancel")) { controller.stop() }
    }

    @ViewBuilder
    private func pagination(_ offset: Int, _ count: Int, turn: @escaping (Int) -> Void) -> some View {
        HStack {
            Button { turn(offset - ReclaimIndex.pageSize) } label: { Image(systemName: "chevron.left") }
                .disabled(offset == 0)
            Text(verbatim: "\(offset + 1)–\(min(offset + ReclaimIndex.pageSize, count)) / \(count)")
                .monospacedDigit()
            Button { turn(offset + ReclaimIndex.pageSize) } label: { Image(systemName: "chevron.right") }
                .disabled(offset + ReclaimIndex.pageSize >= count)
        }
    }

    @ViewBuilder
    private var contentBody: some View {
        switch controller.phase {
        case .idle:
            Button(localization.text(controller.canResume ? "reclaim.resume" : "reclaim.action.rescan")) { controller.scan() }
        case .scanning:
            FreshCard(padding: 24, cornerRadius: 14) {
                HStack(spacing: 12) {
                    ProgressView().controlSize(.small)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(localization.text("reclaim.progress.scanning_title"))
                            .font(.callout.weight(.medium))
                        Text(localization.text("reclaim.progress.scanning_subtitle", "\(controller.visitedEntries)"))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    taskButtons
                }
            }
            if controller.activeTab == .categorized, let items = controller.scanResult?.reclaimItems, !items.isEmpty {
                categorizedListView
                    .disabled(true)
            } else {
                Spacer()
            }

        case .cleaning:
            FreshCard(padding: 24, cornerRadius: 14) {
                HStack(spacing: 12) {
                    ProgressView().controlSize(.small)
                    Text(verbatim: "\(controller.processed) / \(controller.planned)")
                        .monospacedDigit()
                    Text(localization.text("reclaim.progress.cleaning"))
                        .font(.callout.weight(.medium))
                    Spacer()
                    taskButtons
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
        let grouped = controller.filteredReclaimCategories(using: localization)
        if grouped.isEmpty {
            emptyStateCard(
                symbol: "checkmark.seal.fill",
                color: SpaceGuardTheme.healthyGreen,
                title: localization.text("reclaim.empty.categorized_title"),
                subtitle: localization.text("reclaim.empty.categorized_subtitle")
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
        let selectedCount = items.filter { controller.selectedReclaimIDs.contains($0.id) }.count
        let allChecked = !items.isEmpty && selectedCount == items.count
        let isSearching = !controller.searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let isExpanded = isSearching || !controller.collapsedCategories.contains(category)
        let totalBytes = items.reduce(Int64(0)) { partial, item in
            let (next, overflow) = partial.addingReportingOverflow(item.allocatedBytes)
            return overflow ? Int64.max : next
        }
        return FreshCard(padding: 14, cornerRadius: 13) {
            VStack(alignment: .leading, spacing: isExpanded ? 10 : 0) {
                HStack(spacing: 9) {
                    Button {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            controller.toggleCategoryCollapsed(category)
                        }
                    } label: {
                        HStack(spacing: 9) {
                            Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .frame(width: 14)
                            FreshIconBadge(
                                systemName: categoryIcon(category),
                                color: categoryColor(category),
                                size: 30,
                                iconSize: 14
                            )
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(localization.text(category.titleKey))
                                        .font(.callout.weight(.semibold))
                                        .foregroundStyle(.primary)
                                    FreshPillBadge(
                                        title: "\(items.count)",
                                        color: categoryColor(category)
                                    )
                                    if selectedCount > 0 {
                                        FreshPillBadge(
                                            title: localization.text("common.selected_ratio", "\(selectedCount)", "\(items.count)"),
                                            color: SpaceGuardTheme.brandTeal
                                        )
                                    }
                                }
                                Text(localization.text("reclaim.category.total", ByteFormatters.formatBytes(totalBytes)))
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 8)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    if controller.phase == .ready {
                        Button(localization.text(allChecked ? "reclaim.action.uncheck_category" : "reclaim.action.check_category")) {
                            controller.setCategorySelected(category, isSelected: !allChecked)
                        }
                        .buttonStyle(.fresh(.subtle(SpaceGuardTheme.brandTeal), size: .mini))
                    }
                }

                if isExpanded {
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
                                    Text(verbatim: localization.resolve(item.displayNameMessage))
                                        .font(.callout.weight(.medium))
                                        .lineLimit(1)
                                    FreshPillBadge(
                                        title: localization.text(item.safety == .safeRecommended ? "reclaim.safety.safe" : "reclaim.safety.review"),
                                        color: item.safety == .safeRecommended
                                            ? SpaceGuardTheme.healthyGreen
                                            : SpaceGuardTheme.warmAmber
                                    )
                                    Spacer()
                                    Text(verbatim: (item.isMeasurementComplete ? "" : "≥ ") + ByteFormatters.formatBytes(item.allocatedBytes))
                                        .font(.caption.monospacedDigit().weight(.semibold))
                                        .foregroundStyle(.primary)
                                }
                                Text(verbatim: item.path)
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .help(item.path)
                                Text(verbatim: localization.resolve(item.reasonMessage))
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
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
                        if item.id != items.last?.id {
                            Divider().opacity(0.28)
                        }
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
                title: localization.text("reclaim.empty.large_files_title"),
                subtitle: localization.text("reclaim.empty.large_files_subtitle")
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
                                    Text(localization.text("common.modified_at", mod.formatted(date: .abbreviated, time: .omitted)))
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
                        .buttonStyle(.fresh(.subtle(), size: .mini))
                        .help(localization.text("common.reveal_in_finder"))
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
                title: localization.text("reclaim.empty.heavy_dirs_title"),
                subtitle: localization.text("reclaim.empty.heavy_dirs_subtitle")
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
                            Text(localization.text("reclaim.heavy_dirs.info_banner"))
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
        let ratioPct = Int((dir.directFileRatio * 100).rounded())
        let displayBytes = dir.directFiles.isEmpty ? dir.directFileBytes : dir.frozenDirectFileBytes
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
                            title: localization.text("reclaim.heavy_dirs.direct_pill", "\(dir.directFileCount)", "\(ratioPct)"),
                            color: SpaceGuardTheme.brandSky
                        )
                        FreshPillBadge(
                            title: localization.text("reclaim.heavy_dirs.mode_direct"),
                            color: SpaceGuardTheme.softIndigo
                        )
                        if dir.directFilesTruncated {
                            FreshPillBadge(
                                title: localization.text("reclaim.heavy_dirs.truncated_pill", "\(dir.directFiles.count)"),
                                color: SpaceGuardTheme.warmAmber
                            )
                        }
                        Spacer()
                        Text(verbatim: ByteFormatters.formatBytes(displayBytes))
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
                        Text(localization.text("reclaim.heavy_dirs.folder_total", ByteFormatters.formatBytes(dir.totalSubtreeBytes)))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.tertiary)
                        if dir.subdirectoryCount > 0 {
                            Text(localization.text("reclaim.heavy_dirs.subfolders_preserved", "\(dir.subdirectoryCount)"))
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
                .buttonStyle(.fresh(.subtle(), size: .mini))
                .help(localization.text("common.reveal_in_finder"))
            }
        }
    }

    // MARK: - 底部确认与清理报告

    private var pinnedFooterBar: some View {
        let selection = controller.indexed ? nil : controller.deduplicatedSelection
        let count = controller.preview?.count ?? selection?.effectiveItemCount ?? controller.picks.count
        let bytes = controller.preview?.bytes ?? selection?.estimatedTrashBytes ?? 0
        return FreshCard(
            padding: 13,
            cornerRadius: 14,
            tint: controller.phase == .confirming ? SpaceGuardTheme.alertCoral : nil
        ) {
            if controller.phase == .confirming {
                VStack(alignment: .leading, spacing: 10) {
                    Text(localization.text("reclaim.confirm.title", "\(count)"))
                        .font(.headline)
                    Text(localization.text("reclaim.confirm.body", ByteFormatters.formatBytes(bytes)))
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
            } else if controller.isRestoredHistoricalSnapshot && controller.phase == .ready {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(localization.text("reclaim.footer.historical_rescan_required"))
                            .font(.system(.callout, design: .rounded, weight: .semibold))
                        Text(localization.text("reclaim.banner.historical_readonly"))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button {
                        controller.scan()
                    } label: {
                        Label(localization.text("reclaim.action.rescan"), systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(.fresh(.primary, size: .regular))
                }
            } else {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(controller.indexed ? localization.text("reclaim.index.selected", "\(count)") : localization.text("reclaim.footer.selected_summary", "\(count)", ByteFormatters.formatBytes(bytes)))
                            .font(.system(.callout, design: .rounded, weight: .semibold))
                            .monospacedDigit()
                        if let selection, selection.omittedDuplicateCount > 0 {
                            Text(localization.text("reclaim.footer.dedup_notice", "\(selection.omittedDuplicateCount)"))
                                .font(.caption2)
                                .foregroundStyle(SpaceGuardTheme.brandTeal)
                        } else if controller.isRestoredHistoricalSnapshot && controller.phase == .ready {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(localization.text("reclaim.footer.historical_rescan_required"))
                            .font(.system(.callout, design: .rounded, weight: .semibold))
                        Text(localization.text("reclaim.banner.historical_readonly"))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button {
                        controller.scan()
                    } label: {
                        Label(localization.text("reclaim.action.rescan"), systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(.fresh(.primary, size: .regular))
                }
            } else {
                            Text(localization.text("reclaim.footer.selection_hint"))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    Button(role: .destructive) {
                        controller.requestCleanConfirmation()
                    } label: {
                        Label(localization.text("common.move_to_trash"), systemImage: "trash")
                    }
                    .buttonStyle(.fresh(.destructive, size: .regular))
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
                    tint: report.isAllSucceeded ? SpaceGuardTheme.healthyGreen : SpaceGuardTheme.warmAmber
                ) {
                    HStack(spacing: 12) {
                        FreshIconBadge(
                            systemName: report.isAllSucceeded ? "checkmark.seal.fill" : "exclamationmark.triangle.fill",
                            color: report.isAllSucceeded ? SpaceGuardTheme.healthyGreen : SpaceGuardTheme.warmAmber,
                            size: 40,
                            iconSize: 20
                        )
                        VStack(alignment: .leading, spacing: 3) {
                            if controller.indexed, let outcome = report.results.first {
                                Text(localization.resolve(outcome.message)).font(.headline)
                            } else if report.isAllSucceeded {
                                Text(localization.text("reclaim.report.summary", "\(report.movedCount)", ByteFormatters.formatBytes(report.cleanedBytes)))
                                    .font(.headline)
                            } else if controller.isRestoredHistoricalSnapshot && controller.phase == .ready {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(localization.text("reclaim.footer.historical_rescan_required"))
                            .font(.system(.callout, design: .rounded, weight: .semibold))
                        Text(localization.text("reclaim.banner.historical_readonly"))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button {
                        controller.scan()
                    } label: {
                        Label(localization.text("reclaim.action.rescan"), systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(.fresh(.primary, size: .regular))
                }
            } else {
                                Text(
                                    localization.text(
                                        "reclaim.report.summary_partial",
                                        "\(report.movedCount)",
                                        "\(report.partialCount)",
                                        "\(report.failedCount + report.cancelledCount)",
                                        ByteFormatters.formatBytes(report.cleanedBytes)
                                    )
                                )
                                .font(.headline)
                            }
                            Text(localization.text("reclaim.report.empty_trash_hint"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button(localization.text("common.back_to_list")) {
                            controller.dismissReport()
                        }
                        .buttonStyle(.fresh(.primary, size: .regular))
                    }
                }

                FreshCard(padding: 12, cornerRadius: 13) {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(report.results) { outcome in
                            let (icon, color): (String, Color) = {
                                switch outcome.status {
                                case .succeeded: return ("checkmark.circle.fill", SpaceGuardTheme.healthyGreen)
                                case .partialSuccess: return ("exclamationmark.circle.fill", SpaceGuardTheme.warmAmber)
                                case .cancelled: return ("minus.circle.fill", .secondary)
                                case .failed: return ("xmark.circle.fill", SpaceGuardTheme.alertCoral)
                                }
                            }()
                            HStack(spacing: 8) {
                                Image(systemName: icon)
                                    .foregroundStyle(color)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(verbatim: localization.resolve(outcome.displayNameMessage))
                                        .font(.callout.weight(.medium))
                                    Text(verbatim: localization.resolve(outcome.message))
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
        panel.prompt = localization.text("reclaim.action.scan_folder_prompt")
        folderPanel = panel
        panel.begin { response in
            Task { @MainActor in
                folderPanel = nil
                guard response == .OK, let url = panel.url else { return }
                controller.chooseCustomScanRoot(url)
            }
        }
    }

    private func categoryIcon(_ category: ReclaimCategory) -> String {
        switch category {
        case .buildAndDevCache: return "hammer.fill"
        case .appCaches: return "tray.full.fill"
        case .systemTemp: return "clock.arrow.circlepath"
        case .appLogs: return "doc.text.fill"
        case .crashReports: return "exclamationmark.bubble.fill"
        case .downloadsInstallers: return "opticaldiscdrive.fill"
        }
    }

    private func categoryColor(_ category: ReclaimCategory) -> Color {
        switch category {
        case .buildAndDevCache: return SpaceGuardTheme.brandTeal
        case .appCaches: return SpaceGuardTheme.brandSky
        case .systemTemp: return SpaceGuardTheme.warmAmber
        case .appLogs: return SpaceGuardTheme.softIndigo
        case .crashReports: return SpaceGuardTheme.alertCoral
        case .downloadsInstallers: return SpaceGuardTheme.healthyGreen
        }
    }
}
