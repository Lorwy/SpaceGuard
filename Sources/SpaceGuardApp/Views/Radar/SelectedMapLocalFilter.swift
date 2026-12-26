import Foundation
import Observation
import SpaceGuardAI
import SpaceGuardCore
import SwiftUI

/// 只驻留在地图会话中；筛选器和执行器之间仅传递已通过语法检查的查询与脱敏摘要。
@MainActor @Observable
final class SelectedMapLocalFilter {
    struct Scope: Equatable {
        let generation: UInt64
        let path: Data
        let identity: FileIdentity
        let partial: Bool
    }

    struct Row: Identifiable, Sendable {
        let id: UUID
        let nodeID: String
        let identity: FileIdentity
        let relativePath: String
        let logical: Int64?
        let allocated: Int64
        let modified: Date?
    }

    enum State: Sendable {
        case idle, filtering, rejected, overBudget, unavailable
        case results(rows: [Row], total: Int, partial: Bool)
    }

    typealias Execute = @Sendable (String, NLQueryIndexSnapshot, Date) async
        -> Result<NLQueryExecutionOutcome, NLQueryExecutionError>

    var isOpen = false
    var query = "" {
        didSet { invalidate() }
    }
    private(set) var state = State.idle
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var intent = UUID()
    @ObservationIgnored private var scope: Scope?

    private func invalidate() {
        task?.cancel()
        task = nil
        intent = UUID()
        scope = nil
        state = .idle
    }

    func close() {
        isOpen = false
        query = ""
    }

    func locate(_ id: UUID, on model: RadarViewModel) {
        guard isOpen, let scope, model.filterScope == scope,
              case let .results(rows, _, _) = state, let row = rows.first(where: { $0.id == id }) else { return }
        model.selectNode(id: row.nodeID)
    }

    private nonisolated static let budget = 4_096

    /// 仅沿当前内存子树逐段复核，不从整棵地图按名称或物理身份反查。
    func destination(for hit: Row, on model: RadarViewModel) -> [RadarTreeNode]? {
        guard model.localFilter === self, isOpen, let scope, model.filterScope == scope,
              case let .results(rows, _, _) = state, let row = rows.first(where: { $0.id == hit.id }),
              row.nodeID.utf8.elementsEqual(hit.nodeID.utf8), row.identity == hit.identity,
              row.relativePath.utf8.elementsEqual(hit.relativePath.utf8),
              var parent = model.currentRootNode else { return nil }

        let components = row.relativePath.utf8.split(separator: 47, omittingEmptySubsequences: false)
        guard components.count > 1, components.count < Self.budget else { return nil }
        var remaining = Self.budget - 1
        var route: [RadarTreeNode] = []
        var expected = Array(parent.path.utf8)
        for component in components {
            guard parent.isDirectory, !component.isEmpty,
                  parent.children.count <= remaining else { return nil }
            remaining -= parent.children.count
            if expected.last != 47 { expected.append(47) }
            expected.append(contentsOf: component)
            guard let next = parent.children.first(where: { $0.path.utf8.elementsEqual(expected) }),
                  next.observedInCurrentScanAt != nil, next.identity.volumeID == scope.identity.volumeID,
                  next.identity.fileID != 0 else { return nil }
            route.append(next)
            parent = next
        }
        guard parent.entryType == .regularFile, parent.identity == row.identity,
              parent.id.utf8.elementsEqual(row.nodeID.utf8) else { return nil }
        return route
    }

    @discardableResult
    func submit(on model: RadarViewModel, now: Date = Date(), execute: @escaping Execute = run) -> Task<Void, Never>? {
        invalidate()
        guard isOpen, let scope = model.filterScope, let root = model.currentRootNode else { return nil }
        let input = query
        guard case let .success(plan) = NLQueryParser.parse(input), plan.target == .node(.regularFile) else {
            state = .rejected
            return nil
        }
        self.scope = scope
        state = .filtering
        let token = intent
        let request = Task { [weak self, weak model] in
            let answer = await Self.filter(root, partial: scope.partial, input: input, plan: plan, now: now, execute: execute)
            guard let self, self.isOpen, self.intent == token, model?.filterScope == scope else { return }
            self.state = Task.isCancelled ? .idle : answer
            self.task = nil
        }
        task = request
        return request
    }

    nonisolated private static func run(_ input: String, _ snapshot: NLQueryIndexSnapshot, _ now: Date) async
        -> Result<NLQueryExecutionOutcome, NLQueryExecutionError> {
        let executor = NLQueryReadOnlyExecutor(indexProvider: InMemoryNLQueryIndexProvider(snapshot: snapshot), isEnabled: true)
        return await executor.execute(query: input, evaluatedAt: now)
    }

