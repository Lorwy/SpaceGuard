import AppKit
import CoreGraphics
import Foundation

/// 底层 `⌘ + 拖拽` 驱动执行结果。
enum MenuBarDragOutcome: Sendable, Equatable {
    case completed
    case cancelled
    case interruptedByUser
    case failed
}

/// 底层菜单栏 `⌘ + 拖拽` 事件执行协议（生产使用 `CGEvent`，单测注入可控替身）。
protocol MenuBarDragDriver: Sendable {
    func performCommandDrag(from source: CGPoint, to destination: CGPoint) async -> MenuBarDragOutcome
}

/// 方案 B 生产事件驱动：
/// - 全程响应 `Task` 取消（绝不吞掉取消信号）；
/// - 每一步检测用户是否正在操作鼠标（偏离预期坐标 > 14pt 即刻释放 `leftMouseUp` 中止，绝不抢鼠标）；
/// - 任何中止路径均保证释放按下的左键，避免系统残留拖拽态。
struct LiveCGEventMenuBarDragDriver: MenuBarDragDriver {
    private static let userInterruptDistanceThreshold: CGFloat = 14

    func performCommandDrag(from source: CGPoint, to destination: CGPoint) async -> MenuBarDragOutcome {
        guard !Task.isCancelled else { return .cancelled }

        let originalLocation = CGEvent(source: nil)?.location
        guard let eventSource = CGEventSource(stateID: .hidSystemState) else {
            return .failed
        }

        var isMouseDown = false
        var lastPostedPoint = source

        func releaseMouseIfNeeded(at point: CGPoint) {
            guard isMouseDown else { return }
            isMouseDown = false
            if let mouseUp = CGEvent(
                mouseEventSource: eventSource,
                mouseType: .leftMouseUp,
                mouseCursorPosition: point,
                mouseButton: .left
            ) {
                mouseUp.flags = .maskCommand
                mouseUp.post(tap: .cghidEventTap)
            }
        }

        func hasUserMovedCursor(awayFrom expected: CGPoint) -> Bool {
            guard let current = CGEvent(source: nil)?.location else { return false }
            let dx = current.x - expected.x
            let dy = current.y - expected.y
            return hypot(dx, dy) > Self.userInterruptDistanceThreshold
        }

        // 1. 移动到源图标中心
        guard let moveToSource = CGEvent(
            mouseEventSource: eventSource,
            mouseType: .mouseMoved,
            mouseCursorPosition: source,
            mouseButton: .left
        ) else {
            return .failed
        }
        moveToSource.post(tap: .cghidEventTap)
        lastPostedPoint = source

        do {
            try await Task.sleep(for: .milliseconds(30))
            try Task.checkCancellation()
        } catch {
            return .cancelled
        }

        if hasUserMovedCursor(awayFrom: lastPostedPoint) {
            return .interruptedByUser
        }

        // 2. 按住 Command + 左键按下进入系统菜单栏重排模式
        guard let mouseDown = CGEvent(
            mouseEventSource: eventSource,
            mouseType: .leftMouseDown,
            mouseCursorPosition: source,
            mouseButton: .left
        ) else {
            restoreCursor(to: originalLocation, eventSource: eventSource)
            return .failed
        }
        mouseDown.flags = .maskCommand
        mouseDown.post(tap: .cghidEventTap)
        isMouseDown = true

        do {
            try await Task.sleep(for: .milliseconds(65))
            try Task.checkCancellation()
        } catch {
            releaseMouseIfNeeded(at: lastPostedPoint)
            return .cancelled
        }

        if hasUserMovedCursor(awayFrom: lastPostedPoint) {
            let current = CGEvent(source: nil)?.location ?? lastPostedPoint
            releaseMouseIfNeeded(at: current)
            return .interruptedByUser
        }

        // 3. 微移 2pt 激活系统菜单栏拖拽会话，再 8 步插值平滑拖至落点
        let nudgePoint = CGPoint(
            x: source.x + (destination.x >= source.x ? 2 : -2),
            y: source.y
        )
        if let nudgeEvent = CGEvent(
            mouseEventSource: eventSource,
            mouseType: .leftMouseDragged,
            mouseCursorPosition: nudgePoint,
            mouseButton: .left
        ) {
            nudgeEvent.flags = .maskCommand
            nudgeEvent.post(tap: .cghidEventTap)
            lastPostedPoint = nudgePoint
        }

        do {
            try await Task.sleep(for: .milliseconds(25))
            try Task.checkCancellation()
        } catch {
            releaseMouseIfNeeded(at: lastPostedPoint)
            return .cancelled
        }

        let stepCount = 8
        for step in 1...stepCount {
            if Task.isCancelled {
                releaseMouseIfNeeded(at: lastPostedPoint)
                return .cancelled
            }
            if hasUserMovedCursor(awayFrom: lastPostedPoint) {
                let current = CGEvent(source: nil)?.location ?? lastPostedPoint
                releaseMouseIfNeeded(at: current)
                return .interruptedByUser
            }

            let progress = CGFloat(step) / CGFloat(stepCount)
            let intermediate = CGPoint(
                x: source.x + (destination.x - source.x) * progress,
                y: source.y + (destination.y - source.y) * progress
            )
            if let dragEvent = CGEvent(
                mouseEventSource: eventSource,
                mouseType: .leftMouseDragged,
                mouseCursorPosition: intermediate,
                mouseButton: .left
            ) {
                dragEvent.flags = .maskCommand
                dragEvent.post(tap: .cghidEventTap)
                lastPostedPoint = intermediate
            }

            do {
                try await Task.sleep(for: .milliseconds(18))
                try Task.checkCancellation()
            } catch {
                releaseMouseIfNeeded(at: lastPostedPoint)
                return .cancelled
            }
        }

        do {
            try await Task.sleep(for: .milliseconds(45))
            try Task.checkCancellation()
        } catch {
            releaseMouseIfNeeded(at: lastPostedPoint)
            return .cancelled
        }

        // 4. 在目标点释放鼠标完成落位
        releaseMouseIfNeeded(at: destination)

        do {
            try await Task.sleep(for: .milliseconds(45))
            try Task.checkCancellation()
        } catch {
            return .cancelled
        }

        // 5. 仅在正常完成且用户未接管鼠标时，才把光标平滑还原到原位
        restoreCursor(to: originalLocation, eventSource: eventSource)
        return .completed
    }

