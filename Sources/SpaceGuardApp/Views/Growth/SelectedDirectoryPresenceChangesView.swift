import SwiftUI

struct SelectedDirectoryPresenceChangesView: View {
    let changes: SelectedDirectoryPresenceChanges
    let isEnglish: Bool
    @State var order: SelectedDirectoryPresenceChanges.Order = .path

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(word("两次快照间的目录变化", "Folder presence between snapshots")).font(.headline)
            Text(word(
                "仅对比两次观察，不代表目录被创建或删除。大小仅为该端观察到的已分配字节，不合计父子目录，不代表净增或已释放空间。",
                "Two observations do not prove creation or deletion. Allocated sizes are from the indicated snapshot, not totals across folders, net growth or freed space."
            )).foregroundStyle(.secondary)
            switch changes {
            case .insufficientEvidence:
                Text(word("目录覆盖或时间证据不足，无法判断。", "Folder coverage or timing evidence is insufficient."))
            case let .compared(value):
                if value.appearedCount == 0 && value.disappearedCount == 0 {
                    Text(word("没有可确认的目录出现或消失。", "No folder appearances or disappearances could be confirmed."))
                }
                if value.appearedCount > 0 || value.disappearedCount > 0 {
                    Picker(word("排序", "Sort by"), selection: $order) {
                        Text(word("路径", "Path")).tag(SelectedDirectoryPresenceChanges.Order.path)
                        Text(word("已分配大小降序", "Largest allocated size")).tag(SelectedDirectoryPresenceChanges.Order.allocated)
                    }
                    Text(word("未达到快照阈值或无法核实的大小显示为未知。", "Sizes below the snapshot threshold or without verified measurements are unknown."))
                        .font(.caption).foregroundStyle(.secondary)
                }
                if value.appearedCount > 0 {
                    list(word("只在较晚快照中出现", "Present only in the later snapshot"),
                         rows: value.appeared(in: order), total: value.appearedCount)
                }
                if value.disappearedCount > 0 {
                    list(word("只在较早快照中出现", "Present only in the earlier snapshot"),
                         rows: value.disappeared(in: order), total: value.disappearedCount)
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
                VStack(alignment: .leading) {
                    Text(verbatim: row.path).font(.callout.monospaced()).textSelection(.enabled)
                    Text(sizeLabel(row.allocatedBytes)).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    func sizeLabel(_ bytes: Int64?) -> String {
        let amount = bytes.map { $0.formatted(.number) + word(" 字节", " B") } ?? word("未知", "Unknown")
        return word("已分配大小：", "Allocated: ") + amount
    }

    private func word(_ chinese: String, _ english: String) -> String { isEnglish ? english : chinese }
}
