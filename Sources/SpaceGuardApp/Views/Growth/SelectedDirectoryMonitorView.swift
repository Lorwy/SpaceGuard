import AppKit
import SpaceGuardStorage
import SwiftUI

extension SelectedDirectoryMonitor {
    func status(english: Bool) -> String {
        switch phase {
        case .idle: english ? "No folder monitored" : "尚未监控目录"
        case .reading: english ? "Reading saved snapshots…" : "正在读取已存快照…"
        case .selected: english ? "Not monitoring · saved history only" : "尚未开启，仅查看已存历史"
        case .sampling: english ? "Monitoring · measuring…" : "监控中，正在统计占用…"
        case .watching: english ? "Monitoring changes" : "正在监控目录变化"
        case .stopped: english ? "Stopped · select a folder to restart" : "已停止，重新选择目录可再次开始"
        case .unknown: english
            ? "Monitoring off · coverage unknown. Reselect a smaller, accessible local folder outside the history store."
            : "未在监控，变化未知。请重选可完整访问的较小本机目录，避开历史库。"
        case .storageFailure: english
            ? "Monitoring stopped · snapshot unavailable. Check storage capacity and access."
            : "监控已停止，最新变化未知。请检查历史库容量或写入权限。"
        case .resumeUnavailable: english
            ? "Could not resume remembered folder (bookmark invalid, location or volume changed, permission denied, or baseline mismatch). Paused with no scan. Please choose the folder again."
            : "未能恢复上次记住的目录（书签失效、位置或卷变化、权限不足或基线不匹配）。已暂停且未扫描，请重新选择目录。"
        }
    }
}

