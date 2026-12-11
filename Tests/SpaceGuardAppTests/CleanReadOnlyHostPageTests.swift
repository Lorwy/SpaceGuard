import AppKit
import Foundation
@testable import SpaceGuardApp
import SpaceGuardCore
@testable import SpaceGuardRules
import SwiftUI
import XCTest

/// 主窗口 `.clean` 只读宿主页与声明式规则 R0–R4 风险分级预览单元测试。
final class CleanReadOnlyHostPageTests: XCTestCase {
    @MainActor
    func testSamplePreviewRunsRealRuleEngineCoveringR0ThroughR4AndExcludesR0R4AndNeedsEvidenceFromCandidateTotals() {
        let vm = CleanRuleRiskPreviewViewModel()
        XCTAssertEqual(vm.loadState, .unselected)
        XCTAssertEqual(vm.reviewableCandidateCount, 0)
        XCTAssertEqual(vm.reviewableBytesTotalState, .none)

        vm.loadSamplePreview()

        guard case let .verified(entries) = vm.loadState else {
            return XCTFail("离线 R0-R4 样例应进入 verified 状态，实际为：\(vm.loadState)")
        }

        XCTAssertEqual(entries.count, 5)
        XCTAssertTrue(entries.allSatisfy { $0.isExampleSample })
        XCTAssertTrue(entries.allSatisfy { !$0.classification.defaultSelected })

        XCTAssertEqual(vm.count(for: .r0), 1)
        XCTAssertEqual(vm.count(for: .r1), 1)
        XCTAssertEqual(vm.count(for: .r2), 1)
        XCTAssertEqual(vm.count(for: .r3), 1)
        XCTAssertEqual(vm.count(for: .r4), 1)

        let r2Entry = entries.first { $0.classification.effectiveRisk == .r2 }
        XCTAssertEqual(r2Entry?.classification.disposition, .needsEvidence)
        XCTAssertEqual(r2Entry?.classification.reasons.contains(.incompleteCoverage), true)

        let r4Entry = entries.first { $0.classification.effectiveRisk == .r4 }
        XCTAssertEqual(r4Entry?.classification.disposition, .protected)
        XCTAssertEqual(r4Entry?.classification.reasons.contains(.denylist), true)

        // 仅统计 R1 与 R3 候选（16_777_216 + 33_554_432 = 50_331_648），严格排除 R0、R2(.needsEvidence)、R4(.protected)
        XCTAssertEqual(vm.reviewableCandidateCount, 2)
        XCTAssertEqual(vm.reviewableBytesTotalState, .bounded(bytes: 50_331_648, hasUnknown: false))
    }

    @MainActor
    func testRiskFilterAndClearPreviewResetStateCleanly() {
        let vm = CleanRuleRiskPreviewViewModel()
        vm.loadSamplePreview()

        XCTAssertEqual(vm.filteredEntries.map(\.classification.effectiveRisk), [.r1, .r2, .r3, .r0, .r4])

        vm.selectedEntryID = vm.filteredEntries.first?.id
        vm.riskFilter = .r4
        XCTAssertEqual(vm.filteredEntries.count, 1)
        XCTAssertEqual(vm.filteredEntries.first?.classification.effectiveRisk, .r4)

        vm.clearPreview()
        XCTAssertEqual(vm.loadState, .unselected)
        XCTAssertNil(vm.riskFilter)
        XCTAssertNil(vm.selectedEntryID)
        XCTAssertTrue(vm.filteredEntries.isEmpty)
        XCTAssertEqual(vm.reviewableCandidateCount, 0)
        XCTAssertEqual(vm.reviewableBytesTotalState, .none)
    }

