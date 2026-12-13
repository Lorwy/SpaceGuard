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
                        if let changes = monitor.changes {
                            Text(word("增长最多的目录 · 前五", "Top 5 growing folders")).font(.headline)
                            SelectedDirectoryGrowthRankingView(changes: topFive(changes), isEnglish: english)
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
        .onDisappear {
            let current = panel
            panel = nil
            current?.cancel(nil)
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
