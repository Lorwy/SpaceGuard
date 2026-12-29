import SwiftUI

/// SpaceGuard 1.0 主窗口总览页：实时系统卷容量、暴增雷达状态与完全磁盘访问权限引导。
struct OverviewPage: View {
    let burstRadar: BurstRadarMonitorSession?
    let worktreeMonitor: WorktreeMonitorController?
    let fdaChecker: FDAChecker
    let localization: LocalizationController
    let capacitySummary: DiskCapacitySummary?
    let onUpdateCapacitySummary: (DiskCapacitySummary?) -> Void
    let onPresentFDAGuide: (() -> Void)?
    let onNavigate: (AppDestination) -> Void
    let onOpenWorktrees: (() -> Void)?

    private let readVolumeCapacity: @Sendable () -> DiskCapacitySummary?

    init(
        burstRadar: BurstRadarMonitorSession? = nil,
        worktreeMonitor: WorktreeMonitorController? = nil,
        fdaChecker: FDAChecker,
        localization: LocalizationController,
        capacitySummary: DiskCapacitySummary? = nil,
        onUpdateCapacitySummary: @escaping (DiskCapacitySummary?) -> Void = { _ in },
        readVolumeCapacity: @escaping @Sendable () -> DiskCapacitySummary? = { LocalVolumeCapacityReader.readCapacity() },
        onPresentFDAGuide: (() -> Void)? = nil,
        onNavigate: @escaping (AppDestination) -> Void = { _ in },
        onOpenWorktrees: (() -> Void)? = nil
    ) {
        self.burstRadar = burstRadar
        self.worktreeMonitor = worktreeMonitor
        self.fdaChecker = fdaChecker
        self.localization = localization
        self.capacitySummary = capacitySummary
        self.onUpdateCapacitySummary = onUpdateCapacitySummary
        self.readVolumeCapacity = readVolumeCapacity
        self.onPresentFDAGuide = onPresentFDAGuide
        self.onNavigate = onNavigate
        self.onOpenWorktrees = onOpenWorktrees
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                headerSection
                volumeCapacityCard
                if let burstRadar {
                    burstRadarOverviewCard(burstRadar)
                }
                if let worktreeMonitor, worktreeMonitor.shouldShowGuardianReminder(), let summary = worktreeMonitor.guardianSummary {
                    worktreeGuardianOverviewCard(monitor: worktreeMonitor, summary: summary)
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
                Text(localization.text("overview.title"))
                    .font(.system(.title2, design: .rounded, weight: .bold))
                Text(localization.text("overview.subtitle"))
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
                        Text(localization.text("radar.title"))
                            .font(.headline)
                        Text(localization.text("overview.radar.config_summary", "\(radar.preferences.maxDepth)", "\(radar.preferences.burstThresholdMB)"))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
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
                    HStack(spacing: 10) {
                        FreshMetricTile(
                            title: localization.text("radar.metric.volume_delta"),
                            value: ByteFormatters.formatDeltaBytes(summary.rootNetBytes),
                            accent: summary.rootNetBytes >= radar.preferences.burstThresholdBytes ? SpaceGuardTheme.alertCoral : .primary
                        )
                        FreshMetricTile(
                            title: localization.text("overview.radar.burst_alerts"),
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
                    Text(localization.text("overview.radar.idle_hint", "\(radar.preferences.maxDepth)"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }

                HStack(spacing: 8) {
                    if !radar.isRunning {
                        Button {
                            radar.start()
                        } label: {
                            Label(localization.text("radar.action.start"), systemImage: "play.fill")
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
                            Label(localization.text("radar.action.pause"), systemImage: "pause.fill")
                        }
                        .buttonStyle(.fresh(.secondary, size: .compact))
                    }
                    Button(localization.text("overview.radar.open")) {
                        onNavigate(.growth)
                    }
                    .buttonStyle(.fresh(.secondary, size: .compact))
                }
            }
        }
    }

    private func worktreeGuardianOverviewCard(
        monitor: WorktreeMonitorController,
        summary: WorktreeGuardianSummary
    ) -> some View {
        FreshCard(padding: 16, cornerRadius: 14, tint: SpaceGuardTheme.brandTeal) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    FreshIconBadge(
                        systemName: "arrow.triangle.branch",
                        color: SpaceGuardTheme.brandTeal,
                        size: 34,
                        iconSize: 16
                    )
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(localization.text("worktree.guardian.card_title"))
                                .font(.headline)
                            if summary.newlyDiscoveredCount > 0 {
                                FreshPillBadge(
                                    title: localization.text("worktree.guardian.new_badge", "\(summary.newlyDiscoveredCount)"),
                                    color: SpaceGuardTheme.brandTeal
                                )
                            }
                        }
                        Text(
                            localization.text(
                                "worktree.guardian.card_summary",
                                "\(summary.recommendedCount)",
                                ByteFormatters.formatBytes(summary.recommendedBytes),
                                "\(summary.idleReviewCount)"
                            )
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                    Spacer()
                }

                HStack(spacing: 8) {
                    Button {
                        if let onOpenWorktrees {
                            onOpenWorktrees()
                        } else {
                            onNavigate(.clean)
                        }
                    } label: {
                        Label(localization.text("worktree.guardian.action_review"), systemImage: "arrow.right.circle")
                    }
                    .buttonStyle(.fresh(.primary, size: .compact))

                    Button(localization.text("worktree.guardian.action_snooze")) {
                        monitor.snoozeReminders(days: 7)
                    }
                    .buttonStyle(.fresh(.secondary, size: .compact))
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
                        Text(localization.text("overview.capacity.title"))
                            .font(.headline)
                        if let capacity = capacitySummary {
                            let pct = Int((capacity.usedRatio * 100).rounded())
                            Text(localization.text("overview.capacity.used_pct", "\(pct)"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    Button {
                        onNavigate(.reclaim)
                    } label: {
                        Label(localization.text("sidebar.nav.reclaim"), systemImage: "externaldrive.badge.minus")
                    }
                    .buttonStyle(.fresh((capacitySummary?.isLowSpaceWarning ?? false) ? .destructive : .primary, size: .compact))

                    Button {
                        onUpdateCapacitySummary(readVolumeCapacity())
                    } label: {
                        Label(localization.text("common.refresh"), systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(.fresh(.secondary, size: .compact))
                }

                if let capacity = capacitySummary {
                    FreshCapacityBar(
                        ratio: capacity.usedRatio,
                        isWarning: capacity.isLowSpaceWarning,
                        height: 11
                    )

                    HStack(spacing: 10) {
                        FreshMetricTile(
                            title: localization.text("overview.capacity.total"),
                            value: ByteFormatters.formatBytes(Int64(clamping: capacity.totalBytes))
                        )
                        FreshMetricTile(
                            title: localization.text("overview.capacity.used"),
                            value: ByteFormatters.formatBytes(Int64(clamping: capacity.usedBytes))
                        )
                        FreshMetricTile(
                            title: localization.text("overview.capacity.available"),
                            value: ByteFormatters.formatBytes(Int64(clamping: capacity.availableBytes)),
                            accent: capacity.isLowSpaceWarning ? SpaceGuardTheme.alertCoral : SpaceGuardTheme.healthyGreen
                        )
                    }
                } else {
                    Text(localization.text("overview.capacity.empty_hint"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }
}
