import Foundation
import SpaceGuardCore
import SpaceGuardScanner
import SpaceGuardStorage
import SwiftUI

/// 比较范围以卷身份和原始路径为准；当前历史格式只计分配字节。
struct VolumeHistoryScope: Hashable, Sendable {
    let volume: UUID?
    let root: FileIdentity
    let path: Data
    let depth: Int
    let revision: Int

    init(_ target: VolumeScanTarget, depth: Int, revision: Int = 1) {
        volume = target.volumeUUID
        root = target.rootIdentity
        path = Data(target.rootPath.utf8)
        self.depth = depth
        self.revision = revision
    }

    struct Header: Sendable, Equatable, Identifiable {
        let id: Int64
        let scope: VolumeHistoryScope
        let start: Date
        let end: Date
        let count: Int
    }

    enum Unavailable: Error { case invalidPair, expired, invalidScope }

    /// 不为列表读取任何明细。历史头上没有连续性标记，不据此推断持续监控。
    func headers(_ history: DiskDepthHistory) async throws -> [Header] {
        guard let volume, VolumeScan.depths.contains(depth), revision > 0 else {
            throw Unavailable.invalidScope
        }
        let records = try await history.records()
        let now = Date()
        return records.compactMap { record -> Header? in
            guard record.volumeUUID == volume, record.rootIdentity == root,
                  path.elementsEqual(record.rootPath.utf8), record.depth == depth,
                  record.exclusionRevision == revision, record.startedAt.timeIntervalSince1970.isFinite,
                  record.finishedAt.timeIntervalSince1970.isFinite,
                  record.startedAt <= record.finishedAt, record.finishedAt <= now else { return nil }
            return Header(id: record.id, scope: self, start: record.startedAt, end: record.finishedAt, count: record.rowCount)
        }.sorted { $0.end == $1.end ? $0.id > $1.id : $0.end > $1.end }
    }

    static func valid(_ old: Header, _ new: Header) -> Bool {
        old.scope == new.scope && old.id != new.id && old.end <= new.start && old.end < new.end
    }

    /// 两端必须仍然存在且与选择时完全一致，过期时不得借用其他批次。
    func compare(_ history: DiskDepthHistory, from old: Header, to new: Header) async throws
        -> DiskDepthSnapshot.Difference {
        guard Self.valid(old, new) else { throw Unavailable.invalidPair }
        let options = try await headers(history)
        guard options.contains(old), options.contains(new) else { throw Unavailable.expired }
        try Task.checkCancellation()
        let result = try await history.difference(from: old.id, to: new.id)
        try Task.checkCancellation()
        // 异步读期间可能清除或轮转，展示前再核对所选批次，不为查询建立新连接。
        let current = try await headers(history)
        guard current.contains(old), current.contains(new) else { throw Unavailable.expired }
        return result
    }
}

/// 仅排名卷根的直属条目；深路径保留在明细，不累加父子目录。
struct VolumeHistoryRanking: Sendable {
    typealias Change = DiskDepthSnapshot.Change
    private static let limit = 5

    private(set) var growing = [Change]()
    private(set) var appeared = [Change]()
    private(set) var hasDeeperGrowth = false
    private(set) var hasDeeperAppeared = false

    init(_ changes: [Change]) throws {
        for (index, change) in changes.enumerated() {
            if index.isMultiple(of: 1_024) { try Task.checkCancellation() }
            let path = change.entry.relativePath
            guard !path.isEmpty else { continue }
            let isDeeper = path.utf8.contains(0x2F)
            switch change.evidence {
            case .net(let bytes) where bytes > 0:
                if isDeeper { hasDeeperGrowth = true }
                else { Self.insert(change, bytes: bytes, into: &growing) }
            case .appeared(let bytes):
                if isDeeper { hasDeeperAppeared = true }
                else { Self.insert(change, bytes: bytes, into: &appeared) }
            default: continue
            }
        }
    }

    private static func insert(_ change: Change, bytes: Int64, into rows: inout [Change]) {
        let index = rows.firstIndex { previous in
            let amount: Int64
            switch previous.evidence {
            case .net(let value), .appeared(let value): amount = value
            default: return false
            }
            if bytes != amount { return bytes > amount }
            return change.entry.relativePath.utf8.lexicographicallyPrecedes(previous.entry.relativePath.utf8)
        } ?? rows.endIndex
        guard index < limit else { return }
        rows.insert(change, at: index)
        if rows.count > limit { rows.removeLast() }
    }
}

/// 只索引这对快照已有的变化，不读当前磁盘，也不汇总父子行。
struct VolumeHistoryBranches: Sendable {
    static let pageSize = 100
    let branches: [Data]
    private let rows: [Data: [Int]]
    private let total: Int

