import SwiftUI
import SpaceGuardCore

/// SpaceGuard 主窗口：NavigationSplitView 7 视图骨架 + 只读详情占位与 FDA 引导。
struct MainWindowView: View {
    @Bindable var shellState: AppShellState

    private var localization: LocalizationController {
        shellState.localization
    }

    var body: some View {
        NavigationSplitView {
            SidebarView(shellState: shellState)
                .navigationSplitViewColumnWidth(min: 220, ideal: 245, max: 290)
        } detail: {
            Group {
                switch shellState.selectedDestination {
                case .overview:
                    OverviewExamplePage(
                        monitor: shellState.directoryMonitor,
                        fdaChecker: shellState.fdaChecker,
                        localization: localization
                    ) { destination in
                        shellState.navigate(to: destination.appDestination)
                    }
                case .radar:
                    SpaceRadarMapView(localization: localization, mode: .selectedDirectory)
                case .growth:
                    GrowthExamplePage(
                        monitor: shellState.directoryMonitor,
                        fdaChecker: shellState.fdaChecker,
                        localization: localization
                    )
                case .clean:
                    CleanReadOnlyHostPage(
                        fdaChecker: shellState.fdaChecker,
                        localization: localization
                    )
                case .uninstall:
                    SelectedLocalAppPreviewPage()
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
                Text(localization.text("app.readonly.badge"))
                    .font(.caption.weight(.medium))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color.secondary.opacity(0.14), in: Capsule())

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
