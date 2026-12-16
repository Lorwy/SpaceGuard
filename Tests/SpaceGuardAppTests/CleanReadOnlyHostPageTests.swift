import AppKit
import Darwin
import Foundation
@testable import SpaceGuardApp
import SpaceGuardCore
@testable import SpaceGuardRules
import SpaceGuardScanner
import SpaceGuardStorage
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

        guard case let .verified(summary) = vm.loadState else {
            return XCTFail("真实目录规则扫描应进入 verified 状态，实际为：\(vm.loadState)")
        }

        XCTAssertEqual(summary.rootPath, tempRoot.path)
        XCTAssertFalse(summary.entries.isEmpty)
        XCTAssertFalse(summary.isPreviewTruncated)
        XCTAssertEqual(summary.previewedCount, summary.totalScannedEntries)
        XCTAssertTrue(summary.entries.allSatisfy { !$0.classification.defaultSelected })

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
    func testRuleScanExceedingPreviewLimitSeparatesScanCoverageFromTruncatedPreviewSubset() async throws {
        // 1. 真实临时目录超上限验证（超过 previewLimit=3，且根节点不占用预览额度）
        let rawTemp = FileManager.default.temporaryDirectory.path
        let realTempPtr = try XCTUnwrap(realpath(rawTemp, nil))
        defer { free(realTempPtr) }
        let tempRoot = URL(fileURLWithPath: String(cString: realTempPtr), isDirectory: true)
            .appendingPathComponent("spaceguard-rule-cap-\(UUID().uuidString)", isDirectory: true)
        let cachesDir = tempRoot.appendingPathComponent("Library/Caches/com.real.cap", isDirectory: true)
        try FileManager.default.createDirectory(at: cachesDir, withIntermediateDirectories: true)
        for index in 1...6 {
            try Data(repeating: 0x42, count: 1_024).write(to: cachesDir.appendingPathComponent("item-\(index).cache"))
        }
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let realVM = SelectedDirectoryRuleScanViewModel(homeDirectory: tempRoot.path, previewLimit: 3)
        await realVM.scanDirectory(tempRoot)
        guard case let .verified(realSummary) = realVM.loadState else {
            return XCTFail("真实临时目录超限扫描应进入 verified 状态")
        }
        XCTAssertTrue(realSummary.isScanCoverageComplete)
        XCTAssertEqual(realSummary.previewedCount, 3)
        XCTAssertGreaterThan(realSummary.totalScannedEntries, 3)
        XCTAssertTrue(realSummary.isPreviewTruncated)
        XCTAssertTrue(realVM.isPreviewTruncated)

        // 2. 550 非根条目 + 1 根节点夹具验证默认 500 上限，确保覆盖完整与预览 500/550 严格分离
        let homePath = "/Users/clean-preview-cap-test"
        let rootPath = "\(homePath)/Library/Caches/LargeDir"
        let rootEntry = makeScannedEntry(path: rootPath, fileID: 1, fileType: .directory, allocatedBytes: 0)
        let childEntries = (1...550).map { idx in
            makeScannedEntry(
                path: "\(rootPath)/entry-\(idx).cache",
                fileID: UInt64(100 + idx),
                fileType: .regularFile,
                allocatedBytes: 4_096
            )
        }
        let vm550 = SelectedDirectoryRuleScanViewModel(
            homeDirectory: homePath,
            runDirectoryScan: { url in
                Self.makeCompletedScanResult(rootPath: url.path, entries: [rootEntry] + childEntries)
            }
        )
        await vm550.scanDirectory(URL(fileURLWithPath: rootPath, isDirectory: true))
        guard case let .verified(summary550) = vm550.loadState else {
            return XCTFail("550 条目夹具应进入 verified 状态")
        }
        XCTAssertTrue(summary550.isScanCoverageComplete)
        XCTAssertEqual(summary550.previewedCount, SelectedDirectoryRuleScanViewModel.defaultPreviewLimit)
        XCTAssertEqual(summary550.totalScannedEntries, 550)
        XCTAssertTrue(summary550.isPreviewTruncated)

        let localization = LocalizationController(
            store: InMemoryLanguagePreferenceStore(initial: .zhHans),
            catalog: LocalizedCatalog.load()
        )
        let fdaChecker = FDAChecker(probe: StaticFDAProbe(outcome: .unknown))
        let page = CleanHostPage(fdaChecker: fdaChecker, localization: localization, initialSection: .ruleRiskInspection)

        localization.setPreference(.zhHans)
        XCTAssertEqual(page.ruleScanCoverageLabel(for: summary550), "扫描覆盖：完整")
        XCTAssertTrue(page.rulePreviewScopeLabel(for: summary550).contains("500/550"))
        XCTAssertTrue(page.rulePreviewScopeLabel(for: summary550).contains("已截断"))
        XCTAssertTrue(page.ruleCandidateCountTitle(isTruncated: true).contains("预览子集"))
        XCTAssertTrue(page.ruleCandidateBytesTitle(isTruncated: true).contains("预览子集"))

        localization.setPreference(.en)
        XCTAssertEqual(page.ruleScanCoverageLabel(for: summary550), "Scan coverage: Complete")
        XCTAssertTrue(page.rulePreviewScopeLabel(for: summary550).contains("500/550"))
        XCTAssertTrue(page.rulePreviewScopeLabel(for: summary550).contains("truncated"))
        XCTAssertTrue(page.ruleCandidateCountTitle(isTruncated: true).contains("Preview Subset"))
        XCTAssertTrue(page.ruleCandidateBytesTitle(isTruncated: true).contains("Preview Subset"))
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

    private func makeScannedEntry(
        path: String,
        fileID: UInt64,
        fileType: FileEntryType,
        allocatedBytes: Int64
    ) -> ScannedEntry {
        let now = Date(timeIntervalSince1970: 1_765_000_000)
        let node = FileNode(
            name: URL(fileURLWithPath: path).lastPathComponent,
            path: path,
            identity: FileIdentity(volumeID: 1, fileID: fileID),
            fileType: fileType,
            size: SizeMetrics(logicalBytes: allocatedBytes, allocatedBytes: allocatedBytes),
            timestamps: TimestampSet(createdAt: now, modifiedAt: now, firstSeenAt: now),
            lastSeenAt: now,
            permissionState: .accessible
        )
        return ScannedEntry(
            node: node,
            linkCount: 1,
            isDuplicateHardLink: false,
            datalessState: .local,
            cloneStatus: .exclusive
        )
    }

    private static func makeCompletedScanResult(rootPath: String, entries: [ScannedEntry]) -> ScanResult {
        let now = Date(timeIntervalSince1970: 1_765_000_000)
        let total = entries.reduce(Int64(0)) { $0 + max(0, $1.node.size.allocatedBytes) }
        return ScanResult(
            scanID: nil,
            rootPath: rootPath,
            rootVolumeID: 1,
            status: .completed,
            coverageScope: .complete,
            coverageReasons: [],
            startedAt: now,
            finishedAt: now,
            entries: entries,
            snapshots: [],
            gaps: [],
            totalLogicalBytes: total,
            deduplicatedAllocatedBytes: total,
            estimatedReclaimableBytes: total,
            knownReclaimableBytes: total,
            hasUnknownReclaimableItems: false,
            inaccessibleCount: 0,
            datalessFileCount: 0,
            datalessSkippedCount: 0,
            datalessUnknownCount: 0,
            volumeBoundaryCount: 0,
            symlinkSkippedCount: 0,
            zeroByteFileCount: 0,
            hardLinkDuplicateCount: 0
        )
    }
}
