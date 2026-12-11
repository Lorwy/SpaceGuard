import AppKit
import Foundation
@testable import SpaceGuardApp
import SpaceGuardCore
import SpaceGuardRules
import SwiftUI
import XCTest

/// 设置页 OTA 签名规则包纯内存离线演练单元测试（含多版本升级、逐级回滚、防重放与四层优先级校验）。
final class OTARulesSettingsHostTests: XCTestCase {
    @MainActor
    func testInitialBaselineStateAndFourLayerBaselineProbes() {
        let vm = OTARulesOfflineDrillViewModel()
        XCTAssertFalse(vm.isAutomaticCheckEnabled)
        XCTAssertEqual(vm.builtinVersion, "1.0.0-builtin")
        XCTAssertEqual(vm.localVersion, "1.0.0-local")
        XCTAssertNil(vm.activeOTAVersion)
        XCTAssertFalse(vm.canRollback)
        XCTAssertTrue(vm.rollbackHistoryVersions.isEmpty)
        XCTAssertTrue(vm.allRulesDefaultUnselected)
        XCTAssertEqual(vm.activeRuleCount, 3)
        XCTAssertNil(vm.highestPublishedAt)
        XCTAssertTrue(vm.drillLogs.isEmpty)

        assertProbes(
            vm.precedenceProbes,
            expected: [
                ("probe.denylist", .denylist, nil, [], .protected, .r4),
                ("probe.shared", .local, "local.drill.shared", [.local, .builtIn], .needsEvidence, .r2),
                ("probe.ota.v1", .unmatched, nil, [], .unmatched, nil),
                ("probe.ota.v2", .unmatched, nil, [], .unmatched, nil),
                ("probe.builtin", .builtIn, "builtin.preview.cache", [.builtIn], .candidate, .r1)
            ]
        )
    }

