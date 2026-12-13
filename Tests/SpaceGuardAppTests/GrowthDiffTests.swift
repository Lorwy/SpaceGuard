import AppKit
import ApplicationServices
import Darwin
import Foundation
import os
import SpaceGuardCore
import SpaceGuardScanner
@testable import SpaceGuardStorage
import SwiftUI
import Vision
import XCTest
@testable import SpaceGuardApp

/// 历史目录快照 Diff、近期新增三时间口径与只读总览仪表盘单元测试。
final class GrowthDiffTests: XCTestCase {
    private let volumeA = UUID(uuidString: "11111111-1111-1111-1111-111111111111") ?? UUID()
    private let volumeB = UUID(uuidString: "22222222-2222-2222-2222-222222222222") ?? UUID()

    @MainActor
    func testExplicitGrowthHistoryCaptureCancelAndFirstSaveAreSeparate() async throws {
        let f = try makeGrowthHistoryFixture()
        defer { try? FileManager.default.removeItem(at: f.home) }
        let controller = GrowthHistoryController(openStore: { try GrowthHistoryLocalStore.open(in: f.support) })
        XCTAssertEqual(controller.phase, .idle)
        controller.select(nil)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: f.support.path).isEmpty)
        controller.select(f.root.appendingPathComponent("not-created"))
        XCTAssertEqual(controller.phase, .unavailable)
        controller.select(f.root)
        XCTAssertEqual(controller.phase, .selected)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: f.support.path).isEmpty)
        controller.cancel()
        await controller.captureAndSave()
        XCTAssertEqual(controller.phase, .cancelled)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: f.support.path).isEmpty)

        let nested = f.root.appendingPathComponent("ordinary", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: false)
        try Data(repeating: 37, count: 16_384).write(to: nested.appendingPathComponent("not-indexed.dat"))
        controller.select(f.root)
        await controller.captureAndSave()
        XCTAssertEqual(controller.phase, .saved)
        guard case let .baselineUnavailable(current, reason) = controller.result else {
            return XCTFail("首次真实采集应保存批次但没有历史端点")
        }
        XCTAssertEqual(reason, .noAttemptAtCutoff)
        XCTAssertEqual(current.scan.rootPath, f.root.path)
        XCTAssertEqual(Set(current.directories.map(\.path)), [f.root.path, nested.path])
        XCTAssertGreaterThan(current.coverage.rootAllocatedBytes, 0)
        let privateFolder = try XCTUnwrap(try FileManager.default.contentsOfDirectory(
            at: f.support, includingPropertiesForKeys: nil
        ).first)
        let directoryMode = try FileManager.default.attributesOfItem(atPath: privateFolder.path)[.posixPermissions] as? NSNumber
        let db = privateFolder.appendingPathComponent("directory-history.sqlite3")
        let dbMode = try FileManager.default.attributesOfItem(atPath: db.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(directoryMode?.intValue, 0o700)
        XCTAssertEqual(dbMode?.intValue, 0o600)
        let reopened = try GrowthHistoryLocalStore.open(in: f.support)
        let roots = try await reopened.fileNodes(scanID: current.scan.id)
        let root = try XCTUnwrap(roots.first)
        let children = try await reopened.fileNodes(scanID: current.scan.id, parentID: root.id)
        XCTAssertEqual(children.map(\.node.path), [nested.path])
        let leaves = try await reopened.fileNodes(scanID: current.scan.id, parentID: try XCTUnwrap(children.first).id)
        XCTAssertTrue(leaves.isEmpty)
        try await reopened.close()
    }

    @MainActor
    func testExplicitGrowthHistoryCancellationDuringPreparationCreatesNoStore() async throws {
        let f = try makeGrowthHistoryFixture()
        defer { try? FileManager.default.removeItem(at: f.home) }
        let opened = AsyncStream<Void>.makeStream()
        let resume = AsyncStream<Void>.makeStream()
        let controller = GrowthHistoryController(
            openStore: { try GrowthHistoryLocalStore.open(in: f.support) },
            prepareCapture: { capture in
                opened.continuation.yield(())
                var iterator = resume.stream.makeAsyncIterator()
                _ = await iterator.next()
                return await capture.prepare()
            }
        )
        controller.select(f.root)
        guard controller.phase == .selected else { return XCTFail("未持有所选夹具根") }
        let task = Task { await controller.captureAndSave() }
        let began = await withTaskGroup(of: Bool.self) { tasks in
            tasks.addTask {
                var starting = opened.stream.makeAsyncIterator()
                return await starting.next() != nil
            }
            tasks.addTask {
                try? await Task.sleep(for: .seconds(3))
                return false
            }
            let first = await tasks.next() ?? false
            tasks.cancelAll()
            return first
        }
        controller.cancel()
        XCTAssertTrue(began)
        XCTAssertEqual(controller.phase, .cancelling)
        XCTAssertFalse(controller.canSelect)
        resume.continuation.finish()
        opened.continuation.finish()
        await task.value
        XCTAssertEqual(controller.phase, .cancelled)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: f.support.path).isEmpty)
    }

    @MainActor
    func testExplicitGrowthHistoryShowsPersistedFixtureBaselineAndActualSpan() async throws {
        let f = try makeGrowthHistoryFixture()
        defer { try? FileManager.default.removeItem(at: f.home) }
        let initial = try SelectedDirectorySampler(selectedDirectoryURL: f.root)
        let scope = try XCTUnwrap(initial.historyVolumeIdentity())
        let time = Date().addingTimeInterval(-7200)
        let old = try GrowthHistoryLocalStore.open(in: f.support)
        let baseline = try await old.saveSelectedHistory(
            rootPath: scope.rootPath, startedAt: time, finishedAt: time,
            coverage: ScanSnapshotCoverage(
                volumeUUID: scope.volumeUUID, rootIdentity: scope.rootIdentity, rootAllocatedBytes: 0,
                minimumAllocatedBytes: 0, directoryCount: 1
            ),
            directories: [FileNode(
                name: f.root.lastPathComponent, path: f.root.path, identity: scope.rootIdentity, fileType: .directory,
                size: SizeMetrics(logicalBytes: 0, allocatedBytes: 0),
                timestamps: TimestampSet(firstSeenAt: time), lastSeenAt: time, permissionState: .accessible
            )],
            snapshots: [DirectorySnapshot(
                identity: scope.rootIdentity, path: f.root.path, capturedAt: time, allocatedBytes: 0, fileCount: 0
            )]
        )
        try await old.close()
        try Data(repeating: 42, count: 16_384).write(to: f.root.appendingPathComponent("new-fixture.dat"))

        let controller = GrowthHistoryController(openStore: { try GrowthHistoryLocalStore.open(in: f.support) })
        controller.select(f.root)
        await controller.captureAndSave()
        guard case let .comparison(current, previous, span) = controller.result else {
            return XCTFail("真实当前采集应与临时库中的旧作用域比对")
        }
        XCTAssertEqual(previous.scan.id, baseline)
        XCTAssertEqual(current.coverage.rootIdentity, scope.rootIdentity)
        XCTAssertGreaterThan(current.coverage.rootAllocatedBytes, previous.coverage.rootAllocatedBytes)
        let persistedPrevious = try XCTUnwrap(previous.scan.finishedAt)
        let persistedCurrent = try XCTUnwrap(current.scan.finishedAt)
        XCTAssertEqual(persistedPrevious.timeIntervalSince(time), 0, accuracy: 0.000_001)
        XCTAssertEqual(span, persistedCurrent.timeIntervalSince(persistedPrevious))
        XCTAssertGreaterThanOrEqual(span, 7200)
        controller.window = .twentyFourHours
        await controller.refresh()
        if case let .baselineUnavailable(_, reason) = controller.result {
            XCTAssertEqual(reason, .noAttemptAtCutoff)
        } else {
            XCTFail("换窗口应重新核对 SQLite 历史，不继续展示上一个窗口")
        }
    }

    @MainActor
    func testExplicitGrowthHistoryUnknownVolumeDoesNotOpenStoreAndVerifiedFailureStoresOnlyAttempt() async throws {
        let f = try makeGrowthHistoryFixture()
        defer { try? FileManager.default.removeItem(at: f.home) }
        let unavailable = GrowthHistoryController(
            openStore: { try GrowthHistoryLocalStore.open(in: f.support) }, prepareCapture: { _ in .unavailable }
        )
        unavailable.select(f.root)
        await unavailable.captureAndSave()
        XCTAssertEqual(unavailable.phase, .unavailable)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: f.support.path).isEmpty)

        let sampler = try SelectedDirectorySampler(selectedDirectoryURL: f.root)
        let scope = try XCTUnwrap(sampler.historyVolumeIdentity())
        let time = Date()
        let failed = GrowthHistoryController(
            openStore: { try GrowthHistoryLocalStore.open(in: f.support) },
            prepareCapture: { _ in .failed(scope, startedAt: time, finishedAt: time) }
        )
        failed.select(f.root)
        await failed.captureAndSave()
        XCTAssertEqual(failed.phase, .failed)
        XCTAssertNil(failed.result)
        let reopened = try GrowthHistoryLocalStore.open(in: f.support)
        guard case let .unverified(scan) = try await reopened.latestSnapshotBatch(rootPath: f.root.path) else {
            return XCTFail("有可信根的失败应保留可辨认的尝试")
        }
        XCTAssertEqual(scan.status, .failed)
        let nodes = try await reopened.fileNodes(scanID: scan.id)
        XCTAssertTrue(nodes.isEmpty)
        try await reopened.close()
    }

    @MainActor
    func testSelectedDirectoryOverviewReadsSavedUsageAndTopFiveOnlyAfterExplicitAction() async throws {
        let fixture = try makeGrowthHistoryFixture()
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        let root = try XCTUnwrap((try SelectedDirectorySampler(selectedDirectoryURL: fixture.root)).historyVolumeIdentity())
        let scopes = try (1...6).map { index in
            let child = fixture.root.appendingPathComponent("fixture-\(index)", isDirectory: true)
            try FileManager.default.createDirectory(at: child, withIntermediateDirectories: false)
            return try XCTUnwrap((try SelectedDirectorySampler(selectedDirectoryURL: child)).historyVolumeIdentity())
        }
        let current = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970))
        try await Self.seedOverviewHistory(
            support: fixture.support, root: root, children: scopes, capturedAt: current
        )

        let controller = SelectedDirectoryOverviewController { .init(
            openStore: { throw GrowthHistoryLocalStore.ReadFailure.unavailable },
            openReadOnlyStore: { try GrowthHistoryLocalStore.openReadOnly(in: fixture.support) }
        ) }
        XCTAssertNil(controller.readSaved())
        controller.select(fixture.root)
        XCTAssertEqual(controller.phase, .selected)
        XCTAssertNil(controller.summary)
        let operation = try XCTUnwrap(controller.readSaved())
        await operation.value

        let summary = try XCTUnwrap(controller.summary)
        XCTAssertEqual(summary.allocatedBytes, 8192)
        XCTAssertEqual(summary.capturedAt, current)
        let period = try XCTUnwrap(summary.period)
        XCTAssertEqual(period.rootDeltaBytes, 4096)
        guard case let .measured(rows, 0) = summary.comparison else {
            return XCTFail("已保存快照应提供可比较排行")
        }
        XCTAssertEqual(period.baselineAt, current.addingTimeInterval(-7200))
        XCTAssertEqual(period.actualSpan, 7200)
        XCTAssertTrue(period.isOlderThanWindow)
        XCTAssertEqual(rows.map(\.deltaBytes), [600, 500, 400, 300, 200])
        XCTAssertEqual(rows.map { URL(fileURLWithPath: $0.path).lastPathComponent },
                       ["fixture-6", "fixture-5", "fixture-4", "fixture-3", "fixture-2"])

        let longer = try XCTUnwrap(controller.changeWindow(.sevenDays))
        XCTAssertNil(controller.summary)
        await longer.value
        XCTAssertEqual(controller.summary?.comparison, .noBaseline)
        XCTAssertNil(controller.summary?.period)
        XCTAssertEqual(controller.summary?.rootChangeText(isEnglish: true), "Unknown")
        XCTAssertEqual(controller.summary?.allocatedBytes, 8192)

        let other = fixture.home.appendingPathComponent("other", isDirectory: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: false)
        controller.select(other)
        XCTAssertNil(controller.summary)
        let unknown = try XCTUnwrap(controller.readSaved())
        await unknown.value
        XCTAssertEqual(controller.phase, .historyNoRecords)
        XCTAssertNil(controller.summary)
        controller.dismiss()
        XCTAssertEqual(controller.phase, .idle)
        XCTAssertNil(controller.selectedPath)
    }

    @MainActor
    func testSelectedDirectoryOverviewUsesExactWindowAndDropsPendingComparisonOnDismiss() async throws {
        let fixture = try makeGrowthHistoryFixture()
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        let root = try XCTUnwrap((try SelectedDirectorySampler(selectedDirectoryURL: fixture.root)).historyVolumeIdentity())
        let child = fixture.root.appendingPathComponent("child", isDirectory: true)
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: false)
        let childScope = try XCTUnwrap((try SelectedDirectorySampler(selectedDirectoryURL: child)).historyVolumeIdentity())
        let current = Date(timeIntervalSince1970: 1_800_000_000)
        try await Self.seedOverviewHistory(
            support: fixture.support, root: root, children: [childScope], capturedAt: current, baselineSpan: 3600
        )
        let controller = SelectedDirectoryOverviewController { .init(
            openStore: { throw GrowthHistoryLocalStore.ReadFailure.unavailable },
            openReadOnlyStore: { try GrowthHistoryLocalStore.openReadOnly(in: fixture.support) }
        ) }
        controller.select(fixture.root)
        let read = try XCTUnwrap(controller.readSaved())
        await read.value
        let period = try XCTUnwrap(controller.summary?.period)
        guard case let .measured(rows, 0) = controller.summary?.comparison else {
            return XCTFail("应有可比较的精确窗口")
        }
        XCTAssertEqual(rows.map(\.deltaBytes), [100])
        XCTAssertEqual(period.baselineAt, current.addingTimeInterval(-3600))
        XCTAssertEqual(period.actualSpan, 3600)
        XCTAssertFalse(period.isOlderThanWindow)
        XCTAssertNotEqual(period.durationText(isEnglish: true), "Unknown")
        XCTAssertNotEqual(period.durationText(isEnglish: false), "未知")

        let pending = try XCTUnwrap(controller.changeWindow(.sevenDays))
        XCTAssertNil(controller.summary)
        controller.dismiss()
        await pending.value
        XCTAssertEqual(controller.phase, .idle)
        XCTAssertNil(controller.summary)
    }

    @MainActor
    func testSelectedDirectoryOverviewDoesNotCreateMissingHistory() async throws {
        let fixture = try makeGrowthHistoryFixture()
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        let controller = SelectedDirectoryOverviewController { .init(
            openStore: { throw GrowthHistoryLocalStore.ReadFailure.unavailable },
            openReadOnlyStore: { try GrowthHistoryLocalStore.openReadOnly(in: fixture.support) }
        ) }
        controller.select(fixture.root)
        XCTAssertNil(controller.summary)
        let operation = try XCTUnwrap(controller.readSaved())
        await operation.value
        XCTAssertEqual(controller.phase, .historyNoRecords)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: fixture.support.path).isEmpty)
        XCTAssertNil(controller.summary)
    }

    private static func seedOverviewHistory(
        support: URL, root: SelectedDirectoryVolumeIdentity, children: [SelectedDirectoryVolumeIdentity],
        capturedAt: Date, baselineSpan: TimeInterval = 7200, emptyBaseline: Bool = false
    ) async throws {
        let store = try GrowthHistoryLocalStore.open(in: support)
        for baseline in [true, false] {
            let scopes = baseline && emptyBaseline ? [root] : [root] + children
            let time = baseline ? capturedAt.addingTimeInterval(-baselineSpan) : capturedAt
            let amounts: [Int64] = baseline ? [4096] + Array(repeating: 0, count: scopes.count - 1)
                : [8192] + children.indices.map { Int64($0 + 1) * 100 }
            _ = try await store.saveSelectedHistory(
                rootPath: root.rootPath, startedAt: time, finishedAt: time,
                coverage: .init(volumeUUID: root.volumeUUID, rootIdentity: root.rootIdentity,
                                rootAllocatedBytes: amounts[0], minimumAllocatedBytes: 0, directoryCount: scopes.count),
                directories: scopes.map {
                    .init(name: URL(fileURLWithPath: $0.rootPath).lastPathComponent, path: $0.rootPath,
                          identity: $0.rootIdentity, fileType: .directory, size: .init(logicalBytes: 0, allocatedBytes: 0),
                          timestamps: .init(firstSeenAt: time), lastSeenAt: time, permissionState: .accessible)
                },
                snapshots: zip(scopes, amounts).map {
                    .init(identity: $0.0.rootIdentity, path: $0.0.rootPath, capturedAt: time, allocatedBytes: $0.1, fileCount: 0)
                }
            )
        }
    }

    private func makeGrowthHistoryFixture() throws -> (home: URL, root: URL, support: URL) {
        let canonical = try XCTUnwrap(realpath(FileManager.default.temporaryDirectory.path, nil))
        defer { free(canonical) }
        let temporary = URL(fileURLWithPath: String(cString: canonical), isDirectory: true)
        let home = temporary.appendingPathComponent("spaceguard-history-test-\(UUID().uuidString)", isDirectory: true)
        let root = home.appendingPathComponent("chosen-directory", isDirectory: true)
        let support = home.appendingPathComponent("app-data", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: false)
        return (home, root, support)
    }

    func testSnapshotDiffAcrossAllTimeWindows() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let engine = SnapshotDiffEngine()

        let idExpanded = FileIdentity(volumeID: 1, fileID: 101)
        let idShrunk = FileIdentity(volumeID: 1, fileID: 102)
        let idRemoved = FileIdentity(volumeID: 1, fileID: 103)
        let idAdded = FileIdentity(volumeID: 1, fileID: 104)

        let base1h = makeBatch(
            rootPath: "/Users/test",
            volumeUUID: volumeA,
            volumeID: 1,
            capturedAt: now.addingTimeInterval(-3600),
            snapshots: [
                DirectorySnapshot(identity: idExpanded, path: "/Users/test/DerivedData", capturedAt: now.addingTimeInterval(-3600), allocatedBytes: 1_000, fileCount: 10),
                DirectorySnapshot(identity: idShrunk, path: "/Users/test/Logs", capturedAt: now.addingTimeInterval(-3600), allocatedBytes: 800, fileCount: 8),
                DirectorySnapshot(identity: idRemoved, path: "/Users/test/OldTemp", capturedAt: now.addingTimeInterval(-3600), allocatedBytes: 500, fileCount: 5)
            ],
            verifiedRootAllocatedBytes: 2_300,
            existenceEvidence: .completeDirectorySet([idExpanded, idShrunk, idRemoved])
        )

        let base24h = makeBatch(
            rootPath: "/Users/test",
            volumeUUID: volumeA,
            volumeID: 1,
            capturedAt: now.addingTimeInterval(-86_400),
            snapshots: [
                DirectorySnapshot(identity: idExpanded, path: "/Users/test/DerivedData", capturedAt: now.addingTimeInterval(-86_400), allocatedBytes: 500, fileCount: 5)
            ],
            verifiedRootAllocatedBytes: 500,
            existenceEvidence: .completeDirectorySet([idExpanded])
        )

        let base7d = makeBatch(
            rootPath: "/Users/test",
            volumeUUID: volumeA,
            volumeID: 1,
            capturedAt: now.addingTimeInterval(-7 * 86_400),
            snapshots: [
                DirectorySnapshot(identity: idExpanded, path: "/Users/test/DerivedData", capturedAt: now.addingTimeInterval(-7 * 86_400), allocatedBytes: 200, fileCount: 2)
            ],
            verifiedRootAllocatedBytes: 200,
            existenceEvidence: .completeDirectorySet([idExpanded])
        )

        let base30d = makeBatch(
            rootPath: "/Users/test",
            volumeUUID: volumeA,
            volumeID: 1,
            capturedAt: now.addingTimeInterval(-30 * 86_400),
            snapshots: [
                DirectorySnapshot(identity: idExpanded, path: "/Users/test/DerivedData", capturedAt: now.addingTimeInterval(-30 * 86_400), allocatedBytes: 100, fileCount: 1)
            ],
            verifiedRootAllocatedBytes: 100,
            existenceEvidence: .completeDirectorySet([idExpanded])
        )

        let current = makeBatch(
            rootPath: "/Users/test/",
            volumeUUID: volumeA,
            volumeID: 1,
            capturedAt: now,
            snapshots: [
                DirectorySnapshot(identity: idExpanded, path: "/Users/test/DerivedData", capturedAt: now, allocatedBytes: 2_500, fileCount: 25),
                DirectorySnapshot(identity: idShrunk, path: "/Users/test/Logs", capturedAt: now, allocatedBytes: 300, fileCount: 3),
                DirectorySnapshot(identity: idAdded, path: "/Users/test/NewModel", capturedAt: now, allocatedBytes: 4_000, fileCount: 4)
            ],
            verifiedRootAllocatedBytes: 6_800,
            existenceEvidence: .completeDirectorySet([idExpanded, idShrunk, idAdded])
        )

        let allBatches = [base1h, base24h, base7d, base30d]

        // 1h 窗口：同时验证 added / expanded / shrunk / removed 及按净增长降序排序
        let report1h = engine.compare(batches: allBatches, current: current, window: .oneHour)
        XCTAssertTrue(report1h.comparability.isComparable)
        XCTAssertEqual(report1h.entries.map(\.status), [.added, .expanded, .shrunk, .removed])
        XCTAssertEqual(report1h.entries.map(\.deltaBytes), [4_000, 1_500, -500, -500])

        // 24h / 7d / 30d 窗口：验证各自精准命中对应窗口基线
        let report24h = engine.compare(batches: allBatches, current: current, window: .twentyFourHours)
        XCTAssertTrue(report24h.comparability.isComparable)
        XCTAssertEqual(report24h.baselineCapturedAt, base24h.capturedAt)
        XCTAssertEqual(report24h.entries.first { $0.identity == idExpanded }?.deltaBytes, 2_000)

        let report7d = engine.compare(batches: allBatches, current: current, window: .sevenDays)
        XCTAssertTrue(report7d.comparability.isComparable)
        XCTAssertEqual(report7d.baselineCapturedAt, base7d.capturedAt)
        XCTAssertEqual(report7d.entries.first { $0.identity == idExpanded }?.deltaBytes, 2_300)

        let report30d = engine.compare(batches: allBatches, current: current, window: .thirtyDays)
        XCTAssertTrue(report30d.comparability.isComparable)
        XCTAssertEqual(report30d.baselineCapturedAt, base30d.capturedAt)
        XCTAssertEqual(report30d.entries.first { $0.identity == idExpanded }?.deltaBytes, 2_400)
    }

    func testSnapshotDiffBlocksVolumeMismatchAndMarksUnknown() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let engine = SnapshotDiffEngine()
        let dirID = FileIdentity(volumeID: 1, fileID: 201)

        let baseline = makeBatch(
            rootPath: "/Volumes/Work",
            volumeUUID: volumeA,
            volumeID: 1,
            capturedAt: now.addingTimeInterval(-3600),
            snapshots: [
                DirectorySnapshot(identity: dirID, path: "/Volumes/Work/Data", capturedAt: now.addingTimeInterval(-3600), allocatedBytes: 9_000, fileCount: 9)
            ]
        )

        let current = makeBatch(
            rootPath: "/Volumes/Work",
            volumeUUID: volumeB,
            volumeID: 2,
            capturedAt: now,
            snapshots: []
        )

        let report = engine.compare(baseline: baseline, current: current, window: .oneHour)
        XCTAssertFalse(report.comparability.isComparable)
        XCTAssertNil(report.totalNetGrowthBytes)
        XCTAssertTrue(report.entries.allSatisfy { $0.status == .unknown && $0.deltaBytes == nil })
        XCTAssertFalse(report.entries.contains { $0.status == .removed })
    }

    func testSnapshotDiffBlocksRootPathMismatchAndIncompleteScans() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let engine = SnapshotDiffEngine()
        let dirID = FileIdentity(volumeID: 1, fileID: 301)

        let completeBase = makeBatch(
            rootPath: "/Users/test",
            volumeUUID: volumeA,
            volumeID: 1,
            capturedAt: now.addingTimeInterval(-3600),
            snapshots: [
                DirectorySnapshot(identity: dirID, path: "/Users/test/Library", capturedAt: now.addingTimeInterval(-3600), allocatedBytes: 5_000, fileCount: 5)
            ]
        )

        // 1. 根目录不一致拦截
        let differentRootCurrent = makeBatch(
            rootPath: "/Users/other",
            volumeUUID: volumeA,
            volumeID: 1,
            capturedAt: now,
            snapshots: []
        )
        let rootReport = engine.compare(baseline: completeBase, current: differentRootCurrent, window: .oneHour)
        XCTAssertFalse(rootReport.comparability.isComparable)
        XCTAssertTrue(rootReport.entries.allSatisfy { $0.status == .unknown })

        // 2. 存在权限缺口（partialWithGaps / inaccessibleCount > 0）拦截
        let gappedCurrent = makeBatch(
            rootPath: "/Users/test",
            volumeUUID: volumeA,
            volumeID: 1,
            capturedAt: now,
            coverageScope: .partialWithGaps,
            coverageReasons: [.hasInaccessiblePaths],
            inaccessibleCount: 3,
            snapshots: []
        )
        let gapReport = engine.compare(baseline: completeBase, current: gappedCurrent, window: .oneHour)
        XCTAssertFalse(gapReport.comparability.isComparable)
        XCTAssertTrue(gapReport.entries.allSatisfy { $0.status == .unknown && $0.deltaBytes == nil })
        XCTAssertTrue(gapReport.topGrowthEntries(limit: 5).isEmpty)

        // 3. 局部子树 / 取消扫描拦截
        let cancelledCurrent = makeBatch(
            rootPath: "/Users/test",
            volumeUUID: volumeA,
            volumeID: 1,
            capturedAt: now,
            coverageScope: .partialCancelled,
            coverageReasons: [.cancelled],
            snapshots: []
        )
        let cancelReport = engine.compare(baseline: completeBase, current: cancelledCurrent, window: .oneHour)
        XCTAssertFalse(cancelReport.comparability.isComparable)
        XCTAssertFalse(cancelReport.entries.contains { $0.status == .removed })
    }

    func testSnapshotDiffGapPathProtectsDirectoryFromFalseRemoval() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let engine = SnapshotDiffEngine()
        let protectedID = FileIdentity(volumeID: 1, fileID: 401)

        let baseline = makeBatch(
            rootPath: "/Users/test",
            volumeUUID: volumeA,
            volumeID: 1,
            capturedAt: now.addingTimeInterval(-3600),
            snapshots: [
                DirectorySnapshot(identity: protectedID, path: "/Users/test/Secret", capturedAt: now.addingTimeInterval(-3600), allocatedBytes: 2_048, fileCount: 2)
            ]
        )

        let currentWithGapPath = makeBatch(
            rootPath: "/Users/test",
            volumeUUID: volumeA,
            volumeID: 1,
            capturedAt: now,
            gapPaths: ["/Users/test/Secret"],
            snapshots: []
        )

        let report = engine.compare(baseline: baseline, current: currentWithGapPath, window: .oneHour)
        XCTAssertEqual(report.entries.first?.status, .unknown)
        XCTAssertNil(report.entries.first?.deltaBytes)
    }

    func testBaselineGapPathProtectsDirectoryFromFalseAddition() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let engine = SnapshotDiffEngine()
        let shieldedID = FileIdentity(volumeID: 1, fileID: 402)

        // 基线声称拥有 completeDirectorySet（但不含 shieldedID），同时在 gapPaths 中记录了 /Users/test/Shielded
        let baselineWithGapPath = makeBatch(
            rootPath: "/Users/test",
            volumeUUID: volumeA,
            volumeID: 1,
            capturedAt: now.addingTimeInterval(-3600),
            gapPaths: ["/Users/test/Shielded"],
            snapshots: [],
            verifiedRootAllocatedBytes: 1_000,
            existenceEvidence: .completeDirectorySet([])
        )

        let current = makeBatch(
            rootPath: "/Users/test",
            volumeUUID: volumeA,
            volumeID: 1,
            capturedAt: now,
            snapshots: [
                DirectorySnapshot(identity: shieldedID, path: "/Users/test/Shielded/Cache", capturedAt: now, allocatedBytes: 5_000_000, fileCount: 10)
            ],
            verifiedRootAllocatedBytes: 6_000_000,
            existenceEvidence: .completeDirectorySet([shieldedID])
        )

        let report = engine.compare(baseline: baselineWithGapPath, current: current, window: .oneHour)
        XCTAssertTrue(report.comparability.isComparable)
        XCTAssertEqual(report.entries.count, 1)
        XCTAssertEqual(report.entries.first?.status, .unknown)
        XCTAssertNil(report.entries.first?.deltaBytes)
        XCTAssertTrue(report.topGrowthEntries(limit: 5).isEmpty)
    }

    func testRecentAdditionsSeparatesThreeTimestampsAndIdentifiesOlderOrigin() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .current
        let referenceDate = Date(timeIntervalSince1970: 1_800_000_000) // 固定参考点

        let todayItem = RecentAdditionItem(
            identity: FileIdentity(volumeID: 1, fileID: 1),
            name: "today.bin",
            path: "/Users/test/Downloads/today.bin",
            logicalBytes: 1_000,
            allocatedBytes: 1_024,
            firstSeenAt: referenceDate.addingTimeInterval(-600),
            createdAt: referenceDate.addingTimeInterval(-600),
            dateAddedAt: nil
        )

        let sevenDaysItem = RecentAdditionItem(
            identity: FileIdentity(volumeID: 1, fileID: 2),
            name: "week.log",
            path: "/Users/test/Logs/week.log",
            logicalBytes: 2_000,
            allocatedBytes: 2_048,
            firstSeenAt: referenceDate.addingTimeInterval(-3 * 86_400),
            createdAt: referenceDate.addingTimeInterval(-3 * 86_400),
            dateAddedAt: referenceDate.addingTimeInterval(-3 * 86_400)
        )

        let thirtyDaysItem = RecentAdditionItem(
            identity: FileIdentity(volumeID: 1, fileID: 3),
            name: "month.dmg",
            path: "/Users/test/Downloads/month.dmg",
            logicalBytes: 4_000,
            allocatedBytes: 4_096,
            firstSeenAt: referenceDate.addingTimeInterval(-15 * 86_400),
            createdAt: referenceDate.addingTimeInterval(-15 * 86_400),
            dateAddedAt: nil
        )

        let unpackedOldOriginItem = RecentAdditionItem(
            identity: FileIdentity(volumeID: 1, fileID: 4),
            name: "legacy-sdk.a",
            path: "/Users/test/Projects/legacy-sdk.a",
            logicalBytes: 8_000,
            allocatedBytes: 8_192,
            firstSeenAt: referenceDate.addingTimeInterval(-120),
            createdAt: referenceDate.addingTimeInterval(-120 * 86_400),
            dateAddedAt: nil
        )

        // 校验三时间口径严格分离与缺失展示
        XCTAssertEqual(todayItem.formattedDateAddedAt(), "—")
        XCTAssertNotEqual(sevenDaysItem.formattedDateAddedAt(), "—")
        XCTAssertNotEqual(unpackedOldOriginItem.formattedFirstSeen(), unpackedOldOriginItem.formattedCreatedAt())

        let classifier = RecentAdditionsClassifier()
        let sections = classifier.groupItems(
            [todayItem, sevenDaysItem, thirtyDaysItem, unpackedOldOriginItem],
            relativeTo: referenceDate,
            calendar: calendar
        )

        XCTAssertEqual(sections.map(\.group), [.today, .lastSevenDays, .lastThirtyDays, .olderOriginRecentlyDiscovered])
        XCTAssertEqual(sections[0].items.map(\.name), ["today.bin"])
        XCTAssertEqual(sections[1].items.map(\.name), ["week.log"])
        XCTAssertEqual(sections[2].items.map(\.name), ["month.dmg"])
        XCTAssertEqual(sections[3].items.map(\.name), ["legacy-sdk.a"])
    }

    @MainActor
    func testOverviewDashboardReadOnlyGateFourMetricsCoverageAndTopFive() {
        XCTAssertFalse(OverviewDashboardViewModel.allowsDirectDeletion)

        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var baseSnapshots: [DirectorySnapshot] = []
        var currSnapshots: [DirectorySnapshot] = []

        // 构造 7 个暴涨目录，验证 Top 5 严格截断至前 5 名
        for index in 1...7 {
            let id = FileIdentity(volumeID: 1, fileID: UInt64(500 + index))
            let path = "/Users/test/Dir\(index)"
            baseSnapshots.append(
                DirectorySnapshot(identity: id, path: path, capturedAt: now.addingTimeInterval(-86_400), allocatedBytes: 1_000, fileCount: 1)
            )
            currSnapshots.append(
                DirectorySnapshot(identity: id, path: path, capturedAt: now, allocatedBytes: Int64(1_000 + index * 1_000), fileCount: 2)
            )
        }

        let baseBatch = makeBatch(
            rootPath: "/Users/test",
            volumeUUID: volumeA,
            volumeID: 1,
            capturedAt: now.addingTimeInterval(-86_400),
            snapshots: baseSnapshots
        )

        let currBatch = makeBatch(
            rootPath: "/Users/test",
            volumeUUID: volumeA,
            volumeID: 1,
            capturedAt: now,
            snapshots: currSnapshots
        )

        let capacity = OverviewCapacityBreakdown(
            logicalBytes: 100_000,
            allocatedBytes: 80_000,
            estimatedReclaimableBytes: nil,
            actualFreedBytes: nil
        )
        let coverageWithGaps = OverviewCoverageSummary(
            coverageScope: .partialWithGaps,
            coverageReasons: [.hasInaccessiblePaths],
            scannedCount: 500,
            inaccessibleCount: 12,
            datalessSkippedCount: 2,
            volumeBoundaryCount: 1
        )

        var navigatedTargets: [OverviewGuideDestination] = []
        let viewModel = OverviewDashboardViewModel(
            capacityBreakdown: capacity,
            coverageSummary: coverageWithGaps,
            historicalBatches: [baseBatch],
            currentBatch: currBatch,
            topGrowthWindow: .twentyFourHours,
            onRequestNavigate: { destination in
                navigatedTargets.append(destination)
            }
        )

        // 只读门禁
        XCTAssertFalse(viewModel.allowsDirectDeletion)

        // 四口径校验
        XCTAssertEqual(viewModel.capacityBreakdown?.formattedEstimatedReclaimableBytes, "未知")
        XCTAssertEqual(viewModel.capacityBreakdown?.formattedActualFreedBytes, "暂无 / 0 B")

        // 权限缺口绝不显示虚假 100%
        XCTAssertFalse(viewModel.coverageSummary?.isCompleteCoverage ?? true)
        XCTAssertTrue(viewModel.coverageSummary?.honestCoverageLabel.contains("12") ?? false)
        XCTAssertTrue(viewModel.coverageSummary?.honestCoverageLabel.contains("未达 100%") ?? false)

        // Top 5 暴涨排行校验
        XCTAssertEqual(viewModel.topGrowthEntries.count, 5)
        XCTAssertEqual(viewModel.topGrowthEntries.map(\.deltaBytes), [7_000, 6_000, 5_000, 4_000, 3_000])

        // 只读跳转引导校验
        viewModel.navigate(to: .radar)
        viewModel.navigate(to: .clean)
        XCTAssertEqual(navigatedTargets, [.radar, .clean])
        XCTAssertEqual(OverviewGuideDestination.radar.appDestination, .radar)
        XCTAssertEqual(OverviewGuideDestination.growth.appDestination, .growth)
        XCTAssertEqual(OverviewGuideDestination.clean.appDestination, .clean)
    }

    // MARK: - 测试辅助构造方法

    func testThresholdCrossingWithoutExistenceEvidenceRemainsUnknownAndExcludedFromTop() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let engine = SnapshotDiffEngine()
        let crossedInID = FileIdentity(volumeID: 1, fileID: 601) // 40MB -> 60MB 跨入快照阈值
        let crossedOutID = FileIdentity(volumeID: 1, fileID: 602) // 60MB -> 40MB 跨出快照阈值

        let baseline = makeBatch(
            rootPath: "/Users/test",
            volumeUUID: volumeA,
            volumeID: 1,
            capturedAt: now.addingTimeInterval(-3600),
            snapshots: [
                DirectorySnapshot(identity: crossedOutID, path: "/Users/test/CrossedOut", capturedAt: now.addingTimeInterval(-3600), allocatedBytes: 60_000_000, fileCount: 60)
            ],
            existenceEvidence: .snapshotsOnly
        )

        let current = makeBatch(
            rootPath: "/Users/test",
            volumeUUID: volumeA,
            volumeID: 1,
            capturedAt: now,
            snapshots: [
                DirectorySnapshot(identity: crossedInID, path: "/Users/test/CrossedIn", capturedAt: now, allocatedBytes: 60_000_000, fileCount: 60)
            ],
            existenceEvidence: .snapshotsOnly
        )

        let report = engine.compare(baseline: baseline, current: current, window: .oneHour)
        XCTAssertTrue(report.comparability.isComparable)
        XCTAssertEqual(report.entries.count, 2)
        XCTAssertTrue(report.entries.allSatisfy { $0.status == .unknown && $0.deltaBytes == nil })
        XCTAssertTrue(report.topGrowthEntries(limit: 5).isEmpty)
        XCTAssertNil(report.totalNetDeltaBytes)
        XCTAssertEqual(GrowthDiffViewModel.formatDeltaBytes(report.totalNetDeltaBytes), "未知")
    }

    func testTotalNetDeltaUsesVerifiedRootAndAvoidsParentChildDoubleCounting() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let engine = SnapshotDiffEngine()
        let parentID = FileIdentity(volumeID: 1, fileID: 701)
        let childID = FileIdentity(volumeID: 1, fileID: 702)

        let baseline = makeBatch(
            rootPath: "/Users/test",
            volumeUUID: volumeA,
            volumeID: 1,
            capturedAt: now.addingTimeInterval(-3600),
            snapshots: [
                DirectorySnapshot(identity: parentID, path: "/Users/test/Projects", capturedAt: now.addingTimeInterval(-3600), allocatedBytes: 5_000, fileCount: 5),
                DirectorySnapshot(identity: childID, path: "/Users/test/Projects/Build", capturedAt: now.addingTimeInterval(-3600), allocatedBytes: 2_000, fileCount: 2)
            ],
            verifiedRootAllocatedBytes: 10_000,
            existenceEvidence: .completeDirectorySet([parentID, childID])
        )

        let current = makeBatch(
            rootPath: "/Users/test",
            volumeUUID: volumeA,
            volumeID: 1,
            capturedAt: now,
            snapshots: [
                DirectorySnapshot(identity: parentID, path: "/Users/test/Projects", capturedAt: now, allocatedBytes: 8_000, fileCount: 8),
                DirectorySnapshot(identity: childID, path: "/Users/test/Projects/Build", capturedAt: now, allocatedBytes: 4_000, fileCount: 4)
            ],
            verifiedRootAllocatedBytes: 13_000,
            existenceEvidence: .completeDirectorySet([parentID, childID])
        )

        // 父目录 +3000、子目录 +2000，若错误累加会得出 5000；正确口径应为经核验根目录差 13000 - 10000 = 3000
        let report = engine.compare(baseline: baseline, current: current, window: .oneHour)
        XCTAssertEqual(report.totalNetDeltaBytes, 3_000)

        // 若当前缺少经核验的根目录总量，全局净增长必须为 nil（展示为“未知”，不能显示 0）
        let unverifiedCurrent = makeBatch(
            rootPath: "/Users/test",
            volumeUUID: volumeA,
            volumeID: 1,
            capturedAt: now,
            snapshots: current.snapshots,
            verifiedRootAllocatedBytes: nil,
            existenceEvidence: .completeDirectorySet([parentID, childID])
        )
        let unverifiedReport = engine.compare(baseline: baseline, current: unverifiedCurrent, window: .oneHour)
        XCTAssertNil(unverifiedReport.totalNetDeltaBytes)
        XCTAssertEqual(GrowthDiffViewModel.formatDeltaBytes(unverifiedReport.totalNetDeltaBytes), "未知")
    }

    func testReversedTimelineRejectedAndStaleBaselineSpanReported() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let engine = SnapshotDiffEngine()
        let dirID = FileIdentity(volumeID: 1, fileID: 801)

        // 1. 显式逆序（基线晚于当前）必须被拒绝
        let futureBaseline = makeBatch(
            rootPath: "/Users/test",
            volumeUUID: volumeA,
            volumeID: 1,
            capturedAt: now.addingTimeInterval(3600),
            snapshots: [
                DirectorySnapshot(identity: dirID, path: "/Users/test/App", capturedAt: now.addingTimeInterval(3600), allocatedBytes: 1_000, fileCount: 1)
            ],
            verifiedRootAllocatedBytes: 1_000
        )
        let current = makeBatch(
            rootPath: "/Users/test",
            volumeUUID: volumeA,
            volumeID: 1,
            capturedAt: now,
            snapshots: [
                DirectorySnapshot(identity: dirID, path: "/Users/test/App", capturedAt: now, allocatedBytes: 2_000, fileCount: 2)
            ],
            verifiedRootAllocatedBytes: 2_000
        )

        let reversedReport = engine.compare(baseline: futureBaseline, current: current, window: .oneHour)
        XCTAssertFalse(reversedReport.comparability.isComparable)
        XCTAssertNil(reversedReport.actualSpan)
        XCTAssertNil(reversedReport.totalNetDeltaBytes)
        XCTAssertTrue(reversedReport.comparability.reasons.contains {
            if case .reversedTimeline = $0 { return true }
            return false
        })

        // 2. 陈旧基线（选 1h 窗口但基线来自 7 天前）应准确记录实际跨度并标记陈旧
        let staleBaseline = makeBatch(
            rootPath: "/Users/test",
            volumeUUID: volumeA,
            volumeID: 1,
            capturedAt: now.addingTimeInterval(-7 * 86_400),
            snapshots: [
                DirectorySnapshot(identity: dirID, path: "/Users/test/App", capturedAt: now.addingTimeInterval(-7 * 86_400), allocatedBytes: 500, fileCount: 1)
            ],
            verifiedRootAllocatedBytes: 500
        )
        let staleReport = engine.compare(batches: [staleBaseline], current: current, window: .oneHour)
        XCTAssertTrue(staleReport.comparability.isComparable)
        XCTAssertEqual(staleReport.actualSpan, 7 * 86_400)
        XCTAssertTrue(staleReport.isStaleBaselineForWindow)
        XCTAssertTrue(staleReport.actualSpanDescription.contains("7 天前"))
        XCTAssertTrue(staleReport.actualSpanDescription.contains("陈旧基线"))
    }

    @MainActor
    func testExampleDatasetStandardScenarioCoversFourWindowsTopFiveAndMissingAsUnknown() {
        let payload = InsightExampleDataset.payload(for: .standard)
        XCTAssertFalse(OverviewDashboardViewModel.allowsDirectDeletion)
        XCTAssertEqual(payload.currentBatch?.rootPath, InsightExampleDataset.rootPath)
        XCTAssertTrue(payload.currentBatch?.rootPath.hasPrefix("spaceguard-example:/") ?? false)
        XCTAssertEqual(payload.capacityBreakdown?.logicalBytes, 42_800_000_000)
        XCTAssertEqual(payload.capacityBreakdown?.allocatedBytes, 36_200_000_000)
        XCTAssertEqual(payload.capacityBreakdown?.estimatedReclaimableBytes, 4_800_000_000)
        XCTAssertNil(payload.capacityBreakdown?.actualFreedBytes)
        XCTAssertEqual(payload.capacityBreakdown?.formattedActualFreedBytes, "暂无 / 0 B")
        XCTAssertTrue(payload.coverageSummary?.isCompleteCoverage ?? false)

        let overviewVM = OverviewDashboardViewModel(
            capacityBreakdown: payload.capacityBreakdown,
            coverageSummary: payload.coverageSummary,
            historicalBatches: payload.historicalBatches,
            currentBatch: payload.currentBatch,
            topGrowthWindow: .oneHour
        )
        let growthVM = GrowthDiffViewModel(
            historicalBatches: payload.historicalBatches,
            currentBatch: payload.currentBatch,
            recentItems: payload.recentItems,
            selectedWindow: .oneHour,
            referenceDate: payload.referenceDate
        )

        var netDeltas: [GrowthTimeWindow: Int64] = [:]
        for window in GrowthTimeWindow.allCases {
            overviewVM.topGrowthWindow = window
            growthVM.selectedWindow = window

            let report = growthVM.diffReport
            XCTAssertTrue(report.comparability.isComparable, "窗口 \(window.shortLabel) 应保持同卷同根可比")
            XCTAssertFalse(report.isStaleBaselineForWindow, "窗口 \(window.shortLabel) 应匹配对应基线而非陈旧基线")
            XCTAssertNotNil(report.totalNetDeltaBytes)
            netDeltas[window] = report.totalNetDeltaBytes

            // 6 个净增长目录在总览严格截断为 Top 5，且不包含缺失或缩减目录
            let topFive = overviewVM.topGrowthEntries
            XCTAssertEqual(topFive.count, 5)
            XCTAssertTrue(topFive.allSatisfy { ($0.deltaBytes ?? 0) > 0 && ($0.status == .expanded || $0.status == .added) })

            // 缩减目录保持 .shrunk
            let shrunk = report.entries.first { $0.displayName == "TempExports" }
            XCTAssertEqual(shrunk?.status, .shrunk)
            XCTAssertLessThan(shrunk?.deltaBytes ?? 0, 0)

            // 当前批次缺席但无独立存在性证据的目录必须保守标为 .unknown，绝不误判为 .removed
            let missing = report.entries.first { $0.displayName == "ThresholdArchive" }
            XCTAssertEqual(missing?.status, .unknown)
            XCTAssertNil(missing?.deltaBytes)
            XCTAssertFalse(topFive.contains { $0.displayName == "ThresholdArchive" })
        }

        // 四个窗口的全局净增长应严格递增：1h < 24h < 7d < 30d
        XCTAssertLessThan(netDeltas[.oneHour] ?? 0, netDeltas[.twentyFourHours] ?? 0)
        XCTAssertLessThan(netDeltas[.twentyFourHours] ?? 0, netDeltas[.sevenDays] ?? 0)
        XCTAssertLessThan(netDeltas[.sevenDays] ?? 0, netDeltas[.thirtyDays] ?? 0)

        // 近期新增三时间口径与 30 天边界校验（不把首次观测当创建）
        let sections = growthVM.recentSections
        XCTAssertEqual(
            sections.map(\.group),
            [.today, .lastSevenDays, .lastThirtyDays, .olderOriginRecentlyDiscovered]
        )
        XCTAssertFalse(sections.flatMap(\.items).contains { $0.name == "old-baseline-snapshot.bin" })
        let todayItem = sections[0].items.first
        XCTAssertEqual(todayItem?.formattedDateAddedAt(), "—")
        XCTAssertEqual(todayItem?.isFirstSeenBackedByPersistentLedger, false)
        let olderItem = sections[3].items.first
        XCTAssertEqual(olderItem?.name, "legacy-sdk-archive.tar")
        XCTAssertNotEqual(olderItem?.formattedFirstSeen(), olderItem?.formattedCreatedAt())
    }

    @MainActor
    func testExampleDatasetUnknownCoverageAndEmptyScenarios() {
        let unknownPayload = InsightExampleDataset.payload(for: .unknownCoverage)
        XCTAssertEqual(unknownPayload.capacityBreakdown?.formattedEstimatedReclaimableBytes, "未知")
        XCTAssertEqual(unknownPayload.capacityBreakdown?.formattedActualFreedBytes, "暂无 / 0 B")
        XCTAssertEqual(unknownPayload.coverageSummary?.isCompleteCoverage, false)
        XCTAssertTrue(unknownPayload.coverageSummary?.honestCoverageLabel.contains("未达 100%") ?? false)

        let unknownGrowthVM = GrowthDiffViewModel(
            historicalBatches: unknownPayload.historicalBatches,
            currentBatch: unknownPayload.currentBatch,
            recentItems: unknownPayload.recentItems,
            selectedWindow: .twentyFourHours,
            referenceDate: unknownPayload.referenceDate
        )
        let unknownReport = unknownGrowthVM.diffReport
        XCTAssertFalse(unknownReport.comparability.isComparable)
        XCTAssertNil(unknownReport.totalNetDeltaBytes)
        XCTAssertEqual(GrowthDiffViewModel.formatDeltaBytes(unknownReport.totalNetDeltaBytes), "未知")
        XCTAssertTrue(unknownReport.topGrowthEntries(limit: 5).isEmpty)
        XCTAssertTrue(unknownReport.entries.allSatisfy { $0.status == .unknown && $0.deltaBytes == nil })

        let emptyPayload = InsightExampleDataset.payload(for: .empty)
        XCTAssertNil(emptyPayload.capacityBreakdown)
        XCTAssertNil(emptyPayload.coverageSummary)
        let emptyGrowthVM = GrowthDiffViewModel(
            historicalBatches: emptyPayload.historicalBatches,
            currentBatch: emptyPayload.currentBatch,
            recentItems: emptyPayload.recentItems,
            selectedWindow: .twentyFourHours,
            referenceDate: emptyPayload.referenceDate
        )
        XCTAssertFalse(emptyGrowthVM.diffReport.comparability.isComparable)
        XCTAssertTrue(emptyGrowthVM.diffReport.entries.isEmpty)
        XCTAssertNil(emptyGrowthVM.diffReport.totalNetDeltaBytes)
        XCTAssertTrue(emptyGrowthVM.recentSections.isEmpty)
    }

    @MainActor
    func testExampleScenarioSwitchingAndReadOnlyGuideNavigation() {
        var navigated: [AppDestination] = []
        let standard = InsightExampleDataset.payload(for: .standard)
        let overviewVM = OverviewDashboardViewModel(
            capacityBreakdown: standard.capacityBreakdown,
            coverageSummary: standard.coverageSummary,
            historicalBatches: standard.historicalBatches,
            currentBatch: standard.currentBatch,
            onRequestNavigate: { destination in
                navigated.append(destination.appDestination)
            }
        )
        let growthVM = GrowthDiffViewModel(
            historicalBatches: standard.historicalBatches,
            currentBatch: standard.currentBatch,
            recentItems: standard.recentItems,
            referenceDate: standard.referenceDate
        )

        XCTAssertEqual(overviewVM.topGrowthEntries.count, 5)
        XCTAssertFalse(growthVM.recentSections.isEmpty)

        let unknown = InsightExampleDataset.payload(for: .unknownCoverage)
        overviewVM.updateOverview(
            capacityBreakdown: unknown.capacityBreakdown,
            coverageSummary: unknown.coverageSummary,
            historicalBatches: unknown.historicalBatches,
            currentBatch: unknown.currentBatch
        )
        growthVM.updateData(
            historicalBatches: unknown.historicalBatches,
            currentBatch: unknown.currentBatch,
            recentItems: unknown.recentItems,
            referenceDate: unknown.referenceDate
        )
        XCTAssertTrue(overviewVM.topGrowthEntries.isEmpty)
        XCTAssertNil(overviewVM.capacityBreakdown?.estimatedReclaimableBytes)
        XCTAssertTrue(growthVM.recentSections.isEmpty)

        let empty = InsightExampleDataset.payload(for: .empty)
        overviewVM.updateOverview(
            capacityBreakdown: empty.capacityBreakdown,
            coverageSummary: empty.coverageSummary,
            historicalBatches: empty.historicalBatches,
            currentBatch: empty.currentBatch
        )
        growthVM.updateData(
            historicalBatches: empty.historicalBatches,
            currentBatch: empty.currentBatch,
            recentItems: empty.recentItems,
            referenceDate: empty.referenceDate
        )
        XCTAssertNil(overviewVM.capacityBreakdown)
        XCTAssertNil(overviewVM.coverageSummary)
        XCTAssertTrue(growthVM.diffReport.entries.isEmpty)

        overviewVM.updateOverview(
            capacityBreakdown: standard.capacityBreakdown,
            coverageSummary: standard.coverageSummary,
            historicalBatches: standard.historicalBatches,
            currentBatch: standard.currentBatch
        )
        XCTAssertEqual(overviewVM.topGrowthEntries.count, 5)

        overviewVM.navigate(to: .radar)
        overviewVM.navigate(to: .growth)
        overviewVM.navigate(to: .clean)
        XCTAssertEqual(navigated, [.radar, .growth, .clean])
    }

    @MainActor
    func testMainWindowMountsOverviewAndGrowthExamplePagesAcrossRouteSwitches() {
        let shellState = AppShellState(selectedDestination: .overview)
        let hostingView = NSHostingView(rootView: MainWindowView(shellState: shellState))
        hostingView.frame = NSRect(x: 0, y: 0, width: 1100, height: 720)
        hostingView.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(hostingView.fittingSize.width, 0)
        XCTAssertGreaterThan(hostingView.fittingSize.height, 0)

        let routes: [AppDestination] = [.overview, .growth, .radar, .clean, .overview, .growth]
        for destination in routes {
            shellState.navigate(to: destination)
            XCTAssertEqual(shellState.selectedDestination, destination)
            hostingView.layoutSubtreeIfNeeded()
        }

        // 在主窗口最小允许尺寸下验证布局无崩溃
        hostingView.frame = NSRect(x: 0, y: 0, width: 840, height: 560)
        hostingView.layoutSubtreeIfNeeded()
        XCTAssertEqual(shellState.selectedDestination, .growth)
    }

    @MainActor
    func testMainWindowPreservesFDAGuideCardForOverviewAndGrowthWithInjectedStates() throws {
        let openURLs = OSAllocatedUnfairLock<[URL]>(initialState: [])
        let expectedSettingsURL = try XCTUnwrap(FDAChecker.systemSettingsPrivacyURL)
        let localization = LocalizationController(
            store: InMemoryLanguagePreferenceStore(initial: .zhHans),
            catalog: LocalizedCatalog.load()
        )
        let recheckTitle = localization.text("fda.action.recheck")
        let settingsTitle = localization.text("fda.action.open_settings")

        // 1. 阳性对照（可移植）：使用同一套 LocalFDAGuideSection(.interactiveGuide) 验证动作开放与副作用真实触发
        let deniedProbe = SpyFDAProbe(outcome: .denied)
        let deniedChecker = FDAChecker(
            probe: deniedProbe,
            observableScope: .unverified,
            openURLHandler: { url in
                openURLs.withLock { $0.append(url) }
            }
        )
        let deniedPositiveBaseline = deniedProbe.callCount
        let positiveDenied = LocalFDAGuideSection(
            fdaChecker: deniedChecker,
            localization: localization,
            mode: .interactiveGuide
        )
        XCTAssertEqual(positiveDenied.presentation.actions, [.recheck, .openSystemSettings])
        XCTAssertTrue(positiveDenied.perform(.recheck))
        XCTAssertEqual(deniedProbe.callCount, deniedPositiveBaseline + 1)
        XCTAssertTrue(positiveDenied.perform(.openSystemSettings))
        XCTAssertEqual(openURLs.withLock { $0 }, [expectedSettingsURL])
        openURLs.withLock { $0.removeAll() }

        // 2. 示例页在未授权/有缺口状态下必须只消费 .passiveNoticeOnly，零操作动作、零副作用
        let deniedAfterPositive = deniedProbe.callCount
        XCTAssertEqual(OverviewExamplePage.fdaPresentationMode, .passiveNoticeOnly)
        XCTAssertEqual(GrowthExamplePage.fdaPresentationMode, .passiveNoticeOnly)

        let deniedOverviewPage = OverviewExamplePage(
            fdaChecker: deniedChecker,
            localization: localization,
            onGuideNavigate: { _ in }
        )
        let deniedOverviewNotice = deniedOverviewPage.fdaNoticeSection
        XCTAssertEqual(deniedOverviewNotice.mode, .passiveNoticeOnly)
        XCTAssertTrue(deniedOverviewNotice.presentation.actions.isEmpty)
        XCTAssertFalse(deniedOverviewNotice.perform(.recheck))
        XCTAssertFalse(deniedOverviewNotice.perform(.openSystemSettings))
        XCTAssertTrue(deniedOverviewNotice.presentation.passiveScopeDisclosure.contains("无需开启「完全磁盘访问权限」"))
        XCTAssertEqual(deniedOverviewNotice.presentation.coverageGaps.map(\.id), deniedChecker.coverageGaps.map(\.id))

        let deniedGrowthPage = GrowthExamplePage(
            fdaChecker: deniedChecker,
            localization: localization
        )
        let deniedGrowthNotice = try XCTUnwrap(deniedGrowthPage.fdaNoticeSection)
        XCTAssertEqual(deniedGrowthNotice.mode, .passiveNoticeOnly)
        XCTAssertTrue(deniedGrowthNotice.presentation.actions.isEmpty)
        XCTAssertFalse(deniedGrowthNotice.perform(.recheck))
        XCTAssertFalse(deniedGrowthNotice.perform(.openSystemSettings))
        XCTAssertEqual(deniedGrowthNotice.presentation.coverageGaps.map(\.id), deniedChecker.coverageGaps.map(\.id))
        XCTAssertEqual(deniedProbe.callCount, deniedAfterPositive)
        XCTAssertTrue(openURLs.withLock { $0.isEmpty })

        // 3. 离屏主窗口挂载烟雾验证（不依赖进程级 AX 窗口发现）
        let deniedState = AppShellState(
            selectedDestination: .overview,
            localization: localization,
            fdaChecker: deniedChecker
        )
        let deniedTitle = "SpaceGuard-Test-Denied-\(UUID().uuidString)"
        let (deniedWindow, deniedHosting) = mountMainWindow(shellState: deniedState, title: deniedTitle, size: NSSize(width: 1100, height: 760))
        defer {
            deniedWindow.orderOut(nil)
            deniedWindow.contentView = nil
        }
        deniedState.navigate(to: .growth)
        pumpWindow(deniedWindow, hostingView: deniedHosting)
        deniedState.navigate(to: .overview)
        pumpWindow(deniedWindow, hostingView: deniedHosting)

        // 可选额外证据：桌面 AX 可用时叠加文本与无操作按钮文案核验
        if let deniedAX = findAXWindow(title: deniedTitle) {
            var texts = collectAXTexts(in: deniedAX)
            var segments = collectSegmentedControls(in: deniedHosting)
            XCTAssertTrue(texts.contains(deniedOverviewNotice.presentation.headerTitle))
            XCTAssertTrue(texts.contains(deniedOverviewNotice.presentation.passiveScopeDisclosure))
            for gap in deniedOverviewNotice.presentation.coverageGaps {
                XCTAssertTrue(texts.contains(gap.title))
            }
            XCTAssertFalse(texts.contains(recheckTitle))
            XCTAssertFalse(texts.contains(settingsTitle))
            XCTAssertTrue(texts.contains("示例数据"))
            XCTAssertTrue(segments.contains { $0.labels == ["标准示例", "未知覆盖", "空数据"] })

            deniedState.navigate(to: .growth)
            pumpWindow(deniedWindow, hostingView: deniedHosting)
            XCTAssertEqual(selectedSegmentIndex(in: deniedHosting, groupLabels: ["空间守护", "本机快照", "示例"]), 0)
            XCTAssertTrue(selectSegment(in: deniedHosting, groupLabels: ["空间守护", "本机快照", "示例"], targetLabel: "示例"))
            pumpWindow(deniedWindow, hostingView: deniedHosting)
            texts = collectAXTexts(in: deniedAX)
            segments = collectSegmentedControls(in: deniedHosting)
            XCTAssertTrue(texts.contains(deniedGrowthNotice.presentation.headerTitle))
            XCTAssertTrue(texts.contains(deniedGrowthNotice.presentation.passiveScopeDisclosure))
            for gap in deniedGrowthNotice.presentation.coverageGaps {
                XCTAssertTrue(texts.contains(gap.title))
            }
            XCTAssertFalse(texts.contains(recheckTitle))
            XCTAssertFalse(texts.contains(settingsTitle))
            XCTAssertTrue(texts.contains("示例数据"))
            XCTAssertTrue(segments.contains { $0.labels == ["标准示例", "未知覆盖", "空数据"] })
            XCTAssertTrue(segments.contains { $0.labels == ["目录暴涨排行", "近期新增文件"] })
        }

        // 4. 已授权且完整覆盖时：阳性对照仅开放 recheck；示例总览保留被动说明，增长页按原门控隐藏为 nil
        let grantedProbe = SpyFDAProbe(outcome: .explicitlyConfirmedGranted)
        let grantedChecker = FDAChecker(
            probe: grantedProbe,
            observableScope: .verifiedComplete,
            openURLHandler: { url in
                openURLs.withLock { $0.append(url) }
            }
        )
        let grantedPositiveBaseline = grantedProbe.callCount
        XCTAssertFalse(grantedChecker.hasCoverageGap)
        let positiveGranted = LocalFDAGuideSection(
            fdaChecker: grantedChecker,
            localization: localization,
            mode: .interactiveGuide
        )
        XCTAssertEqual(positiveGranted.presentation.actions, [.recheck])
        XCTAssertTrue(positiveGranted.perform(.recheck))
        XCTAssertEqual(grantedProbe.callCount, grantedPositiveBaseline + 1)
        XCTAssertFalse(positiveGranted.perform(.openSystemSettings))
        XCTAssertTrue(openURLs.withLock { $0.isEmpty })

        let grantedAfterPositive = grantedProbe.callCount
        let grantedOverviewPage = OverviewExamplePage(
            fdaChecker: grantedChecker,
            localization: localization,
            onGuideNavigate: { _ in }
        )
        let grantedOverviewNotice = grantedOverviewPage.fdaNoticeSection
        XCTAssertEqual(grantedOverviewNotice.mode, .passiveNoticeOnly)
        XCTAssertTrue(grantedOverviewNotice.presentation.actions.isEmpty)
        XCTAssertFalse(grantedOverviewNotice.perform(.recheck))
        XCTAssertFalse(grantedOverviewNotice.perform(.openSystemSettings))
        XCTAssertTrue(grantedOverviewNotice.presentation.coverageGaps.isEmpty)

        let grantedGrowthPage = GrowthExamplePage(
            fdaChecker: grantedChecker,
            localization: localization
        )
        XCTAssertNil(grantedGrowthPage.fdaNoticeSection, "已授权且无覆盖缺口时增长页应隐藏被动说明")

        let grantedState = AppShellState(
            selectedDestination: .overview,
            localization: localization,
            fdaChecker: grantedChecker
        )
        let grantedTitle = "SpaceGuard-Test-Granted-\(UUID().uuidString)"
        let (grantedWindow, grantedHosting) = mountMainWindow(shellState: grantedState, title: grantedTitle, size: NSSize(width: 1100, height: 760))
        defer {
            grantedWindow.orderOut(nil)
            grantedWindow.contentView = nil
        }
        grantedState.navigate(to: .growth)
        pumpWindow(grantedWindow, hostingView: grantedHosting)

        if let grantedAX = findAXWindow(title: grantedTitle) {
            grantedState.navigate(to: .overview)
            pumpWindow(grantedWindow, hostingView: grantedHosting)
            var texts = collectAXTexts(in: grantedAX)
            XCTAssertTrue(texts.contains(grantedOverviewNotice.presentation.headerTitle))
            XCTAssertTrue(texts.contains(grantedOverviewNotice.presentation.passiveScopeDisclosure))
            XCTAssertFalse(texts.contains(recheckTitle))
            XCTAssertFalse(texts.contains(settingsTitle))

            grantedState.navigate(to: .growth)
            pumpWindow(grantedWindow, hostingView: grantedHosting)
            XCTAssertEqual(selectedSegmentIndex(in: grantedHosting, groupLabels: ["空间守护", "本机快照", "示例"]), 0)
            XCTAssertTrue(selectSegment(in: grantedHosting, groupLabels: ["空间守护", "本机快照", "示例"], targetLabel: "示例"))
            pumpWindow(grantedWindow, hostingView: grantedHosting)
            texts = collectAXTexts(in: grantedAX)
            let segments = collectSegmentedControls(in: grantedHosting)
            XCTAssertFalse(texts.contains(grantedOverviewNotice.presentation.headerTitle))
            XCTAssertFalse(texts.contains(recheckTitle))
            XCTAssertFalse(texts.contains(settingsTitle))
            XCTAssertTrue(texts.contains("示例数据"))
            XCTAssertTrue(segments.contains { $0.labels == ["目录暴涨排行", "近期新增文件"] })
        }

        XCTAssertEqual(deniedProbe.callCount, deniedAfterPositive, "示例页不应新增触发 denied probe")
        XCTAssertEqual(grantedProbe.callCount, grantedAfterPositive, "示例页不应新增触发 granted probe")
        XCTAssertTrue(openURLs.withLock { $0.isEmpty }, "示例页不应触发系统设置 URL 打开")
    }

    @MainActor
    func testExampleOverviewAndGrowthOmitFDAActionsAcrossAllStatesInBothLanguages() throws {
        let expectedSettingsURL = try XCTUnwrap(FDAChecker.systemSettingsPrivacyURL)
        let locales: [AppLanguagePreference] = [.zhHans, .en]
        let states: [(name: String, outcome: FDAProbeOutcome, scope: ObservableScanScope)] = [
            ("unknown", .unknown, .unverified),
            ("denied", .denied, .unverified),
            ("granted", .explicitlyConfirmedGranted, .verifiedComplete),
        ]

        XCTAssertEqual(OverviewExamplePage.fdaPresentationMode, .passiveNoticeOnly)
        XCTAssertEqual(GrowthExamplePage.fdaPresentationMode, .passiveNoticeOnly)

        for locale in locales {
            let localization = LocalizationController(
                store: InMemoryLanguagePreferenceStore(initial: locale),
                catalog: LocalizedCatalog.load()
            )
            let recheckTitle = localization.text("fda.action.recheck")
            let settingsTitle = localization.text("fda.action.open_settings")
            let requiredDisclosureFragment = locale == .en
                ? "Full Disk Access is not required"
                : "无需开启「完全磁盘访问权限」"

            for state in states {
                let openedURLs = OSAllocatedUnfairLock<[URL]>(initialState: [])
                let probe = SpyFDAProbe(outcome: state.outcome)
                let checker = FDAChecker(
                    probe: probe,
                    observableScope: state.scope,
                    openURLHandler: { url in
                        openedURLs.withLock { $0.append(url) }
                    }
                )
                let positiveBaselineCalls = probe.callCount

                // 1. 阳性对照（绝不跳过）：同一组件在 .interactiveGuide 下必须暴露动作并真实触发副作用
                let positiveSection = LocalFDAGuideSection(
                    fdaChecker: checker,
                    localization: localization,
                    mode: .interactiveGuide
                )
                if state.outcome == .explicitlyConfirmedGranted {
                    XCTAssertEqual(positiveSection.presentation.actions, [.recheck])
                    XCTAssertTrue(positiveSection.perform(.recheck))
                    XCTAssertEqual(probe.callCount, positiveBaselineCalls + 1)
                    XCTAssertFalse(positiveSection.perform(.openSystemSettings))
                    XCTAssertTrue(openedURLs.withLock { $0.isEmpty })
                } else {
                    XCTAssertEqual(positiveSection.presentation.actions, [.recheck, .openSystemSettings])
                    XCTAssertTrue(positiveSection.perform(.recheck))
                    XCTAssertEqual(probe.callCount, positiveBaselineCalls + 1)
                    XCTAssertTrue(positiveSection.perform(.openSystemSettings))
                    XCTAssertEqual(openedURLs.withLock { $0 }, [expectedSettingsURL])
                }
                openedURLs.withLock { $0.removeAll() }

                // 2. 示例页生产配置与副作用阴性断言（可移植，零 NSButton 私有桥接依赖）
                let pageBaselineCalls = probe.callCount
                let overviewPage = OverviewExamplePage(
                    fdaChecker: checker,
                    localization: localization,
                    onGuideNavigate: { _ in }
                )
                let growthPage = GrowthExamplePage(
                    fdaChecker: checker,
                    localization: localization
                )

                var noticesToCheck: [(pageName: String, notice: LocalFDAGuideSection)] = [
                    ("overview", overviewPage.fdaNoticeSection),
                ]
                if checker.hasCoverageGap {
                    let growthNotice = try XCTUnwrap(
                        growthPage.fdaNoticeSection,
                        "[\(locale.rawValue)/\(state.name)/growth] 存在覆盖缺口时应保留被动说明"
                    )
                    noticesToCheck.append(("growth", growthNotice))
                } else {
                    XCTAssertNil(
                        growthPage.fdaNoticeSection,
                        "[\(locale.rawValue)/\(state.name)/growth] 无覆盖缺口时应隐藏被动说明"
                    )
                }

                for (pageName, notice) in noticesToCheck {
                    let model = notice.presentation
                    XCTAssertEqual(
                        model.mode, .passiveNoticeOnly,
                        "[\(locale.rawValue)/\(state.name)/\(pageName)] 示例页必须固定使用被动只读模式"
                    )
                    XCTAssertTrue(
                        model.actions.isEmpty,
                        "[\(locale.rawValue)/\(state.name)/\(pageName)] 被动说明不允许暴露任何操作动作"
                    )
                    XCTAssertFalse(notice.perform(.recheck))
                    XCTAssertFalse(notice.perform(.openSystemSettings))
                    XCTAssertEqual(probe.callCount, pageBaselineCalls)
                    XCTAssertTrue(openedURLs.withLock { $0.isEmpty })

                    XCTAssertTrue(
                        model.passiveScopeDisclosure.contains(requiredDisclosureFragment),
                        "[\(locale.rawValue)/\(state.name)/\(pageName)] 被动说明应明确无需开启完全磁盘访问权限"
                    )
                    XCTAssertFalse(model.headerTitle.contains(recheckTitle))
                    XCTAssertFalse(model.headerTitle.contains(settingsTitle))
                    XCTAssertFalse(model.passiveScopeDisclosure.contains(recheckTitle))
                    XCTAssertFalse(model.passiveScopeDisclosure.contains(settingsTitle))
                    XCTAssertEqual(model.statusText, localization.text(checker.statusTitleKey))
                    XCTAssertEqual(model.scopeText, localization.text(checker.observableScope.titleKey))
                    XCTAssertEqual(model.coverageBanner, localization.text(checker.coverageBannerKey))

                    if state.outcome != .explicitlyConfirmedGranted {
                        XCTAssertTrue(model.hasCoverageGap)
                        XCTAssertFalse(model.coverageGaps.isEmpty)
                        XCTAssertEqual(
                            model.coverageGaps.map(\.id),
                            checker.coverageGaps.map(\.id)
                        )
                    } else {
                        XCTAssertFalse(model.hasCoverageGap)
                        XCTAssertTrue(model.coverageGaps.isEmpty)
                    }
                }

                // 3. 离屏主窗口挂载烟雾验证（可选叠加 AX 文本与无操作按钮文案断言）
                for destination in [AppDestination.overview, AppDestination.growth] {
                    let shellState = AppShellState(
                        selectedDestination: destination,
                        localization: localization,
                        fdaChecker: checker
                    )
                    let title = "SpaceGuard-FDA-Matrix-\(locale.rawValue)-\(state.name)-\(destination.rawValue)-\(UUID().uuidString)"
                    let (window, hosting) = mountMainWindow(
                        shellState: shellState,
                        title: title,
                        size: NSSize(width: 1100, height: 760)
                    )
                    defer {
                        window.orderOut(nil)
                        window.contentView = nil
                    }
                    XCTAssertEqual(probe.callCount, pageBaselineCalls)
                    XCTAssertTrue(openedURLs.withLock { $0.isEmpty })

                    if let axWindow = findAXWindow(title: title) {
                        var texts = collectAXTexts(in: axWindow)
                        let shouldShowNotice = destination == .overview || checker.hasCoverageGap
                        XCTAssertFalse(texts.contains(settingsTitle))
                        XCTAssertFalse(texts.contains(recheckTitle))
                        if destination == .growth {
                            // 默认页必须展示真实磁盘入口，不能用示例说明冒充实际覆盖。
                            let english = locale == .en
                            let modes = english ? ["Disk usage", "Folder monitor"] : ["磁盘占用", "指定目录守护"]
                            XCTAssertEqual(selectedSegmentIndex(in: hosting, groupLabels: modes), 0)
                            XCTAssertFalse(texts.contains(overviewPage.fdaNoticeSection.presentation.passiveScopeDisclosure))
                            let sample = localization.text("growth.history.example")
                            let tabs = [english ? "Monitor" : "空间守护", localization.text("growth.history.title"), sample]
                            XCTAssertTrue(selectSegment(in: hosting, groupLabels: tabs, targetLabel: sample))
                            pumpWindow(window, hostingView: hosting)
                            texts = collectAXTexts(in: axWindow)
                            XCTAssertFalse(texts.contains(settingsTitle))
                            XCTAssertFalse(texts.contains(recheckTitle))
                        }
                        XCTAssertEqual(
                            texts.contains(overviewPage.fdaNoticeSection.presentation.passiveScopeDisclosure),
                            shouldShowNotice
                        )
                    }
                }
            }
        }
    }

    @MainActor
    func testMainWindowInteractiveExampleFlowSwitchingAndReturnReset() throws {
        let checker = FDAChecker(
            probe: StaticFDAProbe(outcome: .denied),
            observableScope: .unverified,
            openURLHandler: { _ in }
        )
        let shellState = AppShellState(
            selectedDestination: .overview,
            localization: LocalizationController(
                store: InMemoryLanguagePreferenceStore(initial: .zhHans), catalog: LocalizedCatalog.load()
            ),
            fdaChecker: checker
        )
        let windowTitle = "SpaceGuard-Test-Interactive-\(UUID().uuidString)"
        let (window, hostingView) = mountMainWindow(shellState: shellState, title: windowTitle, size: NSSize(width: 1100, height: 760))
        defer {
            window.orderOut(nil)
            window.contentView = nil
        }
        let axWindow = try XCTUnwrap(findAXWindow(title: windowTitle))

        // 1. 总览页初始渲染与场景切换：「标准示例」->「未知覆盖」->「空数据」->「标准示例」
        var texts = collectAXTexts(in: axWindow)
        XCTAssertTrue(texts.contains("示例数据"))
        XCTAssertTrue(texts.contains("四口径容量拆解"))
        XCTAssertTrue(texts.contains("DerivedData"))

        XCTAssertTrue(selectSegment(in: hostingView, groupLabels: ["标准示例", "未知覆盖", "空数据"], targetLabel: "未知覆盖"))
        pumpWindow(window, hostingView: hostingView)
        XCTAssertEqual(selectedSegmentIndex(in: hostingView, groupLabels: ["标准示例", "未知覆盖", "空数据"]), 1)
        texts = collectAXTexts(in: axWindow)
        XCTAssertTrue(texts.contains("当前无法安全对比历史增长："))

        XCTAssertTrue(selectSegment(in: hostingView, groupLabels: ["标准示例", "未知覆盖", "空数据"], targetLabel: "空数据"))
        pumpWindow(window, hostingView: hostingView)
        XCTAssertEqual(selectedSegmentIndex(in: hostingView, groupLabels: ["标准示例", "未知覆盖", "空数据"]), 2)
        texts = collectAXTexts(in: axWindow)
        XCTAssertTrue(texts.contains("当前为示例空数据场景（无合成快照），未读取本机扫描结果。"))

        XCTAssertTrue(selectSegment(in: hostingView, groupLabels: ["标准示例", "未知覆盖", "空数据"], targetLabel: "标准示例"))
        pumpWindow(window, hostingView: hostingView)
        XCTAssertEqual(selectedSegmentIndex(in: hostingView, groupLabels: ["标准示例", "未知覆盖", "空数据"]), 0)
        XCTAssertTrue(collectAXTexts(in: axWindow).contains("DerivedData"))

        // 2. 总览页时间窗口切换：1h -> 30d -> 24h
        XCTAssertTrue(selectSegment(in: hostingView, groupLabels: ["1h", "24h", "7d", "30d"], targetLabel: "1h"))
        pumpWindow(window, hostingView: hostingView)
        XCTAssertEqual(selectedSegmentIndex(in: hostingView, groupLabels: ["1h", "24h", "7d", "30d"]), 0)

        XCTAssertTrue(selectSegment(in: hostingView, groupLabels: ["1h", "24h", "7d", "30d"], targetLabel: "30d"))
        pumpWindow(window, hostingView: hostingView)
        XCTAssertEqual(selectedSegmentIndex(in: hostingView, groupLabels: ["1h", "24h", "7d", "30d"]), 3)

        // 保留非默认场景离开总览，才能验证回到总览时确有重置。
        XCTAssertTrue(selectSegment(in: hostingView, groupLabels: ["标准示例", "未知覆盖", "空数据"], targetLabel: "空数据"))
        pumpWindow(window, hostingView: hostingView)
        XCTAssertEqual(selectedSegmentIndex(in: hostingView, groupLabels: ["标准示例", "未知覆盖", "空数据"]), 2)
        XCTAssertTrue(collectAXTexts(in: axWindow).contains("当前为示例空数据场景（无合成快照），未读取本机扫描结果。"))

        // 3. 通过真实 AXButton 点击「查看完整增长追踪」跳转到增长页
        XCTAssertTrue(pressAXButton(in: axWindow, matching: OverviewGuideDestination.growth.actionTitle))
        pumpWindow(window, hostingView: hostingView)
        XCTAssertEqual(selectedSegmentIndex(in: hostingView, groupLabels: ["空间守护", "本机快照", "示例"]), 0)
        XCTAssertTrue(selectSegment(in: hostingView, groupLabels: ["空间守护", "本机快照", "示例"], targetLabel: "示例"))
        pumpWindow(window, hostingView: hostingView)
        XCTAssertEqual(shellState.selectedDestination, .growth)
        texts = collectAXTexts(in: axWindow)
        XCTAssertTrue(texts.contains("未知/不可比"))

        // 4. 增长页真实控件点击：切换「未知覆盖」->「空数据」->「标准示例」，并切换分栏与时间窗口
        XCTAssertTrue(selectSegment(in: hostingView, groupLabels: ["标准示例", "未知覆盖", "空数据"], targetLabel: "未知覆盖"))
        pumpWindow(window, hostingView: hostingView)
        XCTAssertEqual(selectedSegmentIndex(in: hostingView, groupLabels: ["标准示例", "未知覆盖", "空数据"]), 1)
        XCTAssertTrue(collectAXTexts(in: axWindow).contains("快照不可比：已拦截潜在误报"))

        XCTAssertTrue(selectSegment(in: hostingView, groupLabels: ["标准示例", "未知覆盖", "空数据"], targetLabel: "空数据"))
        pumpWindow(window, hostingView: hostingView)
        XCTAssertEqual(selectedSegmentIndex(in: hostingView, groupLabels: ["标准示例", "未知覆盖", "空数据"]), 2)
        XCTAssertTrue(collectAXTexts(in: axWindow).contains("示例空数据：暂无目录变化记录"))

        XCTAssertTrue(selectSegment(in: hostingView, groupLabels: ["标准示例", "未知覆盖", "空数据"], targetLabel: "标准示例"))
        pumpWindow(window, hostingView: hostingView)

        XCTAssertTrue(selectSegment(in: hostingView, groupLabels: ["目录暴涨排行", "近期新增文件"], targetLabel: "近期新增文件"))
        pumpWindow(window, hostingView: hostingView)
        XCTAssertFalse(
            collectSegmentedControls(in: hostingView).contains { $0.labels == ["1h", "24h", "7d", "30d"] },
            "切换到近期新增分栏后时间窗口选择器应隐藏"
        )
        XCTAssertTrue(collectAXTexts(in: axWindow).contains("legacy-sdk-archive.tar"))

        XCTAssertTrue(selectSegment(in: hostingView, groupLabels: ["目录暴涨排行", "近期新增文件"], targetLabel: "目录暴涨排行"))
        pumpWindow(window, hostingView: hostingView)
        XCTAssertTrue(selectSegment(in: hostingView, groupLabels: ["1h", "24h", "7d", "30d"], targetLabel: "7d"))
        pumpWindow(window, hostingView: hostingView)
        XCTAssertEqual(selectedSegmentIndex(in: hostingView, groupLabels: ["1h", "24h", "7d", "30d"]), 2)

        XCTAssertTrue(selectSegment(in: hostingView, groupLabels: ["标准示例", "未知覆盖", "空数据"], targetLabel: "未知覆盖"))
        pumpWindow(window, hostingView: hostingView)
        XCTAssertEqual(selectedSegmentIndex(in: hostingView, groupLabels: ["标准示例", "未知覆盖", "空数据"]), 1)
        XCTAssertTrue(collectAXTexts(in: axWindow).contains("快照不可比：已拦截潜在误报"))

        // 5. 正式雷达先等待选择，不加载独立 Demo Disk 样例，也不打开选择器。
        shellState.navigate(to: .radar)
        pumpWindow(window, hostingView: hostingView)
        XCTAssertEqual(shellState.selectedDestination, .radar)
        let radarTexts = collectAXTexts(in: axWindow)
        XCTAssertTrue(radarTexts.contains("尚未加载空间扫描结果"))
        XCTAssertTrue(radarTexts.contains("选择一个本地目录查看空间地图。确认前不会扫描任何内容。"))
        XCTAssertFalse(radarTexts.contains("Demo Disk"))

        shellState.navigate(to: .clean)
        pumpWindow(window, hostingView: hostingView)
        let duplicateFilesHeading = shellState.localization.effectiveLocaleIdentifier == "en"
            ? "Duplicate files (read only)"
            : "重复文件（只读）"
        XCTAssertTrue(collectAXTexts(in: axWindow).contains(duplicateFilesHeading))

        window.setContentSize(NSSize(width: 840, height: 560))
        shellState.navigate(to: .growth)
        pumpWindow(window, hostingView: hostingView)
        XCTAssertEqual(selectedSegmentIndex(in: hostingView, groupLabels: ["空间守护", "本机快照", "示例"]), 0)
        XCTAssertTrue(selectSegment(in: hostingView, groupLabels: ["空间守护", "本机快照", "示例"], targetLabel: "示例"))
        pumpWindow(window, hostingView: hostingView)
        XCTAssertEqual(selectedSegmentIndex(in: hostingView, groupLabels: ["标准示例", "未知覆盖", "空数据"]), 0)
        XCTAssertEqual(selectedSegmentIndex(in: hostingView, groupLabels: ["1h", "24h", "7d", "30d"]), 1)

        shellState.navigate(to: .overview)
        pumpWindow(window, hostingView: hostingView)
        XCTAssertEqual(selectedSegmentIndex(in: hostingView, groupLabels: ["标准示例", "未知覆盖", "空数据"]), 0)
        XCTAssertEqual(selectedSegmentIndex(in: hostingView, groupLabels: ["1h", "24h", "7d", "30d"]), 1)
        XCTAssertTrue(collectAXTexts(in: axWindow).contains("DerivedData"))
    }

    @MainActor
    func testOffscreenMainRouteOpensIdleRadarAndResetsNondefaultInsightControlsOnReturn() async throws {
        _ = NSApplication.shared
        let localization = LocalizationController(
            store: InMemoryLanguagePreferenceStore(initial: .en), catalog: LocalizedCatalog.load()
        )
        let checker = FDAChecker(
            probe: StaticFDAProbe(outcome: .explicitlyConfirmedGranted),
            observableScope: .verifiedComplete,
            openURLHandler: { _ in XCTFail("离屏测试不得尝试打开系统设置") }
        )
        let state = AppShellState(selectedDestination: .overview, localization: localization, fdaChecker: checker)
        let frame = NSRect(x: 0, y: 0, width: 1260, height: 1120)
        let window = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: MainWindowView(shellState: state)
            .environment(\.colorScheme, .light).background(Color.white))
        host.frame = frame
        window.contentView = host

        let scenarios = ["标准示例", "未知覆盖", "空数据"]
        let windows = ["1h", "24h", "7d", "30d"]
        let tabs = ["目录暴涨排行", "近期新增文件"]
        func selected(_ labels: [String]) -> Int? {
            selectedSegmentIndex(in: host, groupLabels: labels)
        }
        func wait(_ condition: () -> Bool) async {
            let clock = ContinuousClock()
            let limit = clock.now.advanced(by: .seconds(2))
            repeat {
                host.layoutSubtreeIfNeeded()
                if condition() { return }
                await Task.yield()
            } while clock.now < limit
        }
        func act(_ labels: [String], _ label: String, index: Int) async {
            await wait { selected(labels) != nil }
            XCTAssertTrue(selectSegment(in: host, groupLabels: labels, targetLabel: label, requireAction: true))
            await wait { selected(labels) == index }
            XCTAssertEqual(selected(labels), index)
        }
        func renderedContains(_ token: String) throws -> Bool {
            try renderedOffscreenRouteText(host).contains(Self.renderedRouteToken(token))
        }

        await wait { selected(scenarios) == 0 && selected(windows) == 1 }
        XCTAssertEqual(selected(scenarios), 0)
        XCTAssertEqual(selected(windows), 1)
        XCTAssertTrue(try renderedContains("DerivedData"), "总览默认确实显示标准样例")
        await act(windows, "30d", index: 3)
        await act(scenarios, "空数据", index: 2)
        // 分段控件先切换索引，随后 onChange 更新总览。等同一帧出现空态正文且旧排行消失。
        let emptyMarker = Self.renderedRouteToken("空数据场景")
        let previousMarker = Self.renderedRouteToken("DerivedData")
        let deadline = ContinuousClock.now + .seconds(4)
        var overviewText: String
        repeat {
            await Task.yield()
            overviewText = try renderedOffscreenRouteText(host)
            if overviewText.contains(emptyMarker), !overviewText.contains(previousMarker) { break }
        } while ContinuousClock.now < deadline
        XCTAssertTrue(overviewText.contains(emptyMarker), "必须实际显示空数据场景正文")
        XCTAssertFalse(overviewText.contains(previousMarker), "原生场景控件须实际更新页面，而不是只更改控件索引")

        state.navigate(to: .growth)
        let modes = ["Monitor", "Local snapshots", "Example"]
        await wait { selected(modes) == 0 }
        XCTAssertEqual(selected(modes), 0)
        await act(modes, "Example", index: 2)
        await wait { selected(tabs) == 0 }
        XCTAssertEqual(selected(tabs), 0)
        await act(scenarios, "未知覆盖", index: 1)
        await act(windows, "7d", index: 2)
        await act(tabs, "近期新增文件", index: 1)
        await wait { selected(windows) == nil }
        XCTAssertNil(selected(windows), "分栏实际生效时应移除窗口控件")

        state.navigate(to: .radar)
        await wait { selected(scenarios) == nil && selected(tabs) == nil }
        let radarText = try renderedOffscreenRouteText(host, englishFirst: true)
        XCTAssertEqual(state.selectedDestination, .radar)
        XCTAssertTrue(radarText.contains(Self.renderedRouteToken("No Scan Loaded")), "真实雷达应在等待目录，而非显示旧示例")
        XCTAssertTrue(radarText.contains(Self.renderedRouteToken("Choose a local directory")))
        XCTAssertFalse(radarText.contains(Self.renderedRouteToken("Demo Disk")))

        state.navigate(to: .growth)
        await wait { selected(modes) == 0 }
        XCTAssertEqual(selected(modes), 0)
        await act(modes, "Example", index: 2)
        await wait { selected(scenarios) == 0 && selected(windows) == 1 && selected(tabs) == 0 }
        XCTAssertEqual(selected(scenarios), 0)
        XCTAssertEqual(selected(windows), 1)
        XCTAssertEqual(selected(tabs), 0)
        state.navigate(to: .overview)
        await wait { selected(scenarios) == 0 && selected(windows) == 1 && selected(tabs) == nil }
        XCTAssertEqual(selected(scenarios), 0)
        XCTAssertEqual(selected(windows), 1)
        XCTAssertNil(selected(tabs))
        XCTAssertTrue(try renderedContains("DerivedData"), "返回实际恢复标准内容，而不仅更新控件索引")
        XCTAssertFalse(window.isVisible || window.isKeyWindow)
    }

    private static func renderedRouteToken(_ value: String) -> String {
        value.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    /// 仅识别测试自建隐藏视图的本进程位图，不使用系统 AX 或桌面截屏。
    @MainActor
    private func renderedOffscreenRouteText(_ host: NSView, englishFirst: Bool = false) throws -> String {
        let size = host.bounds.size
        let image = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(size.width * 2), pixelsHigh: Int(size.height * 2),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        image.size = size
        host.layoutSubtreeIfNeeded()
        host.cacheDisplay(in: host.bounds, to: image)
        let request = VNRecognizeTextRequest()
        // 总览的空态正文是中文，雷达提示是英文；保持总览前后各帧的识别口径一致。
        request.recognitionLanguages = englishFirst ? ["en-US", "zh-Hans"] : ["zh-Hans", "en-US"]
        try VNImageRequestHandler(cgImage: try XCTUnwrap(image.cgImage)).perform([request])
        return Self.renderedRouteToken((request.results ?? []).compactMap {
            $0.topCandidates(1).first?.string
        }.joined(separator: " "))
    }

    // MARK: - 实时窗口与进程内 AX / AppKit 控件遍历辅助

    @MainActor
    private func mountMainWindow(
        shellState: AppShellState,
        title: String,
        size: NSSize
    ) -> (NSWindow, NSHostingView<MainWindowView>) {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.finishLaunching()

        let window = NSWindow(
            contentRect: NSRect(origin: NSPoint(x: 120, y: 120), size: size),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.title = title
        let hostingView = NSHostingView(rootView: MainWindowView(shellState: shellState))
        hostingView.frame = NSRect(origin: .zero, size: size)
        window.contentView = hostingView
        window.makeKeyAndOrderFront(nil)
        pumpWindow(window, hostingView: hostingView)
        return (window, hostingView)
    }

    @MainActor
    private func pumpWindow(_ window: NSWindow, hostingView: NSView) {
        hostingView.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))
    }

    private func findAXWindow(title: String) -> AXUIElement? {
        let selfApp = AXUIElementCreateApplication(getpid())
        var windowsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(selfApp, kAXWindowsAttribute as CFString, &windowsRef) == .success,
              let windows = windowsRef as? [AXUIElement] else {
            return nil
        }
        return windows.first { element in
            var titleRef: CFTypeRef?
            AXUIElementCopyAttributeValue(element, kAXTitleAttribute as CFString, &titleRef)
            return (titleRef as? String) == title
        }
    }

    private func collectAXTexts(in element: AXUIElement, depth: Int = 0) -> [String] {
        guard depth < 40 else { return [] }
        var texts: [String] = []
        for attribute in [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute] {
            var ref: CFTypeRef?
            if AXUIElementCopyAttributeValue(element, attribute as CFString, &ref) == .success,
               let text = ref as? String, !text.isEmpty {
                texts.append(text)
            }
        }
        var childrenRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &childrenRef) == .success,
           let children = childrenRef as? [AXUIElement] {
            for child in children {
                texts.append(contentsOf: collectAXTexts(in: child, depth: depth + 1))
            }
        }
        return texts
    }

    private func pressAXButton(in element: AXUIElement, matching target: String, depth: Int = 0) -> Bool {
        guard depth < 40 else { return false }
        var roleRef: CFTypeRef?
        AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &roleRef)
        if (roleRef as? String) == (kAXButtonRole as String) {
            var titleRef: CFTypeRef?
            var descRef: CFTypeRef?
            AXUIElementCopyAttributeValue(element, kAXTitleAttribute as CFString, &titleRef)
            AXUIElementCopyAttributeValue(element, kAXDescriptionAttribute as CFString, &descRef)
            if (titleRef as? String) == target || (descRef as? String) == target {
                return AXUIElementPerformAction(element, kAXPressAction as CFString) == .success
            }
        }
        var childrenRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &childrenRef) == .success,
           let children = childrenRef as? [AXUIElement] {
            for child in children {
                if pressAXButton(in: child, matching: target, depth: depth + 1) {
                    return true
                }
            }
        }
        return false
    }

    private final class SpyFDAProbe: FDAProbe {
        private let outcome: FDAProbeOutcome
        private let counter = OSAllocatedUnfairLock(initialState: 0)

        init(outcome: FDAProbeOutcome) {
            self.outcome = outcome
        }

        var callCount: Int {
            counter.withLock { $0 }
        }

        func probeOutcome() -> FDAProbeOutcome {
            counter.withLock { $0 += 1 }
            return outcome
        }
    }

    @MainActor
    private func collectSegmentedControls(in view: NSView) -> [(labels: [String], selected: Int)] {
        var result: [(labels: [String], selected: Int)] = []
        if let segmented = view as? NSSegmentedControl {
            let labels = (0..<segmented.segmentCount).map { segmented.label(forSegment: $0) ?? "" }
            result.append((labels: labels, selected: segmented.selectedSegment))
        }
        for subview in view.subviews {
            result.append(contentsOf: collectSegmentedControls(in: subview))
        }
        return result
    }

    @MainActor
    private func selectedSegmentIndex(in view: NSView, groupLabels: [String]) -> Int? {
        collectSegmentedControls(in: view).first { $0.labels == groupLabels }?.selected
    }

    @MainActor
    private func selectSegment(
        in view: NSView, groupLabels: [String], targetLabel: String, requireAction: Bool = false
    ) -> Bool {
        if let segmented = view as? NSSegmentedControl {
            let labels = (0..<segmented.segmentCount).map { segmented.label(forSegment: $0) ?? "" }
            if labels == groupLabels, let index = labels.firstIndex(of: targetLabel) {
                segmented.selectedSegment = index
                if let action = segmented.action {
                    let sent = NSApp.sendAction(action, to: segmented.target, from: segmented)
                    return sent || !requireAction
                }
                return !requireAction
            }
        }
        for subview in view.subviews {
            if selectSegment(in: subview, groupLabels: groupLabels, targetLabel: targetLabel, requireAction: requireAction) {
                return true
            }
        }
        return false
    }

    // MARK: - 临时 SQLite 历史快照批次验收（Issue #52 / #6 子卡）

    /// 验收 1：同卷、同根、完整批次且显式绑定 `Scan` 与目录存在性证据时，
    /// 经 `StorageActor` 写入 → 关闭 → 重开读回后可安全构造可比较快照并驱动总览仪表盘。
    ///
    /// - 已知存储接口缺口与本次实现说明：
    ///   1. `DirectorySnapshot`（`StorageModels.swift`）无 `scanID` / `rootPath` / `volumeUUID` / `coverageScope` 字段，
    ///      `StorageActor.snapshots(for:limit:)` 仅支持按单目录 `FileIdentity` 查询，**无按 `scanID` 读回目录快照的接口**；
    ///   2. 严禁凭时间相近（哪怕 `< 1ms`）关联 `Scan` 与 `DirectorySnapshot`；
    ///   3. 因此本用例仅使用真正带有 `scanID` 外键的 `StorageActor.fileNodes(scanID:parentID:afterID:limit:)` 读回持久化的 `IndexedFileNode`，
    ///      由带 `scanID` 归属的目录节点聚合构造 `SnapshotBatch`（覆盖口径 `verifiedCompleteCoverage` 仍由测试夹具显式声明，
    ///      因 `Scan` 表未持久化 `coverageScope` / `coverageReasons` / `gapPaths`）。
    func testSQLiteRoundTripComparableSnapshotsAndOverviewWithExplicitScanBinding() async throws {
        let now = Date(timeIntervalSince1970: 1_800_100_000)
        let baseTime = now.addingTimeInterval(-3600)
        let rootPath = "/Users/test/Workspace"
        let rootID = FileIdentity(volumeID: 1, fileID: 1000)
        let derivedID = FileIdentity(volumeID: 1, fileID: 1001)
        let logsID = FileIdentity(volumeID: 1, fileID: 1002)
        let addedID = FileIdentity(volumeID: 1, fileID: 1003)

        let dbURL = try makeTemporaryDatabaseURL()
        defer { cleanupTemporaryDatabase(at: dbURL) }

        let writer = try StorageActor(databaseURL: dbURL)
        let baselineScanID = try await persistSyntheticScanBatch(
            in: writer,
            rootPath: rootPath,
            rootIdentity: rootID,
            volumeUUID: volumeA,
            startedAt: baseTime.addingTimeInterval(-10),
            finishedAt: baseTime,
            directories: [
                (rootID, "Workspace", rootPath, 2_000, 20),
                (derivedID, "DerivedData", "\(rootPath)/DerivedData", 1_200, 12),
                (logsID, "Logs", "\(rootPath)/Logs", 800, 8)
            ]
        )
        let currentScanID = try await persistSyntheticScanBatch(
            in: writer,
            rootPath: rootPath,
            rootIdentity: rootID,
            volumeUUID: volumeA,
            startedAt: now.addingTimeInterval(-10),
            finishedAt: now,
            directories: [
                (rootID, "Workspace", rootPath, 5_500, 35),
                (derivedID, "DerivedData", "\(rootPath)/DerivedData", 3_000, 20),
                (addedID, "ModelCache", "\(rootPath)/ModelCache", 2_500, 15)
            ]
        )
        try await writer.close()

        // 彻底关闭后重新打开同一 SQLite 文件，仅通过真正带 scanID 归属的 Scan + FileNode 读回
        let reader = try StorageActor(databaseURL: dbURL)
        let baseBatch = try await loadExplicitlyBoundBatch(
            from: reader,
            scanID: baselineScanID,
            verifiedCompleteCoverage: true
        )
        let currentBatch = try await loadExplicitlyBoundBatch(
            from: reader,
            scanID: currentScanID,
            verifiedCompleteCoverage: true
        )
        try await reader.close()

        let resolvedBase = try XCTUnwrap(baseBatch)
        let resolvedCurrent = try XCTUnwrap(currentBatch)
        let report = SnapshotDiffEngine().compare(
            batches: [resolvedBase],
            current: resolvedCurrent,
            window: .oneHour
        )

        XCTAssertTrue(report.comparability.isComparable)
        XCTAssertEqual(report.totalNetDeltaBytes, 3_500)
        XCTAssertEqual(report.entries.first { $0.identity == addedID }?.status, .added)
        XCTAssertEqual(report.entries.first { $0.identity == derivedID }?.status, .expanded)
        XCTAssertEqual(report.entries.first { $0.identity == derivedID }?.deltaBytes, 1_800)
        XCTAssertEqual(report.entries.first { $0.identity == logsID }?.status, .removed)

        // 送入只读总览仪表盘验证联动，并锁住零直接删除铁律
        await MainActor.run {
            let overview = OverviewDashboardViewModel(
                capacityBreakdown: OverviewCapacityBreakdown(
                    logicalBytes: 5_800,
                    allocatedBytes: 5_500,
                    estimatedReclaimableBytes: nil,
                    actualFreedBytes: nil
                ),
                coverageSummary: OverviewCoverageSummary(
                    coverageScope: resolvedCurrent.coverageScope,
                    coverageReasons: resolvedCurrent.coverageReasons,
                    scannedCount: 3,
                    inaccessibleCount: resolvedCurrent.inaccessibleCount
                ),
                historicalBatches: [resolvedBase],
                currentBatch: resolvedCurrent,
                topGrowthWindow: .oneHour
            )
            XCTAssertFalse(OverviewDashboardViewModel.allowsDirectDeletion)
            XCTAssertFalse(overview.allowsDirectDeletion)
            XCTAssertTrue(overview.topGrowthReport.comparability.isComparable)
            XCTAssertEqual(overview.topGrowthEntries.map(\.identity), [rootID, addedID, derivedID])
        }
    }

    /// 验收 2：当存在覆盖缺口、卷/根不一致、或仅凭 `DirectorySnapshot` 读回而无法证明批次归属与覆盖口径时，
    /// 绝不凭时间相近猜测批次归属，绝不伪造新增/删除或将未知降为零，必须保守判定不可比/未知。
    func testSQLiteReopenedSnapshotsWithoutBatchProofOrWithGapsStayConservativeUnknown() async throws {
        let now = Date(timeIntervalSince1970: 1_800_200_000)
        let rootA = "/Users/test/ProjectA"
        let rootB = "/Users/test/ProjectB"
        let dirID = FileIdentity(volumeID: 1, fileID: 2001)
        let gapDirID = FileIdentity(volumeID: 1, fileID: 2002)

        let dbURL = try makeTemporaryDatabaseURL()
        defer { cleanupTemporaryDatabase(at: dbURL) }

        let writer = try StorageActor(databaseURL: dbURL)
        // 写入同刻（0ms 差）与极近（0.5ms 差）的不同根目录/不同扫描，且向 DirectorySnapshot 写入同目录身份快照
        let sameInstant = now.addingTimeInterval(-3600)
        let scanRootAID = try await persistSyntheticScanBatch(
            in: writer,
            rootPath: rootA,
            rootIdentity: FileIdentity(volumeID: 1, fileID: 2000),
            volumeUUID: volumeA,
            startedAt: sameInstant.addingTimeInterval(-10),
            finishedAt: sameInstant,
            directories: [(dirID, "Build", "\(rootA)/Build", 4_000, 40)]
        )
        let scanRootBID = try await persistSyntheticScanBatch(
            in: writer,
            rootPath: rootB,
            rootIdentity: FileIdentity(volumeID: 1, fileID: 2100),
            volumeUUID: volumeA,
            startedAt: sameInstant.addingTimeInterval(-9),
            finishedAt: sameInstant,
            directories: [(dirID, "Build", "\(rootB)/Build", 1_000, 10)]
        )
        _ = try await persistSyntheticScanBatch(
            in: writer,
            rootPath: rootA,
            rootIdentity: FileIdentity(volumeID: 1, fileID: 2000),
            volumeUUID: volumeA,
            startedAt: sameInstant.addingTimeInterval(-8),
            finishedAt: sameInstant.addingTimeInterval(0.0005),
            directories: [(dirID, "Build", "\(rootA)/Build", 6_500, 50)]
        )
        // 带权限缺口（inaccessibleCount = 3）与跨卷（volumeB）的当前扫描
        let scanWithGapID = try await persistSyntheticScanBatch(
            in: writer,
            rootPath: rootA,
            rootIdentity: FileIdentity(volumeID: 1, fileID: 2000),
            volumeUUID: volumeA,
            startedAt: now.addingTimeInterval(-10),
            finishedAt: now,
            inaccessibleCount: 3,
            directories: [(gapDirID, "Restricted", "\(rootA)/Restricted", 2_000, 5)]
        )
        let scanOtherVolumeID = try await persistSyntheticScanBatch(
            in: writer,
            rootPath: rootA,
            rootIdentity: FileIdentity(volumeID: 2, fileID: 2000),
            volumeUUID: volumeB,
            startedAt: now.addingTimeInterval(-5),
            finishedAt: now,
            directories: []
        )
        try await writer.close()

        let reader = try StorageActor(databaseURL: dbURL)
        // 1) 仅按 DirectorySnapshot 读回（不具备 scanID 外键）：即使同刻（0ms）或近时（0.5ms），也禁止凭时间相近关联批次
        let rawSnapshots = try await reader.snapshots(for: dirID)
        XCTAssertEqual(rawSnapshots.count, 3)

        // 2) 未经外部完整覆盖证明（verifiedCompleteCoverage = false）时，即使 Scan.inaccessibleCount == 0 也保守降级
        let unverifiedBase = try await loadExplicitlyBoundBatch(
            from: reader,
            scanID: scanRootAID,
            verifiedCompleteCoverage: false
        )
        let rootBBatch = try await loadExplicitlyBoundBatch(
            from: reader,
            scanID: scanRootBID,
            verifiedCompleteCoverage: true
        )
        let gappedCurrent = try await loadExplicitlyBoundBatch(
            from: reader,
            scanID: scanWithGapID,
            verifiedCompleteCoverage: true
        )
        let otherVolumeCurrent = try await loadExplicitlyBoundBatch(
            from: reader,
            scanID: scanOtherVolumeID,
            verifiedCompleteCoverage: true
        )
        try await reader.close()

        let engine = SnapshotDiffEngine()

        // 验证 A：缺失 coverageScope 证明时拒绝判定为可比
        let unverifiedReport = engine.compare(baseline: unverifiedBase, current: gappedCurrent, window: .oneHour)
        XCTAssertFalse(unverifiedReport.comparability.isComparable)
        XCTAssertNil(unverifiedReport.totalNetDeltaBytes)
        XCTAssertTrue(unverifiedReport.topGrowthEntries().isEmpty)
        XCTAssertTrue(unverifiedReport.entries.allSatisfy { $0.status == .unknown && $0.deltaBytes == nil })

        // 验证 B：根目录不一致被拦截
        let rootMismatchReport = engine.compare(baseline: rootBBatch, current: gappedCurrent, window: .oneHour)
        XCTAssertFalse(rootMismatchReport.comparability.isComparable)
        XCTAssertTrue(rootMismatchReport.comparability.reasons.contains {
            if case .rootPathMismatch = $0 { return true }
            return false
        })

        // 验证 C：卷 UUID 不一致被拦截，且不会将缺失目录伪造为 .removed
        let volumeMismatchReport = engine.compare(
            baseline: try await loadUnwrappedBatch(dbURL: dbURL, scanID: scanRootAID),
            current: otherVolumeCurrent,
            window: .oneHour
        )
        XCTAssertFalse(volumeMismatchReport.comparability.isComparable)
        XCTAssertNil(volumeMismatchReport.totalNetDeltaBytes)
        XCTAssertFalse(volumeMismatchReport.entries.contains { $0.status == .removed || $0.status == .added })

        // 验证 D：对不带 scanID 的纯 DirectorySnapshot（含 0ms 同刻与 0.5ms 近时记录），
        // 无持久 scanID 绑定时保持未知、不配对比较、不报新增或删除
        let orphanBase = makeBatch(
            rootPath: rootA,
            volumeUUID: nil,
            volumeID: nil,
            capturedAt: rawSnapshots[2].capturedAt,
            coverageScope: .partialWithGaps,
            snapshots: [rawSnapshots[2]]
        )
        let orphanSameOrNear = makeBatch(
            rootPath: rootA,
            volumeUUID: nil,
            volumeID: nil,
            capturedAt: rawSnapshots[0].capturedAt,
            coverageScope: .partialWithGaps,
            snapshots: [rawSnapshots[0]]
        )
        let orphanReport = engine.compare(baseline: orphanBase, current: orphanSameOrNear, window: .oneHour)
        XCTAssertFalse(orphanReport.comparability.isComparable)
        XCTAssertNil(orphanReport.totalNetDeltaBytes)
        XCTAssertTrue(orphanReport.topGrowthEntries().isEmpty)
        XCTAssertFalse(orphanReport.entries.contains { $0.status == .added || $0.status == .removed })
        XCTAssertTrue(orphanReport.entries.allSatisfy { $0.status == .unknown && $0.deltaBytes == nil })
    }

    /// 验收 3：验证经 `StorageActor` 写入并重开读回 `FileNode` 时，`firstSeenAt`、`createdAt` 与 `dateAddedAt` 严格分别报告；
    /// 存储层无跨扫描首次发现账本及无 `dateAddedAt` 字段，缺失时保持未知，绝不用本次读回时间填补。
    func testSQLiteRoundTripTimestampsPreserveFirstSeenCreatedAndNilAddedWithoutBackfill() async throws {
        let now = Date(timeIntervalSince1970: 1_800_300_000)
        let rootPath = "/Users/test/Downloads"
        let rootID = FileIdentity(volumeID: 1, fileID: 3000)

        let archiveCreatedAt = now.addingTimeInterval(-60 * 86_400)
        let archiveModifiedAt = now.addingTimeInterval(-45 * 86_400)
        let archiveFirstSeenAt = now.addingTimeInterval(-7_200)
        let missingBirthFirstSeenAt = now.addingTimeInterval(-3 * 86_400)

        let archiveFile = FileNode(
            parentID: nil,
            name: "old-archive.tar.zst",
            path: "\(rootPath)/old-archive.tar.zst",
            identity: FileIdentity(volumeID: 1, fileID: 3001),
            fileType: .regularFile,
            size: SizeMetrics(logicalBytes: 8_000, allocatedBytes: 8_192),
            timestamps: TimestampSet(
                createdAt: archiveCreatedAt,
                modifiedAt: archiveModifiedAt,
                accessedAt: nil,
                firstSeenAt: archiveFirstSeenAt
            ),
            lastSeenAt: now
        )
        let noBirthFile = FileNode(
            parentID: nil,
            name: "no-birth.bin",
            path: "\(rootPath)/no-birth.bin",
            identity: FileIdentity(volumeID: 1, fileID: 3002),
            fileType: .regularFile,
            size: SizeMetrics(logicalBytes: 4_000, allocatedBytes: 4_096),
            timestamps: TimestampSet(
                createdAt: nil,
                modifiedAt: now.addingTimeInterval(-3 * 86_400),
                accessedAt: nil,
                firstSeenAt: missingBirthFirstSeenAt
            ),
            lastSeenAt: now
        )

        let dbURL = try makeTemporaryDatabaseURL()
        defer { cleanupTemporaryDatabase(at: dbURL) }

        let writer = try StorageActor(databaseURL: dbURL)
        let scanID = try await persistSyntheticScanBatch(
            in: writer,
            rootPath: rootPath,
            rootIdentity: rootID,
            volumeUUID: volumeA,
            startedAt: now.addingTimeInterval(-10),
            finishedAt: now,
            directories: [(rootID, "Downloads", rootPath, 12_288, 2)],
            files: [archiveFile, noBirthFile]
        )
        try await writer.close()

        let reader = try StorageActor(databaseURL: dbURL)
        let rootNodes = try await reader.fileNodes(scanID: scanID, parentID: nil, afterID: 0, limit: 100)
        let rootRow = try XCTUnwrap(rootNodes.first { $0.node.identity == rootID })
        let childNodes = try await reader.fileNodes(scanID: scanID, parentID: rootRow.id, afterID: 0, limit: 100)
        try await reader.close()

        let readArchive = try XCTUnwrap(childNodes.first { $0.node.identity == archiveFile.identity })
        let readNoBirth = try XCTUnwrap(childNodes.first { $0.node.identity == noBirthFile.identity })

        // 验证三时间口径各自独立且未用重开时间覆盖
        XCTAssertEqual(readArchive.node.timestamps.firstSeenAt.timeIntervalSince1970, archiveFirstSeenAt.timeIntervalSince1970, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(readArchive.node.timestamps.createdAt).timeIntervalSince1970, archiveCreatedAt.timeIntervalSince1970, accuracy: 0.001)
        XCTAssertNil(readNoBirth.node.timestamps.createdAt)
        XCTAssertEqual(readNoBirth.node.timestamps.firstSeenAt.timeIntervalSince1970, missingBirthFirstSeenAt.timeIntervalSince1970, accuracy: 0.001)

        // StorageActor 无跨扫描首次发现账本接口且不存储 kMDItemDateAdded：
        // 因此 isFirstSeenBackedByPersistentLedger 必须保持 false，dateAddedAt 必须保持 nil（显示 "—"）
        let archiveItem = RecentAdditionItem(
            identity: readArchive.node.identity,
            name: readArchive.node.name,
            path: readArchive.node.path,
            logicalBytes: readArchive.node.size.logicalBytes,
            allocatedBytes: readArchive.node.size.allocatedBytes,
            firstSeenAt: readArchive.node.timestamps.firstSeenAt,
            createdAt: readArchive.node.timestamps.createdAt,
            dateAddedAt: nil,
            isFirstSeenBackedByPersistentLedger: false
        )
        let noBirthItem = RecentAdditionItem(
            identity: readNoBirth.node.identity,
            name: readNoBirth.node.name,
            path: readNoBirth.node.path,
            logicalBytes: readNoBirth.node.size.logicalBytes,
            allocatedBytes: readNoBirth.node.size.allocatedBytes,
            firstSeenAt: readNoBirth.node.timestamps.firstSeenAt,
            createdAt: readNoBirth.node.timestamps.createdAt,
            dateAddedAt: nil,
            isFirstSeenBackedByPersistentLedger: false
        )

        XCTAssertFalse(archiveItem.isFirstSeenBackedByPersistentLedger)
        XCTAssertEqual(archiveItem.formattedDateAddedAt(), "—")
        XCTAssertEqual(noBirthItem.formattedCreatedAt(), "—")
        XCTAssertEqual(noBirthItem.formattedDateAddedAt(), "—")

        let classifier = RecentAdditionsClassifier()
        XCTAssertEqual(classifier.classify(archiveItem, relativeTo: now), .olderOriginRecentlyDiscovered)
        XCTAssertEqual(classifier.classify(noBirthItem, relativeTo: now), .lastSevenDays)
    }

    // MARK: - SQLite 验收辅助方法

    private func makeTemporaryDatabaseURL() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SpaceGuard-GrowthSQLite-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("spaceguard-verify.sqlite")
    }

    private func cleanupTemporaryDatabase(at dbURL: URL) {
        try? FileManager.default.removeItem(at: dbURL.deletingLastPathComponent())
    }

    private func persistSyntheticScanBatch(
        in storage: StorageActor,
        rootPath: String,
        rootIdentity: FileIdentity,
        volumeUUID: UUID?,
        startedAt: Date,
        finishedAt: Date,
        status: ScanStatus = .completed,
        inaccessibleCount: Int64 = 0,
        directories: [(identity: FileIdentity, name: String, path: String, allocatedBytes: Int64, fileCount: Int64)],
        files: [FileNode] = []
    ) async throws -> Int64 {
        let scanID = try await storage.beginScan(rootPath: rootPath, volumeUUID: volumeUUID, startedAt: startedAt)

        let rootSnapshot = directories.first { $0.identity == rootIdentity }
        let rootNode = FileNode(
            parentID: nil,
            name: URL(fileURLWithPath: rootPath).lastPathComponent,
            path: rootPath,
            identity: rootIdentity,
            fileType: .directory,
            size: SizeMetrics(
                logicalBytes: rootSnapshot?.allocatedBytes ?? 0,
                allocatedBytes: rootSnapshot?.allocatedBytes ?? 0
            ),
            timestamps: TimestampSet(createdAt: startedAt, modifiedAt: finishedAt, accessedAt: nil, firstSeenAt: startedAt),
            lastSeenAt: finishedAt
        )
        let rootRowIDs = try await storage.appendFileNodes([rootNode], scanID: scanID)
        let rootRowID = rootRowIDs[0]

        let childDirNodes = directories
            .filter { $0.identity != rootIdentity }
            .map { dir in
                FileNode(
                    parentID: rootRowID,
                    name: dir.name,
                    path: dir.path,
                    identity: dir.identity,
                    fileType: .directory,
                    size: SizeMetrics(logicalBytes: dir.allocatedBytes, allocatedBytes: dir.allocatedBytes),
                    timestamps: TimestampSet(createdAt: startedAt, modifiedAt: finishedAt, accessedAt: nil, firstSeenAt: startedAt),
                    lastSeenAt: finishedAt
                )
            }
        let childFileNodes = files.map { file in
            FileNode(
                parentID: rootRowID,
                name: file.name,
                path: file.path,
                identity: file.identity,
                fileType: file.fileType,
                size: file.size,
                timestamps: file.timestamps,
                lastSeenAt: file.lastSeenAt,
                flags: file.flags,
                permissionState: file.permissionState
            )
        }
        if !childDirNodes.isEmpty || !childFileNodes.isEmpty {
            _ = try await storage.appendFileNodes(childDirNodes + childFileNodes, scanID: scanID)
        }

        let snapshots = directories.map { dir in
            DirectorySnapshot(
                identity: dir.identity,
                path: dir.path,
                capturedAt: finishedAt,
                allocatedBytes: dir.allocatedBytes,
                fileCount: dir.fileCount
            )
        }
        if !snapshots.isEmpty {
            try await storage.appendSnapshots(snapshots)
        }

        if status != .running {
            try await storage.finishScan(
                id: scanID,
                status: status,
                finishedAt: finishedAt,
                inaccessibleCount: inaccessibleCount
            )
        }
        return scanID
    }

    /// 仅从真正带 `scanID` 归属的 `Scan` 与 `FileNode`（`fileNodes(scanID:...)`）读回并构造 `SnapshotBatch`。
    /// 彻底不查询无 `scanID` 外键的 `DirectorySnapshot` 表，严禁凭任何时间相近度猜测归属；
    /// 若存储层缺失完整覆盖口径证明（`verifiedCompleteCoverage == false`）或存在权限缺口，保守降级为不可比。
    private func loadExplicitlyBoundBatch(
        from storage: StorageActor,
        scanID: Int64,
        verifiedCompleteCoverage: Bool
    ) async throws -> SnapshotBatch? {
        guard let scan = try await storage.scan(id: scanID),
              let finishedAt = scan.finishedAt else {
            return nil
        }

        let scanNodes = try await collectScanNodes(from: storage, scanID: scanID)
        XCTAssertTrue(scanNodes.allSatisfy { $0.scanID == scanID })

        let dirNodes = scanNodes.filter { $0.node.fileType == .directory }
        var childCounts: [Int64: Int64] = [:]
        for item in scanNodes {
            if let parentID = item.node.parentID {
                childCounts[parentID, default: 0] += 1
            }
        }
        let batchSnapshots = dirNodes.map { item in
            DirectorySnapshot(
                identity: item.node.identity,
                path: item.node.path,
                capturedAt: finishedAt,
                allocatedBytes: item.node.size.allocatedBytes,
                fileCount: childCounts[item.id] ?? 0
            )
        }

        let isComplete = scan.status == .completed && scan.inaccessibleCount == 0 && verifiedCompleteCoverage
        let scope: ScanCoverageScope
        if scan.status == .cancelled {
            scope = .partialCancelled
        } else if scan.status == .failed {
            scope = .failed
        } else if isComplete {
            scope = .complete
        } else {
            scope = .partialWithGaps
        }

        let dirIDs = Set(dirNodes.map(\.node.identity))
        let evidence: DirectoryExistenceEvidence = (isComplete && !dirIDs.isEmpty)
            ? .completeDirectorySet(dirIDs)
            : .snapshotsOnly

        return SnapshotBatch(
            scanID: scan.id,
            rootPath: scan.rootPath,
            volumeUUID: scan.volumeUUID,
            volumeID: dirNodes.first?.node.identity.volumeID,
            capturedAt: finishedAt,
            coverageScope: scope,
            coverageReasons: [],
            inaccessibleCount: scan.inaccessibleCount,
            gapPaths: [],
            snapshots: batchSnapshots,
            verifiedRootAllocatedBytes: nil,
            existenceEvidence: evidence
        )
    }

    private func loadUnwrappedBatch(dbURL: URL, scanID: Int64) async throws -> SnapshotBatch {
        let reader = try StorageActor(databaseURL: dbURL)
        let batch = try await loadExplicitlyBoundBatch(
            from: reader,
            scanID: scanID,
            verifiedCompleteCoverage: true
        )
        try await reader.close()
        return try XCTUnwrap(batch)
    }

    private func collectScanNodes(from storage: StorageActor, scanID: Int64) async throws -> [IndexedFileNode] {
        var collected: [IndexedFileNode] = []
        var queue: [Int64?] = [nil]
        while let parentID = queue.first {
            queue.removeFirst()
            var afterID: Int64 = 0
            while true {
                let page = try await storage.fileNodes(scanID: scanID, parentID: parentID, afterID: afterID, limit: 200)
                if page.isEmpty { break }
                collected.append(contentsOf: page)
                for item in page where item.node.fileType == .directory {
                    queue.append(item.id)
                }
                if page.count < 200 { break }
                afterID = page[page.count - 1].id
            }
        }
        return collected
    }

    private func makeBatch(
        rootPath: String,
        volumeUUID: UUID?,
        volumeID: UInt64?,
        capturedAt: Date,
        coverageScope: ScanCoverageScope = .complete,
        coverageReasons: Set<ScanCoverageIncompleteReason> = [],
        inaccessibleCount: Int64 = 0,
        gapPaths: Set<String> = [],
        snapshots: [DirectorySnapshot],
        verifiedRootAllocatedBytes: Int64? = nil,
        existenceEvidence: DirectoryExistenceEvidence = .snapshotsOnly
    ) -> SnapshotBatch {
        SnapshotBatch(
            rootPath: rootPath,
            volumeUUID: volumeUUID,
            volumeID: volumeID,
            capturedAt: capturedAt,
            coverageScope: coverageScope,
            coverageReasons: coverageReasons,
            inaccessibleCount: inaccessibleCount,
            gapPaths: gapPaths,
            snapshots: snapshots,
            verifiedRootAllocatedBytes: verifiedRootAllocatedBytes,
            existenceEvidence: existenceEvidence
        )
    }

    // MARK: - #64 MBP 实窗验证总览与增长页消费隔离 SQLite 历史快照批次

    @MainActor
    private static func mountRealInsightWindow<Content: View>(rootView: Content) -> NSWindow {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1080, height: 740),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: rootView)
        window.layoutIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.04))
        window.layoutIfNeeded()
        return window
    }

    @MainActor
    private static func pumpInsightWindow(_ window: NSWindow) {
        window.layoutIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.03))
        window.layoutIfNeeded()
    }

    private func persistMultiWindowSQLiteFixture(
        dbURL: URL,
        now: Date
    ) async throws -> (historical: [SnapshotBatch], currentComplete: SnapshotBatch, currentWithGaps: SnapshotBatch) {
        let rootPath = "/Users/verify-64"
        let rootIdentity = FileIdentity(volumeID: 1, fileID: 1)
        let derivedID = FileIdentity(volumeID: 1, fileID: 10)
        let cacheID = FileIdentity(volumeID: 1, fileID: 11)
        let oldArchiveID = FileIdentity(volumeID: 1, fileID: 12)
        let newCacheID = FileIdentity(volumeID: 1, fileID: 13)

        let writer = try StorageActor(databaseURL: dbURL)

        let id30d = try await persistSyntheticScanBatch(
            in: writer,
            rootPath: rootPath,
            rootIdentity: rootIdentity,
            volumeUUID: volumeA,
            startedAt: now.addingTimeInterval(-30 * 86_400 - 10),
            finishedAt: now.addingTimeInterval(-30 * 86_400),
            directories: [
                (rootIdentity, "verify-64", rootPath, 900_000, 3),
                (derivedID, "DerivedData", "\(rootPath)/DerivedData", 400_000, 10),
                (cacheID, "Caches", "\(rootPath)/Caches", 200_000, 5),
                (oldArchiveID, "OldArchive", "\(rootPath)/OldArchive", 300_000, 4)
            ]
        )
        let id7d = try await persistSyntheticScanBatch(
            in: writer,
            rootPath: rootPath,
            rootIdentity: rootIdentity,
            volumeUUID: volumeA,
            startedAt: now.addingTimeInterval(-7 * 86_400 - 10),
            finishedAt: now.addingTimeInterval(-7 * 86_400),
            directories: [
                (rootIdentity, "verify-64", rootPath, 1_100_000, 3),
                (derivedID, "DerivedData", "\(rootPath)/DerivedData", 600_000, 12),
                (cacheID, "Caches", "\(rootPath)/Caches", 200_000, 5),
                (oldArchiveID, "OldArchive", "\(rootPath)/OldArchive", 300_000, 4)
            ]
        )
        let id24h = try await persistSyntheticScanBatch(
            in: writer,
            rootPath: rootPath,
            rootIdentity: rootIdentity,
            volumeUUID: volumeA,
            startedAt: now.addingTimeInterval(-86_400 - 10),
            finishedAt: now.addingTimeInterval(-86_400),
            directories: [
                (rootIdentity, "verify-64", rootPath, 1_000_000, 2),
                (derivedID, "DerivedData", "\(rootPath)/DerivedData", 800_000, 14),
                (cacheID, "Caches", "\(rootPath)/Caches", 200_000, 5)
            ]
        )
        let id1h = try await persistSyntheticScanBatch(
            in: writer,
            rootPath: rootPath,
            rootIdentity: rootIdentity,
            volumeUUID: volumeA,
            startedAt: now.addingTimeInterval(-3_600 - 10),
            finishedAt: now.addingTimeInterval(-3_600),
            directories: [
                (rootIdentity, "verify-64", rootPath, 1_300_000, 3),
                (derivedID, "DerivedData", "\(rootPath)/DerivedData", 1_000_000, 16),
                (cacheID, "Caches", "\(rootPath)/Caches", 200_000, 5),
                (newCacheID, "NewCache", "\(rootPath)/NewCache", 100_000, 2)
            ]
        )
        let idCurrent = try await persistSyntheticScanBatch(
            in: writer,
            rootPath: rootPath,
            rootIdentity: rootIdentity,
            volumeUUID: volumeA,
            startedAt: now.addingTimeInterval(-10),
            finishedAt: now,
            directories: [
                (rootIdentity, "verify-64", rootPath, 2_050_000, 3),
                (derivedID, "DerivedData", "\(rootPath)/DerivedData", 1_600_000, 20),
                (cacheID, "Caches", "\(rootPath)/Caches", 200_000, 5),
                (newCacheID, "NewCache", "\(rootPath)/NewCache", 250_000, 4)
            ]
        )
        let idGapped = try await persistSyntheticScanBatch(
            in: writer,
            rootPath: rootPath,
            rootIdentity: rootIdentity,
            volumeUUID: volumeA,
            startedAt: now.addingTimeInterval(-5),
            finishedAt: now.addingTimeInterval(5),
            status: .completed,
            inaccessibleCount: 3,
            directories: [
                (rootIdentity, "verify-64", rootPath, 1_600_000, 1),
                (derivedID, "DerivedData", "\(rootPath)/DerivedData", 1_600_000, 20)
            ]
        )
        try await writer.close()

        let batch30d = try await loadUnwrappedBatch(dbURL: dbURL, scanID: id30d)
        let batch7d = try await loadUnwrappedBatch(dbURL: dbURL, scanID: id7d)
        let batch24h = try await loadUnwrappedBatch(dbURL: dbURL, scanID: id24h)
        let batch1h = try await loadUnwrappedBatch(dbURL: dbURL, scanID: id1h)
        let currentComplete = try await loadUnwrappedBatch(dbURL: dbURL, scanID: idCurrent)
        let currentWithGaps = try await loadUnwrappedBatch(dbURL: dbURL, scanID: idGapped)
        return ([batch30d, batch7d, batch24h, batch1h], currentComplete, currentWithGaps)
    }

    func testGrowthDiffViewRealWindowConsumesSQLiteMultiWindowBatches() async throws {
        let dbURL = try makeTemporaryDatabaseURL()
        defer { cleanupTemporaryDatabase(at: dbURL) }

        let now = Date(timeIntervalSince1970: 1_800_100_000)
        let fixture = try await persistMultiWindowSQLiteFixture(dbURL: dbURL, now: now)

        let recentItems: [RecentAdditionItem] = [
            RecentAdditionItem(
                identity: FileIdentity(volumeID: 1, fileID: 501),
                name: "build.xcactivitylog",
                path: "/Users/verify-64/DerivedData/build.xcactivitylog",
                logicalBytes: 320_000,
                allocatedBytes: 320_000,
                firstSeenAt: now.addingTimeInterval(-600),
                createdAt: now.addingTimeInterval(-600),
                dateAddedAt: now.addingTimeInterval(-590)
            ),
            RecentAdditionItem(
                identity: FileIdentity(volumeID: 1, fileID: 502),
                name: "legacy-backup.tar",
                path: "/Users/verify-64/NewCache/legacy-backup.tar",
                logicalBytes: 150_000,
                allocatedBytes: 150_000,
                firstSeenAt: now.addingTimeInterval(-1_800),
                createdAt: now.addingTimeInterval(-90 * 86_400),
                dateAddedAt: now.addingTimeInterval(-1_800)
            )
        ]

        try await MainActor.run {
            let viewModel = GrowthDiffViewModel(
                historicalBatches: fixture.historical,
                currentBatch: fixture.currentComplete,
                recentItems: recentItems,
                selectedWindow: .oneHour,
                referenceDate: now
            )
            let window = Self.mountRealInsightWindow(rootView: GrowthDiffView(viewModel: viewModel))
            defer {
                window.orderOut(nil)
                window.close()
            }

            let expectedDeltaByWindow: [(GrowthTimeWindow, Int64, Bool)] = [
                (.oneHour, 600_000, false),
                (.twentyFourHours, 800_000, false),
                (.sevenDays, 1_000_000, true),
                (.thirtyDays, 1_200_000, true)
            ]

            for (timeWindow, expectedDerivedDelta, expectsOldArchiveRemoved) in expectedDeltaByWindow {
                viewModel.selectedWindow = timeWindow
                Self.pumpInsightWindow(window)

                let report = viewModel.diffReport
                XCTAssertEqual(report.comparability, .comparable, "\(timeWindow.rawValue) 窗口应基于同卷同根完整快照可比")
                let nonRootEntries = report.entries.filter { $0.path != "/Users/verify-64" }
                XCTAssertEqual(nonRootEntries.first?.displayName, "DerivedData")
                XCTAssertEqual(nonRootEntries.first?.deltaBytes, expectedDerivedDelta)

                let newCacheEntry = report.entries.first { $0.displayName == "NewCache" }
                if timeWindow == .twentyFourHours || timeWindow == .sevenDays || timeWindow == .thirtyDays {
                    XCTAssertEqual(newCacheEntry?.status, .added)
                } else {
                    XCTAssertEqual(newCacheEntry?.status, .expanded)
                    XCTAssertEqual(newCacheEntry?.deltaBytes, 150_000)
                }

                let removedEntry = report.entries.first { $0.displayName == "OldArchive" }
                if expectsOldArchiveRemoved {
                    XCTAssertEqual(removedEntry?.status, .removed)
                } else {
                    XCTAssertNil(removedEntry)
                }
            }

            // 切换至近期新增分栏，验证 firstSeenAt / birthtime / dateAdded 三时间口径严格分离
            viewModel.selectedTab = .recentAdditions
            Self.pumpInsightWindow(window)
            let sections = viewModel.recentSections
            let todaySection = try XCTUnwrap(sections.first { $0.group == .today })
            XCTAssertTrue(todaySection.items.contains { $0.name == "build.xcactivitylog" })
            let olderOriginSection = try XCTUnwrap(sections.first { $0.group == .olderOriginRecentlyDiscovered })
            XCTAssertTrue(olderOriginSection.items.contains { $0.name == "legacy-backup.tar" })

            // 切换为隔离 SQLite 读回的权限缺口批次（inaccessibleCount == 3），验证保守标未知、绝不误报目录被删
            viewModel.selectedTab = .directoryDiff
            viewModel.selectedWindow = .sevenDays
            viewModel.updateData(
                historicalBatches: fixture.historical,
                currentBatch: fixture.currentWithGaps,
                recentItems: recentItems,
                referenceDate: now
            )
            Self.pumpInsightWindow(window)
            let gappedReport = viewModel.diffReport
            XCTAssertNotEqual(gappedReport.comparability, .comparable)
            XCTAssertTrue(gappedReport.entries.allSatisfy { $0.status != .removed })

            print("[GrowthOverviewWindowVerify] view=GrowthDiff windows=4 gap_comparability=\(gappedReport.comparability)")
        }
    }

    func testOverviewDashboardRealWindowConsumesSQLiteSnapshotsWithoutDeletionEntry() async throws {
        let dbURL = try makeTemporaryDatabaseURL()
        defer { cleanupTemporaryDatabase(at: dbURL) }

        let now = Date(timeIntervalSince1970: 1_800_100_000)
        let fixture = try await persistMultiWindowSQLiteFixture(dbURL: dbURL, now: now)

        await MainActor.run {
            var recordedDestinations: [OverviewGuideDestination] = []
            let capacity = OverviewCapacityBreakdown(
                logicalBytes: 2_300_000,
                allocatedBytes: 2_050_000,
                estimatedReclaimableBytes: nil,
                actualFreedBytes: nil
            )
            let completeCoverage = OverviewCoverageSummary(
                coverageScope: .complete,
                coverageReasons: [],
                scannedCount: 29,
                inaccessibleCount: 0
            )

            let viewModel = OverviewDashboardViewModel(
                capacityBreakdown: capacity,
                coverageSummary: completeCoverage,
                historicalBatches: fixture.historical,
                currentBatch: fixture.currentComplete,
                topGrowthWindow: .twentyFourHours,
                onRequestNavigate: { recordedDestinations.append($0) }
            )

            let window = Self.mountRealInsightWindow(
                rootView: OverviewDashboardView(viewModel: viewModel) {
                    EmptyView()
                }
            )
            defer {
                window.orderOut(nil)
                window.close()
            }

            XCTAssertEqual(capacity.formattedEstimatedReclaimableBytes, "未知")
            XCTAssertEqual(capacity.formattedActualFreedBytes, "暂无 / 0 B")
            XCTAssertFalse(OverviewDashboardViewModel.allowsDirectDeletion)
            XCTAssertFalse(viewModel.allowsDirectDeletion)
            XCTAssertEqual(OverviewGuideDestination.allCases, [.radar, .growth, .clean])

            for timeWindow in GrowthTimeWindow.allCases {
                viewModel.topGrowthWindow = timeWindow
                Self.pumpInsightWindow(window)
                XCTAssertEqual(viewModel.topGrowthReport.comparability, .comparable)
                XCTAssertLessThanOrEqual(viewModel.topGrowthEntries.count, 5)
                XCTAssertTrue(viewModel.topGrowthEntries.contains { $0.displayName == "DerivedData" })
            }

            // 只读跳转引导仅记录导航目标，无直接删除入口
            for dest in OverviewGuideDestination.allCases {
                viewModel.navigate(to: dest)
            }
            XCTAssertEqual(recordedDestinations, [.radar, .growth, .clean])

            // 切换为含 3 处权限缺口的不完整覆盖摘要与 SQLite 缺口批次
            let gappedCoverage = OverviewCoverageSummary(
                coverageScope: .partialWithGaps,
                coverageReasons: [.hasInaccessiblePaths],
                scannedCount: 21,
                inaccessibleCount: 3
            )
            viewModel.updateOverview(
                capacityBreakdown: capacity,
                coverageSummary: gappedCoverage,
                historicalBatches: fixture.historical,
                currentBatch: fixture.currentWithGaps
            )
            Self.pumpInsightWindow(window)

            XCTAssertEqual(viewModel.coverageSummary?.isCompleteCoverage, false)
            XCTAssertTrue(viewModel.coverageSummary?.honestCoverageLabel.contains("未达 100%") == true)
            XCTAssertNotEqual(viewModel.topGrowthReport.comparability, .comparable)

            print("[GrowthOverviewWindowVerify] view=Overview top_entries=\(viewModel.topGrowthEntries.count) gap_label=\(viewModel.coverageSummary?.honestCoverageLabel ?? "")")
        }
    }
}

