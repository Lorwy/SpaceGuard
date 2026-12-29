import AppKit
import CoreGraphics
import Foundation

/// 底层 `⌘ + 拖拽` 驱动执行结果。
enum MenuBarDragOutcome: Sendable, Equatable {
    case completed
    /// `leftMouseUp` 已明确成功释放，但随后 45ms 等待中检测到用户动鼠标/按键（不再 warp，并通知批处理停止余下项）。
    case completedUserTookOver
    case cancelled
    case interruptedByUser
    case preflightFailed
    /// 左键已按下但全部 `leftMouseUp` 尝试均失败，释放状态未知（必须立即熔断停止后续自动移动）。
    case mouseReleaseUnconfirmed
    /// 确定未按下左键（或已明确释放）的普通事件发送失败。
    case failed
}

/// 底层指针事件发送后端协议（生产接入 Quartz HID，单测可注入全链路可观测替身以覆盖每一段真实拖拽路径）。
protocol MenuBarPointerEventBackend: Sendable {
    func currentCursorLocation() -> CGPoint?
    func isAnyMouseButtonPressed() -> Bool
    func postMouseEvent(type: CGEventType, point: CGPoint, flags: CGEventFlags) -> Bool
    func warpCursor(to point: CGPoint) -> Bool
    func sleep(milliseconds: Int) async throws
}

/// Quartz 生产指针事件后端。
struct LiveQuartzPointerEventBackend: MenuBarPointerEventBackend {
    func currentCursorLocation() -> CGPoint? {
        CGEvent(source: nil)?.location
    }

    func isAnyMouseButtonPressed() -> Bool {
        CGEventSource.buttonState(.combinedSessionState, button: .left)
            || CGEventSource.buttonState(.combinedSessionState, button: .right)
            || CGEventSource.buttonState(.combinedSessionState, button: .center)
    }

    func postMouseEvent(type: CGEventType, point: CGPoint, flags: CGEventFlags) -> Bool {
        let primarySource = CGEventSource(stateID: .hidSystemState)
        let fallbackSource = primarySource ?? CGEventSource(stateID: .combinedSessionState)
        guard let source = fallbackSource,
              let event = CGEvent(
                  mouseEventSource: source,
                  mouseType: type,
                  mouseCursorPosition: point,
                  mouseButton: .left
              ) else {
            return false
        }
        if !flags.isEmpty {
            event.flags = flags
        }
        event.post(tap: .cghidEventTap)
        return true
    }

    func warpCursor(to point: CGPoint) -> Bool {
        guard CGWarpMouseCursorPosition(point) == .success else {
            return false
        }
        return postMouseEvent(type: .mouseMoved, point: point, flags: [])
    }

    func sleep(milliseconds: Int) async throws {
        guard milliseconds > 0 else {
            try Task.checkCancellation()
            return
        }
        try await Task.sleep(for: .milliseconds(milliseconds))
        try Task.checkCancellation()
    }
}

/// 底层菜单栏 `⌘ + 拖拽` 事件执行协议（生产使用 `LiveCGEventMenuBarDragDriver`，单测可注入可控替身）。
protocol MenuBarDragDriver: Sendable {
    func performCommandDrag(
        from source: CGPoint,
        to destination: CGPoint,
        preflightBeforeMouseDown: @escaping @Sendable () async -> Bool
    ) async -> MenuBarDragOutcome
}

/// 方案 B 生产事件驱动：
/// - 启动前检测用户是否已按下鼠标键；
/// - 移动到源图标并稳定后、即将按下 `leftMouseDown` 前一刻执行实时 `preflightBeforeMouseDown` 消除空窗；
/// - 全程响应 `Task` 取消与用户鼠标位移（包含插值后 45ms 等待和 `mouseUp` 后 45ms 等待两段末期路径）；
/// - 仅在 `leftMouseUp` 明确创建并发送成功后才视作释放完成；若释放失败诚实返回 `.failed`，绝不伪装成功。
struct LiveCGEventMenuBarDragDriver: MenuBarDragDriver {
    static let userInterruptDistanceThreshold: CGFloat = 14

    let backend: any MenuBarPointerEventBackend

