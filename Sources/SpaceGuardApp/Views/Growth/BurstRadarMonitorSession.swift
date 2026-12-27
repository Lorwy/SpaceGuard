import AppKit
import Combine
import Foundation
import Observation
import SpaceGuardCore
import SpaceGuardScanner

/// 单个 ≤maxDepth 层目录的暴增/增长监测条目（不含下钻，仅展示与快速定位）。
struct BurstDirectoryItem: Identifiable, Sendable, Equatable {
    let id: String
    let relativePath: String
    let displayPath: String
    let depth: Int
    let deltaBytes: Int64
    let currentBytes: Int64
    let isNewDirectory: Bool
    let isBurstAlert: Bool
    let isDirectory: Bool
}

/// 暴增雷达告警历史条目（超过用户设置的暴增阈值时自动记录）。
struct BurstAlertRecord: Identifiable, Sendable, Equatable, Codable {
    let id: UUID
    let detectedAt: Date
    let relativePath: String
    let displayPath: String
    let depth: Int
    let deltaBytes: Int64
    let isNewDirectory: Bool

    init(
        id: UUID = UUID(),
        detectedAt: Date = Date(),
        relativePath: String,
        displayPath: String,
        depth: Int,
        deltaBytes: Int64,
        isNewDirectory: Bool
    ) {
        self.id = id
        self.detectedAt = detectedAt
        self.relativePath = relativePath
        self.displayPath = displayPath
        self.depth = depth
        self.deltaBytes = deltaBytes
        self.isNewDirectory = isNewDirectory
    }
}

/// 实时 `FSEvents` 捕获到的活跃写入目录（已归并至 ≤maxDepth 层）。
struct HotWriteDirectory: Identifiable, Sendable, Equatable {
    let id: String
    let relativePath: String
    let displayPath: String
    let eventCount: Int
    let lastSeenAt: Date
}

/// 当前快照中的 ≤maxDepth 层大目录占用排行项。
struct TopDirectoryUsage: Identifiable, Sendable, Equatable {
    let id: String
    let relativePath: String
    let displayPath: String
    let depth: Int
    let observedBytes: Int64
    let isDirectory: Bool
}

/// 一次快照对比结果摘要（供主窗口、总览页与菜单栏共享投影；渲染条目有界封顶防大列表卡顿）。
struct BurstRadarComparisonSummary: Sendable, Equatable {
    static let maxDisplayedItems = 250

    let baselineAt: Date
    let latestAt: Date
    let rootNetBytes: Int64
    let items: [BurstDirectoryItem]
    let totalGrowingCount: Int
    let topUsage: [TopDirectoryUsage]
    let scannedDepth: Int

    /// 超过暴增阈值的条目。
    var burstAlerts: [BurstDirectoryItem] {
        items.filter(\.isBurstAlert)
    }

    /// 菜单栏与总览卡片使用的前 3 名暴增/增长目录。
    var topThreeGrowing: [BurstDirectoryItem] {
        Array(items.prefix(3))
    }
}

/// SpaceGuard 1.0 暴增目录雷达监控会话：
/// - 使用 `BurstVolumeScanner`（`getattrlistbulk` + 有界多核并发 + 紧凑目录级快照），比单线程 `readdir+fstatat` 提速 5–10 倍、内存降低 ~10 倍；
/// - 深度默认 5 层（可在设置页修改 1–8 层），超出层级的增长自动归并到最末层；
/// - 暴增告警阈值默认 100 MB（可在设置页修改）。
@MainActor
@Observable
final class BurstRadarMonitorSession {
    enum Phase: Equatable {
        case idle
        case buildingBaseline
        case monitoring
        case scanningDelta
        case paused
        case failed(LocalizedMessage)
    }

    enum ScanMode: Equatable, Sendable {
        case fullBaseline
        case fullRescan
        case incremental(branchCount: Int)
    }

    /// 用户对暴增目录的标记类型（已知忽略本次增长 / 已手动删除需刷新低水位）。
    enum AcknowledgeKind: Equatable, Sendable {
        case known
        case deleted
    }

    /// 后台自动复扫的错峰判定结果：正常放行、继续错峰等待、临界热保护挂起，或触达上限后强制温和兜底复扫。
    enum AutoRescanDeferralDecision: Equatable, Sendable {
        case proceed
        case deferWait(nextAttemptCount: Int)
        case holdCriticalThermal
        case forceCatchUp
    }

    /// 连续错峰等待的最大次数（超过后必须执行一轮温和复扫，防止高负载下无限饿死）。
    static let defaultMaxDeferralAttempts: Int = 6
    /// 单轮待扫变更累计错峰等待的最长时长（90 秒，满时必扫一轮）。
    static let defaultMaxDeferralDuration: Duration = .seconds(90)

    typealias CompactScanCapture = @Sendable (VolumeScanTarget, Int, @escaping @Sendable (Int) -> Void) async throws -> CompactVolumeSnapshot
    typealias IncrementalScanCapture = @Sendable (VolumeScanTarget, CompactVolumeSnapshot, Set<String>, @escaping @Sendable (Int) -> Void) async throws -> IncrementalVolumeScanOutcome

    let preferences: RadarPreferences
    private(set) var target: VolumeScanTarget?
    private(set) var phase: Phase = .idle
    private(set) var activeDepth: Int
    private(set) var visitedEntries: Int = 0
    /// 仅保留紧凑目录级快照（约 1–3 MB），不再在内存中滞留两份 20 万行完整 `VolumeScanReport`。
    private(set) var baselineSnapshot: CompactVolumeSnapshot?
    private(set) var latestSnapshot: CompactVolumeSnapshot?
    private(set) var summary: BurstRadarComparisonSummary?
    private(set) var alertTimeline: [BurstAlertRecord] = []
    /// 用户标记为「已知」或「已删」的目录基线水位（相对路径 -> 已确认字节数）；目录缩小后会自动下调水位，后续再度增长时重新出现。
    private(set) var acknowledgedBaselineByPath: [String: Int64] = [:]
    private(set) var hotDirectories: [HotWriteDirectory] = []
    private(set) var pendingChangeDetected: Bool = false
    private(set) var eventGapOccurred: Bool = false
    private(set) var lastScanMode: ScanMode?
    private(set) var lastScanElapsedMilliseconds: Int?
    /// 当系统 CPU 较忙或过热时自动延期错峰等待空闲，但触达次数或时长上限后必定温和兜底复扫一轮（临界过热 `.critical` 独立挂起待降温恢复）。
    private(set) var deferredDueToHighLoad: Bool = false
    /// 当增量变更因事件缺口或分支溢出升级为整卷复扫且尚在整卷冷却保护期内时置为 `true`。
    private(set) var waitingForFullRescanCooldown: Bool = false
    private(set) var deferredAttemptCount: Int = 0
    private(set) var lastSystemCPUPercent: Int?
    private(set) var deferReasonMessage: LocalizedMessage?
    /// 当前会话基线与历史记录是否来自本地落盘恢复。
    private(set) var restoredFromPersistence: Bool = false

