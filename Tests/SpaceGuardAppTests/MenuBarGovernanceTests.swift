import AppKit
import CoreGraphics
import os
import SwiftUI
import XCTest
@testable import SpaceGuardApp

/// 状态栏治理（方案 A 零权限双分隔符 + 方案 B 串行代际屏障与刘海安全区自动移动）全链路单元测试。
final class MenuBarGovernanceTests: XCTestCase {

    private static let notchLayout = MenuBarSafeLayout(
        primaryMenuBarBounds: CGRect(x: 0, y: 0, width: 1470, height: 37),
        safeRightArea: CGRect(x: 835, y: 0, width: 635, height: 37),
        hasNotch: true
    )

    // MARK: - 默认安全关闭与规则迁移测试

    @MainActor
    func testGovernanceDefaultsToDisabledAndNeverHidesIconsUnprompted() {
        let defaults = MenuBarGovernanceSettings()
        XCTAssertFalse(defaults.isEnabled, "默认必须关闭治理，绝不在用户开启前擅自隐藏未设规则的图标")

        let store = InMemoryMenuBarGovernanceStore(initial: defaults)
        let driver = MockMenuBarStatusItemDriver()
        let provider = MutableWindowListProvider(records: [
            MenuBarWindowRecord(windowID: 101, ownerPID: 101, ownerName: "Raycast", bundleIdentifier: "com.raycast.macos", displayName: "Raycast", frame: CGRect(x: 1120, y: 0, width: 30, height: 36))
        ])

        let controller = MenuBarGovernanceController(
            store: store,
            statusDriver: driver,
            scanner: MenuBarItemScanner(provider: provider, currentPID: 999),
            accessibilityChecker: AccessibilityPermissionChecker(probe: StaticAccessibilityProbe(granted: false)),
            localization: LocalizationController(store: InMemoryLanguagePreferenceStore(initial: .zhHans)),
            settleDelayNanoseconds: 0,
            safeLayoutProvider: { Self.notchLayout },
            observeSystemNotifications: false
        )
        controller.startIfNeeded()

        XCTAssertFalse(driver.isInstalled, "默认关闭态不得安装任何状态栏占位分隔符")
        XCTAssertEqual(controller.items.first?.actualSection, nil, "治理未开启时 actualSection 应为 nil（不猜测）")
        XCTAssertEqual(controller.items.first?.visibility, .onScreen)

        controller.setEnabled(true)
        XCTAssertTrue(driver.isInstalled)
        XCTAssertEqual(controller.visualState, .allRevealed)
        XCTAssertEqual(driver.lastVisualState, .allRevealed)
    }

    func testLegacyIndexRuleKeysMigrateCleanlyToStableAppKeys() {
        let migrated = MenuBarGovernanceSettings(
            rules: [
                "com.bytedance.doubao#0": .hidden,
                "SomeTool#1": .alwaysHidden,
                "app:com.raycast.macos": .visible
            ]
        )
        XCTAssertEqual(migrated.rules["app:com.bytedance.doubao"], .hidden)
        XCTAssertEqual(migrated.rules["owner:SomeTool"], .alwaysHidden)
        XCTAssertEqual(migrated.rules["app:com.raycast.macos"], .visible)
        XCTAssertNil(migrated.rules["com.bytedance.doubao#0"])
    }

    // MARK: - P1-1 回归：取消作为串行屏障，旧事务退出绝不覆盖新事务与用户刚选布局

    @MainActor
    func testCancelActsAsSerialBarrierAndOldTransactionNeverOverwritesUserLayout() async throws {
        let provider = MutableWindowListProvider(records: [
            MenuBarWindowRecord(windowID: 610, ownerPID: 610, ownerName: "WeChat", bundleIdentifier: "com.tencent.xinWeChat", displayName: "WeChat", frame: CGRect(x: 1200, y: 0, width: 30, height: 36)),
            MenuBarWindowRecord(windowID: 611, ownerPID: 611, ownerName: "Slack", bundleIdentifier: "com.tinyspeck.slackmacgap", displayName: "Slack", frame: CGRect(x: 1240, y: 0, width: 30, height: 36))
        ])
        let driver = MockMenuBarStatusItemDriver()
        driver.mockSeparatorFrames = MenuBarSeparatorFrames(
            toggleWindowID: 1,
            toggleFrame: CGRect(x: 1120, y: 0, width: 22, height: 36),
            hiddenSeparatorWindowID: 2,
            hiddenSeparatorFrame: CGRect(x: 1100, y: 0, width: 14, height: 36),
            alwaysHiddenSeparatorWindowID: 3,
            alwaysHiddenSeparatorFrame: CGRect(x: 920, y: 0, width: 20, height: 36)
        )

        let gatedDrag = GatedMenuBarDragDriver()
        let controller = MenuBarGovernanceController(
            store: InMemoryMenuBarGovernanceStore(initial: MenuBarGovernanceSettings(isEnabled: true)),
            statusDriver: driver,
            scanner: MenuBarItemScanner(provider: provider, currentPID: 999),
            arranger: MenuBarItemArranger(dragDriver: gatedDrag),
            accessibilityChecker: AccessibilityPermissionChecker(probe: StaticAccessibilityProbe(granted: true)),
            localization: LocalizationController(store: InMemoryLanguagePreferenceStore(initial: .zhHans)),
            settleDelayNanoseconds: 0,
            safeLayoutProvider: { Self.notchLayout },
            observeSystemNotifications: false
        )
        controller.startIfNeeded()
        XCTAssertEqual(controller.visualState, .allRevealed)

        let wechat = try XCTUnwrap(controller.items.first { $0.windowID == 610 })
        let slack = try XCTUnwrap(controller.items.first { $0.windowID == 611 })

        // 1. 启动第一笔移动，卡在驱动内模拟尚未释放鼠标
        let firstTask = Task { @MainActor in
            await controller.setTargetSection(.hidden, for: wechat)
        }
        await gatedDrag.waitUntilEntered()
        XCTAssertTrue(controller.isReconciling)
        XCTAssertEqual(gatedDrag.activeConcurrencyPeak, 1)

        // 2. 用户中途主动点击「立即收起」（内部会取消旧事务并切为 .collapsed）
        controller.collapseAll()
        XCTAssertEqual(controller.visualState, .collapsed)
        XCTAssertEqual(controller.operationPhase, .cancelling, "旧驱动未释放鼠标前必须维持 .cancelling 忙碌屏障")
        XCTAssertTrue(controller.isReconciling)

        // 3. 在旧驱动释放鼠标前尝试发起第二笔移动，必须被串行屏障拒绝，绝不可并发进入驱动
        let secondOutcome = await controller.setTargetSection(.hidden, for: slack)
        XCTAssertEqual(secondOutcome, .cancelledByUser)
        XCTAssertEqual(gatedDrag.totalStarts, 1, "旧事务未彻底退出前不得并发进入第二次拖拽")

        // 4. 放行旧驱动完成鼠标释放并退出
        gatedDrag.resume(with: .cancelled)
        _ = await firstTask.value
        await controller.drainActiveOperation()

        // 5. 断言：旧事务退出后既不能把用户刚选的 .collapsed 改回 .allRevealed，也不能残留忙碌态
        XCTAssertFalse(controller.isReconciling)
        XCTAssertEqual(controller.operationPhase, .idle)
        XCTAssertEqual(controller.visualState, .collapsed, "旧事务收尾绝不得覆盖用户新选择的布局")
        XCTAssertEqual(driver.lastVisualState, .collapsed)
    }

    // MARK: - P1-2 回归：真实拖拽驱动全路径（已按键、按下前复核失败、末段45ms防抢鼠标、mouseUp失败）

    func testLiveDragDriverRefusesToStartWhenUserAlreadyHoldingMouseButton() async {
        let backend = ScriptedPointerBackend(initialCursor: CGPoint(x: 500, y: 500), buttonPressed: true)
        let driver = LiveCGEventMenuBarDragDriver(backend: backend)

        let outcome = await driver.performCommandDrag(
            from: CGPoint(x: 1200, y: 18),
            to: CGPoint(x: 1080, y: 18),
            preflightBeforeMouseDown: { true }
        )

        XCTAssertEqual(outcome, .interruptedByUser)
        XCTAssertTrue(backend.postedEvents.isEmpty, "用户已按着鼠标键时绝不应发送任何系统事件")
    }

    func testLiveDragDriverAbortsBeforeMouseDownWhenPreflightFailsAfterMove() async {
        let backend = ScriptedPointerBackend(initialCursor: CGPoint(x: 500, y: 500))
        let driver = LiveCGEventMenuBarDragDriver(backend: backend)

        let outcome = await driver.performCommandDrag(
            from: CGPoint(x: 1200, y: 18),
            to: CGPoint(x: 1080, y: 18),
            preflightBeforeMouseDown: { false }
        )

        XCTAssertEqual(outcome, .preflightFailed)
        XCTAssertEqual(backend.postedEvents.map(\.type), [.mouseMoved], "按下前复核失败不得发送 leftMouseDown")
    }

