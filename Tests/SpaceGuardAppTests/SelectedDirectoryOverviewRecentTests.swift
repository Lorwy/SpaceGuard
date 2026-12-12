import AppKit
import Darwin
@testable import SpaceGuardApp
import SpaceGuardCore
import SpaceGuardScanner
@testable import SpaceGuardStorage
import SwiftUI
import XCTest

final class SelectedDirectoryOverviewRecentTests: XCTestCase {
    private struct Fixture {
        let home: URL
        let support: URL
        let root: URL
        let other: URL
    }

    private func makeFixture() throws -> Fixture {
        let resolved = try XCTUnwrap(realpath(FileManager.default.temporaryDirectory.path, nil))
        defer { free(resolved) }
        let home = URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
            .appendingPathComponent("SpaceGuard-overview-recent-\(UUID().uuidString)", isDirectory: true)
        let support = home.appendingPathComponent("Support", isDirectory: true)
        let root = home.appendingPathComponent("Selected", isDirectory: true)
        let other = home.appendingPathComponent("Other", isDirectory: true)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        return Fixture(home: home, support: support, root: root, other: other)
    }

    @MainActor
    private func writeSnapshot(
        _ store: StorageActor,
        scope: SelectedDirectoryVolumeIdentity,
        at date: Date,
        rootBytes: Int64,
        volume: UUID? = nil,
        minimum: Int64 = 0,
        childBytes: Int64? = nil
    ) async throws {
        let rootPath = scope.rootPath
        let childID = FileIdentity(volumeID: scope.rootIdentity.volumeID, fileID: scope.rootIdentity.fileID ^ 0x200000)
        let childPath = rootPath + "/sub"
        let actualChildBytes = childBytes ?? rootBytes
        let pairs: [(String, FileIdentity, Int64)] = [
            (rootPath, scope.rootIdentity, rootBytes),
            (childPath, childID, actualChildBytes)
        ]
        let directories: [FileNode] = pairs.map { path, identity, bytes in
            FileNode(
                name: URL(fileURLWithPath: path).lastPathComponent,
                path: path,
                identity: identity,
                fileType: .directory,
                size: SizeMetrics(logicalBytes: bytes, allocatedBytes: bytes),
                timestamps: TimestampSet(firstSeenAt: date),
                lastSeenAt: date,
                permissionState: .accessible
            )
        }
        let snapshots: [DirectorySnapshot] = pairs.map { path, identity, bytes in
            DirectorySnapshot(
                identity: identity,
                path: path,
                capturedAt: date,
                allocatedBytes: bytes,
                fileCount: 1
            )
        }
        let coverage = ScanSnapshotCoverage(
            volumeUUID: volume ?? scope.volumeUUID,
            rootIdentity: scope.rootIdentity,
            rootAllocatedBytes: rootBytes,
            minimumAllocatedBytes: minimum,
            directoryCount: pairs.count
        )
        _ = try await store.saveSelectedHistory(
            rootPath: rootPath,
            startedAt: date,
            finishedAt: date,
            coverage: coverage,
            directories: directories,
            snapshots: snapshots
        )
    }

