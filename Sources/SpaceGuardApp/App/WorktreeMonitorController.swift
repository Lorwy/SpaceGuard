import Foundation
import Observation
import SpaceGuardCore
import SpaceGuardScanner
import SpaceGuardUninstaller

/// 定期守护摘要（持久化保存，供总览 / 暴增雷达 / 状态栏哨兵轻量展示，绝不自动删除）。
struct WorktreeGuardianSummary: Sendable, Equatable, Codable {
    let scannedAt: Date
    let totalWorktreeCount: Int
    let recommendedCount: Int
    let recommendedBytes: Int64
    let newlyDiscoveredCount: Int
    let idleReviewCount: Int
    let prunableCount: Int
    let knownRecommendedFingerprints: Set<String>
    let knownWorktreePaths: [String]

    var hasActionableItems: Bool {
        recommendedCount > 0 || idleReviewCount > 0
    }
}

/// 持久化落盘载荷。
struct PersistedWorktreeMonitorState: Sendable, Equatable, Codable {
    static let currentSchemaVersion = 1
    let schemaVersion: Int
    let summary: WorktreeGuardianSummary
}

/// 守护快照持久化协议（支持生产 LZFSE 原子落盘与单测内存替身）。
protocol WorktreeMonitorStateStoring: Sendable {
    func load() -> PersistedWorktreeMonitorState?
    func saveAsync(_ state: PersistedWorktreeMonitorState)
    func saveSynchronously(_ state: PersistedWorktreeMonitorState)
    func clearSynchronously()
}

struct AtomicWorktreeMonitorStateStore: WorktreeMonitorStateStoring {
    private let fileStore: AtomicCompressedFileStore<PersistedWorktreeMonitorState>

    init?(stateDirectory: URL? = LocalStateStorageLayout.defaultStateDirectory()) {
        guard let dir = stateDirectory else { return nil }
        let fileURL = dir.appendingPathComponent("worktree-monitor-state.v1.lzfse", isDirectory: false)
        self.fileStore = AtomicCompressedFileStore(fileURL: fileURL, labelSuffix: "worktree")
    }

    func load() -> PersistedWorktreeMonitorState? {
        guard let loaded = fileStore.load(),
              loaded.schemaVersion == PersistedWorktreeMonitorState.currentSchemaVersion else {
            return nil
        }
        return loaded
    }

    func saveAsync(_ state: PersistedWorktreeMonitorState) {
        fileStore.saveAsync(state)
    }

    func saveSynchronously(_ state: PersistedWorktreeMonitorState) {
        fileStore.saveSynchronously(state)
    }

    func clearSynchronously() {
        fileStore.clearSynchronously()
    }
}

final class InMemoryWorktreeMonitorStateStore: WorktreeMonitorStateStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var state: PersistedWorktreeMonitorState?

    init(initial: PersistedWorktreeMonitorState? = nil) {
        self.state = initial
    }

    func load() -> PersistedWorktreeMonitorState? {
        lock.withLock { state }
    }

    func saveAsync(_ state: PersistedWorktreeMonitorState) {
        lock.withLock { self.state = state }
    }

    func saveSynchronously(_ state: PersistedWorktreeMonitorState) {
        lock.withLock { self.state = state }
    }

    func clearSynchronously() {
        lock.withLock { self.state = nil }
    }
}

/// Git Worktree 全局共享控制器（挂载于 `AppShellState`）：
/// - 统一承接「开发环境 → Git Worktree」手动扫描、智能勾选与安全清理；
/// - 负责低功耗纯只读定期守护（复用 `SystemLoadMonitor` 负载退避），实时同步给总览、暴增雷达与顶部状态栏哨兵。
@MainActor
@Observable
final class WorktreeMonitorController {
    enum Phase: Equatable {
        case idle
        case scanning
        case ready
        case cleaning
    }

    enum FilterCategory: String, CaseIterable, Identifiable {
        case all
        case recommended
        case idleReview
        case dirtyOrUnmerged
        case protectedActive

        var id: String { rawValue }
    }

    struct ActionBanner: Equatable {
        let succeeded: Bool
        let message: LocalizedMessage
    }