extension GrowthDiffTests {
    @MainActor
    func testReadOnlyGrowthViewRequiresExplicitIntentAndNeverCreatesMissingStore() async throws {
        let f = try makeGrowthHistoryFixture()
        defer { try? FileManager.default.removeItem(at: f.home) }
        let controller = GrowthHistoryController(
            openStore: { XCTFail("查看不能走保存入口"); throw GrowthHistoryLocalStore.ReadFailure.unavailable },
            openReadOnlyStore: { try GrowthHistoryLocalStore.openReadOnly(in: f.support) }
        )
        controller.select(f.root)
        XCTAssertEqual(controller.phase, .selected)
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: f.support.path).contains("SpaceGuard-GrowthHistory"))
        controller.cancel()
        await controller.viewSavedHistory()
        XCTAssertEqual(controller.phase, .cancelled)
        controller.select(f.root)
        await controller.viewSavedHistory()
        XCTAssertEqual(controller.phase, .historyNoRecords)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: f.support.path).isEmpty)
    }

    @MainActor
    func testLeavingGrowthHistoryClearsSavedReadAndNoRecordSessions() async throws {
        let f = try makeGrowthHistoryFixture()
        defer { try? FileManager.default.removeItem(at: f.home) }
        let other = f.home.appendingPathComponent("next-selection", isDirectory: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: false)
        let controller = GrowthHistoryController(
            openStore: { try GrowthHistoryLocalStore.open(in: f.support) },
            openReadOnlyStore: { try GrowthHistoryLocalStore.openReadOnly(in: f.support) }
        )

        controller.select(other)
        await controller.viewSavedHistory()
        XCTAssertEqual(controller.phase, .historyNoRecords)
        XCTAssertTrue(controller.canUseSelection)
        controller.leaveHistory()
        assertHistorySessionIsEmpty(controller)
        await controller.captureAndSave()
        await controller.viewSavedHistory()
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: f.support.path).isEmpty)

        controller.select(f.root)
        await controller.captureAndSave()
        XCTAssertEqual(controller.phase, .saved)
        XCTAssertEqual(controller.selectedRootPath, f.root.path)
        XCTAssertNotNil(controller.result)
        controller.leaveHistory()
        assertHistorySessionIsEmpty(controller)

        controller.select(f.root)
        await controller.viewSavedHistory()
        XCTAssertEqual(controller.phase, .historyLoaded)
        XCTAssertNotNil(controller.result)
        controller.leaveHistory()
        assertHistorySessionIsEmpty(controller)
        controller.select(other)
        XCTAssertEqual(controller.selectedRootPath, other.path)
        XCTAssertNil(controller.result)

        let denied = GrowthHistoryController(openReadOnlyStore: { throw GrowthHistoryLocalStore.ReadFailure.permissionDenied })
        denied.select(f.root)
        await denied.viewSavedHistory()
        XCTAssertEqual(denied.phase, .historyPermissionDenied)
        denied.leaveHistory()
        assertHistorySessionIsEmpty(denied)
    }

    @MainActor
    func testLeavingGrowthHistoryDoesNotCancelCommittedWriteOrReleaseItsSingleFlightEarly() async throws {
        let f = try makeGrowthHistoryFixture()
        defer { try? FileManager.default.removeItem(at: f.home) }
        let other = f.home.appendingPathComponent("during-save", isDirectory: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: false)
        let commit = HistoryTestHold("旧会话进入提交点")
        let gate = GrowthHistoryCommitGate()
        let controller = GrowthHistoryController(
            openStore: {
                try commit.hold()
                return try GrowthHistoryLocalStore.open(in: f.support)
            },
            commitGate: gate
        )
        let remounted = GrowthHistoryController(
            openStore: { try GrowthHistoryLocalStore.open(in: f.support) },
            openReadOnlyStore: { XCTFail("旧提交完成前不能启动新读"); return nil },
            commitGate: gate
        )
        controller.select(f.root)
        let saving = Task { await controller.captureAndSave() }
        let started = await XCTWaiter.fulfillment(of: [commit.reached], timeout: 3)
        if started != .completed {
            commit.release()
            await saving.value
            return XCTFail("旧正常采集未进入提交点")
        }
        XCTAssertEqual(controller.phase, .saving)
        XCTAssertTrue(controller.isCommitInFlight)
        controller.leaveHistory()
        assertHistorySessionIsEmpty(controller)
        XCTAssertTrue(controller.isCommitInFlight)
        remounted.select(other)
        XCTAssertEqual(remounted.phase, .selected)
        XCTAssertTrue(remounted.isCommitInFlight)
        XCTAssertFalse(remounted.canUseSelection)
        await remounted.captureAndSave()
        await remounted.viewSavedHistory()
        XCTAssertEqual(remounted.phase, .selected)
        XCTAssertNil(remounted.result)

        commit.release()
        await saving.value
        XCTAssertFalse(remounted.isCommitInFlight)
        assertHistorySessionIsEmpty(controller)
        XCTAssertEqual(remounted.phase, .selected)
        XCTAssertEqual(remounted.selectedRootPath, other.path)
        XCTAssertNil(remounted.result)
        XCTAssertTrue(remounted.canUseSelection)

        let saved = try GrowthHistoryLocalStore.open(in: f.support)
        guard case let .complete(batch) = try await saved.latestSnapshotBatch(rootPath: f.root.path) else {
            try await saved.close()
            return XCTFail("离页不应撤销已经合法提交的旧会话写入")
        }
        XCTAssertEqual(batch.scan.rootPath, f.root.path)
        guard case .noScan = try await saved.latestSnapshotBatch(rootPath: other.path) else {
            try await saved.close()
            return XCTFail("旧提交尚在途时不应开始新写入")
        }
        try await saved.close()

        let rejected = GrowthHistoryController(
            openStore: { throw CocoaError(.fileWriteUnknown) }, commitGate: gate
        )
        rejected.select(other)
        await rejected.captureAndSave()
        XCTAssertEqual(rejected.phase, .failed)
        XCTAssertFalse(remounted.isCommitInFlight)
        XCTAssertTrue(remounted.canUseSelection)

        await remounted.captureAndSave()
        XCTAssertEqual(remounted.phase, .saved)
        XCTAssertNotNil(remounted.result)
        remounted.leaveHistory()
        assertHistorySessionIsEmpty(remounted)
    }

    @MainActor
    func testLeavingGrowthHistoryKeepsReplacementCaptureCancellableAfterLateOldCompletion() async throws {
        let f = try makeGrowthHistoryFixture()
        defer { try? FileManager.default.removeItem(at: f.home) }
        let other = f.home.appendingPathComponent("replacement-capture", isDirectory: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: false)
        let oldGate = HistoryTestHold("旧会话已完成普通采集准备")
        let nextGate = HistoryTestHold("替代会话已完成普通采集准备")
        let controller = GrowthHistoryController(
            openStore: { XCTFail("被取消的准备不得打开数据库"); throw CocoaError(.userCancelled) },
            prepareCapture: { capture in
                let result = await capture.prepare()
                guard case let .ready(observation) = result else { return result }
                let gate = observation.scope.rootPath == f.root.path ? oldGate : nextGate
                // 模拟普通异步提供方迟到：门闩由独立任务持有，继续交回原本的准备结果。
                do { try await Task.detached { try gate.hold() }.value }
                catch { return .unavailable }
                return result
            }
        )
        controller.select(f.root)
        let old = Task { await controller.captureAndSave() }
        let oldStarted = await XCTWaiter.fulfillment(of: [oldGate.reached], timeout: 3)
        if oldStarted != .completed {
            oldGate.release()
            await old.value
            return XCTFail("旧准备未进入同步门")
        }
        controller.leaveHistory()
        assertHistorySessionIsEmpty(controller)
        controller.select(other)
        let replacement = Task { await controller.captureAndSave() }
        let newStarted = await XCTWaiter.fulfillment(of: [nextGate.reached], timeout: 3)
        oldGate.release()
        await old.value
        if newStarted != .completed {
            nextGate.release()
            await replacement.value
            return XCTFail("新准备未进入同步门")
        }

        XCTAssertEqual(controller.phase, .capturing)
        controller.cancel()
        XCTAssertEqual(controller.phase, .cancelling, "旧 worker 不得清掉新 worker 的取消能力")
        nextGate.release()
        await replacement.value
        XCTAssertEqual(controller.phase, .cancelled)
        XCTAssertNil(controller.result)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: f.support.path).isEmpty)
    }

    @MainActor
    func testOldGrowthHistoryReadCannotRestoreRootAfterLeavingDuringOpen() async throws {
        let f = try makeGrowthHistoryFixture()
        defer { try? FileManager.default.removeItem(at: f.home) }
        let other = f.home.appendingPathComponent("after-history-open", isDirectory: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: false)
        let open = HistoryTestHold("旧会话已进入只读打开")
        let controller = GrowthHistoryController(openReadOnlyStore: {
            try open.hold()
            return nil
        })
        controller.select(f.root)
        let late = Task { await controller.viewSavedHistory() }
        let started = await XCTWaiter.fulfillment(of: [open.reached], timeout: 3)
        if started != .completed {
            open.release()
            await late.value
            return XCTFail("旧读取未进入同步门")
        }
        XCTAssertEqual(controller.phase, .readingSaved)
        controller.leaveHistory()
        assertHistorySessionIsEmpty(controller)
        controller.select(other)
        open.release()
        await late.value
        XCTAssertEqual(controller.phase, .selected)
        XCTAssertEqual(controller.selectedRootPath, other.path)
        XCTAssertNil(controller.result)
    }

    @MainActor
    func testOldGrowthHistoryWindowRefreshCannotRepopulateAfterLeavingAndSelectingAnotherRoot() async throws {
        let f = try makeGrowthHistoryFixture()
        defer { try? FileManager.default.removeItem(at: f.home) }
        let other = f.home.appendingPathComponent("after-refresh", isDirectory: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: false)
        let writer = GrowthHistoryController(openStore: { try GrowthHistoryLocalStore.open(in: f.support) })
        writer.select(f.root)
        await writer.captureAndSave()
        XCTAssertEqual(writer.phase, .saved)
        writer.leaveHistory()

        let refresh = HistoryTestHold("旧窗口已读取真实临时库结果")
        let controller = GrowthHistoryController(
            openReadOnlyStore: { try GrowthHistoryLocalStore.openReadOnly(in: f.support) },
            readHistory: { store, root, seconds in
                let read = try await store.snapshotHistory(rootPath: root, windowSeconds: seconds)
                if root == f.root.path, seconds == GrowthTimeWindow.twentyFourHours.timeInterval {
                    try await Task.detached { try refresh.hold() }.value
                }
                return read
            }
        )
        controller.select(f.root)
        await controller.viewSavedHistory()
        XCTAssertEqual(controller.phase, .historyLoaded)
        XCTAssertNotNil(controller.result)
        controller.window = .twentyFourHours
        let late = Task { await controller.refresh() }
        let started = await XCTWaiter.fulfillment(of: [refresh.reached], timeout: 3)
        if started != .completed {
            refresh.release()
            await late.value
            return XCTFail("旧窗口查询未进入同步门")
        }

        controller.leaveHistory()
        assertHistorySessionIsEmpty(controller)
        controller.select(other)
        await controller.viewSavedHistory()
        XCTAssertEqual(controller.phase, .historyNoRecords)
        refresh.release()
        await late.value
        XCTAssertEqual(controller.phase, .historyNoRecords)
        XCTAssertEqual(controller.selectedRootPath, other.path)
        XCTAssertNil(controller.result)
    }

    @MainActor
    func testReselectingSamePageAfterSaveReleasesWriterAndReadsSavedHistory() async throws {
        let f = try makeGrowthHistoryFixture()
        defer { try? FileManager.default.removeItem(at: f.home) }
        let other = f.home.appendingPathComponent("reselect-empty", isDirectory: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: false)
        let nested = f.root.appendingPathComponent("saved-child", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: false)
        try Data(repeating: 19, count: 8_192).write(to: nested.appendingPathComponent("sample.bin"))

        let controller = GrowthHistoryController(
            openStore: { try GrowthHistoryLocalStore.open(in: f.support) },
            openReadOnlyStore: { try GrowthHistoryLocalStore.openReadOnly(in: f.support) }
        )

        // 保存 A 后不调用 leaveHistory()，同页直接重选 A 立即读取已保存历史
        controller.select(f.root)
        await controller.captureAndSave()
        XCTAssertEqual(controller.phase, .saved)
        guard case let .baselineUnavailable(savedBatch, .noAttemptAtCutoff) = controller.result else {
            return XCTFail("首次保存 A 应返回完整批次且无历史基线")
        }
        XCTAssertEqual(savedBatch.scan.rootPath, f.root.path)

        controller.select(f.root)
        XCTAssertEqual(controller.phase, .selected)
        XCTAssertEqual(controller.selectedRootPath, f.root.path)
        XCTAssertNil(controller.result)
        await controller.viewSavedHistory()
        XCTAssertEqual(controller.phase, .historyLoaded)
        guard case let .baselineUnavailable(loadedBatch, .noAttemptAtCutoff) = controller.result else {
            return XCTFail("不离页重选 A 后应能立即读取刚保存的历史批次")
        }
        XCTAssertEqual(loadedBatch.scan.rootPath, f.root.path)
        XCTAssertEqual(Set(loadedBatch.directories.map(\.path)), Set(savedBatch.directories.map(\.path)))
        XCTAssertEqual(loadedBatch.coverage.rootAllocatedBytes, savedBatch.coverage.rootAllocatedBytes)

        // 同页改选无记录的 B，不应显示 A 的历史
        controller.select(other)
        await controller.viewSavedHistory()
        XCTAssertEqual(controller.phase, .historyNoRecords)
        XCTAssertEqual(controller.selectedRootPath, other.path)
        XCTAssertNil(controller.result)

        // 失败记录提交完成后不残留写租约，同页重选 A 仍可正常只读打开
        let failedController = GrowthHistoryController(
            openStore: { try GrowthHistoryLocalStore.open(in: f.support) },
            openReadOnlyStore: { try GrowthHistoryLocalStore.openReadOnly(in: f.support) },
            prepareCapture: { capture in
                let prepared = await capture.prepare()
                guard case let .ready(observation) = prepared else { return prepared }
                return .failed(
                    observation.scope,
                    startedAt: observation.startedAt,
                    finishedAt: observation.finishedAt
                )
            }
        )
        failedController.select(f.root)
        await failedController.captureAndSave()
        XCTAssertEqual(failedController.phase, .failed)
        failedController.select(f.root)
        await failedController.viewSavedHistory()
        XCTAssertEqual(failedController.phase, .historyLoaded)
    }

    @MainActor
    func testReselectingAfterSaveStillRejectsWhenExternalWriterIsActive() async throws {
        let f = try makeGrowthHistoryFixture()
        defer { try? FileManager.default.removeItem(at: f.home) }
        let controller = GrowthHistoryController(
            openStore: { try GrowthHistoryLocalStore.open(in: f.support) },
            openReadOnlyStore: { try GrowthHistoryLocalStore.openReadOnly(in: f.support) }
        )

        controller.select(f.root)
        await controller.captureAndSave()
        XCTAssertEqual(controller.phase, .saved)

        // 模拟另一连接仍持有写租约：只读打开仍须拒绝
        var externalWriter: StorageActor? = try GrowthHistoryLocalStore.open(in: f.support)
        controller.select(f.root)
        await controller.viewSavedHistory()
        XCTAssertEqual(controller.phase, .historyUnavailable)
        XCTAssertNil(controller.result)

        // 外部写连接显式关闭并释放租约后，恢复可读
        try await externalWriter?.close()
        externalWriter = nil
        await controller.viewSavedHistory()
        XCTAssertEqual(controller.phase, .historyLoaded)
        guard case let .baselineUnavailable(batch, _) = controller.result else {
            return XCTFail("外部写连接释放后应能正常读出已保存批次")
        }
        XCTAssertEqual(batch.scan.rootPath, f.root.path)
    }

    @MainActor
    func testLateCallbacksCannotRevivePreviousRootAfterSamePageReselect() async throws {
        let f = try makeGrowthHistoryFixture()
        defer { try? FileManager.default.removeItem(at: f.home) }
        let other = f.home.appendingPathComponent("reselect-late", isDirectory: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: false)

        // 场景 A：同页保存 A 后触发 viewSavedHistory() 在途中挂起，重选 B 后放行旧读取
        let readHold = HistoryTestHold("同页重选前的只读查询已进入同步门")
        let readController = GrowthHistoryController(
            openStore: { try GrowthHistoryLocalStore.open(in: f.support) },
            openReadOnlyStore: {
                let database = try GrowthHistoryLocalStore.openReadOnly(in: f.support)
                try readHold.hold()
                return database
            }
        )
        readController.select(f.root)
        await readController.captureAndSave()
        XCTAssertEqual(readController.phase, .saved)

        readController.select(f.root)
        let lateRead = Task { await readController.viewSavedHistory() }
        let readStarted = await XCTWaiter.fulfillment(of: [readHold.reached], timeout: 3)
        if readStarted != .completed {
            readHold.release()
            await lateRead.value
            return XCTFail("旧只读查询未进入同步门")
        }
        readController.select(other)
        XCTAssertEqual(readController.selectedRootPath, other.path)
        XCTAssertEqual(readController.phase, .selected)
        XCTAssertNil(readController.result)

        readHold.release()
        await lateRead.value
        XCTAssertEqual(readController.selectedRootPath, other.path)
        XCTAssertEqual(readController.phase, .selected)
        XCTAssertNil(readController.result)

        // 场景 B：同页保存 A 后触发 refresh() 在途中挂起，不离页重选 B 后放行旧刷新
        let refreshHold = HistoryTestHold("同页重选前的刷新已进入同步门")
        let refreshController = GrowthHistoryController(
            openStore: { try GrowthHistoryLocalStore.open(in: f.support) },
            openReadOnlyStore: { try GrowthHistoryLocalStore.openReadOnly(in: f.support) },
            readHistory: { store, root, seconds in
                let read = try await store.snapshotHistory(rootPath: root, windowSeconds: seconds)
                if root == f.root.path, seconds == GrowthTimeWindow.twentyFourHours.timeInterval {
                    try await Task.detached { try refreshHold.hold() }.value
                }
                return read
            }
        )
        refreshController.select(f.root)
        await refreshController.captureAndSave()
        XCTAssertEqual(refreshController.phase, .saved)

        refreshController.window = .twentyFourHours
        let lateRefresh = Task { await refreshController.refresh() }
        let refreshStarted = await XCTWaiter.fulfillment(of: [refreshHold.reached], timeout: 3)
        if refreshStarted != .completed {
            refreshHold.release()
            await lateRefresh.value
            return XCTFail("旧刷新查询未进入同步门")
        }
        refreshController.select(other)
        XCTAssertEqual(refreshController.selectedRootPath, other.path)
        XCTAssertEqual(refreshController.phase, .selected)
        XCTAssertNil(refreshController.result)

        refreshHold.release()
        await lateRefresh.value
        XCTAssertEqual(refreshController.selectedRootPath, other.path)
        XCTAssertEqual(refreshController.phase, .selected)
        XCTAssertNil(refreshController.result)

        // 确认旧刷新结束后，B 仍为空记录且 A 仍可完整读出
        await refreshController.viewSavedHistory()
        XCTAssertEqual(refreshController.phase, .historyNoRecords)
        XCTAssertNil(refreshController.result)
        refreshController.window = .oneHour
        refreshController.select(f.root)
        await refreshController.viewSavedHistory()
        XCTAssertEqual(refreshController.phase, .historyLoaded)
        XCTAssertNotNil(refreshController.result)
    }

    @MainActor
    func testReselectingWhileOldRefreshIsStillHeldWaitsAndReadsSavedHistoryInOneClick() async throws {
        let f = try makeGrowthHistoryFixture()
        defer { try? FileManager.default.removeItem(at: f.home) }
        let other = f.home.appendingPathComponent("held-refresh-other", isDirectory: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: false)

        let refreshHold = HistoryTestHold("旧刷新仍在跨 await 持有自有写连接")
        let readOnlyOpened = XCTestExpectation(description: "旧刷新释放自有写连接后才发起只读打开")
        readOnlyOpened.isInverted = true
        let gateState = OSAllocatedUnfairLock(initialState: false)

        let controller = GrowthHistoryController(
            openStore: { try GrowthHistoryLocalStore.open(in: f.support) },
            openReadOnlyStore: {
                let isReleased = gateState.withLock { $0 }
                if !isReleased {
                    readOnlyOpened.fulfill()
                }
                return try GrowthHistoryLocalStore.openReadOnly(in: f.support)
            },
            readHistory: { store, root, seconds in
                let read = try await store.snapshotHistory(rootPath: root, windowSeconds: seconds)
                if root == f.root.path, seconds == GrowthTimeWindow.twentyFourHours.timeInterval {
                    try await Task.detached { try refreshHold.hold() }.value
                }
                return read
            }
        )

        // 保存 A 并让 24h 旧刷新挂起在持有自有写连接的 readHistory 内部
        controller.select(f.root)
        await controller.captureAndSave()
        XCTAssertEqual(controller.phase, .saved)
        controller.window = .twentyFourHours
        let oldRefresh = Task { await controller.refresh() }
        let started = await XCTWaiter.fulfillment(of: [refreshHold.reached], timeout: 3)
        if started != .completed {
            refreshHold.release()
            await oldRefresh.value
            return XCTFail("旧刷新未进入同步门")
        }

        // 不释放旧刷新，立即同页重选 A 并发起一次 viewSavedHistory()
        controller.select(f.root)
        controller.window = .oneHour
        let firstRead = Task { await controller.viewSavedHistory() }
        // 确认旧刷新释放前尚未提前触发只读打开导致自阻塞
        let blockedResult = await XCTWaiter.fulfillment(of: [readOnlyOpened], timeout: 0.1)
        XCTAssertEqual(blockedResult, .completed, "旧刷新释放自有写连接前不得提前触发只读打开")

        // 放行旧刷新，无需再次点击即可在同一次 viewSavedHistory() 中成功读到 A 的已保存历史
        gateState.withLock { $0 = true }
        refreshHold.release()
        await oldRefresh.value
        await firstRead.value
        XCTAssertEqual(controller.phase, .historyLoaded)
        XCTAssertEqual(controller.selectedRootPath, f.root.path)
        guard case let .baselineUnavailable(batch, .noAttemptAtCutoff) = controller.result else {
            return XCTFail("旧刷新释放后同一次重选读取应直接返回 A 的已保存批次")
        }
        XCTAssertEqual(batch.scan.rootPath, f.root.path)

        // 再切到无记录的 B，不应出现 A 的结果
        controller.select(other)
        await controller.viewSavedHistory()
        XCTAssertEqual(controller.phase, .historyNoRecords)
        XCTAssertNil(controller.result)
    }

    @MainActor
    func testReselectingDuringInitialSaveRefreshWaitsAndReadsSavedHistoryInOneClick() async throws {
        let f = try makeGrowthHistoryFixture()
        defer { try? FileManager.default.removeItem(at: f.home) }

        let initialRefreshHold = HistoryTestHold("保存后自带的首次 refresh 仍在持有自有写连接")
        let didHold = OSAllocatedUnfairLock(initialState: false)
        let readOnlyOpened = XCTestExpectation(description: "首次 refresh 释放自有写连接前不得触发只读打开")
        readOnlyOpened.isInverted = true
        let released = OSAllocatedUnfairLock(initialState: false)

        let controller = GrowthHistoryController(
            openStore: { try GrowthHistoryLocalStore.open(in: f.support) },
            openReadOnlyStore: {
                if !released.withLock({ $0 }) { readOnlyOpened.fulfill() }
                return try GrowthHistoryLocalStore.openReadOnly(in: f.support)
            },
            readHistory: { store, root, seconds in
                let read = try await store.snapshotHistory(rootPath: root, windowSeconds: seconds)
                if root == f.root.path, seconds == GrowthTimeWindow.oneHour.timeInterval {
                    let shouldHold = didHold.withLock { held -> Bool in
                        if held { return false }
                        held = true
                        return true
                    }
                    if shouldHold {
                        try await Task.detached { try initialRefreshHold.hold() }.value
                    }
                }
                return read
            }
        )

        // 保存进入 .saved 后自带的首次 refresh() 挂起在持有写连接的读取中
        controller.select(f.root)
        let saveTask = Task { await controller.captureAndSave() }
        let started = await XCTWaiter.fulfillment(of: [initialRefreshHold.reached], timeout: 3)
        if started != .completed {
            initialRefreshHold.release()
            await saveTask.value
            return XCTFail("保存自带的首次刷新未进入同步门")
        }
        XCTAssertEqual(controller.phase, .saved)

        // 此时界面已允许重选：立刻同页重选 A 并发起一次 viewSavedHistory()
        controller.select(f.root)
        let readTask = Task { await controller.viewSavedHistory() }
        let waitResult = await XCTWaiter.fulfillment(of: [readOnlyOpened], timeout: 0.1)
        XCTAssertEqual(waitResult, .completed, "首次刷新释放自有写连接前不得提前触发只读打开")

        released.withLock { $0 = true }
        initialRefreshHold.release()
        await saveTask.value
        await readTask.value
        XCTAssertEqual(controller.phase, .historyLoaded)
        guard case let .baselineUnavailable(batch, .noAttemptAtCutoff) = controller.result else {
            return XCTFail("首次刷新释放后同一次重选读取应直接返回 A 的已保存批次")
        }
        XCTAssertEqual(batch.scan.rootPath, f.root.path)
    }

    @MainActor
    func testSavedHistoryReadFailureCopySeparatesSaveAndReadInBothLanguages() {
        let chinese = GrowthSavedReadFeedback(isEnglish: false, onRetry: {})
        let english = GrowthSavedReadFeedback(isEnglish: true, onRetry: {})
        XCTAssertEqual(chinese.message, "快照已保存，暂时无法读取。")
        XCTAssertEqual(chinese.retryTitle, "重试读取")
        XCTAssertEqual(english.message, "Snapshot saved, but it could not be read.")
        XCTAssertEqual(english.retryTitle, "Retry reading")
    }

    @MainActor
    func testSavedHistoryReadFailureAllowsRetryWithoutCaptureOrStoreReopen() async throws {
        let fixture = try makeGrowthHistoryFixture()
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        let counts = OSAllocatedUnfairLock(initialState: (opens: 0, captures: 0, reads: 0))
        let controller = GrowthHistoryController(
            openStore: {
                counts.withLock { $0.opens += 1 }
                return try GrowthHistoryLocalStore.open(in: fixture.support)
            },
            prepareCapture: { capture in
                counts.withLock { $0.captures += 1 }
                return await capture.prepare()
            },
            readHistory: { store, root, seconds in
                let read = counts.withLock { value in
                    value.reads += 1
                    return value.reads
                }
                if read == 1 { throw SpaceGuardError.storageError(reason: "测试用的临时回读错误") }
                return try await store.snapshotHistory(rootPath: root, windowSeconds: seconds)
            }
        )
        controller.select(fixture.root)
        await controller.captureAndSave()

        XCTAssertEqual(controller.phase, .saved)
        XCTAssertTrue(controller.savedReadFailed)
        XCTAssertNil(controller.result, "读取失败不能冒充没有快照")

        await controller.retrySavedRead()
        XCTAssertEqual(controller.phase, .saved)
        XCTAssertFalse(controller.savedReadFailed)
        guard case let .baselineUnavailable(batch, .noAttemptAtCutoff) = controller.result else {
            return XCTFail("重试应读到刚才保存的那批")
        }
        XCTAssertEqual(batch.scan.rootPath, fixture.root.path)
        let finalCounts = counts.withLock { $0 }
        XCTAssertEqual(finalCounts.opens, 1)
        XCTAssertEqual(finalCounts.captures, 1)
        XCTAssertEqual(finalCounts.reads, 2)

        // 另一个正常目录确实没有快照时，仍显示为空，不提示刚保存失败。
        let other = fixture.home.appendingPathComponent("no-saved-history", isDirectory: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: false)
        controller.select(other)
        await controller.viewSavedHistory()
        XCTAssertEqual(controller.phase, .historyNoRecords)
        XCTAssertFalse(controller.savedReadFailed)
        XCTAssertNil(controller.result)
    }

    @MainActor
    func testSavedHistoryRetryDiscardsFailureAfterReselect() async throws {
        let fixture = try makeGrowthHistoryFixture()
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        let retryHold = HistoryTestHold("切换目录前重试读取进入同步门")
        let count = OSAllocatedUnfairLock(initialState: 0)
        let controller = GrowthHistoryController(
            openStore: { try GrowthHistoryLocalStore.open(in: fixture.support) },
            readHistory: { _, _, _ in
                let attempt = count.withLock { value in
                    value += 1
                    return value
                }
                if attempt > 1 { try await Task.detached { try retryHold.hold() }.value }
                throw SpaceGuardError.storageError(reason: "测试用的回读错误")
            }
        )
        controller.select(fixture.root)
        await controller.captureAndSave()
        XCTAssertTrue(controller.savedReadFailed)
        let retry = Task { await controller.retrySavedRead() }
        let started = await XCTWaiter.fulfillment(of: [retryHold.reached], timeout: 3)
        guard started == .completed else {
            retryHold.release()
            await retry.value
            return XCTFail("重试未开始")
        }
        controller.select(fixture.root)
        retryHold.release()
        await retry.value
        XCTAssertEqual(controller.phase, .selected)
        XCTAssertFalse(controller.savedReadFailed)
        XCTAssertNil(controller.result)
    }

    @MainActor
    private func assertHistorySessionIsEmpty(
        _ controller: GrowthHistoryController, file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertEqual(controller.phase, .idle, file: file, line: line)
        XCTAssertNil(controller.selectedRootPath, file: file, line: line)
        XCTAssertNil(controller.result, file: file, line: line)
        XCTAssertFalse(controller.canUseSelection, file: file, line: line)
        XCTAssertTrue(controller.canSelect, file: file, line: line)
    }

    private final class HistoryTestHold: Sendable {
        let reached: XCTestExpectation
        private let permit = DispatchSemaphore(value: 0)

        init(_ description: String) { reached = XCTestExpectation(description: description) }

        func hold() throws {
            reached.fulfill()
            guard permit.wait(timeout: .now() + .seconds(6)) == .success else {
                throw CocoaError(.userCancelled)
            }
        }

        func release() { permit.signal() }
    }

    @MainActor
    func testReadOnlyGrowthReopensCheckpointAndRefusesActiveWALAndOtherRoot() async throws {
        let f = try makeGrowthHistoryFixture()
        defer { try? FileManager.default.removeItem(at: f.home) }
        let other = f.home.appendingPathComponent("other", isDirectory: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: false)
        let sampler = try SelectedDirectorySampler(selectedDirectoryURL: f.root)
        let scope = try XCTUnwrap(sampler.historyVolumeIdentity())
        let old = try GrowthHistoryLocalStore.open(in: f.support)
        let older = Date().addingTimeInterval(-7200)
        _ = try await old.saveSelectedHistory(
            rootPath: scope.rootPath, startedAt: older, finishedAt: older,
            coverage: .init(volumeUUID: scope.volumeUUID, rootIdentity: scope.rootIdentity,
                            rootAllocatedBytes: 0, minimumAllocatedBytes: 0, directoryCount: 1),
            directories: [.init(name: f.root.lastPathComponent, path: scope.rootPath, identity: scope.rootIdentity,
                                fileType: .directory, size: .init(logicalBytes: 0, allocatedBytes: 0),
                                timestamps: .init(firstSeenAt: older), lastSeenAt: older, permissionState: .accessible)],
            snapshots: [.init(identity: scope.rootIdentity, path: scope.rootPath, capturedAt: older,
                              allocatedBytes: 0, fileCount: 0)]
        )
        let folder = f.support.appendingPathComponent("SpaceGuard-GrowthHistory")
        let db = folder.appendingPathComponent("directory-history.sqlite3")
        let wal = folder.appendingPathComponent("directory-history.sqlite3-wal")
        let activeWAL = try Data(contentsOf: wal)
        XCTAssertFalse(activeWAL.isEmpty)
        XCTAssertThrowsError(try GrowthHistoryLocalStore.openReadOnly(in: f.support))
        XCTAssertEqual(try Data(contentsOf: wal), activeWAL)
        // 被拒绝的只读请求不能破坏同进程写连接，之后仍要能提交和关库。
        let prep = await (try SelectedDirectoryHistoryCapture(selectedDirectoryURL: f.root)).prepare()
        guard case let .ready(latest) = prep else { return XCTFail("合成目录采集失败") }
        _ = try await old.saveSelectedHistory(
            rootPath: latest.scope.rootPath, startedAt: latest.startedAt, finishedAt: latest.finishedAt,
            coverage: latest.coverage, directories: latest.directories, snapshots: latest.snapshots
        )
        try await old.close()

        let before = try Data(contentsOf: db)
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
        if names.contains(wal.lastPathComponent) { XCTAssertTrue(try Data(contentsOf: wal).isEmpty) }
        let controller = GrowthHistoryController(
            openStore: { XCTFail("查看不能打开写入连接"); throw GrowthHistoryLocalStore.ReadFailure.unavailable },
            openReadOnlyStore: { try GrowthHistoryLocalStore.openReadOnly(in: f.support) },
            prepareCapture: { _ in XCTFail("查看不能扫描"); return .unavailable }
        )
        controller.select(f.root)
        await controller.viewSavedHistory()
        XCTAssertEqual(controller.phase, .historyLoaded)
        guard case let .comparison(captured, baseline, span) = controller.result else {
            return XCTFail("重开后的只读查询应显示磁盘里的基线")
        }
        XCTAssertEqual(captured.coverage.rootIdentity, scope.rootIdentity)
        XCTAssertEqual(try XCTUnwrap(baseline.scan.finishedAt).timeIntervalSince(older), 0, accuracy: 0.000_001)
        XCTAssertGreaterThan(span, 3600)
        controller.window = .twentyFourHours
        await controller.refresh()
        guard case .baselineUnavailable(_, .noAttemptAtCutoff) = controller.result else {
            return XCTFail("窗口变化不能沿用短窗口的数据")
        }
        controller.select(other)
        XCTAssertNil(controller.result)
        await controller.viewSavedHistory()
        XCTAssertEqual(controller.phase, .historyNoRecords)
        XCTAssertNil(controller.result)
        XCTAssertEqual(try Data(contentsOf: db), before)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted(), names)
    }

    @MainActor
    func testReadOnlyGrowthNeverShowsHistoryWithAnotherRootIdentity() async throws {
        let f = try makeGrowthHistoryFixture()
        defer { try? FileManager.default.removeItem(at: f.home) }
        let sampler = try SelectedDirectorySampler(selectedDirectoryURL: f.root)
        let scope = try XCTUnwrap(sampler.historyVolumeIdentity())
        let oldIdentity = FileIdentity(
            volumeID: scope.rootIdentity.volumeID, fileID: scope.rootIdentity.fileID == 1 ? 2 : 1
        )
        let time = Date()
        let store = try GrowthHistoryLocalStore.open(in: f.support)
        _ = try await store.saveSelectedHistory(
            rootPath: scope.rootPath, startedAt: time, finishedAt: time,
            coverage: .init(volumeUUID: scope.volumeUUID, rootIdentity: oldIdentity,
                            rootAllocatedBytes: 0, minimumAllocatedBytes: 0, directoryCount: 1),
            directories: [.init(name: f.root.lastPathComponent, path: scope.rootPath, identity: oldIdentity,
                                fileType: .directory, size: .init(logicalBytes: 0, allocatedBytes: 0),
                                timestamps: .init(firstSeenAt: time), lastSeenAt: time, permissionState: .accessible)],
            snapshots: [.init(identity: oldIdentity, path: scope.rootPath, capturedAt: time,
                              allocatedBytes: 0, fileCount: 0)]
        )
        try await store.close()
        let controller = GrowthHistoryController(openReadOnlyStore: { try GrowthHistoryLocalStore.openReadOnly(in: f.support) })
        controller.select(f.root)
        await controller.viewSavedHistory()
        guard case .currentUnavailable(.unverified) = controller.result else {
            return XCTFail("同一路径，但不同目录身份不能显示为可对比历史")
        }
        let denied = GrowthHistoryController(openReadOnlyStore: { throw GrowthHistoryLocalStore.ReadFailure.permissionDenied })
        denied.select(f.root)
        await denied.viewSavedHistory()
        XCTAssertEqual(denied.phase, .historyPermissionDenied)
        XCTAssertNil(denied.result)
    }


    @MainActor
    func testReadOnlyGrowthCancellationAndReplacementIgnoreLateResults() async throws {
        let f = try makeGrowthHistoryFixture()
        defer { try? FileManager.default.removeItem(at: f.home) }
        let other = f.home.appendingPathComponent("replacement", isDirectory: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: false)
        let started = AsyncStream<Void>.makeStream()
        let held = DispatchSemaphore(value: 0)
        let controller = GrowthHistoryController(openReadOnlyStore: {
            started.continuation.yield(())
            _ = held.wait(timeout: .now() + .seconds(5))
            return nil
        })
        controller.select(f.root)
        let old = Task { await controller.viewSavedHistory() }
        let didStart = await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                var iterator = started.stream.makeAsyncIterator()
                return await iterator.next() != nil
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(3))
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
        guard didStart else {
            started.continuation.finish()
            held.signal()
            await old.value
            return XCTFail("只读查询未开始")
        }
        XCTAssertEqual(controller.phase, .readingSaved)
        controller.cancel()
        controller.select(other)
        XCTAssertEqual(controller.phase, .selected)
        held.signal()
        await old.value
        started.continuation.finish()
        XCTAssertEqual(controller.phase, .selected)
        XCTAssertEqual(controller.selectedRootPath, other.path)
        XCTAssertNil(controller.result)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: f.support.path).isEmpty)
    }

}

