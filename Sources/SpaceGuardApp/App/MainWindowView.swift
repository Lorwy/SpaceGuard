import SwiftUI
import SpaceGuardCore

/// SpaceGuard 主窗口：NavigationSplitView 7 视图骨架 + 只读详情占位与 FDA 引导。
struct MainWindowView: View {
    @Bindable var shellState: AppShellState

    private var localization: LocalizationController {
        shellState.localization
    }

    var overviewPage: OverviewPage {
        OverviewPage(
            monitor: shellState.directoryMonitor,
            volumeGrowth: shellState.volumeGrowth,
            fdaChecker: shellState.fdaChecker,
            localization: localization,
            capacitySummary: shellState.sentinelState.capacitySummary,
            onUpdateCapacitySummary: { shellState.updateCapacitySummary($0) },
            onOpenUninstall: { shellState.navigate(to: .uninstall) }
        ) { destination in
            shellState.navigate(to: destination.appDestination)
        }
    }

    var body: some View {
        NavigationSplitView {
            SidebarView(shellState: shellState)
                .navigationSplitViewColumnWidth(min: 220, ideal: 245, max: 290)
        } detail: {
            Group {
                switch shellState.selectedDestination {
                case .overview:
                    overviewPage
                case .radar:
                    SpaceRadarMapView(localization: localization, mode: .selectedDirectory)
                case .growth:
                    GrowthHistoryPage(
                        monitor: shellState.directoryMonitor,
                        fdaChecker: shellState.fdaChecker,
                        localization: localization
                    ).environment(shellState.volumeGrowth)
                case .clean:
                    CleanHostPage(
                        fdaChecker: shellState.fdaChecker,
                        localization: localization
                    )
                case .uninstall:
                    InstalledAppsUninstallPage()
                case .leftovers:
                    LeftoversReadOnlyHostPage(
                        fdaChecker: shellState.fdaChecker,
                        localization: localization
                    )
                case .operations:
                    OpsReadOnlyHostPage(
                        fdaChecker: shellState.fdaChecker,
                        localization: localization
                    )
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    shellState.isShowingSettings = true
                } label: {
                    Label(localization.text("settings.button.open"), systemImage: "gearshape")
                }
            }
        }
        .sheet(isPresented: $shellState.isShowingSettings) {
            SettingsView(shellState: shellState)
        }
        .environment(\.locale, localization.locale)
        .frame(minWidth: 840, minHeight: 560)
    }

    /// 按原主窗口规则判定是否需要展示本机 FDA 权限引导卡片（总览始终显示，其余页面在存在覆盖缺口时显示）。
    static func shouldShowFDAGuide(for destination: AppDestination, fdaChecker: FDAChecker) -> Bool {
        destination == .overview || fdaChecker.hasCoverageGap
    }
}