    @MainActor
    func testFailClosedRejectsCorruptedEntriesAndBoundedSumHandlesOverflowAndUnknown() {
        let vm = CleanRuleRiskPreviewViewModel()
        let candidateClassification = RuleClassification(
            disposition: .candidate,
            effectiveRisk: .r1,
            highestEvidenceRisk: .r1,
            defaultSelected: false,
            matches: [],
            reasons: [],
            protection: nil
        )

        let duplicateID = UUID()
        let duplicateEntries = [
            CleanRulePreviewEntry(
                id: duplicateID,
                displayName: "A",
                path: "/Synthetic/A",
                classification: candidateClassification,
                estimatedBytes: 1024,
                isExampleSample: true,
                evidenceSummary: "a"
            ),
            CleanRulePreviewEntry(
                id: duplicateID,
                displayName: "B",
                path: "/Synthetic/B",
                classification: candidateClassification,
                estimatedBytes: 2048,
                isExampleSample: true,
                evidenceSummary: "b"
            )
        ]
        vm.loadInjectedPreview(duplicateEntries)
        guard case .failed = vm.loadState else {
            return XCTFail("重复 ID 必须 fail-closed 拦截")
        }

        let negativeEntry = CleanRulePreviewEntry(
            id: UUID(),
            displayName: "Neg",
            path: "/Synthetic/Neg",
            classification: candidateClassification,
            estimatedBytes: -1,
            isExampleSample: true,
            evidenceSummary: "neg"
        )
        vm.loadInjectedPreview([negativeEntry])
        guard case .failed = vm.loadState else {
            return XCTFail("负体积必须 fail-closed 拦截")
        }

        let defaultSelectedClassification = RuleClassification(
            disposition: .candidate,
            effectiveRisk: .r1,
            highestEvidenceRisk: .r1,
            defaultSelected: true,
            matches: [],
            reasons: [],
            protection: nil
        )
        vm.loadInjectedPreview([
            CleanRulePreviewEntry(
                id: UUID(),
                displayName: "IllegalSelected",
                path: "/Synthetic/Selected",
                classification: defaultSelectedClassification,
                estimatedBytes: 100,
                isExampleSample: true,
                evidenceSummary: "selected"
            )
        ])
        guard case .failed = vm.loadState else {
            return XCTFail("defaultSelected == true 必须 fail-closed 拦截")
        }

        // 有界累加溢出检测：不崩溃且状态为 .overflowUnavailable
        vm.loadInjectedPreview([
            CleanRulePreviewEntry(
                id: UUID(),
                displayName: "Big 1",
                path: "/Synthetic/Big1",
                classification: candidateClassification,
                estimatedBytes: Int64.max - 10,
                isExampleSample: true,
                evidenceSummary: "big1"
            ),
            CleanRulePreviewEntry(
                id: UUID(),
                displayName: "Big 2",
                path: "/Synthetic/Big2",
                classification: candidateClassification,
                estimatedBytes: 100,
                isExampleSample: true,
                evidenceSummary: "big2"
            )
        ])
        XCTAssertEqual(vm.reviewableBytesTotalState, .overflowUnavailable)

        // 全未知体积检测：绝不显示为 0
        vm.loadInjectedPreview([
            CleanRulePreviewEntry(
                id: UUID(),
                displayName: "Unknown Size",
                path: "/Synthetic/Unknown",
                classification: candidateClassification,
                estimatedBytes: nil,
                isExampleSample: true,
                evidenceSummary: "unknown"
            )
        ])
        XCTAssertEqual(vm.reviewableBytesTotalState, .unknownOnly)
    }

    @MainActor
    func testMainWindowCleanDestinationAndBothCleanSectionsMountOffscreenInBothLanguages() {
        _ = NSApplication.shared

        let localization = LocalizationController(
            store: InMemoryLanguagePreferenceStore(initial: .zhHans),
            catalog: LocalizedCatalog.load()
        )
        let fdaChecker = FDAChecker(probe: StaticFDAProbe(outcome: .unknown))
        let vm = CleanRuleRiskPreviewViewModel()
        vm.loadSamplePreview()

        for pref in [AppLanguagePreference.zhHans, .en] {
            localization.setPreference(pref)
            for section in CleanHostSection.allCases {
                let hostWindow = NSWindow(
                    contentRect: NSRect(x: 0, y: 0, width: 920, height: 640),
                    styleMask: [.titled],
                    backing: .buffered,
                    defer: false
                )
                hostWindow.isReleasedWhenClosed = false
                defer { hostWindow.close() }

                let hostView = NSHostingView(
                    rootView: CleanReadOnlyHostPage(
                        fdaChecker: fdaChecker,
                        localization: localization,
                        initialSection: section,
                        rulePreviewViewModel: vm
                    )
                    .environment(\.locale, localization.locale)
                )
                hostWindow.contentView = hostView
                hostView.layoutSubtreeIfNeeded()
                XCTAssertTrue(hostView.window === hostWindow)
                XCTAssertFalse(hostWindow.isVisible || hostWindow.isKeyWindow)
            }

            let shellState = AppShellState(
                selectedDestination: .clean,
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