struct SelectedDirectoryMonitorView: View {
    let monitor: SelectedDirectoryMonitor
    let english: Bool
    @State var expandedBranches: Set<Data> = []
    @State var history = MonitorHistory()
    @State private var expandedHistoryBranches: Set<Data> = []
    @State private var panel: NSOpenPanel?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text(word("哪些目录最近占用变多了？", "Which folders grew?")).font(.title2.bold())
                Text(word(
                    "选择一个本机目录查看历史。开始监控后自动记录基线，目录变化时更新。只统计元数据，不读取文件内容。关窗后菜单栏继续监控，默认退出即停止；仅在明确勾选「下次打开继续」且完成基线后，重开才会复核并恢复同一目录。",
                    "Choose a local folder to view history. Start to save a baseline and measure changes using metadata only. Monitoring continues in the menu bar after closing the window and stops on quit by default. Only when \"Resume on next launch\" is explicitly checked and the first baseline succeeds will reopening verify and resume the same folder."
                )).foregroundStyle(.secondary)
                HStack {
                    Button(word("选择目录", "Choose folder")) { choose() }
                        .disabled(!monitor.canSelect || panel != nil)
                    if monitor.active {
                        Button(word("停止监控", "Stop monitoring")) { monitor.stop() }
                    } else {
                        Button(word("开始监控", "Start monitoring")) { monitor.start() }
                            .buttonStyle(.borderedProminent).disabled(!monitor.canStart || panel != nil)
                    }
                    if monitor.phase == .sampling || monitor.phase == .reading {
                        ProgressView().controlSize(.small)
                    }
                }
                Toggle(
                    word("下次打开继续", "Resume on next launch"),
                    isOn: Binding(
                        get: { monitor.rememberOnNextLaunch },
                        set: { monitor.setRememberOnNextLaunch($0) }
                    )
                )
                .disabled(!monitor.canToggleRemember || panel != nil)
                if monitor.rememberOnNextLaunch {
                    Text(word(
                        "首次完整基线落盘后才记住此目录；停止监控或取消勾选会立即撤销。",
                        "This folder is remembered only after the first complete baseline is saved. Stopping or unchecking revokes it immediately."
                    )).font(.caption).foregroundStyle(.secondary)
                }
                if let path = monitor.path { Text(path).font(.callout.monospaced()).textSelection(.enabled) }
                Text(monitor.status(english: english)).foregroundStyle(.secondary)
                if monitor.resumeRevocationFailed {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(word(
                            "未能撤销已保存的续跑配置，旧记录仍可能保留在磁盘上；请检查历史库目录权限后重试撤销。",
                            "Could not revoke the saved resume configuration; the previous entry may still remain on disk. Check folder permissions and retry revoking."
                        )).font(.callout).foregroundStyle(.red)
                        Button(word("重试撤销续跑", "Retry revoking resume")) {
                            monitor.retryRevokeResumeConfig()
                        }
                    }
                }
                if monitor.eventLossOccurred {
                    Text(word(
                        "监控期间曾丢失文件系统事件，中间过程未知；已按有限次数重新订阅并重测当前占用。",
                        "Some filesystem events were lost during monitoring; intermediate changes are unknown. Monitoring resubscribed within the retry limit and re-measured current usage."
                    )).font(.callout).foregroundStyle(.orange)
                }
                if monitor.active, monitor.latest != nil { savedHistory }
                if let gap = monitor.interruptionGap {
                    Divider()
                    interruptionGapSection(gap)
                }
                if let latest = monitor.latest, let end = latest.scan.finishedAt {
                    Divider()
                    if monitor.active || monitor.interruptionGap != nil {
                        Text(word("本次守护（新基线至今）", "Current session (new baseline to now)")).font(.headline)
                    }
                    LabeledContent(word("最近保存", "Last saved")) { time(end) }
                    LabeledContent(word("目录占用", "Allocated")) {
                        Text(GrowthDiffViewModel.formatBytes(latest.coverage.rootAllocatedBytes))
                    }
                    if case let .comparison(current, baseline, _) = monitor.comparison,
                       let start = baseline.scan.finishedAt {
                        LabeledContent(word("对比起点", "Compared with")) { time(start) }
                        LabeledContent(word("目录净增", "Net growth")) {
                            Text(GrowthDiffViewModel.formatDeltaBytes(
                                current.coverage.rootAllocatedBytes - baseline.coverage.rootAllocatedBytes
                            )).font(.headline)
                        }
                        if let projection = MonitorGrowthBranches(monitor.comparison) {
                            growthBranches(projection, expansion: $expandedBranches)
                        } else {
                            Text(word("没有足够的可比较目录度量。", "Not enough comparable directory measurements."))
                        }
                        if let presence = SelectedDirectoryPresenceChanges.from(monitor.comparison, mode: .recent) {
                            SelectedDirectoryPresenceChangesView(changes: presence, isEnglish: english)
                        }
                    } else if monitor.interruptionGap != nil {
                        Text(word("本次守护从新基线至今尚无新的已保存变化。", "No new saved changes in the current session since the new baseline yet."))
                    } else {
                        Text(word("尚无第二个可比较的快照。", "No second comparable snapshot yet."))
                    }
                } else if monitor.phase == .selected {
                    Text(word("没有可核实的历史快照。", "No verified snapshot available."))
                }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(20)
        }
        .onChange(of: monitor.path) { expandedBranches.removeAll() }
        .onChange(of: monitor.active) { _, active in
            if !active { history.close() }
        }
        .onDisappear {
            history.close()
            let current = panel
            panel = nil
            current?.cancel(nil)
        }
    }

    @ViewBuilder
    private var savedHistory: some View {
        DisclosureGroup(isExpanded: Binding(
            get: { history.expanded },
            set: { open in
                if open { loadHistory(history.window) } else { history.close() }
            }
        )) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Picker(word("对比窗口", "Time window"), selection: Binding(
                        get: { history.window }, set: { loadHistory($0) }
                    )) {
                        ForEach(GrowthTimeWindow.allCases) { window in
                            Text(window.shortLabel).tag(window)
                        }
                    }.pickerStyle(.segmented)
                    Button(word("刷新", "Refresh")) { loadHistory(history.window) }
                }.disabled(!monitor.canReadHistory)
                Text(word(
                    "从最近保存时刻回看。只比较两端快照，不代表连续监控，期间变化时间未知。",
                    "Measured back from the latest saved snapshot. Only endpoint changes are known, not when they occurred."
                )).font(.callout).foregroundStyle(.secondary)
                if monitor.eventLossOccurred || monitor.interruptionGap != nil {
                    Text(word("本次守护存在断档或事件丢失，历史比较可能跨越缺口。",
                              "This session has a gap or lost events. History may span a gap."))
                        .foregroundStyle(.orange)
                }
                switch history.state(on: monitor) {
                case .closed: EmptyView()
                case .loading: Text(word("正在读取历史…", "Reading history…"))
                case .stale: Text(word("监控状态已变化，请刷新对比。", "Monitoring changed. Refresh the comparison."))
                case .unavailable:
                    Text(word("历史变化未知。可比较的快照不足或暂时无法核实，请稍后刷新。",
                              "Unknown change. Comparable snapshots are missing or unavailable. Try refreshing later."))
                case let .ready(report):
                    LabeledContent(word("历史起点", "History start")) { time(report.period.baselineAt) }
                    LabeledContent(word("历史终点", "History end")) { time(report.end) }
                    LabeledContent(word("实际间隔", "Actual interval"), value: report.period.durationText(isEnglish: english))
                    if report.period.isOlderThanWindow {
                        Text(word("起点早于所选窗口的 1.5 倍，请以实际间隔为准。",
                                  "Baseline exceeds 1.5 times the selected window. Use the actual interval."))
                            .foregroundStyle(.orange)
                    }
                    LabeledContent(word("历史净变化", "Historical net change"),
                                   value: GrowthDiffViewModel.formatDeltaBytes(report.period.rootDeltaBytes))
                    if let projection = report.branches {
                        growthBranches(projection, expansion: $expandedHistoryBranches)
                    } else {
                        Text(word("没有足够的可比较目录度量。", "Not enough comparable directory measurements."))
                    }
                    historyOccupancy(report)
                }
            }.padding(.vertical, 8)
        } label: {
            Text(word("历史对比", "Compare saved history")).font(.headline)
        }
        .disabled(!history.expanded && !monitor.canReadHistory)
    }

    @ViewBuilder
    private func historyOccupancy(_ report: MonitorHistory.Report) -> some View {
        if let rows = report.laterOnly {
            if !rows.isEmpty {
                Text(word("仅后次快照可见的目录 · 占用前五", "Later snapshot only · top 5 by allocated size"))
                    .font(.headline)
                Text(word(
                    "列出历史终点的占用，不代表创建时间、净增或已释放空间。父子目录不相加。",
                    "Sizes at the history endpoint do not prove creation time, net growth or freed space. Do not sum parent and child folders."
                )).font(.callout).foregroundStyle(.secondary)
                ForEach(rows) { row in
                    LabeledContent {
                        Text(verbatim: row.allocatedBytes.map { GrowthDiffViewModel.formatBytes($0) } ?? word("未知", "Unknown"))
                    } label: {
                        Text(verbatim: relativeHistoryPath(row.path)).textSelection(.enabled).help(row.path)
                    }
                }
            }
        } else {
            Text(word("历史目录覆盖不足，无法确认哪些目录仅后次可见。",
                      "Insufficient coverage to identify folders seen only in the later snapshot."))
        }
    }

    private func relativeHistoryPath(_ path: String) -> String {
        guard let root = monitor.path else { return path }
        let prefix = (root == "/" ? root : root + "/").utf8
        guard path.utf8.starts(with: prefix) else { return path }
        return String(decoding: path.utf8.dropFirst(prefix.count), as: UTF8.self)
    }

    private func loadHistory(_ window: GrowthTimeWindow) {
        expandedHistoryBranches.removeAll()
        history.request(window, on: monitor)
    }

    @ViewBuilder
    private func growthBranches(_ result: MonitorGrowthBranches, expansion: Binding<Set<Data>>) -> some View {
        Text(word("一级目录净增长 · 前五", "Top 5 by net growth · top-level folders")).font(.headline)
        Text(word(
            "按已分配字节比较。展开查看增长的子路径（最多十条），父子占用不相加。",
            "Compared by allocated bytes. Expand to see up to 10 growing paths. Do not add parent and child values."
        )).font(.callout).foregroundStyle(.secondary)
        if result.growing.isEmpty {
            Text(word("可比较范围内，没有净增长的一级目录。", "No top-level net growth within comparable measurements."))
        }
        branchRows(result.growing, expansion: expansion)
        if !result.other.isEmpty {
            Text(word("内部有增长，一级净变化为零、负数或未知", "Growth inside folders with flat, negative or unknown net change"))
                .font(.headline)
            Text(word(
                "按增长最多的子路径排序，显示 \(result.other.count) / \(result.otherCount) 个分支。",
                "By largest child increase · showing \(result.other.count) of \(result.otherCount) branches."
            )).font(.caption).foregroundStyle(.secondary)
            branchRows(result.other, expansion: expansion)
        }
        if result.excluded > 0 {
            Text(word(
                "\(result.excluded) 个目录因证据不足或度量不可比而未参与排行。",
                "\(result.excluded) directories excluded due to insufficient or unmatched measurements."
            )).foregroundStyle(.secondary)
        }
    }

    private func branchRows(_ rows: [MonitorGrowthBranches.Branch], expansion: Binding<Set<Data>>) -> some View {
        ForEach(rows) { row in
            if row.descendants.isEmpty {
                branchLabel(row)
            } else {
                DisclosureGroup(isExpanded: Binding(
                    get: { expansion.wrappedValue.contains(row.id) },
                    set: { open in
                        if open { expansion.wrappedValue.insert(row.id) } else { expansion.wrappedValue.remove(row.id) }
                    }
                )) {
                    ForEach(row.descendants) { item in
                        LabeledContent {
                            Text(GrowthDiffViewModel.formatDeltaBytes(item.deltaBytes)).monospacedDigit()
                        } label: {
                            Text(verbatim: item.path).lineLimit(1).truncationMode(.middle)
                                .help(item.path).textSelection(.enabled)
                        }.font(.callout)
                    }
                    if row.descendantCount > row.descendants.count {
                        Text(word("仅展示增长最多的十条，共 \(row.descendantCount) 条。",
                                  "Showing the top 10 of \(row.descendantCount) growing paths.")).font(.caption)
                    }
                } label: {
                    branchLabel(row)
                }
            }
        }
    }

    private func branchLabel(_ row: MonitorGrowthBranches.Branch) -> some View {
        LabeledContent {
            Text(row.net.map { GrowthDiffViewModel.formatDeltaBytes($0) } ?? word("未知", "Unknown")).monospacedDigit()
        } label: {
            Text(verbatim: row.name).lineLimit(1).truncationMode(.middle).help(row.name).textSelection(.enabled)
        }
    }

    @ViewBuilder
    private func interruptionGapSection(_ gap: SelectedDirectoryMonitor.InterruptionGap) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(word("中断期间净差（上次记录到本次恢复）", "Gap net delta (last saved to resume)")).font(.headline)
            Text(word(
                "上次记录到这次恢复之间中断，仅有两端净差；不代表退出期间被连续监控。",
                "Monitoring was interrupted between the last saved snapshot and this resume. Only two-endpoint net differences are shown; the closed period was not continuously monitored."
            )).font(.callout).foregroundStyle(.secondary)
            if let priorEnd = gap.prior.scan.finishedAt {
                LabeledContent(word("上次记录", "Last recorded")) { time(priorEnd) }
            }
            if let resumedEnd = gap.resumedBaseline.scan.finishedAt {
                LabeledContent(word("本次恢复基线", "Resumed baseline")) { time(resumedEnd) }
            }
            if case let .comparison(current, prior, _) = gap.comparison {
                LabeledContent(word("中断期间目录净差", "Gap net change")) {
                    Text(GrowthDiffViewModel.formatDeltaBytes(
                        current.coverage.rootAllocatedBytes - prior.coverage.rootAllocatedBytes
                    )).font(.headline)
                }
                if let changes = monitor.gapChanges {
                    Text(word("中断期间增长最多的目录 · 前五", "Top 5 growing folders during gap")).font(.subheadline.bold())
                    SelectedDirectoryGrowthRankingView(changes: topFive(changes), isEnglish: english)
                }
                if let presence = monitor.gapPresence {
                    SelectedDirectoryPresenceChangesView(changes: presence, isEnglish: english)
                }
            } else {
                Text(word("中断期间的两端快照时间或范围不足以生成净差。", "Snapshot timing or scope is insufficient to compute a gap net delta."))
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func topFive(_ changes: SelectedDirectoryGrowthRanking.Changes) -> SelectedDirectoryGrowthRanking.Changes {
        guard case let .measured(rows, count, unknown) = changes.growth else { return changes }
        return .init(growth: .measured(rows: Array(rows.prefix(5)), comparableCount: count, unmeasuredCount: unknown),
                     decreases: [])
    }

    private func choose() {
        guard panel == nil, monitor.canSelect else { return }
        let chooser = NSOpenPanel()
        chooser.canChooseFiles = false
        chooser.canChooseDirectories = true
        chooser.allowsMultipleSelection = false
        chooser.resolvesAliases = false
        panel = chooser
        chooser.begin { result in
            guard panel === chooser else { return }
            panel = nil
            guard result == .OK, let url = chooser.url else { return }
            Task { await monitor.select(url) }
        }
    }

    private func time(_ date: Date) -> Text {
        Text(date, format: .dateTime.year().month().day().hour().minute().second())
    }

    private func word(_ zh: String, _ en: String) -> String { english ? en : zh }
}
