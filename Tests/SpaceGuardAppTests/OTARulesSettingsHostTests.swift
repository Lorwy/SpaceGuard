import AppKit
import CryptoKit
import Foundation
@testable import SpaceGuardApp
import SpaceGuardCore
@testable import SpaceGuardRules
import SwiftUI
import XCTest

/// 设置页策略规则与真实 OTA 热更宿主页单元测试。
final class OTARulesSettingsHostTests: XCTestCase {
    @MainActor
    func testInitialStateLoadsBuiltInRulesWithZeroDefaultSelectionAndDoesNotCreateArchiveFile() {
        let missingArchiveURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("spaceguard-ota-test-\(UUID().uuidString)/ota-archive.json")

        let vm = OTARulesSettingsViewModel(archiveURL: missingArchiveURL)
        XCTAssertFalse(vm.isAutomaticCheckEnabled)
        XCTAssertEqual(vm.builtinVersion, BuiltInRulePack.version)
        XCTAssertGreaterThanOrEqual(vm.builtinRules.count, 4)
        XCTAssertTrue(vm.allRulesDefaultUnselected)
        XCTAssertFalse(vm.archiveExistsOnDisk)
        XCTAssertFalse(FileManager.default.fileExists(atPath: missingArchiveURL.path))
        XCTAssertNil(vm.activeOTAVersion)
        XCTAssertFalse(vm.canRollback)
    }

    @MainActor
    func testValidateInputsRejectsNonHTTPSAndInvalidPublicKey() async {
        let missingArchiveURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("spaceguard-ota-validate-\(UUID().uuidString)/ota-archive.json")
        let vm = OTARulesSettingsViewModel(archiveURL: missingArchiveURL)

        vm.endpointURLString = "http://insecure.example.org/ota"
        vm.publicKeyBase64 = Data(repeating: 1, count: 32).base64EncodedString()
        await vm.checkAndApplyUpdate()
        XCTAssertNotNil(vm.lastErrorMessage)
        XCTAssertFalse(FileManager.default.fileExists(atPath: missingArchiveURL.path))

        vm.endpointURLString = "https://rules.example.org/ota"
        vm.publicKeyBase64 = "not-valid-key"
        await vm.checkAndApplyUpdate()
        XCTAssertNotNil(vm.lastErrorMessage)
    }

    @MainActor
    func testSettingsViewOTARulesTabMountsOffscreenInBothLanguages() {
        _ = NSApplication.shared
        let localization = LocalizationController(
            store: InMemoryLanguagePreferenceStore(initial: .zhHans),
            catalog: LocalizedCatalog.load()
        )
        let shellState = AppShellState(localization: localization)

        for pref in [AppLanguagePreference.zhHans, .en] {
            localization.setPreference(pref)
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 760, height: 600),
                styleMask: [.titled],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            defer { window.close() }
            let view = SettingsView(shellState: shellState, initialTab: .otaRules)
            let host = NSHostingView(rootView: view)
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            XCTAssertTrue(host.window === window)
            XCTAssertFalse(window.isVisible)
        }
    }
}
