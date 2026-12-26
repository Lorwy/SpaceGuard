import SwiftUI

/// SpaceGuard 1.0 主窗口总览页：实时系统卷容量、暴增雷达状态与完全磁盘访问权限引导。
struct OverviewPage: View {
    let burstRadar: BurstRadarMonitorSession?
    let fdaChecker: FDAChecker
    let localization: LocalizationController
    let capacitySummary: DiskCapacitySummary?
    let onUpdateCapacitySummary: (DiskCapacitySummary?) -> Void
    let onPresentFDAGuide: (() -> Void)?
    let onNavigate: (AppDestination) -> Void

    private let readVolumeCapacity: @Sendable () -> DiskCapacitySummary?

    init(
        burstRadar: BurstRadarMonitorSession? = nil,
        fdaChecker: FDAChecker,
        localization: LocalizationController,
        capacitySummary: DiskCapacitySummary? = nil,
        onUpdateCapacitySummary: @escaping (DiskCapacitySummary?) -> Void = { _ in },
        readVolumeCapacity: @escaping @Sendable () -> DiskCapacitySummary? = { LocalVolumeCapacityReader.readCapacity() },
        onPresentFDAGuide: (() -> Void)? = nil,
        onNavigate: @escaping (AppDestination) -> Void = { _ in }
    ) {
        self.burstRadar = burstRadar
        self.fdaChecker = fdaChecker
        self.localization = localization
        self.capacitySummary = capacitySummary
        self.onUpdateCapacitySummary = onUpdateCapacitySummary
        self.readVolumeCapacity = readVolumeCapacity
        self.onPresentFDAGuide = onPresentFDAGuide
        self.onNavigate = onNavigate
    }

