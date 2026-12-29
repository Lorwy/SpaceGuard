import Foundation
@testable import SpaceGuardApp
import SpaceGuardCore
@testable import SpaceGuardScanner
import XCTest

@MainActor
final class BurstRadarMonitorTests: XCTestCase {
    func testRadarPreferencesDefaultsPersistenceAndClamping() {
        let store = InMemoryRadarPreferencesStore()
        let prefs = RadarPreferences(store: store)

        XCTAssertEqual(prefs.maxDepth, 5)
        XCTAssertEqual(prefs.burstThresholdMB, 100)
        XCTAssertEqual(prefs.burstThresholdBytes, 100_000_000)

        prefs.maxDepth = 99
        XCTAssertEqual(prefs.maxDepth, 8)
        prefs.maxDepth = 0
        XCTAssertEqual(prefs.maxDepth, 1)
        prefs.maxDepth = 4
        XCTAssertEqual(store.loadMaxDepth(), 4)

        prefs.burstThresholdMB = 250
        XCTAssertEqual(prefs.burstThresholdMB, 250)
        XCTAssertEqual(prefs.burstThresholdBytes, 250_000_000)
        XCTAssertEqual(store.loadBurstThresholdMB(), 250)

        // 从同一存储重建应读出持久化配置
        let reloaded = RadarPreferences(store: store)
        XCTAssertEqual(reloaded.maxDepth, 4)
        XCTAssertEqual(reloaded.burstThresholdMB, 250)
    }

    func testVolumeRootSignalsRollUpPathEnforcesMaxDepth() {
        let root = VolumeScanTarget.startupData

        // 超过 5 层应严格截断到第 5 层目录
        let deepPath = "/System/Volumes/Data/Users/lorwy/Library/Caches/com.acme.app/Sub1/Sub2/file.bin"
        XCTAssertEqual(
            VolumeRootSignals.rollUpPath(deepPath, rootPath: root, maxDepth: 5),
            "Users/lorwy/Library/Caches/com.acme.app"
        )

        // 若设置页改为 3 层，则归并到第 3 层
        XCTAssertEqual(
            VolumeRootSignals.rollUpPath(deepPath, rootPath: root, maxDepth: 3),
            "Users/lorwy/Library"
        )

        // 浅层文件归并到父目录
        XCTAssertEqual(
            VolumeRootSignals.rollUpPath("/System/Volumes/Data/Users/lorwy/test.log", rootPath: root, maxDepth: 5),
            "Users/lorwy"
        )
    }

    func testEvaluateChangesDetectsBurstGrowthNewDirsAndReactsToThresholdUpdate() {
        let volUUID = UUID()
        let rootID = FileIdentity(volumeID: 1, fileID: 2)
        let t1 = Date(timeIntervalSince1970: 1_765_000_000)
        let t2 = t1.addingTimeInterval(30)

        let baseline = CompactVolumeSnapshot(
            volumeUUID: volUUID,
            rootIdentity: rootID,
            rootPath: VolumeScanTarget.startupData,
            depth: 5,
            startedAt: t1,
            finishedAt: t1,
            rootObservedBytes: 500_000_000,
            directoryBytes: [
                "Users/lorwy/Library/Caches/BigApp": 100_000_000,
                "Users/lorwy/Library/Logs/SmallApp": 10_000_000
            ],
            visitedEntries: 100
        )

        let current = CompactVolumeSnapshot(
            volumeUUID: volUUID,
            rootIdentity: rootID,
            rootPath: VolumeScanTarget.startupData,
            depth: 5,
            startedAt: t2,
            finishedAt: t2,
            rootObservedBytes: 760_000_000,
            directoryBytes: [
                "Users/lorwy/Library/Caches/BigApp": 280_000_000,   // +180 MB（暴增）
                "Users/lorwy/Library/Logs/SmallApp": 30_000_000,    // +20 MB（普通增长）
                "Users/lorwy/Downloads/NewModel": 60_000_000        // 新出现 60 MB
            ],
            visitedEntries: 120
        )

        let summary100 = BurstRadarMonitorSession.evaluateCompactChanges(
            current: current,
            baseline: baseline,
            thresholdBytes: 100_000_000,
            rootPath: VolumeScanTarget.startupData
        )

        XCTAssertEqual(summary100.rootNetBytes, 260_000_000)
        XCTAssertEqual(summary100.scannedDepth, 5)
        XCTAssertEqual(summary100.burstAlerts.count, 1)
        XCTAssertEqual(summary100.items.first?.displayPath, "/Users/lorwy/Library/Caches/BigApp")
        XCTAssertEqual(summary100.items.first?.depth, 5)
        XCTAssertEqual(summary100.items.first?.isBurstAlert, true)

        // 把阈值调低到 50 MB 后，新出现的 60 MB 目录也应命中暴增告警
        let summary50 = BurstRadarMonitorSession.evaluateCompactChanges(
            current: current,
            baseline: baseline,
            thresholdBytes: 50_000_000,
            rootPath: VolumeScanTarget.startupData
        )
        XCTAssertEqual(summary50.burstAlerts.count, 2)
    }

    func testV1SidebarDestinationsIncludeFiveCorePages() {
        XCTAssertEqual(
            AppDestination.v1SidebarDestinations,
            [.overview, .growth, .reclaim, .uninstall, .leftovers, .clean, .menuBar]
        )
    }

