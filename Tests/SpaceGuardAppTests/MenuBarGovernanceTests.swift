import AppKit
import CoreGraphics
import os
import SwiftUI
import XCTest
@testable import SpaceGuardApp

/// 状态栏治理（方案 A 零权限双分隔符 + 方案 B 辅助功能一键自动归位）全链路单元测试。
final class MenuBarGovernanceTests: XCTestCase {

    // MARK: - 扫描器与三分区分类测试

    func testScannerClassifiesThreeSectionsAndProtectsSystemAndSpaceGuardItems() throws {
        // 模拟菜单栏坐标（从左到右 x 递增）：
        // [alwaysHiddenIcon: 600] [alwaysSep: 700..718] [hiddenIcon: 850] [hiddenSep: 1000..1014] [toggle: 1020..1042] [sentinel: 1050..1120] [visibleIcon: 1150] [controlCenter: 1320]
        let separatorFrames = MenuBarSeparatorFrames(
            toggleWindowID: 1001,
            toggleFrame: CGRect(x: 1020, y: 0, width: 22, height: 24),
            hiddenSeparatorWindowID: 1002,
            hiddenSeparatorFrame: CGRect(x: 1000, y: 0, width: 14, height: 24),
            alwaysHiddenSeparatorWindowID: 1003,
            alwaysHiddenSeparatorFrame: CGRect(x: 700, y: 0, width: 18, height: 24)
        )

        let records: [MenuBarWindowRecord] = [
            // SpaceGuard 治理控制项本身（必须被排除）
            MenuBarWindowRecord(windowID: 1001, ownerPID: 999, ownerName: "SpaceGuard", bundleIdentifier: "com.lorwy.spaceguard", displayName: "SpaceGuard", frame: CGRect(x: 1020, y: 0, width: 22, height: 24)),
            MenuBarWindowRecord(windowID: 1002, ownerPID: 999, ownerName: "SpaceGuard", bundleIdentifier: "com.lorwy.spaceguard", displayName: "SpaceGuard", frame: CGRect(x: 1000, y: 0, width: 14, height: 24)),
            MenuBarWindowRecord(windowID: 1003, ownerPID: 999, ownerName: "SpaceGuard", bundleIdentifier: "com.lorwy.spaceguard", displayName: "SpaceGuard", frame: CGRect(x: 700, y: 0, width: 18, height: 24)),
            // SpaceGuard 哨兵（保留在清单中，标记为自身不可隐藏）
            MenuBarWindowRecord(windowID: 1004, ownerPID: 999, ownerName: "SpaceGuard", bundleIdentifier: "com.lorwy.spaceguard", displayName: "SpaceGuard", frame: CGRect(x: 1050, y: 0, width: 70, height: 24)),
            // 系统固定项
            MenuBarWindowRecord(windowID: 2001, ownerPID: 101, ownerName: "Control Center", bundleIdentifier: "com.apple.controlcenter", displayName: "Control Center", frame: CGRect(x: 1320, y: 0, width: 26, height: 24)),
            // 第三方常显项
            MenuBarWindowRecord(windowID: 3001, ownerPID: 301, ownerName: "Raycast", bundleIdentifier: "com.raycast.macos", displayName: "Raycast", frame: CGRect(x: 1150, y: 0, width: 24, height: 24)),
            // 第三方折叠区项
            MenuBarWindowRecord(windowID: 3002, ownerPID: 302, ownerName: "Paste", bundleIdentifier: "com.wiheads.paste", displayName: "Paste", frame: CGRect(x: 850, y: 0, width: 24, height: 24)),
            // 第三方彻底隐藏区项
            MenuBarWindowRecord(windowID: 3003, ownerPID: 303, ownerName: "Karabiner", bundleIdentifier: "org.pqrs.Karabiner", displayName: "Karabiner", frame: CGRect(x: 600, y: 0, width: 24, height: 24)),
            // 同应用双图标（按从右到左编 #0、#1）
            MenuBarWindowRecord(windowID: 3004, ownerPID: 304, ownerName: "Stats", bundleIdentifier: "eu.exelban.Stats", displayName: "Stats", frame: CGRect(x: 1190, y: 0, width: 30, height: 24)),
            MenuBarWindowRecord(windowID: 3005, ownerPID: 304, ownerName: "Stats", bundleIdentifier: "eu.exelban.Stats", displayName: "Stats", frame: CGRect(x: 800, y: 0, width: 30, height: 24))
        ]

        let scanner = MenuBarItemScanner(
            provider: MutableWindowListProvider(records: records),
            currentPID: 999,
            currentBundleIdentifier: "com.lorwy.spaceguard"
        )

        let rules: [String: MenuBarSection] = [
            "com.raycast.macos#0": .hidden,
            "org.pqrs.Karabiner#0": .alwaysHidden
        ]

        let slots = scanner.scan(
            separatorFrames: separatorFrames,
            rules: rules,
            isGovernanceEnabled: true,
            isAlwaysHiddenEnabled: true
        )

        // 3 个分隔符/箭头窗口已被排除，剩余 7 项
        XCTAssertEqual(slots.count, 7)

        let raycast = try XCTUnwrap(slots.first { $0.id == "com.raycast.macos#0" })
        XCTAssertEqual(raycast.currentSection, .visible)
        XCTAssertEqual(raycast.desiredSection, .hidden)
        XCTAssertTrue(raycast.needsReconcile)
        XCTAssertTrue(raycast.isGovernable)

        let paste = try XCTUnwrap(slots.first { $0.id == "com.wiheads.paste#0" })
        XCTAssertEqual(paste.currentSection, .hidden)
        XCTAssertFalse(paste.needsReconcile)

        let karabiner = try XCTUnwrap(slots.first { $0.id == "org.pqrs.Karabiner#0" })
        XCTAssertEqual(karabiner.currentSection, .alwaysHidden)
        XCTAssertFalse(karabiner.needsReconcile)

        let statsRight = try XCTUnwrap(slots.first { $0.id == "eu.exelban.Stats#0" })
        let statsLeft = try XCTUnwrap(slots.first { $0.id == "eu.exelban.Stats#1" })
        XCTAssertEqual(statsRight.siblingCount, 2)
        XCTAssertEqual(statsRight.currentSection, .visible)
        XCTAssertEqual(statsLeft.currentSection, .hidden)

        let sentinel = try XCTUnwrap(slots.first { $0.windowID == 1004 })
        XCTAssertTrue(sentinel.isSpaceGuardItem)
        XCTAssertFalse(sentinel.isGovernable)

        let controlCenter = try XCTUnwrap(slots.first { $0.windowID == 2001 })
        XCTAssertTrue(controlCenter.isSystemFixed)
        XCTAssertFalse(controlCenter.isGovernable)
    }

