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
        let hosted = NSHostingView(rootView: DuplicatesView(viewModel: model))
        window.contentView = hosted
        window.layoutIfNeeded()
        hosted.layoutSubtreeIfNeeded()

        XCTAssertTrue(hosted.window === window)
        XCTAssertGreaterThan(hosted.bounds.width, 0)
        XCTAssertGreaterThan(hosted.bounds.height, 0)
        XCTAssertEqual(model.duplicateGroupCount, 2)
        XCTAssertEqual(model.selectedRemovalClusterCount, 0)
        XCTAssertFalse(window.isVisible, "测试窗口不得出现在用户桌面")
        XCTAssertFalse(window.isKeyWindow)
        // 这里只验证真实视图落到进程内 AppKit 窗口，不把隐藏窗口的模型状态当作点击。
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
