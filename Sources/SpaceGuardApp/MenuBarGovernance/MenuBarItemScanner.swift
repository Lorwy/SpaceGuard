import AppKit
import CoreGraphics
import Foundation

/// 原始菜单栏窗口数据采集协议（生产使用 CoreGraphics 窗口列表，单测可注入固定快照）。
protocol MenuBarWindowListProvider: Sendable {
    /// 获取状态栏层窗口记录（按系统从前到后 Z-order 排序）。
    func fetchStatusWindowRecords() -> [MenuBarWindowRecord]
    /// 查询屏幕指定坐标处最顶层可见状态栏窗口 ID（用于 `⌘ + 拖拽` 前精准防误抓复核）。
    func topmostOnScreenStatusWindowID(at point: CGPoint) -> CGWindowID?
}

extension MenuBarWindowListProvider {
    /// 默认按 Z-order 扫描已采集记录，返回覆盖指定坐标的最顶层可见且不透明状态栏窗口 ID。
    func topmostOnScreenStatusWindowID(at point: CGPoint) -> CGWindowID? {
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
}

/// 生产窗口列表采集器：仅读取状态栏层（`kCGStatusWindowLevel`）的窗口与对应运行中进程信息，
/// 不依赖屏幕录制权限，也不需要辅助功能权限。
struct LiveMenuBarWindowListProvider: MenuBarWindowListProvider {
    private static let statusLayer = Int(CGWindowLevelForKey(.statusWindow))

    /// 计算主屏顶部菜单栏在 Quartz 坐标系（左上原点）下的真实矩形区域（兼容刘海屏 36–38pt 与标准屏 24pt）。
    @MainActor
    static func primaryScreenMenuBarBounds() -> CGRect {
        let primary = NSScreen.screens.first(where: { $0.frame.origin == .zero }) ?? NSScreen.main
        let width = primary?.frame.width ?? 1440
        let computedHeight: CGFloat
        if let primary {
            let topInset = primary.frame.maxY - primary.visibleFrame.maxY
            computedHeight = max(topInset, NSStatusBar.system.thickness, 24)
        } else {
            computedHeight = max(NSStatusBar.system.thickness, 24)
        }
        return CGRect(x: 0, y: 0, width: width, height: computedHeight)
    }

    func fetchStatusWindowRecords() -> [MenuBarWindowRecord] {
        guard let rawList = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] else {
            return []
        }

