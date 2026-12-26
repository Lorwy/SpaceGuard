import AppKit
import Foundation
@testable import SpaceGuardApp
import SpaceGuardCore
@testable import SpaceGuardRules
import SwiftUI
import XCTest

/// 设置页策略规则与 OTA 只读状态宿主页单元测试。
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
        XCTAssertFalse(vm.isArchiveCorrupted)
        XCTAssertNil(vm.archivedOTAVersion)
        XCTAssertNil(vm.lastErrorMessage)
    }

    @MainActor
    func testReadOnlyRefreshHandlesCorruptedArchiveFailClosedWithoutModifyingFile() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("spaceguard-ota-corrupt-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let archiveURL = tempDir.appendingPathComponent("ota-archive.json")
        let corruptedBytes = Data("{not-valid-ota-archive".utf8)
        try corruptedBytes.write(to: archiveURL)

        let vm = OTARulesSettingsViewModel(archiveURL: archiveURL)
        XCTAssertTrue(vm.archiveExistsOnDisk)
        XCTAssertTrue(vm.isArchiveCorrupted)
        XCTAssertNil(vm.archivedOTAVersion)
        XCTAssertNotNil(vm.lastErrorMessage)

        vm.refreshReadOnlyState()
        XCTAssertTrue(vm.isArchiveCorrupted)
        XCTAssertEqual(try Data(contentsOf: archiveURL), corruptedBytes)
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