extension GrowthDiffTests {
    private struct RankingMeasurement {
        let path: String
        let identity: UInt64
        let bytes: Int64?

        init(_ path: String, _ identity: UInt64, _ bytes: Int64?) {
            self.path = path
            self.identity = identity
            self.bytes = bytes
        }
    }

    private func rankingBatch(
        _ rows: [RankingMeasurement], id: Int64 = 1, root: String = "/fixture",
        threshold: Int64 = 10, volume: UUID? = nil, missingAccess: Int64 = 0, rootBytes: Int64? = nil
    ) -> ScanSnapshotBatch {
        let date = Date(timeIntervalSince1970: 1_800_000_000 + Double(id) * 7200)
        let chosenVolume = volume ?? volumeA
        let rootIdentity = FileIdentity(volumeID: 42, fileID: 1)
        let amount = rootBytes ?? (5_000 + id)
        let input = [RankingMeasurement(root, 1, amount >= threshold ? amount : nil)] + rows
        func identity(_ measurement: RankingMeasurement) -> FileIdentity {
            FileIdentity(volumeID: 42, fileID: measurement.identity)
        }
        return ScanSnapshotBatch(
            scan: Scan(id: id, rootPath: root, volumeUUID: chosenVolume, startedAt: date, finishedAt: date,
                       inaccessibleCount: missingAccess, status: .completed),
            coverage: .init(volumeUUID: chosenVolume, rootIdentity: rootIdentity, rootAllocatedBytes: amount,
                            minimumAllocatedBytes: threshold, directoryCount: input.count),
            directories: input.map { .init(path: $0.path, identity: identity($0)) },
            snapshots: input.compactMap { row in
                row.bytes.map {
                    .init(identity: identity(row), path: row.path, capturedAt: date, allocatedBytes: $0, fileCount: 1)
                }
            }
        )
    }

