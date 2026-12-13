import SwiftUI

/// 主窗口总览：真实功能入口与守护状态在前，下方的示例与已存摘要独立切换。
struct OverviewExamplePage: View {
    let monitor: SelectedDirectoryMonitor
    let volumeGrowth: VolumeGrowthSession?
    let fdaChecker: FDAChecker
    let localization: LocalizationController
    let onOpenUninstall: (() -> Void)?
    let onGuideNavigate: (OverviewGuideDestination) -> Void

    @State private var showingSavedDirectory = false
    @State private var scenario: InsightExampleScenario = .standard
    @State private var viewModel: OverviewDashboardViewModel

    init(
        monitor: SelectedDirectoryMonitor = SelectedDirectoryMonitor(),
        volumeGrowth: VolumeGrowthSession? = nil,
        fdaChecker: FDAChecker,
        localization: LocalizationController,
        onOpenUninstall: (() -> Void)? = nil,
        onGuideNavigate: @escaping (OverviewGuideDestination) -> Void
    ) {
        self.monitor = monitor
        self.volumeGrowth = volumeGrowth
        self.fdaChecker = fdaChecker
        self.localization = localization
        self.onOpenUninstall = onOpenUninstall
        self.onGuideNavigate = onGuideNavigate
        let initial = InsightExampleDataset.payload(for: .standard)
        _viewModel = State(
            initialValue: OverviewDashboardViewModel(
                capacityBreakdown: initial.capacityBreakdown,
                coverageSummary: initial.coverageSummary,
                historicalBatches: initial.historicalBatches,
                currentBatch: initial.currentBatch,
                topGrowthWindow: .twentyFourHours,
                onRequestNavigate: onGuideNavigate
            )
        )
    }

    /// 总览页顶部独立展示的实时空间守护只读摘要（与下方示例/已存目录数据严格隔离）。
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

    /// 监控空闲且无待重试撤销时返回 `nil`，完全保留原总览页交互。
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

    /// 真实卷守护处于空闲态时返回 `nil`，确保默认总览页布局零变化。
    var liveVolumeGrowthSummary: MenuBarVolumeGrowthSummary? {
        guard let volumeGrowth else { return nil }
        return MenuBarVolumeGrowthSummary.from(volumeGrowth, english: isEnglish)
    }

    /// 切回空间守护页并选中正式监控选项卡。
    func openSpaceMonitor() {
        monitor.reveal()
        onGuideNavigate(.growth)
    }

    /// 切回空间守护页查看真实卷守护，不强制切到旧单目录选项卡。
    func openVolumeMonitor() {
        onGuideNavigate(.growth)
    }

    /// 渲染真实卷守护顶部只读横幅（支持测试直接注入合成摘要）。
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
            HStack {
                Button(localization.text("growth.history.example")) { showingSavedDirectory = false }
                    .disabled(!showingSavedDirectory)
                Button(isEnglish ? "Saved folder summary" : "已存目录摘要") { showingSavedDirectory = true }
                    .disabled(showingSavedDirectory)
            }
            .padding(12)
            if showingSavedDirectory {
                SelectedDirectoryOverviewView(isEnglish: isEnglish)
            } else {
                exampleContent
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
                Text(isEnglish
                     ? "Live Space Monitor (real local data, not sample)"
                     : "实时空间守护（本机实测，非示例数据）")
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

    /// 示例总览页固定使用被动只读说明模式，不暴露 FDA 操作入口。
    static let fdaPresentationMode: LocalFDAPresentationMode = .passiveNoticeOnly

    /// 生产渲染实际消费的本机权限被动说明组件。
    var fdaNoticeSection: LocalFDAGuideSection {
        LocalFDAGuideSection(
            fdaChecker: fdaChecker,
            localization: localization,
            mode: Self.fdaPresentationMode
        )
    }

    private var isEnglish: Bool { localization.effectiveLocaleIdentifier.hasPrefix("en") }

    private var exampleContent: some View {
        VStack(alignment: .leading, spacing: 0) {
            InsightExampleBanner(
                title: localization.text(AppDestination.overview.titleKey),
                scenario: $scenario
            )

            OverviewDashboardView(viewModel: viewModel, presentation: .example) {
                VStack(alignment: .leading, spacing: 14) {
                    fdaNoticeSection
                    Divider()
                }
            }
        }
        .onChange(of: scenario) { _, nextScenario in
            let payload = InsightExampleDataset.payload(for: nextScenario)
            viewModel.updateOverview(
                capacityBreakdown: payload.capacityBreakdown,
                coverageSummary: payload.coverageSummary,
                historicalBatches: payload.historicalBatches,
                currentBatch: payload.currentBatch
            )
        }
    }
}