    func testLiveDragDriverAbortsWithoutMouseDownWhenUserTakesOverDuringAsyncPreflight() async {
        let backend = ScriptedPointerBackend(initialCursor: CGPoint(x: 500, y: 500))
        let driver = LiveCGEventMenuBarDragDriver(backend: backend)

        // 模拟在异步 preflight 回调期间用户按下鼠标键并把光标移走，随后 preflight 返回 true
        let outcome = await driver.performCommandDrag(
            from: CGPoint(x: 1200, y: 18),
            to: CGPoint(x: 1080, y: 18),
            preflightBeforeMouseDown: {
                backend.simulateUserTakeover(cursor: CGPoint(x: 640, y: 420), buttonPressed: true)
                return true
            }
        )

        XCTAssertEqual(outcome, .interruptedByUser, "异步 preflight 期间用户接管必须优先回报 .interruptedByUser")
        XCTAssertFalse(backend.postedEvents.contains { $0.type == .leftMouseDown }, "异步 preflight 返回后发现用户接管绝不得发出 leftMouseDown")
        XCTAssertEqual(backend.warpedPoints.count, 0)
    }

    func testLiveDragDriverDetectsUserMovementDuringPostInterpolation45msWaitAndDoesNotWarp() async {
        let backend = ScriptedPointerBackend(initialCursor: CGPoint(x: 500, y: 500))
        // 在插值完成后的第一个 45ms 等待（mouseUp 尚未发送）期间模拟用户把鼠标移到 (700, 400)
        backend.onSleep = { ms, _, state in
            let hasPostedMouseUp = state.posted.contains { $0.type == .leftMouseUp }
            if ms == 45 && !hasPostedMouseUp {
                state.cursor = CGPoint(x: 700, y: 400)
            }
        }
        let driver = LiveCGEventMenuBarDragDriver(backend: backend)

        let outcome = await driver.performCommandDrag(
            from: CGPoint(x: 1200, y: 18),
            to: CGPoint(x: 1080, y: 18),
            preflightBeforeMouseDown: { true }
        )

        XCTAssertEqual(outcome, .interruptedByUser)
        XCTAssertEqual(backend.postedEvents.last?.type, .leftMouseUp)
        XCTAssertEqual(backend.postedEvents.last?.point, CGPoint(x: 700, y: 400), "用户接管后应在当前鼠标位置安全释放")
        XCTAssertEqual(backend.warpedPoints.count, 0, "用户接管鼠标后绝不能 warp 抢回光标")
    }

    func testLiveDragDriverSkipsWarpWhenUserMovesCursorDuringPostMouseUp45msWait() async {
        let backend = ScriptedPointerBackend(initialCursor: CGPoint(x: 500, y: 500))
        // 在 mouseUp 发送之后的 45ms 等待期间模拟用户移动鼠标
        backend.onSleep = { ms, _, state in
            let hasPostedMouseUp = state.posted.contains { $0.type == .leftMouseUp }
            if ms == 45 && hasPostedMouseUp {
                state.cursor = CGPoint(x: 820, y: 310)
            }
        }
        let driver = LiveCGEventMenuBarDragDriver(backend: backend)

        let outcome = await driver.performCommandDrag(
            from: CGPoint(x: 1200, y: 18),
            to: CGPoint(x: 1080, y: 18),
            preflightBeforeMouseDown: { true }
        )

        XCTAssertEqual(outcome, .completedUserTookOver, "释放后 45ms 内用户已动鼠标应回报用户接管以终止批处理")
        XCTAssertEqual(backend.warpedPoints.count, 0, "释放后 45ms 内用户已动鼠标，绝不应再 warp 抢回原位")
    }

    func testLiveDragDriverReportsUnconfirmedReleaseWhenMouseUpPostingFails() async {
        let backend = ScriptedPointerBackend(initialCursor: CGPoint(x: 500, y: 500), failMouseUp: true)
        let driver = LiveCGEventMenuBarDragDriver(backend: backend)

        let outcome = await driver.performCommandDrag(
            from: CGPoint(x: 1200, y: 18),
            to: CGPoint(x: 1080, y: 18),
            preflightBeforeMouseDown: { true }
        )

        XCTAssertEqual(outcome, .mouseReleaseUnconfirmed, "左键已按下但 mouseUp 均失败必须回报 .mouseReleaseUnconfirmed 触发熔断")
        XCTAssertEqual(backend.warpedPoints.count, 0)
    }

    @MainActor
    func testBatchReconcileStopsImmediatelyAndLocksAutoMoveWhenMouseReleaseUnconfirmed() async {
        let provider = MutableWindowListProvider(records: [
            MenuBarWindowRecord(windowID: 711, ownerPID: 711, ownerName: "AppA", bundleIdentifier: "com.demo.a", displayName: "AppA", frame: CGRect(x: 1200, y: 0, width: 30, height: 36)),
            MenuBarWindowRecord(windowID: 712, ownerPID: 712, ownerName: "AppB", bundleIdentifier: "com.demo.b", displayName: "AppB", frame: CGRect(x: 1240, y: 0, width: 30, height: 36))
        ])
        let driver = MockMenuBarStatusItemDriver()
        driver.mockSeparatorFrames = MenuBarSeparatorFrames(
            toggleWindowID: 1,
            toggleFrame: CGRect(x: 1120, y: 0, width: 22, height: 36),
            hiddenSeparatorWindowID: 2,
            hiddenSeparatorFrame: CGRect(x: 1100, y: 0, width: 14, height: 36),
            alwaysHiddenSeparatorWindowID: 3,
            alwaysHiddenSeparatorFrame: CGRect(x: 920, y: 0, width: 20, height: 36)
        )
        let backend = ScriptedPointerBackend(initialCursor: CGPoint(x: 500, y: 500), failMouseUp: true)
        let realDriver = LiveCGEventMenuBarDragDriver(backend: backend)
        let store = InMemoryMenuBarGovernanceStore(
            initial: MenuBarGovernanceSettings(
                isEnabled: true,
                rules: [
                    "app:com.demo.a": .hidden,
                    "app:com.demo.b": .hidden
                ]
            )
        )

        let controller = MenuBarGovernanceController(
            store: store,
            statusDriver: driver,
            scanner: MenuBarItemScanner(provider: provider, currentPID: 999),
            arranger: MenuBarItemArranger(dragDriver: realDriver),
            accessibilityChecker: AccessibilityPermissionChecker(probe: StaticAccessibilityProbe(granted: true)),
            localization: LocalizationController(store: InMemoryLanguagePreferenceStore(initial: .zhHans)),
            settleDelayNanoseconds: 0,
            safeLayoutProvider: { Self.notchLayout },
            observeSystemNotifications: false
        )
        controller.startIfNeeded()
        controller.toggleRevealAll()
        XCTAssertEqual(controller.visualState, .allRevealed)

        await controller.applyAllPendingRules()

        // 1. 严格只进入一次驱动，绝不继续执行第二项
        let mouseDownCount = backend.postedEvents.filter { $0.type == .leftMouseDown }.count
        XCTAssertEqual(mouseDownCount, 1, "左键释放未确认时必须立即停止整批，绝不能继续拖第二项")
        // 2. 触发熔断锁，且不擅自收起布局
        XCTAssertTrue(controller.isAutoMoveLockedDueToUnconfirmedRelease)
        XCTAssertEqual(controller.visualState, .allRevealed, "释放未确认时绝不得擅自收起巨宽占位符")

        // 3. 熔断期间再次点击批处理不会再进入驱动
        await controller.applyAllPendingRules()
        XCTAssertEqual(backend.postedEvents.filter { $0.type == .leftMouseDown }.count, 1)

        // 4. 用户手动刷新确认释放后可解除熔断
        controller.refreshItems(clearReleaseSafetyLock: true)
        XCTAssertFalse(controller.isAutoMoveLockedDueToUnconfirmedRelease)
    }

    @MainActor
    func testBatchReconcileStopsRemainingItemsWhenUserTakesOverAfterMouseUp() async {
        let provider = MutableWindowListProvider(records: [
            MenuBarWindowRecord(windowID: 721, ownerPID: 721, ownerName: "AppA", bundleIdentifier: "com.demo.a", displayName: "AppA", frame: CGRect(x: 1200, y: 0, width: 30, height: 36)),
            MenuBarWindowRecord(windowID: 722, ownerPID: 722, ownerName: "AppB", bundleIdentifier: "com.demo.b", displayName: "AppB", frame: CGRect(x: 1240, y: 0, width: 30, height: 36))
        ])
        let driver = MockMenuBarStatusItemDriver()
        driver.mockSeparatorFrames = MenuBarSeparatorFrames(
            toggleWindowID: 1,
            toggleFrame: CGRect(x: 1120, y: 0, width: 22, height: 36),
            hiddenSeparatorWindowID: 2,
            hiddenSeparatorFrame: CGRect(x: 1100, y: 0, width: 14, height: 36),
            alwaysHiddenSeparatorWindowID: 3,
            alwaysHiddenSeparatorFrame: CGRect(x: 920, y: 0, width: 20, height: 36)
        )
        let dragSpy = SpyMenuBarDragDriver { _, destination in
            provider.updateFrame(windowID: 721, newFrame: CGRect(x: destination.x - 15, y: 0, width: 30, height: 36))
            return .completedUserTookOver
        }
        let store = InMemoryMenuBarGovernanceStore(
            initial: MenuBarGovernanceSettings(
                isEnabled: true,
                rules: [
                    "app:com.demo.a": .hidden,
                    "app:com.demo.b": .hidden
                ]
            )
        )

        let controller = MenuBarGovernanceController(
            store: store,
            statusDriver: driver,
            scanner: MenuBarItemScanner(provider: provider, currentPID: 999),
            arranger: MenuBarItemArranger(dragDriver: dragSpy),
            accessibilityChecker: AccessibilityPermissionChecker(probe: StaticAccessibilityProbe(granted: true)),
            localization: LocalizationController(store: InMemoryLanguagePreferenceStore(initial: .zhHans)),
            settleDelayNanoseconds: 0,
            safeLayoutProvider: { Self.notchLayout },
            observeSystemNotifications: false
        )
        controller.startIfNeeded()
        controller.toggleRevealAll()

        await controller.applyAllPendingRules()
        XCTAssertEqual(dragSpy.recordedDrags.count, 1, "释放后检测到用户接管鼠标，必须立刻停止余下批处理")
    }

