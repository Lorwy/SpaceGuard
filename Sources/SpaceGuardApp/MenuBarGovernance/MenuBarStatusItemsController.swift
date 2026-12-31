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

    nonisolated static let toggleAutosaveName = "com.lorwy.spaceguard.menubar.toggle.v1"
    nonisolated static let hiddenSeparatorAutosaveName = "com.lorwy.spaceguard.menubar.hiddenSeparator.v1"
    nonisolated static let alwaysHiddenSeparatorAutosaveName = "com.lorwy.spaceguard.menubar.alwaysHiddenSeparator.v1"

    /// SpaceGuard 状态栏治理控制项使用的全部 `autosaveName` 集合（用于 macOS 26 控制中心代理窗口精确识别）。
    nonisolated static let governanceAutosaveNames: Set<String> = [
        toggleAutosaveName,
        hiddenSeparatorAutosaveName,
        alwaysHiddenSeparatorAutosaveName
    ]

    /// 主屏上属于本应用的状态栏窗口候选（兼容 macOS 14/15 直属窗口与 macOS 26 ControlCenter 代理窗口）。
    struct OwnStatusWindowCandidate: Sendable, Equatable {
        let id: CGWindowID
        let quartzFrame: CGRect
        let isOnScreen: Bool
        let windowName: String?
    }

    /// 单个状态栏控制项的主屏定位线索。
    struct StatusItemLookupHint: Sendable, Equatable {
        let isInstalled: Bool
        let autosaveName: String
        let expectedWidth: CGFloat?
        let rawWindowID: CGWindowID?
        let rawQuartzFrame: CGRect?
    }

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

        let toggleHint = Self.makeLookupHint(
            for: toggleItem,
            autosaveName: Self.toggleAutosaveName,
            primaryScreenHeight: primaryHeight
        )
        let hiddenHint = Self.makeLookupHint(
            for: hiddenSeparatorItem,
            autosaveName: Self.hiddenSeparatorAutosaveName,
            primaryScreenHeight: primaryHeight
        )
        let alwaysHint = Self.makeLookupHint(
            for: alwaysHiddenSeparatorItem,
            autosaveName: Self.alwaysHiddenSeparatorAutosaveName,
            primaryScreenHeight: primaryHeight
        )

        let isHiddenCollapsed = (lastVisualState == .collapsed)
        let isAlwaysCollapsed = (alwaysHiddenSeparatorItem != nil && lastVisualState != .allRevealed)

        return Self.resolveSeparatorFrames(
            primaryBounds: primaryBounds,
            isHiddenCollapsed: isHiddenCollapsed,
            isAlwaysCollapsed: isAlwaysCollapsed,
            toggleHint: toggleHint,
            hiddenHint: hiddenHint,
            alwaysHint: alwaysHint,
            primaryOwnWindowsProvider: {
                Self.primaryScreenOwnStatusWindows(primaryBounds: primaryBounds)
            }
        )
    }

    /// 纯值解析三项分隔符在主屏上的真实 `CGWindowID` 与坐标：
    /// 1. macOS 14/15：若已安装项均具备合法 32 位 `windowNumber` 且落在主屏范围内，直接走快路径；
    /// 2. macOS 26+：`NSStatusBarWindow.windowNumber` 为 64 位合成编号，自动回落至 `CGWindowList`，
    ///    优先按 `autosaveName` 唯一精确匹配，再按主屏几何特征做严格无歧义兜底（有歧义一律返回 `nil`，绝不猜测）。
    nonisolated static func resolveSeparatorFrames(
        primaryBounds: CGRect,
        isHiddenCollapsed: Bool,
        isAlwaysCollapsed: Bool,
        toggleHint: StatusItemLookupHint,
        hiddenHint: StatusItemLookupHint,
        alwaysHint: StatusItemLookupHint,
        primaryOwnWindowsProvider: () -> [OwnStatusWindowCandidate]
    ) -> MenuBarSeparatorFrames {
        func isCompactOnPrimary(_ frame: CGRect) -> Bool {
            abs(frame.minY - primaryBounds.minY) <= 4
                && frame.width < MenuBarSeparatorFrames.spacerWidthThreshold
                && frame.minX >= primaryBounds.minX - 1
                && frame.maxX <= primaryBounds.maxX + 1
        }

        func isSpacerOnPrimary(_ frame: CGRect, expectRightEdgeOnPrimary: Bool) -> Bool {
            guard abs(frame.minY - primaryBounds.minY) <= 4,
                  frame.width >= MenuBarSeparatorFrames.spacerWidthThreshold else {
                return false
            }
            if expectRightEdgeOnPrimary {
                return frame.maxX >= primaryBounds.minX - 1
                    && frame.maxX <= primaryBounds.maxX + 1
            }
            return frame.maxX <= primaryBounds.maxX + 1
        }

        func rawSatisfiesPrimary(_ hint: StatusItemLookupHint, isSpacer: Bool, expectRightEdgeOnPrimary: Bool) -> Bool {
            guard hint.isInstalled else { return true }
            guard hint.rawWindowID != nil, let frame = hint.rawQuartzFrame else {
                return false
            }
            if isSpacer {
                return isSpacerOnPrimary(frame, expectRightEdgeOnPrimary: expectRightEdgeOnPrimary)
            }
            return isCompactOnPrimary(frame)
        }

        let toggleRawValid = rawSatisfiesPrimary(toggleHint, isSpacer: false, expectRightEdgeOnPrimary: true)
        let hiddenRawValid = rawSatisfiesPrimary(
            hiddenHint,
            isSpacer: isHiddenCollapsed,
            expectRightEdgeOnPrimary: true
        )
        let alwaysRawValid = rawSatisfiesPrimary(
            alwaysHint,
            isSpacer: isAlwaysCollapsed,
            expectRightEdgeOnPrimary: !isHiddenCollapsed
        )

        if toggleRawValid && hiddenRawValid && alwaysRawValid {
            return MenuBarSeparatorFrames(
                toggleWindowID: toggleHint.isInstalled ? toggleHint.rawWindowID : nil,
                toggleFrame: toggleHint.isInstalled ? toggleHint.rawQuartzFrame : nil,
                hiddenSeparatorWindowID: hiddenHint.isInstalled ? hiddenHint.rawWindowID : nil,
                hiddenSeparatorFrame: hiddenHint.isInstalled ? hiddenHint.rawQuartzFrame : nil,
                alwaysHiddenSeparatorWindowID: alwaysHint.isInstalled ? alwaysHint.rawWindowID : nil,
                alwaysHiddenSeparatorFrame: alwaysHint.isInstalled ? alwaysHint.rawQuartzFrame : nil
            )
        }

        let primaryOwnWindows = primaryOwnWindowsProvider()
        let compactOnPrimary = primaryOwnWindows.filter { candidate in
            isCompactOnPrimary(candidate.quartzFrame)
        }
        let spacersOnPrimary = primaryOwnWindows
            .filter { $0.quartzFrame.width >= MenuBarSeparatorFrames.spacerWidthThreshold && !$0.isOnScreen }
            .sorted { $0.quartzFrame.maxX > $1.quartzFrame.maxX }

        var usedIDs = Set<CGWindowID>()

        func resolveByAutosaveName(
            _ hint: StatusItemLookupHint,
            from candidates: [OwnStatusWindowCandidate],
            extraFilter: (OwnStatusWindowCandidate) -> Bool
        ) -> (id: CGWindowID, quartzFrame: CGRect)? {
            let matches = candidates.filter { candidate in
                !usedIDs.contains(candidate.id)
                    && candidate.windowName == hint.autosaveName
                    && extraFilter(candidate)
            }
            guard matches.count == 1, let only = matches.first else {
                return nil
            }
            usedIDs.insert(only.id)
            return (only.id, only.quartzFrame)
        }

        func resolveUniqueCompact(
            hint: StatusItemLookupHint,
            alreadyOnPrimary: Bool
        ) -> (id: CGWindowID, quartzFrame: CGRect)? {
            guard hint.isInstalled else { return nil }
            if alreadyOnPrimary, let id = hint.rawWindowID, let frame = hint.rawQuartzFrame {
                usedIDs.insert(id)
                return (id, frame)
            }
            // 优先通过精确 autosaveName 唯一命中（macOS 26 主屏活动时零歧义，含刘海遮挡项）
            if let byName = resolveByAutosaveName(hint, from: compactOnPrimary, extraFilter: { _ in true }) {
                return byName
            }
            guard let expectedWidth = hint.expectedWidth, expectedWidth >= 1 else {
                return nil
            }
            // 其次按宽度容差兜底：优先在主屏可见候选中找唯一匹配，若无再在主屏全部紧凑候选中找唯一匹配
            let onScreenMatches = compactOnPrimary.filter { candidate in
                !usedIDs.contains(candidate.id)
                    && candidate.isOnScreen
                    && abs(candidate.quartzFrame.width - expectedWidth) <= 2.5
            }
            if onScreenMatches.count == 1, let only = onScreenMatches.first {
                usedIDs.insert(only.id)
                return (only.id, only.quartzFrame)
            }
            if onScreenMatches.count > 1 {
                return nil
            }
            let allMatches = compactOnPrimary.filter { candidate in
                !usedIDs.contains(candidate.id)
                    && abs(candidate.quartzFrame.width - expectedWidth) <= 2.5
            }
            guard allMatches.count == 1, let only = allMatches.first else {
                return nil
            }
            usedIDs.insert(only.id)
            return (only.id, only.quartzFrame)
        }

        let resolvedToggle = resolveUniqueCompact(hint: toggleHint, alreadyOnPrimary: toggleRawValid)

        let resolvedHidden: (id: CGWindowID, quartzFrame: CGRect)?
        if !hiddenHint.isInstalled {
            resolvedHidden = nil
        } else if hiddenRawValid, let id = hiddenHint.rawWindowID, let frame = hiddenHint.rawQuartzFrame {
            usedIDs.insert(id)
            resolvedHidden = (id, frame)
        } else if isHiddenCollapsed {
            let hiddenSpacerConstraint: (OwnStatusWindowCandidate) -> Bool = { candidate in
                let inPrimaryX = candidate.quartzFrame.maxX >= primaryBounds.minX - 1
                    && candidate.quartzFrame.maxX <= primaryBounds.maxX + 1
                if let toggle = resolvedToggle {
                    return inPrimaryX && abs(candidate.quartzFrame.maxX - toggle.quartzFrame.minX) <= 4
                }
                return inPrimaryX
            }
            if let byName = resolveByAutosaveName(
                hiddenHint,
                from: spacersOnPrimary,
                extraFilter: hiddenSpacerConstraint
            ) {
                resolvedHidden = byName
            } else {
                // 主屏折叠分隔符的 maxX 必须落在主屏横坐标范围内且紧贴箭头左侧
                let matches = spacersOnPrimary.filter { candidate in
                    !usedIDs.contains(candidate.id) && hiddenSpacerConstraint(candidate)
                }
                if matches.count == 1, let only = matches.first {
                    usedIDs.insert(only.id)
                    resolvedHidden = (only.id, only.quartzFrame)
                } else {
                    resolvedHidden = nil
                }
            }
        } else {
            resolvedHidden = resolveUniqueCompact(hint: hiddenHint, alreadyOnPrimary: false)
        }

        let resolvedAlways: (id: CGWindowID, quartzFrame: CGRect)?
        if !alwaysHint.isInstalled {
            resolvedAlways = nil
        } else if alwaysRawValid, let id = alwaysHint.rawWindowID, let frame = alwaysHint.rawQuartzFrame {
            usedIDs.insert(id)
            resolvedAlways = (id, frame)
        } else if isAlwaysCollapsed {
            let alwaysSpacerConstraint: (OwnStatusWindowCandidate) -> Bool = { candidate in
                if let hidden = resolvedHidden {
                    return candidate.quartzFrame.maxX <= hidden.quartzFrame.minX + 1
                }
                return candidate.quartzFrame.maxX <= primaryBounds.maxX + 1
            }
            if let byName = resolveByAutosaveName(
                alwaysHint,
                from: spacersOnPrimary,
                extraFilter: alwaysSpacerConstraint
            ) {
                resolvedAlways = byName
            } else {
                let matches = spacersOnPrimary.filter { candidate in
                    !usedIDs.contains(candidate.id) && alwaysSpacerConstraint(candidate)
                }
                if matches.count == 1, let only = matches.first {
                    usedIDs.insert(only.id)
                    resolvedAlways = (only.id, only.quartzFrame)
                } else {
                    resolvedAlways = nil
                }
            }
        } else {
            resolvedAlways = resolveUniqueCompact(hint: alwaysHint, alreadyOnPrimary: false)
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

    /// 安全转换 `NSWindow.windowNumber` 为 32 位 `CGWindowID`，避免 macOS 26+ 64 位合成窗口号触发整数溢出崩溃。
    nonisolated static func safeCGWindowID(from windowNumber: Int) -> CGWindowID? {
        guard windowNumber > 0, let exact = UInt32(exactly: windowNumber) else {
            return nil
        }
        return CGWindowID(exact)
    }

    /// 安全转换 CoreGraphics 窗口字典中的 `kCGWindowNumber`（`NSNumber`）为 `CGWindowID`。
    nonisolated static func safeCGWindowID(from number: NSNumber) -> CGWindowID? {
        let value = number.int64Value
        guard value > 0, let exact = UInt32(exactly: value) else {
            return nil
        }
        return CGWindowID(exact)
    }

    /// 判断一条状态栏层 `CGWindow` 记录是否归属当前 SpaceGuard 进程（兼容 macOS 14/15 直属与 macOS 26 控制中心代理）。
    nonisolated static func isOwnStatusWindowEntry(
        ownerPID: pid_t,
        ownerName: String,
        ownerBundleIdentifier: String?,
        windowName: String?,
        myPID: pid_t,
        myBundleIdentifier: String?
    ) -> Bool {
        if ownerPID == myPID {
            return true
        }
        let isControlCenter = ownerBundleIdentifier == "com.apple.controlcenter"
            || ownerName == "Control Center"
            || ownerName == "控制中心"
        guard isControlCenter, let windowName, !windowName.isEmpty else {
            return false
        }
        if governanceAutosaveNames.contains(windowName) {
            return true
        }
        if let myBundleIdentifier, !myBundleIdentifier.isEmpty {
            return windowName == myBundleIdentifier
        }
        return windowName == String(myPID)
    }

    private static func makeLookupHint(
        for statusItem: NSStatusItem?,
        autosaveName: String,
        primaryScreenHeight: CGFloat
    ) -> StatusItemLookupHint {
        guard let statusItem else {
            return StatusItemLookupHint(
                isInstalled: false,
                autosaveName: autosaveName,
                expectedWidth: nil,
                rawWindowID: nil,
                rawQuartzFrame: nil
            )
        }
        let meta = Self.windowMeta(for: statusItem, primaryScreenHeight: primaryScreenHeight)
        let windowWidth = statusItem.button?.window?.frame.width ?? 0
        let expectedWidth: CGFloat? = windowWidth >= 1
            ? windowWidth
            : (statusItem.length >= 1 ? statusItem.length : nil)
        return StatusItemLookupHint(
            isInstalled: true,
            autosaveName: autosaveName,
            expectedWidth: expectedWidth,
            rawWindowID: meta?.id,
            rawQuartzFrame: meta?.quartzFrame
        )
    }

    private static func primaryScreenOwnStatusWindows(
        primaryBounds: CGRect
    ) -> [OwnStatusWindowCandidate] {
        guard let rawList = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        let onScreenList = (CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]]) ?? []
        let onScreenIDs = Set(onScreenList.compactMap { entry -> CGWindowID? in
            guard let num = entry[kCGWindowNumber as String] as? NSNumber else { return nil }
            return Self.safeCGWindowID(from: num)
        })

        let statusLayer = Int(CGWindowLevelForKey(.statusWindow))
        let myPID = ProcessInfo.processInfo.processIdentifier
        let myBundleID = Bundle.main.bundleIdentifier
        var bundleIDCache: [pid_t: String?] = [:]
        var results: [OwnStatusWindowCandidate] = []

        for entry in rawList {
            guard let layer = (entry[kCGWindowLayer as String] as? NSNumber)?.intValue,
                  layer == statusLayer,
                  let pidNumber = entry[kCGWindowOwnerPID as String] as? NSNumber,
                  let widNumber = entry[kCGWindowNumber as String] as? NSNumber,
                  let windowID = Self.safeCGWindowID(from: widNumber),
                  let boundsDict = entry[kCGWindowBounds as String] as? NSDictionary else {
                continue
            }
            let ownerPID = pid_t(pidNumber.int32Value)
            let ownerName = (entry[kCGWindowOwnerName as String] as? String) ?? ""
            let windowName = entry[kCGWindowName as String] as? String

            let ownerBundleID: String?
            if let cached = bundleIDCache[ownerPID] {
                ownerBundleID = cached
            } else {
                let resolved = NSRunningApplication(processIdentifier: ownerPID)?.bundleIdentifier
                bundleIDCache[ownerPID] = resolved
                ownerBundleID = resolved
            }

            guard Self.isOwnStatusWindowEntry(
                ownerPID: ownerPID,
                ownerName: ownerName,
                ownerBundleIdentifier: ownerBundleID,
                windowName: windowName,
                myPID: myPID,
                myBundleIdentifier: myBundleID
            ) else {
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
            let flagOn = (entry[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue ?? false
            results.append(
                OwnStatusWindowCandidate(
                    id: windowID,
                    quartzFrame: rect,
                    isOnScreen: flagOn && onScreenIDs.contains(windowID),
                    windowName: windowName
                )
            )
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
              let windowID = Self.safeCGWindowID(from: window.windowNumber) else {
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
        return (windowID, quartzFrame)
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
