import SwiftUI

/// 主窗口总览页：完全基于本机真实磁盘容量、FDA 授权状态、实时空间守护与已存目录摘要。
struct OverviewPage: View {
    let monitor: SelectedDirectoryMonitor
    let volumeGrowth: VolumeGrowthSession?
    let burstRadar: BurstRadarMonitorSession?
    let fdaChecker: FDAChecker
    let localization: LocalizationController
    let capacitySummary: DiskCapacitySummary?
    let onUpdateCapacitySummary: (DiskCapacitySummary?) -> Void
    let onOpenUninstall: (() -> Void)?
    let onPresentFDAGuide: (() -> Void)?
    let onGuideNavigate: (OverviewGuideDestination) -> Void

    private let readVolumeCapacity: @Sendable () -> DiskCapacitySummary?

    init(
        monitor: SelectedDirectoryMonitor = SelectedDirectoryMonitor(),
        volumeGrowth: VolumeGrowthSession? = nil,
        burstRadar: BurstRadarMonitorSession? = nil,
        fdaChecker: FDAChecker,
        localization: LocalizationController,
        capacitySummary: DiskCapacitySummary? = nil,
        onUpdateCapacitySummary: @escaping (DiskCapacitySummary?) -> Void = { _ in },
        readVolumeCapacity: @escaping @Sendable () -> DiskCapacitySummary? = { LocalVolumeCapacityReader.readCapacity() },
        onOpenUninstall: (() -> Void)? = nil,
        onPresentFDAGuide: (() -> Void)? = nil,
        onGuideNavigate: @escaping (OverviewGuideDestination) -> Void
    ) {
        self.monitor = monitor
        self.volumeGrowth = volumeGrowth
        self.burstRadar = burstRadar
        self.fdaChecker = fdaChecker
        self.localization = localization
        self.capacitySummary = capacitySummary
        self.onUpdateCapacitySummary = onUpdateCapacitySummary
        self.readVolumeCapacity = readVolumeCapacity
        self.onOpenUninstall = onOpenUninstall
        self.onPresentFDAGuide = onPresentFDAGuide
        self.onGuideNavigate = onGuideNavigate
    }

    /// 总览页顶部独立展示的实时空间守护只读摘要。
    struct LiveMonitorSummary: Equatable {
        let monitoredPath: String?
        let statusText: String
        let currentRootDeltaBytes: Int64?
        let hasInterruptionGap: Bool
        let gapRootDeltaBytes: Int64?
        let showsEventLossNotice: Bool
        let showsRevocationFailure: Bool

        /// 根据断档净差是否可计算返回准确文案，避免在无比较端点时误称已记录净差。
        func gapDescription(isEnglish: Bool) -> String {
            if gapRootDeltaBytes != nil {
                return isEnglish
                    ? "Restart gap net delta (not continuous)"
                    : "含重启断档净差（退出期间非连续监控）"
            }
            return isEnglish
                ? "Restart interrupted (not continuous) · gap delta unknown"
                : "退出期间未连续监控 · 断档净变化未知"
        }
    }

    /// 监控空闲且无待重试撤销时返回 `nil`。
    var liveMonitorSummary: LiveMonitorSummary? {
        guard monitor.phase != .idle || monitor.resumeRevocationFailed else { return nil }
        let monitoredPath = monitor.path.flatMap { $0.isEmpty ? nil : $0 }
        let currentRootDeltaBytes: Int64? = {
            guard monitor.active || monitor.phase == .stopped,
                  case let .comparison(current, baseline, _) = monitor.comparison else { return nil }
            return current.coverage.rootAllocatedBytes - baseline.coverage.rootAllocatedBytes
        }()
        let gapRootDeltaBytes: Int64? = {
            guard case let .comparison(current, prior, _) = monitor.interruptionGap?.comparison else { return nil }
            return current.coverage.rootAllocatedBytes - prior.coverage.rootAllocatedBytes
        }()
        return LiveMonitorSummary(
            monitoredPath: monitoredPath,
            statusText: monitor.status(english: isEnglish),
            currentRootDeltaBytes: currentRootDeltaBytes,
            hasInterruptionGap: monitor.interruptionGap != nil,
            gapRootDeltaBytes: gapRootDeltaBytes,
            showsEventLossNotice: monitor.eventLossOccurred,
            showsRevocationFailure: monitor.resumeRevocationFailed
        )
    }

    /// 真实卷守护处于空闲态时返回 `nil`。
    var liveVolumeGrowthSummary: MenuBarVolumeGrowthSummary? {
        guard let volumeGrowth else { return nil }
        return MenuBarVolumeGrowthSummary.from(volumeGrowth, english: isEnglish)
    }