    func testScannerClassifiesCollapsedSpacerFramesConsistently() {
        // 收起态：hiddenSeparator 宽度 10000（minX = -8986, maxX = 1014），alwaysHiddenSeparator 被挤在更左侧（minX = -19500, maxX = -9500）
        let collapsedFrames = MenuBarSeparatorFrames(
            toggleWindowID: 1,
            toggleFrame: CGRect(x: 1020, y: 0, width: 22, height: 24),
            hiddenSeparatorWindowID: 2,
            hiddenSeparatorFrame: CGRect(x: -8986, y: 0, width: 10000, height: 24),
            alwaysHiddenSeparatorWindowID: 3,
            alwaysHiddenSeparatorFrame: CGRect(x: -19500, y: 0, width: 10000, height: 24)
        )

        XCTAssertEqual(
            MenuBarItemScanner.classifySection(
                for: CGRect(x: 1150, y: 0, width: 24, height: 24),
                separatorFrames: collapsedFrames,
                isGovernanceEnabled: true,
                isAlwaysHiddenEnabled: true,
                isSystemFixed: false,
                isSpaceGuard: false
            ),
            .visible
        )
        XCTAssertEqual(
            MenuBarItemScanner.classifySection(
                for: CGRect(x: -9100, y: 0, width: 24, height: 24),
                separatorFrames: collapsedFrames,
                isGovernanceEnabled: true,
                isAlwaysHiddenEnabled: true,
                isSystemFixed: false,
                isSpaceGuard: false
            ),
            .hidden
        )
        XCTAssertEqual(
            MenuBarItemScanner.classifySection(
                for: CGRect(x: -19600, y: 0, width: 24, height: 24),
                separatorFrames: collapsedFrames,
                isGovernanceEnabled: true,
                isAlwaysHiddenEnabled: true,
                isSystemFixed: false,
                isSpaceGuard: false
            ),
            .alwaysHidden
        )
    }