    @MainActor
    func testOverviewRecentUsesSavedSQLiteAndRestoresFixedWindow() async throws {
        for delta in [Int64(-100), 0, 100] {
            let fixture = try makeFixture()
            defer { try? FileManager.default.removeItem(at: fixture.home) }
            let sampler = try SelectedDirectorySampler(selectedDirectoryURL: fixture.root)
            let scope = try XCTUnwrap(sampler.historyVolumeIdentity())
            let writer = try GrowthHistoryLocalStore.open(in: fixture.support)
            let now = Date(timeIntervalSince1970: 1_800_000_000)

            try await writeSnapshot(writer, scope: scope, at: now - 7200, rootBytes: 20)
            try await writeSnapshot(writer, scope: scope, at: now - 20, rootBytes: 200)
            try await writeSnapshot(writer, scope: scope, at: now - 15, rootBytes: 35, volume: UUID())
            try await writeSnapshot(writer, scope: scope, at: now - 10, rootBytes: 55, minimum: 3)
            try await writer.recordSelectedHistoryFailure(
                rootPath: scope.rootPath,
                volumeUUID: scope.volumeUUID,
                startedAt: now - 5,
                finishedAt: now - 5
            )
            try await writeSnapshot(writer, scope: scope, at: now - 0.5, rootBytes: 75)
            try await writeSnapshot(writer, scope: scope, at: now, rootBytes: 200 + delta)
            try await writer.close()

            let controller = SelectedDirectoryOverviewController {
                GrowthHistoryController(
                    openStore: {
                        XCTFail("总览最近模式不应打开写库")
                        throw CocoaError(.fileWriteNoPermission)
                    },
                    openReadOnlyStore: { try GrowthHistoryLocalStore.openReadOnly(in: fixture.support) },
                    prepareCapture: { _ in
                        XCTFail("总览最近模式不应触发新采集")
                        return .unavailable
                    }
                )
            }
            controller.select(fixture.root)
            let readTask = try XCTUnwrap(controller.readSaved())
            await readTask.value

            XCTAssertEqual(controller.window, .oneHour)
            XCTAssertFalse(controller.recent)
            let fixedSummary = try XCTUnwrap(controller.summary)
            let fixedPeriod = try XCTUnwrap(fixedSummary.period)
            XCTAssertEqual(fixedPeriod.actualSpan, 7200)
            XCTAssertFalse(fixedPeriod.isRecent)
            XCTAssertTrue(fixedPeriod.isOlderThanWindow)

            let enableRecent = try XCTUnwrap(controller.setRecent(true))
            XCTAssertTrue(controller.recent)
            XCTAssertNil(controller.summary)
            XCTAssertNil(controller.changeWindow(.twentyFourHours))
            await enableRecent.value

            let recentSummary = try XCTUnwrap(controller.summary)
            let recentPeriod = try XCTUnwrap(recentSummary.period)
            XCTAssertEqual(recentPeriod.actualSpan, 20)
            XCTAssertEqual(recentPeriod.baselineAt, now - 20)
            XCTAssertEqual(recentPeriod.rootDeltaBytes, delta)
            XCTAssertTrue(recentPeriod.isRecent)
            XCTAssertFalse(recentPeriod.isOlderThanWindow)
            XCTAssertEqual(recentSummary.capturedAt, now)
            guard case let .measured(rows, 0) = recentSummary.comparison else {
                return XCTFail("最近 20 秒可核实快照应产生有效排行")
            }
            XCTAssertEqual(rows.map(\.deltaBytes), delta > 0 ? [delta] : [])

            let restoreFixed = try XCTUnwrap(controller.setRecent(false))
            XCTAssertFalse(controller.recent)
            XCTAssertNil(controller.summary)
            await restoreFixed.value

            let restoredSummary = try XCTUnwrap(controller.summary)
            let restoredPeriod = try XCTUnwrap(restoredSummary.period)
            XCTAssertEqual(restoredPeriod.actualSpan, 7200)
            XCTAssertFalse(restoredPeriod.isRecent)
        }
    }

    @MainActor
    func testOverviewRecentRejectsSubSecondAndUnverifiedRecordsAndFormatsPreciseSpan() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        let sampler = try SelectedDirectorySampler(selectedDirectoryURL: fixture.root)
        let scope = try XCTUnwrap(sampler.historyVolumeIdentity())
        let writer = try GrowthHistoryLocalStore.open(in: fixture.support)
        let start = Date(timeIntervalSince1970: 1_800_000_000)

        try await writeSnapshot(writer, scope: scope, at: start, rootBytes: 100)
        let single = try await writer.snapshotHistory(rootPath: scope.rootPath, windowSeconds: 1)
        let singleSummary = try XCTUnwrap(SelectedDirectoryOverviewController.summary(from: single, mode: .recent))
        XCTAssertEqual(singleSummary.comparison, .noBaseline)
        XCTAssertNil(singleSummary.period)

