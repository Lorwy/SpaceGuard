import AppKit
import Foundation
import Observation
import SpaceGuardCore
import SwiftUI

/// 主窗口左侧固定 7 个导航视图（对应立项方案 §3.1）。
enum AppDestination: String, CaseIterable, Identifiable, Sendable, Hashable {
    case overview
    case radar
    case growth
    case clean
    case uninstall
    case leftovers
    case operations

    var id: String { rawValue }

    /// SpaceGuard 1.0 主窗口精简侧边栏入口（总览、暴增雷达、软件卸载、残留清理、开发环境）。
    static let v1SidebarDestinations: [AppDestination] = [
        .overview,
        .growth,
        .uninstall,
        .leftovers,
        .clean
    ]

    /// 1.0 侧边栏展示标题。
    func v1DisplayTitle(isEnglish: Bool) -> String {
        switch self {
        case .overview:
            return isEnglish ? "Overview" : "总览"
        case .growth:
            return isEnglish ? "Burst Radar" : "暴增雷达"
        case .uninstall:
            return isEnglish ? "App Uninstaller" : "软件卸载"
        case .leftovers:
            return isEnglish ? "App Leftovers" : "残留清理"
        case .clean:
            return isEnglish ? "Dev Tools & CLI" : "开发环境"
        default:
            return rawValue
        }
    }

    /// 1.0 侧边栏专用清晰图标。
    var v1SymbolName: String {
        switch self {
        case .overview: return "gauge.with.dots.needle.33percent"
        case .growth: return "waveform.path.ecg"
        case .uninstall: return "trash.slash"
        case .leftovers: return "sparkles.rectangle.stack"
        case .clean: return "terminal"
        default: return symbolName
        }
    }

    /// 导航标题多语言 Key。
    var titleKey: String { "nav.\(rawValue).title" }

    /// 导航副标题多语言 Key。
    var subtitleKey: String { "nav.\(rawValue).subtitle" }

    /// 只读占位骨架说明多语言 Key。
    var placeholderKey: String { "nav.\(rawValue).placeholder" }

    /// 对应的 SF Symbols 图标名。
    var symbolName: String {
        switch self {
        case .overview:
            return "gauge.with.dots.needle.33percent"
        case .radar:
            return "square.grid.3x3.topleft.filled"
        case .growth:
            return "chart.line.uptrend.xyaxis"
        case .clean:
            return "shippingbox"
        case .uninstall:
            return "trash.slash"
        case .leftovers:
            return "magnifyingglass.circle"
        case .operations:
            return "doc.on.doc"
        }
    }
}

/// 卷容量只读摘要（由外部扫描引擎注入，未注入时处于未扫描空态）。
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
        guard totalBytes > 0 else {
            return 0
        }
        return min(max(Double(usedBytes) / Double(totalBytes), 0), 1)
    }

    /// 格式化可用空间显示文本（例如 `42.6 GB`）。
    func formattedAvailableSpace(locale: Locale = Locale(identifier: "en_US_POSIX")) -> String {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useGB, .useTB, .useMB]
        formatter.countStyle = .file
        formatter.includesUnit = true
        formatter.isAdaptive = true
        let raw = formatter.string(fromByteCount: Int64(clamping: availableBytes))
        _ = locale
        return raw
    }
}

/// 暴涨目录摘要条目（仅用于只读展示）。
struct BurstDirectoryEntry: Identifiable, Sendable, Hashable {
    let id: String
    let path: String
    let deltaBytes: UInt64
    let processName: String?
}

/// 顶部菜单栏只读哨兵状态。
struct MenuBarSentinelState: Sendable, Hashable {
    var capacitySummary: DiskCapacitySummary?
    var topBurstDirectories: [BurstDirectoryEntry]
    var isRadarPaused: Bool

    init(
        capacitySummary: DiskCapacitySummary? = nil,
        topBurstDirectories: [BurstDirectoryEntry] = [],
        isRadarPaused: Bool = false
    ) {
        self.capacitySummary = capacitySummary
        self.topBurstDirectories = topBurstDirectories
        self.isRadarPaused = isRadarPaused
    }

    /// 是否处于低空间预警状态。
    var isLowSpaceWarning: Bool {
        capacitySummary?.isLowSpaceWarning ?? false
    }

