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

    @MainActor
    func testFilterOptionsSeparateKeepAndProtectedAndDiscloseSkippedEntries() {
        let localization = LocalizationController(
            store: InMemoryLanguagePreferenceStore(initial: .zhHans),
            catalog: LocalizedCatalog.load()
        )
        let vm = DevDiscoveryReadOnlyPreviewViewModel()
        let report = DevDiscoveryReport(
            projects: [],
            candidates: [
                DevCandidate(
                    kind: .rustFingerprint,
                    projectPath: "/Synthetic/rust-review",
                    path: "/Synthetic/rust-review/target/debug/.fingerprint/a",
                    disposition: .reviewOnly,
                    risk: .r2,
                    reasons: [],
                    fingerprintLastUseHint: nil,
                    size: DevObservedSize(entryAllocatedBytes: 4096, blockSharing: .unknown)
                ),
                DevCandidate(
                    kind: .rustFingerprint,
                    projectPath: "/Synthetic/rust-keep",
                    path: "/Synthetic/rust-keep/target/debug/.fingerprint/b",
                    disposition: .keep,
                    risk: .r2,
                    reasons: [.activeBuild],
                    fingerprintLastUseHint: nil,
                    size: DevObservedSize(entryAllocatedBytes: 4096, blockSharing: .unknown)
                ),
                DevCandidate(
                    kind: .gitWorktree,
                    projectPath: "/Synthetic/wt-protected",
                    path: "/Synthetic/wt-protected",
                    disposition: .protected,
                    risk: .r4,
                    reasons: [.protectedPath],
                    fingerprintLastUseHint: nil,
                    size: DevObservedSize(entryAllocatedBytes: 4096, blockSharing: .unknown)
                ),
                DevCandidate(
                    kind: .gitWorktree,
                    projectPath: "/Synthetic/wt-unknown",
                    path: "/Synthetic/wt-unknown",
                    disposition: .needsEvidence,
                    risk: .r3,
                    reasons: [.worktreeStateUnknown],
                    fingerprintLastUseHint: nil,
                    size: DevObservedSize(entryAllocatedBytes: 4096, blockSharing: .unknown)
                )
            ],
            skippedEntries: 3
        )
        vm.loadInjectedReport(report)
        let zeroSkippedReport = DevDiscoveryReport(projects: [], candidates: report.candidates, skippedEntries: 0)

        for (pref, english) in [(AppLanguagePreference.zhHans, false), (.en, true)] {
            localization.setPreference(pref)
            let view = DevDiscoveryReadOnlyPreviewView(localization: localization, viewModel: vm)
            XCTAssertEqual(
                view.filterOptions.map(\.disposition),
                [nil, .reviewOnly, .keep, .protected, .needsEvidence]
            )
            XCTAssertEqual(
                view.filterOptions.map(\.title),
                english
                    ? ["All (4)", "Review Only (1)", "Keep (1)", "Protected (1)", "Needs Evidence (1)"]
                    : ["全部 (4)", "仅预览 (1)", "保留 (1)", "强制保护 (1)", "缺证据 (1)"]
            )
            XCTAssertEqual(
                view.skippedEntriesNotice(for: report),
                english
                    ? "Skipped 3 unverified or incomplete entries."
                    : "已跳过 3 条未核验或不完整条目。"
            )
            XCTAssertNil(view.skippedEntriesNotice(for: zeroSkippedReport))
            XCTAssertEqual(
                view.emptyFilterNotice,
                english ? "No candidates match the selected filter." : "当前筛选条件下无匹配候选项。"
            )
        }

        vm.dispositionFilter = .keep
        XCTAssertEqual(vm.filteredCandidates.map(\.disposition), [.keep])
        vm.dispositionFilter = .protected
        XCTAssertEqual(vm.filteredCandidates.map(\.disposition), [.protected])

        // 默认离线样例无 .protected / .needsEvidence 候选，切换后应为空结果并保持 0 项。
        vm.loadSamplePreview()
        for emptyDisposition in [DevCandidateDisposition.protected, .needsEvidence] {
            vm.dispositionFilter = emptyDisposition
            XCTAssertTrue(vm.filteredCandidates.isEmpty)
        }
    }

    @MainActor
    func testInjectedProtectedAndSkippedReportMountsOffscreenInBothLanguages() {
        _ = NSApplication.shared
        let localization = LocalizationController(
            store: InMemoryLanguagePreferenceStore(initial: .zhHans),
            catalog: LocalizedCatalog.load()
        )
        let vm = DevDiscoveryReadOnlyPreviewViewModel()
        let report = DevDiscoveryReport(
            projects: [],
            candidates: [
                DevCandidate(
                    kind: .gitWorktree,
                    projectPath: "/Synthetic/wt-protected",
                    path: "/Synthetic/wt-protected",
                    disposition: .protected,
                    risk: .r4,
                    reasons: [.protectedPath],
                    fingerprintLastUseHint: nil,
                    size: DevObservedSize(entryAllocatedBytes: 0, blockSharing: .unknown)
                ),
                DevCandidate(
                    kind: .rustFingerprint,
                    projectPath: "/Synthetic/rust-keep",
                    path: "/Synthetic/rust-keep/target/debug/.fingerprint/c",
                    disposition: .keep,
                    risk: .r2,
                    reasons: [.activeBuild],
                    fingerprintLastUseHint: nil,
                    size: DevObservedSize(entryAllocatedBytes: 4096, blockSharing: .unknown)
                )
            ],
            skippedEntries: 2
        )
        vm.loadInjectedReport(report)
        XCTAssertTrue(vm.allReclaimableUnknown)
        XCTAssertTrue(report.candidates.allSatisfy { !$0.defaultSelected })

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

            let view = DevDiscoveryReadOnlyPreviewView(localization: localization, viewModel: vm)
            let host = NSHostingView(rootView: view.environment(\.locale, localization.locale))
            window.contentView = host

            for filter in [DevCandidateDisposition.protected, .keep, .needsEvidence, nil] {
                vm.dispositionFilter = filter
                host.layoutSubtreeIfNeeded()
                XCTAssertTrue(host.window === window)
                XCTAssertFalse(window.isVisible || window.isKeyWindow)
            }
        }
    }
}