    @MainActor
    func testBatchReconcileStopsRemainingItemsEvenWhenVerificationFailsAfterUserTookOver() async {
        let provider = MutableWindowListProvider(records: [
            MenuBarWindowRecord(windowID: 725, ownerPID: 725, ownerName: "AppA", bundleIdentifier: "com.demo.a", displayName: "AppA", frame: CGRect(x: 1200, y: 0, width: 30, height: 36)),
            MenuBarWindowRecord(windowID: 726, ownerPID: 726, ownerName: "AppB", bundleIdentifier: "com.demo.b", displayName: "AppB", frame: CGRect(x: 1240, y: 0, width: 30, height: 36))
        ])
        let driver = MockMenuBarStatusItemDriver()
        driver.mockSeparatorFrames = MenuBarSeparatorFrames(
            toggleWindowID: 1,
            toggleFrame: CGRect(x: 1120, y: 0, width: 22, height: 36),
            hiddenSeparatorWindowID: 2,
            hiddenSeparatorFrame: CGRect(x: 1100, y: 0, width: 14, height: 36),
            alwaysHiddenSeparatorWindowID: 3,
            alwaysHiddenSeparatorFrame: CGRect(x: 920, y: 0, width: 20, height: 36)
        )
        // 驱动返回 .completedUserTookOver，但图标实际停在原位未进入目标分区（验证结果为 verificationFailed）
        let dragSpy = SpyMenuBarDragDriver { _, _ in .completedUserTookOver }
        let store = InMemoryMenuBarGovernanceStore(
            initial: MenuBarGovernanceSettings(
                isEnabled: true,
                rules: [
                    "app:com.demo.a": .hidden,
                    "app:com.demo.b": .hidden
                ]
            )
        )

        let controller = MenuBarGovernanceController(
            store: store,
            statusDriver: driver,
            scanner: MenuBarItemScanner(provider: provider, currentPID: 999),
            arranger: MenuBarItemArranger(dragDriver: dragSpy),
            accessibilityChecker: AccessibilityPermissionChecker(probe: StaticAccessibilityProbe(granted: true)),
            localization: LocalizationController(store: InMemoryLanguagePreferenceStore(initial: .zhHans)),
            settleDelayNanoseconds: 0,
            safeLayoutProvider: { Self.notchLayout },
            observeSystemNotifications: false
        )
        controller.startIfNeeded()
        controller.toggleRevealAll()

        await controller.applyAllPendingRules()
        XCTAssertEqual(dragSpy.recordedDrags.count, 1, "即使目标分区验证失败，只要已发生用户接管也必须立即停止余下批处理")
        XCTAssertEqual(controller.visualState, .allRevealed, "用户接管且未完成时不得擅自收起布局")
    }

    @MainActor
    func testPreflightBeforeMouseDownAbortsWhenTargetSeparatorShiftsDuringMoveToSource() async throws {
        let provider = MutableWindowListProvider(records: [
            MenuBarWindowRecord(windowID: 731, ownerPID: 731, ownerName: "AppA", bundleIdentifier: "com.demo.a", displayName: "AppA", frame: CGRect(x: 1200, y: 0, width: 30, height: 36))
        ])
        let driver = MockMenuBarStatusItemDriver()
        driver.mockSeparatorFrames = MenuBarSeparatorFrames(
            toggleWindowID: 1,
            toggleFrame: CGRect(x: 1120, y: 0, width: 22, height: 36),
            hiddenSeparatorWindowID: 2,
            hiddenSeparatorFrame: CGRect(x: 1100, y: 0, width: 14, height: 36),
            alwaysHiddenSeparatorWindowID: 3,
            alwaysHiddenSeparatorFrame: CGRect(x: 920, y: 0, width: 20, height: 36)
        )
        let backend = ScriptedPointerBackend(initialCursor: CGPoint(x: 500, y: 500))
        let shiftingDriver = ShiftingSeparatorDragDriver(
            inner: LiveCGEventMenuBarDragDriver(backend: backend),
            onBeforePreflight: {
                await MainActor.run {
                    driver.mockSeparatorFrames = MenuBarSeparatorFrames(
                        toggleWindowID: 1,
                        toggleFrame: CGRect(x: 1040, y: 0, width: 22, height: 36),
                        hiddenSeparatorWindowID: 2,
                        hiddenSeparatorFrame: CGRect(x: 1020, y: 0, width: 14, height: 36),
                        alwaysHiddenSeparatorWindowID: 3,
                        alwaysHiddenSeparatorFrame: CGRect(x: 860, y: 0, width: 20, height: 36)
                    )
                }
            }
        )

        let controller = MenuBarGovernanceController(
            store: InMemoryMenuBarGovernanceStore(initial: MenuBarGovernanceSettings(isEnabled: true)),
            statusDriver: driver,
            scanner: MenuBarItemScanner(provider: provider, currentPID: 999),
            arranger: MenuBarItemArranger(dragDriver: shiftingDriver),
            accessibilityChecker: AccessibilityPermissionChecker(probe: StaticAccessibilityProbe(granted: true)),
            localization: LocalizationController(store: InMemoryLanguagePreferenceStore(initial: .zhHans)),
            settleDelayNanoseconds: 0,
            safeLayoutProvider: { Self.notchLayout },
            observeSystemNotifications: false
        )
        controller.startIfNeeded()

        let appA = try XCTUnwrap(controller.items.first { $0.windowID == 731 })
        let outcome = await controller.setTargetSection(.hidden, for: appA)

        XCTAssertEqual(outcome, .sourceWindowMismatch, "按下前目标分隔符发生漂移必须安全中止，不得按旧坐标盲拖")
        XCTAssertFalse(backend.postedEvents.contains { $0.type == .leftMouseDown })
    }

    // MARK: - P1-2 新回归：同高左副屏紧凑 alwaysHidden 分隔符必须校验失败且实际分区为 nil

    func testCompactAlwaysHiddenSeparatorOnLeftSecondaryDisplayIsRejectedAsInvalidAndUnknown() {
        let primaryBounds = CGRect(x: 0, y: 0, width: 1470, height: 37)
        let leftSecondaryCompactAlways = MenuBarSeparatorFrames(
            toggleWindowID: 1,
            toggleFrame: CGRect(x: 1120, y: 0, width: 22, height: 36),
            hiddenSeparatorWindowID: 2,
            hiddenSeparatorFrame: CGRect(x: 1100, y: 0, width: 14, height: 36),
            alwaysHiddenSeparatorWindowID: 3,
            alwaysHiddenSeparatorFrame: CGRect(x: -120, y: 0, width: 20, height: 36)
        )

        XCTAssertFalse(
            leftSecondaryCompactAlways.isCompleteAndValid(
                isAlwaysHiddenEnabled: true,
                primaryMenuBarBounds: primaryBounds
            ),
            "位于左副屏的紧凑彻底隐藏分隔符必须判定为无效"
        )
        XCTAssertNil(
            MenuBarItemScanner.classifyActualSection(
                for: CGRect(x: 980, y: 0, width: 28, height: 36),
                separatorFrames: leftSecondaryCompactAlways,
                isGovernanceEnabled: true,
                isAlwaysHiddenEnabled: true,
                isSystemFixed: false,
                isSpaceGuard: false,
                primaryMenuBarBounds: primaryBounds
            ),
            "紧凑彻底隐藏分隔符归属左副屏时，实际分区必须为 nil（未知），绝不可误判为 .hidden"
        )
    }

    // MARK: - P1-3 回归：同高左侧副屏可见图标绝不误判为主屏隐藏项

