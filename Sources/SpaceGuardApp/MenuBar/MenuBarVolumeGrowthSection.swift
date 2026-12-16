import Foundation
import SwiftUI

/// 菜单栏展示的单条真实卷守护变化行（仅投影已核实快照对比结果）。
struct MenuBarVolumeGrowthRow: Equatable, Identifiable, Sendable {
    var id: Data { Data(path.utf8) }
    let path: String
    let bytes: Int64
    let isDirectory: Bool
    let isAppeared: Bool
}

/// 菜单栏真实卷守护区块的确定性只读投影。
/// 空闲态返回 `nil`，确保既有菜单栏布局与行为不受影响；不发起扫描、写库或权限变更。
struct MenuBarVolumeGrowthSummary: Equatable, Sendable {
    let rootPath: String?
    let statusText: String
    let isQueued: Bool
    let isInterruptedWithoutSummary: Bool
    let failureMessage: String?
    let baselineAt: Date?
    let latestAt: Date?
    let isCompared: Bool
    let rootNetBytes: Int64?
    let uncertainCount: Int
    let topGrowingRows: [MenuBarVolumeGrowthRow]
    let topAppearedRows: [MenuBarVolumeGrowthRow]
    let canPause: Bool
    let canResume: Bool
    let canStop: Bool

    /// 从当前应用外壳持有的 `VolumeGrowthSession` 直接投影只读状态。
    @MainActor
    static func from(_ session: VolumeGrowthSession, english: Bool) -> Self? {
        project(
            rootPath: session.model.target?.rootPath,
            running: session.running,
            paused: session.paused,
            interrupted: session.interrupted,
            writing: session.writing,
            queued: session.queued,
            failure: session.failure,
            summary: session.summary,
            english: english
        )
    }

    /// 纯函数投影入口：便于单元测试以确定性合成快照覆盖所有分支。
    static func project(
        rootPath: String?,
        running: Bool,
        paused: Bool,
        interrupted: Bool,
        writing: Bool,
        queued: Bool,
        failure: VolumeGrowthSession.Failure?,
        summary: VolumeSnapshotBridge.Summary?,
        english: Bool
    ) -> Self? {
        guard running || summary != nil || interrupted || failure != nil else {
            return nil
        }

        let normalizedPath = rootPath.flatMap { $0.isEmpty ? nil : $0 }
        let isCompared = summary?.compared == true
        let topGrowingRows: [MenuBarVolumeGrowthRow]
        let topAppearedRows: [MenuBarVolumeGrowthRow]
        if isCompared, let summary {
            topGrowingRows = summary.changes
                .filter { !$0.appeared && $0.bytes > 0 }
                .prefix(3)
                .map {
                    MenuBarVolumeGrowthRow(
                        path: $0.path,
                        bytes: $0.bytes,
                        isDirectory: $0.directory,
                        isAppeared: false
                    )
                }
            topAppearedRows = summary.changes
                .filter { $0.appeared && $0.bytes > 0 }
                .prefix(3)
                .map {
                    MenuBarVolumeGrowthRow(
                        path: $0.path,
                        bytes: $0.bytes,
                        isDirectory: $0.directory,
                        isAppeared: true
                    )
                }
        } else {
            topGrowingRows = []
            topAppearedRows = []
        }

        let statusText: String
        if paused {
            statusText = english ? "Paused" : "已暂停"
        } else if writing {
            statusText = english ? "Processing history…" : "正在处理历史…"
        } else if running {
            statusText = english ? "Monitoring until the app quits" : "守护中 · 关窗继续，退出即停"
        } else if failure != nil {
            statusText = english ? "Volume monitor stopped" : "卷守护已停止"
        } else if interrupted {
            statusText = english ? "Volume monitor interrupted" : "卷守护已中断"
        } else {
            statusText = english ? "Volume monitor stopped" : "卷守护已停止"
        }

        return MenuBarVolumeGrowthSummary(
            rootPath: normalizedPath,
            statusText: statusText,
            isQueued: running && !paused && queued,
            isInterruptedWithoutSummary: interrupted && summary == nil && failure == nil,
            failureMessage: failure.map { message(for: $0, english: english) },
            baselineAt: summary?.baseline,
            latestAt: summary?.latest,
            isCompared: isCompared,
            rootNetBytes: isCompared ? summary?.net : nil,
            uncertainCount: isCompared ? (summary?.uncertain ?? 0) : 0,
            topGrowingRows: topGrowingRows,
            topAppearedRows: topAppearedRows,
            canPause: running && !paused && !writing,
            canResume: running && paused && !writing,
            canStop: running && !writing
        )
    }