    init(backend: any MenuBarPointerEventBackend = LiveQuartzPointerEventBackend()) {
        self.backend = backend
    }

    func performCommandDrag(
        from source: CGPoint,
        to destination: CGPoint,
        preflightBeforeMouseDown: @escaping @Sendable () async -> Bool
    ) async -> MenuBarDragOutcome {
        guard !Task.isCancelled else { return .cancelled }

        // 0. 用户已按着鼠标键（正在拖动窗口或框选）时绝不介入
        if backend.isAnyMouseButtonPressed() {
            return .interruptedByUser
        }

        let originalLocation = backend.currentCursorLocation()
        var isMouseDown = false
        var lastPostedPoint = source

        func hasUserMovedCursor(awayFrom expected: CGPoint) -> Bool {
            guard let current = backend.currentCursorLocation() else { return false }
            return hypot(current.x - expected.x, current.y - expected.y) > Self.userInterruptDistanceThreshold
        }

        /// 显式释放左键并验证事件确实发送成功；仅发送成功时才清除 `isMouseDown`。
        func releaseMouseStrictly(at preferredPoint: CGPoint) -> Bool {
            guard isMouseDown else { return true }
            if backend.postMouseEvent(type: .leftMouseUp, point: preferredPoint, flags: .maskCommand) {
                isMouseDown = false
                return true
            }
            // 兜底重试一次（不带修饰键）尽量避免左键卡死
            if backend.postMouseEvent(type: .leftMouseUp, point: preferredPoint, flags: []) {
                isMouseDown = false
                return true
            }
            return false
        }

        func abortAfterMouseDown(reason: MenuBarDragOutcome) -> MenuBarDragOutcome {
            let releasePoint = backend.currentCursorLocation() ?? lastPostedPoint
            let released = releaseMouseStrictly(at: releasePoint)
            return released ? reason : .mouseReleaseUnconfirmed
        }

        // 1. 移动到源图标中心
        guard backend.postMouseEvent(type: .mouseMoved, point: source, flags: []) else {
            return .failed
        }
        lastPostedPoint = source

        do {
            try await backend.sleep(milliseconds: 30)
        } catch {
            return .cancelled
        }

        if hasUserMovedCursor(awayFrom: lastPostedPoint) || backend.isAnyMouseButtonPressed() {
            return .interruptedByUser
        }

        // 2. 实际按下左键前一刻执行异步 preflight（先复核目标布局，再同步复核权限与顶层窗口），
        //    并在 await 返回后的最后同步边界再次复查取消、用户按键与指针位移，彻底消除异步空窗。
        let preflightOK = await preflightBeforeMouseDown()
        if Task.isCancelled {
            return .cancelled
        }
        if hasUserMovedCursor(awayFrom: lastPostedPoint) || backend.isAnyMouseButtonPressed() {
            return .interruptedByUser
        }
        guard preflightOK else {
            return .preflightFailed
        }

        guard backend.postMouseEvent(type: .leftMouseDown, point: source, flags: .maskCommand) else {
            return .failed
        }
        isMouseDown = true

        do {
            try await backend.sleep(milliseconds: 65)
        } catch {
            return abortAfterMouseDown(reason: .cancelled)
        }

        if hasUserMovedCursor(awayFrom: lastPostedPoint) {
            return abortAfterMouseDown(reason: .interruptedByUser)
        }

        // 3. 微移 2pt 激活系统菜单栏拖拽会话，再 8 步插值平滑拖至落点
        let nudgePoint = CGPoint(
            x: source.x + (destination.x >= source.x ? 2 : -2),
            y: source.y
        )
        guard backend.postMouseEvent(type: .leftMouseDragged, point: nudgePoint, flags: .maskCommand) else {
            return abortAfterMouseDown(reason: .failed)
        }
        lastPostedPoint = nudgePoint

        do {
            try await backend.sleep(milliseconds: 25)
        } catch {
            return abortAfterMouseDown(reason: .cancelled)
        }

        let stepCount = 8
        for step in 1...stepCount {
            if Task.isCancelled {
                return abortAfterMouseDown(reason: .cancelled)
            }
            if hasUserMovedCursor(awayFrom: lastPostedPoint) {
                return abortAfterMouseDown(reason: .interruptedByUser)
            }

            let progress = CGFloat(step) / CGFloat(stepCount)
            let intermediate = CGPoint(
                x: source.x + (destination.x - source.x) * progress,
                y: source.y + (destination.y - source.y) * progress
            )
            guard backend.postMouseEvent(type: .leftMouseDragged, point: intermediate, flags: .maskCommand) else {
                return abortAfterMouseDown(reason: .failed)
            }
            lastPostedPoint = intermediate

            do {
                try await backend.sleep(milliseconds: 18)
            } catch {
                return abortAfterMouseDown(reason: .cancelled)
            }
        }

        // 插值完成后的吸附等待：结束后必须再次复核取消与用户位移，绝不盲目在 destination 释放
        do {
            try await backend.sleep(milliseconds: 45)
        } catch {
            return abortAfterMouseDown(reason: .cancelled)
        }

        if hasUserMovedCursor(awayFrom: lastPostedPoint) {
            return abortAfterMouseDown(reason: .interruptedByUser)
        }

        // 4. 在目标点释放鼠标完成落位（释放未确认则立即回报 .mouseReleaseUnconfirmed 触发熔断）
        guard releaseMouseStrictly(at: destination) else {
            return .mouseReleaseUnconfirmed
        }
        lastPostedPoint = destination

        // 5. 释放后的稳定等待：若期间用户取消、移动鼠标或按下按键，绝不再 warp 抢回光标，并明确回报用户接管以停止余下批处理
        do {
            try await backend.sleep(milliseconds: 45)
        } catch {
            return .completedUserTookOver
        }

        if Task.isCancelled
            || backend.isAnyMouseButtonPressed()
            || hasUserMovedCursor(awayFrom: lastPostedPoint) {
            return .completedUserTookOver
        }

        if let originalLocation {
            _ = backend.warpCursor(to: originalLocation)
        }
        return .completed
    }
}

