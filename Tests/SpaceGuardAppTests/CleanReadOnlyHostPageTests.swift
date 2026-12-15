import AppKit
import Darwin
import Foundation
@testable import SpaceGuardApp
import SpaceGuardCore
@testable import SpaceGuardRules
import SwiftUI
import XCTest

/// 主窗口 `.clean` 真实选定目录宿主页与声明式规则 R0–R4 风险分级单元测试。
final class CleanReadOnlyHostPageTests: XCTestCase {
    @MainActor
    func testRuleScanRunsRealBuiltInEngineOnTemporaryDirectoryAndResetsCleanly() async throws {
        let rawTemp = FileManager.default.temporaryDirectory.path
        let realTempPtr = try XCTUnwrap(realpath(rawTemp, nil))
        defer { free(realTempPtr) }
        let tempRoot = URL(fileURLWithPath: String(cString: realTempPtr), isDirectory: true)
            .appendingPathComponent("spaceguard-rule-scan-\(UUID().uuidString)", isDirectory: true)
        let cachesDir = tempRoot.appendingPathComponent("Library/Caches/com.real.cache", isDirectory: true)
        let logsDir = tempRoot.appendingPathComponent("Library/Logs/AppLog", isDirectory: true)
        let supportDir = tempRoot.appendingPathComponent("Library/Application Support/RealApp", isDirectory: true)
        try FileManager.default.createDirectory(at: cachesDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: logsDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: supportDir, withIntermediateDirectories: true)
        try Data("cache".utf8).write(to: cachesDir.appendingPathComponent("blob.bin"))
        try Data("log".utf8).write(to: logsDir.appendingPathComponent("app.log"))
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let vm = SelectedDirectoryRuleScanViewModel(homeDirectory: tempRoot.path)
        XCTAssertEqual(vm.loadState, .unselected)
        XCTAssertEqual(vm.reviewableCandidateCount, 0)
        XCTAssertEqual(vm.reviewableBytesTotalState, .none)

        await vm.scanDirectory(tempRoot)

        guard case let .verified(rootPath, entries, _) = vm.loadState else {
            return XCTFail("真实目录规则扫描应进入 verified 状态，实际为：\(vm.loadState)")
        }

        XCTAssertEqual(rootPath, tempRoot.path)
        XCTAssertFalse(entries.isEmpty)
        XCTAssertTrue(entries.allSatisfy { !$0.classification.defaultSelected })

        vm.riskFilter = .r2
        XCTAssertTrue(vm.filteredEntries.allSatisfy { $0.classification.effectiveRisk == .r2 })

        vm.cancelOrClear()
        XCTAssertEqual(vm.loadState, .unselected)
        XCTAssertNil(vm.riskFilter)
        XCTAssertTrue(vm.filteredEntries.isEmpty)
        XCTAssertEqual(vm.reviewableCandidateCount, 0)
        XCTAssertEqual(vm.reviewableBytesTotalState, .none)
    }

    @MainActor
    func testCleanHostPageMountsOffscreenInBothLanguagesAcrossSections() {
        _ = NSApplication.shared
        let localization = LocalizationController(
            store: InMemoryLanguagePreferenceStore(initial: .zhHans),
            catalog: LocalizedCatalog.load()
        )
        let fdaChecker = FDAChecker(probe: StaticFDAProbe(outcome: .unknown))

        for pref in [AppLanguagePreference.zhHans, .en] {
            localization.setPreference(pref)
            for section in CleanHostSection.allCases {
                let window = NSWindow(
                    contentRect: NSRect(x: 0, y: 0, width: 920, height: 640),
                    styleMask: [.titled],
                    backing: .buffered,
                    defer: false
                )
                window.isReleasedWhenClosed = false
                defer { window.close() }
                let page = CleanHostPage(
                    fdaChecker: fdaChecker,
                    localization: localization,
                    initialSection: section
                )
                let host = NSHostingView(rootView: page.environment(\.locale, localization.locale))
                window.contentView = host
                host.layoutSubtreeIfNeeded()
                XCTAssertTrue(host.window === window)
                XCTAssertFalse(window.isVisible)
                XCTAssertFalse(window.isKeyWindow)
            }
        }
    }
}