    @MainActor
    func testSequentialUpgradeStepwiseRollbackAndAntiReplayWatermark() {
        let vm = OTARulesOfflineDrillViewModel()

        // 第一步：升级到 1.1.0-drill
        vm.runScenario(.validSignedUpdate)
        XCTAssertFalse(vm.lastOutcomeWasError)
        XCTAssertEqual(vm.activeOTAVersion, "1.1.0-drill")
        XCTAssertTrue(vm.canRollback)
        XCTAssertEqual(vm.rollbackHistoryVersions, [])
        XCTAssertEqual(vm.activeRuleCount, 5)
        XCTAssertTrue(vm.allRulesDefaultUnselected)
        let watermarkV1 = vm.highestPublishedAt
        XCTAssertNotNil(watermarkV1)

        assertProbes(
            vm.precedenceProbes,
            expected: [
                ("probe.denylist", .denylist, nil, [], .protected, .r4),
                ("probe.shared", .local, "local.drill.shared", [.local, .ota, .builtIn], .needsEvidence, .r2),
                ("probe.ota.v1", .ota, "ota.drill.cache", [.ota], .candidate, .r1),
                ("probe.ota.v2", .unmatched, nil, [], .unmatched, nil),
                ("probe.builtin", .builtIn, "builtin.preview.cache", [.builtIn], .candidate, .r1)
            ]
        )

        // 第二步：连续升级到 1.2.0-drill
        vm.runScenario(.validSignedUpdateV2)
        XCTAssertFalse(vm.lastOutcomeWasError)
        XCTAssertEqual(vm.activeOTAVersion, "1.2.0-drill")
        XCTAssertTrue(vm.canRollback)
        XCTAssertEqual(vm.rollbackHistoryVersions, ["1.1.0-drill"])
        XCTAssertEqual(vm.activeRuleCount, 6)
        XCTAssertTrue(vm.allRulesDefaultUnselected)
        let watermarkV2 = vm.highestPublishedAt
        XCTAssertNotNil(watermarkV2)
        if let watermarkV1, let watermarkV2 {
            XCTAssertGreaterThan(watermarkV2, watermarkV1)
        }

        assertProbes(
            vm.precedenceProbes,
            expected: [
                ("probe.denylist", .denylist, nil, [], .protected, .r4),
                ("probe.shared", .local, "local.drill.shared", [.local, .ota, .builtIn], .needsEvidence, .r2),
                ("probe.ota.v1", .ota, "ota.drill.cache", [.ota], .candidate, .r1),
                ("probe.ota.v2", .ota, "ota.drill.v2.logs", [.ota], .candidate, .r2),
                ("probe.builtin", .builtIn, "builtin.preview.cache", [.builtIn], .candidate, .r1)
            ]
        )

        // 第一次一键回滚：1.2.0-drill -> 1.1.0-drill（水位线不得倒退）
        vm.rollbackToPrevious()
        XCTAssertFalse(vm.lastOutcomeWasError)
        XCTAssertEqual(vm.activeOTAVersion, "1.1.0-drill")
        XCTAssertTrue(vm.canRollback)
        XCTAssertEqual(vm.rollbackHistoryVersions, [])
        XCTAssertEqual(vm.activeRuleCount, 5)
        XCTAssertEqual(vm.highestPublishedAt, watermarkV2)
        XCTAssertTrue(vm.allRulesDefaultUnselected)

        assertProbes(
            vm.precedenceProbes,
            expected: [
                ("probe.denylist", .denylist, nil, [], .protected, .r4),
                ("probe.shared", .local, "local.drill.shared", [.local, .ota, .builtIn], .needsEvidence, .r2),
                ("probe.ota.v1", .ota, "ota.drill.cache", [.ota], .candidate, .r1),
                ("probe.ota.v2", .unmatched, nil, [], .unmatched, nil),
                ("probe.builtin", .builtIn, "builtin.preview.cache", [.builtIn], .candidate, .r1)
            ]
        )

        // 回滚后重放 1.1.0 与 1.2.0 均必须被防重放水位线拒收
        vm.runScenario(.validSignedUpdate)
        XCTAssertTrue(vm.lastOutcomeWasError)
        XCTAssertEqual(vm.activeOTAVersion, "1.1.0-drill")
        XCTAssertEqual(vm.highestPublishedAt, watermarkV2)

        vm.runScenario(.validSignedUpdateV2)
        XCTAssertTrue(vm.lastOutcomeWasError)
        XCTAssertEqual(vm.activeOTAVersion, "1.1.0-drill")
        XCTAssertEqual(vm.highestPublishedAt, watermarkV2)

        // 第二次一键回滚：1.1.0-drill -> 本地+内置基线（仍保留最高水位线）
        vm.rollbackToPrevious()
        XCTAssertFalse(vm.lastOutcomeWasError)
        XCTAssertNil(vm.activeOTAVersion)
        XCTAssertFalse(vm.canRollback)
        XCTAssertEqual(vm.rollbackHistoryVersions, [])
        XCTAssertEqual(vm.activeRuleCount, 3)
        XCTAssertEqual(vm.highestPublishedAt, watermarkV2)
        XCTAssertTrue(vm.allRulesDefaultUnselected)

        assertProbes(
            vm.precedenceProbes,
            expected: [
                ("probe.denylist", .denylist, nil, [], .protected, .r4),
                ("probe.shared", .local, "local.drill.shared", [.local, .builtIn], .needsEvidence, .r2),
                ("probe.ota.v1", .unmatched, nil, [], .unmatched, nil),
                ("probe.ota.v2", .unmatched, nil, [], .unmatched, nil),
                ("probe.builtin", .builtIn, "builtin.preview.cache", [.builtIn], .candidate, .r1)
            ]
        )

        // 回到基线后仍禁止重放历史 1.1.0 / 1.2.0，直至显式 resetDrill()
        vm.runScenario(.validSignedUpdate)
        XCTAssertTrue(vm.lastOutcomeWasError)
        XCTAssertNil(vm.activeOTAVersion)

        vm.runScenario(.validSignedUpdateV2)
        XCTAssertTrue(vm.lastOutcomeWasError)
        XCTAssertNil(vm.activeOTAVersion)

        vm.resetDrill()
        XCTAssertNil(vm.highestPublishedAt)
        vm.runScenario(.validSignedUpdate)
        XCTAssertFalse(vm.lastOutcomeWasError)
        XCTAssertEqual(vm.activeOTAVersion, "1.1.0-drill")
    }

    @MainActor
    func testDirectV2UpgradeRejectsDowngradeToV1AndRollsBackDirectlyToBaseline() {
        let vm = OTARulesOfflineDrillViewModel()

        vm.runScenario(.validSignedUpdateV2)
        XCTAssertFalse(vm.lastOutcomeWasError)
        XCTAssertEqual(vm.activeOTAVersion, "1.2.0-drill")
        XCTAssertTrue(vm.rollbackHistoryVersions.isEmpty)
        let watermarkV2 = vm.highestPublishedAt

        vm.runScenario(.validSignedUpdate)
        XCTAssertTrue(vm.lastOutcomeWasError)
        XCTAssertEqual(vm.activeOTAVersion, "1.2.0-drill")
        XCTAssertEqual(vm.highestPublishedAt, watermarkV2)

        vm.rollbackToPrevious()
        XCTAssertFalse(vm.lastOutcomeWasError)
        XCTAssertNil(vm.activeOTAVersion)
        XCTAssertFalse(vm.canRollback)
        XCTAssertEqual(vm.activeRuleCount, 3)
        XCTAssertEqual(vm.highestPublishedAt, watermarkV2)
    }

