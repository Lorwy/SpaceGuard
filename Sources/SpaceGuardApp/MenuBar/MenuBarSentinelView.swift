import AppKit
import SwiftUI

/// 顶部菜单栏常驻图标与可用空间文本（低空间预警自动高亮）。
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

/// 顶部菜单栏精简下拉面板（展示启动盘余量、暴增雷达状态与单实例唤起主窗口）。
struct MenuBarSentinelView: View {
    @Bindable var shellState: AppShellState
    @Environment(\.openWindow) private var openWindow

    private var localization: LocalizationController {
        shellState.localization
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            headerSection
            distributionSection
            burstRadarSection
            menuBarGovernanceSection
            if shellState.worktreeMonitor.shouldShowGuardianReminder(),
               let summary = shellState.worktreeMonitor.guardianSummary {
                worktreeGuardianRow(summary)
            }
            Divider().opacity(0.45)
            footerActions
        }
        .padding(14)
        .frame(width: 312)
        .environment(\.locale, localization.locale)
        .onAppear {
            shellState.openMainWindowHandler = {
                SpaceGuardApp.focusOrOpenMainWindow(openWindow: openWindow)
            }
        }
    }

    private var headerSection: some View {
        let isLow = shellState.sentinelState.isLowSpaceWarning
        return HStack(alignment: .center, spacing: 10) {
            FreshAppIconMark(size: 30)
            Text("SpaceGuard")
                .font(.system(.headline, design: .rounded, weight: .bold))
            Spacer()
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(shellState.sentinelState.menuBarLabelText(using: localization))
                    .font(.system(.title3, design: .rounded, weight: .bold))
                    .monospacedDigit()
                    .foregroundStyle(isLow ? SpaceGuardTheme.alertCoral : SpaceGuardTheme.brandTeal)
                Text(localization.text("menubar.free_suffix"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var distributionSection: some View {
        FreshCard(padding: 11, cornerRadius: 11) {
            VStack(alignment: .leading, spacing: 7) {
                if let summary = shellState.sentinelState.capacitySummary {
                    let usedPct = Int((summary.usedRatio * 100).rounded())
                    HStack {
                        Text(localization.text("menubar.startup_disk"))
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text("\(ByteFormatters.formatBytes(Int64(clamping: summary.usedBytes))) / \(ByteFormatters.formatBytes(Int64(clamping: summary.totalBytes))) (\(usedPct)%)")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }

                    FreshCapacityBar(
                        ratio: summary.usedRatio,
                        isWarning: summary.isLowSpaceWarning,
                        height: 8
                    )

                    if summary.isLowSpaceWarning {
                        Label(localization.text("menubar.warning.low_space"), systemImage: "exclamationmark.triangle.fill")
                            .font(.caption2)
                            .foregroundStyle(SpaceGuardTheme.alertCoral)
                    }
                } else {
                    Text(localization.text("menubar.distribution.empty"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var burstRadarSection: some View {
        let radar = shellState.burstRadar
        let hasAlerts = !(radar.summary?.burstAlerts.isEmpty ?? true)
        return FreshCard(
            padding: 11,
            cornerRadius: 11,
            tint: hasAlerts ? SpaceGuardTheme.alertCoral : nil
        ) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "waveform.path.ecg")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(hasAlerts ? SpaceGuardTheme.alertCoral : SpaceGuardTheme.brandSky)
                    Text(localization.text("menubar.radar.title"))
                        .font(.caption.weight(.semibold))
                    Text(localization.text("menubar.radar.meta", "\(radar.preferences.maxDepth)", "\(radar.preferences.burstThresholdMB)"))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.tertiary)
                    Spacer()
                    FreshPillBadge(
                        title: radar.isRunning
                            ? (radar.phase == .paused
                                ? localization.text("radar.status.paused")
                                : (radar.deferredDueToHighLoad
                                    ? localization.text("menubar.radar.status_waiting")
                                    : localization.text("radar.status.active")))
                            : localization.text("radar.status.idle"),
                        color: radar.isRunning
                            ? (radar.phase == .paused || radar.deferredDueToHighLoad ? SpaceGuardTheme.warmAmber : SpaceGuardTheme.healthyGreen)
                            : .secondary
                    )
                }

                if radar.isRunning, let summary = radar.summary {
                    HStack {
                        Text(localization.text("radar.metric.volume_delta"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(ByteFormatters.formatDeltaBytes(summary.rootNetBytes))
                            .font(.caption.bold().monospacedDigit())
                            .foregroundStyle(summary.rootNetBytes >= radar.preferences.burstThresholdBytes ? SpaceGuardTheme.alertCoral : .primary)
                    }
                    if summary.topThreeGrowing.isEmpty {
                        Text(localization.text("menubar.radar.empty_growing"))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    } else {
                        VStack(spacing: 4) {
                            ForEach(summary.topThreeGrowing) { item in
                                HStack(spacing: 6) {
                                    Image(systemName: item.isBurstAlert ? "flame.fill" : "folder.fill")
                                        .font(.caption2)
                                        .foregroundStyle(item.isBurstAlert ? SpaceGuardTheme.alertCoral : SpaceGuardTheme.brandSky)
                                    Text(verbatim: item.displayPath)
                                        .font(.caption2.monospaced())
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                    Spacer()
                                    Text(verbatim: ByteFormatters.formatDeltaBytes(item.deltaBytes))
                                        .font(.caption2.monospacedDigit().bold())
                                        .foregroundStyle(item.isBurstAlert ? SpaceGuardTheme.alertCoral : .primary)
                                }
                            }
                        }
                    }
                } else if radar.isBusyScanning {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.mini)
                        Text(localization.text("menubar.radar.baselining", "\(radar.visitedEntries)"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Text(localization.text("menubar.radar.idle_hint"))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                HStack {
                    if !radar.isRunning {
                        Button {
                            radar.start()
                        } label: {
                            Label(localization.text("menubar.radar.action_start"), systemImage: "play.fill")
                        }
                        .buttonStyle(.fresh(.primary, size: .compact))
                    } else if radar.phase == .paused {
                        Button {
                            radar.resume()
                        } label: {
                            Label(localization.text("radar.action.resume"), systemImage: "play.fill")
                        }
                        .buttonStyle(.fresh(.primary, size: .compact))
                    } else {
                        Button {
                            radar.pause()
                        } label: {
                            Label(localization.text("menubar.radar.action_pause"), systemImage: "pause.fill")
                        }
                        .buttonStyle(.fresh(.secondary, size: .compact))
                    }
                    Spacer()
                }
            }
        }
    }

    private var menuBarGovernanceSection: some View {
        let gov = shellState.menuBarGovernance
        let totalHidden = gov.hiddenCount + gov.alwaysHiddenCount
        return FreshCard(padding: 10, cornerRadius: 11) {
            HStack(spacing: 8) {
                Image(systemName: "menubar.rectangle")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(gov.settings.isEnabled ? SpaceGuardTheme.brandTeal : .secondary)

                VStack(alignment: .leading, spacing: 2) {
                    Text(localization.text("menubar_gov.sentinel.title"))
                        .font(.caption.weight(.semibold))
                    Text(
                        gov.settings.isEnabled
                            ? localization.text("menubar_gov.sentinel.summary", "\(totalHidden)")
                            : localization.text("menubar_gov.status.paused")
                    )
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                }

                Spacer(minLength: 4)

                if gov.settings.isEnabled {
                    Button(
                        localization.text(
                            gov.visualState == .collapsed
                                ? "menubar_gov.sentinel.action_expand"
                                : "menubar_gov.sentinel.action_collapse"
                        )
                    ) {
                        gov.toggleHiddenSection()
                    }
                    .buttonStyle(.fresh(.secondary, size: .mini))
                }

                Button(localization.text("menubar_gov.sentinel.action_manage")) {
                    shellState.navigate(to: .menuBar)
                    SpaceGuardApp.focusOrOpenMainWindow(openWindow: openWindow)
                }
                .buttonStyle(.fresh(.tinted(SpaceGuardTheme.brandTeal), size: .mini))
            }
        }
    }

    private func worktreeGuardianRow(_ summary: WorktreeGuardianSummary) -> some View {
        Button {
            shellState.navigateToWorktrees()
            SpaceGuardApp.focusOrOpenMainWindow(openWindow: openWindow)
        } label: {
            FreshCard(padding: 9, cornerRadius: 10, tint: SpaceGuardTheme.brandTeal) {
                HStack(spacing: 8) {
                    Image(systemName: "arrow.triangle.branch")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(SpaceGuardTheme.brandTeal)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(
                            localization.text(
                                "worktree.guardian.menubar_title",
                                "\(summary.recommendedCount)",
                                ByteFormatters.formatBytes(summary.recommendedBytes)
                            )
                        )
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                        if summary.idleReviewCount > 0 {
                            Text(localization.text("worktree.guardian.menubar_idle", "\(summary.idleReviewCount)"))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
        }
        .buttonStyle(.plain)
    }

    private var footerActions: some View {
        HStack {
            Button {
                SpaceGuardApp.focusOrOpenMainWindow(openWindow: openWindow)
            } label: {
                Label(localization.text("menubar.action.open_main"), systemImage: "macwindow")
            }
            .buttonStyle(.fresh(.primary, size: .compact))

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