    /// 切回空间守护页并选中正式监控选项卡。
    func openSpaceMonitor() {
        monitor.reveal()
        onGuideNavigate(.growth)
    }

    /// 切回空间守护页查看真实卷守护。
    func openVolumeMonitor() {
        onGuideNavigate(.growth)
    }

    /// 渲染真实卷守护顶部只读横幅。
    func liveVolumeGrowthBanner(
        _ summary: MenuBarVolumeGrowthSummary,
        showsUninstallButton: Bool = true
    ) -> some View {
        OverviewVolumeGrowthBannerView(
            summary: summary,
            english: isEnglish,
            onOpenUninstall: showsUninstallButton ? onOpenUninstall : nil,
            onOpenMonitor: openVolumeMonitor,
            onPause: { volumeGrowth?.pause() },
            onResume: { volumeGrowth?.resume() },
            onStop: { volumeGrowth?.stop() }
        )
    }

    private var isEnglish: Bool { localization.effectiveLocaleIdentifier.hasPrefix("en") }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            let summary = liveMonitorSummary
            let volumeSummary = liveVolumeGrowthSummary
            if summary == nil, volumeSummary == nil, onOpenUninstall != nil {
                HStack(spacing: 12) {
                    uninstallButton
                    monitorButton
                }
                .controlSize(.large)
                .padding(.horizontal, 12)
                .padding(.top, 12)
            }
            if let summary {
                liveMonitorBanner(summary)
                    .padding(.horizontal, 12)
                    .padding(.top, 12)
                Divider()
                    .padding(.top, 10)
            }
            if let volumeSummary {
                liveVolumeGrowthBanner(volumeSummary, showsUninstallButton: summary == nil)
                    .padding(.horizontal, 12)
                    .padding(.top, 12)
                Divider()
                    .padding(.top, 10)
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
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
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .topLeading)
            }
        }
        .onAppear {
            if capacitySummary == nil, let measured = readVolumeCapacity() {
                onUpdateCapacitySummary(measured)
            }
        }
    }

    private var headerSection: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(isEnglish ? "SpaceGuard 1.0 Overview" : "SpaceGuard 1.0 总览")
                    .font(.title2.bold())
                Text(isEnglish
                     ? "Real-time disk capacity, 5-level burst directory radar, and complete app uninstaller."
                     : "本机实时磁盘容量、根目录 ≤5 层暴增目录雷达与软件彻底卸载。")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
    }

    private func burstRadarOverviewCard(_ radar: BurstRadarMonitorSession) -> some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label(
                        isEnglish ? "Burst Directory Radar" : "暴增目录雷达监控",
                        systemImage: "waveform.path.ecg"
                    )
                    .font(.headline)
                    Spacer()
                    Text(isEnglish
                         ? "Depth ≤\(radar.preferences.maxDepth) · Alert ≥\(radar.preferences.burstThresholdMB) MB"
                         : "最多 \(radar.preferences.maxDepth) 层 · 阈值 \(radar.preferences.burstThresholdMB) MB")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                if radar.isRunning, let summary = radar.summary {
                    HStack(spacing: 16) {
                        Text(isEnglish
                             ? "Volume net delta: \(GrowthDiffViewModel.formatDeltaBytes(summary.rootNetBytes))"
                             : "卷根净变化：\(GrowthDiffViewModel.formatDeltaBytes(summary.rootNetBytes))")
                            .font(.callout.bold().monospacedDigit())
                        if !summary.burstAlerts.isEmpty {
                            Text(isEnglish ? "\(summary.burstAlerts.count) burst alert(s)" : "\(summary.burstAlerts.count) 个暴增告警")
                                .font(.caption.bold())
                                .foregroundStyle(.red)
                        }
                    }

                    if !summary.topThreeGrowing.isEmpty {
                        ForEach(summary.topThreeGrowing) { item in
                            HStack {
                                Image(systemName: item.isBurstAlert ? "flame.fill" : "folder")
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
                } else {
                    Text(isEnglish
                         ? "Radar is idle. Start monitoring to detect rapidly growing folders up to \(radar.preferences.maxDepth) levels deep."
                         : "雷达尚未启动。开启监控后将实时追踪根目录下沉最多 \(radar.preferences.maxDepth) 层的暴增目录。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                HStack(spacing: 8) {
                    if !radar.isRunning {
                        Button(isEnglish ? "Start Radar" : "开始雷达监控") {
                            radar.start()
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    } else if radar.phase == .paused {
                        Button(isEnglish ? "Resume" : "继续监控") {
                            radar.resume()
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    } else {
                        Button(isEnglish ? "Pause" : "暂停") {
                            radar.pause()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                    Button(isEnglish ? "Open Burst Radar" : "打开暴增雷达") {
                        onGuideNavigate(.growth)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
            .padding(6)
        }
    }

    private var volumeCapacityCard: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label(
                        isEnglish ? "Local System Volume (/)" : "本机系统卷实时容量 (/)",
                        systemImage: "internaldrive"
                    )
                    .font(.headline)
                    Spacer()
                    Button(isEnglish ? "Refresh Volume" : "刷新卷容量") {
                        onUpdateCapacitySummary(readVolumeCapacity())
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                if let capacity = capacitySummary {
                    ProgressView(value: capacity.usedRatio)
                        .tint(capacity.isLowSpaceWarning ? .orange : .accentColor)

                    HStack(spacing: 20) {
                        capacityMetric(
                            title: isEnglish ? "Total" : "总容量",
                            bytes: capacity.totalBytes
                        )
                        capacityMetric(
                            title: isEnglish ? "Used" : "已用空间",
                            bytes: capacity.usedBytes
                        )
                        capacityMetric(
                            title: isEnglish ? "Available" : "可用空间",
                            bytes: capacity.availableBytes
                        )
                    }
                } else {
                    Text(
                        isEnglish
                            ? "System volume capacity has not been loaded yet. Click Refresh Volume to read real disk usage."
                            : "尚未读取本机系统卷容量，点击「刷新卷容量」获取真实磁盘占用。"
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }
            .padding(6)
        }
    }

    private func capacityMetric(title: String, bytes: UInt64) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .file))
                .font(.subheadline.monospacedDigit().bold())
        }
    }

    private var quickNavigationSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(isEnglish ? "Quick Navigation" : "快捷导航")
                .font(.headline)
            HStack(spacing: 10) {
                ForEach(OverviewGuideDestination.allCases) { destination in
                    Button(destination.actionTitle) {
                        onGuideNavigate(destination)
                    }
                    .buttonStyle(.bordered)
                }
            }
        }
    }

    @ViewBuilder
    private var uninstallButton: some View {
        if let onOpenUninstall {
            Button(isEnglish ? "Uninstall App" : "卸载 App", action: onOpenUninstall)
                .accessibilityIdentifier("overview.uninstall")
        }
    }

    private var monitorButton: some View {
        Button(isEnglish ? "Open Space Monitor" : "打开空间守护", action: openSpaceMonitor)
            .accessibilityIdentifier("overview.monitor")
    }

    func liveMonitorBanner(_ summary: LiveMonitorSummary) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(isEnglish ? "Live Space Monitor" : "实时空间守护")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                uninstallButton.controlSize(.small)
                monitorButton.controlSize(.small)
            }
            if let path = summary.monitoredPath {
                Text(path)
                    .font(.caption.monospaced())
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(.secondary)
                    .help(path)
            }
            Text(summary.statusText)
                .font(.caption)
                .foregroundStyle(.secondary)
            if let delta = summary.currentRootDeltaBytes {
                HStack {
                    Text(isEnglish ? "Watched folder net change" : "监控目录净变化")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(GrowthDiffViewModel.formatDeltaBytes(delta))
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .foregroundStyle(.primary)
                }
            }
            if summary.hasInterruptionGap {
                HStack {
                    Text(summary.gapDescription(isEnglish: isEnglish))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    if let gapDelta = summary.gapRootDeltaBytes {
                        Text(GrowthDiffViewModel.formatDeltaBytes(gapDelta))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            }
            if summary.showsEventLossNotice {
                Text(isEnglish
                     ? "Filesystem events were dropped; intermediate changes are unknown."
                     : "监控期间曾丢失事件，中间变化未知。")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            if summary.showsRevocationFailure {
                HStack {
                    Text(isEnglish
                         ? "Could not revoke saved resume config; old entry may remain on disk."
                         : "未能撤销续跑配置，旧记录仍可能保留在磁盘上。")
                        .font(.caption)
                        .foregroundStyle(.red)
                    Spacer()
                    Button(isEnglish ? "Retry revoking resume" : "重试撤销续跑") {
                        monitor.retryRevokeResumeConfig()
                    }
                    .controlSize(.small)
                }
            }
        }
        .padding(12)
        .background(Color.accentColor.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(Color.secondary.opacity(0.25), lineWidth: 1)
        )
    }
}