/// 方案 B 目标落点计算（强制受 `NSScreen.auxiliaryTopRightArea` 刘海右侧安全区约束）与拖拽前实时 `windowID` 命中复核。
struct MenuBarItemArranger: Sendable {
    let dragDriver: any MenuBarDragDriver

    init(dragDriver: any MenuBarDragDriver = LiveCGEventMenuBarDragDriver()) {
        self.dragDriver = dragDriver
    }

    /// 根据目标分区、分隔符坐标与刘海右侧安全区，计算安全拖放落点；
    /// 源图标或目标落点任一超出刘海右侧安全区、或分隔符不完整/乱序，立即返回 `nil` 拒绝盲拖。
    static func targetDropPoint(
        for targetSection: MenuBarSection,
        itemFrame: CGRect,
        separatorFrames: MenuBarSeparatorFrames,
        isAlwaysHiddenEnabled: Bool = true,
        safeLayout: MenuBarSafeLayout
    ) -> CGPoint? {
        guard separatorFrames.isCompleteAndValid(
            isAlwaysHiddenEnabled: isAlwaysHiddenEnabled,
            primaryMenuBarBounds: safeLayout.primaryMenuBarBounds
        ),
        let hiddenFrame = separatorFrames.hiddenSeparatorFrame else {
            return nil
        }

        // 源图标必须严格处于刘海右侧安全可见区，否则可能被刘海或左侧应用菜单遮挡
        let sourceCenter = CGPoint(x: itemFrame.midX, y: itemFrame.midY)
        guard safeLayout.containsSafePoint(sourceCenter, horizontalInset: 2) else {
            return nil
        }

        let targetY = min(
            max(hiddenFrame.midY, safeLayout.primaryMenuBarBounds.minY + 4),
            safeLayout.primaryMenuBarBounds.maxY - 4
        )
        let targetX: CGFloat

        switch targetSection {
        case .visible:
            if let toggleFrame = separatorFrames.toggleFrame,
               toggleFrame.minX > hiddenFrame.maxX,
               (toggleFrame.minX - hiddenFrame.maxX) < 20 {
                targetX = (hiddenFrame.maxX + toggleFrame.minX) * 0.5
            } else {
                targetX = hiddenFrame.maxX + 10
            }

        case .hidden:
            let nearHiddenLeft = hiddenFrame.minX - 10
            if let alwaysFrame = separatorFrames.alwaysHiddenSeparatorFrame,
               alwaysFrame.maxX < hiddenFrame.minX,
               (hiddenFrame.minX - alwaysFrame.maxX) < 20 {
                targetX = (alwaysFrame.maxX + hiddenFrame.minX) * 0.5
            } else {
                targetX = nearHiddenLeft
            }

        case .alwaysHidden:
            guard isAlwaysHiddenEnabled,
                  let alwaysFrame = separatorFrames.alwaysHiddenSeparatorFrame else {
                return nil
            }
            targetX = alwaysFrame.minX - 10
        }

        let candidate = CGPoint(x: targetX, y: targetY)
        // 目标落点同样必须严格处于刘海右侧安全可见区，绝不向刘海或屏外盲拖
        guard safeLayout.containsSafePoint(candidate, horizontalInset: 4) else {
            return nil
        }
        return candidate
    }