    func testEvaluateCompactChangesCapsDisplayedItemsWhilePreservingTotalCount() {
        let rootID = FileIdentity(volumeID: 1, fileID: 2)
        let t1 = Date(timeIntervalSince1970: 1_765_000_000)
        let t2 = t1.addingTimeInterval(20)
        var currentDirs: [String: Int64] = [:]
        for idx in 0..<400 {
            currentDirs["Users/lorwy/Dir\(idx)"] = Int64(idx + 1) * 1_000_000
        }
        let baseline = CompactVolumeSnapshot(
            volumeUUID: UUID(),
            rootIdentity: rootID,
            rootPath: VolumeScanTarget.startupData,
            depth: 5,
            startedAt: t1,
            finishedAt: t1,
            rootObservedBytes: 0,
            directoryBytes: [:],
            visitedEntries: 10
        )
        let current = CompactVolumeSnapshot(
            volumeUUID: baseline.volumeUUID,
            rootIdentity: rootID,
            rootPath: VolumeScanTarget.startupData,
            depth: 5,
            startedAt: t2,
            finishedAt: t2,
            rootObservedBytes: 100_000_000_000,
            directoryBytes: currentDirs,
            visitedEntries: 400
        )

        let summary = BurstRadarMonitorSession.evaluateCompactChanges(
            current: current,
            baseline: baseline,
            thresholdBytes: 100_000_000,
            rootPath: VolumeScanTarget.startupData
        )
        XCTAssertEqual(summary.totalGrowingCount, 400)
        XCTAssertEqual(summary.items.count, BurstRadarComparisonSummary.maxDisplayedItems)
        XCTAssertEqual(summary.items.first?.relativePath, "Users/lorwy/Dir399")
        XCTAssertEqual(summary.items.first?.isBurstAlert, true)
    }

    func testSystemLoadDeferralHysteresisAndThermalBackoff() {
        // 正常中低载（60%，低于 75% 触发线与 65% 恢复线）不推迟
        let calm = SystemLoadSnapshot(cpuUsageRatio: 0.60, thermalState: .nominal, isLowPowerMode: false)
        XCTAssertFalse(BurstRadarMonitorSession.shouldDeferAutoRescan(load: calm, currentlyDeferred: false))
        XCTAssertFalse(BurstRadarMonitorSession.shouldDeferAutoRescan(load: calm, currentlyDeferred: true))
        XCTAssertEqual(calm.recommendedPacingMicroseconds, 1_000)

        // CPU 持续高负载（≥75%）触发自动错峰推迟
        let busy = SystemLoadSnapshot(cpuUsageRatio: 0.82, thermalState: .nominal, isLowPowerMode: false)
        XCTAssertTrue(BurstRadarMonitorSession.shouldDeferAutoRescan(load: busy, currentlyDeferred: false))
        XCTAssertTrue(BurstRadarMonitorSession.shouldDeferAutoRescan(load: busy, currentlyDeferred: true))
        XCTAssertGreaterThanOrEqual(busy.recommendedPacingMicroseconds, 6_000)

        // 迟滞区间（70%，介于 65% 和 75% 之间）：尚未推迟时可扫，已经推迟时继续等待直到 <65%
        let hysteresis = SystemLoadSnapshot(cpuUsageRatio: 0.70, thermalState: .nominal, isLowPowerMode: false)
        XCTAssertFalse(BurstRadarMonitorSession.shouldDeferAutoRescan(load: hysteresis, currentlyDeferred: false))
        XCTAssertTrue(BurstRadarMonitorSession.shouldDeferAutoRescan(load: hysteresis, currentlyDeferred: true))
        XCTAssertEqual(hysteresis.recommendedPacingMicroseconds, 3_000)

        // 严重过热时即便 CPU 只有 20% 也先触发错峰，但受兜底上限约束不会无限饿死
        let hot = SystemLoadSnapshot(cpuUsageRatio: 0.20, thermalState: .serious, isLowPowerMode: false)
        XCTAssertTrue(BurstRadarMonitorSession.shouldDeferAutoRescan(load: hot, currentlyDeferred: false))
        XCTAssertTrue(BurstRadarMonitorSession.shouldDeferAutoRescan(load: hot, currentlyDeferred: true))
        XCTAssertEqual(hot.recommendedPacingMicroseconds, 8_000)

        // 验证连续错峰次数与累计时长兜底：达到任一上限即返回 forceCatchUp
        XCTAssertEqual(
            BurstRadarMonitorSession.evaluateAutoRescanDeferral(
                load: busy,
                currentlyDeferred: false,
                consecutiveDeferrals: 0,
                elapsedSinceFirstDeferral: .zero,
                maxDeferralAttempts: 6,
                maxDeferralDuration: .seconds(90)
            ),
            .deferWait(nextAttemptCount: 1)
        )
        XCTAssertEqual(
            BurstRadarMonitorSession.evaluateAutoRescanDeferral(
                load: busy,
                currentlyDeferred: true,
                consecutiveDeferrals: 5,
                elapsedSinceFirstDeferral: .seconds(50),
                maxDeferralAttempts: 6,
                maxDeferralDuration: .seconds(90)
            ),
            .deferWait(nextAttemptCount: 6)
        )
        XCTAssertEqual(
            BurstRadarMonitorSession.evaluateAutoRescanDeferral(
                load: busy,
                currentlyDeferred: true,
                consecutiveDeferrals: 6,
                elapsedSinceFirstDeferral: .seconds(60),
                maxDeferralAttempts: 6,
                maxDeferralDuration: .seconds(90)
            ),
            .forceCatchUp
        )
        // 即使错峰次数未满，只要累计等待达到 maxDeferralDuration（普通热压力 .serious）也必定兜底复扫
        XCTAssertEqual(
            BurstRadarMonitorSession.evaluateAutoRescanDeferral(
                load: hot,
                currentlyDeferred: true,
                consecutiveDeferrals: 2,
                elapsedSinceFirstDeferral: .seconds(90),
                maxDeferralAttempts: 6,
                maxDeferralDuration: .seconds(90)
            ),
            .forceCatchUp
        )

        // 临界过热（.critical）独立挂起，绝不因次数或时长上限强行触发复扫
        let critical = SystemLoadSnapshot(cpuUsageRatio: 0.25, thermalState: .critical, isLowPowerMode: false)
        XCTAssertEqual(
            BurstRadarMonitorSession.evaluateAutoRescanDeferral(
                load: critical,
                currentlyDeferred: true,
                consecutiveDeferrals: 20,
                elapsedSinceFirstDeferral: .seconds(600),
                maxDeferralAttempts: 6,
                maxDeferralDuration: .seconds(90)
            ),
            .holdCriticalThermal
        )

        // 真实内核采样器不应崩溃，返回合法区间
        let live = SystemLoadMonitor().sample()
        if let ratio = live.cpuUsageRatio {
            XCTAssertGreaterThanOrEqual(ratio, 0.0)
            XCTAssertLessThanOrEqual(ratio, 1.0)
        }
    }

