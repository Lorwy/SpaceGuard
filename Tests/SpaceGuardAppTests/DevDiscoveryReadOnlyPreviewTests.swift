import AppKit
import Foundation
@testable import SpaceGuardApp
import SpaceGuardCore
@testable import SpaceGuardRules
import SwiftUI
import XCTest

/// 主窗口 `.clean` AI/Dev 工程发现与脏 Git Worktree 保护只读预览单元测试。
final class DevDiscoveryReadOnlyPreviewTests: XCTestCase {
    @MainActor
    func testSamplePreviewRunsRealDevDiscoveryCoveringStaleRustActiveBuildAndDirtyWorktree() {
        let vm = DevDiscoveryReadOnlyPreviewViewModel()
        XCTAssertEqual(vm.loadState, .unselected)
        XCTAssertEqual(vm.reviewOnlyCount, 0)
        XCTAssertTrue(vm.allReclaimableUnknown)

        vm.loadSamplePreview()

        guard case let .verified(report) = vm.loadState else {
            return XCTFail("离线 AI/Dev 样例应进入 verified 状态，实际为：\(vm.loadState)")
        }

        XCTAssertEqual(report.projects.count, 3)
        XCTAssertEqual(report.candidates.count, 3)
        XCTAssertTrue(report.candidates.allSatisfy { !$0.defaultSelected })
        XCTAssertTrue(vm.allReclaimableUnknown)
        XCTAssertEqual(vm.reviewOnlyCount, 1)

        let staleRust = report.candidates.first {
            $0.kind == .rustFingerprint && $0.projectPath.hasSuffix("/rust-stale")
        }
        XCTAssertEqual(staleRust?.disposition, .reviewOnly)
        XCTAssertEqual(staleRust?.risk, .r2)

        let activeRust = report.candidates.first {
            $0.kind == .rustFingerprint && $0.projectPath.hasSuffix("/rust-active")
        }
        XCTAssertEqual(activeRust?.disposition, .keep)
        XCTAssertEqual(activeRust?.reasons.contains(.activeBuild), true)

        let dirtyWorktree = report.candidates.first { $0.kind == .gitWorktree }
        XCTAssertEqual(dirtyWorktree?.disposition, .keep)
        XCTAssertEqual(dirtyWorktree?.reasons.contains(.dirtyWorktree), true)
        XCTAssertEqual(dirtyWorktree?.reasons.contains(.unpushedCommits), true)
    }

    @MainActor
    func testDispositionFilterClearAndFailClosedRejectInvalidReports() {
        let vm = DevDiscoveryReadOnlyPreviewViewModel()
        vm.loadSamplePreview()

        vm.dispositionFilter = .keep
        XCTAssertEqual(vm.filteredCandidates.count, 2)
        XCTAssertTrue(vm.filteredCandidates.allSatisfy { $0.disposition == .keep })

        vm.dispositionFilter = .reviewOnly
        XCTAssertEqual(vm.filteredCandidates.count, 1)
        XCTAssertTrue(vm.filteredCandidates.allSatisfy { $0.disposition == .reviewOnly })

        vm.clearPreview()
        XCTAssertEqual(vm.loadState, .unselected)
        XCTAssertNil(vm.dispositionFilter)
        XCTAssertTrue(vm.filteredCandidates.isEmpty)
        XCTAssertEqual(vm.reviewOnlyCount, 0)

        let negativeSkipped = DevDiscoveryReport(projects: [], candidates: [], skippedEntries: -1)
        vm.loadInjectedReport(negativeSkipped)
        guard case .failed = vm.loadState else {
            return XCTFail("负 skippedEntries 必须 fail-closed 拦截")
        }

        let dupCandidate = DevCandidate(
            kind: .gitWorktree,
            projectPath: "/Synthetic/wt",
            path: "/Synthetic/wt",
            disposition: .keep,
            risk: .r3,
            reasons: [.dirtyWorktree],
            fingerprintLastUseHint: nil,
            size: DevObservedSize(entryAllocatedBytes: 4096, blockSharing: .unknown)
        )
        vm.loadInjectedReport(DevDiscoveryReport(projects: [], candidates: [dupCandidate, dupCandidate], skippedEntries: 0))
        guard case .failed = vm.loadState else {
            return XCTFail("重复候选必须 fail-closed 拦截")
        }

        let negativeBytesCandidate = DevCandidate(
            kind: .rustFingerprint,
            projectPath: "/Synthetic/rust",
            path: "/Synthetic/rust/target/debug/.fingerprint/a",
            disposition: .reviewOnly,
            risk: .r2,
            reasons: [],
            fingerprintLastUseHint: nil,
            size: DevObservedSize(entryAllocatedBytes: -10, blockSharing: .unknown)
        )
        vm.loadInjectedReport(DevDiscoveryReport(projects: [], candidates: [negativeBytesCandidate], skippedEntries: 0))
        guard case .failed = vm.loadState else {
            return XCTFail("负 entryAllocatedBytes 必须 fail-closed 拦截")
        }
    }

    @MainActor
    func testCleanReadOnlyHostPageDevDiscoverySectionMountsOffscreenInBothLanguages() {
        _ = NSApplication.shared

        let localization = LocalizationController(
            store: InMemoryLanguagePreferenceStore(initial: .zhHans),
            catalog: LocalizedCatalog.load()
        )
        let fdaChecker = FDAChecker(probe: StaticFDAProbe(outcome: .unknown))
        let vm = DevDiscoveryReadOnlyPreviewViewModel()
        vm.loadSamplePreview()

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

            let view = NSHostingView(
                rootView: CleanReadOnlyHostPage(
                    fdaChecker: fdaChecker,
                    localization: localization,
                    initialSection: .devDiscoveryPreview,
                    devDiscoveryViewModel: vm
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
