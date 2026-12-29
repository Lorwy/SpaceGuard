import AppKit
import CoreGraphics
import Foundation

/// 治理箭头按钮的三种可视展示态。
enum MenuBarToggleVisualState: Sendable, Equatable {
    /// 已收起（折叠区与彻底隐藏区均收起）。
    case collapsed
    /// 已展开折叠区（彻底隐藏区仍保持隐藏）。
    case hiddenExpanded
    /// 临时全部显露（折叠区与彻底隐藏区均可见，便于整理或找回彻底隐藏图标）。
    case allRevealed
}

/// 分隔符控制项的回调委托事件。
@MainActor
protocol MenuBarStatusItemsDelegate: AnyObject {
    func statusItemsDidClickToggle(optionPressed: Bool)
    func statusItemsDidRequestRevealAllToggle()
    func statusItemsDidRequestReconcileAll()
    func statusItemsDidRequestOpenGovernanceWindow()
    func statusItemsDidRequestDisableGovernance()
    func statusItemsContextMenuLocalization() -> LocalizationController
    func statusItemsCurrentVisualState() -> MenuBarToggleVisualState
    func statusItemsIsAlwaysHiddenEnabled() -> Bool
    func statusItemsCanAutoReconcile() -> Bool
}

/// 底层状态栏驱动抽象（生产操作真实 `NSStatusBar.system`，单测注入无副作用内存驱动）。
@MainActor
protocol MenuBarStatusItemDriver: AnyObject {
    var delegate: (any MenuBarStatusItemsDelegate)? { get set }
    var isInstalled: Bool { get }

    func install(alwaysHiddenEnabled: Bool, visualState: MenuBarToggleVisualState)
    func uninstall()
    func updateLayout(alwaysHiddenEnabled: Bool, visualState: MenuBarToggleVisualState)
    func currentSeparatorFrames() -> MenuBarSeparatorFrames
}

/// 方案 A 生产实现：管理紧挨着 SpaceGuard 哨兵左侧的「展开箭头 + 折叠分隔符 + 彻底隐藏分隔符」。
///
/// 展开态三个控制项拥有互不相同的固定宽度（箭头 `22pt`、折叠分隔符 `14pt`、彻底隐藏分隔符 `20pt`），
/// 收起态撑宽分隔符则通过 `width >= 500` 与主屏 `maxX` 顺序精确识别，彻底避免多屏下按同宽猜测导致的误判。
@MainActor
final class LiveNSStatusBarDriver: NSObject, MenuBarStatusItemDriver {
    /// 收起时分隔符宽度：足以将左侧图标平滑推出任意超宽或高分屏幕可视区。
    static let collapsedSpacerLength: CGFloat = 10_000
    /// 展开箭头宽度（紧凑贴合哨兵）。
    static let toggleButtonLength: CGFloat = 22
    /// 展开态折叠分隔符宽度（与彻底隐藏分隔符保持明显区分）。
    static let expandedHiddenSeparatorLength: CGFloat = 14
    /// 全部显露态彻底隐藏分隔符宽度。
    static let expandedAlwaysHiddenSeparatorLength: CGFloat = 20

    private static let toggleAutosaveName = "com.lorwy.spaceguard.menubar.toggle.v1"
    private static let hiddenSeparatorAutosaveName = "com.lorwy.spaceguard.menubar.hiddenSeparator.v1"
    private static let alwaysHiddenSeparatorAutosaveName = "com.lorwy.spaceguard.menubar.alwaysHiddenSeparator.v1"

    weak var delegate: (any MenuBarStatusItemsDelegate)?

    private var toggleItem: NSStatusItem?
    private var hiddenSeparatorItem: NSStatusItem?
    private var alwaysHiddenSeparatorItem: NSStatusItem?
    private var lastVisualState: MenuBarToggleVisualState = .collapsed

    var isInstalled: Bool {
        toggleItem != nil && hiddenSeparatorItem != nil
    }