    init(_ changes: [DiskDepthSnapshot.Change]) throws {
        var indexed = [Data: [Int]]()
        for (index, change) in changes.enumerated() {
            if index.isMultiple(of: 1_024) { try Task.checkCancellation() }
            let path = change.entry.relativePath.utf8
            guard !path.isEmpty else { continue }
            if let separator = path.firstIndex(of: 0x2F) {
                indexed[Data(path[..<separator]), default: []].append(index)
            } else if change.entry.kind == .directory {
                indexed[Data(path), default: []].append(index)
            }
        }
        branches = indexed.keys.sorted { $0.lexicographicallyPrecedes($1) }
        rows = indexed
        total = changes.count
    }

    func count(in branch: Data?) -> Int {
        branch.map { rows[$0]?.count ?? 0 } ?? total
    }

    func range(in branch: Data?, page: Int) -> Range<Int> {
        let count = count(in: branch)
        guard page >= 0, count > 0, page <= (count - 1) / Self.pageSize else { return 0..<0 }
        let start = page * Self.pageSize
        return start..<min(start + Self.pageSize, count)
    }

    func indices(in branch: Data?, page: Int) -> [Int] {
        let range = range(in: branch, page: page)
        if let branch, let items = rows[branch] {
            return Array(items[range])
        }
        return branch == nil ? Array(range) : []
    }
}

/// 传入正式守护页持有的同一历史库，切卷、深度或库实例时重置全部选择。
struct VolumeHistoricalComparison: View {
    let history: DiskDepthHistory
    let target: VolumeScanTarget
    let depth: Int
    let english: Bool
    var exclusionRevision = 1

    var body: some View {
        let scope = VolumeHistoryScope(target, depth: depth, revision: exclusionRevision)
        VolumeHistoryPicker(history: history, scope: scope, english: english)
            .id(scope)
            .id(ObjectIdentifier(history))
    }
}

private struct VolumeHistoryPicker: View {
    typealias Header = VolumeHistoryScope.Header
    let history: DiskDepthHistory
    let scope: VolumeHistoryScope
    let english: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var options = [Header]()
    @State private var oldID: Int64?
    @State private var newID: Int64?
    @State private var comparison: Comparison?
    @State private var branch: Data?
    @State private var page = 0
    @State private var failed = false
    @State private var busy = true
    @State private var refresh = UUID()

    private struct Comparison: Sendable {
        let diff: DiskDepthSnapshot.Difference
        let ranking: VolumeHistoryRanking
        let branches: VolumeHistoryBranches
    }

    private struct Request: Equatable {
        let old: Int64?
        let new: Int64?
        let refresh: UUID
    }