    @MainActor
    func testSelectedDirectoryOverviewLaterOnlyUsesWholePresenceRankingAndRequiresScope() throws {
        let big: Int64 = 8 * 1024 * 1024 * 1024
        let rows: [RankingMeasurement] = (2...61).reversed().map {
            .init("/fixture/d-\($0)", UInt64($0), 100)
        }
        let current = rankingBatch(rows + [.init("/fixture/z", 62, big)], id: 2, rootBytes: big + 6000)
        let baseline = rankingBatch([], rootBytes: 6000)
        let result = ScanSnapshotHistoryRead.comparison(current: current, baseline: baseline, actualSpan: 7200)
        for mode in [GrowthHistoryMode.fixed(.oneHour), .recent] {
            let summary = try XCTUnwrap(SelectedDirectoryOverviewController.summary(from: result, mode: mode))
            XCTAssertEqual(summary.period?.rootDeltaBytes, big)
            XCTAssertEqual(summary.laterOnly.map(\.path), ["z", "d-10", "d-11", "d-12", "d-13"].map { "/fixture/" + $0 })
            XCTAssertEqual(summary.laterOnly.map(\.allocatedBytes), [big, 100, 100, 100, 100])
            if case .measured(let matched, _) = summary.comparison { XCTAssertTrue(matched.isEmpty) }
        }
        XCTAssertEqual(SelectedDirectoryOverviewController.summary(from: result, window: .sevenDays)?.laterOnly, [])
        for invalid in [rankingBatch([], missingAccess: 1), rankingBatch([], root: "/different")] {
            let source = ScanSnapshotHistoryRead.comparison(current: current, baseline: invalid, actualSpan: 7200)
            XCTAssertEqual(SelectedDirectoryOverviewController.summary(from: source, window: .oneHour)?.laterOnly, [])
        }
    }

