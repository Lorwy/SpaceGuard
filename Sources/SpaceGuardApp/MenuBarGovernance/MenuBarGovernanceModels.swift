import AppKit
import CoreGraphics
import Foundation

/// 菜单栏三分区定义：常显区、折叠收纳区、彻底隐藏区。
enum MenuBarSection: String, CaseIterable, Identifiable, Codable, Sendable, Hashable {
    /// 始终在菜单栏中可见。
    case visible
    /// 平时隐藏，点击哨兵旁展开箭头时临时显示，闲置后可自动收起。
    case hidden
    /// 平时与常规展开均保持隐藏（App 照常后台运行），仅 `⌥ + 点击` 箭头或开启「临时全部显露」时显示。
    case alwaysHidden

    var id: String { rawValue }

    /// 对应 `Localizable.xcstrings` 的简短分区名称键。
    var titleKey: String {
        switch self {
        case .visible: return "menubar_gov.section.visible"
        case .hidden: return "menubar_gov.section.hidden"
        case .alwaysHidden: return "menubar_gov.section.always_hidden"
        }
    }

    /// 对应 `Localizable.xcstrings` 的分区说明文案键。
    var descriptionKey: String {
        switch self {
        case .visible: return "menubar_gov.section.visible_desc"
        case .hidden: return "menubar_gov.section.hidden_desc"
        case .alwaysHidden: return "menubar_gov.section.always_hidden_desc"
        }
    }

    var symbolName: String {
        switch self {
        case .visible: return "eye.fill"
        case .hidden: return "chevron.left.circle.fill"
        case .alwaysHidden: return "eye.slash.fill"
        }
    }
}

/// 菜单栏图标在当前屏幕上的真实可见性（与「目标规则」「实际分区」完全解耦）。
enum MenuBarItemVisibility: String, Sendable, Hashable {
    /// 位于主屏刘海右侧安全菜单栏区域内，真实可见且可交互。
    case onScreen
    /// 被治理分隔符推至主屏左边界之外（处于隐藏状态，原应用后台照常运行）。
    case pushedOffScreen
    /// 位于主屏菜单栏内，但落入刘海区域或左侧溢出区而被遮挡。
    case obscuredByNotchOrOverflow
    /// 窗口或分隔符暂不可定位（绝不猜测为已隐藏或已恢复）。
    case unavailable

    var titleKey: String {
        switch self {
        case .onScreen: return "menubar_gov.visibility.on_screen"
        case .pushedOffScreen: return "menubar_gov.visibility.pushed_off"
        case .obscuredByNotchOrOverflow: return "menubar_gov.visibility.obscured"
        case .unavailable: return "menubar_gov.visibility.unavailable"
        }
    }
}

/// 主屏顶部菜单栏与刘海右侧安全操作区域的几何契约（Quartz 左上原点坐标系）。
struct MenuBarSafeLayout: Sendable, Equatable {
    /// 主屏顶部完整菜单栏矩形（例如 1470×37）。
    let primaryMenuBarBounds: CGRect
    /// 刘海右侧（或无刘海屏右侧避开应用菜单）的真实安全可见矩形。
    let safeRightArea: CGRect
    /// 当前主屏是否具有刘海（通过 `NSScreen.auxiliaryTopRightArea` 实时判定）。
    let hasNotch: Bool
    /// 主屏之外其余物理显示器的顶部菜单栏矩形（用于排除同高左/右副屏上的镜像状态栏窗口）。
    let otherScreenMenuBarBounds: [CGRect]

    init(
        primaryMenuBarBounds: CGRect,
        safeRightArea: CGRect? = nil,
        hasNotch: Bool = false,
        otherScreenMenuBarBounds: [CGRect] = []
    ) {
        self.primaryMenuBarBounds = primaryMenuBarBounds
        self.safeRightArea = safeRightArea ?? primaryMenuBarBounds
        self.hasNotch = hasNotch
        self.otherScreenMenuBarBounds = otherScreenMenuBarBounds
    }