    @ObservationIgnored private let supportURL: URL?
    @ObservationIgnored private let stateStore: any BurstRadarStateStoring
    @ObservationIgnored private let captureScan: CompactScanCapture
    @ObservationIgnored private let captureIncrementalScan: IncrementalScanCapture
    @ObservationIgnored private let systemLoadMonitor: any SystemLoadSampling
    @ObservationIgnored private let debounceSeconds: Duration
    @ObservationIgnored private let minIncrementalCooldownSeconds: Duration
    @ObservationIgnored private let minFullRescanCooldownSeconds: Duration
    @ObservationIgnored private let highLoadRetryInterval: Duration
    @ObservationIgnored private let maxDeferralAttempts: Int
    @ObservationIgnored private let maxDeferralDuration: Duration
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var signals: VolumeRootSignals?
    @ObservationIgnored private var ticker: Task<Void, Never>?
    @ObservationIgnored private var scanTask: Task<Void, Never>?
    @ObservationIgnored private var wakeSubscriptions = Set<AnyCancellable>()
    @ObservationIgnored private var firstDirtyAt: ContinuousClock.Instant?
    @ObservationIgnored private var lastDirtyAt: ContinuousClock.Instant?
    @ObservationIgnored private var lastScanFinishedAt: ContinuousClock.Instant?
    @ObservationIgnored private var lastHighLoadCheckAt: ContinuousClock.Instant?
    @ObservationIgnored private var deferredSince: ContinuousClock.Instant?
    @ObservationIgnored private var deferredScopeWasIncremental: Bool = false
    @ObservationIgnored private var lastScanDuration: Duration = .zero
    @ObservationIgnored private var pendingDirtyBranches = Set<String>()
    @ObservationIgnored private var lastAlertDeltaByPath: [String: Int64] = [:]
    @ObservationIgnored private var didPrepareTermination = false
    @ObservationIgnored private var shouldAutoResumeMonitoring = false

    /// 雷达监控常驻快照追踪的深层（≥3 层）目录最小体积（32 KiB），裁掉海量微小空目录以降低常驻内存。
    private static let defaultMinTrackedDirectoryBytes: Int64 = 32_768

    init(
        preferences: RadarPreferences = RadarPreferences(),
        supportURL: URL? = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first,
        stateStore: (any BurstRadarStateStoring)? = nil,
        debounceSeconds: Duration = .seconds(8),
        minIncrementalCooldownSeconds: Duration = .seconds(15),
        minFullRescanCooldownSeconds: Duration = .seconds(180),
        highLoadRetryInterval: Duration = .seconds(10),
        maxDeferralAttempts: Int = BurstRadarMonitorSession.defaultMaxDeferralAttempts,
        maxDeferralDuration: Duration = BurstRadarMonitorSession.defaultMaxDeferralDuration,
        systemLoadMonitor: any SystemLoadSampling = SystemLoadMonitor.shared,
        captureScan: @escaping CompactScanCapture = { target, depth, progress in
            try await BurstVolumeScanner.capture(
                target,
                depth: depth,
                maxConcurrency: 2,
                throttled: true,
                minTrackedDirectoryBytes: BurstRadarMonitorSession.defaultMinTrackedDirectoryBytes,
                progress: progress
            )
        },
        captureIncrementalScan: @escaping IncrementalScanCapture = { target, previous, branches, progress in
            try await BurstVolumeScanner.captureIncremental(
                target,
                previous: previous,
                dirtyBranches: branches,
                maxConcurrency: 2,
                throttled: true,
                minTrackedDirectoryBytes: BurstRadarMonitorSession.defaultMinTrackedDirectoryBytes,
                progress: progress
            )
        }
    ) {
        self.preferences = preferences
        self.activeDepth = preferences.maxDepth
        self.supportURL = supportURL
        self.stateStore = stateStore ?? LocalStateStorageLayout.defaultBurstRadarStore(supportURL: supportURL)
        self.debounceSeconds = debounceSeconds
        self.minIncrementalCooldownSeconds = minIncrementalCooldownSeconds
        self.minFullRescanCooldownSeconds = minFullRescanCooldownSeconds
        self.highLoadRetryInterval = highLoadRetryInterval
        self.maxDeferralAttempts = max(1, maxDeferralAttempts)
        self.maxDeferralDuration = max(Duration.zero, maxDeferralDuration)
        self.systemLoadMonitor = systemLoadMonitor
        self.captureScan = captureScan
        self.captureIncrementalScan = captureIncrementalScan
    }

    var isRunning: Bool {
        switch phase {
        case .buildingBaseline, .monitoring, .scanningDelta, .paused:
            return true
        case .idle, .failed:
            return false
        }
    }

    var isBusyScanning: Bool {
        phase == .buildingBaseline || phase == .scanningDelta
    }

    /// 当前会话已标记（已知 / 已删）的目录数量。
    var acknowledgedDirectoryCount: Int {
        acknowledgedBaselineByPath.count
    }

    /// 设置页中的层级与当前监控基线层级不一致时提示用户可一键按新层级重建基线。
    var hasPendingDepthChange: Bool {
        isRunning && activeDepth != preferences.maxDepth
    }

    /// 供界面展示的友好卷路径结构化国际化消息。
    var targetDisplayLabelMessage: LocalizedMessage {
        guard let target else {
            return LocalizedMessage(key: "radar.volume.none", fallback: "未选择卷")
        }
        if target.rootPath == VolumeScanTarget.startupData {
            return LocalizedMessage(key: "radar.volume.startup_data", fallback: "启动盘 · 数据卷 (/)")
        }
        return .literal(target.rootPath)
    }

    /// 自动选择默认启动盘数据卷（若尚未选定目标卷），并优先恢复本地已落盘的基线与历史记录。
    func ensureDefaultVolumeSelected() {
        if target == nil {
            if restorePersistedStateIfAvailable() {
                return
            }
            chooseVolume(URL(fileURLWithPath: VolumeScanTarget.startupData, isDirectory: true))
        }
    }

    /// 应用启动时调用：优先从磁盘恢复上次基线与历史榜单；若退出前处于监控中，自动无缝续监并捕获重启期间变化。
    func restoreOnLaunchAndAutoResumeIfNeeded() {
        ensureDefaultVolumeSelected()
        if shouldAutoResumeMonitoring, !isRunning, target != nil {
            shouldAutoResumeMonitoring = false
            start()
        }
    }

