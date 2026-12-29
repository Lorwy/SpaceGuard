import AppKit
import Foundation
import Observation
import SpaceGuardCore
import SwiftUI

/// SpaceGuard 1.0 主窗口 7 大核心导航视图。
enum AppDestination: String, CaseIterable, Identifiable, Sendable, Hashable {
    case overview
    case growth
    case reclaim
    case uninstall
    case leftovers
    case clean
    case menuBar

    var id: String { rawValue }

    /// 1.0 侧边栏展示顺序（保留别名以兼容已有测试）。
    static let v1SidebarDestinations: [AppDestination] = allCases

    /// 1.0 侧边栏展示标题键（统一由 `Localizable.xcstrings` 提供）。
    var sidebarTitleKey: String { "sidebar.nav.\(rawValue)" }

    /// 1.0 侧边栏图标。
    var v1SymbolName: String {
        switch self {
        case .overview: return "gauge.with.dots.needle.33percent"
        case .growth: return "waveform.path.ecg"
        case .reclaim: return "externaldrive.badge.minus"
        case .uninstall: return "trash.slash"
        case .leftovers: return "sparkles.rectangle.stack"
        case .clean: return "terminal"
        case .menuBar: return "menubar.rectangle"
        }
    }

    var titleKey: String { "nav.\(rawValue).title" }
}

/// 卷容量只读摘要。
struct DiskCapacitySummary: Sendable, Hashable {
    let totalBytes: UInt64
    let availableBytes: UInt64
    let usedBytes: UInt64
    let warningThresholdBytes: UInt64

    init(
        totalBytes: UInt64,
        availableBytes: UInt64,
        usedBytes: UInt64,
        warningThresholdBytes: UInt64 = 20 * 1_000_000_000
    ) {
        self.totalBytes = totalBytes
        self.availableBytes = availableBytes
        self.usedBytes = usedBytes
        self.warningThresholdBytes = warningThresholdBytes
    }

    /// 可用空间是否低于预警阈值。
    var isLowSpaceWarning: Bool {
        availableBytes < warningThresholdBytes
    }

    /// 使用字节比率（`0.0 ... 1.0`）。
    var usedRatio: Double {
        guard totalBytes > 0 else { return 0 }
        return min(max(Double(usedBytes) / Double(totalBytes), 0), 1)
    }

    /// 格式化可用空间显示文本（例如 `42.6 GB`）。
    func formattedAvailableSpace(locale: Locale = Locale(identifier: "en_US_POSIX")) -> String {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useGB, .useTB, .useMB]
        formatter.countStyle = .file
        formatter.includesUnit = true
        formatter.isAdaptive = true
        _ = locale
        return formatter.string(fromByteCount: Int64(clamping: availableBytes))
    }
}

/// 顶部菜单栏轻量状态。
struct MenuBarSentinelState: Sendable, Hashable {
    var capacitySummary: DiskCapacitySummary?

    init(capacitySummary: DiskCapacitySummary? = nil) {
        self.capacitySummary = capacitySummary
    }

    var isLowSpaceWarning: Bool {
        capacitySummary?.isLowSpaceWarning ?? false
    }

    @MainActor
    func menuBarLabelText(using localization: LocalizationController) -> String {
        guard let summary = capacitySummary else {
            return localization.text("menubar.label.empty")
        }
        return summary.formattedAvailableSpace(locale: localization.locale)
    }
}

/// 主窗口与菜单栏共享的全局外壳状态（轻量、低内存、无闲置子系统）。
@MainActor
@Observable
final class AppShellState {
    let radarPreferences: RadarPreferences
    let burstRadar: BurstRadarMonitorSession
    let spaceReclaim: SpaceReclaimController
    let menuBarGovernance: MenuBarGovernanceController
    let worktreePreferences: WorktreePreferences
    let worktreeMonitor: WorktreeMonitorController
    var selectedDestination: AppDestination
    var devEnvironmentSection: DevEnvironmentSection
    var isShowingSettings: Bool
    var sentinelState: MenuBarSentinelState
    let localization: LocalizationController
    let fdaChecker: FDAChecker
    let fdaGuideController: FDAFloatingGuideWindowController
    /// 由主场景或状态栏场景注入的单实例打开主窗口动作。
    var openMainWindowHandler: (@MainActor () -> Void)?
    private(set) var appearancePreference: AppAppearancePreference
    private let appearanceStore: any AppearancePreferenceStore

