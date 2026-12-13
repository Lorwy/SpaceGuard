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
                    "选择一个本机目录查看历史。开始监控后自动记录基线，目录变化时更新。只统计元数据，不读取文件内容。关窗后菜单栏继续监控，退出即停止，重启不会自动开启。",
                    "Choose a local folder to view history. Start to save a baseline and measure changes using metadata only. Monitoring continues in the menu bar after closing the window, stops on quit and never restarts automatically."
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
                if let path = monitor.path { Text(path).font(.callout.monospaced()).textSelection(.enabled) }
                Text(monitor.status(english: english)).foregroundStyle(.secondary)
                if let latest = monitor.latest, let end = latest.scan.finishedAt {
                    Divider()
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
