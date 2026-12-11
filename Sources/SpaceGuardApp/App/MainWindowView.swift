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
                        fdaChecker: shellState.fdaChecker,
                        localization: localization
                    ) { destination in
                        shellState.navigate(to: destination.appDestination)
                    }
                case .radar:
                    SpaceRadarMapView(localization: localization, mode: .selectedDirectory)
                case .growth:
                    GrowthExamplePage(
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
                default:
                    detailContent(for: shellState.selectedDestination)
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

    private func detailContent(for destination: AppDestination) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack(alignment: .center, spacing: 12) {
                    Image(systemName: destination.symbolName)
                        .font(.title2)
                        .foregroundStyle(.tint)
                        .frame(width: 36, height: 36)
                        .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))

                    VStack(alignment: .leading, spacing: 2) {
                        Text(localization.text(destination.titleKey))
                            .font(.title2.bold())
                        Text(localization.text(destination.subtitleKey))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }

                if Self.shouldShowFDAGuide(for: destination, fdaChecker: shellState.fdaChecker) {
                    FDAGuideCard(
                        fdaChecker: shellState.fdaChecker,
                        localization: localization
                    )
                }

                VStack(alignment: .leading, spacing: 10) {
                    if destination == .clean {
                        SelectedDirectoryDedupeView(isEnglish: localization.effectiveLocaleIdentifier == "en")
                    } else {
                        Text(localization.text(destination.placeholderKey))
                            .font(.body)
                    }

                    HStack(spacing: 8) {
                        Image(systemName: "eye.fill")
                            .foregroundStyle(.secondary)
                        Text(localization.text("app.readonly.notice"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 12))
            }
            .padding(24)
        }
    }
}
