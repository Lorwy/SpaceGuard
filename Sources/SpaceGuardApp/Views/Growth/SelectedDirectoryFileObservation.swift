import AppKit
import Foundation
import Observation
import SpaceGuardScanner
import SwiftUI

/// 只描述一次扫描所观察到的文件路径、大小和时间，不推测历史首次出现。
struct SelectedDirectoryFileObservation: Sendable {
    struct Row: Sendable, Identifiable {
        let relativePath: String
        let observedAt: Date
        let createdAt: Date?
        let logicalBytes: Int64?
        let allocatedBytes: Int64?
        var id: Data { Data(relativePath.utf8) }
    }

    enum CreationWindow: CaseIterable, Hashable {
        case all, today, last24Hours, last7Days, last30Days
    }

    enum SortOrder: Hashable { case newest, allocated }

    static let displayLimit = 100
    let rows: [Row]
    private let allocatedRows: [CreationWindow: [Row]]
    let observedPathCount: Int
    let hasCoverageGap: Bool
    let finishedAt: Date
    let unknownCreationCount: Int
    private let counts: [CreationWindow: Int]

    func matchingCount(_ window: CreationWindow) -> Int {
        window == .all ? observedPathCount : counts[window, default: 0]
    }

    func displayedRows(_ window: CreationWindow, order: SortOrder = .newest) -> ArraySlice<Row> {
        if order == .allocated { return allocatedRows[window, default: []][...] }
        // 时间窗口始终是时间榜的前缀，但大小榜必须先按窗口分别入榜。
        return rows.prefix(matchingCount(window))
    }

    /// 单次遍历只保留一个时间榜和每个窗口的有界大小榜，不在结果中保存全量路径。
    private static func retain(_ row: Row, in ranked: inout [Row], order: SortOrder) {
        func precedes(_ other: Row) -> Bool {
            if order == .allocated, row.allocatedBytes != other.allocatedBytes {
                // 已验证的大小非负，因此未知一定排在实际零字节之后。
                return (row.allocatedBytes ?? -1) > (other.allocatedBytes ?? -1)
            }
            if let lhs = row.createdAt, let rhs = other.createdAt, lhs != rhs { return lhs > rhs }
            if (row.createdAt != nil) != (other.createdAt != nil) { return row.createdAt != nil }
            return row.relativePath.utf8.lexicographicallyPrecedes(other.relativePath.utf8)
        }
        if ranked.count == displayLimit, let last = ranked.last, !precedes(last) { return }
        var lower = 0
        var upper = ranked.count
        while lower < upper {
            let middle = (lower + upper) / 2
            if precedes(ranked[middle]) { upper = middle } else { lower = middle + 1 }
        }
        if ranked.count == displayLimit { ranked.removeLast() }
        ranked.insert(row, at: lower)
    }

    init?(scan: ScanResult, calendar: Calendar = .current) {
        guard scan.status == .completed, let rootVolumeID = scan.rootVolumeID else { return nil }
        let anchor = scan.finishedAt
        guard anchor.timeIntervalSinceReferenceDate.isFinite else { return nil }
        // 固化观察完成时的本地日界，不能用滚动 24 小时替代夏令时切换日。
        let cutoffs: [(CreationWindow, Date)] = [
            (.today, calendar.startOfDay(for: anchor)),
            (.last24Hours, anchor.addingTimeInterval(-86_400)),
            (.last7Days, anchor.addingTimeInterval(-7 * 86_400)),
            (.last30Days, anchor.addingTimeInterval(-30 * 86_400))
        ]
        var unknownCount = 0
        var matches: [CreationWindow: Int] = [:]
        let rootPrefix = Array((scan.rootPath + "/").utf8)
        var observedCount = 0
        var newest: [Row] = []
        var bySize: [CreationWindow: [Row]] = [:]
        for entry in scan.entries {
            if Task.isCancelled { return nil }
            let node = entry.node
            guard node.fileType == .regularFile, node.permissionState == .accessible,
                  entry.datalessState == .local, node.identity.volumeID == rootVolumeID,
                  node.path.utf8.starts(with: rootPrefix) else { continue }
            let relativePath = String(decoding: node.path.utf8.dropFirst(rootPrefix.count), as: UTF8.self)
            guard !relativePath.isEmpty else { continue }
            let createdAt = node.timestamps.createdAt.flatMap { date in
                date.timeIntervalSinceReferenceDate.isFinite && date <= anchor ? date : nil
            }
            let row = Row(
                relativePath: relativePath,
                observedAt: node.lastSeenAt,
                createdAt: createdAt,
                logicalBytes: node.size.logicalBytes >= 0 ? node.size.logicalBytes : nil,
                allocatedBytes: node.size.allocatedBytes >= 0 ? node.size.allocatedBytes : nil
            )
            observedCount += 1
            Self.retain(row, in: &newest, order: .newest)
            Self.retain(row, in: &bySize[.all, default: []], order: .allocated)
            guard let createdAt else {
                unknownCount += 1
                continue
            }
            for (window, start) in cutoffs where createdAt >= start {
                matches[window, default: 0] += 1
                Self.retain(row, in: &bySize[window, default: []], order: .allocated)
            }
        }
        rows = newest
        allocatedRows = bySize
        observedPathCount = observedCount
        finishedAt = anchor
        unknownCreationCount = unknownCount
        counts = matches
        hasCoverageGap = !scan.coverageScope.isComplete || !scan.coverageReasons.isEmpty
    }
}

