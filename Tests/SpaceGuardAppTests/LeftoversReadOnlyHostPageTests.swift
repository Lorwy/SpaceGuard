import AppKit
import Foundation
@testable import SpaceGuardApp
import SpaceGuardCore
import SpaceGuardUninstaller
import SwiftUI
import XCTest

/// 主窗口 `.leftovers` 只读宿主页与可注入置信度证据预览单元测试。
final class LeftoversReadOnlyHostPageTests: XCTestCase {
    @MainActor
    func testSamplePreviewRunsRealClassifierCoveringAllFourConfidenceLevelsAndNeverCountsL2ToL4() async {
        let viewModel = LeftoversReadOnlyHostViewModel()
        XCTAssertEqual(viewModel.loadState, .unselected)
        XCTAssertEqual(viewModel.l1PreviewCandidateCount, 0)
        XCTAssertNil(viewModel.l1KnownBytes)
        XCTAssertEqual(viewModel.l1BytesTotalState, .noVerifiedSnapshot)

        await viewModel.loadSamplePreview()

        guard case let .verified(snapshot) = viewModel.loadState else {
            return XCTFail("离线示例快照应进入 verified 状态，实际为：\(viewModel.loadState)")
        }

        XCTAssertEqual(snapshot.sourceKind, .example)
        XCTAssertFalse(snapshot.hasHistoryOverflow)
        XCTAssertFalse(snapshot.hasGraphCoverageGap)
        XCTAssertEqual(snapshot.entries.count, 5)
        XCTAssertTrue(snapshot.entries.allSatisfy { $0.isExampleSample })
        XCTAssertTrue(snapshot.entries.allSatisfy { !$0.decision.defaultSelected })

        XCTAssertEqual(viewModel.count(for: .l1), 1)
        XCTAssertEqual(viewModel.count(for: .l2), 1)
        XCTAssertEqual(viewModel.count(for: .l3), 1)
        XCTAssertEqual(viewModel.count(for: .l4), 2)

        // `.injectedUnverified` 来源不参与高置信推荐，但在测试示例（.example）中 L1 仅建议预览、L2-L4 不计入
        XCTAssertEqual(viewModel.l1PreviewCandidateCount, 1)
        XCTAssertEqual(viewModel.l1BytesTotalState, .bounded(bytes: 12_582_912, hasUnknown: false))
        XCTAssertEqual(viewModel.l1KnownBytes, 12_582_912)
        XCTAssertFalse(viewModel.l1HasUnknownBytes)

        let l1Entry = snapshot.entries.first { $0.decision.confidence == .l1 }
        XCTAssertEqual(l1Entry?.decision.reason, .verifiedHistoricalOwner)
        XCTAssertEqual(l1Entry?.decision.suggestsPreview, true)

        for nonL1 in snapshot.entries where nonL1.decision.confidence != .l1 {
            XCTAssertFalse(nonL1.decision.suggestsPreview)
        }
    }

    @MainActor
    func testConfidenceFilterAndClearSelectionResetStateCleanly() async {
        let viewModel = LeftoversReadOnlyHostViewModel()
        await viewModel.loadSamplePreview()

        let ordered = viewModel.filteredEntries.map(\.decision.confidence)
        XCTAssertEqual(ordered, [.l1, .l2, .l3, .l4, .l4])

        viewModel.selectedEntryID = viewModel.filteredEntries.first?.id
        viewModel.confidenceFilter = .l4
        XCTAssertEqual(viewModel.filteredEntries.count, 2)
        XCTAssertTrue(viewModel.filteredEntries.allSatisfy { $0.decision.confidence == .l4 })

        viewModel.clearSelection()
        XCTAssertEqual(viewModel.loadState, .unselected)
        XCTAssertNil(viewModel.confidenceFilter)
        XCTAssertNil(viewModel.selectedEntryID)
        XCTAssertTrue(viewModel.filteredEntries.isEmpty)
        XCTAssertEqual(viewModel.l1PreviewCandidateCount, 0)
        XCTAssertNil(viewModel.l1KnownBytes)
        XCTAssertEqual(viewModel.l1BytesTotalState, .noVerifiedSnapshot)
    }

