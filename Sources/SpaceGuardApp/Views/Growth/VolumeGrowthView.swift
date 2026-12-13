import SpaceGuardScanner
import SwiftUI

/// 显示同一守护会话的两端，不将关机、换卷或暂停期间描述成连续观测。
struct VolumeGrowthView: View {
    let session: VolumeGrowthSession
    let english: Bool
    @Binding var changes: Bool
    @State private var saved: VolumeColdHistory.Request?
    @State private var comparison: VolumeGrowthSession.HistoryEntry?

    private func text(_ zh: String, _ en: String) -> String { english ? en : zh }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let failure = session.failure {
                Text(reason(failure)).foregroundStyle(.orange)
            } else if session.interrupted && session.summary == nil {
                Text(text("监测已中断，恢复后重新建立基线，不推断缺失期间的变化。",
                          "Monitoring interrupted. A fresh baseline is required; missing changes are unknown."))
            }
            if session.running {
                HStack {
                    Image(systemName: session.paused ? "pause.circle" : "waveform.path.ecg")
                    Text(state)
                    if session.queued {
                        Text(text("已排队，等待合并变化或冷却结束", "Queued until changes settle or cooldown ends"))
                    }
                    Spacer()
                    if session.paused {
                        Button(text("继续守护", "Resume")) { session.resume() }
                    } else {
                        Button(text("暂停", "Pause")) { session.pause() }
                    }
                    Button(text("停止守护", "Stop monitoring")) { session.stop() }
                }.disabled(session.writing)
            }
            if let entry = session.historyEntry {
                Button(text("对比守护历史（第 \(entry.depth) 层）…", "Compare history (depth \(entry.depth))…")) {
                    comparison = entry
                }
            } else if let request = session.savedHistoryRequest {
                Button(text("查看已保存的快照…", "View saved snapshots…")) { saved = request }
            }
            if let summary = session.summary {
                HStack {
                    Text(summary.baseline.formatted(date: .abbreviated, time: .standard))
                    if summary.compared {
                        Image(systemName: "arrow.right")
                        Text(summary.latest.formatted(date: .abbreviated, time: .standard))
                        Spacer()
                        Text(text("卷根净变化", "Net usage"))
                        Text(summary.net.map(delta) ?? text("未知（覆盖不完整）", "Unknown (partial)")).bold()
                    } else { Text(text("已建立基线，下一次采样可比较", "Baseline saved. Compare after the next scan.")) }
                }
                if summary.compared {
                    Picker("", selection: $changes) {
                        Text(text("新增与增长", "Changes")).tag(true)
                        Text(text("当前磁盘", "Disk usage")).tag(false)
                    }.labelsHidden().pickerStyle(.segmented)
                }
            } else if let previous = session.previous, !session.interrupted {
                Text(text("历史末次采样：", "Last stored sample: ") + previous.formatted() +
                    text("。跨会话需重新建立基线。", ". A new session starts a fresh baseline."))
            }
        }.font(.callout)
        .onChange(of: session.historyEntry?.id) { _, _ in comparison = nil }
        .onChange(of: session.savedHistoryRequest?.id) { _, _ in saved = nil }
        .onDisappear { saved = nil }
        .sheet(item: $saved) { request in
            VolumeColdHistoryView(request: request, english: english)
        }
        .sheet(item: $comparison) { entry in
            VolumeHistoricalComparison(history: entry.history, target: entry.target,
                                       depth: entry.depth, english: english)
        }
    }

    private var state: String {
        if session.paused { return text("已暂停", "Paused") }
        if session.writing { return text("正在处理历史…", "Processing history…") }
        return text("守护中 · 关窗继续，退出即停", "Monitoring until the app quits")
    }

    private func delta(_ value: Int64) -> String {
        (value > 0 ? "+" : "") + ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
    }

    private func reason(_ failure: VolumeGrowthSession.Failure) -> String {
        switch failure {
        case .listener: text("无法订阅此卷的变化，可改用单次扫描。", "Cannot watch this volume. Try a single scan.")
        case .history: text("历史库不可用或写入过快，请稍后重试。", "History unavailable or write limit reached. Retry later.")
        case .incomplete: text("明细超限或卷标识缺失，本次未存为基线。", "Limit reached or volume ID missing. Baseline not saved.")
        case .identity: text("卷或事件日志已变更，请重新选择。", "Volume or journal changed. Reselect the volume.")
        case .scan: text("扫描中断，守护已停止。", "Scan interrupted. Monitoring stopped.")
        }
    }
}

struct VolumeChangeList: View {
    let summary: VolumeSnapshotBridge.Summary
    let english: Bool
    let output: VolumeScanModel.Output?
    let open: (VolumeScanRow, VolumeScanReport) -> Void

    var body: some View {
        Text(english ? "New = later occupancy, not net growth. Do not add nested paths. Uncertain: \(summary.uncertain)"
                     : "新出现仅显示后次占用，不是净增；父子目录请勿相加。无法比较：\(summary.uncertain) 项")
            .font(.caption).foregroundStyle(.secondary)
        if summary.changes.isEmpty {
            Text(english ? "No verified new or growing paths." : "没有可确认的新增或增长路径。")
            Spacer()
        } else {
            List(summary.changes.indices, id: \.self) { index in
                let row = summary.changes[index]
                HStack {
                    Image(systemName: row.directory ? "folder" : "doc")
                    Text(verbatim: row.path).lineLimit(1).truncationMode(.middle).help(row.path)
                    Spacer()
                    if row.directory, let report = output?.report, report.finishedAt == summary.latest,
                       report.rows.indices.contains(row.index) {
                        Button(english ? "Explore" : "下钻") { open(report.rows[row.index], report) }
                            .buttonStyle(.borderless)
                    }
                    Text(row.appeared ? (english ? "New" : "新出现") : (english ? "Growth" : "增长"))
                    Text(ByteCountFormatter.string(fromByteCount: row.bytes, countStyle: .file)).monospacedDigit()
                }
            }
        }
    }
}