    /// 离线测试默认布局（无刘海 1440×36）。
    static let defaultFallback = MenuBarSafeLayout(
        primaryMenuBarBounds: CGRect(x: 0, y: 0, width: 1440, height: 36),
        safeRightArea: CGRect(x: 420, y: 0, width: 1020, height: 36),
        hasNotch: false,
        otherScreenMenuBarBounds: []
    )

    /// 实时读取当前主屏的菜单栏、`NSScreen.auxiliaryTopRightArea` 刘海右侧安全区及其他副屏菜单栏带。
    @MainActor
    static func currentPrimary() -> MenuBarSafeLayout {
        let screens = NSScreen.screens
        let primary = screens.first(where: { $0.frame.origin == .zero }) ?? NSScreen.main
        guard let primary else { return .defaultFallback }

        let screenFrame = primary.frame
        let topInset = screenFrame.maxY - primary.visibleFrame.maxY
        let barHeight = max(topInset, NSStatusBar.system.thickness, 24)
        let fullBar = CGRect(x: 0, y: 0, width: screenFrame.width, height: barHeight)

        let otherBars: [CGRect] = screens.compactMap { screen in
            guard screen !== primary else { return nil }
            let frame = screen.frame
            let otherTopInset = frame.maxY - screen.visibleFrame.maxY
            let otherHeight = max(otherTopInset, NSStatusBar.system.thickness, 24)
            let quartzY = screenFrame.height - frame.maxY
            return CGRect(x: frame.minX, y: quartzY, width: frame.width, height: otherHeight)
        }

        if let cocoaAuxRight = primary.auxiliaryTopRightArea, cocoaAuxRight.width > 0 {
            let quartzY = max(0, screenFrame.height - cocoaAuxRight.maxY)
            let safeRight = CGRect(
                x: cocoaAuxRight.minX,
                y: quartzY,
                width: cocoaAuxRight.width,
                height: max(cocoaAuxRight.height, barHeight)
            )
            return MenuBarSafeLayout(
                primaryMenuBarBounds: fullBar,
                safeRightArea: safeRight,
                hasNotch: true,
                otherScreenMenuBarBounds: otherBars
            )
        }

        // 无刘海屏：保守为左侧应用菜单栏预留空间，避免把图标拖入左侧应用菜单区
        let reservedLeft = min(screenFrame.width * 0.35, 420)
        let safeRight = CGRect(
            x: reservedLeft,
            y: 0,
            width: max(screenFrame.width - reservedLeft, 200),
            height: barHeight
        )
        return MenuBarSafeLayout(
            primaryMenuBarBounds: fullBar,
            safeRightArea: safeRight,
            hasNotch: false,
            otherScreenMenuBarBounds: otherBars
        )
    }

    /// 判断某点是否严格处于刘海右侧安全菜单栏区域内。
    func containsSafePoint(_ point: CGPoint, horizontalInset: CGFloat = 4) -> Bool {
        let minX = safeRightArea.minX + horizontalInset
        let maxX = safeRightArea.maxX - horizontalInset
        guard minX < maxX else { return false }
        return point.x >= minX
            && point.x <= maxX
            && point.y >= primaryMenuBarBounds.minY
            && point.y <= primaryMenuBarBounds.maxY
    }

    /// 判断某窗口是否落在其他物理显示器的顶部菜单栏带中。
    func intersectsOtherScreenMenuBar(_ rect: CGRect) -> Bool {
        otherScreenMenuBarBounds.contains { $0.intersects(rect) }
    }
}

/// 状态栏治理持久化配置与规则。
struct MenuBarGovernanceSettings: Codable, Sendable, Equatable {
    static let allowedAutoHideDelayRange: ClosedRange<Int> = 3...60
    static let defaultAutoHideDelaySeconds = 6

    /// 是否开启状态栏治理（默认 `false`：绝不在用户明确开启前擅自推走任何未设规则的图标）。
    var isEnabled: Bool
    /// 是否启用「彻底隐藏区」分隔符。
    var isAlwaysHiddenSectionEnabled: Bool
    /// 展开折叠区后是否按延迟自动收起。
    var autoHideEnabled: Bool
    /// 自动收起延迟秒数（3–60 秒）。
    var autoHideDelaySeconds: Int
    /// 已授权辅助功能时，是否在启动/新应用出现时自动按已存规则整理。
    var autoReconcileEnabled: Bool
    /// 用户保存的应用级目标分区规则：`ruleKey -> MenuBarSection`（稳定键，不依赖易互换的坐标序号）。
    var rules: [String: MenuBarSection]

