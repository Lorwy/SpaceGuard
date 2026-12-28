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
/// 在 macOS `NSStatusBar` 中，新建状态项默认插入当前最左侧，并由系统按 `autosaveName` 记住用户手动调整后的相对顺序：
/// - 启动时 `MenuBarExtra` 哨兵最先就位；
/// - 随后依次创建 `toggleItem` → `hiddenSeparatorItem` → `alwaysHiddenSeparatorItem`，
///   首次默认从右到左排列即为：`[彻底隐藏图标] [彻底隐藏分隔符] [折叠图标] [折叠分隔符] [‹ 箭头] [SpaceGuard 哨兵]`。
@MainActor
final class LiveNSStatusBarDriver: NSObject, MenuBarStatusItemDriver {
    /// 收起时分隔符宽度：足以将左侧图标平滑推出任意超宽或高分屏幕可视区。
    static let collapsedSpacerLength: CGFloat = 10_000
    /// 展开箭头宽度（紧凑贴合哨兵）。
    static let toggleButtonLength: CGFloat = 22
    /// 展开态折叠分隔符宽度。
    static let expandedHiddenSeparatorLength: CGFloat = 14
    /// 全部显露态彻底隐藏分隔符宽度。
    static let expandedAlwaysHiddenSeparatorLength: CGFloat = 18

    private static let toggleAutosaveName = "com.lorwy.spaceguard.menubar.toggle.v1"
    private static let hiddenSeparatorAutosaveName = "com.lorwy.spaceguard.menubar.hiddenSeparator.v1"
    private static let alwaysHiddenSeparatorAutosaveName = "com.lorwy.spaceguard.menubar.alwaysHiddenSeparator.v1"

    weak var delegate: (any MenuBarStatusItemsDelegate)?

    private var toggleItem: NSStatusItem?
    private var hiddenSeparatorItem: NSStatusItem?
    private var alwaysHiddenSeparatorItem: NSStatusItem?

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
        let primaryHeight = Self.primaryScreenHeight()
        let rawToggle = Self.windowMeta(for: toggleItem, primaryScreenHeight: primaryHeight)
        let rawHidden = Self.windowMeta(for: hiddenSeparatorItem, primaryScreenHeight: primaryHeight)
        let rawAlways = Self.windowMeta(for: alwaysHiddenSeparatorItem, primaryScreenHeight: primaryHeight)

        // 多屏环境下，NSStatusItem.button.window 可能指向副屏镜像窗口（minY != 0）；
        // 若检测到任一分隔符不在主屏顶部，直接从当前进程主屏状态栏窗口按宽度与位置精准对齐主屏窗口。
        let needsPrimaryAlignment = [rawToggle, rawHidden, rawAlways]
            .compactMap { $0 }
            .contains { abs($0.quartzFrame.minY) > 4 }

        if !needsPrimaryAlignment {
            return MenuBarSeparatorFrames(
                toggleWindowID: rawToggle?.id,
                toggleFrame: rawToggle?.quartzFrame,
                hiddenSeparatorWindowID: rawHidden?.id,
                hiddenSeparatorFrame: rawHidden?.quartzFrame,
                alwaysHiddenSeparatorWindowID: rawAlways?.id,
                alwaysHiddenSeparatorFrame: rawAlways?.quartzFrame
            )
        }

        let primaryOwnWindows = Self.primaryScreenOwnStatusWindows()
        var usedIDs = Set<CGWindowID>()

        let resolvedToggle = Self.resolvePrimaryMeta(
            fallback: rawToggle,
            candidates: primaryOwnWindows,
            usedIDs: &usedIDs,
            preferRightmost: true
        )
        let resolvedHidden = Self.resolvePrimaryMeta(
            fallback: rawHidden,
            candidates: primaryOwnWindows,
            usedIDs: &usedIDs,
            preferRightmost: true
        )
        let resolvedAlways = Self.resolvePrimaryMeta(
            fallback: rawAlways,
            candidates: primaryOwnWindows,
            usedIDs: &usedIDs,
            preferRightmost: false
        )

        return MenuBarSeparatorFrames(
            toggleWindowID: resolvedToggle?.id,
            toggleFrame: resolvedToggle?.quartzFrame,
            hiddenSeparatorWindowID: resolvedHidden?.id,
            hiddenSeparatorFrame: resolvedHidden?.quartzFrame,
            alwaysHiddenSeparatorWindowID: resolvedAlways?.id,
            alwaysHiddenSeparatorFrame: resolvedAlways?.quartzFrame
        )
    }

    private static func primaryScreenOwnStatusWindows() -> [(id: CGWindowID, quartzFrame: CGRect)] {
        guard let rawList = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        let statusLayer = Int(CGWindowLevelForKey(.statusWindow))
        let myPID = ProcessInfo.processInfo.processIdentifier
        var results: [(id: CGWindowID, quartzFrame: CGRect)] = []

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
            guard abs(rect.minY) <= 4, rect.width >= 1, rect.height >= 1, rect.height <= 64 else {
                continue
            }
            results.append((CGWindowID(wid), rect))
        }
        return results
    }

    private static func resolvePrimaryMeta(
        fallback: (id: CGWindowID, quartzFrame: CGRect)?,
        candidates: [(id: CGWindowID, quartzFrame: CGRect)],
        usedIDs: inout Set<CGWindowID>,
        preferRightmost: Bool
    ) -> (id: CGWindowID, quartzFrame: CGRect)? {
        guard let fallback else { return nil }
        if abs(fallback.quartzFrame.minY) <= 4 {
            usedIDs.insert(fallback.id)
            return fallback
        }
        let matchingWidth = candidates.filter { candidate in
            !usedIDs.contains(candidate.id) && abs(candidate.quartzFrame.width - fallback.quartzFrame.width) <= 2.5
        }
        let sorted = matchingWidth.sorted { lhs, rhs in
            preferRightmost ? (lhs.quartzFrame.maxX > rhs.quartzFrame.maxX) : (lhs.quartzFrame.maxX < rhs.quartzFrame.maxX)
        }
        if let matched = sorted.first {
            usedIDs.insert(matched.id)
            return matched
        }
        return fallback
    }

    private func ensureAlwaysHiddenItem(enabled: Bool) {
        if enabled {
            if alwaysHiddenSeparatorItem == nil {
                let item = NSStatusBar.system.statusItem(withLength: Self.collapsedSpacerLength)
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

    /// 将 Cocoa 坐标系（左下原点）转换为 Quartz 坐标系（左上原点）。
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

    /// 绘制极简柔和的菜单栏竖向分隔线模板图（自动适配浅色与深色菜单栏）。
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