    private var request: Request { Request(old: oldID, new: newID, refresh: refresh) }
    private var old: Header? { options.first { $0.id == oldID } }
    private var new: Header? { options.first { $0.id == newID } }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(english ? "Snapshot comparison" : "历史快照对比").font(.headline)
                Spacer()
                Button(english ? "Reload" : "重新读取") {
                    options = []
                    oldID = nil
                    newID = nil
                    refresh = UUID()
                    invalidate()
                }
                Button(english ? "Close" : "关闭") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Text(verbatim: String(decoding: scope.path, as: UTF8.self)).lineLimit(1).truncationMode(.middle)
            Text(english ? "Depth \(scope.depth) · allocated bytes · exclusion revision \(scope.revision)"
                         : "深度 \(scope.depth) · 已分配空间 · 排除规则版本 \(scope.revision)")
            Text(english ? "Only the two observations are compared. Gaps are possible. Do not add parent and child paths."
                         : "只对比两个采集时点，期间可能断档。父子目录不能相加。")
                .foregroundStyle(.secondary)
            if options.count >= 2 {
                picker(english ? "Earlier" : "较早快照", $oldID)
                picker(english ? "Later" : "较晚快照", $newID)
            }
            if failed {
                Text(english ? "History unavailable or expired. Reload to choose again." : "历史不可用或已过期，请重新读取后选择。")
            } else if busy {
                ProgressView()
            } else if options.count < 2 {
                Text(english ? "At least two matching snapshots are required." : "同一范围和口径的快照不足两次。")
            } else if let old, let new, !VolumeHistoryScope.valid(old, new) {
                Text(english ? "Choose distinct, non-overlapping snapshots in time order."
                             : "请选择不重复、时间先后正确且采集区间不重叠的快照。")
            } else if let comparison {
                results(comparison)
            }
            Spacer(minLength: 0)
        }
        .padding()
        .frame(minWidth: 620, minHeight: 420)
        .task(id: request) { await load(request) }
    }

    private func picker(_ title: String, _ selection: Binding<Int64?>) -> some View {
        Picker(title, selection: Binding(get: { selection.wrappedValue }, set: { value in
            guard value != selection.wrappedValue else { return }
            selection.wrappedValue = value
            invalidate()
        })) {
            Text(english ? "Select…" : "请选择…").tag(nil as Int64?)
            ForEach(options) { item in
                Text(verbatim: "#\(item.id)  \(time(item.start)) → \(time(item.end))").tag(Optional(item.id))
            }
        }
    }

    private func time(_ value: Date) -> String {
        value.formatted(.dateTime.year().month().day().hour().minute().second().secondFraction(.fractional(3)))
    }

    private func invalidate() {
        comparison = nil
        branch = nil
        page = 0
        busy = true
        failed = false
    }

    private func load(_ id: Request) async {
        defer { if id == request && !Task.isCancelled { busy = false } }
        do {
            if options.isEmpty {
                let values = try await scope.headers(history)
                guard request == id, !Task.isCancelled else { return }
                options = values
            }
            guard let old, let new, VolumeHistoryScope.valid(old, new) else { return }
            let result = try await scope.compare(history, from: old, to: new)
            guard request == id, !Task.isCancelled else { return }
            let worker = Task.detached(priority: .userInitiated) {
                try Comparison(diff: result, ranking: VolumeHistoryRanking(result.changes),
                               branches: VolumeHistoryBranches(result.changes))
            }
            let projected = try await withTaskCancellationHandler {
                try await worker.value
            } onCancel: { worker.cancel() }
            guard request == id, !Task.isCancelled else { return }
            comparison = projected
        } catch {
            guard request == id, !Task.isCancelled else { return }
            failed = true
        }
    }

    /// 明细仍沿用存储层逐字节顺序，榜单只渲染后台已选出的少数项。
    @ViewBuilder private func results(_ value: Comparison) -> some View {
        let result = value.diff
        let count = value.branches.count(in: branch)
        let range = value.branches.range(in: branch, page: page)
        let indices = value.branches.indices(in: branch, page: page)
        HStack {
            Text(english ? "Root net change:" : "根目录净变化：")
            Text(result.rootNetBytes.map(signed) ?? (english ? "Partial coverage" : "覆盖不完整，未知"))
            Spacer()
            if count > VolumeHistoryBranches.pageSize {
                Button(english ? "Previous" : "上一页") { page -= 1 }.disabled(page == 0)
                Text("\(range.lowerBound + 1)–\(range.upperBound) / \(count)")
                Button(english ? "Next" : "下一页") { page += 1 }.disabled(range.upperBound == count)
            }
        }
        if !value.branches.branches.isEmpty {
            Picker(english ? "Folder branch" : "目录分支", selection: Binding(get: { branch }, set: { selected in
                guard branch != selected else { return }
                branch = selected
                page = 0
            })) {
                Text(english ? "Entire volume" : "整个卷").tag(nil as Data?)
                ForEach(value.branches.branches, id: \.self) { key in
                    Text(verbatim: String(decoding: key, as: UTF8.self)).tag(Optional(key))
                }
            }
            if branch != nil {
                Text(english ? "Only changes already recorded in these snapshots are shown."
                             : "仅显示所选快照已记录的变化，不扫描当前目录。")
                    .foregroundStyle(.secondary)
            }
        }
        if result.changes.isEmpty {
            Text(english ? "No recorded changes" : "没有已记录的变化")
        } else {
            List {
                if branch == nil {
                    rankingSection(english ? "Largest top-level growth" : "首层增长最多", value.ranking.growing,
                                   deeper: value.ranking.hasDeeperGrowth)
                    rankingSection(english ? "Largest new top-level paths" : "首层新出现且占用最多",
                                   value.ranking.appeared, deeper: value.ranking.hasDeeperAppeared)
                }
                Section(branch == nil ? (english ? "All changes" : "全部变化") :
                            (english ? "Folder changes" : "分支变化")) {
                    ForEach(indices, id: \.self) { changeRow(result.changes[$0]) }
                }
            }
        }
    }

    @ViewBuilder private func rankingSection(
        _ title: String, _ rows: [DiskDepthSnapshot.Change], deeper: Bool
    ) -> some View {
        if !rows.isEmpty || deeper {
            Section(title) {
                ForEach(rows.indices, id: \.self) { changeRow(rows[$0]) }
                if rows.isEmpty && deeper {
                    Text(english ? "No qualifying top-level paths. See All changes for deeper paths."
                                 : "首层没有符合条件的路径，更深的变化可在「全部变化」查看。")
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func changeRow(_ change: DiskDepthSnapshot.Change) -> some View {
        HStack {
            Image(systemName: change.entry.kind == .directory ? "folder" : "doc")
            Text(verbatim: change.entry.relativePath).lineLimit(1).truncationMode(.middle)
                .help(change.entry.relativePath)
            Spacer()
            Text(describe(change.evidence)).monospacedDigit()
        }
    }

    private func signed(_ bytes: Int64) -> String {
        (bytes > 0 ? "+" : "") + bytes.formatted() + " B"
    }

    private func describe(_ evidence: DiskDepthSnapshot.Change.Evidence) -> String {
        switch evidence {
        case .net(let n): return signed(n)
        case .appeared(let n): return (english ? "Later only: " : "仅后次可见：") + n.formatted() + " B"
        case .disappeared(let n): return (english ? "Earlier only: " : "仅前次可见：") + n.formatted() + " B"
        case .unknown: return english ? "Unknown" : "未知"
        case .replaced: return english ? "Replaced" : "对象已替换"
        }
    }
}