    func install(alwaysHiddenEnabled: Bool, visualState: MenuBarToggleVisualState) {
        if toggleItem == nil {
            let item = NSStatusBar.system.statusItem(withLength: Self.toggleButtonLength)
            item.autosaveName = Self.toggleAutosaveName
            item.behavior = [.removalAllowed]
            if let button = item.button {
                button.target = self
                button.action = #selector(handleToggleButtonAction(_:))
                button.sendAction(on: [.leftMouseUp, .rightMouseUp])
                button.imagePosition = .imageOnly
            }
            toggleItem = item
        }

        if hiddenSeparatorItem == nil {
            let item = NSStatusBar.system.statusItem(withLength: Self.expandedHiddenSeparatorLength)
            item.autosaveName = Self.hiddenSeparatorAutosaveName
            item.behavior = []
            if let button = item.button {
                button.imagePosition = .imageOnly
                button.appearsDisabled = false
            }
            hiddenSeparatorItem = item
        }

        ensureAlwaysHiddenItem(enabled: alwaysHiddenEnabled)
        updateLayout(alwaysHiddenEnabled: alwaysHiddenEnabled, visualState: visualState)
    }

    func uninstall() {
        if let alwaysHiddenSeparatorItem {
            NSStatusBar.system.removeStatusItem(alwaysHiddenSeparatorItem)
            self.alwaysHiddenSeparatorItem = nil
        }
        if let hiddenSeparatorItem {
            NSStatusBar.system.removeStatusItem(hiddenSeparatorItem)
            self.hiddenSeparatorItem = nil
        }
        if let toggleItem {
            NSStatusBar.system.removeStatusItem(toggleItem)
            self.toggleItem = nil
        }
    }

    func updateLayout(alwaysHiddenEnabled: Bool, visualState: MenuBarToggleVisualState) {
        guard isInstalled else { return }
        lastVisualState = visualState
        ensureAlwaysHiddenItem(enabled: alwaysHiddenEnabled)

        let localization = delegate?.statusItemsContextMenuLocalization()

        // 1. 更新展开/收起箭头外观与提示
        if let button = toggleItem?.button {
            let symbolName: String
            let tooltipKey: String
            switch visualState {
            case .collapsed:
                symbolName = "chevron.left"
                tooltipKey = "menubar_gov.toggle.tooltip_collapsed"
            case .hiddenExpanded:
                symbolName = "chevron.right"
                tooltipKey = "menubar_gov.toggle.tooltip_expanded"
            case .allRevealed:
                symbolName = "chevron.right.2"
                tooltipKey = "menubar_gov.toggle.tooltip_all_revealed"
            }
            let config = NSImage.SymbolConfiguration(pointSize: 11.5, weight: .semibold)
            let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
                .withSymbolConfiguration(config)
            image?.isTemplate = (visualState != .allRevealed)
            button.image = image
            button.contentTintColor = (visualState == .allRevealed) ? NSColor.systemTeal : nil
            button.toolTip = localization?.text(tooltipKey)
        }

        // 2. 更新折叠分隔符长度与视觉
        if let hiddenItem = hiddenSeparatorItem {
            let isHiddenVisible = (visualState == .hiddenExpanded || visualState == .allRevealed)
            hiddenItem.length = isHiddenVisible ? Self.expandedHiddenSeparatorLength : Self.collapsedSpacerLength
            if let button = hiddenItem.button {
                if isHiddenVisible {
                    button.image = Self.makeSubtleDividerImage(doubleLine: false)
                    button.toolTip = localization?.text("menubar_gov.separator.hidden_tooltip")
                    button.isEnabled = true
                } else {
                    button.image = nil
                    button.toolTip = nil
                    button.isEnabled = false
                }
            }
        }

        // 3. 更新彻底隐藏分隔符长度与视觉
        if let alwaysItem = alwaysHiddenSeparatorItem {
            let isAlwaysVisible = (visualState == .allRevealed)
            alwaysItem.length = isAlwaysVisible ? Self.expandedAlwaysHiddenSeparatorLength : Self.collapsedSpacerLength
            if let button = alwaysItem.button {
                if isAlwaysVisible {
                    let config = NSImage.SymbolConfiguration(pointSize: 10.5, weight: .medium)
                    let image = NSImage(systemSymbolName: "eye.slash", accessibilityDescription: nil)?
                        .withSymbolConfiguration(config)
                    image?.isTemplate = true
                    button.image = image
                    button.toolTip = localization?.text("menubar_gov.separator.always_hidden_tooltip")
                    button.isEnabled = true
                } else {
                    button.image = nil
                    button.toolTip = nil
                    button.isEnabled = false
                }
            }
        }
    }