    init(
        radarPreferences: RadarPreferences = RadarPreferences(),
        burstRadar: BurstRadarMonitorSession? = nil,
        spaceReclaim: SpaceReclaimController? = nil,
        menuBarGovernance: MenuBarGovernanceController? = nil,
        worktreePreferences: WorktreePreferences = WorktreePreferences(),
        worktreeMonitor: WorktreeMonitorController? = nil,
        selectedDestination: AppDestination = .overview,
        devEnvironmentSection: DevEnvironmentSection = .tools,
        isShowingSettings: Bool = false,
        sentinelState: MenuBarSentinelState = MenuBarSentinelState(),
        localization: LocalizationController = LocalizationController(),
        fdaChecker: FDAChecker = FDAChecker(),
        fdaGuideController: FDAFloatingGuideWindowController = FDAFloatingGuideWindowController(),
        appearanceStore: any AppearancePreferenceStore = UserDefaultsAppearanceStore()
    ) {
        self.radarPreferences = radarPreferences
        self.burstRadar = burstRadar ?? BurstRadarMonitorSession(preferences: radarPreferences)
        self.spaceReclaim = spaceReclaim ?? SpaceReclaimController()
        let resolvedGovernance = menuBarGovernance ?? MenuBarGovernanceController(localization: localization)
        self.menuBarGovernance = resolvedGovernance
        self.worktreePreferences = worktreePreferences
        self.worktreeMonitor = worktreeMonitor ?? WorktreeMonitorController(preferences: worktreePreferences)
        self.selectedDestination = selectedDestination
        self.devEnvironmentSection = devEnvironmentSection
        self.isShowingSettings = isShowingSettings
        self.sentinelState = sentinelState
        self.localization = localization
        self.fdaChecker = fdaChecker
        self.fdaGuideController = fdaGuideController
        self.appearanceStore = appearanceStore
        self.appearancePreference = appearanceStore.loadAppearance()

        resolvedGovernance.onRequestOpenGovernancePage = { [weak self] in
            self?.openMainWindow(navigatingTo: .menuBar)
        }
    }

    /// 切换应用外观模式（跟随系统 / 浅色 / 深色）并持久化，同时同步原生窗口标题栏与面板外观。
    func setAppearancePreference(_ preference: AppAppearancePreference, applyToApplication: Bool = true) {
        appearancePreference = preference
        appearanceStore.saveAppearance(preference)
        if applyToApplication {
            applyCurrentAppearanceToApplication()
        }
    }

    /// 工具栏快捷切换白天 ↔ 黑夜模式。
    func toggleLightDarkAppearance(currentColorScheme: ColorScheme? = nil) {
        switch appearancePreference {
        case .light:
            setAppearancePreference(.dark)
        case .dark:
            setAppearancePreference(.light)
        case .system:
            setAppearancePreference(currentColorScheme == .dark ? .light : .dark)
        }
    }

    /// 将当前已保存的外观偏好应用到 `NSApp`。
    func applyCurrentAppearanceToApplication() {
        NSApp?.appearance = appearancePreference.nsAppearance
    }

    /// 弹出置顶悬浮的完全磁盘访问权限引导窗（支持直接把 SpaceGuard 图标拖入系统设置）。
    func presentFDAGuide(openSettingsImmediately: Bool = false) {
        fdaGuideController.show(
            fdaChecker: fdaChecker,
            localization: localization,
            openSettingsImmediately: openSettingsImmediately
        )
    }

    /// 切换当前主窗口导航视图。
    func navigate(to destination: AppDestination) {
        selectedDestination = destination
    }

    /// 切换导航并单实例前置/打开主窗口（供状态栏快捷菜单与哨兵入口调用）。
    func openMainWindow(navigatingTo destination: AppDestination) {
        selectedDestination = destination
        if let openMainWindowHandler {
            openMainWindowHandler()
        } else {
            SpaceGuardApp.focusExistingMainWindowIfPresent()
        }
    }

    /// 一键直达「开发环境 → Git Worktree」治理子页。
    func navigateToWorktrees() {
        devEnvironmentSection = .worktrees
        selectedDestination = .clean
    }

    /// 更新磁盘容量摘要。
    func updateCapacitySummary(_ summary: DiskCapacitySummary?) {
        sentinelState.capacitySummary = summary
    }
}