    func testScannerExcludesVisibleIconOnLeftSecondaryDisplayAtSameMenuBarY() {
        let layoutWithLeftSecondary = MenuBarSafeLayout(
            primaryMenuBarBounds: CGRect(x: 0, y: 0, width: 1470, height: 37),
            safeRightArea: CGRect(x: 835, y: 0, width: 635, height: 37),
            hasNotch: true,
            otherScreenMenuBarBounds: [CGRect(x: -1920, y: 0, width: 1920, height: 24)]
        )
        let separatorFrames = MenuBarSeparatorFrames(
            toggleWindowID: 1,
            toggleFrame: CGRect(x: 1120, y: 0, width: 22, height: 36),
            hiddenSeparatorWindowID: 2,
            hiddenSeparatorFrame: CGRect(x: -3896, y: 0, width: 5016, height: 36),
            alwaysHiddenSeparatorWindowID: 3,
            alwaysHiddenSeparatorFrame: CGRect(x: -9500, y: 0, width: 5016, height: 36)
        )

        let records: [MenuBarWindowRecord] = [
            // 主屏可见图标 windowID=10
            MenuBarWindowRecord(windowID: 10, ownerPID: 500, ownerName: "DemoApp", bundleIdentifier: "com.demo.app", displayName: "DemoApp", frame: CGRect(x: 1200, y: 0, width: 32, height: 36), isOnScreen: true, alpha: 1.0),
            // 同高左侧实体副屏上的可见镜像图标 windowID=11（x = -120, y = 0, isOnScreen = true）
            MenuBarWindowRecord(windowID: 11, ownerPID: 500, ownerName: "DemoApp", bundleIdentifier: "com.demo.app", displayName: "DemoApp", frame: CGRect(x: -120, y: 0, width: 32, height: 24), isOnScreen: true, alpha: 1.0)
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
            safeLayout: layoutWithLeftSecondary
        )

        XCTAssertEqual(slots.map(\.windowID), [10], "同高左副屏上的可见镜像窗口必须被剔除，不得算作主屏隐藏项")
    }

    // MARK: - P1-4 回归：启用彻底隐藏区但缺失其分隔符时必须判为 nil（未知），不得误判为 .hidden

    @MainActor
    func testMissingAlwaysHiddenSeparatorWhenEnabledClassifiesAsUnknownAndBlocksAutoMove() async {
        let incompleteSeparators = MenuBarSeparatorFrames(
            toggleWindowID: 1,
            toggleFrame: CGRect(x: 1120, y: 0, width: 22, height: 36),
            hiddenSeparatorWindowID: 2,
            hiddenSeparatorFrame: CGRect(x: 1100, y: 0, width: 14, height: 36),
            alwaysHiddenSeparatorWindowID: nil,
            alwaysHiddenSeparatorFrame: nil
        )

        XCTAssertFalse(
            incompleteSeparators.isCompleteAndValid(
                isAlwaysHiddenEnabled: true,
                primaryMenuBarBounds: Self.notchLayout.primaryMenuBarBounds
            )
        )
        XCTAssertNil(
            MenuBarItemScanner.classifyActualSection(
                for: CGRect(x: 980, y: 0, width: 28, height: 36),
                separatorFrames: incompleteSeparators,
                isGovernanceEnabled: true,
                isAlwaysHiddenEnabled: true,
                isSystemFixed: false,
                isSpaceGuard: false,
                primaryMenuBarBounds: Self.notchLayout.primaryMenuBarBounds
            ),
            "启用彻底隐藏区却缺失其分隔符时，必须返回 nil 而不是误判为 .hidden"
        )

        // 验证控制器在分隔符不完整时拒绝自动移动，且不把界面擅自收起为 .collapsed
        let provider = MutableWindowListProvider(records: [
            MenuBarWindowRecord(windowID: 701, ownerPID: 701, ownerName: "WeChat", bundleIdentifier: "com.tencent.xinWeChat", displayName: "WeChat", frame: CGRect(x: 1200, y: 0, width: 30, height: 36))
        ])
        let driver = MockMenuBarStatusItemDriver()
        driver.mockSeparatorFrames = incompleteSeparators
        let dragSpy = SpyMenuBarDragDriver { _, _ in .completed }

        let controller = MenuBarGovernanceController(
            store: InMemoryMenuBarGovernanceStore(initial: MenuBarGovernanceSettings(isEnabled: true, isAlwaysHiddenSectionEnabled: true)),
            statusDriver: driver,
            scanner: MenuBarItemScanner(provider: provider, currentPID: 999),
            arranger: MenuBarItemArranger(dragDriver: dragSpy),
            accessibilityChecker: AccessibilityPermissionChecker(probe: StaticAccessibilityProbe(granted: true)),
            localization: LocalizationController(store: InMemoryLanguagePreferenceStore(initial: .zhHans)),
            settleDelayNanoseconds: 0,
            safeLayoutProvider: { Self.notchLayout },
            observeSystemNotifications: false
        )
        controller.startIfNeeded()
        XCTAssertEqual(controller.visualState, .allRevealed)
        XCTAssertNil(controller.items.first?.actualSection)

        if let wechat = controller.items.first {
            let outcome = await controller.setTargetSection(.hidden, for: wechat)
            XCTAssertEqual(outcome, .separatorUnavailable)
        } else {
            XCTFail("Expected WeChat item")
        }
        XCTAssertEqual(dragSpy.recordedDrags.count, 0)
        XCTAssertEqual(controller.visualState, .allRevealed, "分隔符失效时不得擅自收起巨宽占位符")
    }

    // MARK: - 扫描器：状态拆分、多屏过滤、多图标稳定身份与刘海遮挡识别

    func testScannerSplitsRulesActualSectionAndVisibilityAndUsesStableAppRuleKeys() throws {
        let separatorFrames = MenuBarSeparatorFrames(
            toggleWindowID: 1001,
            toggleFrame: CGRect(x: 1120, y: 0, width: 22, height: 36),
            hiddenSeparatorWindowID: 1002,
            hiddenSeparatorFrame: CGRect(x: 1100, y: 0, width: 14, height: 36),
            alwaysHiddenSeparatorWindowID: 1003,
            alwaysHiddenSeparatorFrame: CGRect(x: 920, y: 0, width: 20, height: 36)
        )

        let records: [MenuBarWindowRecord] = [
            MenuBarWindowRecord(windowID: 1001, ownerPID: 999, ownerName: "SpaceGuard", bundleIdentifier: "com.lorwy.spaceguard", displayName: "SpaceGuard", frame: CGRect(x: 1120, y: 0, width: 22, height: 36)),
            MenuBarWindowRecord(windowID: 1002, ownerPID: 999, ownerName: "SpaceGuard", bundleIdentifier: "com.lorwy.spaceguard", displayName: "SpaceGuard", frame: CGRect(x: 1100, y: 0, width: 14, height: 36)),
            MenuBarWindowRecord(windowID: 1003, ownerPID: 999, ownerName: "SpaceGuard", bundleIdentifier: "com.lorwy.spaceguard", displayName: "SpaceGuard", frame: CGRect(x: 920, y: 0, width: 20, height: 36)),
            MenuBarWindowRecord(windowID: 1004, ownerPID: 999, ownerName: "SpaceGuard", bundleIdentifier: "com.lorwy.spaceguard", displayName: "SpaceGuard", frame: CGRect(x: 1150, y: 0, width: 80, height: 36)),
            MenuBarWindowRecord(windowID: 2001, ownerPID: 101, ownerName: "Control Center", bundleIdentifier: "com.apple.controlcenter", displayName: "Control Center", frame: CGRect(x: 1360, y: 0, width: 32, height: 36)),
            MenuBarWindowRecord(windowID: 3001, ownerPID: 301, ownerName: "Raycast", bundleIdentifier: "com.raycast.macos", displayName: "Raycast", frame: CGRect(x: 1240, y: 0, width: 28, height: 36)),
            MenuBarWindowRecord(windowID: 3002, ownerPID: 302, ownerName: "Paste", bundleIdentifier: "com.wiheads.paste", displayName: "Paste", frame: CGRect(x: 990, y: 0, width: 28, height: 36)),
            MenuBarWindowRecord(windowID: 3003, ownerPID: 303, ownerName: "Karabiner", bundleIdentifier: "org.pqrs.Karabiner", displayName: "Karabiner", frame: CGRect(x: 760, y: 0, width: 28, height: 36)),
            MenuBarWindowRecord(windowID: 3004, ownerPID: 304, ownerName: "Stats", bundleIdentifier: "eu.exelban.Stats", displayName: "Stats", frame: CGRect(x: 1280, y: 0, width: 30, height: 36)),
            MenuBarWindowRecord(windowID: 3005, ownerPID: 304, ownerName: "Stats", bundleIdentifier: "eu.exelban.Stats", displayName: "Stats", frame: CGRect(x: 1030, y: 0, width: 30, height: 36))
        ]

        let scanner = MenuBarItemScanner(
            provider: MutableWindowListProvider(records: records),
            currentPID: 999,
            currentBundleIdentifier: "com.lorwy.spaceguard"
        )

        let rules: [String: MenuBarSection] = [
            "app:com.raycast.macos": .hidden,
            "app:org.pqrs.Karabiner": .alwaysHidden,
            "app:eu.exelban.Stats": .hidden
        ]

        let slots = scanner.scan(
            separatorFrames: separatorFrames,
            rules: rules,
            isGovernanceEnabled: true,
            isAlwaysHiddenEnabled: true,
            safeLayout: Self.notchLayout
        )

        XCTAssertEqual(slots.count, 7)

        let raycast = try XCTUnwrap(slots.first { $0.windowID == 3001 })
        XCTAssertEqual(raycast.ruleKey, "app:com.raycast.macos")
        XCTAssertEqual(raycast.actualSection, .visible)
        XCTAssertEqual(raycast.desiredSection, .hidden)
        XCTAssertEqual(raycast.visibility, .onScreen)
        XCTAssertTrue(raycast.needsReconcile)

        let karabiner = try XCTUnwrap(slots.first { $0.windowID == 3003 })
        XCTAssertEqual(karabiner.actualSection, .alwaysHidden)
        XCTAssertEqual(karabiner.visibility, .obscuredByNotchOrOverflow)

        let statsA = try XCTUnwrap(slots.first { $0.windowID == 3004 })
        let statsB = try XCTUnwrap(slots.first { $0.windowID == 3005 })
        XCTAssertTrue(statsA.isMultiIconApp)
        XCTAssertTrue(statsB.isMultiIconApp)
        XCTAssertEqual(statsA.ruleKey, "app:eu.exelban.Stats")
        XCTAssertEqual(statsB.ruleKey, "app:eu.exelban.Stats")
        XCTAssertNotEqual(statsA.id, statsB.id)
        XCTAssertTrue(statsA.needsReconcile)
        XCTAssertFalse(statsB.needsReconcile)
    }

