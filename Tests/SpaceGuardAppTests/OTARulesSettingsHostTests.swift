import AppKit
import Foundation
@testable import SpaceGuardApp
import SpaceGuardCore
import SpaceGuardRules
import SwiftUI
import XCTest

/// 设置页 OTA 签名规则包纯内存离线演练单元测试。
final class OTARulesSettingsHostTests: XCTestCase {
    @MainActor
    func testInitialStateDefaultsToBuiltinBaselineAutomaticCheckDisabledAndRollbackDisabled() {
        let vm = OTARulesOfflineDrillViewModel()
        XCTAssertFalse(vm.isAutomaticCheckEnabled)
        XCTAssertEqual(vm.builtinVersion, "1.0.0-builtin")
        XCTAssertNil(vm.activeOTAVersion)
        XCTAssertFalse(vm.canRollback)
        XCTAssertTrue(vm.allRulesDefaultUnselected)
        XCTAssertEqual(vm.activeRuleCount, 1)
        XCTAssertNil(vm.highestPublishedAt)
        XCTAssertTrue(vm.drillLogs.isEmpty)
    }

    @MainActor
    func testValidSignedUpdateActivatesAndRollbackRestoresBuiltinBaseline() {
        let vm = OTARulesOfflineDrillViewModel()
        vm.runScenario(.validSignedUpdate)

        XCTAssertFalse(vm.lastOutcomeWasError)
        XCTAssertEqual(vm.activeOTAVersion, "1.1.0-drill")
        XCTAssertTrue(vm.canRollback)
        XCTAssertTrue(vm.allRulesDefaultUnselected)
        XCTAssertEqual(vm.activeRuleCount, 2)
        XCTAssertNotNil(vm.highestPublishedAt)

        // 重复应用同版本应被防版本倒退拒绝，保持原状态不变
        let watermarkBefore = vm.highestPublishedAt
        vm.runScenario(.validSignedUpdate)
        XCTAssertTrue(vm.lastOutcomeWasError)
        XCTAssertEqual(vm.activeOTAVersion, "1.1.0-drill")
        XCTAssertEqual(vm.highestPublishedAt, watermarkBefore)

        // 一键回滚应准确恢复至内置基线
        vm.rollbackToPrevious()
        XCTAssertFalse(vm.lastOutcomeWasError)
        XCTAssertNil(vm.activeOTAVersion)
        XCTAssertFalse(vm.canRollback)
        XCTAssertEqual(vm.activeRuleCount, 1)
        XCTAssertTrue(vm.allRulesDefaultUnselected)
    }

    @MainActor
    func testTamperedSignatureDenylistConflictAndExpiredManifestAreRejectedWithoutMutatingActiveState() {
        let vm = OTARulesOfflineDrillViewModel()
        vm.runScenario(.validSignedUpdate)
        XCTAssertEqual(vm.activeOTAVersion, "1.1.0-drill")
        let expectedWatermark = vm.highestPublishedAt
        let expectedRuleCount = vm.activeRuleCount

        let invalidScenarios: [OTARulesDrillScenario] = [
            .tamperedSignature,
            .denylistConflict,
            .expiredManifest
        ]
        for scenario in invalidScenarios {
            vm.runScenario(scenario)
            XCTAssertTrue(vm.lastOutcomeWasError, "\(scenario.rawValue) 必须被真实门禁拦截")
            XCTAssertEqual(vm.activeOTAVersion, "1.1.0-drill")
            XCTAssertEqual(vm.highestPublishedAt, expectedWatermark)
            XCTAssertEqual(vm.activeRuleCount, expectedRuleCount)
            XCTAssertTrue(vm.canRollback)
            XCTAssertTrue(vm.allRulesDefaultUnselected)
        }

        vm.resetDrill()
        XCTAssertNil(vm.activeOTAVersion)
        XCTAssertFalse(vm.canRollback)
        XCTAssertNil(vm.highestPublishedAt)
        XCTAssertEqual(vm.activeRuleCount, 1)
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

        for pref in [AppLanguagePreference.zhHans, .en] {
            localization.setPreference(pref)
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 720, height: 540),
                styleMask: [.titled],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            defer { window.close() }

            let view = NSHostingView(
                rootView: SettingsView(shellState: shellState, initialTab: .otaRules)
                    .environment(\.locale, localization.locale)
            )
            window.contentView = view
            view.layoutSubtreeIfNeeded()
            XCTAssertTrue(view.window === window)
            XCTAssertFalse(window.isVisible || window.isKeyWindow)
        }
    }
}
