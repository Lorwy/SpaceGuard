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
            burstRadarSection
            Divider()
            if let volumeSummary = volumeGrowthSummary {
                let english = localization.effectiveLocaleIdentifier.hasPrefix("en")
                MenuBarVolumeGrowthSectionView(
                    summary: volumeSummary,
                    english: english,
                    onOpenMonitor: openSpaceMonitor,
                    onPause: { shellState.volumeGrowth.pause() },
                    onResume: { shellState.volumeGrowth.resume() },
                    onStop: { shellState.volumeGrowth.stop() }
                )
                Divider()
            }
            if shellState.directoryMonitor.phase != .idle {
                directoryMonitorSection
                Divider()
            }
            footerActions
        }
        .padding(14)
        .frame(width: 320)
        .environment(\.locale, localization.locale)
    }

    private var headerSection: some View {
        HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(SpaceGuardTheme.brandGradient)
                    .frame(width: 28, height: 28)
                Image(systemName: "shield.lefthalf.filled")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(localization.text("menubar.title"))
                    .font(.system(.headline, design: .rounded))
                Text(localization.effectiveLocaleIdentifier.hasPrefix("en") ? "Disk Radar & Uninstaller" : "暴增雷达与彻底卸载")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Text(shellState.sentinelState.menuBarLabelText(using: localization))
                .font(.system(.title3, design: .rounded, weight: .bold))
                .monospacedDigit()
                .foregroundStyle(shellState.sentinelState.isLowSpaceWarning ? SpaceGuardTheme.alertCoral : SpaceGuardTheme.brandTeal)
        }
    }

    private var distributionSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(localization.text("menubar.distribution.title"))
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            if let summary = shellState.sentinelState.capacitySummary {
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

    private var burstRadarSection: some View {
        let english = localization.effectiveLocaleIdentifier.hasPrefix("en")
        let radar = shellState.burstRadar
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(english ? "Burst Radar (≤\(radar.preferences.maxDepth) levels)" : "暴增雷达（≤\(radar.preferences.maxDepth) 层）")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Text(english ? "Alert ≥\(radar.preferences.burstThresholdMB) MB" : "阈值 \(radar.preferences.burstThresholdMB) MB")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            if radar.isRunning, let summary = radar.summary {
                HStack {
                    Text(english ? "Volume net delta" : "卷根净变化")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(GrowthDiffViewModel.formatDeltaBytes(summary.rootNetBytes))
                        .font(.caption.bold().monospacedDigit())
                }
                if summary.topThreeGrowing.isEmpty {
                    Text(english ? "Monitoring · no growing folders yet." : "监控中 · 暂未检测到目录增长。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(summary.topThreeGrowing) { item in
                        HStack(spacing: 6) {
                            Image(systemName: item.isBurstAlert ? "flame.fill" : "folder")
                                .font(.caption2)
                                .foregroundStyle(item.isBurstAlert ? .red : .secondary)
                            Text(verbatim: item.displayPath)
                                .font(.caption.monospaced())
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer()
                            Text(verbatim: GrowthDiffViewModel.formatDeltaBytes(item.deltaBytes))
                                .font(.caption.monospacedDigit().bold())
                                .foregroundStyle(item.isBurstAlert ? .red : .primary)
                        }
                    }
                }
            } else if radar.isBusyScanning {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text(english ? "Building baseline (\(radar.visitedEntries))…" : "建立基线中（\(radar.visitedEntries)）…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else {
                Text(english ? "Radar idle. Start to watch growing folders." : "雷达未启动，点击下方即可开始监控暴增目录。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 8) {
                if !radar.isRunning {
                    Button(english ? "Start Radar" : "开始监控") {
                        radar.start()
                    }
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
                } else if radar.phase == .paused {
                    Button(english ? "Resume" : "继续") {
                        radar.resume()
                    }
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
                } else {
                    Button(english ? "Pause" : "暂停") {
                        radar.pause()
                    }
                    .controlSize(.small)
                }
                Button(english ? "Open Radar" : "打开雷达") {
                    openSpaceMonitor()
                }
                .controlSize(.small)
                Button(english ? "Uninstall" : "软件卸载") {
                    shellState.navigate(to: .uninstall)
                    openWindow(id: SpaceGuardApp.mainWindowID)
                    NSApplication.shared.activate(ignoringOtherApps: true)
                }
                .controlSize(.small)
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

    /// 菜单栏展示的单个当期净增目录行（仅投影已核实快照结果）。
    struct MonitorGrowthRow: Equatable, Identifiable {
        var id: Data { Data(path.utf8) }
        let path: String
        let displayName: String
        let deltaBytes: Int64
    }

    /// 菜单栏空间守护区块的确定性只读投影。
    struct MonitorSummary: Equatable {
        let monitoredPath: String?
        let statusText: String
        let currentRootDeltaBytes: Int64?
        let topGrowingRows: [MonitorGrowthRow]
        let laterOnly: [SelectedDirectoryPresenceChanges.Row]
        let hasInterruptionGap: Bool
        let gapRootDeltaBytes: Int64?
        let showsEventLossNotice: Bool
        let showsRevocationFailure: Bool
        let canStop: Bool
    }

    /// 基于当前语言与 `VolumeGrowthSession` 计算菜单栏真实卷守护只读投影。
    var volumeGrowthSummary: MenuBarVolumeGrowthSummary? {
        let english = localization.effectiveLocaleIdentifier.hasPrefix("en")
        return MenuBarVolumeGrowthSummary.from(shellState.volumeGrowth, english: english)
    }

    /// 切换至空间守护页并激活主窗口（不改变指定目录守护的内层聚焦状态）。
    func openSpaceMonitor() {
        shellState.navigate(to: .growth)
        openWindow(id: SpaceGuardApp.mainWindowID)
        NSApplication.shared.activate(ignoringOtherApps: true)
    }

    /// 基于当前语言与 `SelectedDirectoryMonitor` 状态计算菜单栏只读摘要，严禁混入重启断档净差。
    var monitorSummary: MonitorSummary {
        let monitor = shellState.directoryMonitor
        let english = localization.effectiveLocaleIdentifier.hasPrefix("en")
        let monitoredPath: String? = {
            guard monitor.phase != .idle, let path = monitor.path, !path.isEmpty else { return nil }
            return path
        }()
        let currentRootDeltaBytes: Int64? = {
            guard monitor.active || monitor.phase == .stopped,
                  case let .comparison(current, baseline, _) = monitor.comparison else { return nil }
            return current.coverage.rootAllocatedBytes - baseline.coverage.rootAllocatedBytes
        }()
        let topGrowingRows: [MonitorGrowthRow] = {
            guard monitor.active || monitor.phase == .stopped,
                  let branches = MonitorGrowthBranches(monitor.comparison) else { return [] }
            // 与主窗口共用一级净增长口径，不让同一分支的多级子路径重复占位。
            return branches.growing.prefix(3).compactMap { branch in
                guard let net = branch.net, net > 0 else { return nil }
                return MonitorGrowthRow(path: String(decoding: branch.id, as: UTF8.self),
                                        displayName: branch.name, deltaBytes: net)
            }
        }()
        // 只取本轮可比快照；续跑断档、重选时回看的历史都不是本轮变化。
        let laterOnly: [SelectedDirectoryPresenceChanges.Row] = {
            guard monitor.active || monitor.phase == .stopped,
                  case let .compared(changes) = SelectedDirectoryPresenceChanges.from(monitor.comparison, mode: .recent)
            else { return [] }
            return Array(changes.appeared(in: .allocated).prefix(3).filter { ($0.allocatedBytes ?? 0) > 0 })
        }()
        let gapRootDeltaBytes: Int64? = {
            guard case let .comparison(current, prior, _) = monitor.interruptionGap?.comparison else { return nil }
            return current.coverage.rootAllocatedBytes - prior.coverage.rootAllocatedBytes
        }()
        return MonitorSummary(
            monitoredPath: monitoredPath,
            statusText: monitor.status(english: english),
            currentRootDeltaBytes: currentRootDeltaBytes,
            topGrowingRows: topGrowingRows,
            laterOnly: laterOnly,
            hasInterruptionGap: monitor.interruptionGap != nil,
            gapRootDeltaBytes: gapRootDeltaBytes,
            showsEventLossNotice: monitor.eventLossOccurred,
            showsRevocationFailure: monitor.resumeRevocationFailed,
            canStop: monitor.active
        )
    }

    private var directoryMonitorSection: some View {
        let english = localization.effectiveLocaleIdentifier.hasPrefix("en")
        let monitor = shellState.directoryMonitor
        let summary = monitorSummary
        return VStack(alignment: .leading, spacing: 8) {
            Text(summary.statusText)
                .font(.callout)

            if let path = summary.monitoredPath {
                Text(path)
                    .font(.caption.monospaced())
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(.secondary)
                    .help(path)
            }

            if summary.showsRevocationFailure {
                VStack(alignment: .leading, spacing: 4) {
                    Text(english
                         ? "Could not revoke saved resume config; old entry may remain on disk."
                         : "未能撤销续跑配置，旧记录仍可能保留在磁盘上。")
                        .font(.caption)
                        .foregroundStyle(.red)
                    Button(english ? "Retry revoking resume" : "重试撤销续跑") {
                        monitor.retryRevokeResumeConfig()
                    }
                    .controlSize(.small)
                }
            }

            if summary.showsEventLossNotice {
                Text(english
                     ? "Filesystem events were dropped; intermediate changes are unknown."
                     : "监控期间曾丢失事件，中间变化未知。")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            if summary.hasInterruptionGap {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        Text(english
                             ? "Restart gap delta recorded (not continuous)"
                             : "含重启断档净差（退出期间非连续监控）")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        if let gapDelta = summary.gapRootDeltaBytes {
                            Text(GrowthDiffViewModel.formatDeltaBytes(gapDelta))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                    Text(english
                         ? "Open View growth to inspect both endpoints."
                         : "点击「查看增长」查看断档两端快照。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            if let totalDelta = summary.currentRootDeltaBytes {
                HStack {
                    Text(english ? "Watched folder net change" : "监控目录净变化")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(GrowthDiffViewModel.formatDeltaBytes(totalDelta))
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .foregroundStyle(.primary)
                }
            }

            if !summary.topGrowingRows.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text(english
                         ? "Top 3 by net growth · top-level folders"
                         : "一级目录净增长前三（已核实快照）")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    ForEach(summary.topGrowingRows) { row in
                        HStack {
                            Text(row.displayName)
                                .font(.caption)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .help(row.path)
                            Spacer()
                            Text(GrowthDiffViewModel.formatDeltaBytes(row.deltaBytes))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }

            if !summary.laterOnly.isEmpty, let root = summary.monitoredPath {
                VStack(alignment: .leading, spacing: 4) {
                    Text(english ? "Later snapshot only · allocated size" : "仅在后一次出现的目录 · 已分配空间")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    ForEach(summary.laterOnly) { row in
                        if let bytes = row.allocatedBytes {
                            let prefix = (root + "/").utf8
                            let relative = row.path.utf8.starts(with: prefix)
                                ? String(decoding: row.path.utf8.dropFirst(prefix.count), as: UTF8.self) : row.path
                            HStack {
                                Text(verbatim: relative)
                                    .lineLimit(1).truncationMode(.middle)
                                    .help(Text(verbatim: row.path))
                                Spacer()
                                Text(verbatim: GrowthDiffViewModel.formatBytes(bytes))
                                    .monospacedDigit().fixedSize()
                            }.font(.caption)
                        }
                    }
                    Text(english ? "Not growth or reclaimable space. Do not add nested sizes."
                                 : "不代表净增或可释放空间，父子目录不相加。")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }

            HStack {
                Button(english ? "View growth" : "查看增长") {
                    monitor.reveal()
                    shellState.navigate(to: .growth)
                    openWindow(id: SpaceGuardApp.mainWindowID)
                    NSApplication.shared.activate(ignoringOtherApps: true)
                }
                if summary.canStop {
                    Button(english ? "Stop monitoring" : "停止监控") { monitor.stop() }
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