    @MainActor
    func testInvalidPackagesDoNotMutateActiveMultiVersionStateOrRollbackStack() {
        let vm = OTARulesOfflineDrillViewModel()
        vm.runScenario(.validSignedUpdate)
        vm.runScenario(.validSignedUpdateV2)

        XCTAssertEqual(vm.activeOTAVersion, "1.2.0-drill")
        XCTAssertEqual(vm.rollbackHistoryVersions, ["1.1.0-drill"])
        let expectedWatermark = vm.highestPublishedAt
        let expectedRuleCount = vm.activeRuleCount
        let expectedProbes = vm.precedenceProbes

        let invalidScenarios: [OTARulesDrillScenario] = [
            .tamperedSignature,
            .denylistConflict,
            .expiredManifest
        ]
        for scenario in invalidScenarios {
            vm.runScenario(scenario)
            XCTAssertTrue(vm.lastOutcomeWasError, "\(scenario.rawValue) 必须被真实门禁拦截")
            XCTAssertEqual(vm.activeOTAVersion, "1.2.0-drill")
            XCTAssertEqual(vm.rollbackHistoryVersions, ["1.1.0-drill"])
            XCTAssertEqual(vm.highestPublishedAt, expectedWatermark)
            XCTAssertEqual(vm.activeRuleCount, expectedRuleCount)
            XCTAssertEqual(vm.precedenceProbes, expectedProbes)
            XCTAssertTrue(vm.canRollback)
            XCTAssertTrue(vm.allRulesDefaultUnselected)
        }

        vm.resetDrill()
        XCTAssertNil(vm.activeOTAVersion)
        XCTAssertFalse(vm.canRollback)
        XCTAssertTrue(vm.rollbackHistoryVersions.isEmpty)
        XCTAssertNil(vm.highestPublishedAt)
        XCTAssertEqual(vm.activeRuleCount, 3)
        XCTAssertTrue(vm.drillLogs.isEmpty)
    }

    @MainActor
    func testSettingsViewOTARulesTabMountsOffscreenInBothLanguages() {
        _ = NSApplication.shared

        let localization = LocalizationController(
            store: InMemoryLanguagePreferenceStore(initial: .zhHans),
            catalog: LocalizedCatalog.load()
        )
        let shellState = AppShellState(
            localization: localization,
            fdaChecker: FDAChecker(probe: StaticFDAProbe(outcome: .unknown))
        )

        let activeDrillVM = OTARulesOfflineDrillViewModel()
        activeDrillVM.runScenario(.validSignedUpdate)
        activeDrillVM.runScenario(.validSignedUpdateV2)

        let viewModels: [OTARulesOfflineDrillViewModel?] = [nil, activeDrillVM]
        for drillVM in viewModels {
            for pref in [AppLanguagePreference.zhHans, .en] {
                localization.setPreference(pref)
                let window = NSWindow(
                    contentRect: NSRect(x: 0, y: 0, width: 760, height: 640),
                    styleMask: [.titled],
                    backing: .buffered,
                    defer: false
                )
                window.isReleasedWhenClosed = false
                defer { window.close() }

                let view = NSHostingView(
                    rootView: SettingsView(
                        shellState: shellState,
                        initialTab: .otaRules,
                        otaDrillViewModel: drillVM
                    )
                    .environment(\.locale, localization.locale)
                )
                window.contentView = view
                view.layoutSubtreeIfNeeded()
                XCTAssertTrue(view.window === window)
                XCTAssertFalse(window.isVisible || window.isKeyWindow)
            }
        }
    }

    private func assertProbes(
        _ actual: [OTARulesPrecedenceProbeResult],
        expected: [(
            id: String,
            layer: OTARulesWinningLayer,
            ruleID: String?,
            sources: [RuleSource],
            disposition: RuleDisposition,
            risk: RiskLevel?
        )],
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertEqual(actual.count, expected.count, file: file, line: line)
        for (probe, exp) in zip(actual, expected) {
            XCTAssertEqual(probe.id, exp.id, file: file, line: line)
            XCTAssertEqual(probe.winningLayer, exp.layer, "探针 \(exp.id) 命中层不符", file: file, line: line)
            XCTAssertEqual(probe.winningRuleID, exp.ruleID, "探针 \(exp.id) 规则 ID 不符", file: file, line: line)
            XCTAssertEqual(probe.matchedSources, exp.sources, "探针 \(exp.id) 来源链不符", file: file, line: line)
            XCTAssertEqual(probe.disposition, exp.disposition, "探针 \(exp.id) 分类结论不符", file: file, line: line)
            XCTAssertEqual(probe.effectiveRisk, exp.risk, "探针 \(exp.id) 有效风险不符", file: file, line: line)
            XCTAssertFalse(probe.defaultSelected, "探针 \(exp.id) 禁止 defaultSelected == true", file: file, line: line)
        }
    }
}
