import Darwin
import Foundation
import SpaceGuardCore
import SpaceGuardScanner
import XCTest
@testable import SpaceGuardApp

final class LocalStatePersistenceTests: XCTestCase {
    private func makeTemporaryDirectory(prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: dir)
        }
        return dir
    }

    func testDiskBurstRadarStoreRoundTripPermissionsAndCorruptionFallback() throws {
        let dir = try makeTemporaryDirectory(prefix: "sg-radar-store")
        let fileURL = dir.appendingPathComponent("State/burst-radar-state.v1.lzfse")
        let store = DiskBurstRadarStateStore(fileURL: fileURL)

        let rootIdentity = FileIdentity(volumeID: 101, fileID: 202)
        let baseline = CompactVolumeSnapshot(
            volumeUUID: UUID(),
            rootIdentity: rootIdentity,
            rootPath: VolumeScanTarget.startupData,
            depth: 5,
            startedAt: Date(timeIntervalSince1970: 1_700_000_000),
            finishedAt: Date(timeIntervalSince1970: 1_700_000_005),
            rootObservedBytes: 50_000_000_000,
            directoryBytes: ["Users/demo/Library/Caches": 120_000_000],
            visitedEntries: 12_345
        )
        let latest = CompactVolumeSnapshot(
            volumeUUID: baseline.volumeUUID,
            rootIdentity: rootIdentity,
            rootPath: VolumeScanTarget.startupData,
            depth: 5,
            startedAt: Date(timeIntervalSince1970: 1_700_000_600),
            finishedAt: Date(timeIntervalSince1970: 1_700_000_602),
            rootObservedBytes: 50_250_000_000,
            directoryBytes: ["Users/demo/Library/Caches": 370_000_000],
            visitedEntries: 12_500
        )
        let state = PersistedBurstRadarState(
            savedAt: Date(timeIntervalSince1970: 1_700_000_605),
            targetRootPath: VolumeScanTarget.startupData,
            targetVolumeUUID: baseline.volumeUUID,
            targetRootIdentity: rootIdentity,
            activeDepth: 5,
            baselineSnapshot: baseline,
            latestSnapshot: latest,
            acknowledgedBaselineByPath: ["Users/demo/Downloads": 50_000_000],
            alertTimeline: [
                BurstAlertRecord(
                    detectedAt: Date(timeIntervalSince1970: 1_700_000_602),
                    relativePath: "Users/demo/Library/Caches",
                    displayPath: "/Users/demo/Library/Caches",
                    depth: 4,
                    deltaBytes: 250_000_000,
                    isNewDirectory: false
                )
            ],
            lastAlertDeltaByPath: ["Users/demo/Library/Caches": 250_000_000],
            wasMonitoring: true
        )

        store.saveSynchronously(state)
        let loaded = store.load()
        XCTAssertEqual(loaded, state)

        // 验证落盘文件权限为 0600 且不是符号链接
        var info = stat()
        XCTAssertEqual(Darwin.lstat(fileURL.path, &info), 0)
        XCTAssertEqual(info.st_mode & S_IFMT, S_IFREG)
        XCTAssertEqual(info.st_mode & 0o777, 0o600)

        // 写入损坏数据应安全降级返回 nil，绝不崩溃
        try Data("corrupted-lzfse-payload".utf8).write(to: fileURL)
        XCTAssertNil(store.load())

        // 符号链接目标必须被拒绝读写
        try FileManager.default.removeItem(at: fileURL)
        let decoy = dir.appendingPathComponent("decoy.txt")
        try Data("decoy".utf8).write(to: decoy)
        try FileManager.default.createSymbolicLink(at: fileURL, withDestinationURL: decoy)
        store.saveSynchronously(state)
        XCTAssertNil(store.load())
        XCTAssertEqual(try String(contentsOf: decoy, encoding: .utf8), "decoy")
    }

    @MainActor
    func testBurstRadarPersistsBaselineAcknowledgmentsAndResumesWithoutResettingBaseline() async throws {
        let dir = try makeTemporaryDirectory(prefix: "sg-radar-restart")
        let storeURL = dir.appendingPathComponent("burst-radar-state.v1.lzfse")
        let diskStore = DiskBurstRadarStateStore(fileURL: storeURL)
        let target = try VolumeScanTarget.select(URL(fileURLWithPath: VolumeScanTarget.startupData, isDirectory: true))

        let prefs1 = RadarPreferences(store: InMemoryRadarPreferencesStore(maxDepth: 5, burstThresholdMB: 100))
        let session1 = BurstRadarMonitorSession(
            preferences: prefs1,
            supportURL: nil,
            stateStore: diskStore
        )
        session1.chooseVolume(URL(fileURLWithPath: target.rootPath, isDirectory: true))

        let baseline = CompactVolumeSnapshot(
            volumeUUID: target.volumeUUID,
            rootIdentity: target.rootIdentity,
            rootPath: target.rootPath,
            depth: 5,
            startedAt: Date(timeIntervalSince1970: 1_700_000_000),
            finishedAt: Date(timeIntervalSince1970: 1_700_000_001),
            rootObservedBytes: 10_000_000_000,
            directoryBytes: [
                "Users/demo/Build": 100_000_000,
                "Users/demo/Ignored": 50_000_000
            ],
            visitedEntries: 1000
        )
        let delta1 = CompactVolumeSnapshot(
            volumeUUID: target.volumeUUID,
            rootIdentity: target.rootIdentity,
            rootPath: target.rootPath,
            depth: 5,
            startedAt: Date(timeIntervalSince1970: 1_700_000_100),
            finishedAt: Date(timeIntervalSince1970: 1_700_000_101),
            rootObservedBytes: 10_350_000_000,
            directoryBytes: [
                "Users/demo/Build": 300_000_000,
                "Users/demo/Ignored": 200_000_000
            ],
            visitedEntries: 1050
        )

        session1.applyScannedSnapshot(baseline, isBaseline: true, rootPath: target.rootPath)
        session1.applyScannedSnapshot(delta1, isBaseline: false, rootPath: target.rootPath)
        session1.acknowledgeDirectory(relativePath: "Users/demo/Ignored", kind: .known)
        session1.prepareForApplicationTermination()

        // 模拟应用重启：全新 session2 从同一磁盘文件恢复
        let deltaAfterRestart = CompactVolumeSnapshot(
            volumeUUID: target.volumeUUID,
            rootIdentity: target.rootIdentity,
            rootPath: target.rootPath,
            depth: 5,
            startedAt: Date(timeIntervalSince1970: 1_700_000_500),
            finishedAt: Date(timeIntervalSince1970: 1_700_000_501),
            rootObservedBytes: 10_550_000_000,
            directoryBytes: [
                "Users/demo/Build": 500_000_000,
                "Users/demo/Ignored": 200_000_000
            ],
            visitedEntries: 1080
        )
        let prefs2 = RadarPreferences(store: InMemoryRadarPreferencesStore(maxDepth: 5, burstThresholdMB: 100))
        let session2 = BurstRadarMonitorSession(
            preferences: prefs2,
            supportURL: nil,
            stateStore: DiskBurstRadarStateStore(fileURL: storeURL),
            captureScan: { _, _, _ in deltaAfterRestart }
        )

        XCTAssertTrue(session2.restorePersistedStateIfAvailable())
        XCTAssertTrue(session2.restoredFromPersistence)
        XCTAssertEqual(session2.baselineSnapshot?.finishedAt, baseline.finishedAt)
        XCTAssertEqual(session2.acknowledgedDirectoryCount, 1)
        XCTAssertEqual(session2.summary?.items.map(\.relativePath), ["Users/demo/Build"])
        XCTAssertEqual(session2.summary?.items.first?.deltaBytes, 200_000_000)

        // 后台扫描的调度时间受系统负载影响，等待实际完成再核对基线与增量。
        func waitForScan() async throws {
            let deadline = ContinuousClock.now + .seconds(5)
            while session2.isBusyScanning && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertFalse(session2.isBusyScanning, "等待雷达扫描完成超时")
        }

        // 重启后再次 start() 必须沿用原基线做 Delta 对比，而不是清空基线重来
        session2.start()
        try await waitForScan()
        XCTAssertEqual(session2.baselineSnapshot?.finishedAt, baseline.finishedAt)
        XCTAssertEqual(session2.summary?.items.map(\.relativePath), ["Users/demo/Build"])
        XCTAssertEqual(session2.summary?.items.first?.deltaBytes, 400_000_000)
        XCTAssertEqual(session2.lastScanMode, .fullRescan)

        // 显式调用 resetBaseline() 才重建全新基线
        session2.resetBaseline()
        try await waitForScan()
        XCTAssertEqual(session2.baselineSnapshot?.finishedAt, deltaAfterRestart.finishedAt)
        XCTAssertEqual(session2.acknowledgedDirectoryCount, 0)
        XCTAssertTrue(session2.summary?.items.isEmpty ?? false)
        session2.stop()
    }

    @MainActor
    func testSpaceReclaimRestoresPersistedSnapshotWithoutRescanning() throws {
        let dir = try makeTemporaryDirectory(prefix: "sg-reclaim-restart")
        let storeURL = dir.appendingPathComponent("space-reclaim-state.v1.lzfse")
        let diskStore = DiskSpaceReclaimStateStore(fileURL: storeURL)

        let scanTime = Date(timeIntervalSince1970: 1_700_001_234)
        let persistedResult = SpaceReclaimScanResult(
            reclaimItems: [
                ReclaimCandidateItem(
                    id: "cache-1",
                    category: .appCaches,
                    safety: .safeRecommended,
                    displayName: "DemoCache",
                    path: dir.appendingPathComponent("DemoCache").path,
                    reason: "可重建缓存",
                    identity: FileIdentity(volumeID: 1, fileID: 10),
                    isDirectory: true,
                    allocatedBytes: 180_000_000,
                    modifiedAt: scanTime
                )
            ],
            largeFiles: [
                LargeFileItem(
                    id: "file-1",
                    name: "archive.tar",
                    path: dir.appendingPathComponent("archive.tar").path,
                    parentDirectory: dir.path,
                    fileExtension: "tar",
                    identity: FileIdentity(volumeID: 1, fileID: 11),
                    allocatedBytes: 620_000_000,
                    modifiedAt: scanTime
                )
            ],
            heavyDirectories: [
                FileHeavyDirectoryItem(
                    id: "heavy-1",
                    name: "Logs",
                    path: dir.appendingPathComponent("Logs").path,
                    identity: FileIdentity(volumeID: 1, fileID: 12),
                    directFileBytes: 240_000_000,
                    directFileCount: 2,
                    subdirectoryCount: 0,
                    totalSubtreeBytes: 240_000_000,
                    directFileRatio: 1.0,
                    modifiedAt: scanTime,
                    directFiles: [
                        DirectFileSnapshot(
                            name: "a.log",
                            path: dir.appendingPathComponent("Logs/a.log").path,
                            identity: FileIdentity(volumeID: 1, fileID: 13),
                            allocatedBytes: 120_000_000
                        )
                    ],
                    directFilesTruncated: false
                )
            ],
            scannedRootPath: dir.path,
            thresholdBytes: 500_000_000,
            visitedEntries: 8_888,
            wasTruncated: false,
            skippedDirectoryCount: 0,
            scannedAt: scanTime
        )

        diskStore.saveSynchronously(
            PersistedSpaceReclaimState(
                thresholdBytes: SpaceReclaimController.ThresholdPreset.mb500.rawValue,
                customLargeScanRootPath: dir.path,
                collapsedCategories: [.appLogs],
                scanResult: persistedResult
            )
        )

        let controller = SpaceReclaimController(
            scanner: SpaceReclaimScanner(homeDirectory: dir),
            stateStore: DiskSpaceReclaimStateStore(fileURL: storeURL)
        )
        // 调用 loadIfNeeded() 应直接从磁盘恢复上次扫描结果并停在 .ready（历史只读态），不触发重新扫描
        controller.loadIfNeeded()

        XCTAssertEqual(controller.phase, .ready)
        XCTAssertTrue(controller.isRestoredHistoricalSnapshot, "从磁盘恢复的快照必须标记为只读历史视图")
        XCTAssertEqual(controller.scanResult, persistedResult)
        XCTAssertEqual(controller.thresholdPreset, .mb500)
        XCTAssertEqual(controller.customLargeScanRoot?.path, dir.path)
        XCTAssertEqual(controller.collapsedCategories, [.appLogs])
        XCTAssertTrue(controller.selectedReclaimIDs.isEmpty, "恢复的旧落盘快照仅供展示，不应自动预选任何推荐项")
        XCTAssertEqual(controller.scanResult?.heavyDirectories.first?.directFiles.count, 1)

        // 历史快照处于只读态：禁止勾选与发起清理确认，必须重新扫描获取实时证据
        controller.setReclaimSelected("cache-1", isSelected: true)
        controller.setLargeFileSelected("file-1", isSelected: true)
        controller.setHeavyDirSelected("heavy-1", isSelected: true)
        controller.selectRecommendedOnly()
        XCTAssertTrue(controller.selectedReclaimIDs.isEmpty)
        XCTAssertTrue(controller.selectedLargeFileIDs.isEmpty)
        XCTAssertTrue(controller.selectedHeavyDirIDs.isEmpty)
        controller.requestCleanConfirmation()
        XCTAssertEqual(controller.phase, .ready, "历史快照绝不允许进入清理确认或执行清理")

        // 验证旧 v1 Schema 显式失效迁移路径：v1 落盘文件读取返回 nil 并被清除
        let legacyURL = dir.appendingPathComponent("legacy-v1.lzfse")
        let legacyStore = DiskSpaceReclaimStateStore(fileURL: legacyURL)
        legacyStore.saveSynchronously(
            PersistedSpaceReclaimState(
                schemaVersion: 1,
                thresholdBytes: SpaceReclaimController.ThresholdPreset.mb100.rawValue,
                customLargeScanRootPath: nil,
                collapsedCategories: [],
                scanResult: persistedResult
            )
        )
        XCTAssertNil(legacyStore.load(), "旧 v1 缺少完整新鲜证据的快照必须显式失效返回 nil")
    }
}