    func testScannerFiltersOffScreenTransparentSecondaryDisplayAndOverlappingDuplicates() throws {
        // 模拟真实双屏：主屏顶部菜单栏 (0, 0, 1470, 36)，上方副屏菜单栏 y = -1080
        let primaryBounds = CGRect(x: 0, y: 0, width: 1470, height: 36)
        let separatorFrames = MenuBarSeparatorFrames(
            toggleWindowID: 9074,
            toggleFrame: CGRect(x: 849, y: 0, width: 38, height: 36),
            hiddenSeparatorWindowID: 9076,
            hiddenSeparatorFrame: CGRect(x: -4167, y: 0, width: 5016, height: 36),
            alwaysHiddenSeparatorWindowID: 9078,
            alwaysHiddenSeparatorFrame: CGRect(x: -9500, y: 0, width: 5016, height: 36)
        )

        let records: [MenuBarWindowRecord] = [
            // 豆包：主屏已被推到左侧隐藏区（isOnScreen=false）+ 副屏镜像（y=-1080）→ 必须只剩 1 条！
            MenuBarWindowRecord(windowID: 8872, ownerPID: 44704, ownerName: "豆包", bundleIdentifier: "com.bytedance.doubao", displayName: "豆包", frame: CGRect(x: -4437, y: 0, width: 48, height: 36), isOnScreen: false, alpha: 1.0),
            MenuBarWindowRecord(windowID: 8871, ownerPID: 44704, ownerName: "豆包", bundleIdentifier: "com.bytedance.doubao", displayName: "豆包", frame: CGRect(x: -4043, y: -1080, width: 48, height: 24), isOnScreen: false, alpha: 1.0),
            // ChatGPT：主屏可见 + 副屏镜像 → 必须只剩 1 条！
            MenuBarWindowRecord(windowID: 8820, ownerPID: 7829, ownerName: "ChatGPT", bundleIdentifier: "com.openai.chat", displayName: "ChatGPT", frame: CGRect(x: 984, y: 0, width: 38, height: 36), isOnScreen: true, alpha: 1.0),
            MenuBarWindowRecord(windowID: 179, ownerPID: 7829, ownerName: "ChatGPT", bundleIdentifier: "com.openai.chat", displayName: "ChatGPT", frame: CGRect(x: 1378, y: -1080, width: 38, height: 24), isOnScreen: true, alpha: 1.0),
            // 主屏可见区内但 isOnScreen == false 的幽灵占位窗 → 必须剔除！
            MenuBarWindowRecord(windowID: 8811, ownerPID: 8232, ownerName: "ChatGPT Computer Use", bundleIdentifier: "com.openai.computeruse", displayName: "ChatGPT Computer Use", frame: CGRect(x: 0, y: 0, width: 48, height: 36), isOnScreen: false, alpha: 1.0),
            // alpha == 0 的透明占位窗 → 必须剔除！
            MenuBarWindowRecord(windowID: 224, ownerPID: 751, ownerName: "TransparentHelper", bundleIdentifier: "com.demo.transparent", displayName: "TransparentHelper", frame: CGRect(x: 1120, y: 0, width: 32, height: 36), isOnScreen: true, alpha: 0.0),
            // 同进程同位置叠层辅助窗 → 必须去重只保留 1 条！
            MenuBarWindowRecord(windowID: 8837, ownerPID: 771, ownerName: "RustDesk", bundleIdentifier: "com.carriez.rustdesk", displayName: "RustDesk", frame: CGRect(x: 1160, y: 0, width: 34, height: 36), isOnScreen: true, alpha: 1.0),
            MenuBarWindowRecord(windowID: 8838, ownerPID: 771, ownerName: "RustDesk", bundleIdentifier: "com.carriez.rustdesk", displayName: "RustDesk", frame: CGRect(x: 1161, y: 0, width: 32, height: 36), isOnScreen: true, alpha: 1.0)
        ]

        let scanner = MenuBarItemScanner(
            provider: MutableWindowListProvider(records: records),
            currentPID: 999,
            currentBundleIdentifier: "com.lorwy.spaceguard"
        )

        let slots = scanner.scan(
            separatorFrames: separatorFrames,
            rules: [:],
            isGovernanceEnabled: true,
            isAlwaysHiddenEnabled: true,
            menuBarBounds: primaryBounds
        )

        XCTAssertEqual(slots.count, 3)

        let doubao = try XCTUnwrap(slots.first { $0.bundleIdentifier == "com.bytedance.doubao" })
        XCTAssertEqual(doubao.siblingCount, 1)
        XCTAssertEqual(doubao.currentSection, .hidden)

        let chatgpt = try XCTUnwrap(slots.first { $0.bundleIdentifier == "com.openai.chat" })
        XCTAssertEqual(chatgpt.siblingCount, 1)
        XCTAssertEqual(chatgpt.currentSection, .visible)

        let rustdesk = try XCTUnwrap(slots.first { $0.bundleIdentifier == "com.carriez.rustdesk" })
        XCTAssertEqual(rustdesk.siblingCount, 1)
        XCTAssertEqual(rustdesk.windowID, 8837)

        XCTAssertNil(slots.first { $0.bundleIdentifier == "com.openai.computeruse" })
        XCTAssertNil(slots.first { $0.bundleIdentifier == "com.demo.transparent" })
    }

