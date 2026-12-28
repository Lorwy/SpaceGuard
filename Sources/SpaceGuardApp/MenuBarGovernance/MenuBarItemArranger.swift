import AppKit
import CoreGraphics
import Foundation

/// 底层菜单栏 `⌘ + 拖拽` 事件执行协议（生产使用 `CGEvent`，单测注入可控替身）。
protocol MenuBarDragDriver: Sendable {
    func performCommandDrag(from source: CGPoint, to destination: CGPoint) async -> Bool
}

/// 方案 B 生产事件驱动：通过平滑插值的 `⌘ + 拖拽` 移动菜单栏图标，并在完成后将光标精准还原。
struct LiveCGEventMenuBarDragDriver: MenuBarDragDriver {
    func performCommandDrag(from source: CGPoint, to destination: CGPoint) async -> Bool {
        let originalLocation = CGEvent(source: nil)?.location
        guard let eventSource = CGEventSource(stateID: .hidSystemState) else {
            return false
        }

        // 1. 移动到源图标中心
        guard let moveToSource = CGEvent(
            mouseEventSource: eventSource,
            mouseType: .mouseMoved,
            mouseCursorPosition: source,
            mouseButton: .left
        ) else {
            return false
        }
        moveToSource.post(tap: .cghidEventTap)
        try? await Task.sleep(for: .milliseconds(30))

        // 2. 按住 Command + 左键按下进入系统菜单栏重排模式
        guard let mouseDown = CGEvent(
            mouseEventSource: eventSource,
            mouseType: .leftMouseDown,
            mouseCursorPosition: source,
            mouseButton: .left
        ) else {
            restoreCursor(to: originalLocation, eventSource: eventSource)
            return false
        }
        mouseDown.flags = .maskCommand
        mouseDown.post(tap: .cghidEventTap)
        try? await Task.sleep(for: .milliseconds(65))

        // 3. 先微移 2pt 触发 macOS 菜单栏图标重排态，再分步插值平滑拖动到目标落点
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
        }
        try? await Task.sleep(for: .milliseconds(25))

        let stepCount = 8
        for step in 1...stepCount {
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
            }
            try? await Task.sleep(for: .milliseconds(18))
        }

        try? await Task.sleep(for: .milliseconds(45))

        // 4. 在目标点释放鼠标完成落位
        if let mouseUp = CGEvent(
            mouseEventSource: eventSource,
            mouseType: .leftMouseUp,
            mouseCursorPosition: destination,
            mouseButton: .left
        ) {
            mouseUp.flags = .maskCommand
            mouseUp.post(tap: .cghidEventTap)
        }

        try? await Task.sleep(for: .milliseconds(50))

        // 5. 将鼠标光标恢复至用户操作前位置，尽量减少打扰
        restoreCursor(to: originalLocation, eventSource: eventSource)
        return true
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

/// 方案 B 目标落点计算、拖拽前 `windowID` 命中复核与事件调度器。
struct MenuBarItemArranger: Sendable {
    let dragDriver: any MenuBarDragDriver

    init(dragDriver: any MenuBarDragDriver = LiveCGEventMenuBarDragDriver()) {
        self.dragDriver = dragDriver
    }

    /// 根据目标分区与分隔符坐标，计算安全的目标拖放坐标（Quartz 坐标系）。
    static func targetDropPoint(
        for targetSection: MenuBarSection,
        itemFrame: CGRect,
        separatorFrames: MenuBarSeparatorFrames,
        menuBarBounds: CGRect
    ) -> CGPoint? {
        guard let hiddenFrame = separatorFrames.hiddenSeparatorFrame else {
            return nil
        }

        let targetY = min(max(hiddenFrame.midY, menuBarBounds.minY + 4), menuBarBounds.maxY - 4)
        let targetX: CGFloat

        switch targetSection {
        case .visible:
            // 紧贴折叠分隔符右侧落位，确保始终处于刘海右侧可见区
            if let toggleFrame = separatorFrames.toggleFrame,
               toggleFrame.minX > hiddenFrame.maxX,
               (toggleFrame.minX - hiddenFrame.maxX) < 20 {
                targetX = (hiddenFrame.maxX + toggleFrame.minX) * 0.5
            } else {
                targetX = hiddenFrame.maxX + 10
            }

        case .hidden:
            // 紧贴折叠分隔符左边缘落位，避免当折叠区图标较多时取两分隔符中点一头扎进刘海或屏外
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

        // 确保落点在屏幕可见菜单栏横坐标范围内（避免拖到屏外导致无效）
        let clampedX = min(max(targetX, menuBarBounds.minX + 6), menuBarBounds.maxX - 6)
        guard abs(clampedX - targetX) <= 24 || targetSection == .alwaysHidden else {
            return nil
        }
        guard itemFrame.midX >= menuBarBounds.minX + 1, itemFrame.midX <= menuBarBounds.maxX - 1 else {
            return nil
        }

        return CGPoint(x: clampedX, y: targetY)
    }

    /// 拖拽前强制核验：确认 `sourcePoint` 处最顶层可见状态栏窗口精确归属 `expectedWindowID`，
    /// 彻底避免展开尚未稳定或被相邻图标遮挡时误抓隔壁应用。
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

    /// 执行单次图标移动（含拖拽前 `windowID` 顶层命中复核）。
    func moveItem(
        windowID: CGWindowID,
        itemFrame: CGRect,
        to targetSection: MenuBarSection,
        separatorFrames: MenuBarSeparatorFrames,
        menuBarBounds: CGRect,
        windowListProvider: any MenuBarWindowListProvider
    ) async -> MenuBarMoveOutcome {
        guard let dropPoint = Self.targetDropPoint(
            for: targetSection,
            itemFrame: itemFrame,
            separatorFrames: separatorFrames,
            menuBarBounds: menuBarBounds
        ) else {
            return .targetOutOfVisibleBounds
        }

        let sourcePoint = CGPoint(x: itemFrame.midX, y: itemFrame.midY)
        guard Self.verifySourceHitWindow(
            at: sourcePoint,
            expectedWindowID: windowID,
            using: windowListProvider
        ) else {
            return .sourceWindowMismatch
        }

        let posted = await dragDriver.performCommandDrag(from: sourcePoint, to: dropPoint)
        return posted ? .moved : .eventCreationFailed
    }
}