    @MainActor
    func testUnverifiedSourceExcludesL1RecommendationsAndBoundedSumHandlesOverflowAndUnknown() async {
        let viewModel = LeftoversReadOnlyHostViewModel()

        // 1. `.injectedUnverified` 来源：即使携带 L1 + verifiedHistoricalOwner 也不计入高置信推荐
        let unverifiedSnapshot = LeftoversReadOnlySnapshot(
            sourceKind: .injectedUnverified,
            sourceLabel: "injected-raw",
            entries: [
                LeftoversReadOnlyEntry(
                    id: UUID(),
                    displayName: "Unverified L1",
                    path: "/Synthetic/Unverified",
                    targetKind: .caches,
                    decision: LeftoverDecision(confidence: .l1, reason: .verifiedHistoricalOwner),
                    estimatedBytes: 4096,
                    isExampleSample: false,
                    evidenceSummary: "unverified"
                )
            ]
        )
        await viewModel.load(from: InjectedLeftoversReadOnlySnapshotProvider(snapshot: unverifiedSnapshot))
        guard case .verified = viewModel.loadState else {
            return XCTFail("未核验观测列表应保留只读展示")
        }
        XCTAssertEqual(viewModel.filteredEntries.count, 1)
        XCTAssertEqual(viewModel.l1PreviewCandidateCount, 0)
        XCTAssertEqual(viewModel.l1BytesTotalState, .notApplicableForUnverifiedSource)
        XCTAssertNil(viewModel.l1KnownBytes)

        // 2. 独立示例 L1 体积累加溢出：绝不崩溃，状态为 .overflowUnavailable 且 l1KnownBytes == nil
        let overflowSnapshot = LeftoversReadOnlySnapshot(
            sourceKind: .example,
            sourceLabel: "overflow-sample",
            entries: [
                LeftoversReadOnlyEntry(
                    id: UUID(),
                    displayName: "Big A",
                    path: "/Synthetic/BigA",
                    targetKind: .caches,
                    decision: LeftoverDecision(confidence: .l1, reason: .verifiedHistoricalOwner),
                    estimatedBytes: Int64.max - 10,
                    isExampleSample: true,
                    evidenceSummary: "big a"
                ),
                LeftoversReadOnlyEntry(
                    id: UUID(),
                    displayName: "Big B",
                    path: "/Synthetic/BigB",
                    targetKind: .caches,
                    decision: LeftoverDecision(confidence: .l1, reason: .verifiedHistoricalOwner),
                    estimatedBytes: 100,
                    isExampleSample: true,
                    evidenceSummary: "big b"
                )
            ]
        )
        await viewModel.load(from: InjectedLeftoversReadOnlySnapshotProvider(snapshot: overflowSnapshot))
        XCTAssertEqual(viewModel.l1BytesTotalState, .overflowUnavailable)
        XCTAssertNil(viewModel.l1KnownBytes)

        // 3. 仅有未知体积的独立示例 L1：绝不把未知显示为 0
        let unknownOnlySnapshot = LeftoversReadOnlySnapshot(
            sourceKind: .example,
            sourceLabel: "unknown-sample",
            entries: [
                LeftoversReadOnlyEntry(
                    id: UUID(),
                    displayName: "Unknown L1",
                    path: "/Synthetic/UnknownL1",
                    targetKind: .caches,
                    decision: LeftoverDecision(confidence: .l1, reason: .verifiedHistoricalOwner),
                    estimatedBytes: nil,
                    isExampleSample: true,
                    evidenceSummary: "unknown size"
                )
            ]
        )
        await viewModel.load(from: InjectedLeftoversReadOnlySnapshotProvider(snapshot: unknownOnlySnapshot))
        XCTAssertEqual(viewModel.l1BytesTotalState, .unknownOnly)
        XCTAssertNil(viewModel.l1KnownBytes)
        XCTAssertTrue(viewModel.l1HasUnknownBytes)
    }

