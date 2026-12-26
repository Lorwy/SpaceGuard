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

        let baseline = VolumeScanReport(
            volumeUUID: volUUID,
            rootIdentity: rootID,
            rootPath: VolumeScanTarget.startupData,
            depth: 5,
            startedAt: t1,
            finishedAt: t1,
            rows: [
                makeRow("", id: 2, bytes: 500_000_000),
                makeRow("Users/lorwy/Library/Caches/BigApp", id: 10, bytes: 100_000_000),
                makeRow("Users/lorwy/Library/Logs/SmallApp", id: 11, bytes: 10_000_000)
            ],
            visited: 100,
            boundaries: [:],
            hasTruncatedDetails: false
        )

        let current = VolumeScanReport(
            volumeUUID: volUUID,
            rootIdentity: rootID,
            rootPath: VolumeScanTarget.startupData,
            depth: 5,
            startedAt: t2,
            finishedAt: t2,
            rows: [
                makeRow("", id: 2, bytes: 760_000_000),
                makeRow("Users/lorwy/Library/Caches/BigApp", id: 10, bytes: 280_000_000),   // +180 MB（暴增）
                makeRow("Users/lorwy/Library/Logs/SmallApp", id: 11, bytes: 30_000_000),     // +20 MB（普通增长）
                makeRow("Users/lorwy/Downloads/NewModel", id: 12, bytes: 60_000_000)         // 新出现 60 MB
            ],
            visited: 120,
            boundaries: [:],
            hasTruncatedDetails: false
        )

        let summary100 = BurstRadarMonitorSession.evaluateChanges(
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
        let summary50 = BurstRadarMonitorSession.evaluateChanges(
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
            [.overview, .growth, .uninstall, .leftovers, .clean]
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
        // 正常低载（30%）不推迟
        let calm = SystemLoadSnapshot(cpuUsageRatio: 0.30, thermalState: .nominal, isLowPowerMode: false)
        XCTAssertFalse(BurstRadarMonitorSession.shouldDeferAutoRescan(load: calm, currentlyDeferred: false))
        XCTAssertFalse(BurstRadarMonitorSession.shouldDeferAutoRescan(load: calm, currentlyDeferred: true))
        XCTAssertEqual(calm.recommendedPacingMicroseconds, 1_000)

        // CPU 吃紧（≥55%）触发自动错峰推迟
        let busy = SystemLoadSnapshot(cpuUsageRatio: 0.68, thermalState: .nominal, isLowPowerMode: false)
        XCTAssertTrue(BurstRadarMonitorSession.shouldDeferAutoRescan(load: busy, currentlyDeferred: false))
        XCTAssertTrue(BurstRadarMonitorSession.shouldDeferAutoRescan(load: busy, currentlyDeferred: true))
        XCTAssertGreaterThanOrEqual(busy.recommendedPacingMicroseconds, 3_000)

        // 迟滞区间（50%，介于 45% 和 55% 之间）：尚未推迟时可扫，已经推迟时继续等待直到 <45%
        let hysteresis = SystemLoadSnapshot(cpuUsageRatio: 0.50, thermalState: .nominal, isLowPowerMode: false)
        XCTAssertFalse(BurstRadarMonitorSession.shouldDeferAutoRescan(load: hysteresis, currentlyDeferred: false))
        XCTAssertTrue(BurstRadarMonitorSession.shouldDeferAutoRescan(load: hysteresis, currentlyDeferred: true))

        // 严重过热时即便 CPU 只有 20% 也必须推迟错峰
        let hot = SystemLoadSnapshot(cpuUsageRatio: 0.20, thermalState: .serious, isLowPowerMode: false)
        XCTAssertTrue(BurstRadarMonitorSession.shouldDeferAutoRescan(load: hot, currentlyDeferred: false))
        XCTAssertTrue(BurstRadarMonitorSession.shouldDeferAutoRescan(load: hot, currentlyDeferred: true))
        XCTAssertEqual(hot.recommendedPacingMicroseconds, 8_000)

        // 真实内核采样器不应崩溃，返回合法区间
        let live = SystemLoadMonitor().sample()
        if let ratio = live.cpuUsageRatio {
            XCTAssertGreaterThanOrEqual(ratio, 0.0)
            XCTAssertLessThanOrEqual(ratio, 1.0)
        }
    }

    private func makeRow(_ relativePath: String, id: UInt64, bytes: Int64) -> VolumeScanRow {
        var row = VolumeScanRow(
            relativePath: relativePath,
            identity: FileIdentity(volumeID: 1, fileID: id),
            kind: .directory,
            allocatedBytes: bytes
        )
        row.observedBytes = bytes
        return row
    }
}
