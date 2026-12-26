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

    @State private var selectedSection: ListSection = .growth
    @State private var openPanel: NSOpenPanel?

    private var isEnglish: Bool {
        localization.effectiveLocaleIdentifier.hasPrefix("en")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            headerSection
            controlBar
            if session.hasPendingDepthChange {
                pendingDepthChangeBanner
            }
            if session.deferredDueToHighLoad {
                highLoadDeferredBanner
            }
            if case let .failed(message) = session.phase {
                FreshCard(padding: 12, cornerRadius: 12, tint: SpaceGuardTheme.warmAmber) {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(SpaceGuardTheme.warmAmber)
                        Text(verbatim: BurstRadarMonitorSession.localizedFailureMessage(message, isEnglish: isEnglish))
                            .font(.callout)
                            .foregroundStyle(SpaceGuardTheme.warmAmber)
                    }
                }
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
                    Text(word("暴增目录雷达监控", "Burst Directory Radar"))
                        .font(.system(.title2, design: .rounded, weight: .bold))
                    statusBadge
                }
                Text(word("实时捕捉异常膨胀的目录，第一时间定位空间去向",
                          "Catch fast-growing folders in real time."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Spacer()
            HStack(spacing: 6) {
                FreshPillBadge(
                    title: word("深度 ≤\(session.preferences.maxDepth) 层", "Depth ≤\(session.preferences.maxDepth)"),
                    color: SpaceGuardTheme.brandTeal
                )
                FreshPillBadge(
                    title: word("阈值 \(session.preferences.burstThresholdMB) MB", "Alert \(session.preferences.burstThresholdMB) MB"),
                    color: SpaceGuardTheme.brandSky
                )
                Button {
                    onOpenSettings()
                } label: {
                    Label(word("设置", "Settings"), systemImage: "slider.horizontal.3")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
    }

    private var statusBadge: some View {
        let (title, color): (String, Color) = {
            switch session.phase {
            case .idle:
                return (word("未启动", "Idle"), .secondary)
            case .buildingBaseline:
                return (word("建立基线中", "Baselining"), SpaceGuardTheme.brandSky)
            case .monitoring:
                if session.deferredDueToHighLoad {
                    return (word("错峰等待空闲", "Waiting for Idle CPU"), SpaceGuardTheme.warmAmber)
                }
                return (word("监控中", "Monitoring"), SpaceGuardTheme.healthyGreen)
            case .scanningDelta:
                return (word("复扫对比中", "Scanning"), SpaceGuardTheme.brandSky)
            case .paused:
                return (word("已暂停", "Paused"), SpaceGuardTheme.warmAmber)
            case .failed:
                return (word("异常", "Error"), SpaceGuardTheme.alertCoral)
            }
        }()
        return FreshPillBadge(title: title, color: color)
    }

    private var controlBar: some View {
        FreshCard(padding: 12, cornerRadius: 12) {
            HStack(spacing: 10) {
                Menu {
                    Button(word("启动盘 · 数据卷 (/)", "Startup · Data (/)")) {
                        session.chooseVolume(URL(fileURLWithPath: VolumeScanTarget.startupData, isDirectory: true))
                    }
                    Button(word("选择其他已挂载卷…", "Choose Another Volume…")) {
                        selectVolumeRoot()
                    }
                } label: {
                    Label(session.targetDisplayLabel(isEnglish: isEnglish), systemImage: "internaldrive.fill")
                        .lineLimit(1)
                }
                .menuStyle(.borderedButton)
                .disabled(session.isRunning || openPanel != nil)

                if !session.isRunning {
                    Button {
                        fdaChecker.refresh()
                        session.start()
                    } label: {
                        Label(word("开始雷达监控", "Start Radar"), systemImage: "play.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(SpaceGuardTheme.brandTeal)
                    .disabled(session.target == nil)
                } else {
                    if session.phase == .paused {
                        Button {
                            session.resume()
                        } label: {
                            Label(word("继续监控", "Resume"), systemImage: "play.fill")
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(SpaceGuardTheme.brandTeal)
                    } else {
                        Button {
                            session.rescanNow()
                        } label: {
                            Label(word("立即复扫", "Scan Now"), systemImage: "arrow.clockwise")
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(SpaceGuardTheme.brandTeal)
                        .disabled(session.isBusyScanning)

                        Button {
                            session.pause()
                        } label: {
                            Label(word("暂停", "Pause"), systemImage: "pause.fill")
                        }
                        .buttonStyle(.bordered)
                    }

                    Button(word("停止监控", "Stop")) {
                        session.stop()
                    }
                    .buttonStyle(.bordered)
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
                        Label(word("开启完全磁盘访问权限…", "Enable Full Disk Access…"), systemImage: "lock.shield")
                    }
                    .buttonStyle(.bordered)
                    .tint(SpaceGuardTheme.warmAmber)
                    .controlSize(.small)
                }
            }
        }
    }

    private var pendingDepthChangeBanner: some View {
        FreshCard(padding: 11, cornerRadius: 12, tint: SpaceGuardTheme.warmAmber) {
            HStack(spacing: 10) {
                Image(systemName: "arrow.triangle.2.circlepath")
                    .foregroundStyle(SpaceGuardTheme.warmAmber)
                Text(word("设置中的监控深度已修改为 \(session.preferences.maxDepth) 层（当前基线为 \(session.activeDepth) 层）。",
                          "Max depth changed to \(session.preferences.maxDepth) in Settings (active baseline is \(session.activeDepth))."))
                    .font(.caption)
                Spacer()
                Button(word("按新层级重建基线", "Rebuild Baseline")) {
                    session.restartWithUpdatedDepth()
                }
                .controlSize(.small)
                .buttonStyle(.borderedProminent)
                .tint(SpaceGuardTheme.brandTeal)
            }
        }
    }

    private var highLoadDeferredBanner: some View {
        FreshCard(padding: 11, cornerRadius: 12, tint: SpaceGuardTheme.warmAmber) {
            HStack(spacing: 10) {
                Image(systemName: "cpu")
                    .foregroundStyle(SpaceGuardTheme.warmAmber)
                Text(verbatim: isEnglish
                     ? "System CPU is busy\(session.lastSystemCPUPercent.map { " (\($0)%)" } ?? "") · rescan deferred automatically until idle."
                     : (session.deferReason ?? "当前系统 CPU 较忙，已自动错峰等待空闲后再复扫"))
                    .font(.caption)
                Spacer()
                Button(word("仍立即复扫", "Scan Anyway")) {
                    session.rescanNow()
                }
                .controlSize(.small)
                .buttonStyle(.bordered)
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
                             ? word("正在建立 \(session.activeDepth) 层空间基线…", "Building \(session.activeDepth)-level baseline…")
                             : word("正在复扫并计算目录增量…", "Scanning directory deltas…"))
                            .font(.callout.weight(.medium))
                        Text(word("已检查 \(session.visitedEntries) 项元数据", "\(session.visitedEntries) entries checked"))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
            } else if let summary = session.summary {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 10) {
                        FreshMetricTile(
                            title: word("卷根净变化", "Volume Net Delta"),
                            value: formatDelta(summary.rootNetBytes),
                            accent: summary.rootNetBytes >= session.preferences.burstThresholdBytes
                                ? SpaceGuardTheme.alertCoral
                                : .primary
                        )
                        FreshMetricTile(
                            title: word("暴增告警目录", "Burst Alerts"),
                            value: "\(summary.burstAlerts.count)",
                            accent: summary.burstAlerts.isEmpty ? SpaceGuardTheme.healthyGreen : SpaceGuardTheme.alertCoral
                        )
                        FreshMetricTile(
                            title: word("增长 / 新增目录", "Growing / New"),
                            value: "\(summary.totalGrowingCount)",
                            accent: SpaceGuardTheme.brandSky
                        )
                    }
                    HStack(spacing: 14) {
                        Label(
                            word("基线 \(summary.baselineAt.formatted(date: .omitted, time: .standard))",
                                 "Baseline \(summary.baselineAt.formatted(date: .omitted, time: .standard))"),
                            systemImage: "clock"
                        )
                        Label(
                            word("最近复扫 \(summary.latestAt.formatted(date: .omitted, time: .standard))",
                                 "Latest \(summary.latestAt.formatted(date: .omitted, time: .standard))"),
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
                                title: word("检测到写入，即将自动复扫…", "Writes detected; rescan queued…"),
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
                    Text(word("点击「开始雷达监控」建立前 \(session.preferences.maxDepth) 层空间基线，随后自动捕获暴增目录。",
                              "Click Start Radar to capture a \(session.preferences.maxDepth)-level baseline and detect rapidly growing folders."))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
            }
        }
    }

    private var hotWriteStrip: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(word("实时活跃写入目录（已归并至 ≤\(session.activeDepth) 层）",
                      "Live Write Activity (rolled up to ≤\(session.activeDepth) levels)"))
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
                Text(word("暴增与增长榜单", "Growing & Burst")).tag(ListSection.growth)
                Text(word("暴增告警记录 (\(session.alertTimeline.count))", "Burst Alerts (\(session.alertTimeline.count))"))
                    .tag(ListSection.alerts)
                Text(word("当前大目录占用（≤\(session.activeDepth) 层）", "Top Usage (≤\(session.activeDepth) levels)"))
                    .tag(ListSection.topUsage)
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            if session.acknowledgedDirectoryCount > 0 {
                HStack(spacing: 6) {
                    FreshPillBadge(
                        title: word("已标记 \(session.acknowledgedDirectoryCount) 项",
                                    "\(session.acknowledgedDirectoryCount) marked"),
                        color: SpaceGuardTheme.brandTeal
                    )
                    Button(word("恢复显示", "Restore")) {
                        session.clearAcknowledgments()
                    }
                    .controlSize(.small)
                    .buttonStyle(.bordered)
                    .help(word("清除所有「已知 / 已删」标记，恢复按初始基线对比",
                               "Clear all Known / Deleted marks and compare against original baseline"))
                }
            }

            if selectedSection == .alerts, !session.alertTimeline.isEmpty {
                Button(word("清空记录", "Clear")) {
                    session.clearAlertTimeline()
                }
                .controlSize(.small)
                .buttonStyle(.bordered)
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
                    title: word("暂未发现净增长或新出现的目录", "No growing or new directories detected yet"),
                    subtitle: word("写入文件后雷达会在防抖结束自动复扫对比，你也可以点击「立即复扫」。",
                                   "Changes will be compared automatically after writes settle, or click Scan Now.")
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
                                if item.isBurstAlert {
                                    FreshPillBadge(title: word("暴增", "BURST"), color: SpaceGuardTheme.alertCoral)
                                }
                                if item.isNewDirectory {
                                    FreshPillBadge(title: word("新出现", "NEW"), color: SpaceGuardTheme.brandSky)
                                }
                            }
                            Text(word("当前占用：\(formatBytes(item.currentBytes))", "Current: \(formatBytes(item.currentBytes))"))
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
                title: word("雷达尚未启动", "Radar is not running"),
                subtitle: word("点击上方「开始雷达监控」后，这里将按增长量降序实时展示前 \(session.preferences.maxDepth) 层的暴增目录。",
                               "Click Start Radar above to monitor growing folders up to \(session.preferences.maxDepth) levels deep.")
            )
        }
    }

    @ViewBuilder
    private var alertsTimelineView: some View {
        if session.alertTimeline.isEmpty {
            emptyListView(
                icon: "bell.slash",
                title: word("本次监控尚未触发暴增告警", "No burst alerts triggered in this session"),
                subtitle: word("当任意 ≤\(session.preferences.maxDepth) 层目录净增长达到 \(session.preferences.burstThresholdMB) MB 时会自动记录在此。",
                               "Any folder within \(session.preferences.maxDepth) levels growing by at least \(session.preferences.burstThresholdMB) MB will be logged here.")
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
                title: word("暂无目录占用快照", "No directory usage snapshot yet"),
                subtitle: word("启动雷达监控后，将展示根目录下沉最多 \(session.preferences.maxDepth) 层的大目录排行。",
                               "Start radar monitoring to view top directories up to \(session.preferences.maxDepth) levels deep.")
            )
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
                Label(word("已知", "Known"), systemImage: "checkmark.circle")
                    .font(.caption2.weight(.medium))
            }
            .buttonStyle(.bordered)
            .tint(SpaceGuardTheme.brandTeal)
            .controlSize(.mini)
            .help(word("标为已知：忽略本次增长并从榜单及记录移除；后续再次增长会重新出现",
                       "Mark as known: hide current growth from list and alerts; reappears if it grows again"))

            Button {
                session.acknowledgeDirectory(relativePath: relativePath, kind: .deleted)
            } label: {
                Label(word("已删", "Deleted"), systemImage: "minus.circle")
                    .font(.caption2.weight(.medium))
            }
            .buttonStyle(.bordered)
            .tint(SpaceGuardTheme.brandSky)
            .controlSize(.mini)
            .help(word("标为已删：从榜单及记录移除并立即刷新该目录水位；后续再次增长会重新出现",
                       "Mark as deleted: remove from list and alerts and refresh baseline; reappears on future growth"))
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
            .buttonStyle(.bordered)
            .controlSize(.mini)
            .help(word("在访达中显示", "Reveal in Finder"))

            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(displayPath, forType: .string)
            } label: {
                Image(systemName: "doc.on.doc")
                    .font(.caption)
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)
            .help(word("复制路径", "Copy Path"))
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
        picker.prompt = word("选择卷根", "Select Volume")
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
            return word("整卷基线 · \(durationText)", "Baseline · \(durationText)")
        case .fullRescan:
            return word("整卷复扫 · \(durationText)", "Full scan · \(durationText)")
        case let .incremental(branchCount):
            return word("局部增量 (\(branchCount) 分支) · \(durationText)", "Incremental (\(branchCount)) · \(durationText)")
        }
    }

    private func word(_ zh: String, _ en: String) -> String {
        isEnglish ? en : zh
    }
}