    /// 冻结的清理确认计划快照：确认弹层与实际执行严格操作同一批不可变条目，绝不在点击后重取 live 选择。
    struct PendingCleanupPlan: Identifiable, Equatable {
        let id = UUID()
        let items: [GitWorktreeItem]
        let deleteMergedLocalBranches: Bool

        var estimatedTrashBytes: Int64 {
            items.reduce(0) { $0 + ($1.allocatedBytes ?? 0) }
        }
    }

    /// 供视图初始化调用的无默认参数工厂，避免 Xcode 16.4 / Swift 6.1.2 `@State` 默认参数 SILGen 崩溃。
    static func makeDefault() -> WorktreeMonitorController {
        WorktreeMonitorController(
            preferences: WorktreePreferences(),
            remoteVerifier: nil,
            scannerFactory: nil,
            cleaner: GitWorktreeCleaner(),
            stateStore: nil,
            loadMonitor: SystemLoadMonitor.shared
        )
    }

    let preferences: WorktreePreferences
    private(set) var phase: Phase = .idle
    private(set) var scanResult: GitWorktreeScanResult?
    private(set) var guardianSummary: WorktreeGuardianSummary?
    private(set) var isCalculatingSizes = false
    private(set) var isPatrollingInBackground = false
    private(set) var deferredDueToHighLoad = false
    var selectedItemIDs: Set<String> = []
    var filter: FilterCategory = .all
    var searchText: String = ""
    var lastActionBanner: ActionBanner?

    private let remoteVerifier: RemoteChangeRequestVerifier
    private let scannerFactory: @Sendable () -> GitWorktreeScanner
    private let cleaner: GitWorktreeCleaner
    private let stateStore: (any WorktreeMonitorStateStoring)?
    private let loadMonitor: any SystemLoadSampling

    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var activeScanTask: Task<Void, Never>?
    @ObservationIgnored private var sizingTask: Task<Void, Never>?
    @ObservationIgnored private var patrolLoopTask: Task<Void, Never>?

    init(
        preferences: WorktreePreferences = WorktreePreferences(),
        remoteVerifier: RemoteChangeRequestVerifier? = nil,
        scannerFactory: (@Sendable () -> GitWorktreeScanner)? = nil,
        cleaner: GitWorktreeCleaner = GitWorktreeCleaner(),
        stateStore: (any WorktreeMonitorStateStoring)? = nil,
        loadMonitor: any SystemLoadSampling = SystemLoadMonitor.shared
    ) {
        self.preferences = preferences
        let verifier = remoteVerifier ?? RemoteChangeRequestVerifier(tokenProvider: preferences.tokenStore)
        self.remoteVerifier = verifier
        self.scannerFactory = scannerFactory ?? {
            GitWorktreeScanner(remoteVerifier: verifier)
        }
        self.cleaner = cleaner
        if let stateStore {
            self.stateStore = stateStore
        } else if LocalStateStorageLayout.isRunningUnderUnitTests {
            self.stateStore = InMemoryWorktreeMonitorStateStore()
        } else {
            self.stateStore = AtomicWorktreeMonitorStateStore()
        }
        self.loadMonitor = loadMonitor
    }

    // MARK: - 生命周期与定期守护（纯只读，绝不自动删除）

    func restorePersistedSummaryAndStartPatrolIfNeeded() {
        if let persisted = stateStore?.load() {
            guardianSummary = persisted.summary
        }
        startPeriodicPatrolLoop()
    }

    func prepareForApplicationTermination() {
        patrolLoopTask?.cancel()
        patrolLoopTask = nil
        activeScanTask?.cancel()
        sizingTask?.cancel()
        if let summary = guardianSummary {
            stateStore?.saveSynchronously(
                PersistedWorktreeMonitorState(
                    schemaVersion: PersistedWorktreeMonitorState.currentSchemaVersion,
                    summary: summary
                )
            )
        }
    }

    func restartPatrolSchedule() {
        patrolLoopTask?.cancel()
        patrolLoopTask = nil
        startPeriodicPatrolLoop()
    }