    private func restoreCursor(to location: CGPoint?, eventSource: CGEventSource) {
        guard let location else { return }
        CGWarpMouseCursorPosition(location)
        if let restoreMove = CGEvent(
            mouseEventSource: eventSource,
            mouseType: .mouseMoved,
            mouseCursorPosition: location,
            mouseButton: .left
        ) {
            restoreMove.post(tap: .cghidEventTap)
        }
    }
}

/// 方案 B 目标落点计算（强制受 `NSScreen.auxiliaryTopRightArea` 刘海右侧安全区约束）与拖拽前 `windowID` 命中复核。
struct MenuBarItemArranger: Sendable {
    let dragDriver: any MenuBarDragDriver

    init(dragDriver: any MenuBarDragDriver = LiveCGEventMenuBarDragDriver()) {
        self.dragDriver = dragDriver
    }

    /// 根据目标分区、分隔符坐标与刘海右侧安全区，计算安全拖放落点；
    /// 源图标或目标落点任一超出刘海右侧安全区，立即返回 `nil` 拒绝盲拖。
    static func targetDropPoint(
        for targetSection: MenuBarSection,
        itemFrame: CGRect,
        separatorFrames: MenuBarSeparatorFrames,
        safeLayout: MenuBarSafeLayout
    ) -> CGPoint? {
        guard separatorFrames.isSeparatorOrderValid,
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
            guard let alwaysFrame = separatorFrames.alwaysHiddenSeparatorFrame else {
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

    /// 执行单次受安全区与窗口 ID 双重守卫的图标移动。
    func moveItem(
        windowID: CGWindowID,
        itemFrame: CGRect,
        to targetSection: MenuBarSection,
        separatorFrames: MenuBarSeparatorFrames,
        safeLayout: MenuBarSafeLayout,
        windowListProvider: any MenuBarWindowListProvider
    ) async -> MenuBarMoveOutcome {
        guard !Task.isCancelled else { return .cancelledByUser }

        guard separatorFrames.isSeparatorOrderValid,
              separatorFrames.hiddenSeparatorFrame != nil,
              (targetSection != .alwaysHidden || separatorFrames.alwaysHiddenSeparatorFrame != nil) else {
            return .separatorUnavailable
        }

        guard let dropPoint = Self.targetDropPoint(
            for: targetSection,
            itemFrame: itemFrame,
            separatorFrames: separatorFrames,
            safeLayout: safeLayout
        ) else {
            return .insufficientSafeSpace
        }

        let sourcePoint = CGPoint(x: itemFrame.midX, y: itemFrame.midY)
        guard Self.verifySourceHitWindow(
            at: sourcePoint,
            expectedWindowID: windowID,
            using: windowListProvider
        ) else {
            return .sourceWindowMismatch
        }

        let dragOutcome = await dragDriver.performCommandDrag(from: sourcePoint, to: dropPoint)
        switch dragOutcome {
        case .completed:
            return .moved
        case .cancelled, .interruptedByUser:
            return .cancelledByUser
        case .failed:
            return .eventCreationFailed
        }
    }
}
