import SpaceGuardCore
import SwiftUI

/// SpaceGuard 1.0 主窗口：总览、暴增雷达、软件卸载、残留清理与开发环境。
struct MainWindowView: View {
    @Bindable var shellState: AppShellState
    @Environment(\.colorScheme) private var colorScheme

    private var localization: LocalizationController {
        shellState.localization
    }

    var overviewPage: OverviewPage {
        OverviewPage(
            burstRadar: shellState.burstRadar,
            fdaChecker: shellState.fdaChecker,
            localization: localization,
            capacitySummary: shellState.sentinelState.capacitySummary,
            onUpdateCapacitySummary: { shellState.updateCapacitySummary($0) },
            onPresentFDAGuide: { shellState.presentFDAGuide(openSettingsImmediately: false) },
            onNavigate: { shellState.navigate(to: $0) }
        )
    }

    var body: some View {
        NavigationSplitView {
            SidebarView(shellState: shellState)
                .navigationSplitViewColumnWidth(min: 200, ideal: 225, max: 260)
        } detail: {
            Group {
                switch shellState.selectedDestination {
                case .overview:
                    overviewPage
                case .growth:
                    BurstRadarView(
                        session: shellState.burstRadar,
                        fdaChecker: shellState.fdaChecker,
                        localization: localization,
                        onOpenSettings: { shellState.isShowingSettings = true },
                        onPresentFDAGuide: { shellState.presentFDAGuide(openSettingsImmediately: true) }
                    )
                case .reclaim:
                    SpaceReclaimPage(localization: localization)
                case .uninstall:
                    InstalledAppsUninstallPage()
                case .leftovers:
                    AppLeftoverCleanupPage(localization: localization)
                case .clean:
                    DevEnvironmentManagerPage(localization: localization)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(SpaceGuardTheme.canvasBackground)
        }
        .tint(SpaceGuardTheme.brandTeal)
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    shellState.toggleLightDarkAppearance(currentColorScheme: colorScheme)
                } label: {
                    let effectiveDark = shellState.appearancePreference == .dark
                        || (shellState.appearancePreference == .system && colorScheme == .dark)
                    Label(
                        localization.effectiveLocaleIdentifier.hasPrefix("en")
                            ? (effectiveDark ? "Switch to Light Mode" : "Switch to Dark Mode")
                            : (effectiveDark ? "切换为浅色模式" : "切换为深色模式"),
                        systemImage: effectiveDark ? "sun.max.fill" : "moon.stars.fill"
                    )
                }
                .help(
                    localization.effectiveLocaleIdentifier.hasPrefix("en")
                        ? "Toggle Light / Dark Mode"
                        : "切换浅色 / 深色外观"
                )

                Button {
                    shellState.isShowingSettings = true
                } label: {
                    Label(localization.text("settings.button.open"), systemImage: "slider.horizontal.3")
                }
            }
        }
        .sheet(isPresented: $shellState.isShowingSettings) {
            SettingsView(shellState: shellState)
                .preferredColorScheme(shellState.appearancePreference.colorScheme)
        }
        .preferredColorScheme(shellState.appearancePreference.colorScheme)
        .environment(\.locale, localization.locale)
        .frame(minWidth: 840, minHeight: 560)
    }
}