    func currentSeparatorFrames() -> MenuBarSeparatorFrames {
        let primaryLayout = MenuBarSafeLayout.currentPrimary()
        let primaryBounds = primaryLayout.primaryMenuBarBounds
        let primaryHeight = Self.primaryScreenHeight()

        let rawToggle = Self.windowMeta(for: toggleItem, primaryScreenHeight: primaryHeight)
        let rawHidden = Self.windowMeta(for: hiddenSeparatorItem, primaryScreenHeight: primaryHeight)
        let rawAlways = Self.windowMeta(for: alwaysHiddenSeparatorItem, primaryScreenHeight: primaryHeight)

        let isHiddenCollapsed = (lastVisualState == .collapsed)
        let isAlwaysCollapsed = (alwaysHiddenSeparatorItem != nil && lastVisualState != .allRevealed)

        func belongsToPrimaryCompact(_ meta: (id: CGWindowID, quartzFrame: CGRect)?) -> Bool {
            guard let meta else { return true }
            return abs(meta.quartzFrame.minY - primaryBounds.minY) <= 4
                && meta.quartzFrame.minX >= primaryBounds.minX - 1
                && meta.quartzFrame.maxX <= primaryBounds.maxX + 1
        }

        func belongsToPrimarySpacer(_ meta: (id: CGWindowID, quartzFrame: CGRect)?, expectRightEdgeOnPrimary: Bool) -> Bool {
            guard let meta else { return true }
            guard abs(meta.quartzFrame.minY - primaryBounds.minY) <= 4 else { return false }
            if expectRightEdgeOnPrimary {
                return meta.quartzFrame.maxX >= primaryBounds.minX - 1
                    && meta.quartzFrame.maxX <= primaryBounds.maxX + 1
            }
            return meta.quartzFrame.maxX <= primaryBounds.maxX + 1
        }

        let toggleOnPrimary = belongsToPrimaryCompact(rawToggle)
        let hiddenOnPrimary = isHiddenCollapsed
            ? belongsToPrimarySpacer(rawHidden, expectRightEdgeOnPrimary: true)
            : belongsToPrimaryCompact(rawHidden)
        let alwaysOnPrimary = isAlwaysCollapsed
            ? belongsToPrimarySpacer(rawAlways, expectRightEdgeOnPrimary: !isHiddenCollapsed)
            : belongsToPrimaryCompact(rawAlways)

        if toggleOnPrimary && hiddenOnPrimary && alwaysOnPrimary {
            return MenuBarSeparatorFrames(
                toggleWindowID: rawToggle?.id,
                toggleFrame: rawToggle?.quartzFrame,
                hiddenSeparatorWindowID: rawHidden?.id,
                hiddenSeparatorFrame: rawHidden?.quartzFrame,
                alwaysHiddenSeparatorWindowID: rawAlways?.id,
                alwaysHiddenSeparatorFrame: rawAlways?.quartzFrame
            )
        }

        // 多屏严格主屏定位：只接受落在主屏坐标边界内的自身状态项；
        // 任何存在候选歧义（同宽多个候选无法唯一判定）的情况宁可返回 nil 拒绝盲拖，绝不 .first 猜测。
        let primaryOwnWindows = Self.primaryScreenOwnStatusWindows(primaryBounds: primaryBounds)
        let compactOnPrimary = primaryOwnWindows.filter { candidate in
            candidate.quartzFrame.width < 500
                && candidate.isOnScreen
                && candidate.quartzFrame.minX >= primaryBounds.minX - 1
                && candidate.quartzFrame.maxX <= primaryBounds.maxX + 1
        }
        let spacersOnPrimary = primaryOwnWindows
            .filter { $0.quartzFrame.width >= 500 && !$0.isOnScreen }
            .sorted { $0.quartzFrame.maxX > $1.quartzFrame.maxX }

        var usedIDs = Set<CGWindowID>()

        func resolveUniqueCompact(
            raw: (id: CGWindowID, quartzFrame: CGRect)?,
            alreadyOnPrimary: Bool
        ) -> (id: CGWindowID, quartzFrame: CGRect)? {
            guard let raw else { return nil }
            if alreadyOnPrimary {
                usedIDs.insert(raw.id)
                return raw
            }
            let exactMatches = compactOnPrimary.filter { candidate in
                !usedIDs.contains(candidate.id)
                    && abs(candidate.quartzFrame.width - raw.quartzFrame.width) <= 1.5
            }
            // 仅当主屏同宽候选唯一时才采信，存在歧义直接返回 nil
            guard exactMatches.count == 1, let only = exactMatches.first else {
                return nil
            }
            usedIDs.insert(only.id)
            return (only.id, only.quartzFrame)
        }

        let resolvedToggle = resolveUniqueCompact(raw: rawToggle, alreadyOnPrimary: toggleOnPrimary)

        let resolvedHidden: (id: CGWindowID, quartzFrame: CGRect)?
        if let rawHidden, hiddenOnPrimary {
            usedIDs.insert(rawHidden.id)
            resolvedHidden = rawHidden
        } else if isHiddenCollapsed {
            // 主屏折叠分隔符的 maxX 必须落在主屏横坐标范围内且紧贴箭头左侧
            let matches = spacersOnPrimary.filter { candidate in
                guard !usedIDs.contains(candidate.id) else { return false }
                let inPrimaryX = candidate.quartzFrame.maxX >= primaryBounds.minX - 1
                    && candidate.quartzFrame.maxX <= primaryBounds.maxX + 1
                if let toggle = resolvedToggle {
                    return inPrimaryX && abs(candidate.quartzFrame.maxX - toggle.quartzFrame.minX) <= 4
                }
                return inPrimaryX
            }
            if matches.count == 1, let only = matches.first {
                usedIDs.insert(only.id)
                resolvedHidden = (only.id, only.quartzFrame)
            } else {
                resolvedHidden = nil
            }
        } else {
            resolvedHidden = resolveUniqueCompact(raw: rawHidden, alreadyOnPrimary: false)
        }

        let resolvedAlways: (id: CGWindowID, quartzFrame: CGRect)?
        if alwaysHiddenSeparatorItem == nil {
            resolvedAlways = nil
        } else if let rawAlways, alwaysOnPrimary {
            usedIDs.insert(rawAlways.id)
            resolvedAlways = rawAlways
        } else if isAlwaysCollapsed {
            let matches = spacersOnPrimary.filter { candidate in
                guard !usedIDs.contains(candidate.id) else { return false }
                if let hidden = resolvedHidden {
                    return candidate.quartzFrame.maxX <= hidden.quartzFrame.minX + 1
                }
                return candidate.quartzFrame.maxX <= primaryBounds.maxX + 1
            }
            if matches.count == 1, let only = matches.first {
                usedIDs.insert(only.id)
                resolvedAlways = (only.id, only.quartzFrame)
            } else {
                resolvedAlways = nil
            }
        } else {
            resolvedAlways = resolveUniqueCompact(raw: rawAlways, alreadyOnPrimary: false)
        }

        return MenuBarSeparatorFrames(
            toggleWindowID: resolvedToggle?.id,
            toggleFrame: resolvedToggle?.quartzFrame,
            hiddenSeparatorWindowID: resolvedHidden?.id,
            hiddenSeparatorFrame: resolvedHidden?.quartzFrame,
            alwaysHiddenSeparatorWindowID: resolvedAlways?.id,
            alwaysHiddenSeparatorFrame: resolvedAlways?.quartzFrame
        )
    }