    private var isEnglish: Bool { localization.effectiveLocaleIdentifier.hasPrefix("en") }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                headerSection
                volumeCapacityCard
                if let burstRadar {
                    burstRadarOverviewCard(burstRadar)
                }
                FDAGuideCard(
                    fdaChecker: fdaChecker,
                    localization: localization,
                    onPresentFloatingGuide: onPresentFDAGuide
                )
            }
            .padding(22)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .onAppear {
            if capacitySummary == nil, let measured = readVolumeCapacity() {
                onUpdateCapacitySummary(measured)
            }
        }
    }

    private var headerSection: some View {
        HStack(alignment: .center, spacing: 12) {
            FreshIconBadge(
                systemName: "sparkles",
                color: SpaceGuardTheme.brandTeal,
                size: 40,
                iconSize: 19
            )
            VStack(alignment: .leading, spacing: 3) {
                Text(isEnglish ? "SpaceGuard Overview" : "SpaceGuard 总览")
                    .font(.system(.title2, design: .rounded, weight: .bold))
                Text(isEnglish
                     ? "Disk usage, live alerts, and storage health."
                     : "磁盘占用、实时预警与空间概览")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
    }

    private func burstRadarOverviewCard(_ radar: BurstRadarMonitorSession) -> some View {
        let hasAlerts = !(radar.summary?.burstAlerts.isEmpty ?? true)
        return FreshCard(
            padding: 16,
            cornerRadius: 14,
            tint: hasAlerts ? SpaceGuardTheme.alertCoral : (radar.isRunning ? SpaceGuardTheme.brandTeal : nil)
        ) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 10) {
                    FreshIconBadge(
                        systemName: "waveform.path.ecg",
                        color: hasAlerts ? SpaceGuardTheme.alertCoral : SpaceGuardTheme.brandSky,
                        size: 34,
                        iconSize: 16
                    )
                    VStack(alignment: .leading, spacing: 2) {
                        Text(isEnglish ? "Burst Directory Radar" : "暴增目录雷达监控")
                            .font(.headline)
                        Text(isEnglish
                             ? "Up to \(radar.preferences.maxDepth) levels · Alert ≥ \(radar.preferences.burstThresholdMB) MB"
                             : "根目录最多 \(radar.preferences.maxDepth) 层 · 暴增阈值 \(radar.preferences.burstThresholdMB) MB")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    FreshPillBadge(
                        title: radar.isRunning
                            ? (radar.phase == .paused ? (isEnglish ? "Paused" : "已暂停") : (radar.deferredDueToHighLoad ? (isEnglish ? "Waiting Idle" : "错峰中") : (isEnglish ? "Active" : "运行中")))
                            : (isEnglish ? "Idle" : "未启动"),
                        color: radar.isRunning
                            ? (radar.phase == .paused || radar.deferredDueToHighLoad ? SpaceGuardTheme.warmAmber : SpaceGuardTheme.healthyGreen)
                            : .secondary
                    )
                }

                if radar.isRunning, let summary = radar.summary {
                    HStack(spacing: 10) {
                        FreshMetricTile(
                            title: isEnglish ? "Volume Net Delta" : "卷根净变化",
                            value: ByteFormatters.formatDeltaBytes(summary.rootNetBytes),
                            accent: summary.rootNetBytes >= radar.preferences.burstThresholdBytes ? SpaceGuardTheme.alertCoral : .primary
                        )
                        FreshMetricTile(
                            title: isEnglish ? "Burst Alerts" : "暴增告警",
                            value: "\(summary.burstAlerts.count)",
                            accent: summary.burstAlerts.isEmpty ? SpaceGuardTheme.healthyGreen : SpaceGuardTheme.alertCoral
                        )
                    }

                    if !summary.topThreeGrowing.isEmpty {
                        VStack(spacing: 6) {
                            ForEach(summary.topThreeGrowing) { item in
                                HStack(spacing: 8) {
                                    Image(systemName: item.isBurstAlert ? "flame.fill" : "folder.fill")
                                        .font(.caption)
                                        .foregroundStyle(item.isBurstAlert ? SpaceGuardTheme.alertCoral : SpaceGuardTheme.brandSky)
                                    Text(verbatim: item.displayPath)
                                        .font(.caption.monospaced())
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                    Spacer()
                                    Text(verbatim: ByteFormatters.formatDeltaBytes(item.deltaBytes))
                                        .font(.caption.monospacedDigit().bold())
                                        .foregroundStyle(item.isBurstAlert ? SpaceGuardTheme.alertCoral : .primary)
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(
                                    SpaceGuardTheme.subtleSurface,
                                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                                )
                            }
                        }
                    }
                } else {
                    Text(isEnglish
                         ? "Start monitoring to catch rapidly growing folders up to \(radar.preferences.maxDepth) levels deep."
                         : "一键开启即可实时监测根目录下沉最多 \(radar.preferences.maxDepth) 层的空间暴增目录。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }

                HStack(spacing: 8) {
                    if !radar.isRunning {
                        Button {
                            radar.start()
                        } label: {
                            Label(isEnglish ? "Start Radar" : "开始雷达监控", systemImage: "play.fill")
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(SpaceGuardTheme.brandTeal)
                        .controlSize(.small)
                    } else if radar.phase == .paused {
                        Button {
                            radar.resume()
                        } label: {
                            Label(isEnglish ? "Resume" : "继续监控", systemImage: "play.fill")
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(SpaceGuardTheme.brandTeal)
                        .controlSize(.small)
                    } else {
                        Button {
                            radar.pause()
                        } label: {
                            Label(isEnglish ? "Pause" : "暂停", systemImage: "pause.fill")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                    Button(isEnglish ? "Open Burst Radar" : "进入暴增雷达") {
                        onNavigate(.growth)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
        }
    }

    private var volumeCapacityCard: some View {
        FreshCard(padding: 16, cornerRadius: 14) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 10) {
                    FreshIconBadge(
                        systemName: "internaldrive.fill",
                        color: (capacitySummary?.isLowSpaceWarning ?? false) ? SpaceGuardTheme.warmAmber : SpaceGuardTheme.brandTeal,
                        size: 34,
                        iconSize: 16
                    )
                    VStack(alignment: .leading, spacing: 2) {
                        Text(isEnglish ? "Local System Volume (/)" : "本机系统卷实时容量")
                            .font(.headline)
                        if let capacity = capacitySummary {
                            let pct = Int((capacity.usedRatio * 100).rounded())
                            Text(isEnglish ? "\(pct)% used on startup disk" : "启动盘已使用 \(pct)%")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    Button {
                        onNavigate(.reclaim)
                    } label: {
                        Label(isEnglish ? "Reclaim Space" : "空间释放", systemImage: "externaldrive.badge.minus")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint((capacitySummary?.isLowSpaceWarning ?? false) ? SpaceGuardTheme.alertCoral : SpaceGuardTheme.brandTeal)
                    .controlSize(.small)

                    Button {
                        onUpdateCapacitySummary(readVolumeCapacity())
                    } label: {
                        Label(isEnglish ? "Refresh" : "刷新", systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                if let capacity = capacitySummary {
                    FreshCapacityBar(
                        ratio: capacity.usedRatio,
                        isWarning: capacity.isLowSpaceWarning,
                        height: 11
                    )

                    HStack(spacing: 10) {
                        FreshMetricTile(
                            title: isEnglish ? "Total" : "总容量",
                            value: ByteFormatters.formatBytes(Int64(clamping: capacity.totalBytes))
                        )
                        FreshMetricTile(
                            title: isEnglish ? "Used" : "已用空间",
                            value: ByteFormatters.formatBytes(Int64(clamping: capacity.usedBytes))
                        )
                        FreshMetricTile(
                            title: isEnglish ? "Available" : "剩余可用",
                            value: ByteFormatters.formatBytes(Int64(clamping: capacity.availableBytes)),
                            accent: capacity.isLowSpaceWarning ? SpaceGuardTheme.alertCoral : SpaceGuardTheme.healthyGreen
                        )
                    }
                } else {
                    Text(isEnglish
                         ? "Click Refresh to read real local disk capacity."
                         : "点击「刷新」获取本机真实磁盘容量。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }
}