    // MARK: - 方案 A 状态机与安全清理测试

    @MainActor
    func testPlanAToggleExpandRevealAllAndDisableSafetyRestore() {
        let store = InMemoryMenuBarGovernanceStore()
        let driver = MockMenuBarStatusItemDriver()
        let controller = MenuBarGovernanceController(
            store: store,
            statusDriver: driver,
            scanner: MenuBarItemScanner(provider: MutableWindowListProvider(records: [])),
            accessibilityChecker: AccessibilityPermissionChecker(probe: StaticAccessibilityProbe(granted: false)),
            localization: LocalizationController(store: InMemoryLanguagePreferenceStore(initial: .zhHans))
        )

        controller.startIfNeeded()
        XCTAssertTrue(driver.isInstalled)
        XCTAssertEqual(driver.lastVisualState, .collapsed)
        XCTAssertTrue(driver.lastAlwaysHiddenEnabled)

        // 普通单击箭头：展开折叠区（彻底隐藏区仍保持隐藏）
        controller.statusItemsDidClickToggle(optionPressed: false)
        XCTAssertEqual(controller.visualState, .hiddenExpanded)
        XCTAssertEqual(driver.lastVisualState, .hiddenExpanded)

        // Option+单击箭头：临时全部显露（含彻底隐藏区）
        controller.statusItemsDidClickToggle(optionPressed: true)
        XCTAssertEqual(controller.visualState, .allRevealed)
        XCTAssertEqual(driver.lastVisualState, .allRevealed)

        // 再次普通单击：全部收起
        controller.statusItemsDidClickToggle(optionPressed: false)
        XCTAssertEqual(controller.visualState, .collapsed)
        XCTAssertEqual(driver.lastVisualState, .collapsed)

        // 关闭治理开关：必须立即卸载所有分隔符，秒还原图标
        controller.setEnabled(false)
        XCTAssertFalse(driver.isInstalled)
        XCTAssertEqual(driver.uninstallCount, 1)
        XCTAssertFalse(store.load().isEnabled)

        // 重新启用并测试退出清理
        controller.setEnabled(true)
        XCTAssertTrue(driver.isInstalled)
        controller.prepareForTermination()
        XCTAssertFalse(driver.isInstalled)
    }

    // MARK: - 方案 B 权限降级与一键自动归位测试

    @MainActor
    func testPlanBWithoutAccessibilityGracefullyFallsBackToPlanA() async throws {
        let provider = MutableWindowListProvider(records: [
            MenuBarWindowRecord(windowID: 501, ownerPID: 501, ownerName: "Dropbox", bundleIdentifier: "com.dropbox.app", displayName: "Dropbox", frame: CGRect(x: 1120, y: 0, width: 24, height: 24))
        ])
        let driver = MockMenuBarStatusItemDriver()
        driver.mockSeparatorFrames = MenuBarSeparatorFrames(
            toggleWindowID: 1,
            toggleFrame: CGRect(x: 1020, y: 0, width: 22, height: 24),
            hiddenSeparatorWindowID: 2,
            hiddenSeparatorFrame: CGRect(x: 980, y: 0, width: 14, height: 24),
            alwaysHiddenSeparatorWindowID: 3,
            alwaysHiddenSeparatorFrame: CGRect(x: 820, y: 0, width: 18, height: 24)
        )
        let dragSpy = SpyMenuBarDragDriver(onDrag: { _, _ in true })
        let store = InMemoryMenuBarGovernanceStore()

        let controller = MenuBarGovernanceController(
            store: store,
            statusDriver: driver,
            scanner: MenuBarItemScanner(provider: provider, currentPID: 999),
            arranger: MenuBarItemArranger(dragDriver: dragSpy),
            accessibilityChecker: AccessibilityPermissionChecker(probe: StaticAccessibilityProbe(granted: false)),
            localization: LocalizationController(store: InMemoryLanguagePreferenceStore(initial: .zhHans)),
            settleDelayNanoseconds: 0,
            menuBarBoundsProvider: { CGRect(x: 0, y: 0, width: 1440, height: 24) }
        )
        controller.startIfNeeded()

        let dropbox = try XCTUnwrap(controller.items.first { $0.id == "com.dropbox.app#0" })
        let outcome = await controller.setTargetSection(.alwaysHidden, for: dropbox)

        XCTAssertEqual(outcome, .permissionRequired)
        XCTAssertEqual(dragSpy.recordedDrags.count, 0, "未授权辅助功能时绝不应发送任何 CGEvent")
        XCTAssertEqual(store.load().rules["com.dropbox.app#0"], .alwaysHidden, "规则应被持久化保存")
        XCTAssertNotNil(controller.feedback)
    }