    @MainActor
    func testSelectedDirectoryOverviewLaterOnlyExcludesRenamesReplacementsUnknownAndZero() throws {
        let before = rankingBatch([
            .init("/fixture/same", 2, 10), .init("/fixture/old", 3, 10), .init("/fixture/both", 4, 20)
        ], threshold: 0)
        let after = rankingBatch([
            .init("/fixture/same", 5, 100), .init("/fixture/moved", 3, 100), .init("/fixture/both", 4, 120),
            .init("/fixture/no-size", 6, nil), .init("/fixture/zero", 7, 0), .init("/fixture/new", 8, 50)
        ], id: 2, threshold: 0)
        let summary = try XCTUnwrap(SelectedDirectoryOverviewController.summary(
            from: .comparison(current: after, baseline: before, actualSpan: 7200), window: .oneHour
        ))
        XCTAssertEqual(summary.laterOnly, [.init(path: "/fixture/new", allocatedBytes: 50)])
        guard case .measured(let rows, _) = summary.comparison else { return XCTFail("已有目录仍应参与比较") }
        XCTAssertEqual(rows.map(\.deltaBytes), [100])
    }

    @MainActor
    func testSelectedDirectoryOverviewLaterOnlySharesOneReadAndClearsWithWindowAndScope() async throws {
        let fixture = try makeGrowthHistoryFixture()
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        let child = fixture.root.appendingPathComponent("later", isDirectory: true)
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: false)
        let root = try XCTUnwrap((try SelectedDirectorySampler(selectedDirectoryURL: fixture.root)).historyVolumeIdentity())
        let item = try XCTUnwrap((try SelectedDirectorySampler(selectedDirectoryURL: child)).historyVolumeIdentity())
        try await Self.seedOverviewHistory(support: fixture.support, root: root, children: [item],
                                           capturedAt: Date(timeIntervalSince1970: 1_800_000_000), emptyBaseline: true)
        let reads = OSAllocatedUnfairLock(initialState: 0)
        let controller = SelectedDirectoryOverviewController { .init(
            openStore: { throw GrowthHistoryLocalStore.ReadFailure.unavailable },
            openReadOnlyStore: { try GrowthHistoryLocalStore.openReadOnly(in: fixture.support) },
            prepareCapture: { _ in
                XCTFail("出现目录榜不能触发新采集")
                return .unavailable
            },
            readHistory: { store, path, seconds in
                reads.withLock { $0 += 1 }
                return try await store.snapshotHistory(rootPath: path, windowSeconds: seconds)
            }
        ) }
        controller.select(fixture.root)
        await controller.readSaved()?.value
        XCTAssertEqual(controller.summary?.laterOnly, [.init(path: item.rootPath, allocatedBytes: 100)])
        XCTAssertEqual(controller.summary?.laterOnly.first?.allocatedBytes, 100)
        XCTAssertEqual(reads.withLock { $0 }, 1)
        let changed = try XCTUnwrap(controller.changeWindow(.sevenDays))
        XCTAssertNil(controller.summary)
        await changed.value
        XCTAssertEqual(controller.summary?.laterOnly, [])
        let back = try XCTUnwrap(controller.changeWindow(.oneHour))
        await back.value
        XCTAssertEqual(controller.summary?.laterOnly.count, 1)
        controller.select(child)
        XCTAssertNil(controller.summary)
        XCTAssertEqual(reads.withLock { $0 }, 3)
    }

    @MainActor
    func testSelectedDirectoryOverviewFilesOnlyReportsSignedChangesWithoutRanking() throws {
        let baseline = rankingBatch([], rootBytes: 4096)
        for delta in [Int64(4096), 0, -4096] {
            let current = rankingBatch([], id: 2, rootBytes: 4096 + delta)
            let summary = try XCTUnwrap(SelectedDirectoryOverviewController.summary(
                from: .comparison(current: current, baseline: baseline, actualSpan: 7200), window: .oneHour
            ))
            XCTAssertEqual(summary.comparison, .insufficient)
            let period = try XCTUnwrap(summary.period)
            XCTAssertEqual(period.rootDeltaBytes, delta)
            XCTAssertEqual(period.baselineAt, baseline.scan.finishedAt)
            XCTAssertEqual(period.actualSpan, 7200)
            XCTAssertTrue(period.isOlderThanWindow)
            for english in [true, false] {
                let value = summary.rootChangeText(isEnglish: english)
                if delta == 0 {
                    XCTAssertEqual(value, english ? "Unchanged (0 B)" : "不变（0 B）")
                } else {
                    XCTAssertTrue(value.hasPrefix(delta > 0 ? "+" : "-"))
                }
            }
        }
    }

    @MainActor
    func testSelectedDirectoryOverviewUnavailableChildrenAndBelowThresholdRootsUseProvenAmounts() throws {
        let baseline = rankingBatch([.init("/fixture/old", 2, nil)], rootBytes: 7)
        let current = rankingBatch([.init("/fixture/new", 3, nil)], id: 2, rootBytes: 9)
        let summary = try XCTUnwrap(SelectedDirectoryOverviewController.summary(
            from: .comparison(current: current, baseline: baseline, actualSpan: 7200), window: .oneHour
        ))
        XCTAssertEqual(summary.comparison, .insufficient)
        XCTAssertEqual(summary.period?.rootDeltaBytes, 2)
        XCTAssertEqual(summary.allocatedBytes, 9)
        let child = RankingMeasurement("/fixture/stable", 4, 200)
        let stable = try XCTUnwrap(SelectedDirectoryOverviewController.summary(
            from: .comparison(current: rankingBatch([child], id: 2), baseline: rankingBatch([child]), actualSpan: 7200),
            window: .oneHour
        ))
        XCTAssertEqual(stable.comparison, .measured(rows: [], unmeasured: 0))
        XCTAssertEqual(stable.period?.rootDeltaBytes, 1)
    }

    @MainActor
    func testSelectedDirectoryOverviewRejectsMissingOrConflictingRootEvenWhenChildrenMatch() throws {
        let current = rankingBatch([.init("/fixture/a", 2, 500)], id: 2)
        let valid = rankingBatch([.init("/fixture/a", 2, 100)])
        let missingRoot = ScanSnapshotBatch(scan: valid.scan, coverage: valid.coverage,
            directories: Array(valid.directories.dropFirst()), snapshots: valid.snapshots)
        let missingSize = ScanSnapshotBatch(scan: valid.scan, coverage: valid.coverage,
            directories: valid.directories, snapshots: Array(valid.snapshots.dropFirst()))
        let duplicate = ScanSnapshotBatch(scan: valid.scan, coverage: valid.coverage,
            directories: valid.directories, snapshots: valid.snapshots + valid.snapshots)
        let mismatch = ScanSnapshotBatch(scan: valid.scan, coverage: valid.coverage,
            directories: valid.directories, snapshots: rankingBatch([], rootBytes: 1234).snapshots)
        for baseline in [missingRoot, missingSize, duplicate, mismatch, rankingBatch([], volume: volumeB),
                         rankingBatch([], root: "/elsewhere"), rankingBatch([], missingAccess: 1),
                         rankingBatch([], threshold: 100)] {
            let summary = try XCTUnwrap(SelectedDirectoryOverviewController.summary(
                from: .comparison(current: current, baseline: baseline, actualSpan: 7200), window: .oneHour
            ))
            XCTAssertEqual(summary.comparison, .insufficient)
            XCTAssertNil(summary.period)
            XCTAssertEqual(summary.rootChangeText(isEnglish: false), "未知")
            XCTAssertEqual(summary.rootChangeText(isEnglish: true), "Unknown")
        }
        XCTAssertNil(SelectedDirectoryOverviewController.summary(
            from: .comparison(current: missingSize, baseline: valid, actualSpan: 7200), window: .oneHour
        ))
        for span in [Double.nan, 3600, 7201] {
            XCTAssertNil(SelectedDirectoryOverviewController.summary(
                from: .comparison(current: current, baseline: valid, actualSpan: span), window: .oneHour
            )?.period)
        }
    }

    func testSelectedDirectoryRankingOrdersVerifiedGrowthAndDoesNotAddParentOrInventChanges() {
        let baseline = rankingBatch([
            .init("/fixture/a", 2, 40), .init("/fixture/a/child", 3, 20), .init("/fixture/b", 4, 50),
            .init("/fixture/shrunk", 5, 80), .init("/fixture/replaced", 6, 40),
            .init("/fixture/threshold", 7, nil), .init("/fixture/gone", 8, 70),
            .init("/fixture/e\u{301}", 9, 20),
        ])
        let current = rankingBatch([
            .init("/fixture/a", 2, 90), .init("/fixture/a/child", 3, 45), .init("/fixture/b", 4, 100),
            .init("/fixture/shrunk", 5, 10), .init("/fixture/replaced", 12, 80),
            .init("/fixture/threshold", 7, 100), .init("/fixture/new", 10, 70),
            .init("/fixture/é", 9, 30),
        ], id: 2)
        let result: ScanSnapshotHistoryRead = .comparison(current: current, baseline: baseline, actualSpan: 7200)
        XCTAssertEqual(SelectedDirectoryGrowthRanking.from(result, window: .oneHour), .measured(rows: [
            .init(path: "/fixture/a", deltaBytes: 50),
            .init(path: "/fixture/b", deltaBytes: 50),
            .init(path: "/fixture/a/child", deltaBytes: 25),
        ], comparableCount: 4, unmeasuredCount: 6))
    }

    @MainActor
    func testDirectoryDecreasesRankFullSetByMagnitudeAndBytePathOffscreen() throws {
        let names = ["z", "é", "e\u{301}", "c", "b", "a", "largest", "same"]
        let before = names.enumerated().map { index, name in
            RankingMeasurement("/fixture/" + name, UInt64(index + 2), name == "largest" ? 100 : 80)
        }
        let after = before.reversed().map { row in
            RankingMeasurement(row.path, row.identity, row.path == "/fixture/same" ? 80 : 10)
        }
        let read = ScanSnapshotHistoryRead.comparison(
            current: rankingBatch(after, id: 2), baseline: rankingBatch(before), actualSpan: 7200
        )
        let changes = try XCTUnwrap(SelectedDirectoryGrowthRanking.changes(read, mode: .fixed(.oneHour)))
        XCTAssertEqual(changes.growth, .measured(rows: [], comparableCount: 8, unmeasuredCount: 0))
        XCTAssertEqual(changes.decreases.map(\.deltaBytes), [-90, -70, -70, -70, -70])
        XCTAssertEqual(changes.decreases.map(\.id),
                       ["largest", "a", "b", "c", "e\u{301}"].map { Data(("/fixture/" + $0).utf8) })
        XCTAssertEqual(SelectedDirectoryGrowthRanking.changes(read, mode: .recent), changes)
        XCTAssertEqual(SelectedDirectoryGrowthRanking.changes(read, mode: .fixed(.twentyFourHours)), .insufficient)
        _ = NSApplication.shared
        for english in [true, false] {
            let view = SelectedDirectoryGrowthRankingView(changes: changes, isEnglish: english)
            let host = NSHostingView(rootView: view)
            host.frame = NSRect(x: 0, y: 0, width: 480, height: 500)
            host.layoutSubtreeIfNeeded()
            XCTAssertGreaterThan(host.fittingSize.height, 0)
            XCTAssertNil(host.window)
        }
    }

    func testDirectoryDecreasesExcludeReplacementsDisappearancesAndMissingMeasurements() throws {
        let baseline = rankingBatch([
            .init("/fixture/down", 2, 80), .init("/fixture/up", 3, 40), .init("/fixture/flat", 4, 30),
            .init("/fixture/gone", 5, 500), .init("/fixture/newID", 6, 400), .init("/fixture/small", 7, 300),
            .init("/fixture/noReading", 8, 200), .init("/fixture/e\u{301}", 9, 120)
        ])
        let current = rankingBatch([
            .init("/fixture/down", 2, 10), .init("/fixture/up", 3, 60), .init("/fixture/flat", 4, 30),
            .init("/fixture/newID", 16, 10), .init("/fixture/small", 7, 9),
            .init("/fixture/noReading", 8, nil), .init("/fixture/é", 9, 10)
        ], id: 2)
        let read = ScanSnapshotHistoryRead.comparison(current: current, baseline: baseline, actualSpan: 7200)
        let changes = try XCTUnwrap(SelectedDirectoryGrowthRanking.changes(read, mode: .fixed(.oneHour)))
        XCTAssertEqual(changes.decreases, [.init(path: "/fixture/down", deltaBytes: -70)])
        XCTAssertEqual(changes.growth, .measured(rows: [.init(path: "/fixture/up", deltaBytes: 20)],
                                                 comparableCount: 3, unmeasuredCount: 6))
        let gap = rankingBatch([.init("/fixture/down", 2, 10)], id: 2, missingAccess: 1)
        XCTAssertEqual(SelectedDirectoryGrowthRanking.changes(
            .comparison(current: gap, baseline: baseline, actualSpan: 7200), mode: .fixed(.oneHour)
        ), .insufficient)
    }

    func testSelectedDirectoryRankingDistinguishesNoPositiveGrowthMissingEvidenceAndInvalidScope() {
        let baseline = rankingBatch([.init("/fixture/a", 2, 10)])
        let stable = rankingBatch([.init("/fixture/a", 2, 10)], id: 2)
        let measured: ScanSnapshotHistoryRead = .comparison(current: stable, baseline: baseline, actualSpan: 7200)
        XCTAssertEqual(SelectedDirectoryGrowthRanking.from(measured, window: .oneHour),
                       .measured(rows: [], comparableCount: 1, unmeasuredCount: 0))
        XCTAssertEqual(SelectedDirectoryGrowthRanking.from(measured, window: .twentyFourHours), .insufficientEvidence)
        XCTAssertNil(SelectedDirectoryGrowthRanking.from(
            .baselineUnavailable(current: stable, reason: .noAttemptAtCutoff), window: .oneHour
        ))
        let invalid = [
            rankingBatch([.init("/fixture/a", 2, nil)], id: 2),
            rankingBatch([.init("/fixture/a", 2, 5)], id: 2),
            rankingBatch([.init("/fixture/a", 2, 90)], id: 2, threshold: 11),
            rankingBatch([.init("/fixture/a", 2, 90)], id: 2, volume: volumeB),
            rankingBatch([.init("/other/a", 2, 90)], id: 2, root: "/other"),
            rankingBatch([.init("/fixture/a", 2, 90)], id: 2, missingAccess: 1),
        ]
        for current in invalid {
            XCTAssertEqual(SelectedDirectoryGrowthRanking.from(
                .comparison(current: current, baseline: baseline, actualSpan: 7200), window: .oneHour
            ), .insufficientEvidence)
        }
    }

    @MainActor
    func testSelectedDirectoryRankingUsesBothCaptureAndReopenHistoryEntryPoints() async throws {
        let f = try makeGrowthHistoryFixture()
        defer { try? FileManager.default.removeItem(at: f.home) }
        let child = f.root.appendingPathComponent("nested", isDirectory: true)
        let other = f.home.appendingPathComponent("other", isDirectory: true)
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: false)
        let scope = try XCTUnwrap((try SelectedDirectorySampler(selectedDirectoryURL: f.root)).historyVolumeIdentity())
        let childScope = try XCTUnwrap((try SelectedDirectorySampler(selectedDirectoryURL: child)).historyVolumeIdentity())
        let older = Date().addingTimeInterval(-7200)
        let stored = try GrowthHistoryLocalStore.open(in: f.support)

        let directoryScopes = [scope, childScope]
        _ = try await stored.saveSelectedHistory(
            rootPath: scope.rootPath, startedAt: older, finishedAt: older,
            coverage: .init(volumeUUID: scope.volumeUUID, rootIdentity: scope.rootIdentity,
                            rootAllocatedBytes: 0, minimumAllocatedBytes: 0, directoryCount: 2),
            directories: directoryScopes.map {
                .init(name: URL(fileURLWithPath: $0.rootPath).lastPathComponent, path: $0.rootPath,
                      identity: $0.rootIdentity, fileType: .directory, size: .init(logicalBytes: 0, allocatedBytes: 0),
                      timestamps: .init(firstSeenAt: older), lastSeenAt: older, permissionState: .accessible)
            },
            snapshots: directoryScopes.map {
                .init(identity: $0.rootIdentity, path: $0.rootPath, capturedAt: older, allocatedBytes: 0, fileCount: 0)
            }
        )
        try Data(repeating: 67, count: 65_536).write(to: child.appendingPathComponent("fixture.bin"))
        let capturing = GrowthHistoryController(openStore: { stored })
        capturing.select(f.root)
        await capturing.captureAndSave()
        guard case let .measured(rows, 1, 0) = capturing.directoryRanking else {
            return XCTFail("正式采集后应为已选目录计算排行")
        }
        XCTAssertEqual(rows.map(\.path), [child.path])
        XCTAssertGreaterThan(try XCTUnwrap(rows.first).deltaBytes, 0)
        try await stored.close()

        let viewer = GrowthHistoryController(
            openReadOnlyStore: { try GrowthHistoryLocalStore.openReadOnly(in: f.support) },
            prepareCapture: { _ in XCTFail("读取已有排行榜不能重新扫描"); return .unavailable }
        )
        viewer.select(f.root)
        await viewer.viewSavedHistory()
        XCTAssertEqual(viewer.directoryRanking, capturing.directoryRanking)
        viewer.window = .twentyFourHours
        XCTAssertNil(viewer.directoryRanking, "不能在新窗口保留旧排行")
        await viewer.refresh()
        XCTAssertNil(viewer.directoryRanking)
        viewer.window = .oneHour
        await viewer.refresh()
        XCTAssertEqual(viewer.directoryRanking, capturing.directoryRanking)
        viewer.select(other)
        XCTAssertNil(viewer.directoryRanking)
        await viewer.viewSavedHistory()
        XCTAssertNil(viewer.directoryRanking)
    }
}

