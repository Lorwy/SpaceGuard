import AppKit
import SpaceGuardCore
import SpaceGuardDedupe
import SwiftUI
import XCTest
@testable import SpaceGuardApp

@MainActor
final class DuplicatesFlowTests: XCTestCase {
    func testRealDuplicatesViewCanMountToAnInvisibleWindow() async throws {
        _ = NSApplication.shared
        let bounds = NSRect(x: 0, y: 0, width: 1100, height: 820)
        let window = NSWindow(contentRect: bounds, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }

        let model = DuplicatesViewModel(report: sampleReport(), homeDirectory: "/VirtualDedupeWindow68")
        let component = DuplicatesView(viewModel: model)
        let hosted = NSHostingView(rootView: component)
        window.contentView = hosted
        window.layoutIfNeeded()
        hosted.layoutSubtreeIfNeeded()

        XCTAssertTrue(hosted.window === window)
        XCTAssertGreaterThan(hosted.bounds.width, 0)
        XCTAssertGreaterThan(hosted.bounds.height, 0)
        XCTAssertEqual(model.duplicateGroupCount, 2)
        XCTAssertEqual(component.legacyCoverageNotice, "旧报告未提供完整范围证据。")
        XCTAssertTrue(component.showsFullReportControls)
        XCTAssertEqual(model.selectedRemovalClusterCount, 0)
        XCTAssertFalse(window.isVisible, "测试窗口不得出现在用户桌面")
        XCTAssertFalse(window.isKeyWindow)
        // 这里只验证真实视图落到进程内 AppKit 窗口，不把隐藏窗口的模型状态当作点击。
    }

    func testNonemptyLegacyReportDisclosesUnverifiedCoverageWithoutChangingRetention() throws {
        let report = sampleReport()
        let model = DuplicatesViewModel(report: report, homeDirectory: "/VirtualDedupeCoverage")
        let chinese = DuplicatesView(viewModel: model, isEnglish: false)
        let english = DuplicatesView(viewModel: model, isEnglish: true)
        XCTAssertEqual(chinese.legacyCoverageNotice, "旧报告未提供完整范围证据。")
        XCTAssertEqual(english.legacyCoverageNotice, "This legacy report does not establish complete coverage.")
        XCTAssertTrue(chinese.showsFullReportControls)
        XCTAssertEqual(model.groups, report.groups)
        let group = try XCTUnwrap(model.groups.first)
        let copy = try XCTUnwrap(group.clusters.last)
        XCTAssertTrue(model.canSelectForRemoval(clusterID: copy.identity, in: group.id))
        XCTAssertEqual(model.selectedRemovalClusterCount, 0)

        model.applyBatchOutcome(.complete(report))
        XCTAssertNil(chinese.legacyCoverageNotice)
        XCTAssertNil(english.legacyCoverageNotice)
        XCTAssertTrue(chinese.showsFullReportControls)
        XCTAssertEqual(model.groups, report.groups)

        model.applyBatchOutcome(.cancelled)
        XCTAssertNil(english.legacyCoverageNotice)
        XCTAssertFalse(english.showsFullReportControls)
    }

    func testViewModelMaintainsARetainedPhysicalItemInEachGroupAcrossStrategyChanges() async throws {
        let report = sampleReport()
        let model = DuplicatesViewModel(report: report, homeDirectory: "/VirtualDedupeWindow68")
        XCTAssertEqual(model.selectedRemovalClusterCount, 0)

        for group in model.groups {
            let first = try XCTUnwrap(group.clusters.first)
            let second = try XCTUnwrap(group.clusters.last)
            XCTAssertTrue(model.canSelectForRemoval(clusterID: second.identity, in: group.id))
            model.toggleRemovalSelection(clusterID: second.identity, in: group.id)
            XCTAssertTrue(model.isSelectedForRemoval(second.identity, in: group.id))
            XCTAssertFalse(model.canSelectForRemoval(clusterID: first.identity, in: group.id))
            model.toggleRemovalSelection(clusterID: first.identity, in: group.id)
            XCTAssertFalse(model.isSelectedForRemoval(first.identity, in: group.id))
        }

        model.strategyOption = .newestModified
        for group in model.groups {
            XCTAssertEqual(model.decisions[group.id]?.selectedRemovalClusterIDs.count, 1)
            let latest = try XCTUnwrap(group.clusters.last)
            XCTAssertTrue(model.isSuggestedRetainedCluster(latest.identity, in: group.id))
        }

        let firstGroup = try XCTUnwrap(model.groups.first)
        let first = try XCTUnwrap(firstGroup.clusters.first)
        let second = try XCTUnwrap(firstGroup.clusters.last)
        model.toggleRemovalSelection(clusterID: second.identity, in: firstGroup.id)
        XCTAssertTrue(model.canSelectForRemoval(clusterID: first.identity, in: firstGroup.id))
        model.toggleRemovalSelection(clusterID: first.identity, in: firstGroup.id)
        XCTAssertEqual(model.selectedRemovalClusterCount, 2)
        XCTAssertFalse(model.canSelectForRemoval(clusterID: second.identity, in: firstGroup.id))

        model.loadReport(report)
        XCTAssertEqual(model.selectedRemovalClusterCount, 0)
    }

