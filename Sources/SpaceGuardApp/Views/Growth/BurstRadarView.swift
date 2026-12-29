import AppKit
import SpaceGuardScanner
import SwiftUI

/// SpaceGuard 1.0 暴增目录雷达监控主视图（根目录下沉最多 N 层，默认 5 层，可在设置页修改层级与暴增阈值；不含下钻）。
struct BurstRadarView: View {
    enum ListSection: String, CaseIterable, Identifiable {
        case growth
        case alerts
        case topUsage

        var id: String { rawValue }
    }

    @Bindable var session: BurstRadarMonitorSession
    let fdaChecker: FDAChecker
    let localization: LocalizationController
    let onOpenSettings: () -> Void
    var onPresentFDAGuide: (() -> Void)? = nil
    var worktreeMonitor: WorktreeMonitorController? = nil
    var onOpenWorktrees: (() -> Void)? = nil

    @State private var selectedSection: ListSection = .growth
    @State private var openPanel: NSOpenPanel?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            headerSection
            controlBar
            if session.hasPendingDepthChange {
                pendingDepthChangeBanner
            }
            if session.deferredDueToHighLoad || session.waitingForFullRescanCooldown {
                highLoadDeferredBanner
            }
            if case let .failed(message) = session.phase {
                FreshCard(padding: 12, cornerRadius: 12, tint: SpaceGuardTheme.warmAmber) {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(SpaceGuardTheme.warmAmber)
                        Text(verbatim: localization.resolve(message))
                            .font(.callout)
                            .foregroundStyle(SpaceGuardTheme.warmAmber)
                    }
                }
            }
            if let worktreeMonitor, worktreeMonitor.shouldShowGuardianReminder(), let summary = worktreeMonitor.guardianSummary {
                worktreeGuardianBanner(monitor: worktreeMonitor, summary: summary)
            }
            statusOverviewCard
            if !session.hotDirectories.isEmpty, session.isRunning {
                hotWriteStrip
            }
            sectionPicker
            listContent
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear {
            session.ensureDefaultVolumeSelected()
            session.refreshThresholdClassification()
        }
        .onDisappear {
            openPanel?.cancel(nil)
            openPanel = nil
        }
    }

    private var headerSection: some View {
        HStack(alignment: .center, spacing: 12) {
            FreshIconBadge(
                systemName: "waveform.path.ecg",
                color: SpaceGuardTheme.brandSky,
                size: 38,
                iconSize: 18
            )
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(localization.text("radar.title"))
                        .font(.system(.title2, design: .rounded, weight: .bold))
                    statusBadge
                }
                Text(localization.text("radar.subtitle"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Spacer()
            HStack(spacing: 6) {
                FreshPillBadge(
                    title: localization.text("radar.pill.depth", "\(session.preferences.maxDepth)"),
                    color: SpaceGuardTheme.brandTeal
                )
                FreshPillBadge(
                    title: localization.text("radar.pill.threshold", "\(session.preferences.burstThresholdMB)"),
                    color: SpaceGuardTheme.brandSky
                )
                Button {
                    onOpenSettings()
                } label: {
                    Label(localization.text("common.settings"), systemImage: "slider.horizontal.3")
                }
                .buttonStyle(.fresh(.secondary, size: .compact))
            }
        }
    }

    private var statusBadge: some View {
        let (title, color): (String, Color) = {
            switch session.phase {
            case .idle:
                return (localization.text("radar.status.idle"), .secondary)
            case .buildingBaseline:
                return (localization.text("radar.status.baselining"), SpaceGuardTheme.brandSky)
            case .monitoring:
                if session.deferredDueToHighLoad {
                    return (localization.text("radar.status.waiting_cpu"), SpaceGuardTheme.warmAmber)
                }
                if session.waitingForFullRescanCooldown {
                    return (localization.text("radar.status.waiting_cooldown"), SpaceGuardTheme.warmAmber)
                }
                return (localization.text("radar.status.monitoring"), SpaceGuardTheme.healthyGreen)
            case .scanningDelta:
                return (localization.text("radar.status.scanning"), SpaceGuardTheme.brandSky)
            case .paused:
                return (localization.text("radar.status.paused"), SpaceGuardTheme.warmAmber)
            case .failed:
                return (localization.text("radar.status.error"), SpaceGuardTheme.alertCoral)
            }
        }()
        return FreshPillBadge(title: title, color: color)
    }

    private var controlBar: some View {
        FreshCard(padding: 12, cornerRadius: 12) {
            HStack(spacing: 10) {
                Menu {
                    Button(localization.text("radar.volume.startup_data")) {
                        session.chooseVolume(URL(fileURLWithPath: VolumeScanTarget.startupData, isDirectory: true))
                    }
                    Button(localization.text("radar.volume.choose_other")) {
                        selectVolumeRoot()
                    }
                } label: {
                    Label(localization.resolve(session.targetDisplayLabelMessage), systemImage: "internaldrive.fill")
                        .lineLimit(1)
                }
                .menuStyle(.borderedButton)
                .disabled(session.isRunning || openPanel != nil)

                if !session.isRunning {
                    Button {
                        fdaChecker.refresh()
                        session.start()
                    } label: {
                        Label(localization.text("radar.action.start"), systemImage: "play.fill")
                    }
                    .buttonStyle(.fresh(.primary, size: .regular))
                    .disabled(session.target == nil)
                } else {
                    if session.phase == .paused {
                        Button {
                            session.resume()
                        } label: {
                            Label(localization.text("radar.action.resume"), systemImage: "play.fill")
                        }
                        .buttonStyle(.fresh(.primary, size: .regular))
                    } else {
                        Button {
                            session.rescanNow()
                        } label: {
                            Label(localization.text("radar.action.scan_now"), systemImage: "arrow.clockwise")
                        }
                        .buttonStyle(.fresh(.primary, size: .regular))
                        .disabled(session.isBusyScanning)

                        Button {
                            session.pause()
                        } label: {
                            Label(localization.text("radar.action.pause"), systemImage: "pause.fill")
                        }
                        .buttonStyle(.fresh(.secondary, size: .regular))
                    }

                    Button(localization.text("radar.action.stop")) {
                        session.stop()
                    }
                    .buttonStyle(.fresh(.secondary, size: .regular))
                }

                if session.baselineSnapshot != nil {
                    Button {
                        session.resetBaseline()
                    } label: {
                        Label(localization.text("radar.action.rebuild_baseline"), systemImage: "arrow.counterclockwise")
                    }
                    .buttonStyle(.fresh(.secondary, size: .regular))
                    .disabled(session.isBusyScanning)
                }

                Spacer()

                if fdaChecker.status != .granted {
                    Button {
                        if let onPresentFDAGuide {
                            onPresentFDAGuide()
                        } else {
                            fdaChecker.openSystemSettings()
                        }
                    } label: {
                        Label(localization.text("radar.action.enable_fda"), systemImage: "lock.shield")
                    }
                    .buttonStyle(.fresh(.tinted(SpaceGuardTheme.warmAmber), size: .compact))
                }
            }
        }
    }

    private var pendingDepthChangeBanner: some View {
        FreshCard(padding: 11, cornerRadius: 12, tint: SpaceGuardTheme.warmAmber) {
            HStack(spacing: 10) {
                Image(systemName: "arrow.triangle.2.circlepath")
                    .foregroundStyle(SpaceGuardTheme.warmAmber)
                Text(localization.text("radar.banner.depth_changed", "\(session.preferences.maxDepth)", "\(session.activeDepth)"))
                    .font(.caption)
                Spacer()
                Button(localization.text("radar.action.rebuild_baseline")) {
                    session.restartWithUpdatedDepth()
                }
                .buttonStyle(.fresh(.primary, size: .compact))
            }
        }
    }

    private var highLoadDeferredBanner: some View {
        FreshCard(padding: 11, cornerRadius: 12, tint: SpaceGuardTheme.warmAmber) {
            HStack(spacing: 10) {
                Image(systemName: "cpu")
                    .foregroundStyle(SpaceGuardTheme.warmAmber)
                Text(verbatim: session.deferReasonMessage.map { localization.resolve($0) } ?? localization.text("radar.defer.busy"))
                    .font(.caption)
                Spacer()
                Button(localization.text("radar.action.scan_anyway")) {
                    session.rescanNow()
                }
                .buttonStyle(.fresh(.secondary, size: .compact))
            }
        }
    }

    private var statusOverviewCard: some View {
        FreshCard(padding: 13, cornerRadius: 13) {
            if session.isBusyScanning {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(session.phase == .buildingBaseline
                             ? localization.text("radar.progress.baselining", "\(session.activeDepth)")
                             : localization.text("radar.progress.scanning_delta"))
                            .font(.callout.weight(.medium))
                        Text(localization.text("radar.progress.checked_entries", "\(session.visitedEntries)"))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
            } else if let summary = session.summary {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 10) {
                        FreshMetricTile(
                            title: localization.text("radar.metric.volume_delta"),
                            value: formatDelta(summary.rootNetBytes),
                            accent: summary.rootNetBytes >= session.preferences.burstThresholdBytes
                                ? SpaceGuardTheme.alertCoral
                                : .primary
                        )
                        FreshMetricTile(
                            title: localization.text("radar.metric.burst_alerts"),
                            value: "\(summary.burstAlerts.count)",
                            accent: summary.burstAlerts.isEmpty ? SpaceGuardTheme.healthyGreen : SpaceGuardTheme.alertCoral
                        )
                        FreshMetricTile(
                            title: localization.text("radar.metric.growing_dirs"),
                            value: "\(summary.totalGrowingCount)",
                            accent: SpaceGuardTheme.brandSky
                        )
                    }
                    HStack(spacing: 14) {
                        Label(
                            localization.text("radar.meta.baseline_time", summary.baselineAt.formatted(date: .omitted, time: .standard)),
                            systemImage: "clock"
                        )
                        Label(
                            localization.text("radar.meta.latest_time", summary.latestAt.formatted(date: .omitted, time: .standard)),
                            systemImage: "arrow.triangle.2.circlepath"
                        )
                        if let mode = session.lastScanMode, let ms = session.lastScanElapsedMilliseconds {
                            FreshPillBadge(
                                title: scanModeLabel(mode: mode, milliseconds: ms),
                                color: {
                                    if case .incremental = mode { return SpaceGuardTheme.healthyGreen }
                                    return SpaceGuardTheme.brandTeal
                                }()
                            )
                        }
                        Spacer()
                        if session.pendingChangeDetected {
                            FreshPillBadge(
                                title: localization.text("radar.pill.writes_queued"),
                                color: SpaceGuardTheme.warmAmber
                            )
                        }
                    }
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                }
            } else {
                HStack(spacing: 10) {
                    Image(systemName: "sparkles")
                        .foregroundStyle(SpaceGuardTheme.brandTeal)
                    Text(localization.text("radar.idle.banner", "\(session.preferences.maxDepth)"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
            }
        }
    }

    private var hotWriteStrip: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(localization.text("radar.hot_writes.title", "\(session.activeDepth)"))
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(session.hotDirectories.prefix(6)) { hot in
                        HStack(spacing: 6) {
                            Circle()
                                .fill(SpaceGuardTheme.warmAmber)
                                .frame(width: 6, height: 6)
                            Text(verbatim: hot.displayPath)
                                .font(.caption.monospaced())
                                .lineLimit(1)
                            Text("×\(hot.eventCount)")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(SpaceGuardTheme.warmAmber.opacity(0.11), in: Capsule())
                        .overlay(Capsule().stroke(SpaceGuardTheme.warmAmber.opacity(0.24), lineWidth: 1))
                        .help(hot.displayPath)
                    }
                }
            }
        }
    }

    private var sectionPicker: some View {
        HStack {
            Picker("", selection: $selectedSection) {
                Text(localization.text("radar.tab.growth")).tag(ListSection.growth)
                Text(localization.text("radar.tab.alerts", "\(session.alertTimeline.count)"))
                    .tag(ListSection.alerts)
                Text(localization.text("radar.tab.top_usage", "\(session.activeDepth)"))
                    .tag(ListSection.topUsage)
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            if session.acknowledgedDirectoryCount > 0 {
                HStack(spacing: 6) {
                    FreshPillBadge(
                        title: localization.text("radar.ack.marked_count", "\(session.acknowledgedDirectoryCount)"),
                        color: SpaceGuardTheme.brandTeal
                    )
                    Button(localization.text("radar.ack.restore")) {
                        session.clearAcknowledgments()
                    }
                    .buttonStyle(.fresh(.secondary, size: .compact))
                    .help(localization.text("radar.ack.restore_help"))
                }
            }

            if selectedSection == .alerts, !session.alertTimeline.isEmpty {
                Button(localization.text("radar.action.clear_alerts")) {
                    session.clearAlertTimeline()
                }
                .buttonStyle(.fresh(.secondary, size: .compact))
            }
        }
    }

    @ViewBuilder
    private var listContent: some View {
        FreshCard(padding: 0, cornerRadius: 14) {
            switch selectedSection {
            case .growth:
                growthListView
            case .alerts:
                alertsTimelineView
            case .topUsage:
                topUsageListView
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private var growthListView: some View {
        if let summary = session.summary {
            if summary.items.isEmpty {
                emptyListView(
                    icon: "checkmark.circle",
                    title: localization.text("radar.empty.no_growth_title"),
                    subtitle: localization.text("radar.empty.no_growth_subtitle")
                )
            } else {
                List(summary.items) { item in
                    HStack(spacing: 11) {
                        FreshIconBadge(
                            systemName: item.isBurstAlert ? "flame.fill" : (item.isDirectory ? "folder.fill" : "doc.fill"),
                            color: item.isBurstAlert ? SpaceGuardTheme.alertCoral : SpaceGuardTheme.brandSky,
                            size: 30,
                            iconSize: 13
                        )

                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(verbatim: item.displayPath)
                                    .font(.callout.monospaced())
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .help(item.displayPath)
                                depthTag(item.depth)
                                if worktreeMonitor?.isPathInsideKnownWorktree(item.displayPath) == true {
                                    worktreeTagButton
                                }
                                if item.isBurstAlert {
                                    FreshPillBadge(title: localization.text("radar.badge.burst"), color: SpaceGuardTheme.alertCoral)
                                }
                                if item.isNewDirectory {
                                    FreshPillBadge(title: localization.text("radar.badge.new"), color: SpaceGuardTheme.brandSky)
                                }
                            }
                            Text(localization.text("radar.row.current_usage", formatBytes(item.currentBytes)))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }

                        Spacer()

                        Text(verbatim: item.isNewDirectory ? formatBytes(item.deltaBytes) : formatDelta(item.deltaBytes))
                            .font(.system(.callout, design: .rounded, weight: .bold))
                            .monospacedDigit()
                            .foregroundStyle(item.isBurstAlert ? SpaceGuardTheme.alertCoral : .primary)

                        acknowledgeButtons(relativePath: item.relativePath)
                        rowUtilityButtons(displayPath: item.displayPath)
                    }
                    .padding(.vertical, 4)
                }
                .listStyle(.inset)
                .scrollContentBackground(.hidden)
            }
        } else {
            emptyListView(
                icon: "waveform.path.ecg",
                title: localization.text("radar.empty.not_running_title"),
                subtitle: localization.text("radar.empty.not_running_subtitle", "\(session.preferences.maxDepth)")
            )
        }
    }

    @ViewBuilder
    private var alertsTimelineView: some View {
        if session.alertTimeline.isEmpty {
            emptyListView(
                icon: "bell.slash",
                title: localization.text("radar.empty.no_alerts_title"),
                subtitle: localization.text("radar.empty.no_alerts_subtitle", "\(session.preferences.maxDepth)", "\(session.preferences.burstThresholdMB)")
            )
        } else {
            List(session.alertTimeline) { record in
                HStack(spacing: 11) {
                    FreshIconBadge(
                        systemName: "flame.fill",
                        color: SpaceGuardTheme.alertCoral,
                        size: 30,
                        iconSize: 13
                    )
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(verbatim: record.displayPath)
                                .font(.callout.monospaced())
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .help(record.displayPath)
                            depthTag(record.depth)
                            if worktreeMonitor?.isPathInsideKnownWorktree(record.displayPath) == true {
                                worktreeTagButton
                            }
                        }
                        Text(record.detectedAt.formatted(date: .abbreviated, time: .standard))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text(verbatim: record.isNewDirectory ? formatBytes(record.deltaBytes) : formatDelta(record.deltaBytes))
                        .font(.system(.callout, design: .rounded, weight: .bold))
                        .monospacedDigit()
                        .foregroundStyle(SpaceGuardTheme.alertCoral)
                    acknowledgeButtons(relativePath: record.relativePath)
                    rowUtilityButtons(displayPath: record.displayPath)
                }
                .padding(.vertical, 4)
            }
            .listStyle(.inset)
            .scrollContentBackground(.hidden)
        }
    }

    @ViewBuilder
    private var topUsageListView: some View {
        if let summary = session.summary, !summary.topUsage.isEmpty {
            List(summary.topUsage) { row in
                HStack(spacing: 11) {
                    FreshIconBadge(
                        systemName: row.isDirectory ? "folder.fill" : "doc.fill",
                        color: SpaceGuardTheme.brandTeal,
                        size: 28,
                        iconSize: 12
                    )
                    Text(verbatim: row.displayPath)
                        .font(.callout.monospaced())
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(row.displayPath)
                    depthTag(row.depth)
                    Spacer()
                    Text(verbatim: formatBytes(row.observedBytes))
                        .font(.callout.monospacedDigit().weight(.medium))
                    rowUtilityButtons(displayPath: row.displayPath)
                }
                .padding(.vertical, 3)
            }
            .listStyle(.inset)
            .scrollContentBackground(.hidden)
        } else {
            emptyListView(
                icon: "folder.badge.questionmark",
                title: localization.text("radar.empty.no_usage_title"),
                subtitle: localization.text("radar.empty.no_usage_subtitle", "\(session.preferences.maxDepth)")
            )
        }
    }

    private var worktreeTagButton: some View {
        Button {
            onOpenWorktrees?()
        } label: {
            FreshPillBadge(title: "Worktree", color: SpaceGuardTheme.brandTeal)
        }
        .buttonStyle(.plain)
        .help(localization.text("worktree.radar.tag_help"))
    }

    private func worktreeGuardianBanner(
        monitor: WorktreeMonitorController,
        summary: WorktreeGuardianSummary
    ) -> some View {
        FreshCard(padding: 10, cornerRadius: 11, tint: SpaceGuardTheme.brandTeal) {
            HStack(spacing: 8) {
                Image(systemName: "arrow.triangle.branch")
                    .foregroundStyle(SpaceGuardTheme.brandTeal)
                Text(
                    localization.text(
                        "worktree.guardian.radar_banner",
                        "\(summary.recommendedCount)",
                        ByteFormatters.formatBytes(summary.recommendedBytes)
                    )
                )
                .font(.caption)
                Spacer()
                Button(localization.text("worktree.guardian.action_review")) {
                    onOpenWorktrees?()
                }
                .buttonStyle(.fresh(.subtle(SpaceGuardTheme.brandTeal), size: .mini))

                Button(localization.text("worktree.guardian.action_snooze")) {
                    monitor.snoozeReminders(days: 7)
                }
                .buttonStyle(.fresh(.subtle(), size: .mini))
            }
        }
    }

    private func depthTag(_ depth: Int) -> some View {
        Text("L\(depth)")
            .font(.caption2.monospacedDigit().weight(.medium))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            .foregroundStyle(.secondary)
    }

    private func acknowledgeButtons(relativePath: String) -> some View {
        HStack(spacing: 5) {
            Button {
                session.acknowledgeDirectory(relativePath: relativePath, kind: .known)
            } label: {
                Label(localization.text("radar.ack.known"), systemImage: "checkmark.circle")
            }
            .buttonStyle(.fresh(.subtle(SpaceGuardTheme.brandTeal), size: .mini))
            .help(localization.text("radar.ack.known_help"))

            Button {
                session.acknowledgeDirectory(relativePath: relativePath, kind: .deleted)
            } label: {
                Label(localization.text("radar.ack.deleted"), systemImage: "minus.circle")
            }
            .buttonStyle(.fresh(.subtle(SpaceGuardTheme.brandSky), size: .mini))
            .help(localization.text("radar.ack.deleted_help"))
        }
    }

    private func rowUtilityButtons(displayPath: String) -> some View {
        HStack(spacing: 6) {
            Button {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: displayPath)])
            } label: {
                Image(systemName: "folder")
                    .font(.caption)
            }
            .buttonStyle(.fresh(.subtle(), size: .mini))
            .help(localization.text("common.reveal_in_finder"))

            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(displayPath, forType: .string)
            } label: {
                Image(systemName: "doc.on.doc")
                    .font(.caption)
            }
            .buttonStyle(.fresh(.subtle(), size: .mini))
            .help(localization.text("common.copy_path"))
        }
    }

    private func emptyListView(icon: String, title: String, subtitle: String) -> some View {
        VStack(alignment: .center, spacing: 10) {
            Spacer()
            FreshIconBadge(
                systemName: icon,
                color: SpaceGuardTheme.brandTeal,
                size: 46,
                iconSize: 22
            )
            Text(verbatim: title)
                .font(.headline)
            Text(verbatim: subtitle)
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420)
            Spacer()
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func selectVolumeRoot() {
        guard openPanel == nil else { return }
        let picker = NSOpenPanel()
        picker.canChooseDirectories = true
        picker.canChooseFiles = false
        picker.allowsMultipleSelection = false
        picker.resolvesAliases = false
        picker.directoryURL = URL(fileURLWithPath: "/Volumes", isDirectory: true)
        picker.prompt = localization.text("radar.volume.select_prompt")
        openPanel = picker
        picker.begin { response in
            guard openPanel === picker else { return }
            openPanel = nil
            if response == .OK, let url = picker.url {
                session.chooseVolume(url)
            }
        }
    }

    private func formatBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: max(0, bytes), countStyle: .file)
    }

    private func formatDelta(_ bytes: Int64) -> String {
        let prefix = bytes > 0 ? "+" : ""
        return prefix + ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private func scanModeLabel(mode: BurstRadarMonitorSession.ScanMode, milliseconds: Int) -> String {
        let durationText = milliseconds >= 1_000
            ? String(format: "%.1fs", Double(milliseconds) / 1_000.0)
            : "\(milliseconds)ms"
        switch mode {
        case .fullBaseline:
            return localization.text("radar.scan_mode.baseline", durationText)
        case .fullRescan:
            return localization.text("radar.scan_mode.full", durationText)
        case let .incremental(branchCount):
            return localization.text("radar.scan_mode.incremental", "\(branchCount)", durationText)
        }
    }
}