    /// 尝试从本地落盘状态恢复目标卷、原始基线、最新快照、已确认低水位与告警时间线。
    @discardableResult
    func restorePersistedStateIfAvailable(matching expectedTarget: VolumeScanTarget? = nil) -> Bool {
        guard let saved = stateStore.load() else { return false }
        let resolvedTarget: VolumeScanTarget
        if let expectedTarget {
            resolvedTarget = expectedTarget
        } else if let selected = try? VolumeScanTarget.select(URL(fileURLWithPath: saved.targetRootPath, isDirectory: true)) {
            resolvedTarget = selected
        } else {
            return false
        }

        guard Self.matchesPersistedVolume(target: resolvedTarget, saved: saved),
              VolumeScan.depths.contains(saved.activeDepth),
              saved.baselineSnapshot.depth == saved.activeDepth,
              saved.latestSnapshot.depth == saved.activeDepth else {
            return false
        }

        target = resolvedTarget
        activeDepth = saved.activeDepth
        baselineSnapshot = saved.baselineSnapshot
        latestSnapshot = saved.latestSnapshot
        acknowledgedBaselineByPath = saved.acknowledgedBaselineByPath
        alertTimeline = Array(saved.alertTimeline.prefix(100))
        lastAlertDeltaByPath = saved.lastAlertDeltaByPath
        visitedEntries = saved.latestSnapshot.visitedEntries
        shouldAutoResumeMonitoring = saved.wasMonitoring
        restoredFromPersistence = true
        summary = Self.evaluateCompactChanges(
            current: saved.latestSnapshot,
            baseline: saved.baselineSnapshot,
            thresholdBytes: preferences.burstThresholdBytes,
            rootPath: resolvedTarget.rootPath,
            acknowledgedBaselines: acknowledgedBaselineByPath
        )
        return true
    }

    /// 切换监控目标卷根（若正在监控则先停止；若该卷存在匹配的落盘基线则自动恢复）。
    func chooseVolume(_ url: URL) {
        if isRunning { stop() }
        do {
            let selected = try VolumeScanTarget.select(url)
            target = selected
            hotDirectories.removeAll()
            eventGapOccurred = false
            phase = .idle
            if !restorePersistedStateIfAvailable(matching: selected) {
                baselineSnapshot = nil
                latestSnapshot = nil
                summary = nil
                alertTimeline.removeAll()
                acknowledgedBaselineByPath.removeAll()
                lastAlertDeltaByPath.removeAll()
                restoredFromPersistence = false
                shouldAutoResumeMonitoring = false
            }
        } catch {
            target = nil
            phase = .failed(
                LocalizedMessage(
                    key: "radar.error.select_volume",
                    arguments: [error.localizedDescription],
                    fallback: "无法选择该卷：\(error.localizedDescription)"
                )
            )
        }
    }

    /// 开始暴增雷达监控：
    /// - 若已有与当前卷和设定层级匹配的基线（含重启恢复的落盘基线），保留原基线不重置，直接续监并做一次增量对比；
    /// - 若尚无基线或监控深度已变化，则建立全新基线并落盘。
    func start() {
        ensureDefaultVolumeSelected()
        guard let target else {
            phase = .failed(LocalizedMessage(key: "radar.error.no_local_volume", fallback: "未找到可用的本地卷"))
            return
        }
        didPrepareTermination = false
        let canPreserveBaseline: Bool = {
            guard let existing = baselineSnapshot else { return false }
            return existing.rootPath == target.rootPath
                && existing.rootIdentity == target.rootIdentity
                && existing.depth == preferences.maxDepth
                && activeDepth == preferences.maxDepth
        }()

        stopInternal(resetData: !canPreserveBaseline)
        activeDepth = preferences.maxDepth
        eventGapOccurred = false
        observeSleepAndTermination()
        attachSignals(for: target, depth: activeDepth)
        if canPreserveBaseline {
            persistCurrentState(synchronously: false, wasMonitoringOverride: true)
            triggerFullScan(isBaseline: false)
        } else {
            restoredFromPersistence = false
            triggerFullScan(isBaseline: true)
        }
    }

    /// 显式重建基线：以当前磁盘实际占用作为全新基准起点，清空历史已确认标记与旧告警并覆盖落盘。
    func resetBaseline() {
        ensureDefaultVolumeSelected()
        guard let target else { return }
        didPrepareTermination = false
        stopInternal(resetData: true)
        restoredFromPersistence = false
        shouldAutoResumeMonitoring = false
        activeDepth = preferences.maxDepth
        eventGapOccurred = false
        stateStore.clear()
        observeSleepAndTermination()
        attachSignals(for: target, depth: activeDepth)
        triggerFullScan(isBaseline: true)
    }

    /// 立即执行一次复扫（用户主动点击时绕过错峰等待；若已有脏分支且无事件丢失则优先局部增量复扫）。
    func rescanNow() {
        guard isRunning, !isBusyScanning, phase != .paused else { return }
        clearHighLoadDeferralState()
        if baselineSnapshot == nil {
            triggerFullScan(isBaseline: true)
        } else if !eventGapOccurred, !pendingDirtyBranches.isEmpty, let previous = latestSnapshot {
            let branches = pendingDirtyBranches
            pendingDirtyBranches.removeAll(keepingCapacity: true)
            pendingChangeDetected = false
            firstDirtyAt = nil
            lastDirtyAt = nil
            triggerIncrementalScan(previous: previous, dirtyBranches: branches)
        } else {
            pendingDirtyBranches.removeAll(keepingCapacity: true)
            pendingChangeDetected = false
            firstDirtyAt = nil
            lastDirtyAt = nil
            eventGapOccurred = false
            triggerFullScan(isBaseline: false)
        }
    }

    /// 应用设置页最新修改的下沉层级并重建基线。
    func restartWithUpdatedDepth() {
        guard target != nil else { return }
        resetBaseline()
    }

    /// 响应设置页暴增阈值调整，实时重新标注当前暴增榜单。
    func refreshThresholdClassification() {
        guard let current = latestSnapshot, let baseline = baselineSnapshot, let target else { return }
        summary = Self.evaluateCompactChanges(
            current: current,
            baseline: baseline,
            thresholdBytes: preferences.burstThresholdBytes,
            rootPath: target.rootPath,
            acknowledgedBaselines: acknowledgedBaselineByPath
        )
    }