    /// 菜单栏常驻标签显示的可用空间文本（未扫描时显示 `--`）。
    @MainActor
    func menuBarLabelText(using localization: LocalizationController) -> String {
        guard let summary = capacitySummary else {
            return localization.text("menubar.label.empty")
        }
        return summary.formattedAvailableSpace(locale: localization.locale)
    }
}

/// 主窗口与菜单栏共享的全局外壳状态（全部支持注入初始状态以便单测验收）。
@MainActor
@Observable
final class AppShellState {
    let radarPreferences: RadarPreferences
    let burstRadar: BurstRadarMonitorSession
    let volumeGrowth: VolumeGrowthSession
    let directoryMonitor: SelectedDirectoryMonitor
    var selectedDestination: AppDestination
    var isShowingSettings: Bool
    var sentinelState: MenuBarSentinelState
    let localization: LocalizationController
    let fdaChecker: FDAChecker
    let fdaGuideController: FDAFloatingGuideWindowController
    private(set) var appearancePreference: AppAppearancePreference
    private let appearanceStore: any AppearancePreferenceStore
    private var didTriggerLaunchResume = false

    init(
        radarPreferences: RadarPreferences = RadarPreferences(),
        burstRadar: BurstRadarMonitorSession? = nil,
        directoryMonitor: SelectedDirectoryMonitor = SelectedDirectoryMonitor(),
        volumeGrowth: VolumeGrowthSession = VolumeGrowthSession(),
        selectedDestination: AppDestination = .overview,
        isShowingSettings: Bool = false,
        sentinelState: MenuBarSentinelState = MenuBarSentinelState(),
        localization: LocalizationController = LocalizationController(),
        fdaChecker: FDAChecker = FDAChecker(),
        fdaGuideController: FDAFloatingGuideWindowController = FDAFloatingGuideWindowController(),
        appearanceStore: any AppearancePreferenceStore = UserDefaultsAppearanceStore()
    ) {
        self.radarPreferences = radarPreferences
        self.burstRadar = burstRadar ?? BurstRadarMonitorSession(preferences: radarPreferences)
        self.directoryMonitor = directoryMonitor
        self.volumeGrowth = volumeGrowth
        self.selectedDestination = selectedDestination
        self.isShowingSettings = isShowingSettings
        self.sentinelState = sentinelState
        self.localization = localization
        self.fdaChecker = fdaChecker
        self.fdaGuideController = fdaGuideController
        self.appearanceStore = appearanceStore
        self.appearancePreference = appearanceStore.loadAppearance()
    }

    /// 切换应用外观模式（跟随系统 / 浅色 / 深色）并持久化，同时同步原生窗口标题栏与面板外观。
    func setAppearancePreference(_ preference: AppAppearancePreference, applyToApplication: Bool = true) {
        appearancePreference = preference
        appearanceStore.saveAppearance(preference)
        if applyToApplication {
            applyCurrentAppearanceToApplication()
        }
    }

    /// 工具栏快捷切换白天 ↔ 黑夜模式（跟随系统时根据当前实际外观切到相反色系）。
    func toggleLightDarkAppearance(currentColorScheme: ColorScheme? = nil) {
        switch appearancePreference {
        case .light:
            setAppearancePreference(.dark)
        case .dark:
            setAppearancePreference(.light)
        case .system:
            if currentColorScheme == .dark {
                setAppearancePreference(.light)
            } else {
                setAppearancePreference(.dark)
            }
        }
    }

    /// 将当前已保存的外观偏好应用到 `NSApp`（使窗口标题栏、面板与菜单栏弹窗一致）。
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

    /// App 启动时最多执行一次单目录续跑复核；未勾选记忆时保持空闲且零遍历。
    func performLaunchResumeIfNeeded() async {
        guard !didTriggerLaunchResume else { return }
        didTriggerLaunchResume = true
        await directoryMonitor.resumeIfRemembered()
    }

    /// 切换当前主窗口导航视图。
    func navigate(to destination: AppDestination) {
        selectedDestination = destination
    }

    /// 切换后台写入雷达暂停状态（只读占位绑定）。
    func toggleRadarPaused() {
        sentinelState.isRadarPaused.toggle()
    }

    /// 注入或更新容量摘要（用于测试或后续 Phase 扫描结果对接）。
    func updateCapacitySummary(_ summary: DiskCapacitySummary?) {
        sentinelState.capacitySummary = summary
    }
}