    /// 限制的是所有访问过的节点（含根目录），不是最后命中的文件数。超限不发布部分排名。
    nonisolated private static func filter(
        _ root: RadarTreeNode, partial: Bool, input: String, plan: NLQueryPlan, now: Date, execute: Execute
    ) async -> State {
        let prefix = (root.path == "/" ? "/" : root.path + "/").utf8
        var stack = [root]
        var visited = 0
        var incomplete = partial
        var candidates: [(node: RadarTreeNode, path: String, modified: Date?)] = []
        while let node = stack.popLast() {
            guard !Task.isCancelled else { return .idle }
            visited += 1
            guard node.observedInCurrentScanAt != nil, node.identity.volumeID == root.identity.volumeID else {
                incomplete = true
                continue
            }
            if node.isDirectory {
                guard node.children.count <= budget - visited - stack.count else { return .overBudget }
                stack.append(contentsOf: node.children)
                continue
            }
            guard node.entryType == .regularFile else { continue }
            guard node.size.allocatedBytes >= 0, node.path.utf8.starts(with: prefix) else {
                incomplete = true
                continue
            }
            let path = String(decoding: node.path.utf8.dropFirst(prefix.count), as: UTF8.self)
            guard !path.isEmpty, !path.utf8.contains(0),
                  path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy({
                      !$0.isEmpty && $0 != "." && $0 != ".."
                  }) else { return .unavailable }
            let modified = node.timestamps.modifiedAt.flatMap { $0.timeIntervalSince1970.isFinite ? $0 : nil }
            if modified == nil, plan.modifiedMoreThanDays != nil { incomplete = true }
            candidates.append((node, path, modified))
        }

        // 执行器先按 UUID 字符串打破并列、再截断。让每批新生成的匿名标识依序对应本次遍历，
        // 不把名称或路径编码进标识，也不复用旧查询的定位凭据。
        guard !Task.isCancelled else { return .idle }
        let identifiers = candidates.map { _ in
            let id = UUID()
            return (id: id, key: id.uuidString)
        }.sorted { $0.key < $1.key }.map(\.id)
        var rows: [UUID: Row] = [:]
        var records: [NLQueryIndexRecord] = []
        for (id, candidate) in zip(identifiers, candidates) {
            guard !Task.isCancelled else { return .idle }
            guard rows[id] == nil else { return .unavailable }
            let (node, path, modified) = candidate
            rows[id] = Row(id: id, nodeID: node.id, identity: node.identity, relativePath: path,
                           logical: node.size.logicalBytes >= 0 ? node.size.logicalBytes : nil,
                           allocated: node.size.allocatedBytes, modified: modified)
            records.append(.init(id: id, displayLabel: "", entryType: .regularFile, category: nil,
                                 allocatedBytes: UInt64(node.size.allocatedBytes), modifiedAt: modified))
        }
        let snapshot = NLQueryIndexSnapshot(coverage: incomplete ? .unknown : .complete, records: records)
        guard !Task.isCancelled else { return .idle }
        switch await execute(input, snapshot, now) {
        case .failure: return .unavailable
        case .success(.matched(let page)):
            let matches = page.items.compactMap { rows[$0.id] }
            guard matches.count == page.items.count else { return .unavailable }
            return .results(rows: matches, total: page.totalMatchedInSnapshot, partial: incomplete)
        case .success:
            return .results(rows: [], total: 0, partial: incomplete)
        }
    }
}

struct SelectedMapLocalFilterView: View {
    let model: RadarViewModel
    let isEnglish: Bool

    var revealTitle: String { word("在地图中定位", "Locate on map") }

    var body: some View {
        @Bindable var filter = model.localFilter
        VStack(alignment: .leading, spacing: 6) {
            Button(filter.isOpen ? word("收起并清空筛选", "Close and clear filter") : word("在此目录离线筛选文件", "Filter files here offline")) {
                if filter.isOpen { filter.close() } else { filter.isOpen = true }
            }
            if filter.isOpen {
                let example = word("查找文件且至少占用100MiB且最后修改超过30天且最多10条",
                                   "Find files and using at least 100MiB and modified more than 30 days ago and limit 10")
                Text(example).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                HStack {
                    TextField(word("仅查本次已观察文件，默认 20 条，最多 100 条", "Observed files only · default 20, max 100"),
                              text: $filter.query)
                        .onSubmit { filter.submit(on: model) }
                    Button(word("筛选", "Filter")) { filter.submit(on: model) }
                }
                feedback(filter.state)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(8)
    }

    @ViewBuilder private func feedback(_ state: SelectedMapLocalFilter.State) -> some View {
        switch state {
        case .idle: EmptyView()
        case .filtering: ProgressView()
        case .rejected: Text(word("整条请求未执行。请按上方格式仅查找文件。", "Nothing ran. Use the file query format above."))
        case .overBudget: Text(word("超过 4096 个地图节点，请进入较小的子目录再筛选。", "Over 4,096 map nodes. Open a smaller subfolder."))
        case .unavailable: Text(word("本次无法核实筛选结果。", "Unable to verify these results."))
        case let .results(rows, total, partial):
            if partial {
                Text(word("覆盖或证据不完整，结果仅代表已核实部分。", "Incomplete evidence or coverage. Only verified matches are shown."))
            }
            Text(word("已显示 \(rows.count) / \(total) 个匹配项", "Showing \(rows.count) of \(total) matches"))
            if !rows.isEmpty {
                ScrollView {
                    LazyVStack(alignment: .leading) {
                        ForEach(rows) { row in
                            HStack {
                                Button { model.localFilter.locate(row.id, on: model) } label: {
                                    VStack(alignment: .leading) {
                                        Text(verbatim: row.relativePath).lineLimit(2).truncationMode(.middle)
                                        Text(details(row)).font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                                if model.localFilter.destination(for: row, on: model) != nil {
                                    Button(revealTitle) { model.revealFilterHit(row) }
                                        .fixedSize()
                                }
                            }
                        }
                    }
                }
                .frame(maxHeight: 135)
            }
        }
    }

    private func details(_ row: SelectedMapLocalFilter.Row) -> String {
        let logical = row.logical.map(RadarFormatting.formatBytes) ?? word("未知", "Unknown")
        let allocated = RadarFormatting.formatBytes(row.allocated)
        let date = RadarFormatting.formatTimestamp(row.modified)
        return word("已分配 \(allocated) · 逻辑 \(logical) · 修改 \(date)",
                    "Allocated \(allocated) · Logical \(logical) · Modified \(date)")
    }

    private func word(_ zh: String, _ en: String) -> String { isEnglish ? en : zh }
}
