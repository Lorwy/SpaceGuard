import AppKit
import Darwin
import Foundation
@testable import SpaceGuardAI
@testable import SpaceGuardApp
import SpaceGuardCore
import SwiftUI
import XCTest

/// 设置页自然语言只读筛选真实目录宿主页测试。
final class NLQueryReadOnlyHostTests: XCTestCase {
    @MainActor
    func testSelectedDirectoryNLQueryIndexScansRealTempDirectoryAndFiltersWithPaging() async throws {
        let rawTemp = FileManager.default.temporaryDirectory.path
        let realTempPtr = try XCTUnwrap(realpath(rawTemp, nil))
        defer { free(realTempPtr) }
        let tempRoot = URL(fileURLWithPath: String(cString: realTempPtr), isDirectory: true)
            .appendingPathComponent("spaceguard-nlquery-\(UUID().uuidString)", isDirectory: true)
        let cachesDir = tempRoot.appendingPathComponent("Library/Caches", isDirectory: true)
        try FileManager.default.createDirectory(at: cachesDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let bigPayload = Data(repeating: 0x41, count: 1_500_000)
        for index in 1...4 {
            try bigPayload.write(to: cachesDir.appendingPathComponent("blob-\(index).cache"))
        }

        let vm = NLQueryReadOnlyHostViewModel(homeDirectory: tempRoot.path)
        XCTAssertTrue(vm.usesLocalDirectoryPicker)
        XCTAssertFalse(vm.isEnabled)
        XCTAssertNil(vm.indexedRootPath)

        // 未开启开关时拒绝执行
        await vm.runQuery(locale: .zhHans)
        XCTAssertNotNil(vm.errorMessage)

        await vm.buildIndex(for: tempRoot)
        XCTAssertEqual(vm.indexedRootPath, tempRoot.path)

        await vm.setEnabled(true)
        vm.queryText = "查找缓存 且 至少占用1 MiB 且 最多10条"
        await vm.runQuery(locale: .zhHans)

        guard case let .matched(firstPage) = vm.outcome else {
            return XCTFail("真实目录索引筛选应命中记录，实际为：\(String(describing: vm.outcome)), 错误：\(String(describing: vm.errorMessage))")
        }
        XCTAssertGreaterThanOrEqual(firstPage.totalMatchedInSnapshot, 4)
        XCTAssertEqual(firstPage.items.count, NLQueryReadOnlyHostViewModel.defaultPageSize)
        XCTAssertTrue(firstPage.hasMoreWithinLimit)

        await vm.goToNextPage(locale: .zhHans)
        guard case let .matched(secondPage) = vm.outcome else {
            return XCTFail("翻页应返回第二页")
        }
        XCTAssertEqual(secondPage.offset, NLQueryReadOnlyHostViewModel.defaultPageSize)

        await vm.setEnabled(false)
        XCTAssertFalse(vm.isEnabled)
        XCTAssertNil(vm.outcome)
    }

    @MainActor
    func testNLQueryHostViewMountsOffscreenInBothLanguages() {
        _ = NSApplication.shared
        let localization = LocalizationController(
            store: InMemoryLanguagePreferenceStore(initial: .zhHans),
            catalog: LocalizedCatalog.load()
        )
        for pref in [AppLanguagePreference.zhHans, .en] {
            localization.setPreference(pref)
            let vm = NLQueryReadOnlyHostViewModel()
            let view = NLQueryReadOnlyHostView(localization: localization, viewModel: vm)
            let host = NSHostingView(rootView: view)
            host.frame = NSRect(x: 0, y: 0, width: 720, height: 520)
            host.layoutSubtreeIfNeeded()
            XCTAssertGreaterThan(host.fittingSize.height, 0)
        }
    }
}