    func testScannerFiltersOffScreenTransparentSecondaryDisplayAndOverlappingDuplicates() throws {
        let separatorFrames = MenuBarSeparatorFrames(
            toggleWindowID: 9074,
            toggleFrame: CGRect(x: 1103, y: 0, width: 38, height: 36),
            hiddenSeparatorWindowID: 9076,
            hiddenSeparatorFrame: CGRect(x: -3913, y: 0, width: 5016, height: 36),
            alwaysHiddenSeparatorWindowID: 9078,
            alwaysHiddenSeparatorFrame: CGRect(x: -9500, y: 0, width: 5016, height: 36)
        )

        let records: [MenuBarWindowRecord] = [
            MenuBarWindowRecord(windowID: 8872, ownerPID: 44704, ownerName: "豆包", bundleIdentifier: "com.bytedance.doubao", displayName: "豆包", frame: CGRect(x: -4123, y: 0, width: 48, height: 36), isOnScreen: false, alpha: 1.0),
            MenuBarWindowRecord(windowID: 8871, ownerPID: 44704, ownerName: "豆包", bundleIdentifier: "com.bytedance.doubao", displayName: "豆包", frame: CGRect(x: -4043, y: -1080, width: 48, height: 24), isOnScreen: false, alpha: 1.0),
            MenuBarWindowRecord(windowID: 8820, ownerPID: 7829, ownerName: "ChatGPT", bundleIdentifier: "com.openai.chat", displayName: "ChatGPT", frame: CGRect(x: 1240, y: 0, width: 38, height: 36), isOnScreen: true, alpha: 1.0),
            MenuBarWindowRecord(windowID: 179, ownerPID: 7829, ownerName: "ChatGPT", bundleIdentifier: "com.openai.chat", displayName: "ChatGPT", frame: CGRect(x: 1378, y: -1080, width: 38, height: 24), isOnScreen: true, alpha: 1.0),
            MenuBarWindowRecord(windowID: 8811, ownerPID: 8232, ownerName: "ChatGPT Computer Use", bundleIdentifier: "com.openai.computeruse", displayName: "ChatGPT Computer Use", frame: CGRect(x: 0, y: 0, width: 48, height: 36), isOnScreen: false, alpha: 1.0),
            MenuBarWindowRecord(windowID: 224, ownerPID: 751, ownerName: "TransparentHelper", bundleIdentifier: "com.demo.transparent", displayName: "TransparentHelper", frame: CGRect(x: 1200, y: 0, width: 32, height: 36), isOnScreen: true, alpha: 0.0),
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
            safeLayout: Self.notchLayout
        )

        XCTAssertEqual(slots.count, 3)

        let doubao = try XCTUnwrap(slots.first { $0.bundleIdentifier == "com.bytedance.doubao" })
        XCTAssertEqual(doubao.actualSection, .hidden)
        XCTAssertEqual(doubao.visibility, .pushedOffScreen)

        let chatgpt = try XCTUnwrap(slots.first { $0.bundleIdentifier == "com.openai.chat" })
        XCTAssertEqual(chatgpt.actualSection, .visible)
        XCTAssertEqual(chatgpt.visibility, .onScreen)

        XCTAssertNil(slots.first { $0.bundleIdentifier == "com.openai.computeruse" })
        XCTAssertNil(slots.first { $0.bundleIdentifier == "com.demo.transparent" })
    }

    func testArrangerRejectsDropOrSourceOutsideNotchSafeRightArea() {
        let separatorsNearNotch = MenuBarSeparatorFrames(
            toggleWindowID: 1,
            toggleFrame: CGRect(x: 1120, y: 0, width: 22, height: 36),
            hiddenSeparatorWindowID: 2,
            hiddenSeparatorFrame: CGRect(x: 1100, y: 0, width: 14, height: 36),
            alwaysHiddenSeparatorWindowID: 3,
            alwaysHiddenSeparatorFrame: CGRect(x: 840, y: 0, width: 20, height: 36)
        )

        let itemSafe = CGRect(x: 1180, y: 0, width: 30, height: 36)
        XCTAssertNil(
            MenuBarItemArranger.targetDropPoint(
                for: .alwaysHidden,
                itemFrame: itemSafe,
                separatorFrames: separatorsNearNotch,
                isAlwaysHiddenEnabled: true,
                safeLayout: Self.notchLayout
            )
        )

        let hiddenDrop = MenuBarItemArranger.targetDropPoint(
            for: .hidden,
            itemFrame: itemSafe,
            separatorFrames: separatorsNearNotch,
            isAlwaysHiddenEnabled: true,
            safeLayout: Self.notchLayout
        )
        XCTAssertNotNil(hiddenDrop)

        let itemBehindNotch = CGRect(x: 755, y: 0, width: 30, height: 36)
        XCTAssertNil(
            MenuBarItemArranger.targetDropPoint(
                for: .visible,
                itemFrame: itemBehindNotch,
                separatorFrames: separatorsNearNotch,
                isAlwaysHiddenEnabled: true,
                safeLayout: Self.notchLayout
            )
        )
    }

    @MainActor
    func testPlanBWithAccessibilityMovesItemAndVerifiesBySameWindowID() async throws {
        let provider = MutableWindowListProvider(records: [
            MenuBarWindowRecord(windowID: 601, ownerPID: 601, ownerName: "WeChat", bundleIdentifier: "com.tencent.xinWeChat", displayName: "WeChat", frame: CGRect(x: 1200, y: 0, width: 30, height: 36))
        ])
        let driver = MockMenuBarStatusItemDriver()
        driver.mockSeparatorFrames = MenuBarSeparatorFrames(
            toggleWindowID: 1,
            toggleFrame: CGRect(x: 1120, y: 0, width: 22, height: 36),
            hiddenSeparatorWindowID: 2,
            hiddenSeparatorFrame: CGRect(x: 1100, y: 0, width: 14, height: 36),
            alwaysHiddenSeparatorWindowID: 3,
            alwaysHiddenSeparatorFrame: CGRect(x: 920, y: 0, width: 20, height: 36)
        )
        let dragSpy = SpyMenuBarDragDriver { _, destination in
            provider.updateFrame(windowID: 601, newFrame: CGRect(x: destination.x - 15, y: 0, width: 30, height: 36))
            return .completed
        }

        let controller = MenuBarGovernanceController(
            store: InMemoryMenuBarGovernanceStore(initial: MenuBarGovernanceSettings(isEnabled: true)),
            statusDriver: driver,
            scanner: MenuBarItemScanner(provider: provider, currentPID: 999),
            arranger: MenuBarItemArranger(dragDriver: dragSpy),
            accessibilityChecker: AccessibilityPermissionChecker(probe: StaticAccessibilityProbe(granted: true)),
            localization: LocalizationController(store: InMemoryLanguagePreferenceStore(initial: .zhHans)),
            settleDelayNanoseconds: 0,
            safeLayoutProvider: { Self.notchLayout },
            observeSystemNotifications: false
        )
        controller.startIfNeeded()

        let wechat = try XCTUnwrap(controller.items.first { $0.windowID == 601 })
        let outcome = await controller.setTargetSection(.alwaysHidden, for: wechat)

        XCTAssertEqual(outcome, .moved)
        XCTAssertEqual(dragSpy.recordedDrags.count, 1)
        XCTAssertEqual(controller.alwaysHiddenCount, 1)
        XCTAssertEqual(controller.visibleCount, 0)
        XCTAssertEqual(controller.visualState, .collapsed)
    }

    @MainActor
    func testPlanBAbortsDragSafelyWhenTopmostWindowAtSourceDoesNotMatchTargetWindowID() async throws {
        let provider = MutableWindowListProvider(
            records: [
                MenuBarWindowRecord(windowID: 901, ownerPID: 901, ownerName: "AppA", bundleIdentifier: "com.demo.appa", displayName: "AppA", frame: CGRect(x: 1180, y: 0, width: 32, height: 36)),
                MenuBarWindowRecord(windowID: 902, ownerPID: 902, ownerName: "AppB", bundleIdentifier: "com.demo.appb", displayName: "AppB", frame: CGRect(x: 1220, y: 0, width: 32, height: 36))
            ],
            topmostOverride: { _ in 902 }
        )
        let driver = MockMenuBarStatusItemDriver()
        driver.mockSeparatorFrames = MenuBarSeparatorFrames(
            toggleWindowID: 1,
            toggleFrame: CGRect(x: 1120, y: 0, width: 22, height: 36),
            hiddenSeparatorWindowID: 2,
            hiddenSeparatorFrame: CGRect(x: 1100, y: 0, width: 14, height: 36),
            alwaysHiddenSeparatorWindowID: 3,
            alwaysHiddenSeparatorFrame: CGRect(x: 920, y: 0, width: 20, height: 36)
        )
        let dragSpy = SpyMenuBarDragDriver { _, _ in .completed }

        let controller = MenuBarGovernanceController(
            store: InMemoryMenuBarGovernanceStore(initial: MenuBarGovernanceSettings(isEnabled: true)),
            statusDriver: driver,
            scanner: MenuBarItemScanner(provider: provider, currentPID: 999),
            arranger: MenuBarItemArranger(dragDriver: dragSpy),
            accessibilityChecker: AccessibilityPermissionChecker(probe: StaticAccessibilityProbe(granted: true)),
            localization: LocalizationController(store: InMemoryLanguagePreferenceStore(initial: .zhHans)),
            settleDelayNanoseconds: 0,
            safeLayoutProvider: { Self.notchLayout },
            observeSystemNotifications: false
        )
        controller.startIfNeeded()

        let appA = try XCTUnwrap(controller.items.first { $0.windowID == 901 })
        let outcome = await controller.setTargetSection(.hidden, for: appA)

        XCTAssertEqual(outcome, .sourceWindowMismatch)
        XCTAssertEqual(dragSpy.recordedDrags.count, 0)
        XCTAssertEqual(controller.feedback?.tone, .warning)
    }