    @MainActor
    func testPlanBWithAccessibilityMovesItemAndVerifiesPlacement() async throws {
        let provider = MutableWindowListProvider(records: [
            MenuBarWindowRecord(windowID: 601, ownerPID: 601, ownerName: "WeChat", bundleIdentifier: "com.tencent.xinWeChat", displayName: "WeChat", frame: CGRect(x: 1140, y: 0, width: 24, height: 24))
        ])
        let driver = MockMenuBarStatusItemDriver()
        driver.mockSeparatorFrames = MenuBarSeparatorFrames(
            toggleWindowID: 1,
            toggleFrame: CGRect(x: 1020, y: 0, width: 22, height: 24),
            hiddenSeparatorWindowID: 2,
            hiddenSeparatorFrame: CGRect(x: 980, y: 0, width: 14, height: 24),
            alwaysHiddenSeparatorWindowID: 3,
            alwaysHiddenSeparatorFrame: CGRect(x: 820, y: 0, width: 18, height: 24)
        )

        // 模拟 WindowServer 收到拖拽后把图标移到目标 X 坐标
        let dragSpy = SpyMenuBarDragDriver { _, destination in
            provider.updateFrame(windowID: 601, newFrame: CGRect(x: destination.x - 12, y: 0, width: 24, height: 24))
            return true
        }
        let store = InMemoryMenuBarGovernanceStore()

        let controller = MenuBarGovernanceController(
            store: store,
            statusDriver: driver,
            scanner: MenuBarItemScanner(provider: provider, currentPID: 999),
            arranger: MenuBarItemArranger(dragDriver: dragSpy),
            accessibilityChecker: AccessibilityPermissionChecker(probe: StaticAccessibilityProbe(granted: true)),
            localization: LocalizationController(store: InMemoryLanguagePreferenceStore(initial: .zhHans)),
            settleDelayNanoseconds: 0,
            menuBarBoundsProvider: { CGRect(x: 0, y: 0, width: 1440, height: 24) }
        )
        controller.startIfNeeded()

        let wechat = try XCTUnwrap(controller.items.first { $0.id == "com.tencent.xinWeChat#0" })
        XCTAssertEqual(wechat.currentSection, .visible)

        // 移至彻底隐藏区
        let outcome = await controller.setTargetSection(.alwaysHidden, for: wechat)
        XCTAssertEqual(outcome, .moved)
        XCTAssertEqual(dragSpy.recordedDrags.count, 1)
        XCTAssertEqual(controller.alwaysHiddenCount, 1)
        XCTAssertEqual(controller.visibleCount, 0)
        XCTAssertEqual(controller.visualState, .collapsed, "移动完成后应恢复收起态，立即隐藏图标")
    }

    @MainActor
    func testPlanBReportsVerificationFailureWhenIconRefusesToMove() async throws {
        let provider = MutableWindowListProvider(records: [
            MenuBarWindowRecord(windowID: 701, ownerPID: 701, ownerName: "StubbornApp", bundleIdentifier: "com.stubborn.app", displayName: "StubbornApp", frame: CGRect(x: 1140, y: 0, width: 24, height: 24))
        ])
        let driver = MockMenuBarStatusItemDriver()
        driver.mockSeparatorFrames = MenuBarSeparatorFrames(
            toggleWindowID: 1,
            toggleFrame: CGRect(x: 1020, y: 0, width: 22, height: 24),
            hiddenSeparatorWindowID: 2,
            hiddenSeparatorFrame: CGRect(x: 980, y: 0, width: 14, height: 24),
            alwaysHiddenSeparatorWindowID: 3,
            alwaysHiddenSeparatorFrame: CGRect(x: 820, y: 0, width: 18, height: 24)
        )
        // 拖拽事件发送成功，但窗口原地不动
        let dragSpy = SpyMenuBarDragDriver { _, _ in true }

        let controller = MenuBarGovernanceController(
            store: InMemoryMenuBarGovernanceStore(),
            statusDriver: driver,
            scanner: MenuBarItemScanner(provider: provider, currentPID: 999),
            arranger: MenuBarItemArranger(dragDriver: dragSpy),
            accessibilityChecker: AccessibilityPermissionChecker(probe: StaticAccessibilityProbe(granted: true)),
            localization: LocalizationController(store: InMemoryLanguagePreferenceStore(initial: .zhHans)),
            settleDelayNanoseconds: 0,
            menuBarBoundsProvider: { CGRect(x: 0, y: 0, width: 1440, height: 24) }
        )
        controller.startIfNeeded()

        let stubborn = try XCTUnwrap(controller.items.first { $0.id == "com.stubborn.app#0" })
        let outcome = await controller.setTargetSection(.hidden, for: stubborn)
        XCTAssertEqual(outcome, .verificationFailed(actualSection: .visible))
        XCTAssertEqual(controller.feedback?.tone, .warning)
    }