extension GrowthDiffTests {
    @MainActor
    func testSelectedFileObservationExplicitlyLoadsNativeMetadataAndCapsDisplay() async throws {
        let fixture = try makeGrowthHistoryFixture()
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        for index in 0...100 {
            let path = fixture.root.appendingPathComponent("fixture-\(index).bin")
            try Data([UInt8(index)]).write(to: path)
        }
        let subdirectory = fixture.root.appendingPathComponent("folder", isDirectory: true)
        try FileManager.default.createDirectory(at: subdirectory, withIntermediateDirectories: false)

        let controller = SelectedDirectoryFileObservationController()
        XCTAssertNil(controller.observe())
        controller.select(fixture.root)
        XCTAssertEqual(controller.phase, .selected)
        XCTAssertNil(controller.result)
        let operation = try XCTUnwrap(controller.observe())
        await operation.value

        XCTAssertEqual(controller.phase, .completed)
        let result = try XCTUnwrap(controller.result)
        XCTAssertEqual(result.observedPathCount, 101)
        XCTAssertEqual(result.rows.count, SelectedDirectoryFileObservation.displayLimit)
        XCTAssertFalse(result.hasCoverageGap)
        XCTAssertEqual(Set(result.rows.map(\.relativePath)).count, 100)
        XCTAssertTrue(result.rows.allSatisfy {
            $0.relativePath.hasPrefix("fixture-") && $0.createdAt != nil && $0.observedAt >= ($0.createdAt ?? .distantFuture)
        })
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: fixture.support.path).isEmpty)
    }

    @MainActor
    func testSelectedFileObservationCannotPublishAfterCancelOrReplacement() async throws {
        let fixture = try makeGrowthHistoryFixture()
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        try Data([23]).write(to: fixture.root.appendingPathComponent("old.bin"))
        let seeded = SelectedDirectoryFileObservationController()
        seeded.select(fixture.root)
        let seedOperation = try XCTUnwrap(seeded.observe())
        await seedOperation.value
        let stale = try XCTUnwrap(seeded.result)
        let (started, signalStarted) = AsyncStream<Void>.makeStream()
        let (release, signalRelease) = AsyncStream<Void>.makeStream()
        let prior = fixture.root
        let controller = SelectedDirectoryFileObservationController { url in
            if url == prior {
                signalStarted.yield()
                for await _ in release { break }
                return stale
            }
            return nil
        }
        controller.select(prior)
        let oldOperation = try XCTUnwrap(controller.observe())
        var startedIterator = started.makeAsyncIterator()
        _ = await startedIterator.next()
        controller.cancel()
        XCTAssertEqual(controller.phase, .cancelled)
        XCTAssertNil(controller.result)
        let newer = fixture.home.appendingPathComponent("other", isDirectory: true)
        controller.select(newer)
        let newOperation = try XCTUnwrap(controller.observe())
        signalRelease.yield()
        signalRelease.finish()
        signalStarted.finish()
        await newOperation.value
        await oldOperation.value
        XCTAssertEqual(controller.selectedURL, newer)
        XCTAssertEqual(controller.phase, .failed)
        XCTAssertNil(controller.result)
        controller.reset()
        XCTAssertEqual(controller.phase, .idle)
        XCTAssertNil(controller.selectedURL)
    }
}