@MainActor @Observable
final class SelectedDirectoryFileObservationController {
    enum Phase { case idle, selected, observing, completed, failed, cancelled }
    typealias Loader = @Sendable (URL) async throws -> SelectedDirectoryFileObservation?

    private(set) var phase: Phase = .idle
    private(set) var selectedURL: URL?
    private(set) var result: SelectedDirectoryFileObservation?
    var creationWindow: SelectedDirectoryFileObservation.CreationWindow = .all
    var sortOrder: SelectedDirectoryFileObservation.SortOrder = .newest
    @ObservationIgnored private var worker: Task<Void, Never>?
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private let load: Loader

    init(load: @escaping Loader = selectedDirectoryObservation) { self.load = load }

    func select(_ url: URL) {
        invalidate()
        selectedURL = url
        phase = .selected
    }

    @discardableResult
    func observe() -> Task<Void, Never>? {
        guard let url = selectedURL, phase != .observing else { return nil }
        invalidate()
        let token = generation
        phase = .observing
        let task = Task { [weak self, load] in
            let result = try? await load(url)
            guard !Task.isCancelled, let self, generation == token else { return }
            self.result = result
            phase = result == nil ? .failed : .completed
            worker = nil
        }
        worker = task
        return task
    }

    func cancel() {
        guard phase == .observing else { return }
        invalidate()
        phase = .cancelled
    }

    func reset() {
        invalidate()
        selectedURL = nil
        phase = .idle
    }

    private func invalidate() {
        generation = UUID()
        worker?.cancel()
        worker = nil
        result = nil
        creationWindow = .all
        sortOrder = .newest
    }
}

/// 仅由明确观察动作调用；整个扫描不接入历史数据库。
private func selectedDirectoryObservation(_ url: URL) async throws -> SelectedDirectoryFileObservation? {
    try Task.checkCancellation()
    let sampler = try SelectedDirectorySampler(selectedDirectoryURL: url)
    let scan = try await ScannerActor(sampler: sampler).scan(
        rootURL: url, configuration: ScanConfiguration(followMountPoints: false, maxDepth: 16), storage: nil
    )
    try Task.checkCancellation()
    return SelectedDirectoryFileObservation(scan: scan)
}

struct SelectedDirectoryFileObservationView: View {
    let isEnglish: Bool

    @State private var controller: SelectedDirectoryFileObservationController
    @State private var panel: NSOpenPanel?

    init(isEnglish: Bool, controller: SelectedDirectoryFileObservationController = .init()) {
        self.isEnglish = isEnglish
        _controller = State(initialValue: controller)
    }