        // 同时交叉比对 `.optionOnScreenOnly`，确保 `isOnScreen` 准确反映当前真实可见状态
        let onScreenList = (CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]]) ?? []
        var onScreenWindowIDs = Set<CGWindowID>()
        onScreenWindowIDs.reserveCapacity(onScreenList.count)
        for entry in onScreenList {
            if let num = entry[kCGWindowNumber as String] as? NSNumber {
                onScreenWindowIDs.insert(CGWindowID(num.uint32Value))
            }
        }

        var appMetaCache: [pid_t: (bundleID: String?, displayName: String?, bundlePath: String?)] = [:]
        var records: [MenuBarWindowRecord] = []
        records.reserveCapacity(rawList.count)

        for entry in rawList {
            guard let layerNumber = entry[kCGWindowLayer as String] as? NSNumber else { continue }
            let layer = layerNumber.intValue
            guard layer == Self.statusLayer else { continue }

            guard let windowNumber = entry[kCGWindowNumber as String] as? NSNumber,
                  let pidNumber = entry[kCGWindowOwnerPID as String] as? NSNumber,
                  let boundsDict = entry[kCGWindowBounds as String] as? NSDictionary else {
                continue
            }

            let alpha = (entry[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1.0
            guard alpha > 0.01 else { continue }

            var bounds = CGRect.zero
            guard CGRectMakeWithDictionaryRepresentation(boundsDict, &bounds) else { continue }
            guard bounds.width >= 1, bounds.height >= 1, bounds.height <= 64 else { continue }

            let windowID = CGWindowID(windowNumber.uint32Value)
            let ownerPID = pid_t(pidNumber.int32Value)
            let ownerName = (entry[kCGWindowOwnerName as String] as? String) ?? ""
            let flagOnScreen = (entry[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue ?? false
            let isOnScreen = flagOnScreen && onScreenWindowIDs.contains(windowID)

            let appMeta: (bundleID: String?, displayName: String?, bundlePath: String?)
            if let cached = appMetaCache[ownerPID] {
                appMeta = cached
            } else {
                let running = NSRunningApplication(processIdentifier: ownerPID)
                let resolved = (
                    bundleID: running?.bundleIdentifier,
                    displayName: running?.localizedName,
                    bundlePath: running?.bundleURL?.path
                )
                appMetaCache[ownerPID] = resolved
                appMeta = resolved
            }

            let resolvedDisplayName: String
            if let localized = appMeta.displayName, !localized.isEmpty {
                resolvedDisplayName = localized
            } else if !ownerName.isEmpty {
                resolvedDisplayName = ownerName
            } else if let bundleID = appMeta.bundleID, !bundleID.isEmpty {
                resolvedDisplayName = bundleID
            } else {
                resolvedDisplayName = "PID \(ownerPID)"
            }

            records.append(
                MenuBarWindowRecord(
                    windowID: windowID,
                    ownerPID: ownerPID,
                    ownerName: ownerName,
                    bundleIdentifier: appMeta.bundleID,
                    displayName: resolvedDisplayName,
                    bundlePath: appMeta.bundlePath,
                    frame: bounds,
                    layer: layer,
                    isOnScreen: isOnScreen,
                    alpha: alpha
                )
            )
        }

        return records
    }

    /// 直接查询 `.optionOnScreenOnly` 的 Z-order 顶层状态栏窗口，用于拖拽前零延迟实时核验。
    func topmostOnScreenStatusWindowID(at point: CGPoint) -> CGWindowID? {
        guard let rawList = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }

        for entry in rawList {
            guard let layerNumber = entry[kCGWindowLayer as String] as? NSNumber,
                  layerNumber.intValue == Self.statusLayer else {
                continue
            }
            let alpha = (entry[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1.0
            guard alpha > 0.01 else { continue }

            guard let windowNumber = entry[kCGWindowNumber as String] as? NSNumber,
                  let boundsDict = entry[kCGWindowBounds as String] as? NSDictionary else {
                continue
            }

            var bounds = CGRect.zero
            guard CGRectMakeWithDictionaryRepresentation(boundsDict, &bounds) else { continue }
            guard bounds.width >= 1, bounds.width <= MenuBarItemScanner.maximumIconWidth,
                  bounds.height >= 1, bounds.height <= 64 else {
                continue
            }
            if bounds.contains(point) {
                return CGWindowID(windowNumber.uint32Value)
            }
        }
        return nil
    }
}

/// 状态栏图标盘点与分区归类器（纯确定性算法，可离线全覆盖单测）。
struct MenuBarItemScanner: Sendable {
    /// 常见不可由第三方移动的系统固定菜单栏进程 Bundle ID。
    static let systemFixedBundleIdentifiers: Set<String> = [
        "com.apple.controlcenter",
        "com.apple.Spotlight",
        "com.apple.Siri",
        "com.apple.NotificationCenter",
        "com.apple.WindowServer"
    ]

    /// 常见不可移动系统进程名兜底（当无 Bundle ID 时使用）。
    static let systemFixedOwnerNames: Set<String> = [
        "Window Server",
        "Control Center",
        "控制中心",
        "Spotlight",
        "聚焦",
        "Siri",
        "Notification Center",
        "通知中心"
    ]

    /// 忽略宽度过大的非图标系统背景/隐形推挤窗口（如其他菜单栏工具的超大隐形 spacer）。
    static let maximumIconWidth: CGFloat = 500
    /// 默认主屏菜单栏矩形（仅用于未传显式屏幕边界时的兜底）。
    static let defaultMenuBarBounds = CGRect(x: 0, y: 0, width: 1440, height: 38)

    let provider: any MenuBarWindowListProvider
    let currentPID: pid_t
    let currentBundleIdentifier: String?

    init(
        provider: any MenuBarWindowListProvider = LiveMenuBarWindowListProvider(),
        currentPID: pid_t = ProcessInfo.processInfo.processIdentifier,
        currentBundleIdentifier: String? = Bundle.main.bundleIdentifier
    ) {
        self.provider = provider
        self.currentPID = currentPID
        self.currentBundleIdentifier = currentBundleIdentifier
    }

    /// 采集并归类当前主屏顶部菜单栏图标列表（剔除副屏镜像、透明占位窗、可见区内离屏幽灵窗及同进程重叠辅助窗）。
    func scan(
        separatorFrames: MenuBarSeparatorFrames,
        rules: [String: MenuBarSection],
        isGovernanceEnabled: Bool,
        isAlwaysHiddenEnabled: Bool,
        menuBarBounds: CGRect = MenuBarItemScanner.defaultMenuBarBounds
    ) -> [MenuBarItemSlot] {
        let statusLayer = Int(CGWindowLevelForKey(.statusWindow))
        let excludedIDs = separatorFrames.governanceWindowIDs
        let maxAllowedHeight = max(menuBarBounds.height + 16, 56)

        // 1. 按主屏顶部菜单栏带 + 透明度 + 可见性/隐藏推挤区精确过滤
        let candidateRecords = provider.fetchStatusWindowRecords().filter { record in
            guard record.layer == statusLayer else { return false }
            guard !excludedIDs.contains(record.windowID) else { return false }
            guard record.alpha > 0.01 else { return false }
            guard record.frame.width >= 1,
                  record.frame.width <= Self.maximumIconWidth,
                  record.frame.height >= 1,
                  record.frame.height <= maxAllowedHeight else {
                return false
            }
            // 仅保留贴合主屏顶部菜单栏垂直带的窗口，彻底剔除副屏镜像（如 y = -1080）与下方浮窗
            guard abs(record.frame.minY - menuBarBounds.minY) <= 4 else { return false }
            // 剔除位于主屏右侧之外的横向拼接副屏镜像
            guard record.frame.minX < menuBarBounds.maxX - 1 else { return false }
            // 过滤无主透明层
            if record.ownerPID <= 0 && record.ownerName.isEmpty && record.bundleIdentifier == nil {
                return false
            }

            let isPushedOffLeftEdge = record.frame.maxX <= menuBarBounds.minX + 1
            if isPushedOffLeftEdge {
                // 被治理分隔符推到主屏左边界之外的图标，WindowServer 会标为 isOnScreen == false；
                // 仅在开启治理且确实位于折叠分隔符左侧时保留，以便在治理页盘点并控制已隐藏应用。
                guard isGovernanceEnabled,
                      let hiddenMaxX = separatorFrames.hiddenSeparatorFrame?.maxX,
                      record.frame.midX < hiddenMaxX - 1 else {
                    return false
                }
                return true
            }

            // 处于主屏可视横坐标范围内的窗口，必须真实可见（isOnScreen == true），彻底剔除幽灵占位窗
            return record.isOnScreen
        }

        // 2. 按所属应用分组，并做同进程重叠非真实状态项去重（避免同一图标出现 #1 / #2）
        var grouped: [String: [MenuBarWindowRecord]] = [:]
        for record in candidateRecords {
            let groupKey = Self.appGroupKey(for: record)
            grouped[groupKey, default: []].append(record)
        }

        var slots: [MenuBarItemSlot] = []
        slots.reserveCapacity(candidateRecords.count)

        for (_, groupRecords) in grouped {
            let deduplicatedGroup = Self.deduplicateOverlappingSameProcessRecords(groupRecords)
            let sortedGroup = deduplicatedGroup.sorted { lhs, rhs in
                if abs(lhs.frame.midX - rhs.frame.midX) > 0.5 {
                    return lhs.frame.midX > rhs.frame.midX
                }
                return lhs.windowID < rhs.windowID
            }

            let siblingCount = sortedGroup.count
            for (index, record) in sortedGroup.enumerated() {
                let slotKey = MenuBarItemSlot.makeSlotKey(
                    bundleIdentifier: record.bundleIdentifier,
                    ownerName: record.ownerName,
                    slotIndex: index
                )
                let isSpaceGuard = Self.isSpaceGuardProcess(
                    record: record,
                    currentPID: currentPID,
                    currentBundleID: currentBundleIdentifier
                )
                let isSystemFixed = !isSpaceGuard && Self.isSystemFixedProcess(record: record)
                let section = Self.classifySection(
                    for: record.frame,
                    separatorFrames: separatorFrames,
                    isGovernanceEnabled: isGovernanceEnabled,
                    isAlwaysHiddenEnabled: isAlwaysHiddenEnabled,
                    isSystemFixed: isSystemFixed,
                    isSpaceGuard: isSpaceGuard
                )

                slots.append(
                    MenuBarItemSlot(
                        id: slotKey,
                        windowID: record.windowID,
                        ownerPID: record.ownerPID,
                        ownerName: record.ownerName,
                        bundleIdentifier: record.bundleIdentifier,
                        displayName: record.displayName,
                        bundlePath: record.bundlePath,
                        frame: record.frame,
                        slotIndex: index,
                        siblingCount: siblingCount,
                        currentSection: section,
                        isSystemFixed: isSystemFixed,
                        isSpaceGuardItem: isSpaceGuard,
                        desiredSection: (isSystemFixed || isSpaceGuard) ? nil : rules[slotKey]
                    )
                )
            }
        }

        // 3. 排序：可治理项优先（按展示名升序，同应用按 slotIndex），SpaceGuard 与系统固定项排在后方
        return slots.sorted { lhs, rhs in
            if lhs.isGovernable != rhs.isGovernable {
                return lhs.isGovernable && !rhs.isGovernable
            }
            if lhs.isSpaceGuardItem != rhs.isSpaceGuardItem {
                return lhs.isSpaceGuardItem && !rhs.isSpaceGuardItem
            }
            let nameOrder = lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName)
            if nameOrder != .orderedSame {
                return nameOrder == .orderedAscending
            }
            if lhs.slotIndex != rhs.slotIndex {
                return lhs.slotIndex < rhs.slotIndex
            }
            return lhs.windowID < rhs.windowID
        }
    }

    /// 合并同一应用在完全相同或高度重合水平位置产生的叠层辅助状态窗口，仅保留真实主图标窗口。
    private static func deduplicateOverlappingSameProcessRecords(
        _ records: [MenuBarWindowRecord]
    ) -> [MenuBarWindowRecord] {
        guard records.count > 1 else { return records }
        // 优先保留可见窗口与标准尺寸窗口
        let prioritized = records.sorted { lhs, rhs in
            if lhs.isOnScreen != rhs.isOnScreen {
                return lhs.isOnScreen && !rhs.isOnScreen
            }
            if abs(lhs.frame.width - rhs.frame.width) > 0.5 {
                return lhs.frame.width > rhs.frame.width
            }
            return lhs.windowID < rhs.windowID
        }

        var kept: [MenuBarWindowRecord] = []
        kept.reserveCapacity(records.count)
        for candidate in prioritized {
            let overlapsExisting = kept.contains { existing in
                let centerDistance = abs(existing.frame.midX - candidate.frame.midX)
                let horizontalOverlap = existing.frame.intersection(candidate.frame).width
                let minWidth = min(existing.frame.width, candidate.frame.width)
                return centerDistance <= 4 || (minWidth > 0 && horizontalOverlap >= minWidth * 0.6)
            }
            if !overlapsExisting {
                kept.append(candidate)
            }
        }
        return kept
    }

    /// 根据分隔符 Quartz 坐标判定某图标当前所处分区。
    ///
    /// 在展开态和收起撑宽态下，位于某分隔符右侧的图标均满足 `midX >= separator.maxX`，
    /// 位于其左侧的图标均满足 `midX < separator.maxX`（已先按 windowID 排除分隔符自身）。
    static func classifySection(
        for frame: CGRect,
        separatorFrames: MenuBarSeparatorFrames,
        isGovernanceEnabled: Bool,
        isAlwaysHiddenEnabled: Bool,
        isSystemFixed: Bool,
        isSpaceGuard: Bool
    ) -> MenuBarSection {
        guard isGovernanceEnabled, !isSystemFixed, !isSpaceGuard else {
            return .visible
        }

        let midX = frame.midX
        let hiddenMaxX = separatorFrames.hiddenSeparatorFrame?.maxX
        let alwaysMaxX = isAlwaysHiddenEnabled ? separatorFrames.alwaysHiddenSeparatorFrame?.maxX : nil

        if let alwaysMaxX, let hiddenMaxX {
            let effectiveAlwaysMaxX = min(alwaysMaxX, hiddenMaxX)
            let effectiveHiddenMaxX = max(alwaysMaxX, hiddenMaxX)
            if midX < effectiveAlwaysMaxX - 1 {
                return .alwaysHidden
            }
            if midX < effectiveHiddenMaxX - 1 {
                return .hidden
            }
            return .visible
        }

        if let alwaysMaxX, midX < alwaysMaxX - 1 {
            return .alwaysHidden
        }

        if let hiddenMaxX, midX < hiddenMaxX - 1 {
            return .hidden
        }

        return .visible
    }

    private static func appGroupKey(for record: MenuBarWindowRecord) -> String {
        if let bundleID = record.bundleIdentifier, !bundleID.isEmpty {
            return bundleID
        }
        return record.ownerName.isEmpty ? "pid:\(record.ownerPID)" : record.ownerName
    }

    private static func isSpaceGuardProcess(
        record: MenuBarWindowRecord,
        currentPID: pid_t,
        currentBundleID: String?
    ) -> Bool {
        if record.ownerPID == currentPID {
            return true
        }
        if let currentBundleID, !currentBundleID.isEmpty, record.bundleIdentifier == currentBundleID {
            return true
        }
        return record.bundleIdentifier == "com.lorwy.spaceguard"
    }

    private static func isSystemFixedProcess(record: MenuBarWindowRecord) -> Bool {
        if let bundleID = record.bundleIdentifier, systemFixedBundleIdentifiers.contains(bundleID) {
            return true
        }
        if systemFixedOwnerNames.contains(record.ownerName) {
            return true
        }
        return false
    }
}
