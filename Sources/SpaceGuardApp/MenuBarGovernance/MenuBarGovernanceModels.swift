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

/// 状态栏治理持久化配置与规则。
struct MenuBarGovernanceSettings: Codable, Sendable, Equatable {
    static let allowedAutoHideDelayRange: ClosedRange<Int> = 3...60
    static let defaultAutoHideDelaySeconds = 6

    /// 是否开启状态栏治理（关闭后立即移除分隔符并恢复全部图标显示）。
    var isEnabled: Bool
    /// 是否启用「彻底隐藏区」分隔符。
    var isAlwaysHiddenSectionEnabled: Bool
    /// 展开折叠区后是否按延迟自动收起。
    var autoHideEnabled: Bool
    /// 自动收起延迟秒数（3–60 秒）。
    var autoHideDelaySeconds: Int
    /// 已授权辅助功能时，是否在扫描发现偏离规则时自动触发归位。
    var autoReconcileEnabled: Bool
    /// 用户保存的目标分区规则：`slotKey -> MenuBarSection`。
    var rules: [String: MenuBarSection]

    init(
        isEnabled: Bool = true,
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
        self.rules = rules
    }

    static func clampedDelay(_ seconds: Int) -> Int {
        min(max(seconds, allowedAutoHideDelayRange.lowerBound), allowedAutoHideDelayRange.upperBound)
    }
}

/// 状态栏治理配置存储协议（生产用 `UserDefaults`，单测可注入内存替身）。
protocol MenuBarGovernancePreferencesStore: Sendable {
    func load() -> MenuBarGovernanceSettings
    func save(_ settings: MenuBarGovernanceSettings)
}

/// 基于 `UserDefaults` 的状态栏治理配置持久化实现。
struct UserDefaultsMenuBarGovernanceStore: MenuBarGovernancePreferencesStore {
    private let key = "spaceguard.menubar.governance.settings.v1"

    func load() -> MenuBarGovernanceSettings {
        guard let data = UserDefaults.standard.data(forKey: key),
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

/// SpaceGuard 治理控制项在屏幕上的实时窗口号与坐标（Quartz 坐标系）。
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

    /// 彻底隐藏分隔符是否位于折叠分隔符的正确左侧（或尚未启用彻底隐藏分隔符）。
    var isSeparatorOrderValid: Bool {
        guard let hidden = hiddenSeparatorFrame,
              let alwaysHidden = alwaysHiddenSeparatorFrame else {
            return true
        }
        return alwaysHidden.maxX <= hidden.maxX + 1
    }
}

/// 识别并归一化后的单个菜单栏图标槽位。
struct MenuBarItemSlot: Identifiable, Sendable, Hashable {
    /// 稳定规则键（例如 `com.example.app#0`），同一应用多图标按从右到左顺序编号。
    let id: String
    let windowID: CGWindowID
    let ownerPID: pid_t
    let ownerName: String
    let bundleIdentifier: String?
    let displayName: String
    let bundlePath: String?
    let frame: CGRect
    /// 同一应用内按从右到左的 0-based 序号。
    let slotIndex: Int
    /// 同一应用当前总图标数（大于 1 时界面补充展示槽位序号）。
    let siblingCount: Int
    /// 根据分隔符实时位置判定出的当前实际分区。
    let currentSection: MenuBarSection
    /// 系统固定不可移动项（如控制中心、时钟、Siri、Spotlight 等）。
    let isSystemFixed: Bool
    /// 是否为 SpaceGuard 自身状态栏图标（哨兵）。
    let isSpaceGuardItem: Bool
    /// 用户保存的期望目标分区（为空表示跟随当前现状）。
    var desiredSection: MenuBarSection?

    /// 是否允许用户通过治理界面修改目标分区。
    var isGovernable: Bool {
        !isSystemFixed && !isSpaceGuardItem
    }

    /// 目标分区（未设规则时默认为当前实际分区）。
    var effectiveTargetSection: MenuBarSection {
        desiredSection ?? currentSection
    }

    /// 是否存在尚未归位的分区偏差。
    var needsReconcile: Bool {
        guard isGovernable, let desiredSection else { return false }
        return desiredSection != currentSection
    }

    /// 生成稳定的槽位规则键。
    static func makeSlotKey(bundleIdentifier: String?, ownerName: String, slotIndex: Int) -> String {
        let base: String
        if let bundleIdentifier, !bundleIdentifier.isEmpty {
            base = bundleIdentifier
        } else {
            base = ownerName.isEmpty ? "unknown" : ownerName
        }
        return "\(base)#\(slotIndex)"
    }
}

/// 方案 B 自动移动图标的执行结果。
enum MenuBarMoveOutcome: Sendable, Equatable {
    case moved
    case alreadyInTargetSection
    case permissionRequired
    case itemNotMovable
    case separatorUnavailable
    case targetOutOfVisibleBounds
    case sourceWindowMismatch
    case eventCreationFailed
    case verificationFailed(actualSection: MenuBarSection)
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