    /// 将指定暴增/增长目录标记为「已知」或「已删」：
    /// - 立即把该目录的当前体积吸收为新基准水位，并同步扣减其祖先链中由该目录贡献的已知增量，从榜单与告警记录中移除；
    /// - 若目录之后再次增长（超出新水位），将自动重新出现在榜单并在达到阈值时再次告警；
    /// - 若标记为「已删」，还会立即触发该单分支的局部增量复扫，把水位自动下调至删除后的真实低值。
    func acknowledgeDirectory(relativePath: String, kind: AcknowledgeKind) {
        let normalized = relativePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !normalized.isEmpty else { return }

        if let current = latestSnapshot, let baseline = baselineSnapshot {
            let currentBytes = current.directoryBytes[normalized] ?? 0
            let priorBytes = acknowledgedBaselineByPath[normalized] ?? baseline.directoryBytes[normalized] ?? 0
            let absorbedDelta = max(0, currentBytes - priorBytes)

            acknowledgedBaselineByPath[normalized] = currentBytes

            // 若标记的是父目录，同时把其当前所有增长中的子目录也吸收到最新水位，避免子目录继续滞留刷屏
            let childPrefix = normalized + "/"
            for (path, bytes) in current.directoryBytes where path.hasPrefix(childPrefix) {
                let childPrior = acknowledgedBaselineByPath[path] ?? baseline.directoryBytes[path] ?? 0
                if bytes > childPrior {
                    acknowledgedBaselineByPath[path] = bytes
                }
            }

            // 将本次已确认的增量同步吸收到祖先链（仅扣减该目录贡献的增量，保留同级兄弟目录的未确认增长）
            if absorbedDelta > 0 {
                var ancestor = normalized
                while let slash = ancestor.lastIndex(of: "/") {
                    ancestor = String(ancestor[..<slash])
                    if let ancestorCurrent = current.directoryBytes[ancestor] {
                        let ancestorPrior = acknowledgedBaselineByPath[ancestor]
                            ?? baseline.directoryBytes[ancestor]
                            ?? 0
                        let nextWatermark = min(ancestorCurrent, Self.clampedAdd(ancestorPrior, absorbedDelta))
                        acknowledgedBaselineByPath[ancestor] = max(ancestorPrior, nextWatermark)
                    }
                }
            }

            if let target {
                summary = Self.evaluateCompactChanges(
                    current: current,
                    baseline: baseline,
                    thresholdBytes: preferences.burstThresholdBytes,
                    rootPath: target.rootPath,
                    acknowledgedBaselines: acknowledgedBaselineByPath
                )
            }
        } else {
            acknowledgedBaselineByPath[normalized] = 0
        }

        // 从告警记录与去重水位中移除该目录、其子目录，以及已不再超过阈值的祖先记录
        let remainingAlerts = Set(summary?.burstAlerts.map(\.relativePath) ?? [])
        let childPrefix = normalized + "/"
        let ancestorPaths = Self.ancestorPaths(of: normalized)
        alertTimeline.removeAll { record in
            if record.relativePath == normalized || record.relativePath.hasPrefix(childPrefix) {
                return true
            }
            if ancestorPaths.contains(record.relativePath), !remainingAlerts.contains(record.relativePath) {
                return true
            }
            return false
        }
        lastAlertDeltaByPath = lastAlertDeltaByPath.filter { key, _ in
            if key == normalized || key.hasPrefix(childPrefix) { return false }
            if ancestorPaths.contains(key), !remainingAlerts.contains(key) { return false }
            return true
        }

        persistCurrentState(synchronously: false)

        // 标记为「已删」时，若雷达正在运行则立即触发该单分支的局部增量复扫，把水位精确下调至删除后的真实体积
        if kind == .deleted, isRunning, phase != .paused {
            if !isBusyScanning, let previous = latestSnapshot {
                triggerIncrementalScan(previous: previous, dirtyBranches: [normalized])
            } else {
                pendingDirtyBranches.insert(normalized)
                pendingChangeDetected = true
                let now = ContinuousClock.now
                if firstDirtyAt == nil { firstDirtyAt = now }
                lastDirtyAt = now
            }
        }
    }

    /// 清除所有「已知 / 已删」标记，恢复按本次监控原始基线对比全部目录。
    func clearAcknowledgments() {
        guard !acknowledgedBaselineByPath.isEmpty else { return }
        acknowledgedBaselineByPath.removeAll()
        refreshThresholdClassification()
        persistCurrentState(synchronously: false)
    }

    func pause() {
        guard isRunning, phase != .paused else { return }
        detachSignals()
        scanTask?.cancel()
        scanTask = nil
        pendingChangeDetected = false
        clearHighLoadDeferralState()
        firstDirtyAt = nil
        lastDirtyAt = nil
        phase = .paused
        persistCurrentState(synchronously: false, wasMonitoringOverride: false)
    }

    func resume() {
        guard phase == .paused, let target else { return }
        attachSignals(for: target, depth: activeDepth)
        phase = .monitoring
        persistCurrentState(synchronously: false, wasMonitoringOverride: true)
        if baselineSnapshot == nil {
            triggerFullScan(isBaseline: true)
        }
    }

    func stop() {
        stopInternal(resetData: false)
        phase = .idle
        persistCurrentState(synchronously: false, wasMonitoringOverride: false)
    }

    /// 应用退出前同步落盘：保留退出前的监控状态以便下次重启自动续监，随后安全停止监听。
    func prepareForApplicationTermination() {
        guard !didPrepareTermination else { return }
        didPrepareTermination = true
        let activeBeforeQuit = isRunning && phase != .paused
        persistCurrentState(synchronously: true, wasMonitoringOverride: activeBeforeQuit)
        stopInternal(resetData: false)
        phase = .idle
    }

    func clearAlertTimeline() {
        alertTimeline.removeAll()
        lastAlertDeltaByPath.removeAll()
        persistCurrentState(synchronously: false)
    }

    /// 供单元测试注入待复扫脏分支，直接驱动调度状态机而不依赖真实 FSEvents 延迟。
    func enqueueDirtyBranchForTesting(_ relativePath: String, at timestamp: ContinuousClock.Instant = .now) {
        pendingDirtyBranches.insert(relativePath)
        pendingChangeDetected = true
        if firstDirtyAt == nil { firstDirtyAt = timestamp }
        lastDirtyAt = timestamp
    }

    /// 供单元测试注入事件缺口并回退整卷复扫，覆盖「增量错峰中 → 升级整卷 → 冷却保护」状态迁移。
    func enqueueEventGapForTesting(at timestamp: ContinuousClock.Instant = .now) {
        markEventGapOccurred()
        pendingChangeDetected = true
        if firstDirtyAt == nil { firstDirtyAt = timestamp }
        lastDirtyAt = timestamp
    }

    /// 供单元测试设定最近一次扫描完成时间，精确验证整卷/增量冷却保护边界。
    func setLastScanFinishedAtForTesting(_ timestamp: ContinuousClock.Instant) {
        lastScanFinishedAt = timestamp
    }

    // MARK: - 纯确定性对比引擎（供单测直接调用）

    /// 将 `/System/Volumes/Data` 相对路径格式化为用户直观的 macOS 展示路径。
    static func formatDisplayPath(relativePath: String, rootPath: String) -> String {
        if relativePath.isEmpty {
            return rootPath == VolumeScanTarget.startupData ? "/" : rootPath
        }
        if rootPath == VolumeScanTarget.startupData {
            return "/" + relativePath
        }
        if rootPath == "/" {
            return "/" + relativePath
        }
        return rootPath + "/" + relativePath
    }

    /// 合并并去重待增量复扫的脏分支：
    /// 1) 先在 `maxDepth` 层做祖先/后代嵌套去重；
    /// 2) 若仍超过 `maxBranches`（默认 48），逐级向父目录归并（最低到第 2 层）再重新去重，
    ///    将同父目录下的突发高频写入收敛为极少数局部增量分支，避免误触发整卷重扫导致内存波峰；
    /// 3) 归并至第 2 层仍超过上限时返回 `nil`，由调用方回退整卷安全复扫。
    static func mergeAndPruneDirtyBranches(
        existing: Set<String>,
        incoming: some Sequence<String>,
        maxDepth: Int,
        maxBranches: Int = 48
    ) -> Set<String>? {
        var combined = existing
        for path in incoming {
            combined.insert(path)
        }
        guard !combined.isEmpty else { return [] }
        var currentDepth = max(1, maxDepth)
        var pruned = BurstVolumeScanner.pruneNestedBranches(combined, maxDepth: currentDepth)
        while pruned.count > maxBranches && currentDepth > 2 {
            currentDepth -= 1
            pruned = BurstVolumeScanner.pruneNestedBranches(Set(pruned), maxDepth: currentDepth)
        }
        guard pruned.count <= maxBranches else { return nil }
        return Set(pruned)
    }