        try await writeSnapshot(writer, scope: scope, at: start + 0.5, rootBytes: 120)
        let tooClose = try await writer.snapshotHistory(rootPath: scope.rootPath, windowSeconds: 1)
        let tooCloseSummary = try XCTUnwrap(SelectedDirectoryOverviewController.summary(from: tooClose, mode: .recent))
        XCTAssertEqual(tooCloseSummary.comparison, .noBaseline)
        XCTAssertNil(tooCloseSummary.period)

        try await writeSnapshot(writer, scope: scope, at: start + 1.0, rootBytes: 150)
        let exactOneSecond = try await writer.snapshotHistory(rootPath: scope.rootPath, windowSeconds: 1)
        let exactSummary = try XCTUnwrap(SelectedDirectoryOverviewController.summary(from: exactOneSecond, mode: .recent))
        let exactPeriod = try XCTUnwrap(exactSummary.period)
        XCTAssertEqual(exactPeriod.actualSpan, 1.0)
        XCTAssertEqual(exactPeriod.rootDeltaBytes, 50)
        XCTAssertTrue(exactPeriod.isRecent)
        XCTAssertFalse(exactPeriod.isOlderThanWindow)

        try await writeSnapshot(writer, scope: scope, at: start + 10_001.0, rootBytes: 250)
        let longSpan = try await writer.snapshotHistory(rootPath: scope.rootPath, windowSeconds: 1)
        let longSummary = try XCTUnwrap(SelectedDirectoryOverviewController.summary(from: longSpan, mode: .recent))
        let longPeriod = try XCTUnwrap(longSummary.period)
        XCTAssertEqual(longPeriod.actualSpan, 10_000.0)
        XCTAssertTrue(longPeriod.isRecent)
        XCTAssertFalse(longPeriod.isOlderThanWindow)
        try await writer.close()

        let zhPeriod = SelectedDirectoryOverviewController.ComparisonPeriod(
            rootDeltaBytes: 12,
            baselineAt: start,
            actualSpan: 20.125,
            isOlderThanWindow: false,
            isRecent: true
        )
        XCTAssertEqual(zhPeriod.durationText(isEnglish: false), "20.125 秒")
        XCTAssertEqual(zhPeriod.durationText(isEnglish: true), "20.125 s")

