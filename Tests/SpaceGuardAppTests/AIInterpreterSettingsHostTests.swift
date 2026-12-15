import AppKit
import Foundation
@testable import SpaceGuardAI
@testable import SpaceGuardApp
import SpaceGuardCore
import SwiftUI
import XCTest

/// 设置页端内 AI 解释器真实宿主页测试（默认 `.off`、元数据采集器、逐次一次性授权）。
final class AIInterpreterSettingsHostTests: XCTestCase {
    @MainActor
    func testMakeAuthorizedViewModelStartsDisabledAndBindsRealHomeDirectory() {
        let vm = AIInterpreterSettingsHostView.makeAuthorizedViewModel(locale: .zhHans)
        XCTAssertTrue(vm.isAuthorizedTransportEnabled)
        XCTAssertEqual(vm.mode, .off)
        XCTAssertFalse(vm.hasPendingOneShotConsent)
        XCTAssertNil(vm.evaluation)
    }

    func testLocalAITargetInspectorBuildsContextFromRealTemporaryFileAndDirectory() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("spaceguard-ai-inspect-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fileURL = tempDir.appendingPathComponent("notes.log")
        try Data("hello-world".utf8).write(to: fileURL)

        let dirContext = LocalAITargetInspector.inspect(url: tempDir)
        XCTAssertEqual(dirContext?.rawPath, tempDir.path)
        XCTAssertEqual(dirContext?.isDirectory, true)
        XCTAssertEqual(dirContext?.fileCount, 1)
        XCTAssertEqual(dirContext?.sampleEntries, ["notes.log"])
        XCTAssertEqual(dirContext?.extensionHistogram["log"], 1)

        let fileContext = LocalAITargetInspector.inspect(url: fileURL)
        XCTAssertEqual(fileContext?.rawPath, fileURL.path)
        XCTAssertEqual(fileContext?.isDirectory, false)
        XCTAssertEqual(fileContext?.fileCount, 1)
        XCTAssertEqual(fileContext?.logicalBytes, 11)

        let missingURL = tempDir.appendingPathComponent("missing.txt")
        XCTAssertNil(LocalAITargetInspector.inspect(url: missingURL))
    }

    @MainActor
    func testSettingsViewAIInterpreterTabMountsOffscreenInBothLanguages() {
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
            let view = SettingsView(shellState: shellState, initialTab: .aiInterpreter)
            let host = NSHostingView(rootView: view)
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            XCTAssertTrue(host.window === window)
            XCTAssertFalse(window.isVisible)
        }
    }
}