extension GrowthDiffTests {
    @MainActor
    func testSelectedFileObservationDisclosesDepthCoverageWithoutClaimingAbsence() async throws {
        let fixture = try makeGrowthHistoryFixture()
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        try Data([1]).write(to: fixture.root.appendingPathComponent("visible.bin"))
        let deeper = (0..<16).reduce(fixture.root) { directory, _ in
            directory.appendingPathComponent("nested", isDirectory: true)
        }
        try FileManager.default.createDirectory(at: deeper, withIntermediateDirectories: true)
        try Data([2]).write(to: deeper.appendingPathComponent("outside-budget.bin"))

        let controller = SelectedDirectoryFileObservationController()
        controller.select(fixture.root)
        let operation = try XCTUnwrap(controller.observe())
        await operation.value

        let result = try XCTUnwrap(controller.result)
        XCTAssertTrue(result.hasCoverageGap)
        XCTAssertEqual(result.observedPathCount, 1)
        XCTAssertEqual(result.rows.map(\.relativePath), ["visible.bin"])
    }
}

extension GrowthDiffTests {
    func testSelectedDirectoryPresenceUsesBytePathsAndIndependentDirectoryEvidence() {
        let baseline = rankingBatch([
            .init("/fixture/disappeared", 2, nil), .init("/fixture/unchanged-below-threshold", 3, 10),
            .init("/fixture/moved-before", 4, 10), .init("/fixture/same-path-new-identity", 5, 30),
            .init("/fixture/e\u{301}", 6, 30), .init("/fixture/alias-original", 7, 10),
        ])
        let current = rankingBatch([
            .init("/fixture/appeared", 8, nil), .init("/fixture/unchanged-below-threshold", 3, nil),
            .init("/fixture/moved-after", 4, 10), .init("/fixture/same-path-new-identity", 9, 30),
            .init("/fixture/é", 10, 30), .init("/fixture/alias-original", 7, 10),
            .init("/fixture/alias-extra", 7, 10),
        ], id: 2)
        let comparison: ScanSnapshotHistoryRead = .comparison(current: current, baseline: baseline, actualSpan: 7200)
        guard case let .compared(changes) = SelectedDirectoryPresenceChanges.from(comparison, window: .oneHour) else {
            return XCTFail("完整的同范围目录集合应该可比较")
        }
        XCTAssertEqual(changes.appeared.map { Data($0.path.utf8) }, ["/fixture/appeared", "/fixture/é"].map { Data($0.utf8) })
        XCTAssertEqual(changes.disappeared.map { Data($0.path.utf8) }, ["/fixture/disappeared", "/fixture/e\u{301}"].map { Data($0.utf8) })
        XCTAssertEqual(changes.uncertainPathCount, 4)
        XCTAssertEqual(changes.appeared(in: .allocated).map(\.allocatedBytes), [30, nil])
        XCTAssertEqual(changes.disappeared(in: .allocated).map(\.allocatedBytes), [30, nil])
    }

    func testSelectedDirectoryPresenceCapsDisplayAndRejectsUnverifiedScopes() {
        let baseline = rankingBatch([])
        let entries: [RankingMeasurement] = (2...71).reversed().map {
            .init("/fixture/file-\($0)", UInt64($0), nil)
        }
        let current = rankingBatch(entries, id: 2)
        let comparison: ScanSnapshotHistoryRead = .comparison(current: current, baseline: baseline, actualSpan: 7200)
        guard case let .compared(changes) = SelectedDirectoryPresenceChanges.from(comparison, window: .oneHour) else {
            return XCTFail("完整目录比较应产生有界列表")
        }
        XCTAssertEqual(changes.appearedCount, 70)
        XCTAssertEqual(changes.appeared.count, 50)
        XCTAssertEqual(changes.appeared.map(\.path), entries.map(\.path).sorted().prefix(50).map { $0 })
        XCTAssertEqual(changes.disappearedCount, 0)
        XCTAssertEqual(SelectedDirectoryPresenceChanges.from(comparison, window: .twentyFourHours), .insufficientEvidence)
        XCTAssertEqual(SelectedDirectoryPresenceChanges.from(.currentUnavailable(.overLimit(current.scan)), window: .oneHour),
                       .insufficientEvidence)
        for unverified in [
            rankingBatch(entries, id: 2, volume: volumeB),
            rankingBatch(entries, id: 2, threshold: 11),
            rankingBatch(entries, id: 2, missingAccess: 1),
            rankingBatch([.init("/fixture/duplicate", 2, nil), .init("/fixture/duplicate", 3, nil)], id: 2),
        ] {
            XCTAssertEqual(SelectedDirectoryPresenceChanges.from(
                .comparison(current: unverified, baseline: baseline, actualSpan: 7200), window: .oneHour
            ), .insufficientEvidence)
        }
    }

    @MainActor
    func testSelectedDirectoryPresenceSizeUsesWholeSetsAndSwitchesWithoutLoading() throws {
        let later: [RankingMeasurement] = (2...71).map {
            .init("/fixture/new-\($0)", UInt64($0), $0 == 71 ? 4900 : 20)
        }
        let earlier: [RankingMeasurement] = (102...171).map {
            .init("/fixture/old-\($0)", UInt64($0), $0 == 171 ? 4800 : 30)
        }
        let source: ScanSnapshotHistoryRead = .comparison(
            current: rankingBatch(later, id: 2), baseline: rankingBatch(earlier), actualSpan: 7200
        )
        guard case let .compared(value) = SelectedDirectoryPresenceChanges.from(source, window: .oneHour) else {
            return XCTFail("应保留完整可比的存在性结果")
        }
        XCTAssertEqual(value.appearedCount, 70)
        XCTAssertEqual(value.disappearedCount, 70)
        XCTAssertFalse(value.appeared.contains { $0.path == "/fixture/new-71" })
        XCTAssertFalse(value.disappeared.contains { $0.path == "/fixture/old-171" })
        let newest = value.appeared(in: .allocated)
        let oldest = value.disappeared(in: .allocated)
        XCTAssertEqual(newest.count, 50)
        XCTAssertEqual(oldest.count, 50)
        XCTAssertEqual(newest.first, .init(path: "/fixture/new-71", allocatedBytes: 4900))
        XCTAssertEqual(oldest.first, .init(path: "/fixture/old-171", allocatedBytes: 4800))
        XCTAssertEqual(Array(newest.dropFirst()), Array(value.appeared.prefix(49)))
        XCTAssertEqual(value.appeared(in: .path), value.appeared)
        XCTAssertEqual(value.disappeared(in: .path), value.disappeared)

        _ = NSApplication.shared
        for english in [true, false] {
            let page = SelectedDirectoryPresenceChangesView(changes: .compared(value), isEnglish: english, order: .allocated)
            let host = NSHostingView(rootView: page)
            host.frame = NSRect(x: 0, y: 0, width: 560, height: 800)
            host.layoutSubtreeIfNeeded()
            XCTAssertNil(host.window)
            XCTAssertGreaterThan(host.fittingSize.height, 0)
            XCTAssertEqual(page.sizeLabel(nil), english ? "Allocated: Unknown" : "已分配大小：未知")
            XCTAssertEqual(page.sizeLabel(0), english ? "Allocated: 0 B" : "已分配大小：0 字节")
        }
    }

    func testSelectedDirectoryPresenceSizeRejectsUnverifiedAmountsButKeepsPresence() throws {
        let current = rankingBatch([
            .init("/fixture/zero", 2, 0), .init("/fixture/unknown", 3, nil),
            .init("/fixture/time", 4, 40), .init("/fixture/identity", 5, 50),
            .init("/fixture/e\u{301}", 6, 100), .init("/fixture/é", 7, 100)
        ], id: 2, threshold: 0)
        let baseline = rankingBatch([.init("/fixture/old", 8, 60)], threshold: 0)
        let changed = current.snapshots.map { snapshot in
            DirectorySnapshot(
                identity: snapshot.path == "/fixture/identity" ? .init(volumeID: 42, fileID: 99) : snapshot.identity,
                path: snapshot.path, capturedAt: snapshot.path == "/fixture/time" ? snapshot.capturedAt - 1 : snapshot.capturedAt,
                allocatedBytes: snapshot.allocatedBytes, fileCount: 0
            )
        }
        for validRoot in [true, false] {
            let candidate = ScanSnapshotBatch(scan: current.scan, coverage: current.coverage,
                directories: current.directories, snapshots: validRoot ? changed : Array(changed.dropFirst()))
            let source: ScanSnapshotHistoryRead = .comparison(current: candidate, baseline: baseline, actualSpan: 7200)
            guard case let .compared(value) = SelectedDirectoryPresenceChanges.from(source, window: .oneHour) else {
                return XCTFail("计量缺失不应抹去完整目录存在性")
            }
            let rows = value.appeared(in: .allocated)
            XCTAssertEqual(rows.count, 6)
            XCTAssertEqual(value.disappeared(in: .allocated).first?.allocatedBytes, 60)
            if validRoot {
                XCTAssertEqual(rows.map(\.allocatedBytes), [100, 100, 0, nil, nil, nil])
                XCTAssertEqual(rows.map(\.id), ["e\u{301}", "é", "zero", "identity", "time", "unknown"].map {
                    Data(("/fixture/" + $0).utf8)
                })
            } else {
                XCTAssertTrue(rows.allSatisfy { $0.allocatedBytes == nil })
            }
        }
    }

    @MainActor
    func testSelectedDirectoryPresenceRunsFromCaptureAndReadOnlyHistory() async throws {
        let fixture = try makeGrowthHistoryFixture()
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        let new = fixture.root.appendingPathComponent("appeared", isDirectory: true)
        let old = fixture.root.appendingPathComponent("disappeared", isDirectory: true)
        try FileManager.default.createDirectory(at: new, withIntermediateDirectories: false)
        let scope = try XCTUnwrap((try SelectedDirectorySampler(selectedDirectoryURL: fixture.root)).historyVolumeIdentity())
        let newScope = try XCTUnwrap((try SelectedDirectorySampler(selectedDirectoryURL: new)).historyVolumeIdentity())
        let previousIdentity = FileIdentity(volumeID: scope.rootIdentity.volumeID, fileID: 9_000_000_000)
        XCTAssertNotEqual(previousIdentity, newScope.rootIdentity)
        let older = Date().addingTimeInterval(-7200)
        let stored = try GrowthHistoryLocalStore.open(in: fixture.support)
        let paths = [(fixture.root.path, scope.rootIdentity), (old.path, previousIdentity)]
        _ = try await stored.saveSelectedHistory(
            rootPath: scope.rootPath, startedAt: older, finishedAt: older,
            coverage: .init(volumeUUID: scope.volumeUUID, rootIdentity: scope.rootIdentity,
                            rootAllocatedBytes: 0, minimumAllocatedBytes: 0, directoryCount: paths.count),
            directories: paths.map { path, identity in
                .init(name: URL(fileURLWithPath: path).lastPathComponent, path: path, identity: identity,
                      fileType: .directory, size: .zero, timestamps: .init(firstSeenAt: older),
                      lastSeenAt: older, permissionState: .accessible)
            },
            snapshots: paths.map {
                .init(identity: $0.1, path: $0.0, capturedAt: older, allocatedBytes: 0, fileCount: 0)
            }
        )

        let capture = GrowthHistoryController(openStore: { stored })
        capture.select(fixture.root)
        await capture.captureAndSave()
        let expected: SelectedDirectoryPresenceChanges = .compared(.init(
            appeared: [.init(path: new.path, allocatedBytes: 0)],
            disappeared: [.init(path: old.path, allocatedBytes: 0)], uncertainPathCount: 0
        ))
        XCTAssertEqual(capture.presenceChanges, expected)
        try await stored.close()

        let viewer = GrowthHistoryController(
            openReadOnlyStore: { try GrowthHistoryLocalStore.openReadOnly(in: fixture.support) },
            prepareCapture: { _ in XCTFail("读取目录存在性变化不得重新扫描"); return .unavailable }
        )
        viewer.select(fixture.root)
        await viewer.viewSavedHistory()
        XCTAssertEqual(viewer.presenceChanges, expected)
        viewer.window = .twentyFourHours
        XCTAssertNil(viewer.presenceChanges)
        await viewer.refresh()
        XCTAssertEqual(viewer.presenceChanges, .insufficientEvidence)
        viewer.window = .oneHour
        await viewer.refresh()
        XCTAssertEqual(viewer.presenceChanges, expected)
    }
}

extension GrowthDiffTests {
    func testCreationTodayUsesLocalMidnightEvenOnShortAndLongDays() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
        // 春季跳过一小时，秋季重复一小时；两天的 23:30 都不同于滚动 24 小时。
        for (month, day, elapsedHours) in [(3, 10, 22.5), (11, 3, 24.5)] {
            let anchor = try XCTUnwrap(calendar.date(from: .init(
                year: 2024, month: month, day: day, hour: 23, minute: 30
            )))
            let midnight = -elapsedHours * 3_600
            let result = try XCTUnwrap(creationFilterObservation(
                completedAt: anchor, offsets: [midnight - 1, midnight, 0, nil, 1], calendar: calendar
            ))
            XCTAssertEqual(result.matchingCount(.today), 2)
            XCTAssertEqual(result.displayedRows(.today).map(\.relativePath), ["file-2", "file-1"])
            XCTAssertEqual(result.matchingCount(.last24Hours), month == 3 ? 3 : 1)
            XCTAssertEqual(result.unknownCreationCount, 2)
            XCTAssertTrue(result.hasCoverageGap)
        }
    }

    func testCreationThirtyRollingDaysAndTodayRankBeforeClipping() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        let anchor = try XCTUnwrap(calendar.date(from: .init(year: 2025, month: 1, day: 5, hour: 1)))
        let cutoff: TimeInterval = -30 * 86_400
        let offsets: [TimeInterval?] = Array(repeating: cutoff - 1, count: 101)
            + Array(repeating: -1, count: 101) + [-3_600, -3_601, cutoff, nil, 1]
        var sizes = Dictionary(uniqueKeysWithValues: (0...100).map {
            ($0, SizeMetrics(logicalBytes: 100, allocatedBytes: 100))
        })
        sizes[202] = .init(logicalBytes: 20, allocatedBytes: 20)
        sizes[203] = .init(logicalBytes: 30, allocatedBytes: 30)
        sizes[204] = .init(logicalBytes: 40, allocatedBytes: 40)
        let result = try XCTUnwrap(creationFilterObservation(
            completedAt: anchor, offsets: offsets, sizes: sizes, calendar: calendar
        ))
        XCTAssertEqual(result.observedPathCount, 207)
        XCTAssertEqual(result.unknownCreationCount, 2)
        XCTAssertEqual(result.matchingCount(.today), 102)
        XCTAssertEqual(result.matchingCount(.last30Days), 104)
        XCTAssertEqual(result.displayedRows(.all, order: .allocated).last?.allocatedBytes, 100)
        XCTAssertEqual(result.displayedRows(.last30Days, order: .allocated).first?.relativePath, "file-204")
        XCTAssertEqual(result.displayedRows(.today, order: .allocated).first?.relativePath, "file-202")
        for window in [SelectedDirectoryFileObservation.CreationWindow.today, .last30Days] {
            XCTAssertEqual(result.displayedRows(window).count, 100)
            XCTAssertEqual(result.displayedRows(window, order: .allocated).count, 100)
            XCTAssertTrue(result.displayedRows(window).allSatisfy { $0.createdAt == anchor.addingTimeInterval(-1) })
        }
    }

    func testCreationFilterUsesScanCompletionInclusiveBoundsAndCountsBeforeTruncation() throws {
        let completedAt = Date(timeIntervalSince1970: 1_700_000_000)
        let offsets: [TimeInterval?] = Array(repeating: -60, count: 101) + [
            0, -86_400, -86_401, -604_800, -604_801, nil, 1,
        ]
        let result = try XCTUnwrap(creationFilterObservation(completedAt: completedAt, offsets: offsets))
        XCTAssertEqual(result.finishedAt, completedAt)
        XCTAssertEqual(result.matchingCount(.all), 108)
        XCTAssertEqual(result.matchingCount(.last24Hours), 103)
        XCTAssertEqual(result.matchingCount(.last7Days), 105)
        XCTAssertEqual(result.unknownCreationCount, 2)
        XCTAssertEqual(result.displayedRows(.last24Hours).count, 100)
        XCTAssertEqual(result.displayedRows(.last7Days).count, 100)
        XCTAssertEqual(result.displayedRows(.last24Hours).first?.createdAt, completedAt)
        XCTAssertTrue(result.hasCoverageGap)
    }

    func testCreationFilterKeepsZeroWindowMatchesDistinctFromUnknownAndOlderRows() throws {
        let completedAt = Date(timeIntervalSince1970: 1_700_000_000)
        let result = try XCTUnwrap(creationFilterObservation(completedAt: completedAt, offsets: [-86_401, nil, 1]))
        XCTAssertEqual(result.matchingCount(.all), 3)
        XCTAssertEqual(result.unknownCreationCount, 2)
        XCTAssertEqual(result.matchingCount(.last24Hours), 0)
        XCTAssertTrue(result.displayedRows(.last24Hours).isEmpty)
        XCTAssertEqual(result.displayedRows(.last7Days).map(\.relativePath), ["file-0"])
        XCTAssertEqual(result.displayedRows(.all).map(\.createdAt), [completedAt.addingTimeInterval(-86_401), nil, nil])
        XCTAssertTrue(result.hasCoverageGap)
    }

    func testCreationAllocatedRankingUsesEachWholeWindowBeforeTruncation() throws {
        let anchor = Date(timeIntervalSince1970: 1_700_000_000)
        let offsets: [TimeInterval?] = Array(repeating: -1, count: 100) + [-86_400, -604_800, -604_801]
        let result = try XCTUnwrap(creationFilterObservation(completedAt: anchor, offsets: offsets, sizes: [
            99: .init(logicalBytes: 7_000_000_000, allocatedBytes: 7_000_000_000),
            100: .init(logicalBytes: 8_000_000_000, allocatedBytes: 8_000_000_000),
            101: .init(logicalBytes: 9_000_000_000, allocatedBytes: 9_000_000_000),
            102: .init(logicalBytes: 10_000_000_000, allocatedBytes: 10_000_000_000)
        ]))
        XCTAssertTrue(result.hasCoverageGap)
        for window in SelectedDirectoryFileObservation.CreationWindow.allCases {
            let count = result.matchingCount(window)
            let newest = result.displayedRows(window)
            let ranked = result.displayedRows(window, order: .allocated)
            XCTAssertEqual(newest.count, 100)
            XCTAssertFalse(newest.contains { $0.relativePath == "file-100" })
            XCTAssertEqual(ranked.count, 100)
            XCTAssertEqual(ranked.first?.relativePath, "file-\(count - 1)")
        }
        XCTAssertEqual(result.matchingCount(.last24Hours), 101)
        XCTAssertEqual(result.matchingCount(.last7Days), 102)
        XCTAssertEqual(result.observedPathCount, 103)
    }

    func testCreationAllocatedRankingDistinguishesSparseZeroUnknownAndByteTies() throws {
        let result = try XCTUnwrap(creationFilterObservation(
            completedAt: Date(timeIntervalSince1970: 1_700_000_000),
            offsets: [-1, -2, -2, -3, nil, 1, 0, 0],
            sizes: [
                0: .init(logicalBytes: 1_000_000, allocatedBytes: 0),
                4: .init(logicalBytes: 10, allocatedBytes: 10),
                5: .init(logicalBytes: -1, allocatedBytes: 1),
                6: .init(logicalBytes: 0, allocatedBytes: -1),
                7: .init(logicalBytes: 1, allocatedBytes: Int64.min)
            ], names: [1: "é", 2: "e\u{301}"]
        ))
        let ranked = Array(result.displayedRows(.all, order: .allocated))
        XCTAssertEqual(ranked.map(\.id), ["file-4", "e\u{301}", "é", "file-3", "file-5", "file-0",
                                         "file-6", "file-7"].map { Data($0.utf8) })
        XCTAssertEqual(ranked.map(\.allocatedBytes), [10, 1, 1, 1, 1, 0, nil, nil])
        XCTAssertEqual(ranked.map(\.logicalBytes), [10, 1, 1, 1, nil, 1_000_000, 0, 1])
        XCTAssertEqual(result.unknownCreationCount, 2)
        let day = result.displayedRows(.last24Hours, order: .allocated)
        XCTAssertEqual(day.count, 6)
        XCTAssertTrue(day.allSatisfy { $0.createdAt != nil })
    }

    @MainActor
    func testCreationWindowSwitchDoesNotReloadAndChangingFolderResetsState() async throws {
        let completedAt = Date(timeIntervalSince1970: 1_700_000_000)
        let first = try XCTUnwrap(creationFilterObservation(completedAt: completedAt, offsets: [0]))
        let second = try XCTUnwrap(creationFilterObservation(completedAt: completedAt, offsets: [nil]))
        let source = URL(fileURLWithPath: "/synthetic-growth-first")
        let destination = URL(fileURLWithPath: "/synthetic-growth-second")
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let controller = SelectedDirectoryFileObservationController { url in
            calls.withLock { $0 += 1 }
            return url == source ? first : second
        }
        controller.select(source)
        let initial = try XCTUnwrap(controller.observe())
        await initial.value
        XCTAssertEqual(controller.sortOrder, .newest)
        controller.sortOrder = .allocated
        for window in SelectedDirectoryFileObservation.CreationWindow.allCases {
            controller.creationWindow = window
            XCTAssertEqual(controller.result?.displayedRows(window, order: controller.sortOrder).count, 1)
        }
        XCTAssertEqual(calls.withLock { $0 }, 1)
        controller.creationWindow = .last24Hours
        XCTAssertEqual(controller.result?.matchingCount(controller.creationWindow), 1)
        XCTAssertEqual(controller.phase, .completed)
        controller.select(destination)
        XCTAssertEqual(controller.creationWindow, .all)
        XCTAssertEqual(controller.sortOrder, .newest)
        XCTAssertNil(controller.result)
        let next = try XCTUnwrap(controller.observe())
        await next.value
        XCTAssertEqual(controller.result?.unknownCreationCount, 1)
        XCTAssertEqual(controller.result?.matchingCount(.last24Hours), 0)
    }

    @MainActor
    func testCreationAllocatedOrderOffscreenLabelsAndCancellation() async throws {
        _ = NSApplication.shared
        let fixture = try XCTUnwrap(creationFilterObservation(
            completedAt: Date(timeIntervalSince1970: 1_700_000_000), offsets: [-1, nil],
            sizes: [0: .init(logicalBytes: -1, allocatedBytes: 0)]
        ))
        for english in [true, false] {
            let controller = SelectedDirectoryFileObservationController { _ in fixture }
            controller.select(URL(fileURLWithPath: "/synthetic-growth", isDirectory: true))
            await controller.observe()?.value
            controller.sortOrder = .allocated
            controller.creationWindow = .last7Days
            let view = SelectedDirectoryFileObservationView(isEnglish: english, controller: controller)
            let host = NSHostingView(rootView: view)
            host.frame = NSRect(x: 0, y: 0, width: 540, height: 600)
            for window in [SelectedDirectoryFileObservation.CreationWindow.last7Days, .today, .last30Days] {
                controller.creationWindow = window
                host.layoutSubtreeIfNeeded()
                XCTAssertNil(host.window)
                XCTAssertGreaterThan(host.fittingSize.height, 0)
            }
            XCTAssertEqual(view.sizeLabel(nil), english ? "Unknown" : "未知")
            XCTAssertEqual(view.sizeLabel(0), 0.formatted(.number) + (english ? " B" : " 字节"))
            let pending = try XCTUnwrap(controller.observe())
            controller.sortOrder = .allocated
            controller.creationWindow = .last24Hours
            controller.cancel()
            await pending.value
            XCTAssertNil(controller.result)
            XCTAssertEqual(controller.phase, .cancelled)
            XCTAssertEqual(controller.sortOrder, .newest)
            XCTAssertEqual(controller.creationWindow, .all)
        }
    }

    private func creationFilterObservation(
        completedAt: Date, offsets: [TimeInterval?], sizes: [Int: SizeMetrics] = [:], names: [Int: String] = [:],
        calendar: Calendar = .current
    ) -> SelectedDirectoryFileObservation? {
        let root = "/synthetic-growth"
        let entries = offsets.enumerated().map { index, offset in
            let name = names[index] ?? "file-\(index)"
            let node = FileNode(
                name: name, path: "\(root)/\(name)", identity: .init(volumeID: 1, fileID: UInt64(index + 2)),
                fileType: .regularFile, size: sizes[index] ?? .init(logicalBytes: 1, allocatedBytes: 1),
                timestamps: .init(createdAt: offset.map { completedAt.addingTimeInterval($0) }, firstSeenAt: completedAt),
                lastSeenAt: completedAt, permissionState: .accessible
            )
            return ScannedEntry(node: node, linkCount: 1, isDuplicateHardLink: false,
                                datalessState: .local, cloneStatus: .unknown)
        }
        let scan = ScanResult(
            scanID: nil, rootPath: root, rootVolumeID: 1, status: .completed,
            coverageScope: .depthTruncated, coverageReasons: [],
            startedAt: completedAt.addingTimeInterval(-2), finishedAt: completedAt,
            entries: entries, snapshots: [], gaps: [], totalLogicalBytes: Int64(entries.count),
            deduplicatedAllocatedBytes: Int64(entries.count), estimatedReclaimableBytes: nil,
            knownReclaimableBytes: 0, hasUnknownReclaimableItems: true, inaccessibleCount: 0,
            datalessFileCount: 0, datalessSkippedCount: 0, datalessUnknownCount: 0,
            volumeBoundaryCount: 0, symlinkSkippedCount: 0, zeroByteFileCount: 0, hardLinkDuplicateCount: 0
        )
        return SelectedDirectoryFileObservation(scan: scan, calendar: calendar)
    }
}


