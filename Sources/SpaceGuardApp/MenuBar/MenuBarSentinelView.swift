import AppKit
import SwiftUI

/// 顶部菜单栏常驻图标与可用空间文本（只读状态，低空间预警自动高亮）。
struct MenuBarLabelView: View {
    let shellState: AppShellState

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: shellState.sentinelState.isLowSpaceWarning ? "externaldrive.badge.exclamationmark" : "internaldrive")
                .foregroundStyle(shellState.sentinelState.isLowSpaceWarning ? Color.orange : Color.primary)
            Text(shellState.sentinelState.menuBarLabelText(using: shellState.localization))
                .monospacedDigit()
                .foregroundStyle(shellState.sentinelState.isLowSpaceWarning ? Color.orange : Color.primary)
        }
    }
}

/// 顶部菜单栏下拉快捷面板（严格只读，无任何删除入口）。
struct MenuBarSentinelView: View {
    @Bindable var shellState: AppShellState
    @Environment(\.openWindow) private var openWindow

    private var localization: LocalizationController {
        shellState.localization
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            headerSection
            Divider()
            distributionSection
            Divider()
            burstDirectoriesSection
            Divider()
            let monitor = shellState.directoryMonitor
            let english = localization.effectiveLocaleIdentifier.hasPrefix("en")
            Text(monitor.status(english: english)).font(.callout)
            HStack {
                Button(english ? "View growth" : "查看增长") {
                    monitor.reveal()
                    shellState.navigate(to: .growth)
                    openWindow(id: SpaceGuardApp.mainWindowID)
                    NSApplication.shared.activate(ignoringOtherApps: true)
                }
                if monitor.active {
                    Button(english ? "Stop monitoring" : "停止监控") { monitor.stop() }
                }
            }
            if !monitor.active { radarSection }
            Divider()
            footerActions
        }
        .padding(14)
        .frame(width: 320)
        .environment(\.locale, localization.locale)
    }

    private var headerSection: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(localization.text("menubar.title"))
                    .font(.headline)
                Text(localization.text("app.readonly.badge"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Text(shellState.sentinelState.menuBarLabelText(using: localization))
                .font(.title3.bold().monospacedDigit())
                .foregroundStyle(shellState.sentinelState.isLowSpaceWarning ? Color.orange : Color.primary)
        }
    }

    private var distributionSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(localization.text("menubar.distribution.title"))
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            if let summary = shellState.sentinelState.capacitySummary {
                ProgressView(value: summary.usedRatio)
                    .tint(summary.isLowSpaceWarning ? .orange : .accentColor)

                if summary.isLowSpaceWarning {
                    Label(localization.text("menubar.warning.low_space"), systemImage: "exclamationmark.triangle.fill")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                }
            } else {
                Text(localization.text("menubar.distribution.empty"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var burstDirectoriesSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(localization.text("menubar.burst.title"))
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            if shellState.sentinelState.topBurstDirectories.isEmpty {
                Text(localization.text("menubar.burst.empty"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(shellState.sentinelState.topBurstDirectories.prefix(3)) { entry in
                    HStack {
                        Text(entry.path)
                            .font(.caption)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                        if let process = entry.processName {
                            Text(process)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
    }

    struct RadarControls {
        let statusText: String
        let pauseTitle: String
        let isPaused: Binding<Bool>
        let canPause: Bool
    }

    var radarControls: RadarControls {
        RadarControls(
            // 菜单尚未接入采集服务：旧的展示布尔不是运行或暂停证据。
            statusText: localization.text("menubar.radar.not_enabled"),
            pauseTitle: localization.text("menubar.radar.toggle"),
            isPaused: .constant(false),
            canPause: false
        )
    }

    private var radarSection: some View {
        let controls = radarControls
        return VStack(alignment: .leading, spacing: 6) {
            Text(controls.statusText)
                .font(.caption)
                .foregroundStyle(.secondary)

            Toggle(controls.pauseTitle, isOn: controls.isPaused)
                .toggleStyle(.switch)
                .controlSize(.small)
                .disabled(!controls.canPause)
        }
    }

    private var footerActions: some View {
        HStack {
            Button(localization.text("menubar.action.open_main")) {
                openWindow(id: SpaceGuardApp.mainWindowID)
                NSApplication.shared.activate(ignoringOtherApps: true)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)

            Button(localization.text("menubar.action.recheck_fda")) {
                shellState.fdaChecker.refresh()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            Spacer()

            Button(localization.text("menubar.action.quit")) {
                NSApplication.shared.terminate(nil)
            }
            .buttonStyle(.plain)
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }
}