        if case let .comparison(current, baseline, span) = exactOneSecond {
            let emptyRoot = ScanSnapshotBatch(
                scan: current.scan,
                coverage: current.coverage,
                directories: [],
                snapshots: current.snapshots
            )
            let brokenCurrent = ScanSnapshotHistoryRead.comparison(current: emptyRoot, baseline: baseline, actualSpan: span)
            XCTAssertNil(SelectedDirectoryOverviewController.summary(from: brokenCurrent, mode: .recent))

            let brokenBaseline = ScanSnapshotHistoryRead.comparison(current: current, baseline: emptyRoot, actualSpan: span)
            let fallback = try XCTUnwrap(SelectedDirectoryOverviewController.summary(from: brokenBaseline, mode: .recent))
            guard case .insufficient = fallback.comparison else {
                return XCTFail("基线根证据缺失应返回 insufficient")
            }
            XCTAssertNil(fallback.period)
        } else {
            XCTFail("恰好 1 秒的快照应返回可比较结果")
        }
    }

    @MainActor
    func testOverviewRecentDropsLateReadAfterSwitchSelectOrDismiss() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        let sampler = try SelectedDirectorySampler(selectedDirectoryURL: fixture.root)
        let scope = try XCTUnwrap(sampler.historyVolumeIdentity())
        let writer = try GrowthHistoryLocalStore.open(in: fixture.support)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        try await writeSnapshot(writer, scope: scope, at: now - 20, rootBytes: 100)
        try await writeSnapshot(writer, scope: scope, at: now, rootBytes: 160)
        try await writer.close()

        for action in 0..<3 {
            let (entered, enteredSignal) = AsyncStream<Void>.makeStream()
            let (pause, releasePause) = AsyncStream<Void>.makeStream()
            let controller = SelectedDirectoryOverviewController {
                GrowthHistoryController(
                    openReadOnlyStore: { try GrowthHistoryLocalStore.openReadOnly(in: fixture.support) },
                    readHistory: { store, rootPath, seconds in
                        let read = try await store.snapshotHistory(rootPath: rootPath, windowSeconds: seconds)
                        if seconds == 1 {
                            enteredSignal.yield()
                            for await _ in pause { break }
                        }
                        return read
                    }
                )
            }
            controller.select(fixture.root)
            await controller.readSaved()?.value
            let lateTask = try XCTUnwrap(controller.setRecent(true))
            var iterator = entered.makeAsyncIterator()
            _ = await iterator.next()

            switch action {
            case 0:
                await controller.setRecent(false)?.value
            case 1:
                controller.select(fixture.other)
            default:
                controller.dismiss()
            }
            releasePause.finish()
            enteredSignal.finish()
            await lateTask.value

            switch action {
            case 0:
                XCTAssertFalse(controller.recent)
                let summary = try XCTUnwrap(controller.summary)
                XCTAssertEqual(summary.comparison, .noBaseline)
                XCTAssertNil(summary.period)
            case 1:
                XCTAssertEqual(controller.selectedPath, fixture.other.path)
                XCTAssertNil(controller.summary)
            default:
                XCTAssertEqual(controller.phase, .idle)
                XCTAssertFalse(controller.recent)
                XCTAssertNil(controller.summary)
            }
        }
    }

    @MainActor
    func testOverviewRecentMountsOffscreenInBothLanguagesAndClearsOnDisappear() async throws {
        _ = NSApplication.shared
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        let sampler = try SelectedDirectorySampler(selectedDirectoryURL: fixture.root)
        let scope = try XCTUnwrap(sampler.historyVolumeIdentity())
        let writer = try GrowthHistoryLocalStore.open(in: fixture.support)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        try await writeSnapshot(writer, scope: scope, at: now - 20, rootBytes: 100)
        try await writeSnapshot(writer, scope: scope, at: now, rootBytes: 180)
        try await writer.close()

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 640),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }

        for english in [false, true] {
            let controller = SelectedDirectoryOverviewController {
                GrowthHistoryController(
                    openReadOnlyStore: { try GrowthHistoryLocalStore.openReadOnly(in: fixture.support) }
                )
            }
            controller.select(fixture.root)
            await controller.readSaved()?.value
            await controller.setRecent(true)?.value
            XCTAssertNotNil(controller.summary?.period)

            let view = SelectedDirectoryOverviewView(isEnglish: english, controller: controller)
            let host = NSHostingView(rootView: AnyView(view))
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            XCTAssertTrue(host.window === window)
            XCTAssertFalse(window.isVisible || window.isKeyWindow)

            host.rootView = AnyView(EmptyView())
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(80))
            XCTAssertEqual(controller.phase, .idle)
            XCTAssertFalse(controller.recent)
            XCTAssertNil(controller.summary)
        }
    }

    @MainActor
    func testOverviewSpaceMetricsDistinguishPositiveZeroUnknownAndNetDrop() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        let sampler = try SelectedDirectorySampler(selectedDirectoryURL: fixture.root)
        let scope = try XCTUnwrap(sampler.historyVolumeIdentity())
        let writer = try GrowthHistoryLocalStore.open(in: fixture.support)
        let now = Date(timeIntervalSince1970: 1_800_000_000)

        func saveBelowThresholdRoot(at date: Date, rootBytes: Int64) async throws {
            let rootNode = FileNode(
                name: fixture.root.lastPathComponent,
                path: scope.rootPath,
                identity: scope.rootIdentity,
                fileType: .directory,
                size: SizeMetrics(logicalBytes: rootBytes, allocatedBytes: rootBytes),
                timestamps: TimestampSet(firstSeenAt: date),
                lastSeenAt: date,
                permissionState: .accessible
            )
            let coverage = ScanSnapshotCoverage(
                volumeUUID: scope.volumeUUID,
                rootIdentity: scope.rootIdentity,
                rootAllocatedBytes: rootBytes,
                minimumAllocatedBytes: 1_024,
                directoryCount: 1
            )
            _ = try await writer.saveSelectedHistory(
                rootPath: scope.rootPath,
                startedAt: date,
                finishedAt: date,
                coverage: coverage,
                directories: [rootNode],
                snapshots: []
            )
        }

        // 先写入 1024 B 快照与 0 B 低于阈值快照，验证净下降 -100 B 与零变化以及真实 0 B
        try await writeSnapshot(writer, scope: scope, at: now - 7_200, rootBytes: 1_024)
        try await writeSnapshot(writer, scope: scope, at: now, rootBytes: 924)
        let dropRead = try await writer.snapshotHistory(rootPath: scope.rootPath, windowSeconds: GrowthTimeWindow.oneHour.timeInterval)
        let dropSummary = try XCTUnwrap(SelectedDirectoryOverviewController.summary(from: dropRead, mode: .fixed(.oneHour)))
        XCTAssertEqual(dropSummary.period?.rootDeltaBytes, -100)
        XCTAssertFalse(dropSummary.rootChangeText(isEnglish: false).contains("清理回收"))
        XCTAssertFalse(dropSummary.rootChangeText(isEnglish: true).lowercased().contains("reclaimed"))

        for english in [false, true] {
            let metrics = dropSummary.spaceMetrics(isEnglish: english)
            XCTAssertEqual(metrics.map(\.kind), [.logicalSize, .recordedAllocated, .estimatedReclaimable, .actualReclaimed])
            let expectedUnknown = english ? "Unknown" : "未知"
            XCTAssertEqual(metrics[0].value, .unknown)
            XCTAssertEqual(metrics[0].valueText, expectedUnknown)
            XCTAssertEqual(metrics[1].value, .measuredBytes(924))
            XCTAssertEqual(metrics[1].valueText, GrowthDiffViewModel.formatBytes(924))
            XCTAssertEqual(metrics[2].value, .unknown)
            XCTAssertEqual(metrics[2].valueText, expectedUnknown)
            XCTAssertEqual(metrics[3].value, .unknown)
            XCTAssertEqual(metrics[3].valueText, expectedUnknown)
            for metric in metrics {
                XCTAssertFalse(metric.label.contains("清理回收"))
                XCTAssertFalse(metric.note.contains("清理回收"))
            }
            if english {
                XCTAssertTrue(metrics[3].note.contains("No measured reclaim data for this snapshot."))
                XCTAssertFalse(metrics[3].note.contains("not 0 B"))
            } else {
                XCTAssertTrue(metrics[3].note.contains("没有该次实测记录；目录占用下降不代表实测释放。"))
                XCTAssertFalse(metrics[3].note.contains("并非 0 B"))
            }
        }

        // 零变化与真实 0 B（低于阈值、无根快照行）仍必须明确显示 "0 B" 而非未知，其余三项保持未知
        try await saveBelowThresholdRoot(at: now + 7_200, rootBytes: 0)
        try await saveBelowThresholdRoot(at: now + 14_400, rootBytes: 0)
        let zeroRead = try await writer.snapshotHistory(rootPath: scope.rootPath, windowSeconds: GrowthTimeWindow.oneHour.timeInterval)
        try await writer.close()

        let zeroSummary = try XCTUnwrap(SelectedDirectoryOverviewController.summary(from: zeroRead, mode: .fixed(.oneHour)))
        XCTAssertEqual(zeroSummary.allocatedBytes, 0)
        XCTAssertEqual(zeroSummary.period?.rootDeltaBytes, 0)
        for english in [false, true] {
            let metrics = zeroSummary.spaceMetrics(isEnglish: english)
            XCTAssertEqual(metrics[1].value, .measuredBytes(0))
            XCTAssertEqual(metrics[1].valueText, "0 B")
            XCTAssertEqual(metrics[0].value, .unknown)
            XCTAssertEqual(metrics[2].value, .unknown)
            XCTAssertEqual(metrics[3].value, .unknown)
        }

        // 异常负值退回未知，绝不伪造数值
        let invalidSummary = SelectedDirectoryOverviewController.Summary(
            allocatedBytes: -1,
            capturedAt: now,
            comparison: .insufficient,
            period: nil
        )
        XCTAssertEqual(invalidSummary.spaceMetrics(isEnglish: false)[1].value, .unknown)
        XCTAssertEqual(invalidSummary.spaceMetrics(isEnglish: false)[1].valueText, "未知")
        XCTAssertEqual(invalidSummary.spaceMetrics(isEnglish: true)[1].valueText, "Unknown")

        // 从有效结果切换到无有效根证据的读取后，summary 必须立即为 nil
        let validController = SelectedDirectoryOverviewController {
            GrowthHistoryController(
                openReadOnlyStore: { try GrowthHistoryLocalStore.openReadOnly(in: fixture.support) },
                readHistory: { _, _, _ in zeroRead }
            )
        }
        validController.select(fixture.root)
        await validController.readSaved()?.value
        XCTAssertNotNil(validController.summary)

        if case let .comparison(current, baseline, span) = dropRead {
            let missingRoot = ScanSnapshotBatch(
                scan: current.scan,
                coverage: current.coverage,
                directories: [],
                snapshots: current.snapshots
            )
            let broken = ScanSnapshotHistoryRead.comparison(current: missingRoot, baseline: baseline, actualSpan: span)
            XCTAssertNil(SelectedDirectoryOverviewController.summary(from: broken, mode: .fixed(.oneHour)))
        } else {
            XCTFail("应构造有效 comparison 用于根缺失验证")
        }
    }

    @MainActor
    func testOverviewSpaceMetricsMountsOffscreenInBothLanguagesAndClearsOnDisappear() async throws {
        _ = NSApplication.shared
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        let sampler = try SelectedDirectorySampler(selectedDirectoryURL: fixture.root)
        let scope = try XCTUnwrap(sampler.historyVolumeIdentity())
        let writer = try GrowthHistoryLocalStore.open(in: fixture.support)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        try await writeSnapshot(writer, scope: scope, at: now - 7_200, rootBytes: 512)
        try await writeSnapshot(writer, scope: scope, at: now, rootBytes: 0)
        try await writer.close()

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 920, height: 680),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }

        for english in [false, true] {
            let controller = SelectedDirectoryOverviewController {
                GrowthHistoryController(
                    openReadOnlyStore: { try GrowthHistoryLocalStore.openReadOnly(in: fixture.support) }
                )
            }
            controller.select(fixture.root)
            await controller.readSaved()?.value
            let summary = try XCTUnwrap(controller.summary)
            XCTAssertEqual(summary.allocatedBytes, 0)
            XCTAssertEqual(summary.period?.rootDeltaBytes, -512)
            XCTAssertEqual(summary.spaceMetrics(isEnglish: english)[1].valueText, "0 B")

            let view = SelectedDirectoryOverviewView(isEnglish: english, controller: controller)
            let host = NSHostingView(rootView: AnyView(view))
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            XCTAssertTrue(host.window === window)
            XCTAssertFalse(window.isVisible || window.isKeyWindow)

            host.rootView = AnyView(EmptyView())
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(80))
            XCTAssertEqual(controller.phase, .idle)
            XCTAssertNil(controller.summary)
        }
    }
}