    /// 水位自动下调（Low-Water Mark Ratchet）：
    /// 当已标记目录（例如用户手动删除文件后）实际体积缩小或消失时，自动将已确认水位下调至最新低值，
    /// 这样后续只要该目录再次出现新增写入，便能立刻重新捕获并报警。
    static func ratchetAcknowledgedBaselines(
        _ acknowledged: inout [String: Int64],
        snapshot: CompactVolumeSnapshot
    ) {
        guard !acknowledged.isEmpty else { return }
        for (path, watermark) in acknowledged {
            let liveBytes = snapshot.directoryBytes[path] ?? 0
            if liveBytes < watermark {
                acknowledged[path] = liveBytes
            }
        }
    }

    /// 对比紧凑目录快照，输出暴增目录排行榜与当前大目录排行（内存占用低、Top-120 有界筛选、渲染条目有界封顶、支持已确认目录水位过滤）。
    static func evaluateCompactChanges(
        current: CompactVolumeSnapshot,
        baseline: CompactVolumeSnapshot,
        thresholdBytes: Int64,
        rootPath: String,
        acknowledgedBaselines: [String: Int64] = [:]
    ) -> BurstRadarComparisonSummary {
        let rootNetBytes = current.rootObservedBytes - baseline.rootObservedBytes
        let topUsageLimit = 120

        struct RawGrowthEntry {
            let relativePath: String
            let depth: Int
            let deltaBytes: Int64
            let currentBytes: Int64
            let isNewDirectory: Bool
        }

        var rawGrowthByPath: [String: RawGrowthEntry] = [:]
        var usageItems: [TopDirectoryUsage] = []
        usageItems.reserveCapacity(topUsageLimit * 2 + 1)
        var minTopUsageBytes: Int64 = 0

        let sortUsage: (TopDirectoryUsage, TopDirectoryUsage) -> Bool = { lhs, rhs in
            if lhs.observedBytes != rhs.observedBytes { return lhs.observedBytes > rhs.observedBytes }
            return lhs.relativePath.utf8.lexicographicallyPrecedes(rhs.relativePath.utf8)
        }

        for (relativePath, observedBytes) in current.directoryBytes where !relativePath.isEmpty {
            let depth = 1 + relativePath.utf8.count(where: { $0 == 47 })
            guard depth <= current.depth else { continue }

            if observedBytes > 0 && (usageItems.count < topUsageLimit || observedBytes >= minTopUsageBytes) {
                usageItems.append(
                    TopDirectoryUsage(
                        id: relativePath,
                        relativePath: relativePath,
                        displayPath: formatDisplayPath(relativePath: relativePath, rootPath: rootPath),
                        depth: depth,
                        observedBytes: observedBytes,
                        isDirectory: true
                    )
                )
                if usageItems.count >= topUsageLimit * 2 {
                    usageItems.sort(by: sortUsage)
                    usageItems.removeSubrange(topUsageLimit...)
                    minTopUsageBytes = usageItems.last?.observedBytes ?? 0
                }
            }

            let acknowledgedBytes = acknowledgedBaselines[relativePath]
            let baselineBytes = baseline.directoryBytes[relativePath]
            if let priorBytes = acknowledgedBytes ?? baselineBytes {
                let delta = observedBytes - priorBytes
                guard delta > 0 else { continue }
                let isNew = (baselineBytes == nil && priorBytes == 0)
                rawGrowthByPath[relativePath] = RawGrowthEntry(
                    relativePath: relativePath,
                    depth: depth,
                    deltaBytes: delta,
                    currentBytes: observedBytes,
                    isNewDirectory: isNew
                )
            } else if observedBytes > 0 {
                rawGrowthByPath[relativePath] = RawGrowthEntry(
                    relativePath: relativePath,
                    depth: depth,
                    deltaBytes: observedBytes,
                    currentBytes: observedBytes,
                    isNewDirectory: true
                )
            }
        }

        // 根因归属去重（消除祖先链重复刷屏）：
        // 每个增长目录仅将自身增长量归功给最近的增长祖先；若祖先目录的增长已基本被子目录解释，
        // 则不再重复列出祖先目录（如 /Users、/Users/xxx），仅展示最深层的真实根因目录。
        var explainedChildGrowth: [String: Int64] = [:]
        explainedChildGrowth.reserveCapacity(rawGrowthByPath.count)
        for (path, entry) in rawGrowthByPath {
            var cursor = path
            while let slash = cursor.lastIndex(of: "/") {
                cursor = String(cursor[..<slash])
                if rawGrowthByPath[cursor] != nil {
                    explainedChildGrowth[cursor] = clampedAdd(explainedChildGrowth[cursor] ?? 0, entry.deltaBytes)
                    break
                }
            }
        }

        var changedItems: [BurstDirectoryItem] = []
        changedItems.reserveCapacity(rawGrowthByPath.count)
        for (path, entry) in rawGrowthByPath {
            let explained = explainedChildGrowth[path] ?? 0
            let effectiveDelta: Int64
            if explained > 0 {
                let residual = entry.deltaBytes - explained
                let minResidual = max(Int64(65_536), entry.deltaBytes / 20)
                guard residual >= minResidual else { continue }
                effectiveDelta = residual
            } else {
                effectiveDelta = entry.deltaBytes
            }

            changedItems.append(
                BurstDirectoryItem(
                    id: path,
                    relativePath: path,
                    displayPath: formatDisplayPath(relativePath: path, rootPath: rootPath),
                    depth: entry.depth,
                    deltaBytes: effectiveDelta,
                    currentBytes: entry.currentBytes,
                    isNewDirectory: entry.isNewDirectory,
                    isBurstAlert: effectiveDelta >= thresholdBytes,
                    isDirectory: true
                )
            )
        }

        changedItems.sort { lhs, rhs in
            if lhs.isBurstAlert != rhs.isBurstAlert { return lhs.isBurstAlert }
            if lhs.deltaBytes != rhs.deltaBytes { return lhs.deltaBytes > rhs.deltaBytes }
            if lhs.depth != rhs.depth { return lhs.depth > rhs.depth }
            return lhs.relativePath.utf8.lexicographicallyPrecedes(rhs.relativePath.utf8)
        }

        usageItems.sort(by: sortUsage)
        if usageItems.count > topUsageLimit {
            usageItems.removeSubrange(topUsageLimit...)
        }

        let totalGrowing = changedItems.count
        return BurstRadarComparisonSummary(
            baselineAt: baseline.finishedAt,
            latestAt: current.finishedAt,
            rootNetBytes: rootNetBytes,
            items: Array(changedItems.prefix(BurstRadarComparisonSummary.maxDisplayedItems)),
            totalGrowingCount: totalGrowing,
            topUsage: usageItems,
            scannedDepth: current.depth
        )
    }

    // MARK: - 内部生命周期与调度