    /// 映射全部 5 种 `VolumeGrowthSession.Failure` 到脱敏中英文提示（口径与 `VolumeGrowthView` 一致）。
    static func message(for failure: VolumeGrowthSession.Failure, english: Bool) -> String {
        switch failure {
        case .listener:
            english ? "Cannot watch this volume. Try a single scan." : "无法订阅此卷的变化，可改用单次扫描。"
        case .history:
            english ? "History unavailable or write limit reached. Retry later." : "历史库不可用或写入过快，请稍后重试。"
        case .incomplete:
            english ? "Limit reached or volume ID missing. Baseline not saved." : "明细超限或卷标识缺失，本次未存为基线。"
        case .identity:
            english ? "Volume or journal changed. Reselect the volume." : "卷或事件日志已变更，请重新选择。"
        case .scan:
            english ? "Scan interrupted. Monitoring stopped." : "扫描中断，守护已停止。"
        }
    }
}

/// 菜单栏内展示真实卷守护状态的只读视图区块（无任何删除入口）。
struct MenuBarVolumeGrowthSectionView: View {
    let summary: MenuBarVolumeGrowthSummary
    let english: Bool
    let onOpenMonitor: () -> Void
    let onPause: () -> Void
    let onResume: () -> Void
    let onStop: () -> Void
    /// 总览页横幅外层已提供更完整标题时可隐藏内部区块标题，菜单栏默认保留。
    var showHeader: Bool = true

    private func text(_ zh: String, _ en: String) -> String { english ? en : zh }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                if showHeader {
                    Text(text("磁盘卷守护（本机实测）", "Disk volume monitor (live)"))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                Text(summary.statusText)
                    .font(.callout)
            }

            if let path = summary.rootPath {
                Text(verbatim: path)
                    .font(.caption.monospaced())
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(.secondary)
                    .help(path)
            }

            if summary.isQueued {
                Text(text("已排队，等待合并变化或冷却结束", "Queued until changes settle or cooldown ends"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            if let failureMessage = summary.failureMessage {
                Text(verbatim: failureMessage)
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("volumeGrowth.failure")
            } else if summary.isInterruptedWithoutSummary {
                Text(text(
                    "监测已中断，恢复后重新建立基线，不推断缺失期间的变化。",
                    "Monitoring interrupted. A fresh baseline is required; missing changes are unknown."
                ))
                .font(.caption)
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
            }

            if let baseline = summary.baselineAt {
                if summary.isCompared, let latest = summary.latestAt {
                    HStack(spacing: 4) {
                        Text(baseline.formatted(date: .abbreviated, time: .shortened))
                        Image(systemName: "arrow.right")
                        Text(latest.formatted(date: .abbreviated, time: .shortened))
                    }
                    .font(.caption2)
                    .foregroundStyle(.secondary)

                    HStack {
                        Text(text("卷根净变化", "Volume net change"))
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(summary.rootNetBytes.map(GrowthDiffViewModel.formatDeltaBytes)
                             ?? text("未知（覆盖不完整）", "Unknown (partial)"))
                            .font(.caption.weight(.semibold).monospacedDigit())
                            .foregroundStyle(summary.rootNetBytes == nil ? Color.orange : Color.primary)
                    }
                } else {
                    Text(text("基线：", "Baseline: ") + baseline.formatted(date: .abbreviated, time: .shortened))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text(text("已建立基线，下一次采样可比较", "Baseline saved. Compare after the next scan."))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            if !summary.topGrowingRows.isEmpty {
                rowsBlock(
                    title: text("净增长前三（同身份）", "Top 3 net growth (same identity)"),
                    rows: summary.topGrowingRows,
                    note: text("父子目录不相加。", "Do not add nested sizes.")
                )
            }

            if !summary.topAppearedRows.isEmpty {
                rowsBlock(
                    title: text("仅后次可见（占用前三）", "Later snapshot only (top 3 size)"),
                    rows: summary.topAppearedRows,
                    note: text("不代表净增或可释放空间，父子目录不相加。", "Not growth or reclaimable space. Do not add nested sizes.")
                )
            }

            if summary.uncertainCount > 0 {
                Text(text("无法比较：\(summary.uncertainCount) 项", "Uncertain: \(summary.uncertainCount)"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            HStack {
                Button(text("打开空间守护", "Open space monitor"), action: onOpenMonitor)
                    .controlSize(.small)
                    .accessibilityIdentifier("volumeGrowth.openMonitor")
                if summary.canResume {
                    Button(text("继续守护", "Resume"), action: onResume)
                        .controlSize(.small)
                } else if summary.canPause {
                    Button(text("暂停", "Pause"), action: onPause)
                        .controlSize(.small)
                }
                if summary.canStop {
                    Button(text("停止守护", "Stop"), action: onStop)
                        .controlSize(.small)
                }
            }
        }
    }

    private func rowsBlock(title: String, rows: [MenuBarVolumeGrowthRow], note: String?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            ForEach(rows) { row in
                HStack(spacing: 4) {
                    Image(systemName: row.isDirectory ? "folder" : "doc")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text(verbatim: row.path)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(Text(verbatim: row.path))
                    Spacer()
                    Text(verbatim: row.isAppeared
                         ? GrowthDiffViewModel.formatBytes(row.bytes)
                         : GrowthDiffViewModel.formatDeltaBytes(row.bytes))
                        .monospacedDigit()
                        .fixedSize()
                }
                .font(.caption)
            }
            if let note {
                Text(verbatim: note)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }
}