extension GrowthDiffTests {
    @MainActor
    func testHistoryLoadedButCurrentSnapshotEvidenceIsIncompleteOrUnverified() throws {
        let current = rankingBatch([.init("/fixture/a", 2, 10)], id: 2)
        let unavailable: [(ScanSnapshotBatchRead, String, String)] = [
            (.noScan, "没有可用的当前快照", "No current snapshot"),
            (.unverified(current.scan), "证据无法核验", "could not be verified"),
            (.incomplete(current.scan), "覆盖不完整", "incomplete coverage"),
            (.overLimit(current.scan), "超过读取上限", "exceeds the read limit")
        ]
        for (input, chinese, english) in unavailable {
            let zh = try XCTUnwrap(GrowthHistoryUnavailableNotice(result: .currentUnavailable(input), isEnglish: false).message)
            let en = try XCTUnwrap(GrowthHistoryUnavailableNotice(result: .currentUnavailable(input), isEnglish: true).message)
            XCTAssertTrue(zh.contains(chinese))
            XCTAssertTrue(en.contains(english))
            XCTAssertFalse(zh.contains("退出") || en.contains("reopen"))
        }
    }

    @MainActor
    func testHistoryBaselineNoticeExplainsExistingReasonAndDoesNotLabelComparableOrLoading() throws {
        let current = rankingBatch([.init("/fixture/a", 2, 10)], id: 2)
        let baseline = rankingBatch([.init("/fixture/a", 2, 10)])
        let unavailable: [(ScanSnapshotBaselineUnavailable, String)] = [
            (.noAttemptAtCutoff, "shorter window"),
            (.noVerifiedComparableScope, "same folder and volume"),
            (.retentionOrCoverageLost, "lacks records or complete coverage"),
            (.priorAttemptLimit, "verification limit"),
            (.proofAttemptLimit, "verification limit"),
            (.batchMemberLimit, "verification limit")
        ]
        for (reason, phrase) in unavailable {
            let result = ScanSnapshotHistoryRead.baselineUnavailable(current: current, reason: reason)
            let message = try XCTUnwrap(GrowthHistoryUnavailableNotice(result: result, isEnglish: true).message)
            XCTAssertTrue(message.contains(phrase))
            XCTAssertFalse(message.contains("reopen"))
        }
        let compared = ScanSnapshotHistoryRead.comparison(current: current, baseline: baseline, actualSpan: 3600)
        XCTAssertNil(GrowthHistoryUnavailableNotice(result: compared, isEnglish: true).message)
        XCTAssertNil(GrowthHistoryUnavailableNotice(result: nil, isEnglish: false).message)
    }

    @MainActor
    func testHistoryUnavailableNoticeMountsInInvisibleNonKeyWindow() {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 620, height: 330),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let current = rankingBatch([], id: 2)
        let notice = GrowthHistoryUnavailableNotice(
            result: .currentUnavailable(.incomplete(current.scan)), isEnglish: false
        )
        let hosted = NSHostingView(rootView: notice)
        window.contentView = hosted
        window.layoutIfNeeded()
        XCTAssertTrue(hosted.window === window)
        XCTAssertTrue(notice.message?.contains("覆盖不完整") == true)
        XCTAssertFalse(window.isVisible || window.isKeyWindow)
    }
}

extension GrowthDiffTests {
    @MainActor
    private func writeRecentSample(
        _ store: StorageActor, scope: SelectedDirectoryVolumeIdentity, at date: Date, bytes: Int64,
        volume: UUID? = nil, minimum: Int64 = 0
    ) async throws {
        let root = scope.rootPath
        let child = FileIdentity(volumeID: scope.rootIdentity.volumeID, fileID: scope.rootIdentity.fileID ^ 0x100000)
        let entries = [(root, scope.rootIdentity), (root + "/nested", child)]
        _ = try await store.saveSelectedHistory(
            rootPath: root, startedAt: date, finishedAt: date,
            coverage: .init(volumeUUID: volume ?? scope.volumeUUID, rootIdentity: scope.rootIdentity,
                            rootAllocatedBytes: bytes, minimumAllocatedBytes: minimum, directoryCount: entries.count),
            directories: entries.map { path, identity in
                .init(name: URL(fileURLWithPath: path).lastPathComponent, path: path, identity: identity,
                      fileType: .directory, size: .init(logicalBytes: bytes, allocatedBytes: bytes),
                      timestamps: .init(firstSeenAt: date), lastSeenAt: date, permissionState: .accessible)
            },
            snapshots: entries.map {
                .init(identity: $0.1, path: $0.0, capturedAt: date, allocatedBytes: bytes, fileCount: 1)
            }
        )
    }

    @MainActor
    func testRecentComparableUsesSavedSQLiteAndPreservesFixedWindow() async throws {
        for delta in [Int64(-100), 0, 100] {
            let f = try makeGrowthHistoryFixture()
            defer { try? FileManager.default.removeItem(at: f.home) }
            let scope = try XCTUnwrap((try SelectedDirectorySampler(selectedDirectoryURL: f.root)).historyVolumeIdentity())
            let writer = try GrowthHistoryLocalStore.open(in: f.support)
            let now = Date(timeIntervalSince1970: 1_800_000_000)
            try await writeRecentSample(writer, scope: scope, at: now - 7200, bytes: 20)
            try await writeRecentSample(writer, scope: scope, at: now - 20, bytes: 200)
            try await writeRecentSample(writer, scope: scope, at: now - 15, bytes: 35, volume: UUID())
            try await writeRecentSample(writer, scope: scope, at: now - 10, bytes: 55, minimum: 3)
            try await writer.recordSelectedHistoryFailure(rootPath: scope.rootPath, volumeUUID: scope.volumeUUID,
                                                          startedAt: now - 5, finishedAt: now - 5)
            try await writeRecentSample(writer, scope: scope, at: now - 0.5, bytes: 75)
            try await writeRecentSample(writer, scope: scope, at: now, bytes: 200 + delta)
            try await writer.close()
            let viewer = GrowthHistoryController(
                openStore: { XCTFail("不能打开写库"); throw CocoaError(.fileWriteNoPermission) },
                openReadOnlyStore: { try GrowthHistoryLocalStore.openReadOnly(in: f.support) },
                prepareCapture: { _ in XCTFail("切换比较模式不能重新采集"); return .unavailable }
            )
            viewer.select(f.root)
            await viewer.viewSavedHistory()
            XCTAssertEqual(viewer.mode, .fixed(.oneHour))
            guard case .comparison(_, _, 7200) = viewer.result else { return XCTFail("默认窗口应比较两小时前") }
            viewer.recent = true
            XCTAssertNil(viewer.result)
            await viewer.refresh()
            guard case let .comparison(current, baseline, 20) = viewer.result,
                  case let .measured(rows, 1, 0) = viewer.directoryRanking,
                  case let .compared(changes) = viewer.presenceChanges else { return XCTFail("应选可比较的 20 秒快照") }
            XCTAssertEqual(current.scan.finishedAt, now)
            XCTAssertEqual(baseline.scan.finishedAt, now - 20)
            XCTAssertEqual(current.coverage.rootAllocatedBytes - baseline.coverage.rootAllocatedBytes, delta)
            XCTAssertEqual(rows.map(\.deltaBytes), delta > 0 ? [delta] : [])
            XCTAssertEqual(viewer.directoryChanges?.decreases.map(\.deltaBytes), delta < 0 ? [delta] : [])
            XCTAssertEqual(changes.appearedCount + changes.disappearedCount + changes.uncertainPathCount, 0)
            viewer.recent = false
            XCTAssertNil(viewer.presenceChanges)
            XCTAssertNil(viewer.directoryChanges)
            await viewer.refresh()
            XCTAssertEqual(viewer.directoryChanges?.decreases, [])
            guard case .comparison(_, _, 7200) = viewer.result else { return XCTFail("切回应恢复 1 小时") }
        }
    }

    @MainActor
    func testRecentComparableMinimumCutoffMissingAndBudgetDoNotImplyZero() async throws {
        let f = try makeGrowthHistoryFixture()
        defer { try? FileManager.default.removeItem(at: f.home) }
        let scope = try XCTUnwrap((try SelectedDirectorySampler(selectedDirectoryURL: f.root)).historyVolumeIdentity())
        let writer = try GrowthHistoryLocalStore.open(in: f.support)
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        for offset in [0.0, 0.5] {
            try await writeRecentSample(writer, scope: scope, at: start + offset, bytes: 10)
            let result = try await writer.snapshotHistory(rootPath: scope.rootPath, windowSeconds: 1)
            guard case .baselineUnavailable(_, .noAttemptAtCutoff) = result else { return XCTFail("不足 1 秒") }
            for english in [false, true] {
                let notice = GrowthHistoryUnavailableNotice(result: result, isEnglish: english, recent: true)
                XCTAssertTrue(try XCTUnwrap(notice.message).contains(english ? "1 second" : "1 秒"))
            }
        }
        try await writeRecentSample(writer, scope: scope, at: start + 1, bytes: 15)
        let allowed = try await writer.snapshotHistory(rootPath: scope.rootPath, windowSeconds: 1)
        guard case .comparison(_, _, 1) = allowed else { return XCTFail("刚好 1 秒应纳入") }
        let limited = try await writer.snapshotHistory(rootPath: scope.rootPath, windowSeconds: 1, priorAttemptLimit: 1)
        guard case .baselineUnavailable(_, .priorAttemptLimit) = limited else { return XCTFail("不能猜测超预算基线") }
        try await writer.recordSelectedHistoryFailure(rootPath: scope.rootPath, volumeUUID: scope.volumeUUID,
                                                      startedAt: start + 10, finishedAt: start + 10)
        let failed = try await writer.snapshotHistory(rootPath: scope.rootPath, windowSeconds: 1)
        guard case .currentUnavailable = failed else { return XCTFail("失败不能回退") }
        try await writer.close()
    }

    @MainActor
    func testRecentComparableLateReadDoesNotReplaceNewWindowOrSelection() async throws {
        let f = try makeGrowthHistoryFixture()
        defer { try? FileManager.default.removeItem(at: f.home) }
        let scope = try XCTUnwrap((try SelectedDirectorySampler(selectedDirectoryURL: f.root)).historyVolumeIdentity())
        let writer = try GrowthHistoryLocalStore.open(in: f.support)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        try await writeRecentSample(writer, scope: scope, at: now - 20, bytes: 7)
        try await writeRecentSample(writer, scope: scope, at: now, bytes: 8)
        try await writer.close()
        for leave in [false, true] {
            let hold = HistoryTestHold("最近可比读取已开始")
            let viewer = GrowthHistoryController(
                openReadOnlyStore: { try GrowthHistoryLocalStore.openReadOnly(in: f.support) },
                readHistory: { store, root, seconds in
                    let read = try await store.snapshotHistory(rootPath: root, windowSeconds: seconds)
                    if seconds == 1 { try await Task.detached { try hold.hold() }.value }
                    return read
                }
            )
            viewer.select(f.root)
            await viewer.viewSavedHistory()
            viewer.recent = true
            let late = Task { await viewer.refresh() }
            let started = await XCTWaiter.fulfillment(of: [hold.reached], timeout: 3)
            XCTAssertEqual(started, .completed)
            if leave {
                viewer.leaveHistory()
                viewer.select(f.support)
            } else {
                viewer.recent = false
                await viewer.refresh()
            }
            hold.release()
            await late.value
            if leave {
                XCTAssertNil(viewer.result)
                XCTAssertEqual(viewer.selectedRootPath, f.support.path)
            } else {
                guard case .baselineUnavailable(_, .noAttemptAtCutoff) = viewer.result else { return XCTFail("晚到结果覆盖了新窗口") }
            }
        }
    }

    @MainActor
    func testRecentComparablePickerOffscreenAndPreciseBilingualSpan() {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 150),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        for english in [false, true] {
            let history = GrowthHistoryController()
            history.recent = true
            let picker = GrowthHistoryModePicker(history: history, title: "window", isEnglish: english)
            let hosted = NSHostingView(rootView: picker)
            window.contentView = hosted
            window.layoutIfNeeded()
            XCTAssertTrue(hosted.window === window)
            XCTAssertFalse(window.isVisible || window.isKeyWindow)
            XCTAssertEqual(GrowthHistoryModePicker.spanText(20.125, isEnglish: english), english ? "20.125 s" : "20.125 秒")
        }
    }
}

extension GrowthDiffTests {
    func testRecentComparableRejectsMissingOrInconsistentRootEvidence() {
        let good = rankingBatch([], rootBytes: 125)
        XCTAssertTrue(SelectedDirectoryGrowthRanking.verifiedRoot(good))
        XCTAssertTrue(SelectedDirectoryGrowthRanking.verifiedRoot(rankingBatch([], rootBytes: 8)))
        for wrong in [[], good.snapshots + good.snapshots, rankingBatch([], rootBytes: 130).snapshots] {
            let batch = ScanSnapshotBatch(scan: good.scan, coverage: good.coverage,
                                          directories: good.directories, snapshots: wrong)
            XCTAssertFalse(SelectedDirectoryGrowthRanking.verifiedRoot(batch))
        }
        XCTAssertFalse(SelectedDirectoryGrowthRanking.verifiedRoot(rankingBatch([], missingAccess: 1)))
    }
}

extension GrowthDiffTests {
    @MainActor
    private func waitForMonitorHistory(_ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(12)
        while !predicate(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(40)) }
        guard predicate() else { throw CocoaError(.fileReadUnknown) }
    }

    /// 夹具写两次历史，当前基线由正式采集器读取。持有返回值不会保留写连接。
    @MainActor
    private func startHistoricalMonitor(
        root: URL, support: URL, gate: GrowthHistoryCommitGate, samples: OSAllocatedUnfairLock<Int>,
        laterFolders: [(String, Int)] = []
    ) async throws -> (SelectedDirectoryMonitor, Date) {
        let path = root.appendingPathComponent("Projects")
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false)
        let then = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970) - 7200)
        try await Self.seedOverviewHistory(
            support: support, root: XCTUnwrap(try SelectedDirectorySampler(selectedDirectoryURL: root).historyVolumeIdentity()),
            children: [XCTUnwrap(try SelectedDirectorySampler(selectedDirectoryURL: path).historyVolumeIdentity())],
            capturedAt: then, baselineSpan: 86_400
        )
        try Data(repeating: 0x62, count: 2 << 20).write(to: path.appendingPathComponent("content"))
        for (name, mib) in laterFolders {
            let folder = root.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            try Data(repeating: 0x35, count: mib << 20).write(to: folder.appendingPathComponent("payload"))
        }
        let monitor = SelectedDirectoryMonitor(support: support, gate: gate) { capture, scope in
            samples.withLock { $0 += 1 }
            return await capture.prepare(expectedScope: scope)
        }
        await monitor.select(root)
        XCTAssertFalse(monitor.canReadHistory)
        monitor.start()
        try await waitForMonitorHistory { monitor.canReadHistory }
        return (monitor, then)
    }

    @MainActor
    func testMonitorSavedIntervalsThroughOffscreenControlsAndLiveUpdate() async throws {
        _ = NSApplication.shared
        let f = try makeGrowthHistoryFixture()
        defer { try? FileManager.default.removeItem(at: f.home) }
        let gate = GrowthHistoryCommitGate()
        let samples = OSAllocatedUnfairLock(initialState: 0)
        let (monitor, then) = try await startHistoricalMonitor(
            root: f.root, support: f.support, gate: gate, samples: samples,
            laterFolders: [("Archive", 1), ("Bravo", 8)]
        )
        defer { monitor.stop() }
        let original = try XCTUnwrap(monitor.latest)
        let end = try XCTUnwrap(original.scan.finishedAt)
        let database = GrowthHistoryLocalStore.databaseURL(in: f.support)
        let originalFiles = try FileManager.default.contentsOfDirectory(atPath: database.deletingLastPathComponent().path)
        let bytes = try Data(contentsOf: database)
        let stamp = try database.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        let history = MonitorHistory()
        let token = try XCTUnwrap(gate.acquire())
        XCTAssertNil(history.request(.oneHour, on: monitor))
        XCTAssertTrue(gate.isInFlight)
        gate.release(token)

        for english in [false, true] {
            let host = NSHostingView(rootView: SelectedDirectoryMonitorView(monitor: monitor, english: english, history: history)
                .environment(\.colorScheme, .light).background(Color.white))
            let frame = NSRect(x: 0, y: 0, width: 970, height: 1200)
            let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.contentView = nil; window.close() }
            window.contentView = host
            host.frame = frame
            host.layoutSubtreeIfNeeded()
            XCTAssertFalse(history.expanded)
            let opened = try XCTUnwrap(history.request(.oneHour, on: monitor))
            await opened.value
            guard case let .ready(first) = history.state(on: monitor) else { return XCTFail("缺少一小时对比") }
            XCTAssertEqual(first.period.baselineAt, then)
            XCTAssertEqual(first.end, end)
            XCTAssertEqual(first.period.actualSpan, end.timeIntervalSince(then))
            XCTAssertTrue(first.period.isOlderThanWindow)
            XCTAssertEqual(first.period.rootDeltaBytes, original.coverage.rootAllocatedBytes - 8192)
            XCTAssertEqual(first.branches?.growing.map(\.name), ["Projects"])
            XCTAssertEqual(first.branches?.growing.first?.net, (2 << 20) - 100)
            let rows = try XCTUnwrap(first.laterOnly)
            XCTAssertEqual(rows.map(\.path), ["Bravo", "Archive"].map { f.root.appendingPathComponent($0).path })
            XCTAssertEqual(rows.map(\.allocatedBytes), [8 << 20, 1 << 20])

            let options = ["1h", "24h", "7d", "30d"]
            try await waitForMonitorHistory {
                host.layoutSubtreeIfNeeded()
                return selectedSegmentIndex(in: host, groupLabels: options) == 0
            }
            let text = try renderedOffscreenRouteText(host, englishFirst: english)
            XCTAssertTrue(text.contains(english ? "historicalnetchange" : "历史净变化"), text)
            XCTAssertTrue(text.contains("projects"), text)
            XCTAssertTrue(text.contains(english ? "latersnapshotonly" : "仅后次快照可见"), text)
            let names = english ? text : try renderedOffscreenRouteText(host, englishFirst: true)
            XCTAssertTrue(names.contains("bravo") && names.contains("archive"), names)
            for bytes in [Int64(8 << 20), Int64(1 << 20)] {
                let amount = Self.renderedRouteToken(GrowthDiffViewModel.formatBytes(bytes))
                XCTAssertTrue(names.contains(amount), names)
            }
            XCTAssertTrue(selectSegment(in: host, groupLabels: options, targetLabel: "24h", requireAction: true))
            try await waitForMonitorHistory {
                if case .ready = history.state(on: monitor) { return history.window == .twentyFourHours }
                return false
            }
            guard case let .ready(second) = history.state(on: monitor) else { return XCTFail("缺少一天对比") }
            XCTAssertEqual(second.period.baselineAt, then.addingTimeInterval(-86_400))
            XCTAssertEqual(second.laterOnly, rows)
            XCTAssertEqual(second.period.rootDeltaBytes, original.coverage.rootAllocatedBytes - 4096)
            XCTAssertFalse(second.period.isOlderThanWindow)
            for choice in [GrowthTimeWindow.sevenDays, .thirtyDays] {
                host.layoutSubtreeIfNeeded()
                XCTAssertTrue(selectSegment(in: host, groupLabels: options, targetLabel: choice.shortLabel, requireAction: true))
                try await waitForMonitorHistory {
                    if case .unavailable = history.state(on: monitor) { return history.window == choice }
                    return false
                }
            }
            XCTAssertFalse(window.isVisible || window.isKeyWindow)
            history.close()
        }
        XCTAssertEqual(samples.withLock { $0 }, 1)
        XCTAssertEqual(try Data(contentsOf: database), bytes)
        XCTAssertEqual(try database.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate, stamp)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: database.deletingLastPathComponent().path).sorted(),
                       originalFiles.sorted())
        XCTAssertNil(monitor.comparison)
        XCTAssertNil(monitor.interruptionGap)
        let active = MonitorHistory()
        await active.request(.oneHour, on: monitor)?.value
        guard case .ready = active.state(on: monitor) else { return XCTFail("未显示历史") }
        try Data(repeating: 0x53, count: 4 << 20).write(to: f.root.appendingPathComponent("Projects/live"))
        try await waitForMonitorHistory { monitor.latest?.scan.id != original.scan.id && monitor.canReadHistory }
        guard case .stale = active.state(on: monitor) else { return XCTFail("新快照应清空旧结果") }
        let live = try XCTUnwrap(monitor.latest)
        XCTAssertGreaterThan(live.coverage.rootAllocatedBytes, original.coverage.rootAllocatedBytes)
        XCTAssertNotNil(monitor.comparison)
        await active.request(.oneHour, on: monitor)?.value
        guard case let .ready(updated) = active.state(on: monitor) else { return XCTFail("手动刷新无结果") }
        XCTAssertEqual(updated.end, live.scan.finishedAt)
        print("monitor-history: first=\(end.timeIntervalSince(then)), day=\(end.timeIntervalSince(then) + 86400), live=\(live.coverage.rootAllocatedBytes)")
    }

    @MainActor
    func testMonitorSavedRejectsLateWindowLeaveSubscriptionStopAndReplacedRoot() async throws {
        let f = try makeGrowthHistoryFixture()
        defer { try? FileManager.default.removeItem(at: f.home) }
        let (monitor, _) = try await startHistoricalMonitor(
            root: f.root, support: f.support, gate: GrowthHistoryCommitGate(), samples: .init(initialState: 0)
        )
        defer { monitor.stop() }
        enum Action: CaseIterable { case window, leave, loss, stop, replace }
        for action in Action.allCases {
            let hold = HistoryTestHold(String(describing: action))
            let history = MonitorHistory { store, root, seconds in
                let read = try await store.snapshotHistory(rootPath: root, windowSeconds: seconds)
                if seconds == 3600 { try await Task.detached { try hold.hold() }.value }
                return read
            }
            let late = try XCTUnwrap(history.request(.oneHour, on: monitor))
            defer { hold.release() }
            let result = await XCTWaiter.fulfillment(of: [hold.reached], timeout: 3)
            guard result == .completed else { return XCTFail("待测查询未读取快照") }
            switch action {
            case .window: await history.request(.twentyFourHours, on: monitor)?.value
            case .leave: history.close()
            case .loss: monitor.receive(.historyLost(.nativeOverflow))
            case .replace:
                let kept = f.home.appendingPathComponent("old")
                try FileManager.default.moveItem(at: f.root, to: kept)
                try FileManager.default.createDirectory(at: f.root, withIntermediateDirectories: false)
                hold.release()
                await late.value
                if case .ready = history.state(on: monitor) { XCTFail("同路径替换后仍然回填") }
                return
            case .stop:
                monitor.stop()
                await monitor.select(f.root)
                monitor.start()
                try await waitForMonitorHistory { monitor.canReadHistory }
            }
            hold.release()
            await late.value
            switch (action, history.state(on: monitor)) {
            case (.window, .ready(let report)): XCTAssertFalse(report.period.isOlderThanWindow)
            case (.leave, .closed), (.loss, .stale), (.stop, .stale): break
            default: XCTFail("晚到结果污染了界面：\(action)")
            }
        }
    }
}

extension GrowthDiffTests {
    @MainActor
    func testMonitorSavedDoesNotUseADifferentLatestRecordOrShorterWindow() async throws {
        let f = try makeGrowthHistoryFixture()
        defer { try? FileManager.default.removeItem(at: f.home) }
        let (monitor, _) = try await startHistoricalMonitor(
            root: f.root, support: f.support, gate: GrowthHistoryCommitGate(), samples: .init(initialState: 0)
        )
        defer { monitor.stop() }
        // 即使底层返回真实可比的两小时结果，也不能冒充七天。
        let tooShort = MonitorHistory { store, path, _ in
            try await store.snapshotHistory(rootPath: path, windowSeconds: 3600)
        }
        await tooShort.request(.sevenDays, on: monitor)?.value
        guard case .unavailable = tooShort.state(on: monitor) else { return XCTFail("短窗口不应替代七天") }
        let current = try XCTUnwrap(monitor.latest)
        let end = try XCTUnwrap(current.scan.finishedAt)
        let root = try XCTUnwrap(try SelectedDirectorySampler(selectedDirectoryURL: f.root).historyVolumeIdentity())
        try await Self.seedOverviewHistory(support: f.support, root: root, children: [],
                                           capturedAt: end.addingTimeInterval(8000))
        let history = MonitorHistory()
        await history.request(.oneHour, on: monitor)?.value
        guard case .unavailable = history.state(on: monitor) else { return XCTFail("外部写入不能覆盖守护终点") }
        XCTAssertEqual(monitor.latest?.scan.id, current.scan.id)
        XCTAssertNil(monitor.comparison)
    }
}

extension GrowthDiffTests {
    @MainActor
    func testMonitorSavedLaterOnlyRejectsCoverageGapsMovesAndReplacements() throws {
        let before = rankingBatch([.init("/fixture/old", 2, 44), .init("/fixture/same", 3, 50)])
        let rows: [RankingMeasurement] = [
            .init("/fixture/moved", 2, 44), .init("/fixture/same", 4, 90),
            .init("/fixture/small", 5, nil), .init("/fixture/big", 6, 101)
        ]
        func changes(_ missing: Int64) -> ScanSnapshotHistoryRead {
            .comparison(current: rankingBatch(rows, id: 2, missingAccess: missing), baseline: before, actualSpan: 7200)
        }
        let valid = try XCTUnwrap(MonitorHistory.Report.laterRows(from: changes(0), window: .oneHour))
        XCTAssertEqual(valid.map(\.path), ["/fixture/big", "/fixture/small"])
        XCTAssertEqual(valid.map(\.allocatedBytes), [101, nil])
        XCTAssertNil(MonitorHistory.Report.laterRows(from: changes(1), window: .oneHour))
        XCTAssertNil(MonitorHistory.Report.laterRows(from: changes(0), window: .twentyFourHours))

        // 无任何同身份可比目录时，不能丢掉单端占用；先按占用排序再截取。
        let many: [RankingMeasurement] = (1...6).map {
            .init("/fixture/d\($0)", UInt64($0 + 10), Int64($0 * 100))
        }
        let only = ScanSnapshotHistoryRead.comparison(
            current: rankingBatch(many, id: 2), baseline: rankingBatch([]), actualSpan: 7200
        )
        XCTAssertNil(MonitorGrowthBranches(only))
        let top = try XCTUnwrap(MonitorHistory.Report.laterRows(from: only, window: .oneHour))
        XCTAssertEqual(top.map(\.allocatedBytes), [600, 500, 400, 300, 200])
    }
}
