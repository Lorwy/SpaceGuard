import AppKit
import CoreGraphics
import Foundation

/// 原始菜单栏窗口数据采集协议（生产使用 CoreGraphics 窗口列表，单测可注入固定快照）。
protocol MenuBarWindowListProvider: Sendable {
    func fetchStatusWindowRecords() -> [MenuBarWindowRecord]
}

/// 生产窗口列表采集器：仅读取状态栏层（`kCGStatusWindowLevel`）的窗口与对应运行中进程信息，
/// 不依赖屏幕录制权限，也不需要辅助功能权限。
struct LiveMenuBarWindowListProvider: MenuBarWindowListProvider {
    private static let statusLayer = Int(CGWindowLevelForKey(.statusWindow))

    func fetchStatusWindowRecords() -> [MenuBarWindowRecord] {
        guard let rawList = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] else {
            return []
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

            var bounds = CGRect.zero
            guard CGRectMakeWithDictionaryRepresentation(boundsDict, &bounds) else { continue }
            guard bounds.width >= 1, bounds.height >= 1, bounds.height <= 64 else { continue }

            let ownerPID = pid_t(pidNumber.int32Value)
            let ownerName = (entry[kCGWindowOwnerName as String] as? String) ?? ""
            let isOnScreen = (entry[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue ?? true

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
                    windowID: CGWindowID(windowNumber.uint32Value),
                    ownerPID: ownerPID,
                    ownerName: ownerName,
                    bundleIdentifier: appMeta.bundleID,
                    displayName: resolvedDisplayName,
                    bundlePath: appMeta.bundlePath,
                    frame: bounds,
                    layer: layer,
                    isOnScreen: isOnScreen
                )
            )
        }

        return records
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
        "Spotlight",
        "Siri",
        "Notification Center"
    ]

    /// 忽略宽度过大的非图标系统背景/隐形推挤窗口（如其他菜单栏工具的超大隐形 spacer）。
    static let maximumIconWidth: CGFloat = 500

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

    /// 采集并归类当前菜单栏图标列表（按当前分区与从右到左顺序排列）。
    func scan(
        separatorFrames: MenuBarSeparatorFrames,
        rules: [String: MenuBarSection],
        isGovernanceEnabled: Bool,
        isAlwaysHiddenEnabled: Bool
    ) -> [MenuBarItemSlot] {
        let statusLayer = Int(CGWindowLevelForKey(.statusWindow))
        let excludedIDs = separatorFrames.governanceWindowIDs

        // 1. 过滤有效状态栏图标窗口
        let validRecords = provider.fetchStatusWindowRecords().filter { record in
            guard record.layer == statusLayer else { return false }
            guard !excludedIDs.contains(record.windowID) else { return false }
            guard record.frame.width >= 1,
                  record.frame.width <= Self.maximumIconWidth,
                  record.frame.height >= 1,
                  record.frame.height <= 64 else {
                return false
            }
            // 过滤掉无主且无名的系统透明占位层
            if record.ownerPID <= 0 && record.ownerName.isEmpty && record.bundleIdentifier == nil {
                return false
            }
            return true
        }

        // 2. 按所属应用分组，每组内按从右到左（midX 降序，同坐标按 windowID 升序）稳定分配 slotIndex
        var grouped: [String: [MenuBarWindowRecord]] = [:]
        for record in validRecords {
            let groupKey = Self.appGroupKey(for: record)
            grouped[groupKey, default: []].append(record)
        }

        var slots: [MenuBarItemSlot] = []
        slots.reserveCapacity(validRecords.count)

        for (_, groupRecords) in grouped {
            let sortedGroup = groupRecords.sorted { lhs, rhs in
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

        // 若两个分隔符均存在且顺序有效（alwaysHidden 在 hidden 左侧）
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