    init(
        isEnabled: Bool = false,
        isAlwaysHiddenSectionEnabled: Bool = true,
        autoHideEnabled: Bool = true,
        autoHideDelaySeconds: Int = MenuBarGovernanceSettings.defaultAutoHideDelaySeconds,
        autoReconcileEnabled: Bool = false,
        rules: [String: MenuBarSection] = [:]
    ) {
        self.isEnabled = isEnabled
        self.isAlwaysHiddenSectionEnabled = isAlwaysHiddenSectionEnabled
        self.autoHideEnabled = autoHideEnabled
        self.autoHideDelaySeconds = Self.clampedDelay(autoHideDelaySeconds)
        self.autoReconcileEnabled = autoReconcileEnabled
        self.rules = Self.normalizedRules(rules)
    }

    static func clampedDelay(_ seconds: Int) -> Int {
        min(max(seconds, allowedAutoHideDelayRange.lowerBound), allowedAutoHideDelayRange.upperBound)
    }

    /// 将历史遗留的坐标序键（如 `com.foo.app#0`）无痛规范化为稳定的应用级键（`app:com.foo.app`）。
    static func normalizedRules(_ raw: [String: MenuBarSection]) -> [String: MenuBarSection] {
        var result: [String: MenuBarSection] = [:]
        result.reserveCapacity(raw.count)
        for (key, value) in raw {
            if key.hasPrefix("app:") || key.hasPrefix("owner:") {
                result[key] = value
            } else if let hashIndex = key.lastIndex(of: "#") {
                let base = String(key[..<hashIndex])
                if !base.isEmpty {
                    let normalized = base.contains(".") ? "app:\(base)" : "owner:\(base)"
                    if result[normalized] == nil {
                        result[normalized] = value
                    }
                }
            } else if !key.isEmpty {
                let normalized = key.contains(".") ? "app:\(key)" : "owner:\(key)"
                result[normalized] = value
            }
        }
        return result
    }
}

/// 状态栏治理配置存储协议（生产用 `UserDefaults`，单测可注入内存替身）。
protocol MenuBarGovernancePreferencesStore: Sendable {
    func load() -> MenuBarGovernanceSettings
    func save(_ settings: MenuBarGovernanceSettings)
}

/// 基于 `UserDefaults` 的状态栏治理配置持久化实现。
struct UserDefaultsMenuBarGovernanceStore: MenuBarGovernancePreferencesStore {
    private let key = "spaceguard.menubar.governance.settings.v2"
    private let legacyKey = "spaceguard.menubar.governance.settings.v1"

    func load() -> MenuBarGovernanceSettings {
        let data = UserDefaults.standard.data(forKey: key) ?? UserDefaults.standard.data(forKey: legacyKey)
        guard let data,
              let decoded = try? JSONDecoder().decode(MenuBarGovernanceSettings.self, from: data) else {
            return MenuBarGovernanceSettings()
        }
        return MenuBarGovernanceSettings(
            isEnabled: decoded.isEnabled,
            isAlwaysHiddenSectionEnabled: decoded.isAlwaysHiddenSectionEnabled,
            autoHideEnabled: decoded.autoHideEnabled,
            autoHideDelaySeconds: decoded.autoHideDelaySeconds,
            autoReconcileEnabled: decoded.autoReconcileEnabled,
            rules: decoded.rules
        )
    }

    func save(_ settings: MenuBarGovernanceSettings) {
        guard let data = try? JSONEncoder().encode(settings) else { return }
        UserDefaults.standard.set(data, forKey: key)
    }
}

/// 内存态配置存储（供单元测试与离线预览使用）。
final class InMemoryMenuBarGovernanceStore: MenuBarGovernancePreferencesStore, @unchecked Sendable {
    private let lock = NSLock()
    private var settings: MenuBarGovernanceSettings

    init(initial: MenuBarGovernanceSettings = MenuBarGovernanceSettings()) {
        self.settings = initial
    }

