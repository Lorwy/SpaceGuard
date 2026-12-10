import AppKit
import Foundation
import Observation
import SpaceGuardScanner
import SwiftUI

/// 只描述一次扫描所观察到的文件路径和时间，不推测历史首次出现。
struct SelectedDirectoryFileObservation: Sendable {
    struct Row: Sendable, Identifiable {
        let relativePath: String
        let observedAt: Date
        let createdAt: Date?
        var id: Data { Data(relativePath.utf8) }
    }

    enum CreationWindow: CaseIterable, Hashable {
        case all, last24Hours, last7Days
    }

    static let displayLimit = 100
    let rows: [Row]
    let observedPathCount: Int
    let hasCoverageGap: Bool
    let finishedAt: Date
    let unknownCreationCount: Int
    private let last24HoursCount: Int
    private let last7DaysCount: Int

    func matchingCount(_ window: CreationWindow) -> Int {
        switch window {
        case .all: observedPathCount
        case .last24Hours: last24HoursCount
        case .last7Days: last7DaysCount
        }
    }

    func displayedRows(_ window: CreationWindow) -> ArraySlice<Row> {
        // 创建时间降序且未知在末尾；任一时间窗的匹配始终是同一排序的前缀。
        rows.prefix(matchingCount(window))
    }

    init?(scan: ScanResult) {
        guard scan.status == .completed, let rootVolumeID = scan.rootVolumeID else { return nil }
        let anchor = scan.finishedAt
        guard anchor.timeIntervalSinceReferenceDate.isFinite else { return nil }
        let cutoff24Hours = anchor.addingTimeInterval(-86_400)
        let cutoff7Days = anchor.addingTimeInterval(-604_800)
        var unknownCount = 0
        var count24h = 0
        var count7d = 0
        let rootPrefix = Array((scan.rootPath + "/").utf8)
        var eligible: [Row] = []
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
            if let createdAt {
                if createdAt >= cutoff24Hours { count24h += 1 }
                if createdAt >= cutoff7Days { count7d += 1 }
            } else {
                unknownCount += 1
            }
            eligible.append(Row(
                relativePath: relativePath,
                observedAt: node.lastSeenAt,
                createdAt: createdAt
            ))
        }
        eligible.sort {
            if let lhs = $0.createdAt, let rhs = $1.createdAt, lhs != rhs { return lhs > rhs }
            if ($0.createdAt != nil) != ($1.createdAt != nil) { return $0.createdAt != nil }
            return $0.relativePath.utf8.lexicographicallyPrecedes($1.relativePath.utf8)
        }
        rows = Array(eligible.prefix(Self.displayLimit))
        observedPathCount = eligible.count
        finishedAt = anchor
        unknownCreationCount = unknownCount
        last24HoursCount = count24h
        last7DaysCount = count7d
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

    @State private var controller = SelectedDirectoryFileObservationController()
    @State private var panel: NSOpenPanel?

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
                let rows = result.displayedRows(window)
                let matchingCount = result.matchingCount(window)
                let outsideCount = result.observedPathCount - result.unknownCreationCount - matchingCount
                Picker(label("按创建时间", "Filter by creation time"), selection: Binding(
                    get: { controller.creationWindow },
                    set: { controller.creationWindow = $0 }
                )) {
                    Text(label("全部", "All")).tag(SelectedDirectoryFileObservation.CreationWindow.all)
                    Text(label("近 24 小时", "Last 24 hours")).tag(SelectedDirectoryFileObservation.CreationWindow.last24Hours)
                    Text(label("近 7 天", "Last 7 days")).tag(SelectedDirectoryFileObservation.CreationWindow.last7Days)
                }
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
