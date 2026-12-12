import SpaceGuardUninstaller
import SwiftUI

/// 按用途展示，不从名称推导用途。真实缓存线索与完整清单是互斥来源。
struct InstalledAppDataReviewSection: View {
    enum Source {
        /// 由宿主提供本轮观察说明；只有原控制器已核验快照关联时才有路径。
        case localCache(message: String, matchingPath: String?)
        /// 不从缓存线索补造 Selection、时间或归属；只展示传入的清单。
        case supplied(InstalledAppDataReview)
    }

    struct Item: Equatable {
        let path: String
        let ownership: String
        let reason: String
        let occupancy: String
    }

    struct Group: Equatable {
        let title: String
        let note: String?
        let items: [Item]
    }

    let source: Source
    let isEnglish: Bool

    var title: String {
        switch source {
        case .localCache: word("本机 · 所选 App 的相关数据（只读）", "Local · Data for the selected app (read only)")
        case .supplied: word("提供的只读清单 · 非本机检查结果", "Supplied read-only list · Not a local check")
        }
    }

    var groups: [Group] {
        switch source {
        case let .localCache(message, matchingPath):
            let items = matchingPath.map {
                [Item(path: $0, ownership: ownership(.unverified), reason: message, occupancy: occupancy(nil))]
            } ?? []
            return [
                Group(title: word("缓存位置", "Cache location"),
                      note: matchingPath == nil ? message :
                        word("缓存位置的同名线索，实际用途未知，不能判断能否重建。",
                             "Same-name clue in the cache folder. Its purpose and whether it can be rebuilt are unknown."),
                      items: items),
                Group(title: settingsTitle, note: word("设置和使用记录未检查。", "Settings and usage history were not checked."), items: []),
                Group(title: otherTitle, note: word("其他位置未检查。", "Other locations were not checked."), items: [])
            ]
        case let .supplied(review):
            let order: [(InstalledAppDataReview.Purpose, String)] = [
                (.rebuildableCache, word("可重建缓存", "Rebuildable caches")),
                (.settingsAndHistory, settingsTitle), (.otherOrUnknown, otherTitle)
            ]
            return order.map { purpose, title in
                let items = review.rows.filter { $0.purpose == purpose }.map {
                    Item(path: $0.path, ownership: ownership($0.ownership), reason: $0.reason,
                         occupancy: occupancy($0.allocatedBytes))
                }
                return Group(title: title, note: items.isEmpty ? word("未提供相关条目。", "No entries supplied.") : nil,
                             items: items)
            }
        }
    }

    var body: some View {
        let sections = groups
        GroupBox {
            VStack(alignment: .leading, spacing: 12) {
                ForEach(sections.indices, id: \.self) { index in
                    let section = sections[index]
                    if index != 0 { Divider() }
                    Text(verbatim: section.title).font(.headline).accessibilityAddTraits(.isHeader)
                    if let note = section.note {
                        Text(verbatim: note).foregroundStyle(.secondary)
                    }
                    ForEach(section.items.indices, id: \.self) { itemIndex in
                        let item = section.items[itemIndex]
                        VStack(alignment: .leading, spacing: 4) {
                            Text(verbatim: item.path).font(.callout.monospaced()).textSelection(.enabled)
                            Text(verbatim: item.ownership + " · " + item.occupancy).font(.callout.bold())
                            Text(verbatim: item.reason).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .padding(6)
        } label: {
            Text(verbatim: title)
        }
    }

    private var settingsTitle: String { word("设置与使用记录", "Settings and usage history") }
    private var otherTitle: String { word("其他或未知用途", "Other or unknown purpose") }

    private func ownership(_ value: InstalledAppDataReview.Ownership) -> String {
        switch value {
        case .exclusive: word("独占归属", "Exclusive")
        case .shared: word("共享", "Shared")
        case .protected: word("受保护", "Protected")
        case .unverified: word("归属未核实", "Ownership unverified")
        }
    }

    private func occupancy(_ bytes: Int64?) -> String {
        guard let bytes, bytes >= 0 else { return word("占用未知", "Size on disk unknown") }
        return word("占用：\(bytes) 字节", "Size on disk: \(bytes) bytes")
    }

    private func word(_ zh: String, _ en: String) -> String { isEnglish ? en : zh }
}