    func load() -> MenuBarGovernanceSettings {
        lock.lock()
        defer { lock.unlock() }
        return settings
    }

    func save(_ settings: MenuBarGovernanceSettings) {
        lock.lock()
        defer { lock.unlock() }
        self.settings = settings
    }
}

/// 从系统窗口列表采集到的原始状态栏窗口记录（Quartz 坐标系：左上原点）。
struct MenuBarWindowRecord: Sendable, Hashable {
    let windowID: CGWindowID
    let ownerPID: pid_t
    let ownerName: String
    let bundleIdentifier: String?
    let displayName: String
    let bundlePath: String?
    let frame: CGRect
    let layer: Int
    let isOnScreen: Bool
    let alpha: Double

    init(
        windowID: CGWindowID,
        ownerPID: pid_t,
        ownerName: String,
        bundleIdentifier: String?,
        displayName: String,
        bundlePath: String? = nil,
        frame: CGRect,
        layer: Int = Int(CGWindowLevelForKey(.statusWindow)),
        isOnScreen: Bool = true,
        alpha: Double = 1.0
    ) {
        self.windowID = windowID
        self.ownerPID = ownerPID
        self.ownerName = ownerName
        self.bundleIdentifier = bundleIdentifier
        self.displayName = displayName
        self.bundlePath = bundlePath
        self.frame = frame
        self.layer = layer
        self.isOnScreen = isOnScreen
        self.alpha = alpha
    }
}

/// SpaceGuard 治理控制项在主屏上的实时窗口号与坐标（Quartz 坐标系）。
struct MenuBarSeparatorFrames: Sendable, Equatable {
    let toggleWindowID: CGWindowID?
    let toggleFrame: CGRect?
    let hiddenSeparatorWindowID: CGWindowID?
    let hiddenSeparatorFrame: CGRect?
    let alwaysHiddenSeparatorWindowID: CGWindowID?
    let alwaysHiddenSeparatorFrame: CGRect?

    init(
        toggleWindowID: CGWindowID? = nil,
        toggleFrame: CGRect? = nil,
        hiddenSeparatorWindowID: CGWindowID? = nil,
        hiddenSeparatorFrame: CGRect? = nil,
        alwaysHiddenSeparatorWindowID: CGWindowID? = nil,
        alwaysHiddenSeparatorFrame: CGRect? = nil
    ) {
        self.toggleWindowID = toggleWindowID
        self.toggleFrame = toggleFrame
        self.hiddenSeparatorWindowID = hiddenSeparatorWindowID
        self.hiddenSeparatorFrame = hiddenSeparatorFrame
        self.alwaysHiddenSeparatorWindowID = alwaysHiddenSeparatorWindowID
        self.alwaysHiddenSeparatorFrame = alwaysHiddenSeparatorFrame
    }

    /// 属于 SpaceGuard 治理控制项自身的所有窗口号（盘点第三方图标时排除）。
    var governanceWindowIDs: Set<CGWindowID> {
        Set([toggleWindowID, hiddenSeparatorWindowID, alwaysHiddenSeparatorWindowID].compactMap { $0 })
    }

    /// 彻底隐藏分隔符是否位于折叠分隔符的正确左侧且互不重叠（或尚未启用彻底隐藏分隔符）。
    var isSeparatorOrderValid: Bool {
        if let hidden = hiddenSeparatorFrame, let alwaysHidden = alwaysHiddenSeparatorFrame {
            guard alwaysHidden.maxX <= hidden.minX + 1 else {
                return false
            }
        }
        if let hidden = hiddenSeparatorFrame, let toggle = toggleFrame {
            guard hidden.maxX <= toggle.minX + 2 else {
                return false
            }
        }
        return true
    }

    /// 宽 spacer 占位项的最小宽度阈值（用于区分真实紧凑分隔符与 10,000pt 推挤占位符）。
    static let spacerWidthThreshold: CGFloat = 500