    func testCriticalThermalHoldsUntilCooledThenAutoResumes() async throws {
        final class MutableLoadSampler: SystemLoadSampling, @unchecked Sendable {
            private let lock = NSLock()
            private var current: SystemLoadSnapshot
            init(_ initial: SystemLoadSnapshot) { self.current = initial }
            func set(_ next: SystemLoadSnapshot) {
                lock.lock()
                current = next
                lock.unlock()
            }
            func sample() -> SystemLoadSnapshot {
                lock.lock()
                defer { lock.unlock() }
                return current
            }
        }
        actor ScanCounter {
            var incrementalCalls = 0
            func recordIncremental() { incrementalCalls += 1 }
        }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SpaceGuardCriticalThermalTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let sampler = MutableLoadSampler(
            SystemLoadSnapshot(cpuUsageRatio: 0.30, thermalState: .critical, isLowPowerMode: false)
        )
        let counter = ScanCounter()
        let makeSnapshot: @Sendable (VolumeScanTarget, Int) -> CompactVolumeSnapshot = { target, depth in
            CompactVolumeSnapshot(
                volumeUUID: target.volumeUUID,
                rootIdentity: target.rootIdentity,
                rootPath: target.rootPath,
                depth: depth,
                startedAt: Date(),
                finishedAt: Date(),
                rootObservedBytes: 1_000_000,
                directoryBytes: ["Sub": 1_000_000],
                visitedEntries: 10
            )
        }

        let session = BurstRadarMonitorSession(
            preferences: RadarPreferences(store: InMemoryRadarPreferencesStore()),
            supportURL: nil,
            stateStore: InMemoryBurstRadarStateStore(),
            debounceSeconds: .seconds(5),
            minIncrementalCooldownSeconds: .zero,
            minFullRescanCooldownSeconds: .zero,
            highLoadRetryInterval: .seconds(10),
            maxDeferralAttempts: 2,
            maxDeferralDuration: .seconds(30),
            systemLoadMonitor: sampler,
            captureScan: { target, depth, _ in makeSnapshot(target, depth) },
            captureIncrementalScan: { target, previous, branches, _ in
                await counter.recordIncremental()
                return .updated(snapshot: makeSnapshot(target, previous.depth), rescannedBranchCount: branches.count)
            }
        )

        session.chooseVolume(tempDir)
        session.start()
        for _ in 0..<50 where session.phase != .monitoring {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(session.phase, .monitoring)

        let t0 = ContinuousClock.now
        session.enqueueDirtyBranchForTesting("Sub", at: t0)

        // 持续临界过热超过次数上限（2 次）与时长上限（30 秒），始终挂起保留待扫状态而不强扫
        for offset in [10, 20, 30, 50, 120] {
            session.tick(now: t0.advanced(by: .seconds(offset)))
            XCTAssertTrue(session.deferredDueToHighLoad)
            XCTAssertEqual(session.deferredAttemptCount, 0)
            XCTAssertEqual(session.deferReasonMessage?.key, "radar.defer.thermal_critical")
        }
        let whileCritical = await counter.incrementalCalls
        XCTAssertEqual(whileCritical, 0)

        // 降温回落至正常状态后，下一次检查立即自动恢复并完成待扫复扫
        sampler.set(SystemLoadSnapshot(cpuUsageRatio: 0.30, thermalState: .nominal, isLowPowerMode: false))
        session.tick(now: t0.advanced(by: .seconds(130)))
        XCTAssertFalse(session.deferredDueToHighLoad)
        for _ in 0..<50 {
            let calls = await counter.incrementalCalls
            if calls >= 1 && session.phase == .monitoring { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let afterCooling = await counter.incrementalCalls
        XCTAssertEqual(afterCooling, 1)
        session.stop()
    }

    func testIncrementalDeferralUpgradingToFullRescanHonorsFullCooldownAndResetsDeferralTimer() async throws {
        struct ConstantLoadSampler: SystemLoadSampling {
            let snapshot: SystemLoadSnapshot
            func sample() -> SystemLoadSnapshot { snapshot }
        }
        actor ScanCounter {
            var fullCalls = 0
            var incrementalCalls = 0
            func recordFull() { fullCalls += 1 }
            func recordIncremental() { incrementalCalls += 1 }
        }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SpaceGuardGapCooldownTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let counter = ScanCounter()
        let makeSnapshot: @Sendable (VolumeScanTarget, Int) -> CompactVolumeSnapshot = { target, depth in
            CompactVolumeSnapshot(
                volumeUUID: target.volumeUUID,
                rootIdentity: target.rootIdentity,
                rootPath: target.rootPath,
                depth: depth,
                startedAt: Date(),
                finishedAt: Date(),
                rootObservedBytes: 1_000_000,
                directoryBytes: ["Sub": 1_000_000],
                visitedEntries: 10
            )
        }

        let session = BurstRadarMonitorSession(
            preferences: RadarPreferences(store: InMemoryRadarPreferencesStore()),
            supportURL: nil,
            stateStore: InMemoryBurstRadarStateStore(),
            debounceSeconds: .seconds(5),
            minIncrementalCooldownSeconds: .seconds(15),
            minFullRescanCooldownSeconds: .seconds(180),
            highLoadRetryInterval: .seconds(10),
            maxDeferralAttempts: 3,
            maxDeferralDuration: .seconds(90),
            systemLoadMonitor: ConstantLoadSampler(
                snapshot: SystemLoadSnapshot(cpuUsageRatio: 0.88, thermalState: .nominal, isLowPowerMode: false)
            ),
            captureScan: { target, depth, _ in
                await counter.recordFull()
                return makeSnapshot(target, depth)
            },
            captureIncrementalScan: { target, previous, branches, _ in
                await counter.recordIncremental()
                return .updated(snapshot: makeSnapshot(target, previous.depth), rescannedBranchCount: branches.count)
            }
        )

        session.chooseVolume(tempDir)
        session.start()
        for _ in 0..<50 where session.phase != .monitoring {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(session.phase, .monitoring)
        let baselineFullCalls = await counter.fullCalls
        XCTAssertEqual(baselineFullCalls, 1)

        // 1. 设最近完成时间为 t0，t0+20s 时满足增量冷却（15s），开始增量 CPU 错峰
        let t0 = ContinuousClock.now
        session.setLastScanFinishedAtForTesting(t0)
        session.enqueueDirtyBranchForTesting("Sub", at: t0.advanced(by: .seconds(10)))
        session.tick(now: t0.advanced(by: .seconds(20)))
        XCTAssertTrue(session.deferredDueToHighLoad)
        XCTAssertFalse(session.waitingForFullRescanCooldown)
        XCTAssertEqual(session.deferredAttemptCount, 1)
        XCTAssertEqual(session.deferReasonMessage?.key, "radar.defer.cpu_percent_bounded")

        // 2. 增量错峰期间发生事件缺口升级为整卷复扫：原增量错峰计时立刻清零，冷却期内准确显示整卷冷却状态且不提前扫
        session.enqueueEventGapForTesting(at: t0.advanced(by: .seconds(25)))
        XCTAssertFalse(session.deferredDueToHighLoad)
        XCTAssertEqual(session.deferredAttemptCount, 0)

        session.tick(now: t0.advanced(by: .seconds(120)))
        XCTAssertFalse(session.deferredDueToHighLoad)
        XCTAssertTrue(session.waitingForFullRescanCooldown)
        XCTAssertEqual(session.deferReasonMessage?.key, "radar.defer.full_rescan_cooldown")
        let fullDuringCooldown = await counter.fullCalls
        XCTAssertEqual(fullDuringCooldown, 1)

        // 3. 180 秒整卷冷却期满后（t0+185s），不得把之前的冷却时间算作 CPU 错峰期限，应从第 1 次重新开始错峰计时
        session.tick(now: t0.advanced(by: .seconds(185)))
        XCTAssertFalse(session.waitingForFullRescanCooldown)
        XCTAssertTrue(session.deferredDueToHighLoad)
        XCTAssertEqual(session.deferredAttemptCount, 1)
        XCTAssertEqual(session.deferReasonMessage?.key, "radar.defer.cpu_percent_bounded")
        let fullRightAfterCooldown = await counter.fullCalls
        XCTAssertEqual(fullRightAfterCooldown, 1)

        // 4. 在新整卷错峰窗口内再经 2 次（达上限 3 次）后第 4 次必扫一轮整卷
        session.tick(now: t0.advanced(by: .seconds(195)))
        XCTAssertEqual(session.deferredAttemptCount, 2)
        session.tick(now: t0.advanced(by: .seconds(205)))
        XCTAssertEqual(session.deferredAttemptCount, 3)
        session.tick(now: t0.advanced(by: .seconds(215)))
        XCTAssertFalse(session.deferredDueToHighLoad)

        for _ in 0..<50 {
            let calls = await counter.fullCalls
            if calls >= 2 && session.phase == .monitoring { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let fullAfterCatchUp = await counter.fullCalls
        let incCalls = await counter.incrementalCalls
        XCTAssertEqual(fullAfterCatchUp, 2)
        XCTAssertEqual(incCalls, 0)
        session.stop()
    }

    func testSustainedHighCPUDefersUpToCapThenForcesCatchUpScan() async throws {
        struct ConstantLoadSampler: SystemLoadSampling {
            let snapshot: SystemLoadSnapshot
            func sample() -> SystemLoadSnapshot { snapshot }
        }
        actor ScanCounter {
            var incrementalCalls = 0
            func recordIncremental() { incrementalCalls += 1 }
        }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SpaceGuardDeferralCapTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let counter = ScanCounter()
        let makeSnapshot: @Sendable (VolumeScanTarget, Int) -> CompactVolumeSnapshot = { target, depth in
            CompactVolumeSnapshot(
                volumeUUID: target.volumeUUID,
                rootIdentity: target.rootIdentity,
                rootPath: target.rootPath,
                depth: depth,
                startedAt: Date(),
                finishedAt: Date(),
                rootObservedBytes: 1_000_000,
                directoryBytes: ["Sub": 1_000_000],
                visitedEntries: 10
            )
        }

        let store = InMemoryRadarPreferencesStore()
        let prefs = RadarPreferences(store: store)
        let session = BurstRadarMonitorSession(
            preferences: prefs,
            supportURL: nil,
            stateStore: InMemoryBurstRadarStateStore(),
            debounceSeconds: .seconds(5),
            minIncrementalCooldownSeconds: .zero,
            minFullRescanCooldownSeconds: .zero,
            highLoadRetryInterval: .seconds(10),
            maxDeferralAttempts: 3,
            maxDeferralDuration: .seconds(90),
            systemLoadMonitor: ConstantLoadSampler(
                snapshot: SystemLoadSnapshot(cpuUsageRatio: 0.88, thermalState: .nominal, isLowPowerMode: false)
            ),
            captureScan: { target, depth, _ in
                makeSnapshot(target, depth)
            },
            captureIncrementalScan: { target, previous, branches, _ in
                await counter.recordIncremental()
                return .updated(snapshot: makeSnapshot(target, previous.depth), rescannedBranchCount: branches.count)
            }
        )

        session.chooseVolume(tempDir)
        session.start()
        for _ in 0..<50 where session.phase != .monitoring {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(session.phase, .monitoring)

        let t0 = ContinuousClock.now
        session.enqueueDirtyBranchForTesting("Sub", at: t0)

        // 连续 3 次高负载检测均应错峰等待并累计次数，尚不触发复扫
        session.tick(now: t0.advanced(by: .seconds(10)))
        XCTAssertTrue(session.deferredDueToHighLoad)
        XCTAssertEqual(session.deferredAttemptCount, 1)
        XCTAssertEqual(session.deferReasonMessage?.key, "radar.defer.cpu_percent_bounded")

        session.tick(now: t0.advanced(by: .seconds(20)))
        XCTAssertTrue(session.deferredDueToHighLoad)
        XCTAssertEqual(session.deferredAttemptCount, 2)

        session.tick(now: t0.advanced(by: .seconds(30)))
        XCTAssertTrue(session.deferredDueToHighLoad)
        XCTAssertEqual(session.deferredAttemptCount, 3)
        let beforeCatchUp = await counter.incrementalCalls
        XCTAssertEqual(beforeCatchUp, 0)

        // 第 4 次检查（已满 3 次连续错峰上限）必须解除等待并执行一轮温和兜底复扫
        session.tick(now: t0.advanced(by: .seconds(40)))
        XCTAssertFalse(session.deferredDueToHighLoad)
        XCTAssertEqual(session.deferredAttemptCount, 0)

        for _ in 0..<50 {
            let calls = await counter.incrementalCalls
            if calls >= 1 && session.phase == .monitoring { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let afterCatchUp = await counter.incrementalCalls
        XCTAssertEqual(afterCatchUp, 1)

        // 验证时长兜底：即使只有 1 次错峰记录，累计等待满 90 秒后也立即触发兜底复扫
        let t1 = t0.advanced(by: .seconds(100))
        session.enqueueDirtyBranchForTesting("Sub", at: t1)
        session.tick(now: t1.advanced(by: .seconds(10)))
        XCTAssertTrue(session.deferredDueToHighLoad)
        XCTAssertEqual(session.deferredAttemptCount, 1)

        session.tick(now: t1.advanced(by: .seconds(105)))
        XCTAssertFalse(session.deferredDueToHighLoad)
        for _ in 0..<50 {
            let calls = await counter.incrementalCalls
            if calls >= 2 && session.phase == .monitoring { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let afterDurationCap = await counter.incrementalCalls
        XCTAssertEqual(afterDurationCap, 2)

        session.stop()
    }

    func testMergeAndPruneDirtyBranchesCollapsesNestedAndSiblingBurstsToAvoidFullRescan() {
        // 同一父目录下突发 80 个第 5 层子目录变更时，自动收敛到第 4 层父目录而非回退整卷重扫
        let siblingBurst = (0..<80).map { "Users/lorwy/Library/Caches/App\($0)" }
        let collapsed = BurstRadarMonitorSession.mergeAndPruneDirtyBranches(
            existing: ["Users/lorwy/Downloads/FileA"],
            incoming: siblingBurst,
            maxDepth: 5,
            maxBranches: 48
        )
        XCTAssertEqual(collapsed, [
            "Users/lorwy/Downloads/FileA",
            "Users/lorwy/Library/Caches"
        ])

        // 若分布在超过上限（48）个互不相关的 2 层目录，则安全返回 nil 触发整卷重扫
        let wideBurst = (0..<60).map { "Top\($0)/Sub\($0)/Leaf" }
        let overflowed = BurstRadarMonitorSession.mergeAndPruneDirtyBranches(
            existing: [],
            incoming: wideBurst,
            maxDepth: 5,
            maxBranches: 48
        )
        XCTAssertNil(overflowed)
    }

    func testEvaluateCompactChangesBoundedTopUsageMatchesExactTop120Order() {
        let rootID = FileIdentity(volumeID: 1, fileID: 2)
        let t1 = Date(timeIntervalSince1970: 1_765_000_000)
        var dirs: [String: Int64] = [:]
        // 构造 500 个目录，包含同字节数并列项以验证字典序稳定性
        for idx in 0..<500 {
            dirs[String(format: "Users/lorwy/Dir%03d", idx)] = Int64((idx % 200) + 1) * 1_000_000
        }
        let snapshot = CompactVolumeSnapshot(
            volumeUUID: UUID(),
            rootIdentity: rootID,
            rootPath: VolumeScanTarget.startupData,
            depth: 5,
            startedAt: t1,
            finishedAt: t1,
            rootObservedBytes: 100_000_000_000,
            directoryBytes: dirs,
            visitedEntries: 500
        )

        let summary = BurstRadarMonitorSession.evaluateCompactChanges(
            current: snapshot,
            baseline: snapshot,
            thresholdBytes: 100_000_000,
            rootPath: VolumeScanTarget.startupData
        )
        XCTAssertEqual(summary.topUsage.count, 120)

        let expectedTop120 = dirs.sorted { lhs, rhs in
            if lhs.value != rhs.value { return lhs.value > rhs.value }
            return lhs.key.utf8.lexicographicallyPrecedes(rhs.key.utf8)
        }.prefix(120).map(\.key)
        XCTAssertEqual(summary.topUsage.map(\.relativePath), expectedTop120)
    }

    func testAcknowledgeKnownAndDeletedRemovesFromListAndAlertsAndReappearsOnFutureGrowth() {
        let store = InMemoryRadarPreferencesStore()
        let prefs = RadarPreferences(store: store)
        prefs.burstThresholdMB = 100
        let session = BurstRadarMonitorSession(preferences: prefs, supportURL: nil)
        session.chooseVolume(URL(fileURLWithPath: VolumeScanTarget.startupData, isDirectory: true))

        let volUUID = UUID()
        let rootID = FileIdentity(volumeID: 1, fileID: 2)
        let t0 = Date(timeIntervalSince1970: 1_765_000_000)

        func snapshot(at offset: TimeInterval, dirs: [String: Int64], rootBytes: Int64) -> CompactVolumeSnapshot {
            CompactVolumeSnapshot(
                volumeUUID: volUUID,
                rootIdentity: rootID,
                rootPath: VolumeScanTarget.startupData,
                depth: 5,
                startedAt: t0.addingTimeInterval(offset),
                finishedAt: t0.addingTimeInterval(offset),
                rootObservedBytes: rootBytes,
                directoryBytes: dirs,
                visitedEntries: dirs.count
            )
        }

        // 1. 建立初始基线
        let base = snapshot(
            at: 0,
            dirs: [
                "Users/lorwy": 100_000_000,
                "Users/lorwy/Caches": 100_000_000,
                "Users/lorwy/Caches/BigApp": 100_000_000,
                "Users/lorwy/Caches/Sibling": 0
            ],
            rootBytes: 100_000_000
        )
        session.applyScannedSnapshot(base, isBaseline: true, rootPath: VolumeScanTarget.startupData)
        XCTAssertEqual(session.summary?.items.count, 0)

        // 2. BigApp 暴增 +150 MB，Sibling 增长 +30 MB
        let burst1 = snapshot(
            at: 10,
            dirs: [
                "Users/lorwy": 280_000_000,
                "Users/lorwy/Caches": 280_000_000,
                "Users/lorwy/Caches/BigApp": 250_000_000,
                "Users/lorwy/Caches/Sibling": 30_000_000
            ],
            rootBytes: 280_000_000
        )
        session.applyScannedSnapshot(burst1, isBaseline: false, rootPath: VolumeScanTarget.startupData)
        XCTAssertTrue(session.summary?.burstAlerts.contains(where: { $0.relativePath == "Users/lorwy/Caches/BigApp" }) == true)
        XCTAssertTrue(session.alertTimeline.contains(where: { $0.relativePath == "Users/lorwy/Caches/BigApp" }))

        // 3. 将 BigApp 标为「已知」：BigApp 立即从榜单与告警记录消失；且祖先链不重复刷屏，仅保留同级未确认的 Sibling (+30 MB)
        session.acknowledgeDirectory(relativePath: "Users/lorwy/Caches/BigApp", kind: .known)
        XCTAssertFalse(session.summary?.items.contains(where: { $0.relativePath == "Users/lorwy/Caches/BigApp" }) ?? true)
        XCTAssertFalse(session.alertTimeline.contains(where: { $0.relativePath == "Users/lorwy/Caches/BigApp" }))
        XCTAssertEqual(session.summary?.items.map(\.relativePath), ["Users/lorwy/Caches/Sibling"])
        XCTAssertEqual(session.summary?.items.first?.deltaBytes, 30_000_000)
        XCTAssertEqual(session.summary?.burstAlerts.count, 0)

        // 4. 随后 BigApp 再次暴增 +120 MB（达到 370 MB）-> 必须重新出现在榜单并再次写入告警记录！
        let burst2 = snapshot(
            at: 20,
            dirs: [
                "Users/lorwy": 400_000_000,
                "Users/lorwy/Caches": 400_000_000,
                "Users/lorwy/Caches/BigApp": 370_000_000,
                "Users/lorwy/Caches/Sibling": 30_000_000
            ],
            rootBytes: 400_000_000
        )
        session.applyScannedSnapshot(burst2, isBaseline: false, rootPath: VolumeScanTarget.startupData)
        let bigAppReappeared = session.summary?.items.first(where: { $0.relativePath == "Users/lorwy/Caches/BigApp" })
        XCTAssertEqual(bigAppReappeared?.deltaBytes, 120_000_000)
        XCTAssertEqual(bigAppReappeared?.isBurstAlert, true)
        XCTAssertTrue(session.alertTimeline.contains(where: { $0.relativePath == "Users/lorwy/Caches/BigApp" && $0.deltaBytes == 120_000_000 }))

        // 5. 用户去删除 BigApp 文件后标为「已删」，随后扫描测到 BigApp 降至 50 MB -> 水位自动下调至 50 MB 且保持隐藏
        session.acknowledgeDirectory(relativePath: "Users/lorwy/Caches/BigApp", kind: .deleted)
        XCTAssertFalse(session.summary?.items.contains(where: { $0.relativePath == "Users/lorwy/Caches/BigApp" }) ?? true)
        let afterDelete = snapshot(
            at: 30,
            dirs: [
                "Users/lorwy": 80_000_000,
                "Users/lorwy/Caches": 80_000_000,
                "Users/lorwy/Caches/BigApp": 50_000_000,
                "Users/lorwy/Caches/Sibling": 30_000_000
            ],
            rootBytes: 80_000_000
        )
        session.applyScannedSnapshot(afterDelete, isBaseline: false, rootPath: VolumeScanTarget.startupData)
        XCTAssertEqual(session.acknowledgedBaselineByPath["Users/lorwy/Caches/BigApp"], 50_000_000)
        XCTAssertFalse(session.summary?.items.contains(where: { $0.relativePath == "Users/lorwy/Caches/BigApp" }) ?? true)

        // 6. 删除之后 BigApp 又长了 +110 MB（从 50 MB 涨到 160 MB）-> 即使低于之前 370 MB 历史峰值，仍立刻重新出现并报警！
        let burstAfterDelete = snapshot(
            at: 40,
            dirs: [
                "Users/lorwy": 190_000_000,
                "Users/lorwy/Caches": 190_000_000,
                "Users/lorwy/Caches/BigApp": 160_000_000,
                "Users/lorwy/Caches/Sibling": 30_000_000
            ],
            rootBytes: 190_000_000
        )
        session.applyScannedSnapshot(burstAfterDelete, isBaseline: false, rootPath: VolumeScanTarget.startupData)
        let regrown = session.summary?.items.first(where: { $0.relativePath == "Users/lorwy/Caches/BigApp" })
        XCTAssertEqual(regrown?.deltaBytes, 110_000_000)
        XCTAssertEqual(regrown?.isBurstAlert, true)
        XCTAssertTrue(session.alertTimeline.contains(where: { $0.relativePath == "Users/lorwy/Caches/BigApp" && $0.deltaBytes == 110_000_000 }))

        // 7. 清除所有标记后，恢复按初始基线（100 MB）对比：160 - 100 = +60 MB
        session.clearAcknowledgments()
        XCTAssertEqual(session.acknowledgedDirectoryCount, 0)
        let restored = session.summary?.items.first(where: { $0.relativePath == "Users/lorwy/Caches/BigApp" })
        XCTAssertEqual(restored?.deltaBytes, 60_000_000)
    }

    func testEvaluateCompactChangesDeduplicatesRedundantAncestorChainAndPreservesDirectParentGrowth() {
        let volUUID = UUID()
        let rootID = FileIdentity(volumeID: 1, fileID: 2)
        let t1 = Date(timeIntervalSince1970: 1_765_000_000)
        let t2 = t1.addingTimeInterval(30)

        let baseline = CompactVolumeSnapshot(
            volumeUUID: volUUID,
            rootIdentity: rootID,
            rootPath: VolumeScanTarget.startupData,
            depth: 5,
            startedAt: t1,
            finishedAt: t1,
            rootObservedBytes: 1_000_000_000,
            directoryBytes: [
                "Users": 1_000_000_000,
                "Users/lorwy": 1_000_000_000,
                "Users/lorwy/Code": 800_000_000,
                "Users/lorwy/Code/github_projects": 800_000_000,
                "Users/lorwy/Code/github_projects/other": 100_000_000,
                "Users/lorwy/Downloads": 200_000_000
            ],
            visitedEntries: 100
        )

        // 场景 A：第 5 层 other 暴增 +500 MB，所有上层祖先同步 +500 MB；
        // 同时 Downloads (L3) 直接写入了一个 +150 MB 文件（无 L4 子目录变化）。
        let current = CompactVolumeSnapshot(
            volumeUUID: volUUID,
            rootIdentity: rootID,
            rootPath: VolumeScanTarget.startupData,
            depth: 5,
            startedAt: t2,
            finishedAt: t2,
            rootObservedBytes: 1_650_000_000,
            directoryBytes: [
                "Users": 1_650_000_000,
                "Users/lorwy": 1_650_000_000,
                "Users/lorwy/Code": 1_300_000_000,
                "Users/lorwy/Code/github_projects": 1_300_000_000,
                "Users/lorwy/Code/github_projects/other": 600_000_000,
                "Users/lorwy/Downloads": 350_000_000
            ],
            visitedEntries: 150
        )

        let summary = BurstRadarMonitorSession.evaluateCompactChanges(
            current: current,
            baseline: baseline,
            thresholdBytes: 100_000_000,
            rootPath: VolumeScanTarget.startupData
        )

        // 应当只展示最深层的两个真实根因目录，彻底消除 /Users、/Users/lorwy、/Users/lorwy/Code、/Users/lorwy/Code/github_projects 重复项
        XCTAssertEqual(summary.items.map(\.relativePath), [
            "Users/lorwy/Code/github_projects/other",
            "Users/lorwy/Downloads"
        ])
        XCTAssertEqual(summary.items[0].deltaBytes, 500_000_000)
        XCTAssertEqual(summary.items[1].deltaBytes, 150_000_000)
        XCTAssertEqual(summary.burstAlerts.count, 2)

        // 场景 B：若父目录自身有独立直属增长（+200 MB）且子目录也增长（+300 MB），两者均保留且父目录只计未解释的直属增量 (+200 MB)
        let mixedCurrent = CompactVolumeSnapshot(
            volumeUUID: volUUID,
            rootIdentity: rootID,
            rootPath: VolumeScanTarget.startupData,
            depth: 5,
            startedAt: t2,
            finishedAt: t2,
            rootObservedBytes: 1_500_000_000,
            directoryBytes: [
                "Users": 1_500_000_000,
                "Users/lorwy": 1_500_000_000,
                "Users/lorwy/Code": 1_300_000_000,
                "Users/lorwy/Code/github_projects": 1_300_000_000,
                "Users/lorwy/Code/github_projects/other": 400_000_000,
                "Users/lorwy/Downloads": 200_000_000
            ],
            visitedEntries: 150
        )
        let mixedSummary = BurstRadarMonitorSession.evaluateCompactChanges(
            current: mixedCurrent,
            baseline: baseline,
            thresholdBytes: 100_000_000,
            rootPath: VolumeScanTarget.startupData
        )
        XCTAssertEqual(mixedSummary.items.map(\.relativePath), [
            "Users/lorwy/Code/github_projects/other",
            "Users/lorwy/Code/github_projects"
        ])
        XCTAssertEqual(mixedSummary.items[0].deltaBytes, 300_000_000)
        XCTAssertEqual(mixedSummary.items[1].deltaBytes, 200_000_000)
    }

    func testEnglishLocalizationContainsNoChineseLeakageAcrossRadarAndDenylist() {
        let catalog = LocalizedCatalog.load()
        let session = BurstRadarMonitorSession(supportURL: nil)
        XCTAssertEqual(catalog.resolve(session.targetDisplayLabelMessage, localeIdentifier: "en"), "No Volume Selected")
        session.chooseVolume(URL(fileURLWithPath: VolumeScanTarget.startupData, isDirectory: true))
        XCTAssertEqual(catalog.resolve(session.targetDisplayLabelMessage, localeIdentifier: "en"), "Startup · Data (/)")
        XCTAssertEqual(catalog.resolve(session.targetDisplayLabelMessage, localeIdentifier: "zh-Hans"), "启动盘 · 数据卷 (/)")
        XCTAssertEqual(
            catalog.string(forKey: "radar.error.no_local_volume", localeIdentifier: "en"),
            "No available local volume found"
        )

        let denylist = HardcodedDenylist(homeDirectory: "/Users/testuser")
        if let hit = denylist.match(path: "/Users/testuser/.ssh", isDirectory: true) {
            let enReason = catalog.resolve(hit.message, localeIdentifier: "en")
            XCTAssertFalse(enReason.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) }, "英文 Denylist 原因不应含中文: \(enReason)")
        } else {
            XCTFail("期望命中 ~/.ssh Denylist")
        }
    }
}
