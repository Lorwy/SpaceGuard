import SwiftUI

/// 本机快照两端的目录占用变化：仅展示可核验目录，不把缺少度量误报成零。
struct SelectedDirectoryGrowthRankingView: View {
    let changes: SelectedDirectoryGrowthRanking.Changes
    let isEnglish: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(wording("Directory changes by allocated bytes", "目录占用变化（按已分配字节）")).font(.headline)
            Text(wording(
                "Only directories measured in both snapshots are ranked. Parent and child rows are not added together.",
                "仅排行两次快照都有可靠度量的目录。父子目录不相加。"
            )).foregroundStyle(.secondary)
            switch changes.growth {
            case .insufficientEvidence:
                Text(wording("Not enough comparable directory measurements.", "没有足够的可比较目录度量。"))
            case let .measured(rows, comparableCount, unmeasuredCount):
                if rows.isEmpty {
                    Text(wording(
                        "No positive growth among the \(comparableCount) comparable directories.",
                        "已比较 \(comparableCount) 个目录，未发现正增长。"
                    ))
                }
                if unmeasuredCount > 0 {
                    Text(wording(
                        "\(unmeasuredCount) directories excluded because evidence or measurements did not match.",
                        "\(unmeasuredCount) 个目录因证据不足或度量不可比而未参与排行。"
                    )).foregroundStyle(.secondary)
                }
                if !changes.decreases.isEmpty {
                    Text(wording("Largest decreases in allocated bytes · Top 5", "占用下降最多的目录 · 前五")).font(.headline)
                    Text(wording(
                        "A decrease in allocated bytes does not measure space freed on the volume.",
                        "已分配字节下降不代表卷上实际释放的空间。"
                    )).foregroundStyle(.secondary)
                    directoryRows(changes.decreases)
                    if !rows.isEmpty {
                        Text(wording("Increases in allocated bytes", "占用增长的目录")).font(.headline)
                    }
                }
                directoryRows(rows)
            }
        }
        .font(.callout)
    }

    private func directoryRows(_ rows: [SelectedDirectoryGrowthRanking.Row]) -> some View {
        LazyVStack(alignment: .leading, spacing: 4) {
            ForEach(rows) { row in
                LabeledContent(row.path) {
                    Text(GrowthDiffViewModel.formatDeltaBytes(row.deltaBytes)).monospacedDigit()
                }
                .lineLimit(1)
                .truncationMode(.middle)
                .help(row.path)
                .textSelection(.enabled)
            }
        }
    }

    private func wording(_ en: String, _ zh: String) -> String { isEnglish ? en : zh }
}