    @MainActor
    func testPlanBWithoutAccessibilityGracefullyFallsBackToPlanA() async throws {
        let provider = MutableWindowListProvider(records: [
            MenuBarWindowRecord(windowID: 501, ownerPID: 501, ownerName: "Dropbox", bundleIdentifier: "com.dropbox.app", displayName: "Dropbox", frame: CGRect(x: 1200, y: 0, width: 28, height: 36))
        ])
        let driver = MockMenuBarStatusItemDriver()
        driver.mockSeparatorFrames = MenuBarSeparatorFrames(
            toggleWindowID: 1,
            toggleFrame: CGRect(x: 1120, y: 0, width: 22, height: 36),
            hiddenSeparatorWindowID: 2,
            hiddenSeparatorFrame: CGRect(x: 1100, y: 0, width: 14, height: 36),
            alwaysHiddenSeparatorWindowID: 3,
            alwaysHiddenSeparatorFrame: CGRect(x: 920, y: 0, width: 20, height: 36)
        )
        let dragSpy = SpyMenuBarDragDriver { _, _ in .completed }
        let store = InMemoryMenuBarGovernanceStore(initial: MenuBarGovernanceSettings(isEnabled: true))

        let controller = MenuBarGovernanceController(
            store: store,
            statusDriver: driver,
            scanner: MenuBarItemScanner(provider: provider, currentPID: 999),
            arranger: MenuBarItemArranger(dragDriver: dragSpy),
            accessibilityChecker: AccessibilityPermissionChecker(probe: StaticAccessibilityProbe(granted: false)),
            localization: LocalizationController(store: InMemoryLanguagePreferenceStore(initial: .zhHans)),
            settleDelayNanoseconds: 0,
            safeLayoutProvider: { Self.notchLayout },
            observeSystemNotifications: false
        )
        controller.startIfNeeded()

        let dropbox = try XCTUnwrap(controller.items.first { $0.windowID == 501 })
        let outcome = await controller.setTargetSection(.alwaysHidden, for: dropbox)

        XCTAssertEqual(outcome, .permissionRequired)
        XCTAssertEqual(dragSpy.recordedDrags.count, 0)
        XCTAssertEqual(store.load().rules["app:com.dropbox.app"], .alwaysHidden)
    }

