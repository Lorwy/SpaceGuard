import AppKit
import Foundation
import SpaceGuardAI
@testable import SpaceGuardApp
import SpaceGuardCore
import SwiftUI
import XCTest

/// 设置页 AI 面板自然语言只读筛选（NLQuery）纯内存演练宿主页单元测试。
final class NLQueryReadOnlyHostTests: XCTestCase {
    @MainActor
    func testDefaultsToDisabledAndEnablingRunsValidFilterWithBoundedPagination() async {
        let vm = NLQueryReadOnlyHostViewModel()
        XCTAssertFalse(vm.isEnabled)
        XCTAssertNil(vm.outcome)
        XCTAssertNil(vm.errorMessage)

        // 1. 默认关闭时运行返回固定脱敏关闭提示
        await vm.runQuery(locale: .zhHans)
        XCTAssertNil(vm.outcome)
        XCTAssertEqual(vm.errorMessage, NLQueryExecutionError.featureDisabled.message(locale: .zhHans))

        // 2. 显式开启后运行缓存查询（完整合成索引有 5 条 >= 1 GiB 缓存，per-page 3 条）
        await vm.setEnabled(true)
        XCTAssertTrue(vm.isEnabled)
        await vm.runQuery(locale: .zhHans)
        XCTAssertNil(vm.errorMessage)

        guard case let .matched(page1) = vm.outcome else {
            return XCTFail("启用后合法查询应返回第一页命中结果，实际为：\(String(describing: vm.outcome))")
        }
        XCTAssertEqual(page1.totalMatchedInSnapshot, 5)
        XCTAssertEqual(page1.items.count, 3)
        XCTAssertEqual(page1.offset, 0)
        XCTAssertTrue(page1.hasMoreWithinLimit)

        // 3. 翻至第二页，再翻回第一页
        await vm.goToNextPage(locale: .zhHans)
        guard case let .matched(page2) = vm.outcome else {
            return XCTFail("第二页应命中剩余 2 条")
        }
        XCTAssertEqual(page2.items.count, 2)
        XCTAssertEqual(page2.offset, 3)
        XCTAssertFalse(page2.hasMoreWithinLimit)

        await vm.goToPreviousPage(locale: .zhHans)
        guard case let .matched(backToPage1) = vm.outcome else {
            return XCTFail("返回上一页应回到第一页")
        }
        XCTAssertEqual(backToPage1.offset, 0)
        XCTAssertEqual(backToPage1.items.count, 3)

        // 4. 关闭后旧结果立即清空
        await vm.setEnabled(false)
        XCTAssertFalse(vm.isEnabled)
        XCTAssertNil(vm.outcome)
        XCTAssertNil(vm.errorMessage)
        XCTAssertEqual(vm.currentOffset, 0)
    }

    @MainActor
    func testMutatingQueryPermissionGapAndEmptyStoreAreReportedHonestly() async {
        let vm = NLQueryReadOnlyHostViewModel()
        await vm.setEnabled(true)

        // 1. 写意图拒绝且固定脱敏报错不回显用户输入
        await vm.applyPresetQuery("删除 /Users/secret/private.db", locale: .zhHans)
        XCTAssertNil(vm.outcome)
        let rejectionMessage = vm.errorMessage ?? ""
        XCTAssertFalse(rejectionMessage.isEmpty)
        XCTAssertFalse(rejectionMessage.contains("secret"))

        // 2. 权限缺口数据集应保留 coverage == .partialPermissionGap
        vm.selectedDataset = .permissionGapSample
        await vm.applyPresetQuery("list caches and limit 10", locale: .en)
        guard case let .matched(gapPage) = vm.outcome else {
            return XCTFail("权限缺口数据集应返回带缺口标注的命中结果")
        }
        XCTAssertEqual(gapPage.coverage, .partialPermissionGap)

        // 3. 空存储数据集应诚实返回 .emptyNoStoredData
        vm.selectedDataset = .emptyStoreSample
        await vm.applyPresetQuery("list caches", locale: .en)
        XCTAssertEqual(vm.outcome, .emptyNoStoredData)
    }

    @MainActor
    func testEditingQueryTextClearsResultsResetsOffsetAndDiscardsInFlightQuery() async {
        let vm = NLQueryReadOnlyHostViewModel()
        await vm.setEnabled(true)

        // 1. 先执行多页查询并翻至第二页
        await vm.runQuery(locale: .zhHans)
        guard case let .matched(page1) = vm.outcome else {
            return XCTFail("首页应命中")
        }
        XCTAssertTrue(page1.hasMoreWithinLimit)

        await vm.goToNextPage(locale: .zhHans)
        XCTAssertEqual(vm.currentOffset, NLQueryReadOnlyHostViewModel.defaultPageSize)
        XCTAssertNotNil(vm.outcome)

        // 2. 编辑查询文本：立即清空旧结果与错误，并将分页偏移归零，防止下一页复用旧偏移
        vm.queryText = "列出开发构建产物 且 最多10条"
        XCTAssertNil(vm.outcome)
        XCTAssertNil(vm.errorMessage)
        XCTAssertEqual(vm.currentOffset, 0)

        await vm.goToNextPage(locale: .zhHans)
        XCTAssertNil(vm.outcome, "清空旧结果后直接点下一页不得触发陈旧分页")

        await vm.runQuery(locale: .zhHans)
        guard case let .matched(newResult) = vm.outcome else {
            return XCTFail("重新执行新查询应从 offset 0 返回结果")
        }
        XCTAssertEqual(newResult.offset, 0)
        XCTAssertEqual(newResult.totalMatchedInSnapshot, 1)

        // 3. 在途异步查询期间编辑查询文本：立即取消并丢弃迟到结果
        await vm.store.setLoadDelayNanoseconds(120_000_000)
        let inFlightTask = Task { @MainActor in
            await vm.runQuery(locale: .zhHans)
        }
        try? await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertTrue(vm.isRunning)

        vm.queryText = "list logs"
        XCTAssertFalse(vm.isRunning)
        XCTAssertNil(vm.outcome)
        await inFlightTask.value

        XCTAssertNil(vm.outcome, "在途编辑后旧查询迟到返回不得展示在新文本下")
        XCTAssertFalse(vm.isRunning)
    }

    @MainActor
    func testAIInterpreterSettingsHostNLQuerySubSectionMountsOffscreenInBothLanguages() async {
        _ = NSApplication.shared

        let localization = LocalizationController(
            store: InMemoryLanguagePreferenceStore(initial: .zhHans),
            catalog: LocalizedCatalog.load()
        )
        let aiVM = AIInterpreterSettingsHostView.makeOfflineViewModel(locale: .zhHans)
        let nlVM = NLQueryReadOnlyHostViewModel()
        await nlVM.setEnabled(true)
        await nlVM.runQuery(locale: .zhHans)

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

            let view = NSHostingView(
                rootView: AIInterpreterSettingsHostView(
                    localization: localization,
                    viewModel: aiVM,
                    initialSubSection: .nlQueryReadOnlyFilter,
                    nlQueryViewModel: nlVM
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