    private func stopInternal(resetData: Bool) {
        generation = UUID()
        detachSignals()
        wakeSubscriptions.removeAll()
        scanTask?.cancel()
        scanTask = nil
        pendingChangeDetected = false
        clearHighLoadDeferralState()
        firstDirtyAt = nil
        lastDirtyAt = nil
        pendingDirtyBranches.removeAll(keepingCapacity: true)
        visitedEntries = 0
        if resetData {
            baselineSnapshot = nil
            latestSnapshot = nil
            summary = nil
            lastScanMode = nil
            lastScanElapsedMilliseconds = nil
            hotDirectories.removeAll()
            alertTimeline.removeAll()
            acknowledgedBaselineByPath.removeAll()
            lastAlertDeltaByPath.removeAll()
            MemoryFootprintRelief.releaseUnusedHeapPages()
        }
    }

    private func observeSleepAndTermination() {
        wakeSubscriptions.removeAll()
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.publisher(for: NSWorkspace.willSleepNotification)
            .sink { [weak self] _ in
                Task { @MainActor in self?.pause() }
            }
            .store(in: &wakeSubscriptions)
        workspace.publisher(for: NSWorkspace.didWakeNotification)
            .sink { [weak self] _ in
                Task { @MainActor in self?.resume() }
            }
            .store(in: &wakeSubscriptions)
        NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)
            .sink { [weak self] _ in
                Task { @MainActor in self?.prepareForApplicationTermination() }
            }
            .store(in: &wakeSubscriptions)
    }

    private func attachSignals(for target: VolumeScanTarget, depth: Int) {
        detachSignals()
        guard let supportURL else { return }
        signals = try? VolumeRootSignals(target: target, support: supportURL, maxDepth: depth)
        // 启动时先预热一次内核 CPU 基准滴答，避免后续首次自动复扫缺少差分数据
        _ = systemLoadMonitor.sample()
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                self?.tick()
                do {
                    // 3 秒节拍兼顾即时性与极低空闲功耗
                    try await Task.sleep(for: .seconds(3))
                } catch {
                    break
                }
            }
        }
    }

    private func detachSignals() {
        ticker?.cancel()
        ticker = nil
        signals?.stop()
        signals = nil
    }

    private func tick() {
        tick(now: ContinuousClock.now)
    }

    func tick(now: ContinuousClock.Instant) {
        guard isRunning, phase != .paused, let target else { return }
        if let signals {
            let pulse = signals.take()
            let hotMap = signals.takeHotPaths()
            if !hotMap.isEmpty {
                mergeHotPaths(hotMap, rootPath: target.rootPath)
                if !eventGapOccurred {
                    if let pruned = Self.mergeAndPruneDirtyBranches(
                        existing: pendingDirtyBranches,
                        incoming: hotMap.keys,
                        maxDepth: activeDepth,
                        maxBranches: 48
                    ) {
                        pendingDirtyBranches = pruned
                    } else {
                        // 归并至第 2 层仍超过上限时回退整卷安全复扫
                        markEventGapOccurred()
                    }
                }
            }
            switch pulse {
            case .clean:
                break
            case .dirty:
                pendingChangeDetected = true
                if firstDirtyAt == nil { firstDirtyAt = now }
                lastDirtyAt = now
            case .gap:
                markEventGapOccurred()
                pendingChangeDetected = true
                if firstDirtyAt == nil { firstDirtyAt = now }
                lastDirtyAt = now
            }
        }

        guard phase == .monitoring,
              baselineSnapshot != nil,
              pendingChangeDetected,
              let first = firstDirtyAt,
              let last = lastDirtyAt else {
            return
        }

        let canRunIncremental = !eventGapOccurred && !pendingDirtyBranches.isEmpty && latestSnapshot != nil
        if deferredDueToHighLoad && deferredScopeWasIncremental && !canRunIncremental {
            // 复扫范围已从增量升级为整卷：立即作废原增量错峰计时与计数，避免滞留错误的 90 秒保证提示
            clearHighLoadDeferralState()
        }

        let maxWait: Duration = canRunIncremental ? .seconds(15) : .seconds(45)
        let settled = (now - last) >= debounceSeconds || (now - first) >= maxWait
        guard settled else { return }

        let baseCooldown = canRunIncremental ? minIncrementalCooldownSeconds : minFullRescanCooldownSeconds
        let dynamicCooldown = max(baseCooldown, lastScanDuration)
        if let finished = lastScanFinishedAt, (now - finished) < dynamicCooldown {
            if !canRunIncremental {
                let remaining = dynamicCooldown - (now - finished)
                let remainingSeconds = max(1, Int(remaining.components.seconds))
                // 保持整卷冷却保护，且绝不把冷却期计入 CPU 错峰期限
                deferredDueToHighLoad = false
                deferredAttemptCount = 0
                deferredSince = nil
                lastHighLoadCheckAt = nil
                deferredScopeWasIncremental = false
                waitingForFullRescanCooldown = true
                deferReasonMessage = LocalizedMessage(
                    key: "radar.defer.full_rescan_cooldown",
                    arguments: ["\(remainingSeconds)"],
                    fallback: "变更范围已升级为整卷复扫，正在整卷冷却保护中（约 \(remainingSeconds) 秒后重新评估）"
                )
            }
            return
        }
        waitingForFullRescanCooldown = false

        // 高负载错峰门禁：默认 CPU ≥ 75%（恢复阈值 < 65%）或 `.serious` 热压力时礼让前台程序，
        // 最多连续错峰 maxDeferralAttempts 次（默认 6 次）或累计等待 maxDeferralDuration（默认 90 秒）后温和兜底复扫；
        // `.critical` 临界过热状态独立挂起待降温后自动恢复，不纳入强制兜底。
        if deferredDueToHighLoad,
           let lastCheck = lastHighLoadCheckAt,
           (now - lastCheck) < highLoadRetryInterval,
           deferredSince.map({ (now - $0) < maxDeferralDuration }) ?? true {
            return
        }
        lastHighLoadCheckAt = now
        let load = systemLoadMonitor.sample()
        lastSystemCPUPercent = load.cpuUsagePercent
        let elapsedSinceDefer = deferredSince.map { now - $0 } ?? .zero
        let decision = Self.evaluateAutoRescanDeferral(
            load: load,
            currentlyDeferred: deferredDueToHighLoad,
            consecutiveDeferrals: deferredAttemptCount,
            elapsedSinceFirstDeferral: elapsedSinceDefer,
            maxDeferralAttempts: maxDeferralAttempts,
            maxDeferralDuration: maxDeferralDuration
        )
        switch decision {
        case .holdCriticalThermal:
            deferredDueToHighLoad = true
            deferredAttemptCount = 0
            deferredSince = nil
            deferredScopeWasIncremental = canRunIncremental
            deferReasonMessage = LocalizedMessage(
                key: "radar.defer.thermal_critical",
                fallback: "设备处于临界过热保护，已暂停自动复扫，待降温后将自动恢复"
            )
            return

        case let .deferWait(nextAttemptCount):
            if deferredSince == nil {
                deferredSince = now
            }
            deferredDueToHighLoad = true
            deferredAttemptCount = nextAttemptCount
            deferredScopeWasIncremental = canRunIncremental
            let maxWaitSeconds = max(1, Int(maxDeferralDuration.components.seconds))
            if load.thermalState == .serious {
                deferReasonMessage = LocalizedMessage(
                    key: "radar.defer.thermal_bounded",
                    arguments: ["\(nextAttemptCount)", "\(maxDeferralAttempts)", "\(maxWaitSeconds)"],
                    fallback: "设备散热负载较高，已错峰等待（第 \(nextAttemptCount)/\(maxDeferralAttempts) 次），降温或满 \(maxWaitSeconds) 秒将自动温和复扫"
                )
            } else if let pct = load.cpuUsagePercent {
                deferReasonMessage = LocalizedMessage(
                    key: "radar.defer.cpu_percent_bounded",
                    arguments: ["\(pct)", "\(nextAttemptCount)", "\(maxDeferralAttempts)", "\(maxWaitSeconds)"],
                    fallback: "当前系统 CPU 较忙（\(pct)%），已错峰等待（第 \(nextAttemptCount)/\(maxDeferralAttempts) 次），空闲或满 \(maxWaitSeconds) 秒将自动温和复扫"
                )
            } else {
                deferReasonMessage = LocalizedMessage(
                    key: "radar.defer.busy_bounded",
                    arguments: ["\(nextAttemptCount)", "\(maxDeferralAttempts)", "\(maxWaitSeconds)"],
                    fallback: "当前系统较忙，已错峰等待（第 \(nextAttemptCount)/\(maxDeferralAttempts) 次），空闲或满 \(maxWaitSeconds) 秒将自动温和复扫"
                )
            }
            return

        case .proceed, .forceCatchUp:
            break
        }

        clearHighLoadDeferralState()
        pendingChangeDetected = false
        firstDirtyAt = nil
        lastDirtyAt = nil

        if canRunIncremental, let previous = latestSnapshot {
            let branches = pendingDirtyBranches
            pendingDirtyBranches.removeAll(keepingCapacity: true)
            triggerIncrementalScan(previous: previous, dirtyBranches: branches)
        } else {
            pendingDirtyBranches.removeAll(keepingCapacity: true)
            eventGapOccurred = false
            triggerFullScan(isBaseline: false)
        }
    }

    private func markEventGapOccurred() {
        eventGapOccurred = true
        pendingDirtyBranches.removeAll(keepingCapacity: true)
        if deferredDueToHighLoad && deferredScopeWasIncremental {
            clearHighLoadDeferralState()
        }
    }

    private func clearHighLoadDeferralState() {
        deferredDueToHighLoad = false
        waitingForFullRescanCooldown = false
        deferredAttemptCount = 0
        deferReasonMessage = nil
        deferredSince = nil
        lastHighLoadCheckAt = nil
        deferredScopeWasIncremental = false
    }

    private func mergeHotPaths(_ counts: [String: Int], rootPath: String) {
        let now = Date()
        var byPath = Dictionary(uniqueKeysWithValues: hotDirectories.map { ($0.relativePath, $0) })
        for (relative, added) in counts {
            if let existing = byPath[relative] {
                byPath[relative] = HotWriteDirectory(
                    id: relative,
                    relativePath: relative,
                    displayPath: existing.displayPath,
                    eventCount: existing.eventCount + added,
                    lastSeenAt: now
                )
            } else {
                byPath[relative] = HotWriteDirectory(
                    id: relative,
                    relativePath: relative,
                    displayPath: Self.formatDisplayPath(relativePath: relative, rootPath: rootPath),
                    eventCount: added,
                    lastSeenAt: now
                )
            }
        }
        // 只保留最近活跃的前 12 个 ≤maxDepth 层热点目录
        hotDirectories = byPath.values
            .sorted { lhs, rhs in
                if lhs.lastSeenAt != rhs.lastSeenAt { return lhs.lastSeenAt > rhs.lastSeenAt }
                return lhs.eventCount > rhs.eventCount
            }
            .prefix(12)
            .map { $0 }
    }

    /// 判断给定系统负载下是否应先错峰等待（单次负载维度，供单元测试验证阈值与迟滞恢复逻辑）。
    static func shouldDeferAutoRescan(load: SystemLoadSnapshot, currentlyDeferred: Bool) -> Bool {
        currentlyDeferred ? !load.shouldResumeDeferredRescan() : load.shouldDeferBackgroundRescan()
    }

    /// 综合系统负载、已连续错峰次数与累计等待时长，判定本次自动复扫应立即放行、继续错峰、临界热保护挂起，还是强制兜底执行一轮。
    /// - 临界过热（`.critical`）不适用防饿死强制兜底，保留待扫状态直至设备降温后自动恢复；
    /// - CPU 持续高负载与 `.serious` 普通热压力遵循 `maxDeferralAttempts` / `maxDeferralDuration` 双上限防饿死。
    static func evaluateAutoRescanDeferral(
        load: SystemLoadSnapshot,
        currentlyDeferred: Bool,
        consecutiveDeferrals: Int,
        elapsedSinceFirstDeferral: Duration,
        maxDeferralAttempts: Int = defaultMaxDeferralAttempts,
        maxDeferralDuration: Duration = defaultMaxDeferralDuration
    ) -> AutoRescanDeferralDecision {
        if load.thermalState == .critical {
            return .holdCriticalThermal
        }
        guard shouldDeferAutoRescan(load: load, currentlyDeferred: currentlyDeferred) else {
            return .proceed
        }
        let attemptCap = max(1, maxDeferralAttempts)
        if currentlyDeferred && (consecutiveDeferrals >= attemptCap || elapsedSinceFirstDeferral >= maxDeferralDuration) {
            return .forceCatchUp
        }
        return .deferWait(nextAttemptCount: max(0, consecutiveDeferrals) + 1)
    }

    /// 局部增量复扫（在 `.background` 能效核上温和运行）：仅重扫 `FSEvents` 捕获的脏目录分支。
    private func triggerIncrementalScan(previous: CompactVolumeSnapshot, dirtyBranches: Set<String>) {
        guard let target else { return }
        let token = UUID()
        generation = token
        visitedEntries = 0
        phase = .scanningDelta
        let started = ContinuousClock.now
        let runIncremental = captureIncrementalScan

        scanTask?.cancel()
        scanTask = Task { [weak self] in
            let worker = Task.detached(priority: .background) { [weak self] in
                try await runIncremental(target, previous, dirtyBranches) { [weak self] count in
                    Task { @MainActor [weak self] in
                        guard let self, self.generation == token, self.isBusyScanning else { return }
                        self.visitedEntries = count
                    }
                }
            }
            let result = await withTaskCancellationHandler {
                await worker.result
            } onCancel: {
                worker.cancel()
            }
            guard let self, self.generation == token, !Task.isCancelled else { return }
            self.scanTask = nil
            let elapsed = ContinuousClock.now - started
            self.lastScanFinishedAt = ContinuousClock.now
            self.lastScanDuration = elapsed

            switch result {
            case let .success(.updated(snapshot, branchCount)):
                self.visitedEntries = snapshot.visitedEntries
                self.lastScanMode = .incremental(branchCount: branchCount)
                self.lastScanElapsedMilliseconds = Self.milliseconds(from: elapsed)
                self.applyScannedSnapshot(snapshot, isBaseline: false, rootPath: target.rootPath)
                self.phase = .monitoring

            case .success(.requiresFullRescan):
                self.triggerFullScan(isBaseline: false)

            case let .failure(error):
                if case SpaceGuardError.cancelled = error {
                    self.phase = self.isRunning ? .monitoring : .idle
                } else {
                    self.detachSignals()
                    self.phase = .failed(
                        LocalizedMessage(
                            key: "radar.error.incremental_failed",
                            arguments: [error.localizedDescription],
                            fallback: "局部复扫失败：\(error.localizedDescription)"
                        )
                    )
                }
            }
        }
    }

    private func triggerFullScan(isBaseline: Bool) {
        guard let target else { return }
        let token = UUID()
        generation = token
        let depth = activeDepth
        visitedEntries = 0
        phase = isBaseline ? .buildingBaseline : .scanningDelta
        let started = ContinuousClock.now
        let capture = captureScan

        scanTask?.cancel()
        scanTask = Task { [weak self] in
            let worker = Task.detached(priority: .background) { [weak self] in
                try await capture(target, depth) { [weak self] count in
                    Task { @MainActor [weak self] in
                        guard let self, self.generation == token, self.isBusyScanning else { return }
                        self.visitedEntries = count
                    }
                }
            }
            let result = await withTaskCancellationHandler {
                await worker.result
            } onCancel: {
                worker.cancel()
            }
            guard let self, self.generation == token, !Task.isCancelled else { return }
            self.scanTask = nil
            let elapsed = ContinuousClock.now - started
            self.lastScanFinishedAt = ContinuousClock.now
            self.lastScanDuration = elapsed

            switch result {
            case let .success(snapshot):
                self.visitedEntries = snapshot.visitedEntries
                self.lastScanMode = isBaseline ? .fullBaseline : .fullRescan
                self.lastScanElapsedMilliseconds = Self.milliseconds(from: elapsed)
                self.applyScannedSnapshot(snapshot, isBaseline: isBaseline, rootPath: target.rootPath)
                self.phase = .monitoring

            case let .failure(error):
                if case SpaceGuardError.cancelled = error {
                    self.phase = self.isRunning ? .monitoring : .idle
                } else {
                    self.detachSignals()
                    self.phase = .failed(
                        LocalizedMessage(
                            key: "radar.error.scan_failed",
                            arguments: [error.localizedDescription],
                            fallback: "扫描失败：\(error.localizedDescription)"
                        )
                    )
                }
            }
        }
    }

    /// 应用最新扫描快照（包内公开以供单元测试直接驱动多轮增长、标记与复现流程）。
    func applyScannedSnapshot(_ snapshot: CompactVolumeSnapshot, isBaseline: Bool, rootPath: String) {
        latestSnapshot = snapshot
        if isBaseline || baselineSnapshot == nil {
            baselineSnapshot = snapshot
            acknowledgedBaselineByPath.removeAll()
            restoredFromPersistence = false
            summary = Self.evaluateCompactChanges(
                current: snapshot,
                baseline: snapshot,
                thresholdBytes: preferences.burstThresholdBytes,
                rootPath: rootPath,
                acknowledgedBaselines: acknowledgedBaselineByPath
            )
        } else if let baseline = baselineSnapshot {
            Self.ratchetAcknowledgedBaselines(&acknowledgedBaselineByPath, snapshot: snapshot)
            let evaluated = Self.evaluateCompactChanges(
                current: snapshot,
                baseline: baseline,
                thresholdBytes: preferences.burstThresholdBytes,
                rootPath: rootPath,
                acknowledgedBaselines: acknowledgedBaselineByPath
            )
            summary = evaluated
            recordNewBurstAlerts(from: evaluated)
        }
        persistCurrentState(synchronously: false)
    }

    private func persistCurrentState(synchronously: Bool, wasMonitoringOverride: Bool? = nil) {
        guard let target, let baseline = baselineSnapshot, let latest = latestSnapshot else {
            return
        }
        let monitoringFlag = wasMonitoringOverride ?? (isRunning && phase != .paused)
        let payload = PersistedBurstRadarState(
            targetRootPath: target.rootPath,
            targetVolumeUUID: target.volumeUUID,
            targetRootIdentity: target.rootIdentity,
            activeDepth: activeDepth,
            baselineSnapshot: baseline,
            latestSnapshot: latest,
            acknowledgedBaselineByPath: acknowledgedBaselineByPath,
            alertTimeline: Array(alertTimeline.prefix(100)),
            lastAlertDeltaByPath: lastAlertDeltaByPath,
            wasMonitoring: monitoringFlag
        )
        if synchronously {
            stateStore.saveSynchronously(payload)
        } else {
            stateStore.saveAsync(payload)
        }
    }

    private static func matchesPersistedVolume(
        target: VolumeScanTarget,
        saved: PersistedBurstRadarState
    ) -> Bool {
        guard target.rootPath == saved.targetRootPath else { return false }
        if let savedUUID = saved.targetVolumeUUID, let targetUUID = target.volumeUUID {
            return savedUUID == targetUUID
        }
        return target.rootIdentity == saved.targetRootIdentity
    }

    private static func ancestorPaths(of relativePath: String) -> Set<String> {
        var result = Set<String>()
        var current = relativePath
        while let slash = current.lastIndex(of: "/") {
            current = String(current[..<slash])
            result.insert(current)
        }
        return result
    }

    private static func clampedAdd(_ lhs: Int64, _ rhs: Int64) -> Int64 {
        let (sum, overflow) = lhs.addingReportingOverflow(rhs)
        if overflow {
            return rhs > 0 ? Int64.max : 0
        }
        return sum
    }

    private static func milliseconds(from duration: Duration) -> Int {
        let components = duration.components
        let ms = components.seconds * 1_000 + components.attoseconds / 1_000_000_000_000_000
        return Int(max(1, min(Int64(Int.max), ms)))
    }

    private func recordNewBurstAlerts(from evaluated: BurstRadarComparisonSummary) {
        let stepBytes = max(Int64(10_000_000), preferences.burstThresholdBytes / 4)
        for item in evaluated.burstAlerts {
            let previousDelta = lastAlertDeltaByPath[item.relativePath] ?? 0
            // 首次突破阈值，或较上次告警又新增 ≥ 1/4 阈值时追加一条新告警，避免重复刷屏
            if previousDelta == 0 || item.deltaBytes >= previousDelta + stepBytes {
                lastAlertDeltaByPath[item.relativePath] = item.deltaBytes
                alertTimeline.insert(
                    BurstAlertRecord(
                        detectedAt: evaluated.latestAt,
                        relativePath: item.relativePath,
                        displayPath: item.displayPath,
                        depth: item.depth,
                        deltaBytes: item.deltaBytes,
                        isNewDirectory: item.isNewDirectory
                    ),
                    at: 0
                )
            }
        }
        if alertTimeline.count > 100 {
            alertTimeline.removeLast(alertTimeline.count - 100)
        }
        // 限制历史告警水位字典规模，避免长跑后字典键无限增长
        if lastAlertDeltaByPath.count > 256 {
            let activePaths = Set(alertTimeline.map(\.relativePath))
            lastAlertDeltaByPath = lastAlertDeltaByPath.filter { activePaths.contains($0.key) }
        }
    }
}