    /// 校验所有已启用的治理分隔符均存在、窗口 ID 唯一、归属主屏菜单栏带且顺序不相交。
    /// 明确区分紧凑真实分隔符（`width < 500`，必须严格位于主屏水平边界内）与宽 spacer（`width >= 500`）。
    func isCompleteAndValid(
        isAlwaysHiddenEnabled: Bool,
        primaryMenuBarBounds: CGRect? = nil
    ) -> Bool {
        guard let hiddenID = hiddenSeparatorWindowID,
              let hiddenFrame = hiddenSeparatorFrame else {
            return false
        }

        var ids: [CGWindowID] = [hiddenID]
        var framesToCheck: [CGRect] = [hiddenFrame]

        if isAlwaysHiddenEnabled {
            guard let alwaysID = alwaysHiddenSeparatorWindowID,
                  let alwaysFrame = alwaysHiddenSeparatorFrame else {
                return false
            }
            ids.append(alwaysID)
            framesToCheck.append(alwaysFrame)
        }

        if let toggleID = toggleWindowID {
            ids.append(toggleID)
        }
        if let toggleFrame {
            framesToCheck.append(toggleFrame)
        }

        // 所有已定位的控制项窗口 ID 必须唯一
        guard Set(ids).count == ids.count else {
            return false
        }

        // 必须满足严格不相交的从左到右顺序
        guard isSeparatorOrderValid else {
            return false
        }

        // 若提供主屏菜单栏边界，核验所有分隔符垂直带归属主屏，并区分紧凑项与宽 spacer 核验水平归属
        if let primaryMenuBarBounds {
            for frame in framesToCheck {
                guard abs(frame.minY - primaryMenuBarBounds.minY) <= 4 else {
                    return false
                }
            }

            func isCompactOnPrimary(_ frame: CGRect) -> Bool {
                frame.width < Self.spacerWidthThreshold
                    && frame.minX >= primaryMenuBarBounds.minX - 1
                    && frame.maxX <= primaryMenuBarBounds.maxX + 1
            }

            if let toggleFrame {
                guard isCompactOnPrimary(toggleFrame) else {
                    return false
                }
            }

            // 校验折叠分隔符水平归属
            let hiddenIsSpacer = hiddenFrame.width >= Self.spacerWidthThreshold
            if hiddenIsSpacer {
                guard hiddenFrame.maxX >= primaryMenuBarBounds.minX - 1,
                      hiddenFrame.maxX <= primaryMenuBarBounds.maxX + 1 else {
                    return false
                }
            } else {
                guard isCompactOnPrimary(hiddenFrame) else {
                    return false
                }
            }

            // 校验彻底隐藏分隔符水平归属：紧凑分隔符必须严格落在主屏水平范围内，绝不接受左/右副屏镜像
            if isAlwaysHiddenEnabled, let alwaysFrame = alwaysHiddenSeparatorFrame {
                let alwaysIsSpacer = alwaysFrame.width >= Self.spacerWidthThreshold
                if alwaysIsSpacer {
                    if hiddenIsSpacer {
                        // 全收起态：彻底隐藏宽 spacer 被推在折叠宽 spacer 左侧之外
                        guard alwaysFrame.maxX <= hiddenFrame.minX + 1 else {
                            return false
                        }
                    } else {
                        // 仅展开折叠区态：彻底隐藏宽 spacer 的右边缘须落在主屏范围内且位于折叠分隔符左侧
                        guard alwaysFrame.maxX >= primaryMenuBarBounds.minX - 1,
                              alwaysFrame.maxX <= hiddenFrame.minX + 1 else {
                            return false
                        }
                    }
                } else {
                    // 紧凑彻底隐藏分隔符（如 width = 20pt）绝不允许落在主屏水平边界之外（如左副屏 x = -120）
                    guard isCompactOnPrimary(alwaysFrame) else {
                        return false
                    }
                }
            }
        }

        return true
    }
}