    @MainActor
    func testPlanBAbortsDragSafelyWhenTopmostWindowAtSourceDoesNotMatchTargetWindowID() async throws {
        // 模拟目标 App A (901) 的中心坐标处，当前最顶层状态栏窗口其实是隔壁 App B (902)
        let provider = MutableWindowListProvider(
            records: [
                MenuBarWindowRecord(windowID: 901, ownerPID: 901, ownerName: "AppA", bundleIdentifier: "com.demo.appa", displayName: "AppA", frame: CGRect(x: 1120, y: 0, width: 32, height: 36)),
                MenuBarWindowRecord(windowID: 902, ownerPID: 902, ownerName: "AppB", bundleIdentifier: "com.demo.appb", displayName: "AppB", frame: CGRect(x: 1160, y: 0, width: 32, height: 36))
            ],
            topmostOverride: { _ in 902 }
        )
        let driver = MockMenuBarStatusItemDriver()
        driver.mockSeparatorFrames = MenuBarSeparatorFrames(
            toggleWindowID: 1,
            toggleFrame: CGRect(x: 1020, y: 0, width: 22, height: 36),
            hiddenSeparatorWindowID: 2,
            hiddenSeparatorFrame: CGRect(x: 980, y: 0, width: 14, height: 36),
            alwaysHiddenSeparatorWindowID: 3,
            alwaysHiddenSeparatorFrame: CGRect(x: 820, y: 0, width: 18, height: 36)
        )
        let dragSpy = SpyMenuBarDragDriver { _, _ in true }

        let controller = MenuBarGovernanceController(
            store: InMemoryMenuBarGovernanceStore(),
            statusDriver: driver,
            scanner: MenuBarItemScanner(provider: provider, currentPID: 999),
            arranger: MenuBarItemArranger(dragDriver: dragSpy),
            accessibilityChecker: AccessibilityPermissionChecker(probe: StaticAccessibilityProbe(granted: true)),
            localization: LocalizationController(store: InMemoryLanguagePreferenceStore(initial: .zhHans)),
            settleDelayNanoseconds: 0,
            menuBarBoundsProvider: { CGRect(x: 0, y: 0, width: 1470, height: 36) }
        )
        controller.startIfNeeded()

        let appA = try XCTUnwrap(controller.items.first { $0.id == "com.demo.appa#0" })
        let outcome = await controller.setTargetSection(.hidden, for: appA)

        XCTAssertEqual(outcome, .sourceWindowMismatch)
        XCTAssertEqual(dragSpy.recordedDrags.count, 0, "坐标命中窗口与目标 windowID 不一致时必须中止拖拽，绝不能误抓隔壁 App")
        XCTAssertEqual(controller.feedback?.tone, .warning)
    }

