import AppKit
import Foundation
@testable import SpaceGuardApp
import SpaceGuardCore
@testable import SpaceGuardUninstaller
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
    func testStaleAsyncLoadNeverOverwritesNewerSnapshotOrClearState() async throws {
        let viewModel = LeftoversReadOnlyHostViewModel()

        let slowSnapshot = LeftoversReadOnlySnapshot(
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

        // 1. 确定性等待旧加载进入挂起，随后发起新源加载：旧加载必须立即收到协同取消且不覆盖新结果
        let slowProvider1 = SuspendingLeftoversSnapshotProvider(sourceLabel: "slow-source", snapshot: slowSnapshot)
        let slowTask = Task { @MainActor in
            await viewModel.load(from: slowProvider1)
        }
        try await slowProvider1.waitUntilLoadEntered()
        await viewModel.load(from: fastProvider)
        await slowTask.value
        XCTAssertEqual(slowProvider1.cancellationCount, 1)

        guard case let .verified(current) = viewModel.loadState else {
            return XCTFail("快速新源结果不应被迟到旧请求覆盖")
        }
        XCTAssertEqual(current.sourceLabel, "fast-source")
        XCTAssertEqual(current.entries.map(\.displayName), ["Fast Entry"])

        // 2. 并发加载挂起期间调用 clearSelection()：同样协同取消旧任务并保持 .unselected
        let slowProvider2 = SuspendingLeftoversSnapshotProvider(sourceLabel: "slow-source", snapshot: slowSnapshot)
        let clearRaceTask = Task { @MainActor in
            await viewModel.load(from: slowProvider2)
        }
        try await slowProvider2.waitUntilLoadEntered()
        viewModel.clearSelection()
        await clearRaceTask.value
        XCTAssertEqual(slowProvider2.cancellationCount, 1)
        XCTAssertEqual(viewModel.loadState, .unselected)

        // 3. 仅取消当前最新代次的外层任务（不发起新加载也不调 clearSelection）：
        // 必须收到协同取消并退出 .loading 回到 .unselected，且后续新加载仍能正常完成
        let slowProvider3 = SuspendingLeftoversSnapshotProvider(sourceLabel: "slow-source", snapshot: slowSnapshot)
        let cancelledOuterTask = Task { @MainActor in
            await viewModel.load(from: slowProvider3)
        }
        try await slowProvider3.waitUntilLoadEntered()
        XCTAssertEqual(viewModel.loadState, .loading(sourceLabel: "slow-source"))
        cancelledOuterTask.cancel()
        await cancelledOuterTask.value
        XCTAssertEqual(slowProvider3.cancellationCount, 1)
        XCTAssertEqual(viewModel.loadState, .unselected)

        // 4. 已取消的新调用（进入 MainActor 前已被取消）绝不能抢占仍有效的在途加载
        let activeSnapshot = LeftoversReadOnlySnapshot(
            sourceKind: .injectedUnverified,
            sourceLabel: "active-source",
            entries: slowSnapshot.entries
        )
        let activeProvider = SuspendingLeftoversSnapshotProvider(sourceLabel: "active-source", snapshot: activeSnapshot)
        let activeTask = Task { @MainActor in
            await viewModel.load(from: activeProvider)
        }
        try await activeProvider.waitUntilLoadEntered()
        XCTAssertEqual(viewModel.loadState, .loading(sourceLabel: "active-source"))

        let preCancelledPreemptAttempt = Task { @MainActor in
            await viewModel.load(from: fastProvider)
        }
        preCancelledPreemptAttempt.cancel()
        await preCancelledPreemptAttempt.value

        // 原加载必须继续保持 .loading 且零取消，放行后正常发布结果
        XCTAssertEqual(activeProvider.cancellationCount, 0)
        XCTAssertEqual(viewModel.loadState, .loading(sourceLabel: "active-source"))
        activeProvider.resumeLoad()
        await activeTask.value

        guard case let .verified(publishedActive) = viewModel.loadState else {
            return XCTFail("未被已取消调用抢占的原有有效加载应正常发布 .verified 状态")
        }
        XCTAssertEqual(publishedActive.sourceLabel, "active-source")

        // 5. 对已取消的外层任务直接调用 load(from:)（即使已有 .verified 结果）也必须无副作用保持原状态
        let preCancelledTask = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            await viewModel.load(from: fastProvider)
        }
        await preCancelledTask.value
        guard case let .verified(stillPublished) = viewModel.loadState else {
            return XCTFail("已取消的调用绝不能清空已有已核验状态")
        }
        XCTAssertEqual(stillPublished.sourceLabel, "active-source")

        // 正常发起新加载 -> 切换到 fast-source
        await viewModel.load(from: fastProvider)
        guard case let .verified(recovered) = viewModel.loadState else {
            return XCTFail("正常加载应进入 .verified 状态")
        }
        XCTAssertEqual(recovered.sourceLabel, "fast-source")
    }

    @MainActor
    func testBoundedLeftoversProviderAndGateCleanUpOnTimeoutCancelAndPreCompletedRegistration() async throws {
        let sample = LeftoversReadOnlySnapshot(sourceKind: .example, sourceLabel: "timeout-sample", entries: [])
        let timedOutProvider = SuspendingLeftoversSnapshotProvider(
            sourceLabel: "timeout-sample",
            snapshot: sample,
            loadTimeoutSeconds: 0.05
        )
        do {
            _ = try await timedOutProvider.loadReadOnlySnapshot()
            XCTFail("未获 resume 时挂起加载必须在有限超时后抛出错误")
        } catch is LeftoversWaitTimeoutError {
            // 期望快速超时退出
        }
        timedOutProvider.resumeLoad()

        // 取消先于登记的纯替身确定性回归：晚到 register 必须立即得到终态错误且后续信号不二次恢复
        let preCancelledGate = BoundedLeftoversGate<Void>()
        preCancelledGate.complete(with: .failure(CancellationError()))
        do {
            try await withCheckedThrowingContinuation { cont in
                preCancelledGate.register(cont)
            }
            XCTFail("取消先于登记时晚到 register 必须立即抛出 CancellationError")
        } catch is CancellationError {
            // 期望立即返回终态
        }
        preCancelledGate.complete(with: .success(()))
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
    func testExternalRowsAndEmptyStateStayUnverifiedInTheRealBilingualHost() async throws {
        _ = NSApplication.shared
        let model = LeftoversReadOnlyHostViewModel()
        let localization = LocalizationController(
            store: InMemoryLanguagePreferenceStore(initial: .zhHans),
            catalog: LocalizedCatalog.load()
        )
        let checker = FDAChecker(probe: StaticFDAProbe(outcome: .unknown))
        let page = LeftoversReadOnlyHostPage(fdaChecker: checker, localization: localization, viewModel: model)
        let observedEntries = [
            LeftoversReadOnlyEntry(
                id: UUID(),
                displayName: "Unverified observation",
                path: "/Synthetic/Observation",
                targetKind: .other,
                decision: LeftoverDecision(confidence: .l3, reason: .insufficientEvidence),
                estimatedBytes: nil,
                isExampleSample: false,
                evidenceSummary: "Supplier description for the first observation."
            ),
            LeftoversReadOnlyEntry(
                id: UUID(),
                displayName: "Previous cache observation",
                path: "/Synthetic/CacheObservation",
                targetKind: .caches,
                decision: LeftoverDecision(confidence: .l1, reason: .verifiedHistoricalOwner),
                estimatedBytes: 4096,
                isExampleSample: false,
                evidenceSummary: "Supplier reports an association with an old installation."
            )
        ]
        let source = "Offline observation fixture"
        for language in [AppLanguagePreference.zhHans, .en] {
            localization.setPreference(language)
            await model.load(from: InjectedLeftoversReadOnlySnapshotProvider(snapshot: .init(
                sourceKind: .injectedUnverified, sourceLabel: source, entries: observedEntries
            )))
            model.confidenceFilter = .l1
            XCTAssertEqual(model.currentSnapshot?.sourceLabel, source)
            XCTAssertFalse(page.showsConfidenceFilters)
            XCTAssertEqual(model.l1PreviewCandidateCount, 0)
            XCTAssertEqual(model.count(for: .l1), 0)
            XCTAssertEqual(model.l1BytesTotalState, .notApplicableForUnverifiedSource)
            XCTAssertEqual(page.visibleRows.map(\.id), observedEntries.map(\.id))
            XCTAssertEqual(page.visibleRows.map(\.displayName), observedEntries.map(\.displayName))
            XCTAssertEqual(page.visibleRows.map(\.path), observedEntries.map(\.path))
            XCTAssertEqual(page.visibleRows.map(\.reportedBytes), [nil, 4096])
            XCTAssertTrue(page.visibleRows.allSatisfy { $0.exampleEvidence == nil })
            XCTAssertEqual(page.externalOwnershipDisclosure, language == .en
                ? "File ownership not verified." : "文件归属未经核验。")
            assertMountsOffscreen(page)

            await model.load(from: InjectedLeftoversReadOnlySnapshotProvider(snapshot: .init(
                sourceKind: .injectedUnverified, sourceLabel: source, entries: [], hasGraphCoverageGap: true
            )))
            XCTAssertFalse(page.showsConfidenceFilters)
            XCTAssertTrue(page.visibleRows.isEmpty)
            XCTAssertEqual(page.emptyEntriesMessage, language == .en
                ? "The external snapshot reports no entries. Leftovers on this Mac are unknown."
                : "外部快照未报告条目。本机是否有残留仍未知。")
            XCTAssertEqual(model.currentSnapshot?.hasGraphCoverageGap, true)
            assertMountsOffscreen(page)

            await model.loadSamplePreview()
            XCTAssertTrue(page.showsConfidenceFilters)
            XCTAssertEqual(
                Set(page.visibleRows.compactMap { $0.exampleEvidence?.decision.confidence }),
                Set(LeftoverConfidence.allCases)
            )
            XCTAssertTrue(page.visibleRows.allSatisfy { $0.exampleEvidence?.summary.isEmpty == false })
            model.confidenceFilter = .l1
            let l1 = try XCTUnwrap(page.visibleRows.first?.exampleEvidence)
            XCTAssertEqual(page.visibleRows.count, 1)
            XCTAssertEqual(l1.decision.reason, .verifiedHistoricalOwner)
            assertMountsOffscreen(page)
        }
    }

    @MainActor
    private func fixtureApp(probe: CachePageProbe? = nil) -> SelectedLocalAppPreviewController {
        SelectedLocalAppPreviewController(observe: { url in
            await probe?.record()
            let bundle = "com.example.fixture"
            let fileID: UInt64 = url.lastPathComponent == "Second.app" ? 2 : 1
            return (.init(name: url.lastPathComponent, bundleID: bundle, version: nil),
                    .init(volumeID: 8, fileID: fileID, bundleID: bundle))
        })
    }

    @MainActor
    func testRealCacheHostSourceSwitchRequiresSeparateConfirmationsAndClearsOnReturn() async throws {
        _ = NSApplication.shared
        let settings = LocalizationController(
            store: InMemoryLanguagePreferenceStore(initial: .en), catalog: LocalizedCatalog.load()
        )
        let appProbe = CachePageProbe()
        let cacheProbe = CachePageProbe()
        let app = fixtureApp(probe: appProbe)
        let cache = LeftoversCachePreviewController(app: app) { bundle, _ in
            guard bundle == "com.example.fixture" else { return .unavailable }
            await cacheProbe.record()
            return .empty
        }
        let samples = LeftoversReadOnlyHostViewModel()
        await samples.loadSamplePreview()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 780),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let page = LeftoversReadOnlyHostPage(
            fdaChecker: FDAChecker(probe: StaticFDAProbe(outcome: .unknown)), localization: settings,
            viewModel: samples, cachePreview: cache
        )
        let host = NSHostingView(rootView: page.environment(\.locale, settings.locale))
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        try switchCacheSource(in: host, to: 1)
        XCTAssertEqual(samples.loadState, .unselected)

        let fixture = URL(fileURLWithPath: "/Fixture/App.app", isDirectory: true)
        let root = URL(fileURLWithPath: "/Fixture/Library/Caches", isDirectory: true)
        app.choose(fixture)
        XCTAssertNil(cache.prepareDirectorySelection())
        guard case .idle = cache.phase else { return XCTFail("App 尚未确认时不会显示目录确认") }
        let initiallyRead = await appProbe.count
        XCTAssertEqual(initiallyRead, 0)
        await app.confirm()?.value
        XCTAssertNotNil(app.appInfo)

        let selection = try XCTUnwrap(cache.prepareDirectorySelection())
        cache.chooseDirectory(root, request: selection)
        let beforeConfirm = await cacheProbe.count
        XCTAssertEqual(beforeConfirm, 0)
        guard case let .awaiting(displayed) = cache.phase else { return XCTFail("应显示当前目录确认") }
        XCTAssertEqual(displayed.root, root)
        let observing = try XCTUnwrap(cache.confirm(displayed))
        XCTAssertNil(cache.confirm(displayed))
        await observing.value
        guard case .observed(.empty) = cache.phase else {
            return XCTFail("正式区块应接收单次空观察，不投放到候选列表")
        }
        let confirmed = await cacheProbe.count
        XCTAssertEqual(confirmed, 1)
        XCTAssertEqual(samples.loadState, .unselected)

        cache.clear()
        guard case .idle = cache.phase else { return XCTFail("清除后不能显示旧结果") }
        XCTAssertNotNil(app.appInfo, "清除目录结果不应撤销已确认的 App")
        let countAfterClear = await cacheProbe.count
        XCTAssertEqual(countAfterClear, 1, "清除结果不能再读一次")

        try switchCacheSource(in: host, to: 0)
        XCTAssertNil(app.appInfo)
        try switchCacheSource(in: host, to: 1)
        guard case .idle = cache.phase else { return XCTFail("离开后不能显示旧结果") }
        cache.chooseDirectory(root, request: selection)
        guard case .idle = cache.phase else { return XCTFail("重新进入后应等待新目录选择") }
        XCTAssertFalse(window.isKeyWindow || window.isVisible)
    }

    @MainActor
    func testCacheChangeAndLeaveDiscardLateObservation() async throws {
        let app = fixtureApp()
        let gate = BoundedLeftoversGate<SelectedCacheNameObservation.Outcome>()
        let called = BoundedLeftoversGate<Void>()
        let cache = LeftoversCachePreviewController(app: app) { _, _ in
            called.complete(with: .success(()))
            return (try? await withCheckedThrowingContinuation { gate.register($0) }) ?? .unavailable
        }
        defer { gate.complete(with: .success(.empty)) }
        let root = URL(fileURLWithPath: "/Fixture/Library/Caches", isDirectory: true)
        app.choose(URL(fileURLWithPath: "/Fixture/App.app", isDirectory: true))
        await app.confirm()?.value
        let first = try XCTUnwrap(cache.prepareDirectorySelection())
        cache.chooseDirectory(root, request: first)
        guard case let .awaiting(displayed) = cache.phase else { return XCTFail("应显示当前目录确认") }
        let inFlight = try XCTUnwrap(cache.confirm(displayed))
        try await awaitBoundedLeftoversGate(gate: called, timeoutMessage: "等待观察开始", timeoutSeconds: 2) { nil }

        let replace = try XCTUnwrap(cache.prepareDirectorySelection())
        cache.chooseDirectory(root, request: first)
        guard case .idle = cache.phase else { return XCTFail("新选择只接受本次选择回调") }
        cache.chooseDirectory(root, request: replace)
        cache.leave()
        gate.complete(with: .success(.empty))
        await inFlight.value
        guard case .idle = cache.phase else { return XCTFail("迟到结果不能恢复已离开的旧会话") }
        XCTAssertNil(app.appInfo)
    }

    @MainActor
    func testCacheSelectionGetsFreshIdentityAfterCancelAndAppChange() async throws {
        let app = fixtureApp()
        let probe = CachePageProbe()
        let cache = LeftoversCachePreviewController(app: app) { _, _ in
            await probe.record()
            return .empty
        }
        let root = URL(fileURLWithPath: "/Fixture/Library/Caches", isDirectory: true)
        app.choose(URL(fileURLWithPath: "/Fixture/First.app", isDirectory: true))
        await app.confirm()?.value
        let firstRequest = try XCTUnwrap(cache.prepareDirectorySelection())
        cache.chooseDirectory(root, request: firstRequest)
        guard case let .awaiting(first) = cache.phase else { return XCTFail("应显示第一轮选择") }
        cache.cancel(first)
        guard case .observed(.cancelled) = cache.phase else { return XCTFail("当前选择应可取消") }

        let secondRequest = try XCTUnwrap(cache.prepareDirectorySelection())
        cache.chooseDirectory(root, request: secondRequest)
        guard case let .awaiting(second) = cache.phase else { return XCTFail("应显示重选目录") }
        XCTAssertEqual(first.root, second.root)
        XCTAssertNotEqual(first.directoryGeneration, second.directoryGeneration)

        app.choose(URL(fileURLWithPath: "/Fixture/Second.app", isDirectory: true))
        await app.confirm()?.value
        guard case .idle = cache.phase else { return XCTFail("换 App 后应等待新的目录选择") }
        XCTAssertNil(cache.confirm(second))
        let thirdRequest = try XCTUnwrap(cache.prepareDirectorySelection())
        cache.chooseDirectory(root, request: thirdRequest)
        guard case let .awaiting(third) = cache.phase else { return XCTFail("应显示新 App 的目录") }
        XCTAssertNotEqual(second.appGeneration, third.appGeneration)
        let before = await probe.count
        XCTAssertEqual(before, 0)
        let observing = try XCTUnwrap(cache.confirm(third))
        await observing.value
        let after = await probe.count
        XCTAssertEqual(after, 1)
    }

    @MainActor
    func testTwoAppCopiesBindOneCacheObservationToTheirOwnConfirmedSnapshots() async throws {
        let fm = FileManager.default
        let home = URL(fileURLWithPath: "/private/tmp", isDirectory: true).appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: home) }
        let bundle = "com.example.editor"
        let plist = try PropertyListSerialization.data(
            fromPropertyList: ["CFBundleIdentifier": bundle], format: .xml, options: 0
        )
        let root = home.appendingPathComponent("Library/Caches")
        let direct = root.appendingPathComponent(bundle)
        try fm.createDirectory(at: direct, withIntermediateDirectories: true)
        let copies = ["A", "B"].map { home.appendingPathComponent($0 + "/Editor.app") }
        for copy in copies {
            let directory = copy.appendingPathComponent("Contents")
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            try plist.write(to: directory.appendingPathComponent("Info.plist"))
        }
        func identity(_ url: URL) throws -> FileIdentity {
            var info = stat()
            guard lstat(url.path, &info) == 0 else { throw CocoaError(.fileReadUnknown) }
            return .init(volumeID: UInt64(UInt32(bitPattern: info.st_dev)), fileID: UInt64(info.st_ino))
        }
        let originalMatch = try identity(direct)
        let probe = CachePageProbe()
        let cache = LeftoversCachePreviewController { identifier, url in
            await probe.record()
            let source = SelectedCacheNameObservation(
                bundleID: identifier, directory: url, denylist: .init(homeDirectory: home.path),
                open: SelectedCacheNameObservation.openDefaultSampler
            )
            return await source.observe()
        }
        var previous: LeftoversCachePreviewController.NameEvidence?
        for (index, copy) in copies.enumerated() {
            let key = AppInstallationKey(installation: try identity(copy), bundleID: bundle)
            cache.app.choose(copy)
            XCTAssertNil(cache.app.snapshot)
            guard case .idle = cache.phase else { return XCTFail("换副本后不能继续显示先前命中") }
            await cache.app.confirm()?.value
            XCTAssertEqual(cache.app.snapshot?.installation, key)
            let request = try XCTUnwrap(cache.prepareDirectorySelection())
            cache.chooseDirectory(root, request: request)
            guard case let .awaiting(selection) = cache.phase else { return XCTFail("应等待确认") }
            if let previous { XCTAssertNil(cache.confirm(previous.selection)) }
            let before = await probe.count
            XCTAssertEqual(before, index)
            await cache.confirm(selection)?.value
            guard case let .matched(result) = cache.phase else { return XCTFail("应保留只读的同名观察") }
            XCTAssertEqual(result.app.installation, key)
            XCTAssertEqual(result.app.path, copy.path)
            XCTAssertEqual(result.app.generation, selection.appGeneration)
            XCTAssertEqual(result.selection.directoryGeneration, request)
            XCTAssertEqual(result.match.identity, originalMatch)
            XCTAssertEqual(result.match.root.identity, try identity(root))
            XCTAssertEqual(result.match.path, direct.path)
            XCTAssertNotEqual(result.app.installation, previous?.app.installation)
            XCTAssertNotEqual(result.match.generation, previous?.match.generation)
            if let previous {
                XCTAssertNil(LeftoversCachePreviewController.NameEvidence(
                    app: previous.app, selection: selection, match: result.match
                ))
            }
            previous = result
        }
        cache.leave()
        XCTAssertNil(cache.app.snapshot)
        guard case .idle = cache.phase else { return XCTFail("离开应清空缓存观察") }
        let reads = await probe.count
        XCTAssertEqual(reads, 2)
        for copy in copies {
            XCTAssertEqual(try Data(contentsOf: copy.appendingPathComponent("Contents/Info.plist")), plist)
        }
        XCTAssertEqual(try identity(direct), originalMatch)
        XCTAssertTrue(try fm.contentsOfDirectory(atPath: direct.path).isEmpty)
    }

    @MainActor
    func testCachePickerAndObservationRequireValidByteAlignedAppIdentity() async throws {
        let info = SelectedLocalAppInfo(name: "Editor", bundleID: "org.editor.é", version: nil)
        let probe = CachePageProbe()
        var pickerCount = 0
        let keys: [AppInstallationKey?] = [
            nil, .init(volumeID: 8, fileID: 1, bundleID: ""),
            .init(volumeID: 8, fileID: 0, bundleID: info.bundleID),
            .init(volumeID: 8, fileID: 1, bundleID: "org.editor.other"),
            .init(volumeID: 8, fileID: 1, bundleID: "org.editor.e\u{301}")
        ]
        for key in keys {
            let app: SelectedLocalAppPreviewController
            if let key {
                app = .init(observe: { _ in (info, key) })
            } else {
                app = .init(read: { _ in info })
            }
            let cache = LeftoversCachePreviewController(app: app) { _, _ in
                await probe.record()
                return .empty
            }
            app.choose(URL(fileURLWithPath: "/Fixture/Editor.app", isDirectory: true))
            await app.confirm()?.value
            XCTAssertEqual(app.appInfo, info)
            XCTAssertNil(app.confirmedLocation)
            // 与页面一致，只有取得请求才会打开选择器；用合成回调检测是否能越过确认。
            if let request = cache.prepareDirectorySelection() {
                pickerCount += 1
                cache.chooseDirectory(URL(fileURLWithPath: "/Fixture/Library/Caches"), request: request)
                if case let .awaiting(selection) = cache.phase { await cache.confirm(selection)?.value }
            }
        }
        XCTAssertEqual(pickerCount, 0)
        let observations = await probe.count
        XCTAssertEqual(observations, 0)
    }

    @MainActor
    func testChangingAppBeforeObservationStartsInvalidatesConfirmedRequest() async throws {
        let app = fixtureApp()
        let probe = CachePageProbe()
        let cache = LeftoversCachePreviewController(app: app) { _, _ in
            await probe.record()
            return .empty
        }
        app.choose(URL(fileURLWithPath: "/Fixture/First.app"))
        await app.confirm()?.value
        let request = try XCTUnwrap(cache.prepareDirectorySelection())
        cache.chooseDirectory(URL(fileURLWithPath: "/Fixture/Library/Caches"), request: request)
        guard case let .awaiting(selection) = cache.phase else { return XCTFail("应等待确认") }
        let pending = try XCTUnwrap(cache.confirm(selection))
        // 同一主线程回合内换 App，观察任务尚未开始。
        app.choose(URL(fileURLWithPath: "/Fixture/Second.app"))
        XCTAssertNil(cache.confirm(selection))
        await pending.value
        XCTAssertNil(cache.prepareDirectorySelection())
        let observations = await probe.count
        XCTAssertEqual(observations, 0)
    }

    @MainActor
    func testCacheMessagesKeepUnknownAndEmptySeparateInBothLanguages() {
        let localization = LocalizationController(
            store: InMemoryLanguagePreferenceStore(initial: .zhHans), catalog: LocalizedCatalog.load()
        )
        let page = LeftoversReadOnlyHostPage(
            fdaChecker: FDAChecker(probe: StaticFDAProbe(outcome: .unknown)), localization: localization
        )
        let root = SelectedCacheNameObservation.RootObservation(
            path: "/Fixture/Library/Caches", identity: .init(volumeID: 1, fileID: 2), volumeUUID: UUID()
        )
        let match = SelectedCacheNameObservation.Outcome.unverifiedNameMatch(
            .init(generation: UUID(), root: root, identity: .init(volumeID: 1, fileID: 3),
                  name: "com.example.fixture", path: root.path + "/com.example.fixture")
        )
        for language in [AppLanguagePreference.zhHans, .en] {
            localization.setPreference(language)
            XCTAssertEqual(page.cacheEvidenceMessage(.empty), language == .en
                ? "No matching folder was shown in this check." : "本次未显示匹配目录")
            XCTAssertEqual(page.cacheEvidenceMessage(.protected), language == .en
                ? "Skipped by protection rules; whether a related folder exists is unknown."
                : "按保护规则跳过；是否有相关目录未知")
            XCTAssertEqual(page.cacheEvidenceMessage(match), language == .en
                ? "Matching name only. Ownership and whether this is a leftover are unverified."
                : "仅名称匹配，未核实归属或是否为残留。")
            let outcomes: [SelectedCacheNameObservation.Outcome] = [
                .empty, .protected, .incomplete, .cancelled, .unavailable, .invalidated, match
            ]
            XCTAssertEqual(Set(outcomes.map(page.cacheEvidenceMessage)).count, outcomes.count)
            XCTAssertEqual(LeftoversReadOnlyHostPage.localCacheFolderHint, "~/Library/Caches")
            XCTAssertTrue(page.cacheFolderNavigationMessage.contains("⌘⇧G"))
            XCTAssertEqual(page.cacheEvidenceMessage(.unavailable), language == .en
                ? "This check could not be completed. You can choose the folder again."
                : "本次检查未完成，可以重新选择目录")
            XCTAssertTrue(page.visibleRows.isEmpty)
        }
    }

    @MainActor
    func testProtectedCacheOutcomeKeepsPathNilAndClearsOnCancelSwitchOrReselection() async throws {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 960, height: 640),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }

        for language in [AppLanguagePreference.zhHans, .en] {
            let app = SelectedLocalAppPreviewController(observe: { _ in
                let bundle = "com.tencent.xinWeChat"
                return (.init(name: "Protected", bundleID: bundle, version: "1.0"),
                        .init(volumeID: 8, fileID: 9, bundleID: bundle))
            })
            let cache = LeftoversCachePreviewController(app: app) { _, _ in .protected }
            let localization = LocalizationController(
                store: InMemoryLanguagePreferenceStore(initial: language),
                catalog: LocalizedCatalog.load()
            )
            let page = LeftoversReadOnlyHostPage(
                fdaChecker: FDAChecker(probe: StaticFDAProbe(outcome: .unknown)),
                localization: localization,
                cachePreview: cache
            )
            let host = NSHostingView(rootView: AnyView(page.environment(\.locale, localization.locale)))
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            XCTAssertFalse(window.isVisible || window.isKeyWindow)

            app.choose(URL(fileURLWithPath: "/Fixture/WeChat.app", isDirectory: true))
            await app.confirm()?.value
            let request = try XCTUnwrap(cache.prepareDirectorySelection())
            cache.chooseDirectory(URL(fileURLWithPath: "/Fixture/Library/Caches", isDirectory: true), request: request)
            guard case let .awaiting(selection) = cache.phase else { return XCTFail("应等待确认") }
            await cache.confirm(selection)?.value
            guard case .observed(.protected) = cache.phase else {
                return XCTFail("受保护候选应进入 .observed(.protected)")
            }
            XCTAssertNil(page.matchingCachePath)

            // 重选目录与重选 App 均清理受保护结果
            _ = cache.prepareDirectorySelection()
            guard case .idle = cache.phase else { return XCTFail("重选目录应清空状态") }

            let nextRequest = try XCTUnwrap(cache.prepareDirectorySelection())
            cache.chooseDirectory(URL(fileURLWithPath: "/Fixture/Library/Caches", isDirectory: true), request: nextRequest)
            guard case let .awaiting(nextSelection) = cache.phase else { return XCTFail("应等待二次确认") }
            await cache.confirm(nextSelection)?.value
            guard case .observed(.protected) = cache.phase else { return XCTFail("应再次进入 .protected") }
            app.choose(nil)
            guard case .idle = cache.phase else { return XCTFail("重选 App 应清空缓存状态") }

            // 离页彻底清空
            host.rootView = AnyView(EmptyView())
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(60))
            guard case .idle = cache.phase else { return XCTFail("离页应清空缓存状态") }
            XCTAssertNil(app.appInfo)
        }
    }

    @MainActor
    private func switchCacheSource(in parent: NSView, to index: Int) throws {
        func find(_ view: NSView) -> NSSegmentedControl? {
            if let control = view as? NSSegmentedControl, control.segmentCount == 2,
               control.label(forSegment: 1) == "Local cache names" { return control }
            return view.subviews.lazy.compactMap { find($0) }.first
        }
        let picker = try XCTUnwrap(find(parent))
        picker.selectedSegment = index
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(picker.action), to: picker.target, from: picker))
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        parent.layoutSubtreeIfNeeded()
    }

    @MainActor
    private func assertMountsOffscreen(_ page: LeftoversReadOnlyHostPage, file: StaticString = #filePath, line: UInt = #line) {
        let host = NSHostingView(rootView: page)
        host.frame = NSRect(x: 0, y: 0, width: 960, height: 640)
        host.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(host.fittingSize.height, 0, file: file, line: line)
        XCTAssertNil(host.window, file: file, line: line)
    }

    @MainActor
    func testMainWindowLeftoversDestinationAndHostPageMountOffscreenInBothLanguages() async {
        _ = NSApplication.shared

        let localization = LocalizationController(
            store: InMemoryLanguagePreferenceStore(initial: .zhHans),
            catalog: LocalizedCatalog.load()
        )
        let fdaChecker = FDAChecker(probe: StaticFDAProbe(outcome: .unknown))

        XCTAssertTrue(fdaChecker.hasCoverageGap)
        let viewModel = LeftoversReadOnlyHostViewModel()
        let offlinePage = LeftoversReadOnlyHostPage(
            fdaChecker: fdaChecker,
            localization: localization,
            viewModel: viewModel
        )
        XCTAssertEqual(viewModel.loadState, .unselected)
        XCTAssertEqual(offlinePage.offlineScopeDisclosure,
                       "此页面未扫描本机残留。查看离线示例无需开启「完全磁盘访问权限」。")
        await viewModel.loadSamplePreview()
        guard case let .verified(snapshot) = viewModel.loadState else {
            return XCTFail("权限覆盖有缺口也应能查看离线示例")
        }
        XCTAssertEqual(snapshot.sourceKind, .example)

        for localePref in [AppLanguagePreference.zhHans, .en] {
            localization.setPreference(localePref)
            XCTAssertEqual(offlinePage.offlineScopeDisclosure, localePref == .en
                ? "This page has not scanned your Mac for leftovers. The offline sample does not require Full Disk Access."
                : "此页面未扫描本机残留。查看离线示例无需开启「完全磁盘访问权限」。")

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

private struct LeftoversWaitTimeoutError: Error, LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

private final class BoundedLeftoversGate<Value: Sendable>: @unchecked Sendable {
    private enum State {
        case pending
        case waiting(CheckedContinuation<Value, Error>)
        case completed(Result<Value, Error>)
    }

    private let lock = NSLock()
    private var state: State = .pending

    func register(_ continuation: CheckedContinuation<Value, Error>) {
        let immediate: Result<Value, Error>? = lock.withLock {
            switch state {
            case .pending:
                state = .waiting(continuation)
                return nil
            case .waiting:
                return nil
            case .completed(let result):
                return result
            }
        }
        if let immediate {
            continuation.resume(with: immediate)
        }
    }

    func complete(with result: Result<Value, Error>) {
        let continuation: CheckedContinuation<Value, Error>? = lock.withLock {
            switch state {
            case .pending:
                state = .completed(result)
                return nil
            case .waiting(let cont):
                state = .completed(result)
                return cont
            case .completed:
                return nil
            }
        }
        continuation?.resume(with: result)
    }
}

private func awaitBoundedLeftoversGate<Value: Sendable>(
    gate: BoundedLeftoversGate<Value>,
    timeoutMessage: String,
    timeoutSeconds: TimeInterval,
    onTerminate: @escaping @Sendable () -> BoundedLeftoversGate<Value>?
) async throws -> Value {
    try await withTaskCancellationHandler {
        try await withThrowingTaskGroup(of: Value.self) { group in
            group.addTask {
                try await withCheckedThrowingContinuation { cont in
                    gate.register(cont)
                }
            }
            group.addTask {
                try await Task.sleep(for: .seconds(timeoutSeconds))
                let error = LeftoversWaitTimeoutError(message: "\(timeoutMessage)（\(timeoutSeconds)s）")
                let target = onTerminate() ?? gate
                target.complete(with: .failure(error))
                throw error
            }
            guard let first = try await group.next() else {
                throw LeftoversWaitTimeoutError(message: timeoutMessage)
            }
            group.cancelAll()
            return first
        }
    } onCancel: {
        let target = onTerminate() ?? gate
        target.complete(with: .failure(CancellationError()))
    }
}

private final class SuspendingLeftoversSnapshotProvider: LeftoversReadOnlySnapshotProviding, @unchecked Sendable {
    let sourceLabel: String
    private let snapshot: LeftoversReadOnlySnapshot
    private let loadTimeoutSeconds: TimeInterval
    private let lock = NSLock()
    private var hasEnteredLoad = false
    private var rawCancellationCount = 0
    private var loadGate: (id: UUID, gate: BoundedLeftoversGate<LeftoversReadOnlySnapshot>)?
    private var enteredWaiters: [(id: UUID, gate: BoundedLeftoversGate<Void>)] = []

    init(sourceLabel: String, snapshot: LeftoversReadOnlySnapshot, loadTimeoutSeconds: TimeInterval = 2.0) {
        self.sourceLabel = sourceLabel
        self.snapshot = snapshot
        self.loadTimeoutSeconds = loadTimeoutSeconds
    }

    var cancellationCount: Int {
        lock.withLock { rawCancellationCount }
    }

    func loadReadOnlySnapshot() async throws -> LeftoversReadOnlySnapshot {
        let gateID = UUID()
        let gate = BoundedLeftoversGate<LeftoversReadOnlySnapshot>()
        let waiters = lock.withLock { () -> [BoundedLeftoversGate<Void>] in
            hasEnteredLoad = true
            loadGate = (id: gateID, gate: gate)
            let ready = enteredWaiters.map(\.gate)
            enteredWaiters.removeAll()
            return ready
        }
        waiters.forEach { $0.complete(with: .success(())) }

        do {
            return try await awaitBoundedLeftoversGate(
                gate: gate,
                timeoutMessage: "等待 Leftovers 挂起加载恢复超时",
                timeoutSeconds: loadTimeoutSeconds,
                onTerminate: { [self] in
                    lock.withLock {
                        guard loadGate?.id == gateID else { return nil }
                        let current = loadGate?.gate
                        loadGate = nil
                        return current
                    }
                }
            )
        } catch is CancellationError {
            lock.withLock { rawCancellationCount += 1 }
            throw CancellationError()
        }
    }

    func waitUntilLoadEntered(timeoutSeconds: TimeInterval = 2.0) async throws {
        let waiterID = UUID()
        let gate = BoundedLeftoversGate<Void>()
        let alreadyEntered = lock.withLock { () -> Bool in
            if hasEnteredLoad { return true }
            enteredWaiters.append((id: waiterID, gate: gate))
            return false
        }
        if alreadyEntered { return }

        try await awaitBoundedLeftoversGate(
            gate: gate,
            timeoutMessage: "等待 Leftovers 加载进入超时",
            timeoutSeconds: timeoutSeconds,
            onTerminate: { [self] in
                lock.withLock {
                    guard let idx = enteredWaiters.firstIndex(where: { $0.id == waiterID }) else { return nil }
                    return enteredWaiters.remove(at: idx).gate
                }
            }
        )
    }

    func resumeLoad() {
        let gate = lock.withLock { () -> BoundedLeftoversGate<LeftoversReadOnlySnapshot>? in
            let current = loadGate?.gate
            loadGate = nil
            return current
        }
        gate?.complete(with: .success(snapshot))
    }
}


private actor CachePageProbe {
    private(set) var count = 0
    func record() { count += 1 }
}
