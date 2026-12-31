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

    func fetchStatusWindowRecords() -> [MenuBarWindowRecord] {
        guard let rawList = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] else {
            return []
        }

        // 同时交叉比对 `.optionOnScreenOnly`，确保 `isOnScreen` 准确反映当前真实可见状态
        let onScreenList = (CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]]) ?? []
        var onScreenWindowIDs = Set<CGWindowID>()
        onScreenWindowIDs.reserveCapacity(onScreenList.count)
        for entry in onScreenList {
            if let num = entry[kCGWindowNumber as String] as? NSNumber,
               let windowID = LiveNSStatusBarDriver.safeCGWindowID(from: num) {
                onScreenWindowIDs.insert(windowID)
            }
        }

        // 预先为运行中应用按 Bundle ID 建索引，供 macOS 26 控制中心代理窗口还原真实宿主应用
        var runningAppsByBundleID: [String: ResolvedProcessMeta] = [:]
        for running in NSWorkspace.shared.runningApplications {
            guard let bundleID = running.bundleIdentifier,
                  !bundleID.isEmpty,
                  bundleID != "com.apple.controlcenter",
                  runningAppsByBundleID[bundleID] == nil else {
                continue
            }
            runningAppsByBundleID[bundleID] = ResolvedProcessMeta(
                pid: running.processIdentifier,
                ownerName: running.localizedName ?? bundleID,
                bundleID: bundleID,
                displayName: running.localizedName,
                bundlePath: running.bundleURL?.path
            )
        }

        let currentPID = ProcessInfo.processInfo.processIdentifier
        let currentBundleID = Bundle.main.bundleIdentifier
        let currentDisplayName = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
            ?? Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String
            ?? "SpaceGuard"
        let currentAppMeta = ResolvedProcessMeta(
            pid: currentPID,
            ownerName: currentDisplayName,
            bundleID: currentBundleID,
            displayName: currentDisplayName,
            bundlePath: Bundle.main.bundlePath
        )

        var appMetaCache: [pid_t: (bundleID: String?, displayName: String?, bundlePath: String?)] = [:]
        var records: [MenuBarWindowRecord] = []
        records.reserveCapacity(rawList.count)

        for entry in rawList {
            guard let layerNumber = entry[kCGWindowLayer as String] as? NSNumber else { continue }
            let layer = layerNumber.intValue
            guard layer == Self.statusLayer else { continue }

            guard let windowNumber = entry[kCGWindowNumber as String] as? NSNumber,
                  let windowID = LiveNSStatusBarDriver.safeCGWindowID(from: windowNumber),
                  let pidNumber = entry[kCGWindowOwnerPID as String] as? NSNumber,
                  let boundsDict = entry[kCGWindowBounds as String] as? NSDictionary else {
                continue
            }

            let alpha = (entry[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1.0
            guard alpha > 0.01 else { continue }

            var bounds = CGRect.zero
            guard CGRectMakeWithDictionaryRepresentation(boundsDict, &bounds) else { continue }
            guard bounds.width >= 1, bounds.height >= 1, bounds.height <= 64 else { continue }

            let rawOwnerPID = pid_t(pidNumber.int32Value)
            let rawOwnerName = (entry[kCGWindowOwnerName as String] as? String) ?? ""
            let windowName = entry[kCGWindowName as String] as? String
            let flagOnScreen = (entry[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue ?? false
            let isOnScreen = flagOnScreen && onScreenWindowIDs.contains(windowID)

            let rawAppMeta: (bundleID: String?, displayName: String?, bundlePath: String?)
            if let cached = appMetaCache[rawOwnerPID] {
                rawAppMeta = cached
            } else {
                let running = NSRunningApplication(processIdentifier: rawOwnerPID)
                let resolved = (
                    bundleID: running?.bundleIdentifier,
                    displayName: running?.localizedName,
                    bundlePath: running?.bundleURL?.path
                )
                appMetaCache[rawOwnerPID] = resolved
                rawAppMeta = resolved
            }

            let effectiveMeta = Self.resolveEffectiveOwnerMeta(
                rawOwnerPID: rawOwnerPID,
                rawOwnerName: rawOwnerName,
                rawBundleID: rawAppMeta.bundleID,
                rawDisplayName: rawAppMeta.displayName,
                rawBundlePath: rawAppMeta.bundlePath,
                windowName: windowName,
                runningAppsByBundleID: runningAppsByBundleID,
                currentAppMeta: currentAppMeta
            )

            let resolvedDisplayName: String
            if let localized = effectiveMeta.displayName, !localized.isEmpty {
                resolvedDisplayName = localized
            } else if !effectiveMeta.ownerName.isEmpty {
                resolvedDisplayName = effectiveMeta.ownerName
            } else if let bundleID = effectiveMeta.bundleID, !bundleID.isEmpty {
                resolvedDisplayName = bundleID
            } else {
                resolvedDisplayName = "PID \(effectiveMeta.pid)"
            }

            records.append(
                MenuBarWindowRecord(
                    windowID: windowID,
                    ownerPID: effectiveMeta.pid,
                    ownerName: effectiveMeta.ownerName,
                    bundleIdentifier: effectiveMeta.bundleID,
                    displayName: resolvedDisplayName,
                    bundlePath: effectiveMeta.bundlePath,
                    frame: bounds,
                    layer: layer,
                    isOnScreen: isOnScreen,
                    alpha: alpha
                )
            )
        }

        return records
    }

    /// 进程归属解析结果（供生产采集与 macOS 26 ControlCenter 代理还原单测复用）。
    struct ResolvedProcessMeta: Sendable, Equatable {
        let pid: pid_t
        let ownerName: String
        let bundleID: String?
        let displayName: String?
        let bundlePath: String?
    }

    /// 在 macOS 26+ 中，控制中心会统一代理托管状态栏窗口，并在非活跃镜像/特定窗口的 `kCGWindowName` 中写入真实应用 Bundle ID 或治理 `autosaveName`；
    /// 此函数在不误伤系统原生图标的前提下，将明确命中的代理窗口还原为真实宿主应用。
    static func resolveEffectiveOwnerMeta(
        rawOwnerPID: pid_t,
        rawOwnerName: String,
        rawBundleID: String?,
        rawDisplayName: String?,
        rawBundlePath: String?,
        windowName: String?,
        runningAppsByBundleID: [String: ResolvedProcessMeta],
        currentAppMeta: ResolvedProcessMeta
    ) -> ResolvedProcessMeta {
        let isControlCenter = rawBundleID == "com.apple.controlcenter"
            || rawOwnerName == "Control Center"
            || rawOwnerName == "控制中心"
        if isControlCenter, let windowName, !windowName.isEmpty {
            if LiveNSStatusBarDriver.governanceAutosaveNames.contains(windowName) {
                return currentAppMeta
            }
            if let proxied = runningAppsByBundleID[windowName] {
                return proxied
            }
        }
        return ResolvedProcessMeta(
            pid: rawOwnerPID,
            ownerName: rawOwnerName,
            bundleID: rawBundleID,
            displayName: rawDisplayName,
            bundlePath: rawBundlePath
        )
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
                  let windowID = LiveNSStatusBarDriver.safeCGWindowID(from: windowNumber),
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
                return windowID
            }
        }
        return nil
    }
}