    @MainActor
    func testStaleAsyncLoadNeverOverwritesNewerSnapshotOrClearState() async {
        let viewModel = LeftoversReadOnlyHostViewModel()

        let slowProvider = InjectedLeftoversReadOnlySnapshotProvider(sourceLabel: "slow-source") {
            try await Task.sleep(for: .milliseconds(120))
            return LeftoversReadOnlySnapshot(
                sourceKind: .injectedUnverified,
                sourceLabel: "slow-source",
                entries: [
                    LeftoversReadOnlyEntry(
                        id: UUID(uuidString: "00000000-0000-0000-0000-000000002001") ?? UUID(),
                        displayName: "Slow Entry",
                        path: "/Synthetic/Slow",
                        targetKind: .caches,
                        decision: LeftoverDecision(confidence: .l2, reason: .nameOrPathOnly),
                        estimatedBytes: 1024,
                        isExampleSample: false,
                        evidenceSummary: "slow"
                    )
                ]
            )
        }

        let fastProvider = InjectedLeftoversReadOnlySnapshotProvider(
            snapshot: LeftoversReadOnlySnapshot(
                sourceKind: .injectedUnverified,
                sourceLabel: "fast-source",
                entries: [
                    LeftoversReadOnlyEntry(
                        id: UUID(uuidString: "00000000-0000-0000-0000-000000002002") ?? UUID(),
                        displayName: "Fast Entry",
                        path: "/Synthetic/Fast",
                        targetKind: .caches,
                        decision: LeftoverDecision(confidence: .l3, reason: .insufficientEvidence),
                        estimatedBytes: 2048,
                        isExampleSample: false,
                        evidenceSummary: "fast"
                    )
                ]
            )
        )

        let slowTask = Task { @MainActor in
            await viewModel.load(from: slowProvider)
        }
        try? await Task.sleep(for: .milliseconds(20))
        await viewModel.load(from: fastProvider)
        await slowTask.value

        guard case let .verified(current) = viewModel.loadState else {
            return XCTFail("快速新源结果不应被迟到旧请求覆盖")
        }
        XCTAssertEqual(current.sourceLabel, "fast-source")
        XCTAssertEqual(current.entries.map(\.displayName), ["Fast Entry"])

        // 再测试并发加载期间 clearSelection() 也能丢弃在途异步结果
        let clearRaceTask = Task { @MainActor in
            await viewModel.load(from: slowProvider)
        }
        try? await Task.sleep(for: .milliseconds(20))
        viewModel.clearSelection()
        await clearRaceTask.value
        XCTAssertEqual(viewModel.loadState, .unselected)
    }

    @MainActor
    func testFailClosedRejectsContradictoryAndCorruptedSnapshots() async {
        let duplicateID = UUID(uuidString: "00000000-0000-0000-0000-000000003001") ?? UUID()
        let corruptedCases: [(String, LeftoversReadOnlySnapshot)] = [
            (
                "duplicate-id",
                LeftoversReadOnlySnapshot(
                    sourceKind: .injectedUnverified,
                    sourceLabel: "dup",
                    entries: [
                        LeftoversReadOnlyEntry(
                            id: duplicateID,
                            displayName: "A",
                            path: "/Synthetic/A",
                            targetKind: .caches,
                            decision: LeftoverDecision(confidence: .l2, reason: .nameOrPathOnly),
                            estimatedBytes: 100,
                            isExampleSample: false,
                            evidenceSummary: "a"
                        ),
                        LeftoversReadOnlyEntry(
                            id: duplicateID,
                            displayName: "B",
                            path: "/Synthetic/B",
                            targetKind: .caches,
                            decision: LeftoverDecision(confidence: .l3, reason: .insufficientEvidence),
                            estimatedBytes: 200,
                            isExampleSample: false,
                            evidenceSummary: "b"
                        )
                    ]
                )
            ),
            (
                "negative-bytes",
                LeftoversReadOnlySnapshot(
                    sourceKind: .injectedUnverified,
                    sourceLabel: "neg",
                    entries: [
                        LeftoversReadOnlyEntry(
                            id: UUID(),
                            displayName: "Neg",
                            path: "/Synthetic/Neg",
                            targetKind: .caches,
                            decision: LeftoverDecision(confidence: .l2, reason: .nameOrPathOnly),
                            estimatedBytes: -1,
                            isExampleSample: false,
                            evidenceSummary: "neg"
                        )
                    ]
                )
            ),
            (
                "gap-with-l1",
                LeftoversReadOnlySnapshot(
                    sourceKind: .injectedUnverified,
                    sourceLabel: "gap-l1",
                    entries: [
                        LeftoversReadOnlyEntry(
                            id: UUID(),
                            displayName: "Gap L1",
                            path: "/Synthetic/GapL1",
                            targetKind: .caches,
                            decision: LeftoverDecision(confidence: .l1, reason: .verifiedHistoricalOwner),
                            estimatedBytes: 512,
                            isExampleSample: false,
                            evidenceSummary: "gap"
                        )
                    ],
                    hasGraphCoverageGap: true
                )
            ),
            (
                "overflow-with-l1",
                LeftoversReadOnlySnapshot(
                    sourceKind: .injectedUnverified,
                    sourceLabel: "overflow-l1",
                    entries: [
                        LeftoversReadOnlyEntry(
                            id: UUID(),
                            displayName: "Overflow L1",
                            path: "/Synthetic/OverflowL1",
                            targetKind: .caches,
                            decision: LeftoverDecision(confidence: .l1, reason: .verifiedHistoricalOwner),
                            estimatedBytes: 512,
                            isExampleSample: false,
                            evidenceSummary: "overflow"
                        )
                    ],
                    hasHistoryOverflow: true
                )
            ),
            (
                "mixed-example",
                LeftoversReadOnlySnapshot(
                    sourceKind: .example,
                    sourceLabel: "mixed",
                    entries: [
                        LeftoversReadOnlyEntry(
                            id: UUID(),
                            displayName: "Non Example",
                            path: "/Synthetic/Real",
                            targetKind: .caches,
                            decision: LeftoverDecision(confidence: .l2, reason: .nameOrPathOnly),
                            estimatedBytes: 512,
                            isExampleSample: false,
                            evidenceSummary: "mixed"
                        )
                    ]
                )
            ),
            (
                "mixed-non-example-with-sample-flag",
                LeftoversReadOnlySnapshot(
                    sourceKind: .injectedUnverified,
                    sourceLabel: "mixed-reverse",
                    entries: [
                        LeftoversReadOnlyEntry(
                            id: UUID(),
                            displayName: "Sample Flag In Injected",
                            path: "/Synthetic/Flag",
                            targetKind: .caches,
                            decision: LeftoverDecision(confidence: .l2, reason: .nameOrPathOnly),
                            estimatedBytes: 512,
                            isExampleSample: true,
                            evidenceSummary: "mixed-reverse"
                        )
                    ]
                )
            )
        ]

        let viewModel = LeftoversReadOnlyHostViewModel()
        for (name, snapshot) in corruptedCases {
            await viewModel.load(from: InjectedLeftoversReadOnlySnapshotProvider(snapshot: snapshot))
            guard case let .failed(_, message) = viewModel.loadState else {
                return XCTFail("异常快照 \(name) 必须 fail-closed 拦截")
            }
            XCTAssertFalse(message.isEmpty)
            XCTAssertEqual(viewModel.l1PreviewCandidateCount, 0)
            XCTAssertNil(viewModel.l1KnownBytes)
        }
    }

