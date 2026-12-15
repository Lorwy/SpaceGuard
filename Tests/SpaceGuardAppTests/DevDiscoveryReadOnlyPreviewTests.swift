import AppKit
import Darwin
import Foundation
@testable import SpaceGuardApp
import SpaceGuardCore
@testable import SpaceGuardRules
import SwiftUI
import XCTest

/// 主窗口 `.clean` 真实选定目录 AI/Dev 工程发现单元测试。
final class DevDiscoveryReadOnlyPreviewTests: XCTestCase {
    @MainActor
    func testSelectedDirectoryDevDiscoveryFindsRealRustAndGitProjectInTemporaryDirectory() async throws {
        let rawTemp = FileManager.default.temporaryDirectory.path
        let realTempPtr = try XCTUnwrap(realpath(rawTemp, nil))
        defer { free(realTempPtr) }
        let tempRoot = URL(fileURLWithPath: String(cString: realTempPtr), isDirectory: true)
            .appendingPathComponent("spaceguard-dev-discovery-\(UUID().uuidString)", isDirectory: true)
        let rustProject = tempRoot.appendingPathComponent("rust-project", isDirectory: true)
        let fingerprintDir = rustProject.appendingPathComponent("target/debug/.fingerprint/pkg-a", isDirectory: true)
        let gitWorktree = tempRoot.appendingPathComponent("linked-wt", isDirectory: true)
        try FileManager.default.createDirectory(at: fingerprintDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: gitWorktree, withIntermediateDirectories: true)
        try Data("[package]\nname = \"demo\"\n".utf8).write(to: rustProject.appendingPathComponent("Cargo.toml"))
        try Data("gitdir: /tmp/main/.git/worktrees/linked-wt\n".utf8).write(to: gitWorktree.appendingPathComponent(".git"))
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let vm = SelectedDirectoryDevDiscoveryViewModel(homeDirectory: tempRoot.path)
        XCTAssertEqual(vm.loadState, .unselected)
        XCTAssertEqual(vm.reviewOnlyCount, 0)

        await vm.scanDirectory(tempRoot)

        guard case let .verified(rootPath, report) = vm.loadState else {
            return XCTFail("真实目录 DevDiscovery 扫描应进入 verified 状态，实际为：\(vm.loadState)")
        }

        XCTAssertEqual(rootPath, tempRoot.path)
        XCTAssertEqual(report.projects.count, 2)
        XCTAssertEqual(report.candidates.count, 2)
        XCTAssertTrue(report.candidates.allSatisfy { !$0.defaultSelected })
        XCTAssertTrue(report.candidates.allSatisfy { $0.size.estimatedReclaimableBytes == nil })

        vm.dispositionFilter = .needsEvidence
        XCTAssertTrue(vm.filteredCandidates.allSatisfy { $0.disposition == .needsEvidence })

        vm.cancelOrClear()
        XCTAssertEqual(vm.loadState, .unselected)
        XCTAssertNil(vm.dispositionFilter)
        XCTAssertTrue(vm.filteredCandidates.isEmpty)
    }

    @MainActor
    func testCleanHostPageDevDiscoverySectionMountsOffscreenInBothLanguages() {
        _ = NSApplication.shared
        let localization = LocalizationController(
            store: InMemoryLanguagePreferenceStore(initial: .zhHans),
            catalog: LocalizedCatalog.load()
        )
        let fdaChecker = FDAChecker(probe: StaticFDAProbe(outcome: .unknown))

        for pref in [AppLanguagePreference.zhHans, .en] {
            localization.setPreference(pref)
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
                initialSection: .devDiscovery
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