/// 状态栏图标盘点与状态拆分引擎（严格区分：目标规则、实际分区与屏幕可见性）。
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

    /// 采集并归类主屏顶部菜单栏图标列表（剔除副屏镜像、透明占位窗、可见区内离屏幽灵窗及同进程重叠辅助窗）。
    func scan(
        separatorFrames: MenuBarSeparatorFrames,
        rules: [String: MenuBarSection],
        isGovernanceEnabled: Bool,
        isAlwaysHiddenEnabled: Bool,
        safeLayout: MenuBarSafeLayout = .defaultFallback
    ) -> [MenuBarItemSlot] {
        let statusLayer = Int(CGWindowLevelForKey(.statusWindow))
        let excludedIDs = separatorFrames.governanceWindowIDs
        let menuBarBounds = safeLayout.primaryMenuBarBounds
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
                // 关键多屏区分：
                // 1. 若窗口仍真实可见（isOnScreen == true），它必然位于主屏左侧的另一块同高实体副屏上，必须剔除！
                // 2. 若窗口落在已枚举的副屏菜单栏带内且可见，同样必须剔除！
                guard !record.isOnScreen else { return false }
                guard !safeLayout.intersectsOtherScreenMenuBar(record.frame) else { return false }

                // 仅在开启治理且所有已启用分隔符均完整有效、且窗口严格位于折叠分隔符左侧之外时，才视为被推离的隐藏图标。
                guard isGovernanceEnabled,
                      separatorFrames.isCompleteAndValid(
                          isAlwaysHiddenEnabled: isAlwaysHiddenEnabled,
                          primaryMenuBarBounds: menuBarBounds
                      ),
                      let hiddenFrame = separatorFrames.hiddenSeparatorFrame,
                      record.frame.midX < hiddenFrame.minX + 1 else {
                    return false
                }
                return true
            }

            // 处于主屏可视横坐标范围内的窗口，必须真实可见（isOnScreen == true），彻底剔除幽灵占位窗
            return record.isOnScreen
        }

        // 2. 按所属应用分组并做同进程重叠去重；使用稳定的应用级 ruleKey（不再用易互换的 #0/#1 坐标序存规则）
        var grouped: [String: [MenuBarWindowRecord]] = [:]
        for record in candidateRecords {
            let ruleKey = MenuBarItemSlot.makeAppRuleKey(
                bundleIdentifier: record.bundleIdentifier,
                ownerName: record.ownerName
            )
            grouped[ruleKey, default: []].append(record)
        }

        var slots: [MenuBarItemSlot] = []
        slots.reserveCapacity(candidateRecords.count)

        for (ruleKey, groupRecords) in grouped {
            let deduplicatedGroup = Self.deduplicateOverlappingSameProcessRecords(groupRecords)
            let sortedGroup = deduplicatedGroup.sorted { lhs, rhs in
                if abs(lhs.frame.midX - rhs.frame.midX) > 0.5 {
                    return lhs.frame.midX > rhs.frame.midX
                }
                return lhs.windowID < rhs.windowID
            }

            let siblingCount = sortedGroup.count
            for record in sortedGroup {
                let isSpaceGuard = Self.isSpaceGuardProcess(
                    record: record,
                    currentPID: currentPID,
                    currentBundleID: currentBundleIdentifier
                )
                let isSystemFixed = !isSpaceGuard && Self.isSystemFixedProcess(record: record)

                let actualSection = Self.classifyActualSection(
                    for: record.frame,
                    separatorFrames: separatorFrames,
                    isGovernanceEnabled: isGovernanceEnabled,
                    isAlwaysHiddenEnabled: isAlwaysHiddenEnabled,
                    isSystemFixed: isSystemFixed,
                    isSpaceGuard: isSpaceGuard,
                    primaryMenuBarBounds: menuBarBounds
                )
                let visibility = Self.classifyVisibility(
                    record: record,
                    safeLayout: safeLayout
                )

                let slotID = (siblingCount == 1) ? ruleKey : "\(ruleKey)#wid:\(record.windowID)"
                slots.append(
                    MenuBarItemSlot(
                        id: slotID,
                        ruleKey: ruleKey,
                        windowID: record.windowID,
                        ownerPID: record.ownerPID,
                        ownerName: record.ownerName,
                        bundleIdentifier: record.bundleIdentifier,
                        displayName: record.displayName,
                        bundlePath: record.bundlePath,
                        frame: record.frame,
                        siblingCount: siblingCount,
                        actualSection: actualSection,
                        visibility: visibility,
                        isSystemFixed: isSystemFixed,
                        isSpaceGuardItem: isSpaceGuard,
                        desiredSection: (isSystemFixed || isSpaceGuard) ? nil : rules[ruleKey]
                    )
                )
            }
        }

        // 3. 排序：可治理项优先（按展示名升序，同应用按窗口 ID 稳定排序），SpaceGuard 与系统固定项排在后方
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
            return lhs.windowID < rhs.windowID
        }
    }

    /// 根据分隔符实时位置判定「实际分区」；治理关闭、任意已启用分隔符缺失、窗口 ID 冲突或顺序非法时一律返回 `nil`（绝不猜测）。
    static func classifyActualSection(
        for frame: CGRect,
        separatorFrames: MenuBarSeparatorFrames,
        isGovernanceEnabled: Bool,
        isAlwaysHiddenEnabled: Bool,
        isSystemFixed: Bool,
        isSpaceGuard: Bool,
        primaryMenuBarBounds: CGRect? = nil
    ) -> MenuBarSection? {
        if isSystemFixed || isSpaceGuard {
            return .visible
        }
        guard isGovernanceEnabled else {
            return nil
        }
        guard separatorFrames.isCompleteAndValid(
            isAlwaysHiddenEnabled: isAlwaysHiddenEnabled,
            primaryMenuBarBounds: primaryMenuBarBounds
        ),
        let hiddenFrame = separatorFrames.hiddenSeparatorFrame else {
            return nil
        }

        let midX = frame.midX
        if isAlwaysHiddenEnabled,
           let alwaysFrame = separatorFrames.alwaysHiddenSeparatorFrame,
           midX < alwaysFrame.minX + 1 {
            return .alwaysHidden
        }
        if midX < hiddenFrame.minX + 1 {
            return .hidden
        }
        if midX >= hiddenFrame.maxX - 1 {
            return .visible
        }
        return nil
    }

    /// 独立判定图标当前的「真实屏幕可见性」。
    static func classifyVisibility(
        record: MenuBarWindowRecord,
        safeLayout: MenuBarSafeLayout
    ) -> MenuBarItemVisibility {
        if record.frame.maxX <= safeLayout.primaryMenuBarBounds.minX + 1 {
            return record.isOnScreen ? .unavailable : .pushedOffScreen
        }
        guard record.isOnScreen else {
            return .unavailable
        }
        let center = CGPoint(x: record.frame.midX, y: record.frame.midY)
        if safeLayout.containsSafePoint(center, horizontalInset: 1) {
            return .onScreen
        }
        return .obscuredByNotchOrOverflow
    }

    /// 合并同一应用在完全相同或高度重合水平位置产生的叠层辅助状态窗口，仅保留真实主图标窗口。
    private static func deduplicateOverlappingSameProcessRecords(
        _ records: [MenuBarWindowRecord]
    ) -> [MenuBarWindowRecord] {
        guard records.count > 1 else { return records }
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
