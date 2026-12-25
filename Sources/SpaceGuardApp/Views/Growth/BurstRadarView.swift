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
            if case let .failed(message) = session.phase {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(verbatim: message)
                        .font(.callout)
                        .foregroundStyle(.orange)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
            }
            statusOverviewCard
            if !session.hotDirectories.isEmpty, session.isRunning {
                hotWriteStrip
            }
            sectionPicker
            listContent
        }
        .padding(18)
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
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(word("暴增目录雷达监控", "Burst Directory Radar"))
                        .font(.title2.bold())
                    statusBadge
                }
                Text(word("持续监控本地卷根目录下沉最多 \(session.preferences.maxDepth) 层的空间暴增目录（超出层级的增长自动归并到第 \(session.preferences.maxDepth) 层）。",
                          "Continuously tracks rapidly growing folders up to \(session.preferences.maxDepth) levels deep from the volume root."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            HStack(spacing: 6) {
                infoPill(word("最大深度：\(session.preferences.maxDepth) 层", "Depth: \(session.preferences.maxDepth)"))
                infoPill(word("暴增阈值：\(session.preferences.burstThresholdMB) MB", "Threshold: \(session.preferences.burstThresholdMB) MB"))
                Button(word("修改设置…", "Settings…"), action: onOpenSettings)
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
                return (word("建立基线中", "Baselining"), .blue)
            case .monitoring:
                return (word("监控中", "Monitoring"), .green)
            case .scanningDelta:
                return (word("复扫对比中", "Scanning"), .blue)
            case .paused:
                return (word("已暂停", "Paused"), .orange)
            case .failed:
                return (word("异常", "Error"), .red)
            }
        }()
        return Text(verbatim: title)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 8)
            .padding(.vertical, 2)
            .background(color.opacity(0.16), in: Capsule())
            .foregroundStyle(color)
    }

    private func infoPill(_ title: String) -> some View {
        Text(verbatim: title)
            .font(.caption.monospacedDigit())
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(.quaternary.opacity(0.4), in: Capsule())
    }

    private var controlBar: some View {
        HStack(spacing: 10) {
            Menu {
                Button(word("启动盘 · 数据卷 (/)", "Startup · Data (/)")) {
                    session.chooseVolume(URL(fileURLWithPath: VolumeScanTarget.startupData, isDirectory: true))
                }
                Button(word("选择其他已挂载卷…", "Choose Another Volume…")) {
                    selectVolumeRoot()
                }
            } label: {
                Label(session.targetDisplayLabel, systemImage: "internaldrive")
                    .lineLimit(1)
            }
            .disabled(session.isRunning || openPanel != nil)

            if !session.isRunning {
                Button(word("开始雷达监控", "Start Radar")) {
                    fdaChecker.refresh()
                    session.start()
                }
                .buttonStyle(.borderedProminent)
                .disabled(session.target == nil)
            } else {
                if session.phase == .paused {
                    Button(word("继续监控", "Resume")) {
                        session.resume()
                    }
                    .buttonStyle(.borderedProminent)
                } else {
                    Button(word("立即复扫", "Scan Now")) {
                        session.rescanNow()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(session.isBusyScanning)

                    Button(word("暂停", "Pause")) {
                        session.pause()
                    }
                }

                Button(word("停止监控", "Stop")) {
                    session.stop()
                }
            }

            Spacer()

            if fdaChecker.status != .granted {
                Button(word("开启完全磁盘访问权限…", "Enable Full Disk Access…")) {
                    if let onPresentFDAGuide {
                        onPresentFDAGuide()
                    } else {
                        fdaChecker.openSystemSettings()
                    }
                }
                .controlSize(.small)
            }
        }
    }

    private var pendingDepthChangeBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "arrow.triangle.2.circlepath")
                .foregroundStyle(.orange)
            Text(word("设置中的监控深度已修改为 \(session.preferences.maxDepth) 层（当前基线为 \(session.activeDepth) 层）。",
                      "Max depth changed to \(session.preferences.maxDepth) in Settings (active baseline is \(session.activeDepth))."))
                .font(.caption)
            Spacer()
            Button(word("按新层级重建基线", "Rebuild Baseline")) {
                session.restartWithUpdatedDepth()
            }
            .controlSize(.small)
            .buttonStyle(.borderedProminent)
        }
        .padding(10)
        .background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
    }

    private var statusOverviewCard: some View {
        HStack(spacing: 18) {
            if session.isBusyScanning {
                HStack(spacing: 8) {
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
                }
            } else if let summary = session.summary {
                metricBlock(
                    title: word("卷根净变化", "Volume Net Delta"),
                    value: formatDelta(summary.rootNetBytes),
                    tint: summary.rootNetBytes >= session.preferences.burstThresholdBytes ? .red : .primary
                )
                Divider().frame(height: 30)
                metricBlock(
                    title: word("暴增告警目录", "Burst Alerts"),
                    value: "\(summary.burstAlerts.count)",
                    tint: summary.burstAlerts.isEmpty ? .primary : .red
                )
                Divider().frame(height: 30)
                metricBlock(
                    title: word("增长/新增目录", "Growing / New"),
                    value: "\(summary.items.count)",
                    tint: .primary
                )
                Spacer()
                VStack(alignment: .trailing, spacing: 2) {
                    Text(word("基线：\(summary.baselineAt.formatted(date: .omitted, time: .standard))",
                              "Baseline: \(summary.baselineAt.formatted(date: .omitted, time: .standard))"))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Text(word("最近复扫：\(summary.latestAt.formatted(date: .omitted, time: .standard))",
                              "Latest: \(summary.latestAt.formatted(date: .omitted, time: .standard))"))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                    if session.pendingChangeDetected {
                        Text(word("检测到磁盘写入，即将自动复扫…", "Disk writes detected; rescan queued…"))
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    }
                }
            } else {
                Text(word("点击「开始雷达监控」建立前 \(session.preferences.maxDepth) 层空间基线，随后自动捕获暴增目录。",
                          "Click Start Radar to capture a \(session.preferences.maxDepth)-level baseline and detect rapidly growing folders."))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Spacer()
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.26), in: RoundedRectangle(cornerRadius: 10))
    }

    private func metricBlock(title: String, value: String, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: title)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(verbatim: value)
                .font(.title3.bold().monospacedDigit())
                .foregroundStyle(tint)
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
                                .fill(Color.orange)
                                .frame(width: 6, height: 6)
                            Text(verbatim: hot.displayPath)
                                .font(.caption.monospaced())
                                .lineLimit(1)
                            Text("×\(hot.eventCount)")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.orange.opacity(0.1), in: Capsule())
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

            if selectedSection == .alerts, !session.alertTimeline.isEmpty {
                Button(word("清空记录", "Clear")) {
                    session.clearAlertTimeline()
                }
                .controlSize(.small)
            }
        }
    }

    @ViewBuilder
    private var listContent: some View {
        switch selectedSection {
        case .growth:
            growthListView
        case .alerts:
            alertsTimelineView
        case .topUsage:
            topUsageListView
        }
    }

    @ViewBuilder
    private var growthListView: some View {
        if let summary = session.summary {
            if summary.items.isEmpty {
                emptyListView(
                    title: word("暂未发现净增长或新出现的目录", "No growing or new directories detected yet"),
                    subtitle: word("写入文件后雷达会在防抖结束自动复扫对比，你也可以点击「立即复扫」。",
                                   "Changes will be compared automatically after writes settle, or click Scan Now.")
                )
            } else {
                List(summary.items) { item in
                    HStack(spacing: 10) {
                        Image(systemName: item.isBurstAlert ? "flame.fill" : (item.isDirectory ? "folder.fill" : "doc.fill"))
                            .foregroundStyle(item.isBurstAlert ? .red : .accentColor)
                            .frame(width: 18)

                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(verbatim: item.displayPath)
                                    .font(.callout.monospaced())
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .help(item.displayPath)
                                depthTag(item.depth)
                                if item.isBurstAlert {
                                    Text(word("暴增", "BURST"))
                                        .font(.caption2.bold())
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 1)
                                        .background(Color.red.opacity(0.16), in: Capsule())
                                        .foregroundStyle(.red)
                                }
                                if item.isNewDirectory {
                                    Text(word("新出现", "NEW"))
                                        .font(.caption2.weight(.medium))
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 1)
                                        .background(Color.blue.opacity(0.14), in: Capsule())
                                        .foregroundStyle(.blue)
                                }
                            }
                            Text(word("当前占用：\(formatBytes(item.currentBytes))", "Current: \(formatBytes(item.currentBytes))"))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }

                        Spacer()

                        Text(verbatim: item.isNewDirectory ? formatBytes(item.deltaBytes) : formatDelta(item.deltaBytes))
                            .font(.callout.bold().monospacedDigit())
                            .foregroundStyle(item.isBurstAlert ? .red : .primary)

                        rowUtilityButtons(displayPath: item.displayPath)
                    }
                    .padding(.vertical, 2)
                }
                .listStyle(.inset(alternatesRowBackgrounds: true))
            }
        } else {
            emptyListView(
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
                title: word("本次监控尚未触发暴增告警", "No burst alerts triggered in this session"),
                subtitle: word("当任意 ≤\(session.preferences.maxDepth) 层目录净增长达到 \(session.preferences.burstThresholdMB) MB 时会自动记录在此。",
                               "Any folder within \(session.preferences.maxDepth) levels growing by at least \(session.preferences.burstThresholdMB) MB will be logged here.")
            )
        } else {
            List(session.alertTimeline) { record in
                HStack(spacing: 10) {
                    Image(systemName: "flame.fill")
                        .foregroundStyle(.red)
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
                        .font(.callout.bold().monospacedDigit())
                        .foregroundStyle(.red)
                    rowUtilityButtons(displayPath: record.displayPath)
                }
            }
            .listStyle(.inset(alternatesRowBackgrounds: true))
        }
    }

    @ViewBuilder
    private var topUsageListView: some View {
        if let summary = session.summary, !summary.topUsage.isEmpty {
            List(summary.topUsage) { row in
                HStack(spacing: 10) {
                    Image(systemName: row.isDirectory ? "folder" : "doc")
                        .foregroundStyle(.secondary)
                    Text(verbatim: row.displayPath)
                        .font(.callout.monospaced())
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(row.displayPath)
                    depthTag(row.depth)
                    Spacer()
                    Text(verbatim: formatBytes(row.observedBytes))
                        .font(.callout.monospacedDigit())
                    rowUtilityButtons(displayPath: row.displayPath)
                }
            }
            .listStyle(.inset(alternatesRowBackgrounds: true))
        } else {
            emptyListView(
                title: word("暂无目录占用快照", "No directory usage snapshot yet"),
                subtitle: word("启动雷达监控后，将展示根目录下沉最多 \(session.preferences.maxDepth) 层的大目录排行。",
                               "Start radar monitoring to view top directories up to \(session.preferences.maxDepth) levels deep.")
            )
        }
    }

    private func depthTag(_ depth: Int) -> some View {
        Text("L\(depth)")
            .font(.caption2.monospacedDigit())
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 4))
            .foregroundStyle(.secondary)
    }

    private func rowUtilityButtons(displayPath: String) -> some View {
        HStack(spacing: 4) {
            Button {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: displayPath)])
            } label: {
                Image(systemName: "folder")
            }
            .buttonStyle(.borderless)
            .help(word("在访达中显示", "Reveal in Finder"))

            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(displayPath, forType: .string)
            } label: {
                Image(systemName: "doc.on.doc")
            }
            .buttonStyle(.borderless)
            .help(word("复制路径", "Copy Path"))
        }
    }

    private func emptyListView(title: String, subtitle: String) -> some View {
        VStack(alignment: .center, spacing: 6) {
            Spacer()
            Text(verbatim: title)
                .font(.headline)
            Text(verbatim: subtitle)
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 460)
            Spacer()
        }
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

    private func word(_ zh: String, _ en: String) -> String {
        isEnglish ? en : zh
    }
}