    private func ensureAlwaysHiddenItem(enabled: Bool) {
        if enabled {
            if alwaysHiddenSeparatorItem == nil {
                let item = NSStatusBar.system.statusItem(withLength: Self.expandedAlwaysHiddenSeparatorLength)
                item.autosaveName = Self.alwaysHiddenSeparatorAutosaveName
                item.behavior = []
                if let button = item.button {
                    button.imagePosition = .imageOnly
                }
                alwaysHiddenSeparatorItem = item
            }
        } else if let existing = alwaysHiddenSeparatorItem {
            NSStatusBar.system.removeStatusItem(existing)
            alwaysHiddenSeparatorItem = nil
        }
    }

    @objc
    private func handleToggleButtonAction(_ sender: NSStatusBarButton) {
        let event = NSApp.currentEvent
        let isRightClick = event?.type == .rightMouseUp
            || (event?.type == .leftMouseUp && event?.modifierFlags.contains(.control) == true)

        if isRightClick {
            presentContextMenu(anchoredTo: sender)
            return
        }

        let optionPressed = event?.modifierFlags.contains(.option) == true
        delegate?.statusItemsDidClickToggle(optionPressed: optionPressed)
    }

    private func presentContextMenu(anchoredTo button: NSStatusBarButton) {
        guard let delegate else { return }
        let localization = delegate.statusItemsContextMenuLocalization()
        let visualState = delegate.statusItemsCurrentVisualState()
        let alwaysEnabled = delegate.statusItemsIsAlwaysHiddenEnabled()

        let menu = NSMenu()

        let toggleTitleKey = (visualState == .collapsed)
            ? "menubar_gov.menu.expand_hidden"
            : "menubar_gov.menu.collapse"
        let toggleMenuItem = NSMenuItem(
            title: localization.text(toggleTitleKey),
            action: #selector(handleMenuToggleHidden),
            keyEquivalent: ""
        )
        toggleMenuItem.target = self
        menu.addItem(toggleMenuItem)

        if alwaysEnabled {
            let revealTitleKey = (visualState == .allRevealed)
                ? "menubar_gov.menu.hide_always_hidden"
                : "menubar_gov.menu.reveal_all"
            let revealMenuItem = NSMenuItem(
                title: localization.text(revealTitleKey),
                action: #selector(handleMenuToggleRevealAll),
                keyEquivalent: ""
            )
            revealMenuItem.target = self
            menu.addItem(revealMenuItem)
        }

        if delegate.statusItemsCanAutoReconcile() {
            let reconcileItem = NSMenuItem(
                title: localization.text("menubar_gov.menu.apply_rules"),
                action: #selector(handleMenuReconcileAll),
                keyEquivalent: ""
            )
            reconcileItem.target = self
            menu.addItem(reconcileItem)
        }

        menu.addItem(.separator())

        let openItem = NSMenuItem(
            title: localization.text("menubar_gov.menu.open_governance"),
            action: #selector(handleMenuOpenGovernance),
            keyEquivalent: ""
        )
        openItem.target = self
        menu.addItem(openItem)

        let disableItem = NSMenuItem(
            title: localization.text("menubar_gov.menu.disable_governance"),
            action: #selector(handleMenuDisableGovernance),
            keyEquivalent: ""
        )
        disableItem.target = self
        menu.addItem(disableItem)

        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.height + 4), in: button)
    }

    @objc private func handleMenuToggleHidden() {
        delegate?.statusItemsDidClickToggle(optionPressed: false)
    }

    @objc private func handleMenuToggleRevealAll() {
        delegate?.statusItemsDidRequestRevealAllToggle()
    }

    @objc private func handleMenuReconcileAll() {
        delegate?.statusItemsDidRequestReconcileAll()
    }

    @objc private func handleMenuOpenGovernance() {
        delegate?.statusItemsDidRequestOpenGovernanceWindow()
    }

    @objc private func handleMenuDisableGovernance() {
        delegate?.statusItemsDidRequestDisableGovernance()
    }

    private static func primaryScreenOwnStatusWindows(
        primaryBounds: CGRect
    ) -> [(id: CGWindowID, quartzFrame: CGRect, isOnScreen: Bool)] {
        guard let rawList = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        let onScreenList = (CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]]) ?? []
        let onScreenIDs = Set(onScreenList.compactMap { ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value }.map { CGWindowID($0) })

        let statusLayer = Int(CGWindowLevelForKey(.statusWindow))
        let myPID = ProcessInfo.processInfo.processIdentifier
        var results: [(id: CGWindowID, quartzFrame: CGRect, isOnScreen: Bool)] = []

        for entry in rawList {
            guard let layer = (entry[kCGWindowLayer as String] as? NSNumber)?.intValue,
                  layer == statusLayer,
                  let pid = (entry[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  pid_t(pid) == myPID,
                  let wid = (entry[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                  let boundsDict = entry[kCGWindowBounds as String] as? NSDictionary else {
                continue
            }
            var rect = CGRect.zero
            guard CGRectMakeWithDictionaryRepresentation(boundsDict, &rect) else { continue }
            guard abs(rect.minY - primaryBounds.minY) <= 4,
                  rect.width >= 1,
                  rect.height >= 1,
                  rect.height <= max(primaryBounds.height + 16, 64) else {
                continue
            }
            let windowID = CGWindowID(wid)
            let flagOn = (entry[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue ?? false
            results.append((windowID, rect, flagOn && onScreenIDs.contains(windowID)))
        }
        return results
    }

    private static func primaryScreenHeight() -> CGFloat {
        if let primary = NSScreen.screens.first(where: { $0.frame.origin == .zero }) {
            return primary.frame.height
        }
        return NSScreen.main?.frame.height ?? 0
    }

    private static func windowMeta(
        for statusItem: NSStatusItem?,
        primaryScreenHeight: CGFloat
    ) -> (id: CGWindowID, quartzFrame: CGRect)? {
        guard let window = statusItem?.button?.window,
              window.windowNumber > 0 else {
            return nil
        }
        let cocoaFrame = window.frame
        let quartzY = primaryScreenHeight > 0 ? (primaryScreenHeight - cocoaFrame.maxY) : 0
        let quartzFrame = CGRect(
            x: cocoaFrame.minX,
            y: quartzY,
            width: cocoaFrame.width,
            height: cocoaFrame.height
        )
        return (CGWindowID(window.windowNumber), quartzFrame)
    }

    private static func makeSubtleDividerImage(doubleLine: Bool) -> NSImage {
        let size = NSSize(width: doubleLine ? 12 : 8, height: 16)
        let image = NSImage(size: size, flipped: false) { rect in
            NSColor.labelColor.withAlphaComponent(0.45).setFill()
            if doubleLine {
                NSBezierPath(roundedRect: NSRect(x: 3, y: 2.5, width: 1.4, height: rect.height - 5), xRadius: 0.7, yRadius: 0.7).fill()
                NSBezierPath(roundedRect: NSRect(x: 7, y: 2.5, width: 1.4, height: rect.height - 5), xRadius: 0.7, yRadius: 0.7).fill()
            } else {
                NSBezierPath(roundedRect: NSRect(x: 3.3, y: 2.5, width: 1.4, height: rect.height - 5), xRadius: 0.7, yRadius: 0.7).fill()
            }
            return true
        }
        image.isTemplate = true
        return image
    }
}

/// 内存态无副作用状态栏驱动（供单元测试或无头模式使用，绝不触碰宿主机真实菜单栏）。
@MainActor
final class MockMenuBarStatusItemDriver: MenuBarStatusItemDriver {
    weak var delegate: (any MenuBarStatusItemsDelegate)?
    private(set) var isInstalled = false
    private(set) var lastAlwaysHiddenEnabled = false
    private(set) var lastVisualState: MenuBarToggleVisualState = .collapsed
    private(set) var installCount = 0
    private(set) var uninstallCount = 0
    var mockSeparatorFrames = MenuBarSeparatorFrames()

    func install(alwaysHiddenEnabled: Bool, visualState: MenuBarToggleVisualState) {
        isInstalled = true
        installCount += 1
        lastAlwaysHiddenEnabled = alwaysHiddenEnabled
        lastVisualState = visualState
    }

    func uninstall() {
        isInstalled = false
        uninstallCount += 1
    }

    func updateLayout(alwaysHiddenEnabled: Bool, visualState: MenuBarToggleVisualState) {
        lastAlwaysHiddenEnabled = alwaysHiddenEnabled
        lastVisualState = visualState
    }

    func currentSeparatorFrames() -> MenuBarSeparatorFrames {
        mockSeparatorFrames
    }
}
