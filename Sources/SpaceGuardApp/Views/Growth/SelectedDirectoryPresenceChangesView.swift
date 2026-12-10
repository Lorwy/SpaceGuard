import SwiftUI

struct SelectedDirectoryPresenceChangesView: View {
    let changes: SelectedDirectoryPresenceChanges
    let isEnglish: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(word("两次快照间的目录变化", "Folder presence between snapshots")).font(.headline)
            Text(word(
                "仅对比两次观察，不代表目录何时被创建或删除，也不估算空间。",
                "Compares two observations only. It does not identify creation or deletion times or estimate storage."
            )).foregroundStyle(.secondary)
            switch changes {
            case .insufficientEvidence:
                Text(word("目录覆盖或时间证据不足，无法判断。", "Folder coverage or timing evidence is insufficient."))
            case let .compared(value):
                if value.appearedCount == 0 && value.disappearedCount == 0 {
                    Text(word("没有可确认的目录出现或消失。", "No folder appearances or disappearances could be confirmed."))
                }
                if value.appearedCount > 0 {
                    list(word("只在较晚快照中出现", "Present only in the later snapshot"),
                         rows: value.appeared, total: value.appearedCount)
                }
                if value.disappearedCount > 0 {
                    list(word("只在较早快照中出现", "Present only in the earlier snapshot"),
                         rows: value.disappeared, total: value.disappearedCount)
                }
                if value.uncertainPathCount > 0 {
                    Text(word(
                        "\(value.uncertainPathCount) 条路径变化无法确认；可能是移动、别名变化或同路径换了目录。",
                        "\(value.uncertainPathCount) path changes are uncertain, for example a move, alias change, or a different folder at the same path."
                    )).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func list(_ title: String, rows: [SelectedDirectoryPresenceChanges.Row], total: Int) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.subheadline.bold())
            Text(word("显示 \(rows.count) / \(total) 条", "Showing \(rows.count) of \(total)"))
                .foregroundStyle(.secondary)
            ForEach(rows) { row in
                Text(row.path).font(.callout.monospaced()).textSelection(.enabled)
            }
        }
    }

    private func word(_ chinese: String, _ english: String) -> String { isEnglish ? english : chinese }
}