    private func startPeriodicPatrolLoop() {
        guard preferences.patrolInterval != .off else { return }
        patrolLoopTask?.cancel()
        patrolLoopTask = Task { [weak self] in
            // 启动后温和等待 30 秒再首次静默守护，避免和开屏磁盘统计争抢资源
            do {
                try await Task.sleep(for: .seconds(30))
            } catch {
                return
            }
            while !Task.isCancelled {
                guard let self else { return }
                guard let interval = self.preferences.patrolInterval.intervalSeconds else { return }

                let shouldRunNow: Bool
                if let last = self.guardianSummary?.scannedAt {
                    shouldRunNow = Date().timeIntervalSince(last) >= interval
                } else {
                    shouldRunNow = true
                }

                if shouldRunNow {
                    await self.runSingleBackgroundPatrol()
                }

                let sleepSeconds = max(300, min(interval, 1800))
                do {
                    try await Task.sleep(for: .seconds(sleepSeconds))
                } catch {
                    return
                }
            }
        }
    }

    /// 执行一次低负载只读守护巡检（若 CPU ≥ 55% 或热节流则自动推迟）。
    func runSingleBackgroundPatrol() async {
        guard phase != .scanning && phase != .cleaning && !isPatrollingInBackground else { return }

        let systemLoad = loadMonitor.sample()
        if systemLoad.shouldDeferBackgroundRescan(busyThreshold: 0.55) {
            deferredDueToHighLoad = true
            return
        }
        deferredDueToHighLoad = false
        isPatrollingInBackground = true
        defer { isPatrollingInBackground = false }

        let config = preferences.makeScanConfiguration(throttleDiskIO: true)
        let makeScanner = scannerFactory
        let worker = Task.detached(priority: .background) {
            defer { MemoryFootprintRelief.releaseUnusedHeapPages() }
            let scanner = makeScanner()
            return await scanner.scan(configuration: config, includeSizes: true)
        }
        let result = await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
        }
        guard !Task.isCancelled else { return }