    func testBoundedBatchCoverageTextDistinguishesCompleteZeroAndUnavailableOutcomes() async throws {
        let model = DuplicatesViewModel(homeDirectory: "/VirtualDedupeWindow121")
        let view = DuplicatesView(viewModel: model, isEnglish: true)
        XCTAssertEqual(view.coverageTitle, "Analysis has not started")
        let entries = [syntheticEntry(1, bytes: 64), syntheticEntry(2, bytes: 128)]
        let ready = DedupePipelineActor(contentReader: SyntheticReader())
        let complete = await ready.runBoundedBatch(entries: entries, coverage: .verifiedCompleteSelection)
        model.applyBatchOutcome(complete)
        XCTAssertEqual(view.coverageTitle, "No duplicate groups in this completed batch")
        XCTAssertEqual(model.report?.groups.count, 0)
        XCTAssertTrue(view.showsFullReportControls)

        let legacy = try XCTUnwrap(model.report)
        model.loadReport(legacy)
        XCTAssertEqual(view.coverageTitle, "No duplicate groups were reported")
        XCTAssertFalse(view.showsFullReportControls)

        let partial = await ready.runBoundedBatch(entries: entries, coverage: .incompleteOrUnverifiedSelection)
        model.applyBatchOutcome(partial)
        XCTAssertEqual(view.coverageTitle, "Coverage is partial; the complete result is unknown")
        XCTAssertNil(model.report)
        XCTAssertNil(model.totalEstimatedReclaimableBytes)
        XCTAssertNil(model.selectedEstimatedReclaimableBytes)

        let countOver = await ready.runBoundedBatch(
            entries: entries, coverage: .verifiedCompleteSelection, budget: .init(candidateLimit: 1)
        )
        model.applyBatchOutcome(countOver)
        XCTAssertEqual(view.coverageTitle, "Candidate count exceeds the batch budget")
        let bytesOver = await ready.runBoundedBatch(
            entries: entries, coverage: .verifiedCompleteSelection, budget: .init(logicalByteLimit: 191)
        )
        model.applyBatchOutcome(bytesOver)
        XCTAssertEqual(view.coverageTitle, "Total candidate size exceeds the batch budget")

        let disabled = await DedupePipelineActor().runBoundedBatch(entries: entries, coverage: .verifiedCompleteSelection)
        model.applyBatchOutcome(disabled)
        XCTAssertEqual(view.coverageTitle, "Authorized reading is unavailable")
        let cancelled = await Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            return await ready.runBoundedBatch(entries: entries, coverage: .verifiedCompleteSelection)
        }.value
        model.applyBatchOutcome(cancelled)
        XCTAssertEqual(view.coverageTitle, "Analysis cancelled")
        XCTAssertNil(model.report)
        XCTAssertTrue(model.groups.isEmpty)
    }

    func testPartialBatchMountsReadOnlyAndClearsLegacySelections() async throws {
        _ = NSApplication.shared
        let bounds = NSRect(x: 0, y: 0, width: 950, height: 700)
        let window = NSWindow(contentRect: bounds, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }

        let report = sampleReport()
        let model = DuplicatesViewModel(report: report, photoHarborHintThreshold: 1, homeDirectory: "/VirtualDedupeWindow121")
        let group = try XCTUnwrap(model.groups.first)
        let cluster = try XCTUnwrap(group.clusters.first)
        model.toggleRemovalSelection(clusterID: cluster.identity, in: group.id)
        XCTAssertEqual(model.selectedRemovalClusterCount, 1)
        let component = DuplicatesView(viewModel: model, isEnglish: false)
        let hosted = NSHostingView(rootView: component)
        window.contentView = hosted
        window.layoutIfNeeded()

        let entries = [syntheticEntry(90, bytes: 64), syntheticEntry(91, bytes: 64)]
        let ready = DedupePipelineActor(contentReader: SyntheticReader())
        let partial = await ready.runBoundedBatch(entries: entries, coverage: .incompleteOrUnverifiedSelection)
        model.applyBatchOutcome(partial)
        window.layoutIfNeeded()
        hosted.layoutSubtreeIfNeeded()
        XCTAssertTrue(hosted.window === window)
        XCTAssertFalse(window.isVisible)
        XCTAssertFalse(window.isKeyWindow)
        XCTAssertEqual(component.coverageTitle, "仅部分覆盖，完整结果未知")
        XCTAssertFalse(component.showsFullReportControls)
        guard case let .partial(groups, reasons) = model.batchDisplay else {
            return XCTFail("该合成批次应保留观察组但不允许操作")
        }
        let observed = try XCTUnwrap(groups.first)
        XCTAssertEqual(groups.count, 1)
        XCTAssertEqual(observed.paths, entries.map(\.path))
        XCTAssertEqual(reasons, [.upstreamIncompleteOrUnverified])
        XCTAssertFalse(model.batchDisplay.allowsRetentionControls)
        XCTAssertFalse(model.shouldShowPhotoHarborHint)
        XCTAssertTrue(model.decisions.isEmpty)
        XCTAssertTrue(model.expandedGroupIDs.isEmpty)
        XCTAssertEqual(model.selectedRemovalClusterCount, 0)
        XCTAssertNil(model.totalEstimatedReclaimableBytes)
        XCTAssertFalse(model.canSelectForRemoval(clusterID: cluster.identity, in: group.id))
        model.strategyOption = .newestModified
        model.toggleRemovalSelection(clusterID: cluster.identity, in: group.id)
        XCTAssertTrue(model.decisions.isEmpty)

        let complete = await ready.runBoundedBatch(entries: entries, coverage: .verifiedCompleteSelection)
        model.applyBatchOutcome(complete)
        let completeGroup = try XCTUnwrap(model.groups.first)
        let first = try XCTUnwrap(completeGroup.clusters.first)
        let second = try XCTUnwrap(completeGroup.clusters.last)
        XCTAssertTrue(model.batchDisplay.allowsRetentionControls)
        XCTAssertEqual(model.selectedRemovalClusterCount, 0)
        model.toggleRemovalSelection(clusterID: first.identity, in: completeGroup.id)
        model.toggleRemovalSelection(clusterID: second.identity, in: completeGroup.id)
        XCTAssertEqual(model.selectedRemovalClusterCount, 1)
        XCTAssertFalse(model.canSelectForRemoval(clusterID: second.identity, in: completeGroup.id))
        model.applyBatchOutcome(.cancelled)
        XCTAssertTrue(model.decisions.isEmpty)
        XCTAssertTrue(model.expandedGroupIDs.isEmpty)
    }

    private func syntheticEntry(_ id: UInt64, bytes: Int64) -> DedupeCandidateEntry {
        let path = "/VirtualDedupeWindow121/copy-\(id).mp4"
        return DedupeCandidateEntry(
            identity: .init(volumeID: 12, fileID: id), path: path, resolvedPath: path,
            entryType: .regularFile, logicalBytes: bytes, allocatedBytes: bytes, permissionState: .accessible,
            datalessState: .local, modifiedAt: Date(timeIntervalSince1970: 1_750_000_000),
            linkCount: 1, cloneStatus: .exclusive
        )
    }

    private struct SyntheticReader: DedupeContentReading {
        func readPreHash(entry: DedupeCandidateEntry, sampleByteCount: Int) throws -> String { "same-prehash" }
        func readFullSHA256(entry: DedupeCandidateEntry, chunkSize: Int) throws -> String { String(repeating: "f", count: 64) }
    }

    private func sampleReport() -> DedupePipelineReport {
        DedupePipelineReport(
            groups: [group(hash: "one", initialID: 10), group(hash: "two", initialID: 20)],
            skippedEntries: [], stage1CandidateCount: 4, stage2BucketCount: 1,
            stage2ClusterCount: 1, stage3PreHashBucketCount: 2, stage4ConfirmedGroupCount: 2,
            hardLinkOnlyCollapsedCount: 0, totalObservedDuplicateAllocatedBytes: 8192,
            totalEstimatedReclaimableBytes: nil
        )
    }

    private func group(hash: String, initialID: UInt64) -> DuplicateGroup {
        let clusters = (0..<2).map { ordinal in
            let path = "/VirtualDedupeWindow68/\(hash)/copy-\(ordinal).bin"
            return HardLinkCluster(
                identity: FileIdentity(volumeID: 68, fileID: initialID + UInt64(ordinal)), paths: [path],
                resolvedPaths: [path], logicalBytes: 2048, allocatedBytes: 4096,
                modifiedAt: Date(timeIntervalSince1970: Double(ordinal)), linkCount: 1
            )
        }
        return DuplicateGroup(
            sha256Hex: hash, logicalBytes: 2048, clusters: clusters,
            observedDuplicateAllocatedBytes: 4096, estimatedReclaimableBytes: nil
        )
    }
}
