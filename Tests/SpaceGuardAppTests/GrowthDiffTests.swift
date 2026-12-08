import Foundation
import SpaceGuardCore
import SpaceGuardScanner
import SpaceGuardStorage
import XCTest
@testable import SpaceGuardApp

/// 历史目录快照 Diff、近期新增三时间口径与只读总览仪表盘单元测试。
final class GrowthDiffTests: XCTestCase {
    private let volumeA = UUID(uuidString: "11111111-1111-1111-1111-111111111111") ?? UUID()
    private let volumeB = UUID(uuidString: "22222222-2222-2222-2222-222222222222") ?? UUID()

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
}