/// 识别并归一化后的单个菜单栏图标项（拆分目标规则、实际分区与屏幕可见性三个独立状态）。
struct MenuBarItemSlot: Identifiable, Sendable, Hashable {
    /// 当次视图列表唯一 ID：单图标应用直接使用稳定 `ruleKey`；多图标应用附加实时 `windowID` 以防列表 ID 碰撞。
    let id: String
    /// 持久化规则键（应用级稳定键：`app:<bundleID>` 或 `owner:<ownerName>`），不依赖易互换的坐标序号。
    let ruleKey: String
    /// 当前会话中用于精确命中与复核的系统窗口号。
    let windowID: CGWindowID
    let ownerPID: pid_t
    let ownerName: String
    let bundleIdentifier: String?
    let displayName: String
    let bundlePath: String?
    let frame: CGRect
    /// 同一应用当前在主屏菜单栏的总图标数（> 1 时采用应用整组规则，避免坐标互换导致规则串位）。
    let siblingCount: Int
    /// 根据分隔符实时位置判定出的**实际分区**；若治理未开启或分隔符不可定位则为 `nil`（不猜测）。
    let actualSection: MenuBarSection?
    /// 图标当前的**真实屏幕可见性**。
    let visibility: MenuBarItemVisibility
    /// 系统固定不可移动项（如控制中心、时钟、Siri、Spotlight 等）。
    let isSystemFixed: Bool
    /// 是否为 SpaceGuard 自身状态栏图标（哨兵）。
    let isSpaceGuardItem: Bool
    /// 用户保存的**目标规则分区**（为空表示未设规则，保持现状）。
    var desiredSection: MenuBarSection?

    /// 是否为同应用多图标项（无稳定独立槽位 ID 时整组按应用规则治理）。
    var isMultiIconApp: Bool {
        siblingCount > 1
    }

    /// 是否允许用户通过治理界面设定目标分区。
    var isGovernable: Bool {
        !isSystemFixed && !isSpaceGuardItem
    }

    /// 兼容视图展示的有效分区（优先取实际分区；不可定位时按可见性安全展示）。
    var currentSection: MenuBarSection {
        actualSection ?? .visible
    }

    /// 界面三段按钮高亮的目标分区（已设规则优先显示规则，否则显示实际分区）。
    var effectiveTargetSection: MenuBarSection? {
        desiredSection ?? actualSection
    }

    /// 是否存在尚未生效的分区偏差（仅当实际分区可定位且与已存规则不一致时才标记）。
    var needsReconcile: Bool {
        guard isGovernable,
              let desiredSection,
              let actualSection else {
            return false
        }
        return desiredSection != actualSection
    }

    /// 生成稳定的应用级规则键（绝不使用易随拖动互换的 `#0/#1` 坐标序）。
    static func makeAppRuleKey(bundleIdentifier: String?, ownerName: String) -> String {
        if let bundleIdentifier, !bundleIdentifier.isEmpty {
            return "app:\(bundleIdentifier)"
        }
        let fallback = ownerName.isEmpty ? "unknown" : ownerName
        return "owner:\(fallback)"
    }
}

/// 拖拽与自动移动执行结果（区分普通失败、左键释放未确认熔断与释放后用户接管）。
enum MenuBarMoveOutcome: Sendable, Equatable {
    case moved
    /// 图标已移动且左键已释放，但在收尾等待期间检测到用户接管鼠标（批处理应立刻停止余下项）。
    case movedUserTookOver
    case alreadyInTargetSection
    case permissionRequired
    case itemNotMovable
    case separatorUnavailable
    case insufficientSafeSpace
    case sourceWindowMismatch
    case cancelledByUser
    /// 左键已按下但所有 mouseUp 尝试均失败，释放状态未知（必须立即熔断并禁止后续自动移动）。
    case mouseReleaseUnconfirmed
    case eventCreationFailed
    case verificationFailed(actualSection: MenuBarSection?)
}

/// 当前正在运行的串行治理事务状态。
enum MenuBarOperationPhase: Sendable, Equatable {
    case idle
    case moving(displayName: String)
    case batchReconciling(completed: Int, total: Int)
    /// 已请求取消，正在等待驱动释放鼠标与退出（释放完成前仍视为忙碌，禁止并发重入）。
    case cancelling

    var isBusy: Bool {
        self != .idle
    }
}

/// 治理页面顶部的轻量操作反馈提示。
struct MenuBarGovernanceFeedback: Sendable, Equatable {
    enum Tone: Sendable, Equatable {
        case info
        case success
        case warning
    }

    let tone: Tone
    let message: String
}