    @MainActor
    func testPlanAToggleExpandRevealAllAndTerminationCleanup() {
        let store = InMemoryMenuBarGovernanceStore(
            initial: MenuBarGovernanceSettings(isEnabled: true, rules: ["app:com.demo.a": .hidden])
        )
        let driver = MockMenuBarStatusItemDriver()
        let controller = MenuBarGovernanceController(
            store: store,
            statusDriver: driver,
            scanner: MenuBarItemScanner(provider: MutableWindowListProvider(records: [])),
            accessibilityChecker: AccessibilityPermissionChecker(probe: StaticAccessibilityProbe(granted: false)),
            localization: LocalizationController(store: InMemoryLanguagePreferenceStore(initial: .zhHans)),
            settleDelayNanoseconds: 0,
            safeLayoutProvider: { Self.notchLayout },
            observeSystemNotifications: false
        )

        controller.startIfNeeded()
        XCTAssertTrue(driver.isInstalled)
        XCTAssertEqual(controller.visualState, .collapsed)

        controller.statusItemsDidClickToggle(optionPressed: false)
        XCTAssertEqual(controller.visualState, .hiddenExpanded)

        controller.statusItemsDidClickToggle(optionPressed: true)
        XCTAssertEqual(controller.visualState, .allRevealed)

        controller.statusItemsDidClickToggle(optionPressed: false)
        XCTAssertEqual(controller.visualState, .collapsed)

        controller.setEnabled(false)
        XCTAssertFalse(driver.isInstalled)
        XCTAssertEqual(driver.uninstallCount, 1)

        controller.setEnabled(true)
        XCTAssertTrue(driver.isInstalled)
        controller.prepareForTermination()
        XCTAssertFalse(driver.isInstalled)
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

    @MainActor
    func testMenuBarGovernancePageMountsCleanlyInBothLanguages() {
        _ = NSApplication.shared
        let localization = LocalizationController(
            store: InMemoryLanguagePreferenceStore(initial: .zhHans),
            catalog: LocalizedCatalog.load()
        )
        let provider = MutableWindowListProvider(records: [
            MenuBarWindowRecord(windowID: 801, ownerPID: 801, ownerName: "Raycast", bundleIdentifier: "com.raycast.macos", displayName: "Raycast", frame: CGRect(x: 1200, y: 0, width: 28, height: 36)),
            MenuBarWindowRecord(windowID: 802, ownerPID: 802, ownerName: "Stats", bundleIdentifier: "eu.exelban.Stats", displayName: "Stats", frame: CGRect(x: 1240, y: 0, width: 28, height: 36)),
            MenuBarWindowRecord(windowID: 803, ownerPID: 802, ownerName: "Stats", bundleIdentifier: "eu.exelban.Stats", displayName: "Stats", frame: CGRect(x: 760, y: 0, width: 28, height: 36))
        ])
        let driver = MockMenuBarStatusItemDriver()
        let controller = MenuBarGovernanceController(
            store: InMemoryMenuBarGovernanceStore(initial: MenuBarGovernanceSettings(isEnabled: true)),
            statusDriver: driver,
            scanner: MenuBarItemScanner(provider: provider, currentPID: 999),
            accessibilityChecker: AccessibilityPermissionChecker(probe: StaticAccessibilityProbe(granted: false)),
            localization: localization,
            settleDelayNanoseconds: 0,
            safeLayoutProvider: { Self.notchLayout },
            observeSystemNotifications: false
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

    // MARK: - macOS 26+ 64 位合成 windowNumber 防溢出崩溃与 ControlCenter 代理适配回归

    func testSafeCGWindowIDRejectsNonPositiveAnd64BitSyntheticMacOS26WindowNumbers() {
        // 复现 macOS 26.2 崩溃日志现场：NSStatusBarWindow.windowNumber = 0x1_0000_0000 / 0x2_0000_0000 / 0x3_0000_0000 (12884901888)
        XCTAssertNil(LiveNSStatusBarDriver.safeCGWindowID(from: 0))
        XCTAssertNil(LiveNSStatusBarDriver.safeCGWindowID(from: -1))
        XCTAssertNil(LiveNSStatusBarDriver.safeCGWindowID(from: Int.min))
        XCTAssertNil(LiveNSStatusBarDriver.safeCGWindowID(from: Int(UInt32.max) + 1))
        XCTAssertNil(LiveNSStatusBarDriver.safeCGWindowID(from: 0x1_0000_0000))
        XCTAssertNil(LiveNSStatusBarDriver.safeCGWindowID(from: 0x2_0000_0000))
        XCTAssertNil(LiveNSStatusBarDriver.safeCGWindowID(from: 0x3_0000_0000))
        XCTAssertNil(LiveNSStatusBarDriver.safeCGWindowID(from: Int.max))

        XCTAssertEqual(LiveNSStatusBarDriver.safeCGWindowID(from: 1), 1)
        XCTAssertEqual(LiveNSStatusBarDriver.safeCGWindowID(from: 37_201), 37_201)
        XCTAssertEqual(LiveNSStatusBarDriver.safeCGWindowID(from: Int(UInt32.max)), UInt32.max)

        XCTAssertNil(LiveNSStatusBarDriver.safeCGWindowID(from: NSNumber(value: 0)))
        XCTAssertNil(LiveNSStatusBarDriver.safeCGWindowID(from: NSNumber(value: -42)))
        XCTAssertNil(LiveNSStatusBarDriver.safeCGWindowID(from: NSNumber(value: Int64(0x3_0000_0000))))
        XCTAssertEqual(LiveNSStatusBarDriver.safeCGWindowID(from: NSNumber(value: 37_205)), 37_205)
    }

    func testResolveSeparatorFramesFallsBackToAutosaveNameOnMacOS26ExpandedAndCollapsed() {
        let primaryBounds = CGRect(x: 0, y: 0, width: 1512, height: 33)

        // 1. 展开态（模拟 macOS 26.2 主屏活动且存在刘海挤压导致 isOnScreen == false，三项 rawWindowID 均为 nil）
        let expandedToggleHint = LiveNSStatusBarDriver.StatusItemLookupHint(
            isInstalled: true,
            autosaveName: LiveNSStatusBarDriver.toggleAutosaveName,
            expectedWidth: 38,
            rawWindowID: nil,
            rawQuartzFrame: nil
        )
        let expandedHiddenHint = LiveNSStatusBarDriver.StatusItemLookupHint(
            isInstalled: true,
            autosaveName: LiveNSStatusBarDriver.hiddenSeparatorAutosaveName,
            expectedWidth: 30,
            rawWindowID: nil,
            rawQuartzFrame: nil
        )
        let expandedAlwaysHint = LiveNSStatusBarDriver.StatusItemLookupHint(
            isInstalled: true,
            autosaveName: LiveNSStatusBarDriver.alwaysHiddenSeparatorAutosaveName,
            expectedWidth: 36,
            rawWindowID: nil,
            rawQuartzFrame: nil
        )

        let expandedCandidates: [LiveNSStatusBarDriver.OwnStatusWindowCandidate] = [
            .init(
                id: 37_205,
                quartzFrame: CGRect(x: 453, y: 1, width: 34, height: 31),
                isOnScreen: false,
                windowName: LiveNSStatusBarDriver.alwaysHiddenSeparatorAutosaveName
            ),
            .init(
                id: 37_203,
                quartzFrame: CGRect(x: 489, y: 1, width: 28, height: 31),
                isOnScreen: false,
                windowName: LiveNSStatusBarDriver.hiddenSeparatorAutosaveName
            ),
            .init(
                id: 37_201,
                quartzFrame: CGRect(x: 518, y: 0, width: 38, height: 33),
                isOnScreen: false,
                windowName: LiveNSStatusBarDriver.toggleAutosaveName
            )
        ]

        let expandedFrames = LiveNSStatusBarDriver.resolveSeparatorFrames(
            primaryBounds: primaryBounds,
            isHiddenCollapsed: false,
            isAlwaysCollapsed: false,
            toggleHint: expandedToggleHint,
            hiddenHint: expandedHiddenHint,
            alwaysHint: expandedAlwaysHint,
            primaryOwnWindowsProvider: { expandedCandidates }
        )

        XCTAssertEqual(expandedFrames.toggleWindowID, 37_201)
        XCTAssertEqual(expandedFrames.hiddenSeparatorWindowID, 37_203)
        XCTAssertEqual(expandedFrames.alwaysHiddenSeparatorWindowID, 37_205)
        XCTAssertTrue(
            expandedFrames.isCompleteAndValid(
                isAlwaysHiddenEnabled: true,
                primaryMenuBarBounds: primaryBounds
            )
        )

        // 2. 收起态（两个分隔符均被系统撑宽至 5016pt 且 isOnScreen == false）
        let collapsedCandidates: [LiveNSStatusBarDriver.OwnStatusWindowCandidate] = [
            .init(
                id: 37_205,
                quartzFrame: CGRect(x: -9514, y: 0, width: 5016, height: 33),
                isOnScreen: false,
                windowName: LiveNSStatusBarDriver.alwaysHiddenSeparatorAutosaveName
            ),
            .init(
                id: 37_203,
                quartzFrame: CGRect(x: -4498, y: 0, width: 5016, height: 33),
                isOnScreen: false,
                windowName: LiveNSStatusBarDriver.hiddenSeparatorAutosaveName
            ),
            .init(
                id: 37_201,
                quartzFrame: CGRect(x: 518, y: 0, width: 38, height: 33),
                isOnScreen: false,
                windowName: LiveNSStatusBarDriver.toggleAutosaveName
            )
        ]

        let collapsedFrames = LiveNSStatusBarDriver.resolveSeparatorFrames(
            primaryBounds: primaryBounds,
            isHiddenCollapsed: true,
            isAlwaysCollapsed: true,
            toggleHint: expandedToggleHint,
            hiddenHint: expandedHiddenHint,
            alwaysHint: expandedAlwaysHint,
            primaryOwnWindowsProvider: { collapsedCandidates }
        )

        XCTAssertEqual(collapsedFrames.toggleWindowID, 37_201)
        XCTAssertEqual(collapsedFrames.hiddenSeparatorWindowID, 37_203)
        XCTAssertEqual(collapsedFrames.alwaysHiddenSeparatorWindowID, 37_205)
        XCTAssertTrue(
            collapsedFrames.isCompleteAndValid(
                isAlwaysHiddenEnabled: true,
                primaryMenuBarBounds: primaryBounds
            )
        )
    }

    func testResolveSeparatorFramesInactivePrimaryFallbackMatchesUniqueWidthAndRejectsAmbiguity() {
        let primaryBounds = CGRect(x: 0, y: 0, width: 1512, height: 33)
        let toggleHint = LiveNSStatusBarDriver.StatusItemLookupHint(
            isInstalled: true,
            autosaveName: LiveNSStatusBarDriver.toggleAutosaveName,
            expectedWidth: 38,
            rawWindowID: nil,
            rawQuartzFrame: nil
        )
        let hiddenHint = LiveNSStatusBarDriver.StatusItemLookupHint(
            isInstalled: true,
            autosaveName: LiveNSStatusBarDriver.hiddenSeparatorAutosaveName,
            expectedWidth: 30,
            rawWindowID: nil,
            rawQuartzFrame: nil
        )
        let alwaysHint = LiveNSStatusBarDriver.StatusItemLookupHint(
            isInstalled: false,
            autosaveName: LiveNSStatusBarDriver.alwaysHiddenSeparatorAutosaveName,
            expectedWidth: nil,
            rawWindowID: nil,
            rawQuartzFrame: nil
        )

        // 1. 多屏副屏活动时，主屏候选的 windowName 均为 bundleIdentifier，按唯一宽度容差精确命中
        let uniqueCandidates: [LiveNSStatusBarDriver.OwnStatusWindowCandidate] = [
            .init(id: 801, quartzFrame: CGRect(x: 1120, y: 0, width: 38, height: 33), isOnScreen: true, windowName: "com.lorwy.spaceguard"),
            .init(id: 802, quartzFrame: CGRect(x: 1090, y: 0, width: 28, height: 33), isOnScreen: true, windowName: "com.lorwy.spaceguard"),
            .init(id: 803, quartzFrame: CGRect(x: 1160, y: 0, width: 88, height: 33), isOnScreen: true, windowName: "com.lorwy.spaceguard")
        ]
        let resolved = LiveNSStatusBarDriver.resolveSeparatorFrames(
            primaryBounds: primaryBounds,
            isHiddenCollapsed: false,
            isAlwaysCollapsed: false,
            toggleHint: toggleHint,
            hiddenHint: hiddenHint,
            alwaysHint: alwaysHint,
            primaryOwnWindowsProvider: { uniqueCandidates }
        )
        XCTAssertEqual(resolved.toggleWindowID, 801)
        XCTAssertEqual(resolved.hiddenSeparatorWindowID, 802)
        XCTAssertNil(resolved.alwaysHiddenSeparatorWindowID)
        XCTAssertTrue(resolved.isCompleteAndValid(isAlwaysHiddenEnabled: false, primaryMenuBarBounds: primaryBounds))

        // 2. 存在同宽多候选歧义时严格返回 nil，绝不盲猜
        let ambiguousCandidates: [LiveNSStatusBarDriver.OwnStatusWindowCandidate] = [
            .init(id: 901, quartzFrame: CGRect(x: 1120, y: 0, width: 38, height: 33), isOnScreen: true, windowName: "com.lorwy.spaceguard"),
            .init(id: 902, quartzFrame: CGRect(x: 1080, y: 0, width: 38, height: 33), isOnScreen: true, windowName: "com.lorwy.spaceguard")
        ]
        let ambiguous = LiveNSStatusBarDriver.resolveSeparatorFrames(
            primaryBounds: primaryBounds,
            isHiddenCollapsed: false,
            isAlwaysCollapsed: false,
            toggleHint: toggleHint,
            hiddenHint: hiddenHint,
            alwaysHint: alwaysHint,
            primaryOwnWindowsProvider: { ambiguousCandidates }
        )
        XCTAssertNil(ambiguous.toggleWindowID)
        XCTAssertFalse(ambiguous.isCompleteAndValid(isAlwaysHiddenEnabled: false, primaryMenuBarBounds: primaryBounds))
    }

    func testOwnStatusWindowEntryAndProxiedOwnerMetaSupportMacOS26ControlCenterProxy() {
        // 1. 自身窗口判定：兼容直属 PID 与 macOS 26 控制中心代理
        XCTAssertTrue(
            LiveNSStatusBarDriver.isOwnStatusWindowEntry(
                ownerPID: 999,
                ownerName: "SpaceGuard",
                ownerBundleIdentifier: "com.lorwy.spaceguard",
                windowName: nil,
                myPID: 999,
                myBundleIdentifier: "com.lorwy.spaceguard"
            )
        )
        XCTAssertTrue(
            LiveNSStatusBarDriver.isOwnStatusWindowEntry(
                ownerPID: 617,
                ownerName: "控制中心",
                ownerBundleIdentifier: "com.apple.controlcenter",
                windowName: LiveNSStatusBarDriver.toggleAutosaveName,
                myPID: 999,
                myBundleIdentifier: "com.lorwy.spaceguard"
            )
        )
        XCTAssertTrue(
            LiveNSStatusBarDriver.isOwnStatusWindowEntry(
                ownerPID: 617,
                ownerName: "Control Center",
                ownerBundleIdentifier: "com.apple.controlcenter",
                windowName: "com.lorwy.spaceguard",
                myPID: 999,
                myBundleIdentifier: "com.lorwy.spaceguard"
            )
        )
        XCTAssertFalse(
            LiveNSStatusBarDriver.isOwnStatusWindowEntry(
                ownerPID: 617,
                ownerName: "控制中心",
                ownerBundleIdentifier: "com.apple.controlcenter",
                windowName: "com.tencent.xinWeChat",
                myPID: 999,
                myBundleIdentifier: "com.lorwy.spaceguard"
            )
        )

        // 2. 控制中心代理第三方图标还原，且不误伤原生系统组件
        let wechatMeta = LiveMenuBarWindowListProvider.ResolvedProcessMeta(
            pid: 4001,
            ownerName: "微信",
            bundleID: "com.tencent.xinWeChat",
            displayName: "微信",
            bundlePath: "/Applications/WeChat.app"
        )
        let currentMeta = LiveMenuBarWindowListProvider.ResolvedProcessMeta(
            pid: 999,
            ownerName: "SpaceGuard",
            bundleID: "com.lorwy.spaceguard",
            displayName: "SpaceGuard",
            bundlePath: "/Applications/SpaceGuard.app"
        )
        let runningMap = ["com.tencent.xinWeChat": wechatMeta]

        let resolvedWeChat = LiveMenuBarWindowListProvider.resolveEffectiveOwnerMeta(
            rawOwnerPID: 617,
            rawOwnerName: "控制中心",
            rawBundleID: "com.apple.controlcenter",
            rawDisplayName: "控制中心",
            rawBundlePath: nil,
            windowName: "com.tencent.xinWeChat",
            runningAppsByBundleID: runningMap,
            currentAppMeta: currentMeta
        )
        XCTAssertEqual(resolvedWeChat, wechatMeta)

        let resolvedGovernanceToggle = LiveMenuBarWindowListProvider.resolveEffectiveOwnerMeta(
            rawOwnerPID: 617,
            rawOwnerName: "控制中心",
            rawBundleID: "com.apple.controlcenter",
            rawDisplayName: "控制中心",
            rawBundlePath: nil,
            windowName: LiveNSStatusBarDriver.toggleAutosaveName,
            runningAppsByBundleID: runningMap,
            currentAppMeta: currentMeta
        )
        XCTAssertEqual(resolvedGovernanceToggle, currentMeta)

        let resolvedSystemWiFi = LiveMenuBarWindowListProvider.resolveEffectiveOwnerMeta(
            rawOwnerPID: 617,
            rawOwnerName: "控制中心",
            rawBundleID: "com.apple.controlcenter",
            rawDisplayName: "控制中心",
            rawBundlePath: nil,
            windowName: "WiFi",
            runningAppsByBundleID: runningMap,
            currentAppMeta: currentMeta
        )
        XCTAssertEqual(resolvedSystemWiFi.bundleID, "com.apple.controlcenter")
        XCTAssertEqual(resolvedSystemWiFi.pid, 617)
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
        private let onDrag: @Sendable (CGPoint, CGPoint) -> MenuBarDragOutcome

        init(onDrag: @escaping @Sendable (CGPoint, CGPoint) -> MenuBarDragOutcome) {
            self.onDrag = onDrag
        }

        var recordedDrags: [(CGPoint, CGPoint)] {
            drags.withLock { $0 }
        }

        func performCommandDrag(
            from source: CGPoint,
            to destination: CGPoint,
            preflightBeforeMouseDown: @escaping @Sendable () async -> Bool
        ) async -> MenuBarDragOutcome {
            guard await preflightBeforeMouseDown() else {
                return .preflightFailed
            }
            drags.withLock { $0.append((source, destination)) }
            return onDrag(source, destination)
        }
    }

    /// 包装真实驱动，在 preflight 执行前一刻触发回调模拟分隔符坐标实时漂移。
    private struct ShiftingSeparatorDragDriver: MenuBarDragDriver {
        let inner: LiveCGEventMenuBarDragDriver
        let onBeforePreflight: @Sendable () async -> Void

        func performCommandDrag(
            from source: CGPoint,
            to destination: CGPoint,
            preflightBeforeMouseDown: @escaping @Sendable () async -> Bool
        ) async -> MenuBarDragOutcome {
            await inner.performCommandDrag(
                from: source,
                to: destination,
                preflightBeforeMouseDown: {
                    await onBeforePreflight()
                    return await preflightBeforeMouseDown()
                }
            )
        }
    }

    /// 可挂起释放的门控拖拽替身，用于精确测试 P1-1 取消期间的串行屏障。
    private final class GatedMenuBarDragDriver: MenuBarDragDriver, @unchecked Sendable {
        private struct State {
            var activeCount = 0
            var peakCount = 0
            var totalStarts = 0
            var hasEntered = false
            var enteredWaiter: CheckedContinuation<Void, Never>?
            var resumeWaiter: CheckedContinuation<MenuBarDragOutcome, Never>?
        }

        private let state = OSAllocatedUnfairLock(initialState: State())

        var activeConcurrencyPeak: Int { state.withLock { $0.peakCount } }
        var totalStarts: Int { state.withLock { $0.totalStarts } }

        func waitUntilEntered() async {
            await withCheckedContinuation { continuation in
                let alreadyEntered: Bool = state.withLock { s in
                    if s.hasEntered { return true }
                    s.enteredWaiter = continuation
                    return false
                }
                if alreadyEntered {
                    continuation.resume()
                }
            }
        }

        func resume(with outcome: MenuBarDragOutcome) {
            let waiter: CheckedContinuation<MenuBarDragOutcome, Never>? = state.withLock { s in
                let w = s.resumeWaiter
                s.resumeWaiter = nil
                return w
            }
            waiter?.resume(returning: outcome)
        }

        func performCommandDrag(
            from source: CGPoint,
            to destination: CGPoint,
            preflightBeforeMouseDown: @escaping @Sendable () async -> Bool
        ) async -> MenuBarDragOutcome {
            let enteredWaiter: CheckedContinuation<Void, Never>? = state.withLock { s in
                s.totalStarts += 1
                s.activeCount += 1
                s.peakCount = max(s.peakCount, s.activeCount)
                s.hasEntered = true
                let w = s.enteredWaiter
                s.enteredWaiter = nil
                return w
            }
            enteredWaiter?.resume()

            let outcome = await withCheckedContinuation { continuation in
                state.withLock { s in
                    s.resumeWaiter = continuation
                }
            }

            state.withLock { s in
                s.activeCount -= 1
            }
            return outcome
        }
    }

    /// 可编程指针事件后端替身，用于全覆盖 `LiveCGEventMenuBarDragDriver` 真实状态机路径。
    private final class ScriptedPointerBackend: MenuBarPointerEventBackend, @unchecked Sendable {
        struct PostedEvent: Sendable {
            let type: CGEventType
            let point: CGPoint
            let flags: CGEventFlags
        }

        struct MutableState {
            var cursor: CGPoint
            var buttonPressed: Bool
            var sleepCount: Int = 0
            var posted: [PostedEvent] = []
            var warped: [CGPoint] = []
        }

        private let state: OSAllocatedUnfairLock<MutableState>
        private let failMouseUp: Bool
        var onSleep: (@Sendable (Int, Int, inout MutableState) -> Void)?

        init(initialCursor: CGPoint, buttonPressed: Bool = false, failMouseUp: Bool = false) {
            self.state = OSAllocatedUnfairLock(initialState: MutableState(cursor: initialCursor, buttonPressed: buttonPressed))
            self.failMouseUp = failMouseUp
        }

        var postedEvents: [PostedEvent] { state.withLock { $0.posted } }
        var warpedPoints: [CGPoint] { state.withLock { $0.warped } }

        func simulateUserTakeover(cursor: CGPoint, buttonPressed: Bool) {
            state.withLock { s in
                s.cursor = cursor
                s.buttonPressed = buttonPressed
            }
        }

        func currentCursorLocation() -> CGPoint? {
            state.withLock { $0.cursor }
        }

        func isAnyMouseButtonPressed() -> Bool {
            state.withLock { $0.buttonPressed }
        }

        func postMouseEvent(type: CGEventType, point: CGPoint, flags: CGEventFlags) -> Bool {
            if failMouseUp && type == .leftMouseUp {
                return false
            }
            state.withLock { s in
                s.posted.append(PostedEvent(type: type, point: point, flags: flags))
                if type == .mouseMoved || type == .leftMouseDown || type == .leftMouseDragged || type == .leftMouseUp {
                    s.cursor = point
                }
            }
            return true
        }

        func warpCursor(to point: CGPoint) -> Bool {
            state.withLock { s in
                s.warped.append(point)
                s.cursor = point
            }
            return true
        }

        func sleep(milliseconds: Int) async throws {
            try Task.checkCancellation()
            let hook = onSleep
            state.withLock { s in
                s.sleepCount += 1
                hook?(milliseconds, s.sleepCount, &s)
            }
            try Task.checkCancellation()
        }
    }
}