    @MainActor
    func testMainWindowLeftoversDestinationAndHostPageMountOffscreenInBothLanguages() async {
        _ = NSApplication.shared

        let localization = LocalizationController(
            store: InMemoryLanguagePreferenceStore(initial: .zhHans),
            catalog: LocalizedCatalog.load()
        )
        let fdaChecker = FDAChecker(probe: StaticFDAProbe(outcome: .unknown))

        let viewModel = LeftoversReadOnlyHostViewModel()
        await viewModel.loadSamplePreview()

        for localePref in [AppLanguagePreference.zhHans, .en] {
            localization.setPreference(localePref)

            let hostWindow = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 960, height: 640),
                styleMask: [.titled],
                backing: .buffered,
                defer: false
            )
            hostWindow.isReleasedWhenClosed = false
            defer { hostWindow.close() }

            let hostView = NSHostingView(
                rootView: LeftoversReadOnlyHostPage(
                    fdaChecker: fdaChecker,
                    localization: localization,
                    viewModel: viewModel
                )
                .environment(\.locale, localization.locale)
            )
            hostWindow.contentView = hostView
            hostView.layoutSubtreeIfNeeded()
            XCTAssertTrue(hostView.window === hostWindow)
            XCTAssertFalse(hostWindow.isVisible || hostWindow.isKeyWindow)

            let shellState = AppShellState(
                selectedDestination: .leftovers,
                localization: localization,
                fdaChecker: fdaChecker
            )
            let mainWindow = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 1_040, height: 680),
                styleMask: [.titled],
                backing: .buffered,
                defer: false
            )
            mainWindow.isReleasedWhenClosed = false
            defer { mainWindow.close() }

            let mainView = NSHostingView(rootView: MainWindowView(shellState: shellState))
            mainWindow.contentView = mainView
            mainView.layoutSubtreeIfNeeded()
            XCTAssertTrue(mainView.window === mainWindow)
            XCTAssertFalse(mainWindow.isVisible || mainWindow.isKeyWindow)
        }
    }
}
