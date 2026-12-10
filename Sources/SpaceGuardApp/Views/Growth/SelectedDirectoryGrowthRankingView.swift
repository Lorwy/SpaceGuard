import SwiftUI

/// 本机快照两端的目录净增长：仅展示可核验目录，不把缺少度量误报成零。
struct SelectedDirectoryGrowthRankingView: View {
    let ranking: SelectedDirectoryGrowthRanking
    let isEnglish: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(wording("Directory growth by allocated bytes", "目录净增长排行（按已分配字节）")).font(.headline)
            Text(wording(
                "Only directories measured in both snapshots are ranked. Parent and child rows are not added together.",
                "仅排行两次快照都有可靠度量的目录。父子目录不相加。"
            )).foregroundStyle(.secondary)
            switch ranking {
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
        }
        .font(.callout)
    }

    private func wording(_ en: String, _ zh: String) -> String { isEnglish ? en : zh }
}
