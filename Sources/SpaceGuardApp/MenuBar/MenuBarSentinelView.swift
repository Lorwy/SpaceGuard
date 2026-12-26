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

    private var isEnglish: Bool {
        localization.effectiveLocaleIdentifier.hasPrefix("en")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            headerSection
            distributionSection
            burstRadarSection
            Divider().opacity(0.45)
            footerActions
        }
        .padding(14)
        .frame(width: 312)
        .environment(\.locale, localization.locale)
    }

    private var headerSection: some View {
        let isLow = shellState.sentinelState.isLowSpaceWarning
        return HStack(alignment: .center, spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(SpaceGuardTheme.brandGradient)
                    .frame(width: 28, height: 28)
                Image(systemName: "shield.lefthalf.filled")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
            }
            Text("SpaceGuard")
                .font(.system(.headline, design: .rounded, weight: .bold))
            Spacer()
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(shellState.sentinelState.menuBarLabelText(using: localization))
                    .font(.system(.title3, design: .rounded, weight: .bold))
                    .monospacedDigit()
                    .foregroundStyle(isLow ? SpaceGuardTheme.alertCoral : SpaceGuardTheme.brandTeal)
                Text(isEnglish ? "free" : "可用")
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
                        Text(isEnglish ? "Startup Disk" : "启动盘容量")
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
                    Text(isEnglish ? "Burst Radar" : "暴增雷达")
                        .font(.caption.weight(.semibold))
                    Text(isEnglish ? "≤\(radar.preferences.maxDepth)L · \(radar.preferences.burstThresholdMB)MB" : "≤\(radar.preferences.maxDepth)层 · \(radar.preferences.burstThresholdMB)MB")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.tertiary)
                    Spacer()
                    FreshPillBadge(
                        title: radar.isRunning
                            ? (radar.phase == .paused ? (isEnglish ? "Paused" : "已暂停") : (radar.deferredDueToHighLoad ? (isEnglish ? "Waiting" : "错峰中") : (isEnglish ? "Active" : "运行中")))
                            : (isEnglish ? "Idle" : "未启动"),
                        color: radar.isRunning
                            ? (radar.phase == .paused || radar.deferredDueToHighLoad ? SpaceGuardTheme.warmAmber : SpaceGuardTheme.healthyGreen)
                            : .secondary
                    )
                }

                if radar.isRunning, let summary = radar.summary {
                    HStack {
                        Text(isEnglish ? "Volume net delta" : "卷根净变化")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(ByteFormatters.formatDeltaBytes(summary.rootNetBytes))
                            .font(.caption.bold().monospacedDigit())
                            .foregroundStyle(summary.rootNetBytes >= radar.preferences.burstThresholdBytes ? SpaceGuardTheme.alertCoral : .primary)
                    }
                    if summary.topThreeGrowing.isEmpty {
                        Text(isEnglish ? "No growing folders detected yet." : "暂未检测到目录增长。")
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
                        Text(isEnglish ? "Building baseline (\(radar.visitedEntries))…" : "建立基线中（\(radar.visitedEntries)）…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Text(isEnglish ? "Idle · click below to start watching." : "未启动 · 点击下方开始实时监控暴增目录。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                HStack {
                    if !radar.isRunning {
                        Button {
                            radar.start()
                        } label: {
                            Label(isEnglish ? "Start Radar" : "开始监控", systemImage: "play.fill")
                        }
                        .controlSize(.small)
                        .buttonStyle(.borderedProminent)
                        .tint(SpaceGuardTheme.brandTeal)
                    } else if radar.phase == .paused {
                        Button {
                            radar.resume()
                        } label: {
                            Label(isEnglish ? "Resume" : "继续监控", systemImage: "play.fill")
                        }
                        .controlSize(.small)
                        .buttonStyle(.borderedProminent)
                        .tint(SpaceGuardTheme.brandTeal)
                    } else {
                        Button {
                            radar.pause()
                        } label: {
                            Label(isEnglish ? "Pause" : "暂停监控", systemImage: "pause.fill")
                        }
                        .controlSize(.small)
                        .buttonStyle(.bordered)
                    }
                    Spacer()
                }
            }
        }
    }

    private var footerActions: some View {
        HStack {
            Button {
                SpaceGuardApp.focusOrOpenMainWindow(openWindow: openWindow)
            } label: {
                Label(localization.text("menubar.action.open_main"), systemImage: "macwindow")
            }
            .buttonStyle(.borderedProminent)
            .tint(SpaceGuardTheme.brandTeal)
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