    @MainActor
    func testPlanBBatchApplyAllPendingRulesReportsPartialAndSuccessOutcomes() async {
        let provider = MutableWindowListProvider(records: [
            MenuBarWindowRecord(windowID: 711, ownerPID: 711, ownerName: "AppA", bundleIdentifier: "com.demo.a", displayName: "AppA", frame: CGRect(x: 1120, y: 0, width: 24, height: 24)),
            MenuBarWindowRecord(windowID: 712, ownerPID: 712, ownerName: "AppB", bundleIdentifier: "com.demo.b", displayName: "AppB", frame: CGRect(x: 1160, y: 0, width: 24, height: 24))
        ])
        let driver = MockMenuBarStatusItemDriver()
        driver.mockSeparatorFrames = MenuBarSeparatorFrames(
            toggleWindowID: 1,
            toggleFrame: CGRect(x: 1020, y: 0, width: 22, height: 24),
            hiddenSeparatorWindowID: 2,
            hiddenSeparatorFrame: CGRect(x: 980, y: 0, width: 14, height: 24),
            alwaysHiddenSeparatorWindowID: 3,
            alwaysHiddenSeparatorFrame: CGRect(x: 820, y: 0, width: 18, height: 24)
        )
        let store = InMemoryMenuBarGovernanceStore(
            initial: MenuBarGovernanceSettings(
                isEnabled: true,
                isAlwaysHiddenSectionEnabled: true,
                rules: [
                    "com.demo.a#0": .hidden,
                    "com.demo.b#0": .alwaysHidden
                ]
            )
        )
        // AppA 成功移动，AppB 原地不动以验证部分成功汇总
        let dragSpy = SpyMenuBarDragDriver { source, destination in
            if abs(source.x - 1132) < 5 {
                provider.updateFrame(windowID: 711, newFrame: CGRect(x: destination.x - 12, y: 0, width: 24, height: 24))
            }
            return true
        }

        let controller = MenuBarGovernanceController(
            store: store,
            statusDriver: driver,
            scanner: MenuBarItemScanner(provider: provider, currentPID: 999),
            arranger: MenuBarItemArranger(dragDriver: dragSpy),
            accessibilityChecker: AccessibilityPermissionChecker(probe: StaticAccessibilityProbe(granted: true)),
            localization: LocalizationController(store: InMemoryLanguagePreferenceStore(initial: .zhHans)),
            settleDelayNanoseconds: 0,
            menuBarBoundsProvider: { CGRect(x: 0, y: 0, width: 1440, height: 24) }
        )
        controller.startIfNeeded()
        XCTAssertEqual(controller.pendingReconcileCount, 2)

        await controller.applyAllPendingRules()
        XCTAssertEqual(controller.hiddenCount, 1)
        XCTAssertEqual(controller.pendingReconcileCount, 1)
        XCTAssertEqual(controller.feedback?.tone, .warning)
    }

    func testArrangerTargetDropPointCalculationsAndBoundsGuard() {
        let separators = MenuBarSeparatorFrames(
            toggleWindowID: 1,
            toggleFrame: CGRect(x: 1020, y: 0, width: 22, height: 24),
            hiddenSeparatorWindowID: 2,
            hiddenSeparatorFrame: CGRect(x: 980, y: 0, width: 14, height: 24),
            alwaysHiddenSeparatorWindowID: 3,
            alwaysHiddenSeparatorFrame: CGRect(x: 820, y: 0, width: 18, height: 24)
        )
        let menuBounds = CGRect(x: 0, y: 0, width: 1440, height: 24)
        let itemInBounds = CGRect(x: 1120, y: 0, width: 24, height: 24)

        let visibleDrop = MenuBarItemArranger.targetDropPoint(
            for: .visible,
            itemFrame: itemInBounds,
            separatorFrames: separators,
            menuBarBounds: menuBounds
        )
        XCTAssertNotNil(visibleDrop)
        if let visibleDrop {
            XCTAssertGreaterThan(visibleDrop.x, 994)
            XCTAssertLessThan(visibleDrop.x, 1020)
        }

        let hiddenDrop = MenuBarItemArranger.targetDropPoint(
            for: .hidden,
            itemFrame: itemInBounds,
            separatorFrames: separators,
            menuBarBounds: menuBounds
        )
        XCTAssertNotNil(hiddenDrop)
        if let hiddenDrop {
            XCTAssertGreaterThan(hiddenDrop.x, 838)
            XCTAssertLessThan(hiddenDrop.x, 980)
        }

        let alwaysDrop = MenuBarItemArranger.targetDropPoint(
            for: .alwaysHidden,
            itemFrame: itemInBounds,
            separatorFrames: separators,
            menuBarBounds: menuBounds
        )
        XCTAssertNotNil(alwaysDrop)
        if let alwaysDrop {
            XCTAssertLessThan(alwaysDrop.x, 820)
        }

        // 源图标在屏外时拒绝构造拖放坐标
        let offScreenItem = CGRect(x: -500, y: 0, width: 24, height: 24)
        XCTAssertNil(
            MenuBarItemArranger.targetDropPoint(
                for: .visible,
                itemFrame: offScreenItem,
                separatorFrames: separators,
                menuBarBounds: menuBounds
            )
        )
    }