    /// 拖拽前强制核验：确认 `sourcePoint` 处最顶层可见状态栏窗口精确归属 `expectedWindowID`。
    static func verifySourceHitWindow(
        at sourcePoint: CGPoint,
        expectedWindowID: CGWindowID,
        using provider: any MenuBarWindowListProvider
    ) -> Bool {
        guard let topmostID = provider.topmostOnScreenStatusWindowID(at: sourcePoint) else {
            return false
        }
        return topmostID == expectedWindowID
    }

    /// 执行单次受安全区、分隔符完整性、实时授权与按下前顶层 `windowID` 及目标布局复核守卫的图标移动。
    func moveItem(
        windowID: CGWindowID,
        itemFrame: CGRect,
        to targetSection: MenuBarSection,
        separatorFrames: MenuBarSeparatorFrames,
        isAlwaysHiddenEnabled: Bool,
        safeLayout: MenuBarSafeLayout,
        windowListProvider: any MenuBarWindowListProvider,
        authorizationCheck: @escaping @Sendable () -> Bool = { true },
        destinationLayoutCheck: @escaping @Sendable (CGPoint) async -> Bool = { _ in true }
    ) async -> MenuBarMoveOutcome {
        guard !Task.isCancelled else { return .cancelledByUser }

        guard separatorFrames.isCompleteAndValid(
            isAlwaysHiddenEnabled: isAlwaysHiddenEnabled,
            primaryMenuBarBounds: safeLayout.primaryMenuBarBounds
        ) else {
            return .separatorUnavailable
        }

        guard let dropPoint = Self.targetDropPoint(
            for: targetSection,
            itemFrame: itemFrame,
            separatorFrames: separatorFrames,
            isAlwaysHiddenEnabled: isAlwaysHiddenEnabled,
            safeLayout: safeLayout
        ) else {
            return .insufficientSafeSpace
        }

        let sourcePoint = CGPoint(x: itemFrame.midX, y: itemFrame.midY)
        guard authorizationCheck(),
              Self.verifySourceHitWindow(
                  at: sourcePoint,
                  expectedWindowID: windowID,
                  using: windowListProvider
              ) else {
            return .sourceWindowMismatch
        }

        let dragOutcome = await dragDriver.performCommandDrag(
            from: sourcePoint,
            to: dropPoint,
            preflightBeforeMouseDown: {
                // 先完成异步目标布局复核，再在无挂起点的最后同步复核取消、权限与源窗口顶层命中
                guard await destinationLayoutCheck(dropPoint) else {
                    return false
                }
                guard !Task.isCancelled else {
                    return false
                }
                return authorizationCheck()
                    && Self.verifySourceHitWindow(
                        at: sourcePoint,
                        expectedWindowID: windowID,
                        using: windowListProvider
                    )
            }
        )
        switch dragOutcome {
        case .completed:
            return .moved
        case .completedUserTookOver:
            return .movedUserTookOver
        case .cancelled, .interruptedByUser:
            return .cancelledByUser
        case .preflightFailed:
            return .sourceWindowMismatch
        case .mouseReleaseUnconfirmed:
            return .mouseReleaseUnconfirmed
        case .failed:
            return .eventCreationFailed
        }
    }
}