    func sizeLabel(_ bytes: Int64?) -> String {
        guard let bytes else { return label("未知", "Unknown") }
        return bytes.formatted(.number) + label(" 字节", " B")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(label("本次文件观察", "Files observed in this scan")).font(.headline)
            Text(label(
                "另选本地目录并确认后才读取文件元数据；不保存记录。观察时间与创建时间都不代表新增。",
                "Choose a local folder and confirm to read file metadata. Nothing is saved. Observation and creation times do not establish when a file was added."
            )).foregroundStyle(.secondary)
            HStack {
                Button(label("另选观察目录", "Choose observation folder"), action: chooseDirectory)
                    .disabled(panel != nil)
                Button(label("确认并观察", "Confirm and observe")) { controller.observe() }
                    .disabled(controller.selectedURL == nil || controller.phase == .observing || panel != nil)
                if controller.phase == .observing {
                    Button(label("取消观察", "Cancel observation")) { controller.cancel() }
                    ProgressView().controlSize(.small)
                }
            }
            if let url = controller.selectedURL {
                Text(url.path).font(.callout.monospaced()).textSelection(.enabled)
            }
            if controller.phase == .failed {
                Text(label("所选目录不可用。仅支持可验证的本地目录。", "The selected folder is unavailable. Only verified local folders are supported."))
            } else if controller.phase == .cancelled {
                Text(label("已取消观察。", "Observation cancelled."))
            }
            if let result = controller.result {
                let window = controller.creationWindow
                let rows = result.displayedRows(window, order: controller.sortOrder)
                let matchingCount = result.matchingCount(window)
                let outsideCount = result.observedPathCount - result.unknownCreationCount - matchingCount
                Picker(label("按创建时间", "Filter by creation time"), selection: Binding(
                    get: { controller.creationWindow },
                    set: { controller.creationWindow = $0 }
                )) {
                    Text(label("全部", "All")).tag(SelectedDirectoryFileObservation.CreationWindow.all)
                    Text(label("今天（观察当日）", "Today (local scan date)"))
                        .tag(SelectedDirectoryFileObservation.CreationWindow.today)
                    Text(label("近 24 小时", "Last 24 hours")).tag(SelectedDirectoryFileObservation.CreationWindow.last24Hours)
                    Text(label("近 7 天", "Last 7 days")).tag(SelectedDirectoryFileObservation.CreationWindow.last7Days)
                    Text(label("近 30 天（30 × 24 小时）", "Last 30 days (30 × 24 hours)"))
                        .tag(SelectedDirectoryFileObservation.CreationWindow.last30Days)
                }
                Picker(label("排序", "Sort by"), selection: Binding(
                    get: { controller.sortOrder },
                    set: { controller.sortOrder = $0 }
                )) {
                    Text(label("创建时间最新", "Newest first")).tag(SelectedDirectoryFileObservation.SortOrder.newest)
                    Text(label("已分配大小最大", "Largest allocated size")).tag(SelectedDirectoryFileObservation.SortOrder.allocated)
                }
                Text(label(
                    "大小按路径显示。硬链接或克隆可能共享空间，已分配大小不代表可回收或已释放空间。",
                    "Sizes are per path. Hard links or clones may share space. Allocated size is not reclaimable or freed space."
                )).foregroundStyle(.secondary)
                LabeledContent(label("时间范围截至本次观察完成", "Windows end at scan completion")) {
                    Text(result.finishedAt, format: .dateTime)
                }
                if result.unknownCreationCount > 0 {
                    Text(label(
                        "创建时间未知：\(result.unknownCreationCount) 个（不计入时间窗口）。",
                        "Unknown creation time: \(result.unknownCreationCount) (excluded from time windows)."
                    )).foregroundStyle(.secondary)
                }
                if window != .all && outsideCount > 0 {
                    Text(label("时间窗口外：\(outsideCount) 个。", "Outside this time window: \(outsideCount)."))
                        .foregroundStyle(.secondary)
                }
                if result.hasCoverageGap {
                    Text(label("观察范围不完整，未列出的文件可能存在。", "Coverage is incomplete. Other files may exist."))
                }
                if rows.isEmpty {
                    if result.observedPathCount == 0 {
                        Text(label("本次未观察到可显示的普通本地文件。", "No eligible regular local files were observed."))
                    } else {
                        Text(label(
                            "本次观察的文件中，没有已知创建时间落入所选范围。",
                            "None of the observed files have a known creation time in this window."
                        ))
                    }
                } else {
                    Text(label(
                        "显示符合筛选的 \(rows.count) / \(matchingCount) 个路径。",
                        "Showing \(rows.count) of \(matchingCount) matching paths."
                    )).foregroundStyle(.secondary)
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(rows) { row in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(row.relativePath).font(.callout.monospaced()).textSelection(.enabled)
                                LabeledContent(label("逻辑大小", "Logical size"), value: sizeLabel(row.logicalBytes))
                                LabeledContent(label("已分配大小", "Allocated size"), value: sizeLabel(row.allocatedBytes))
                                LabeledContent(label("本次观察", "Observed in this scan")) {
                                    Text(row.observedAt, format: .dateTime)
                                }
                                LabeledContent(label("创建时间", "Created")) {
                                    if let date = row.createdAt {
                                        Text(date, format: .dateTime)
                                    } else {
                                        Text(label("未知", "Unknown"))
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        .onDisappear {
            let presentedPanel = panel
            panel = nil
            presentedPanel?.cancel(nil)
            controller.reset()
        }
    }

    private func chooseDirectory() {
        guard panel == nil else { return }
        let picker = NSOpenPanel()
        picker.canChooseFiles = false
        picker.canChooseDirectories = true
        picker.allowsMultipleSelection = false
        picker.resolvesAliases = false
        picker.prompt = label("选此目录", "Select folder")
        panel = picker
        picker.begin { response in
            guard panel === picker else { return }
            panel = nil
            guard response == .OK, let url = picker.url else { return }
            controller.select(url)
        }
    }

    private func label(_ chinese: String, _ english: String) -> String { isEnglish ? english : chinese }
}