    @MainActor
    func testAccessibilityCheckerNeverOpensSettingsDuringRefresh() {
        let openedURLs = OSAllocatedUnfairLock(initialState: [URL]())
        let checker = AccessibilityPermissionChecker(
            probe: StaticAccessibilityProbe(granted: false),
            openURLHandler: { url in
                openedURLs.withLock { $0.append(url) }
            }
        )

        XCTAssertFalse(checker.isGranted)
        checker.refresh()
        XCTAssertTrue(openedURLs.withLock { $0.isEmpty })

        checker.openSystemSettings()
        XCTAssertEqual(
            openedURLs.withLock { $0 },
            [AccessibilityPermissionChecker.systemSettingsAccessibilityURL].compactMap { $0 }
        )
    }

    // MARK: - 离屏只读页面冒烟测试

    @MainActor
    func testMenuBarGovernancePageMountsCleanlyInBothLanguages() {
        _ = NSApplication.shared
        let localization = LocalizationController(
            store: InMemoryLanguagePreferenceStore(initial: .zhHans),
            catalog: LocalizedCatalog.load()
        )
        let provider = MutableWindowListProvider(records: [
            MenuBarWindowRecord(windowID: 801, ownerPID: 801, ownerName: "Raycast", bundleIdentifier: "com.raycast.macos", displayName: "Raycast", frame: CGRect(x: 1120, y: 0, width: 24, height: 24))
        ])
        let driver = MockMenuBarStatusItemDriver()
        let controller = MenuBarGovernanceController(
            store: InMemoryMenuBarGovernanceStore(),
            statusDriver: driver,
            scanner: MenuBarItemScanner(provider: provider, currentPID: 999),
            accessibilityChecker: AccessibilityPermissionChecker(probe: StaticAccessibilityProbe(granted: false)),
            localization: localization
        )
        controller.startIfNeeded()

        for lang in [AppLanguagePreference.zhHans, .en] {
            localization.setPreference(lang)
            let host = NSHostingView(
                rootView: MenuBarGovernancePage(controller: controller, localization: localization)
            )
            host.frame = NSRect(x: 0, y: 0, width: 960, height: 680)
            host.layoutSubtreeIfNeeded()
            XCTAssertGreaterThan(host.bounds.width, 0)
            XCTAssertGreaterThan(host.bounds.height, 0)
        }
    }

    // MARK: - 测试替身

    private final class MutableWindowListProvider: MenuBarWindowListProvider, @unchecked Sendable {
        private let state: OSAllocatedUnfairLock<[MenuBarWindowRecord]>
        private let topmostOverride: (@Sendable (CGPoint) -> CGWindowID?)?

        init(
            records: [MenuBarWindowRecord],
            topmostOverride: (@Sendable (CGPoint) -> CGWindowID?)? = nil
        ) {
            self.state = OSAllocatedUnfairLock(initialState: records)
            self.topmostOverride = topmostOverride
        }

        func fetchStatusWindowRecords() -> [MenuBarWindowRecord] {
            state.withLock { $0 }
        }

        func topmostOnScreenStatusWindowID(at point: CGPoint) -> CGWindowID? {
            if let topmostOverride {
                return topmostOverride(point)
            }
            let statusLayer = Int(CGWindowLevelForKey(.statusWindow))
            for record in fetchStatusWindowRecords() {
                guard record.layer == statusLayer,
                      record.isOnScreen,
                      record.alpha > 0.01,
                      record.frame.contains(point) else {
                    continue
                }
                return record.windowID
            }
            return nil
        }

        func updateFrame(windowID: CGWindowID, newFrame: CGRect) {
            state.withLock { records in
                records = records.map { record in
                    guard record.windowID == windowID else { return record }
                    return MenuBarWindowRecord(
                        windowID: record.windowID,
                        ownerPID: record.ownerPID,
                        ownerName: record.ownerName,
                        bundleIdentifier: record.bundleIdentifier,
                        displayName: record.displayName,
                        bundlePath: record.bundlePath,
                        frame: newFrame,
                        layer: record.layer,
                        isOnScreen: record.isOnScreen,
                        alpha: record.alpha
                    )
                }
            }
        }
    }

    private final class SpyMenuBarDragDriver: MenuBarDragDriver, @unchecked Sendable {
        private let drags = OSAllocatedUnfairLock(initialState: [(CGPoint, CGPoint)]())
        private let onDrag: @Sendable (CGPoint, CGPoint) -> Bool

        init(onDrag: @escaping @Sendable (CGPoint, CGPoint) -> Bool) {
            self.onDrag = onDrag
        }

        var recordedDrags: [(CGPoint, CGPoint)] {
            drags.withLock { $0 }
        }

        func performCommandDrag(from source: CGPoint, to destination: CGPoint) async -> Bool {
            drags.withLock { $0.append((source, destination)) }
            return onDrag(source, destination)
        }
    }
}