        // 若用户尚未打开页面，同步缓存完整结果；打开页面时可立即展示
        if phase == .idle || phase == .ready {
            scanResult = result
            phase = .ready
            applySmartDefaultSelection(from: result)
        }
        refreshGuardianSummary(from: result, persistSync: false)
    }

    // MARK: - 用户主动扫描（两阶段：毫秒先出列表 + 后台并发算独立占用体积）

    func loadIfNeeded() {
        guard phase == .idle else { return }
        scan(forceRefreshRemote: false)
    }

    func scan(forceRefreshRemote: Bool = true) {
        if forceRefreshRemote {
            remoteVerifier.clearCache()
        }
        let token = UUID()
        generation = token
        activeScanTask?.cancel()
        sizingTask?.cancel()
        sizingTask = nil
        isCalculatingSizes = false
        lastActionBanner = nil
        phase = .scanning

        let config = preferences.makeScanConfiguration(throttleDiskIO: false)
        let makeScanner = scannerFactory

        activeScanTask = Task { [weak self] in
            let fastWorker = Task.detached(priority: .userInitiated) {
                defer { MemoryFootprintRelief.releaseUnusedHeapPages() }
                let scanner = makeScanner()
                return await scanner.scan(configuration: config, includeSizes: false)
            }
            let fastResult = await withTaskCancellationHandler {
                await fastWorker.value
            } onCancel: {
                fastWorker.cancel()
            }
            guard let self, self.generation == token, !Task.isCancelled else { return }

            self.scanResult = fastResult
            self.phase = .ready
            self.applySmartDefaultSelection(from: fastResult)
            self.refreshGuardianSummary(from: fastResult, persistSync: false)
            self.activeScanTask = nil

            let pendingWorktrees = fastResult.allWorktrees.filter { !$0.isPrunable && $0.allocatedBytes == nil }
            guard !pendingWorktrees.isEmpty else { return }

            let allPathsByRepo: [String: Set<String>] = Dictionary(
                grouping: fastResult.allWorktrees,
                by: \.mainRepoPath
            ).mapValues { Set($0.map(\.path)) }

            self.isCalculatingSizes = true
            self.sizingTask = Task { [weak self] in
                let sizeWorker = Task.detached(priority: .background) {
                    () -> [String: (allocatedBytes: Int64?, buildArtifactBytes: Int64?, topBuildArtifactNames: [String], isComplete: Bool)] in
                    defer { MemoryFootprintRelief.releaseUnusedHeapPages() }
                    return await withTaskGroup(
                        of: (String, Int64?, Int64?, [String], Bool).self
                    ) { group in
                        var nextIndex = 0
                        let concurrency = min(3, pendingWorktrees.count)
                        func enqueue() {
                            guard nextIndex < pendingWorktrees.count, !Task.isCancelled else { return }
                            let wt = pendingWorktrees[nextIndex]
                            nextIndex += 1
                            let nestedExclusions = (allPathsByRepo[wt.mainRepoPath] ?? []).subtracting([wt.path])
                            group.addTask(priority: .background) {
                                guard !Task.isCancelled else { return (wt.id, nil, nil, [], false) }
                                let measured = GitWorktreeScanner.measureWorktreeFootprint(
                                    atPath: wt.path,
                                    excludingSubpaths: nestedExclusions,
                                    throttleDiskIO: false
                                )
                                return (wt.id, measured.allocated, measured.buildBytes, measured.topArtifacts, measured.isComplete)
                            }
                        }
                        for _ in 0..<concurrency { enqueue() }
                        var map: [String: (allocatedBytes: Int64?, buildArtifactBytes: Int64?, topBuildArtifactNames: [String], isComplete: Bool)] = [:]
                        while let (id, alloc, build, top, complete) = await group.next() {
                            enqueue()
                            map[id] = (alloc, build, top, complete)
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
                    let updated = current.updatingFootprints(sizeMap)
                    self.scanResult = updated
                    self.refreshGuardianSummary(from: updated, persistSync: false)
                }
                self.isCalculatingSizes = false
                self.sizingTask = nil
            }
        }
    }

    // MARK: - 勾选与清理操作

    func applySmartDefaultSelection(from result: GitWorktreeScanResult) {
        let recommended = result.allWorktrees.filter { item in
            item.isDefaultSelected && !preferences.isIgnored(item: item)
        }
        selectedItemIDs = Set(recommended.map(\.id))
    }

    func selectRecommendedOnly() {
        guard let scanResult else { return }
        applySmartDefaultSelection(from: scanResult)
    }

    func clearSelection() {
        selectedItemIDs.removeAll()
    }

    func toggleSelection(for item: GitWorktreeItem) {
        guard item.isSelectableForCleanup else { return }
        if selectedItemIDs.contains(item.id) {
            selectedItemIDs.remove(item.id)
        } else {
            selectedItemIDs.insert(item.id)
        }
    }

    var selectedItems: [GitWorktreeItem] {
        visibleAllItems.filter { selectedItemIDs.contains($0.id) }
    }

    var selectedReclaimableBytes: Int64 {
        selectedItems.reduce(0) { $0 + ($1.allocatedBytes ?? 0) }
    }

    /// 冻结当前勾选条目为不可变确认计划。
    func freezeCleanupPlan(deleteMergedLocalBranches: Bool) -> PendingCleanupPlan? {
        let targets = selectedItems
        guard !targets.isEmpty else { return nil }
        return PendingCleanupPlan(
            items: targets,
            deleteMergedLocalBranches: deleteMergedLocalBranches
        )
    }

    /// 严格按冻结后的确认计划执行清理（不重取实时勾选集合，绝不触碰远端分支）。
    func executeCleanup(plan: PendingCleanupPlan) {
        guard !plan.items.isEmpty else { return }
        let targets = plan.items
        let options = GitWorktreeCleaner.CleanupOptions(
            deleteMergedLocalBranches: plan.deleteMergedLocalBranches,
            allowSquashForceDelete: true
        )

        let token = UUID()
        generation = token
        phase = .cleaning
        lastActionBanner = nil
        let cleaner = self.cleaner

        activeScanTask = Task { [weak self] in
            let worker = Task.detached(priority: .userInitiated) {
                cleaner.cleanBatch(items: targets, options: options)
            }
            let batch = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }
            guard let self, self.generation == token else { return }

            if let current = self.scanResult, !batch.succeededIDs.isEmpty {
                let updated = current.removing(itemIDs: batch.succeededIDs)
                self.scanResult = updated
                self.selectedItemIDs.subtract(batch.succeededIDs)
                self.refreshGuardianSummary(from: updated, persistSync: false)
            }

            if batch.failedCount == 0 {
                if batch.deletedLocalBranchCount > 0 {
                    self.lastActionBanner = ActionBanner(
                        succeeded: true,
                        message: LocalizedMessage(
                            key: "worktree.banner.clean_all_with_branches",
                            arguments: [
                                "\(batch.succeededCount)",
                                ByteFormatters.formatBytes(batch.totalEstimatedTrashBytes),
                                "\(batch.deletedLocalBranchCount)"
                            ],
                            fallback: "已移入废纸篓 \(batch.succeededCount) 个工作区（预计移入 \(ByteFormatters.formatBytes(batch.totalEstimatedTrashBytes))），并原子清理 \(batch.deletedLocalBranchCount) 个已合入本地分支"
                        )
                    )
                } else {
                    self.lastActionBanner = ActionBanner(
                        succeeded: true,
                        message: LocalizedMessage(
                            key: "worktree.banner.clean_all_success",
                            arguments: [
                                "\(batch.succeededCount)",
                                ByteFormatters.formatBytes(batch.totalEstimatedTrashBytes)
                            ],
                            fallback: "已将 \(batch.succeededCount) 个工作区及对应单条元数据移入废纸篓（预计移入 \(ByteFormatters.formatBytes(batch.totalEstimatedTrashBytes))）"
                        )
                    )
                }
            } else {
                let firstReason = batch.outcomes.first(where: { !$0.succeeded })?.message.fallback ?? ""
                self.lastActionBanner = ActionBanner(
                    succeeded: batch.succeededCount > 0,
                    message: LocalizedMessage(
                        key: "worktree.banner.clean_partial",
                        arguments: ["\(batch.succeededCount)", "\(batch.failedCount)", firstReason],
                        fallback: "已完成 \(batch.succeededCount) 项，跳过/失败 \(batch.failedCount) 项：\(firstReason)"
                    )
                )
            }

            self.phase = .ready
            self.activeScanTask = nil
        }
    }

    /// 独立安全通道：仅清理某工作区内可重建构建缓存（保留工作区目录、源码、`.env` 与 Git 注册）。
    func executeBuildCacheCleanup(for item: GitWorktreeItem) {
        let token = UUID()
        generation = token
        phase = .cleaning
        lastActionBanner = nil
        let cleaner = self.cleaner

        activeScanTask = Task { [weak self] in
            let worker = Task.detached(priority: .userInitiated) {
                cleaner.cleanBuildCachesOnly(for: item)
            }
            let outcome = await worker.value
            guard let self, self.generation == token else { return }
            self.lastActionBanner = ActionBanner(succeeded: outcome.succeeded, message: outcome.message)
            self.phase = .ready
            self.activeScanTask = nil
            if outcome.succeeded {
                self.scan(forceRefreshRemote: false)
            }
        }
    }

    func ignoreWorktree(_ item: GitWorktreeItem) {
        preferences.ignoreWorktree(fingerprint: item.fingerprint)
        selectedItemIDs.remove(item.id)
        if let scanResult {
            refreshGuardianSummary(from: scanResult, persistSync: false)
        }
    }

    func ignoreRepo(path: String) {
        preferences.ignoreRepo(path: path)
        if let scanResult {
            let repoItemIDs = Set(scanResult.allWorktrees.filter { $0.mainRepoPath == path }.map(\.id))
            selectedItemIDs.subtract(repoItemIDs)
            refreshGuardianSummary(from: scanResult, persistSync: false)
        }
    }

    func snoozeReminders(days: Int = 7) {
        preferences.snoozeReminders(days: days)
    }

    // MARK: - 视图筛选与三端联动查询

    /// 过滤掉用户已忽略仓库/条目后的全部可见 Worktree。
    var visibleAllItems: [GitWorktreeItem] {
        guard let scanResult else { return [] }
        return scanResult.allWorktrees.filter { !preferences.isIgnored(item: $0) }
    }

    /// 经由分类与关键词筛选后的按项目分组列表。
    var filteredGroups: [GitWorktreeRepoGroup] {
        guard let scanResult else { return [] }
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        return scanResult.groups.compactMap { group in
            guard !preferences.ignoredRepoPaths.contains(group.mainRepoPath) else { return nil }
            let matchedWorktrees = group.worktrees.filter { item in
                guard !preferences.ignoredWorktreeFingerprints.contains(item.fingerprint) else {
                    return false
                }
                switch filter {
                case .all:
                    break
                case .recommended:
                    guard item.recommendation == .recommendedClean else { return false }
                case .idleReview:
                    guard item.recommendation == .idleReviewRequired else { return false }
                case .dirtyOrUnmerged:
                    guard item.recommendation == .highRiskDirty || item.recommendation == .reviewRequired else {
                        return false
                    }
                case .protectedActive:
                    guard item.recommendation == .protectedActive else { return false }
                }
                if !query.isEmpty {
                    let branchHit = item.branchName?.lowercased().contains(query) ?? false
                    let repoHit = group.repoName.lowercased().contains(query)
                    let pathHit = item.path.lowercased().contains(query)
                    let prHit = item.remoteVerification.changeRequest?.title.lowercased().contains(query) ?? false
                    return branchHit || repoHit || pathHit || prHit
                }
                return true
            }
            guard !matchedWorktrees.isEmpty else { return nil }
            return GitWorktreeRepoGroup(
                repoName: group.repoName,
                mainRepoPath: group.mainRepoPath,
                defaultBranchName: group.defaultBranchName,
                remoteDescriptor: group.remoteDescriptor,
                worktrees: matchedWorktrees
            )
        }
    }

    /// 是否应在总览 / 暴增雷达 / 状态栏哨兵展示温和守护提醒。
    func shouldShowGuardianReminder(now: Date = Date()) -> Bool {
        guard !preferences.isReminderSnoozed(now: now),
              let summary = guardianSummary else {
            return false
        }
        return summary.hasActionableItems
    }

    /// 暴增雷达路径联动：判断暴增目录是否命中任意已知 Git Worktree 路径。
    func isPathInsideKnownWorktree(_ path: String) -> Bool {
        let normalized = (path as NSString).standardizingPath
        let candidates = scanResult?.allWorktrees.map(\.path) ?? guardianSummary?.knownWorktreePaths ?? []
        for wtPath in candidates {
            let wtNorm = (wtPath as NSString).standardizingPath
            if normalized == wtNorm
                || normalized.hasPrefix(wtNorm + "/")
                || wtNorm.hasPrefix(normalized + "/") {
                return true
            }
        }
        return false
    }

    // MARK: - 内部守护摘要更新

    private func refreshGuardianSummary(from result: GitWorktreeScanResult, persistSync: Bool) {
        let visible = result.allWorktrees.filter { !preferences.isIgnored(item: $0) }
        let recommended = visible.filter(\.isDefaultSelected)
        let recommendedFingerprints = Set(recommended.map(\.fingerprint))
        let previousKnown = guardianSummary?.knownRecommendedFingerprints ?? []
        let newlyDiscovered = previousKnown.isEmpty
            ? recommendedFingerprints.count
            : recommendedFingerprints.subtracting(previousKnown).count

        let summary = WorktreeGuardianSummary(
            scannedAt: result.scannedAt,
            totalWorktreeCount: visible.count,
            recommendedCount: recommended.count,
            recommendedBytes: recommended.reduce(0) { $0 + ($1.allocatedBytes ?? 0) },
            newlyDiscoveredCount: newlyDiscovered,
            idleReviewCount: visible.filter { $0.recommendation == .idleReviewRequired }.count,
            prunableCount: visible.filter(\.isPrunable).count,
            knownRecommendedFingerprints: recommendedFingerprints,
            knownWorktreePaths: visible.filter { !$0.isPrunable }.map(\.path)
        )
        guardianSummary = summary

        let persisted = PersistedWorktreeMonitorState(
            schemaVersion: PersistedWorktreeMonitorState.currentSchemaVersion,
            summary: summary
        )
        if persistSync {
            stateStore?.saveSynchronously(persisted)
        } else {
            stateStore?.saveAsync(persisted)
        }
    }
}
