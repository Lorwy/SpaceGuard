import SwiftUI
import SpaceGuardCore

/// 主窗口左侧边栏：7 个固定导航视图 + 底部全盘空间状态条与 FDA 权限指示器。
struct SidebarView: View {
    @Bindable var shellState: AppShellState

    private var localization: LocalizationController {
        shellState.localization
    }

    var body: some View {
        let isEnglish = localization.effectiveLocaleIdentifier.hasPrefix("en")
        VStack(spacing: 0) {
            List(AppDestination.v1SidebarDestinations, selection: Binding(
                get: { shellState.selectedDestination },
                set: { destination in
                    if let destination {
                        shellState.navigate(to: destination)
                    }
                }
            )) { destination in
                Label(destination.v1DisplayTitle(isEnglish: isEnglish), systemImage: destination.symbolName)
                    .tag(destination)
            }
            .listStyle(.sidebar)

            Divider()

            VStack(alignment: .leading, spacing: 10) {
                diskStatusFooter
                fdaStatusFooter
            }
            .padding(12)
            .background(.regularMaterial)
        }
    }

    private var diskStatusFooter: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Image(systemName: "internaldrive")
                    .foregroundStyle(shellState.sentinelState.isLowSpaceWarning ? Color.orange : Color.secondary)
                Text(localization.text("sidebar.footer.space_label"))
                    .font(.caption.weight(.semibold))
                Spacer()
                Text(shellState.sentinelState.menuBarLabelText(using: localization))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(shellState.sentinelState.isLowSpaceWarning ? Color.orange : Color.secondary)
            }

            if let summary = shellState.sentinelState.capacitySummary {
                ProgressView(value: summary.usedRatio)
                    .tint(summary.isLowSpaceWarning ? .orange : .accentColor)
            } else {
                Text(localization.text("sidebar.footer.space_empty"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var fdaStatusFooter: some View {
        Button {
            shellState.fdaChecker.refresh()
            if shellState.fdaChecker.status != .granted {
                shellState.presentFDAGuide(openSettingsImmediately: true)
            } else {
                shellState.fdaChecker.openSystemSettings()
            }
        } label: {
            HStack(spacing: 6) {
                Image(
                    systemName: shellState.fdaChecker.status == .granted
                        ? "checkmark.seal.fill"
                        : "exclamationmark.triangle.fill"
                )
                .foregroundStyle(shellState.fdaChecker.status == .granted ? Color.green : Color.orange)

                VStack(alignment: .leading, spacing: 1) {
                    Text(localization.text("sidebar.footer.fda_label"))
                        .font(.caption.weight(.medium))
                    Text(localization.text(shellState.fdaChecker.statusTitleKey))
                        .font(.caption2)
                        .foregroundStyle(shellState.fdaChecker.status == .granted ? Color.green : Color.orange)
                }

                Spacer()
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
