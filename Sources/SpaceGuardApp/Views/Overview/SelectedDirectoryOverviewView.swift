import AppKit
import Foundation
import Observation
import SpaceGuardStorage
import SwiftUI

/// 总览独立持有历史读取入口，不共享增长页的选择，也不暴露采集和写库动作。
@MainActor @Observable
final class SelectedDirectoryOverviewController {
    enum Comparison: Equatable {
        case noBaseline
        case insufficient
        case measured(rows: [SelectedDirectoryGrowthRanking.Row], unmeasured: Int)
    }

    struct ComparisonPeriod: Equatable {
        let rootDeltaBytes: Int64
        let baselineAt: Date
        let actualSpan: TimeInterval
        let isOlderThanWindow: Bool
        var isRecent: Bool = false

        func durationText(isEnglish: Bool) -> String {
            if isRecent {
                let value = actualSpan.formatted(
                    .number.precision(.fractionLength(0...3)).locale(Locale(identifier: isEnglish ? "en" : "zh_CN"))
                )
                return value + (isEnglish ? " s" : " 秒")
            }
            let locale = Locale(identifier: isEnglish ? "en" : "zh-Hans")
            var calendar = Calendar(identifier: .gregorian)
            calendar.locale = locale
            let formatter = DateComponentsFormatter()
            formatter.calendar = calendar
            formatter.allowedUnits = [.day, .hour, .minute, .second]
            formatter.unitsStyle = .abbreviated
            return formatter.string(from: actualSpan) ?? (isEnglish ? "Unknown" : "未知")
        }
    }

    struct Summary: Equatable {
        /// 总览摘要四口径只读展示模型，严格区分已记录占用、未知逻辑大小与无估算/实测释放记录。
        struct SpaceMetric: Identifiable, Equatable, Sendable {
            enum Kind: String, Equatable, Sendable {
                case logicalSize
                case recordedAllocated
                case estimatedReclaimable
                case actualReclaimed
            }

            enum Value: Equatable, Sendable {
                case measuredBytes(Int64)
                case unknown
            }

            let kind: Kind
            let label: String
            let value: Value
            let valueText: String
            let note: String

            var id: Kind { kind }
        }

        let allocatedBytes: Int64
        let capturedAt: Date
        let comparison: Comparison
        let period: ComparisonPeriod?
        var laterOnly: [SelectedDirectoryPresenceChanges.Row] = []

        func spaceMetrics(isEnglish: Bool) -> [SpaceMetric] {
            let unknownText = isEnglish ? "Unknown" : "未知"
            let recordedValue: SpaceMetric.Value
            let recordedText: String
            let recordedNote: String
            if allocatedBytes >= 0 {
                recordedValue = .measuredBytes(allocatedBytes)
                recordedText = allocatedBytes == 0 ? "0 B" : GrowthDiffViewModel.formatBytes(allocatedBytes)
                recordedNote = isEnglish
                    ? "Verified folder snapshot usage only, not volume capacity."
                    : "仅代表该次已核实目录快照的已记录占用，不是整卷容量。"
            } else {
                recordedValue = .unknown
                recordedText = unknownText
                recordedNote = isEnglish
                    ? "No verified allocated usage record for this snapshot."
                    : "缺少该次快照的已核实占用记录。"
            }
            return [
                SpaceMetric(
                    kind: .logicalSize,
                    label: isEnglish ? "Logical size" : "逻辑大小",
                    value: .unknown,
                    valueText: unknownText,
                    note: isEnglish
                        ? "Saved history does not include logical size."
                        : "当前历史记录不包含逻辑大小。"
                ),
                SpaceMetric(
                    kind: .recordedAllocated,
                    label: isEnglish ? "Recorded allocated usage" : "已记录占用",
                    value: recordedValue,
                    valueText: recordedText,
                    note: recordedNote
                ),
                SpaceMetric(
                    kind: .estimatedReclaimable,
                    label: isEnglish ? "Estimated reclaimable" : "预计可释放",
                    value: .unknown,
                    valueText: unknownText,
                    note: isEnglish
                        ? "No estimation evidence. Folder history changes are not reclaimable estimates."
                        : "没有估算证据；目录历史净变化不能作为可释放估算。"
                ),
                SpaceMetric(
                    kind: .actualReclaimed,
                    label: isEnglish ? "Measured reclaimed" : "实测已释放",
                    value: .unknown,
                    valueText: unknownText,
                    note: isEnglish
                        ? "No measured reclaim data for this snapshot. A drop in usage does not establish how much space was reclaimed."
                        : "没有该次实测记录；目录占用下降不代表实测释放。"
                )
            ]
        }

        func rootChangeText(isEnglish: Bool) -> String {
            guard let delta = period?.rootDeltaBytes else { return isEnglish ? "Unknown" : "未知" }
            if delta == 0 { return isEnglish ? "Unchanged (0 B)" : "不变（0 B）" }
            return GrowthDiffViewModel.formatDeltaBytes(delta)
        }
    }

    private var history: GrowthHistoryController
    @ObservationIgnored private let makeHistory: @MainActor () -> GrowthHistoryController
    @ObservationIgnored private var worker: Task<Void, Never>?

    init(makeHistory: @escaping @MainActor () -> GrowthHistoryController = { GrowthHistoryController() }) {
        self.makeHistory = makeHistory
        history = makeHistory()
    }

    var selectedPath: String? { history.selectedRootPath }
    var phase: GrowthHistoryController.Phase { history.phase }
    var canRead: Bool { history.canUseSelection }
    var window: GrowthTimeWindow { history.window }
    var recent: Bool { history.recent }
    var mode: GrowthHistoryMode { history.mode }

    var summary: Summary? {
        guard phase == .historyLoaded else { return nil }
        return Self.summary(from: history.result, mode: mode)
    }

    /// 根与子目录排行共用一次历史读取。无可比较子目录并不意味着根的证据缺失。
    static func summary(from result: ScanSnapshotHistoryRead?, window: GrowthTimeWindow) -> Summary? {
        summary(from: result, mode: .fixed(window))
    }

    /// 支持固定时间档与「最近可比较快照」（≥1 秒）；最近模式不触发超过窗口 1.5 倍提示。
    static func summary(from result: ScanSnapshotHistoryRead?, mode: GrowthHistoryMode) -> Summary? {
        switch result {
        case let .comparison(batch, baseline, span):
            guard let currentAt = verifiedRootTime(batch) else { return nil }
            guard batch.hasSameComparisonScope(as: baseline),
                  let baselineAt = verifiedRootTime(baseline),
                  span.isFinite, span >= mode.minimumSpan,
                  currentAt.timeIntervalSince(baselineAt) == span else {
                return Summary(allocatedBytes: batch.coverage.rootAllocatedBytes, capturedAt: currentAt,
                               comparison: .insufficient, period: nil)
            }
            let isOlderThanWindow: Bool
            let isRecent: Bool
            switch mode {
            case let .fixed(window):
                isOlderThanWindow = span > window.timeInterval * SnapshotDiffEngine.staleBaselineRatioThreshold
                isRecent = false
            case .recent:
                isOlderThanWindow = false
                isRecent = true
            }
            let period = ComparisonPeriod(
                rootDeltaBytes: batch.coverage.rootAllocatedBytes - baseline.coverage.rootAllocatedBytes,
                baselineAt: baselineAt, actualSpan: span,
                isOlderThanWindow: isOlderThanWindow,
                isRecent: isRecent
            )
            let comparison: Comparison
            if case let .measured(rows, _, omitted) = SelectedDirectoryGrowthRanking.from(result, mode: mode) {
                comparison = .measured(rows: Array(rows.prefix(5)), unmeasured: omitted)
            } else {
                comparison = .insufficient
            }
            var summary = Summary(allocatedBytes: batch.coverage.rootAllocatedBytes, capturedAt: currentAt,
                                  comparison: comparison, period: period)
            // 仅后一次观测到的目录没有可相减的前值，独立展示已核实的当次占用。
            if case let .compared(changes) = SelectedDirectoryPresenceChanges.from(result, mode: mode) {
                summary.laterOnly = Array(changes.appeared(in: .allocated).prefix { ($0.allocatedBytes ?? 0) > 0 }.prefix(5))
            }
            return summary
        case let .baselineUnavailable(batch, reason):
            guard let currentAt = verifiedRootTime(batch) else { return nil }
            return Summary(allocatedBytes: batch.coverage.rootAllocatedBytes, capturedAt: currentAt,
                           comparison: reason == .noAttemptAtCutoff ? .noBaseline : .insufficient, period: nil)
        case .currentUnavailable, nil:
            return nil
        }
    }

    var currentUnavailable: Bool {
        history.result != nil && summary == nil
    }

    func select(_ url: URL) {
        worker?.cancel()
        worker = nil
        history.select(url)
    }

    @discardableResult
    func readSaved() -> Task<Void, Never>? {
        guard canRead else { return nil }
        worker?.cancel()
        let task = Task { [history] in
            guard !Task.isCancelled else { return }
            await history.viewSavedHistory()
        }
        worker = task
        return task
    }

    @discardableResult
    func changeWindow(_ next: GrowthTimeWindow) -> Task<Void, Never>? {
        guard phase == .historyLoaded, !history.recent, next != history.window else { return nil }
        history.window = next
        worker?.cancel()
        let task = Task { [history] in
            guard !Task.isCancelled else { return }
            await history.refresh()
        }
        worker = task
        return task
    }

    @discardableResult
    func setRecent(_ enabled: Bool) -> Task<Void, Never>? {
        guard phase == .historyLoaded, enabled != history.recent else { return nil }
        history.recent = enabled
        worker?.cancel()
        let task = Task { [history] in
            guard !Task.isCancelled else { return }
            await history.refresh()
        }
        worker = task
        return task
    }

    func dismiss() {
        worker?.cancel()
        worker = nil
        history.cancel()
        history = makeHistory()
    }

    private static func verifiedRootTime(_ batch: ScanSnapshotBatch) -> Date? {
        let proof = batch.coverage
        let scan = batch.scan
        guard scan.status == .completed, scan.inaccessibleCount == 0, scan.volumeUUID == proof.volumeUUID,
              scan.rootPath.hasPrefix("/"), scan.startedAt.timeIntervalSinceReferenceDate.isFinite,
              let time = scan.finishedAt, time.timeIntervalSinceReferenceDate.isFinite,
              scan.startedAt <= time, proof.rootIdentity.volumeID != 0, proof.rootIdentity.fileID != 0,
              proof.rootAllocatedBytes >= 0, proof.minimumAllocatedBytes >= 0,
              proof.directoryCount == batch.directories.count else { return nil }

        func matchesRoot(_ path: String) -> Bool { path.utf8.elementsEqual(scan.rootPath.utf8) }
        let roots = batch.directories.filter { $0.identity == proof.rootIdentity || matchesRoot($0.path) }
        guard roots.count == 1, let root = roots.first, matchesRoot(root.path),
              root.identity == proof.rootIdentity else { return nil }
        let sizes = batch.snapshots.filter { $0.identity == proof.rootIdentity || matchesRoot($0.path) }
        // 与存储契约一致：阈值以下无大小行，但完整覆盖仍明确记录根占用，绝不以缺行代零。
        if proof.rootAllocatedBytes < proof.minimumAllocatedBytes { return sizes.isEmpty ? time : nil }
        guard sizes.count == 1, let size = sizes.first, matchesRoot(size.path),
              size.identity == proof.rootIdentity, size.capturedAt == time,
              size.allocatedBytes == proof.rootAllocatedBytes else { return nil }
        return time
    }
}

struct SelectedDirectoryOverviewView: View {
    let isEnglish: Bool

    @State private var controller: SelectedDirectoryOverviewController
    @State private var folderPanel: NSOpenPanel?

    init(
        isEnglish: Bool,
        controller: SelectedDirectoryOverviewController = SelectedDirectoryOverviewController()
    ) {
        self.isEnglish = isEnglish
        self._controller = State(initialValue: controller)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text(word("已存目录摘要", "Saved folder summary")).font(.title2.bold())
                Text(word(
                    "仅显示所选本地目录已有的历史数据，不代表整卷容量。不会重新扫描或保存。",
                    "Shows saved evidence for the selected local folder only, not volume capacity. No new scan or save occurs."
                )).foregroundStyle(.secondary)
                HStack {
                    Button(word("选择本地目录", "Choose local folder"), action: chooseDirectory)
                        .disabled(folderPanel != nil)
                    Button(word("读取已存摘要", "Read saved summary")) { controller.readSaved() }
                        .disabled(!controller.canRead || folderPanel != nil)
                    if controller.phase == .readingSaved { ProgressView().controlSize(.small) }
                }
                if let path = controller.selectedPath {
                    Text(path).font(.callout.monospaced()).textSelection(.enabled)
                }
                if controller.phase == .historyLoaded {
                    VStack(alignment: .leading) {
                        Toggle(
                            word("最近可比较快照", "Most recent comparable snapshot"),
                            isOn: Binding(get: { controller.recent }, set: { controller.setRecent($0) })
                        )
                        if controller.recent {
                            Text(word(
                                "两次观察至少相隔 1 秒，无法核实的快照可能被跳过。",
                                "At least 1 second apart. Unverified snapshots may be skipped."
                            )).foregroundStyle(.secondary)
                        } else {
                            Picker(word("比较窗口", "Comparison window"), selection: Binding(
                                get: { controller.window }, set: { controller.changeWindow($0) }
                            )) {
                                ForEach(GrowthTimeWindow.allCases) { window in Text(window.shortLabel).tag(window) }
                            }.pickerStyle(.segmented)
                        }
                    }
                }
                if let summary = controller.summary {
                    details(summary)
                } else {
                    Text(status).foregroundStyle(.secondary)
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .onDisappear {
            let presentedPanel = folderPanel
            folderPanel = nil
            presentedPanel?.cancel(nil)
            controller.dismiss()
        }
    }

    private var status: String {
        switch controller.phase {
        case .selected:
            word("已选目录，尚未读取。", "Folder selected. Nothing has been read.")
        case .readingSaved:
            word("正在读取已有记录。", "Reading existing records.")
        case .historyNoRecords:
            word("该目录没有已存记录。", "No saved records for this folder.")
        case .historyPermissionDenied:
            word("没有权限读取已有记录。", "Permission to read saved records was denied.")
        case .historyUnavailable, .unavailable, .failed:
            word("所选本地目录或其历史暂不可用。", "The local folder or its history is unavailable.")
        case .historyLoaded:
            controller.currentUnavailable
                ? word("最新记录覆盖或身份不可信，不能显示用量与比较。", "The latest record lacks verified coverage or identity. Usage and growth are unavailable.")
                : word("正在核对历史证据。", "Checking saved evidence.")
        default:
            word("请选择本地目录。", "Choose a local folder.")
        }
    }

    private func observationTime(_ date: Date, precise: Bool) -> Text {
        if precise {
            return Text(date, format: .dateTime.year().month().day().hour().minute().second())
        }
        return Text(date, format: .dateTime)
    }

    private func details(_ summary: SelectedDirectoryOverviewController.Summary) -> some View {
        let precise = controller.recent || summary.period?.isRecent == true
        return VStack(alignment: .leading, spacing: 8) {
            LabeledContent(word("快照观测时间", "Snapshot observed")) { observationTime(summary.capturedAt, precise: precise) }
            ForEach(summary.spaceMetrics(isEnglish: isEnglish)) { metric in
                VStack(alignment: .leading, spacing: 2) {
                    LabeledContent(metric.label) {
                        Text(verbatim: metric.valueText)
                            .foregroundStyle(metric.value == .unknown ? .secondary : .primary)
                    }
                    Text(verbatim: metric.note)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            LabeledContent(word("所选目录已分配用量净变化", "Net change in folder allocated usage"),
                           value: summary.rootChangeText(isEnglish: isEnglish))
            if let period = summary.period {
                LabeledContent(word("基线观测时间", "Baseline observed")) {
                    observationTime(period.baselineAt, precise: precise)
                }
                LabeledContent(word("实际比较跨度", "Actual comparison span"), value: period.durationText(isEnglish: isEnglish))
                if period.isOlderThanWindow {
                    Text(word(
                        "基线较早，实际跨度超过所选窗口的 1.5 倍。",
                        "The baseline is older: the actual span exceeds 1.5 times the selected window."
                    )).foregroundStyle(.secondary)
                }
            }
            Divider()
            Text(word("可比较子目录增长前五", "Top five comparable subfolder increases")).font(.headline)
            switch summary.comparison {
            case .noBaseline:
                Text(controller.recent
                     ? word("尚无与当前快照至少相隔 1 秒的旧快照。",
                            "No earlier snapshot is at least 1 second apart.")
                     : word("该比较窗口没有历史基线。", "No historical baseline for this window."))
            case .insufficient:
                if summary.period != nil {
                    Text(word("没有证据充分的可排行子目录。", "No subfolders have enough evidence for ranking."))
                } else {
                    Text(word("历史范围、覆盖或时间证据不足，不能比较。", "The saved scope, coverage, or time evidence is insufficient for comparison."))
                }
            case let .measured(rows, unmeasured):
                if rows.isEmpty {
                    Text(word("已比较目录中没有正增长。", "No increase among comparable folders."))
                } else {
                    ForEach(rows) { row in
                        LabeledContent {
                            Text(GrowthDiffViewModel.formatDeltaBytes(row.deltaBytes))
                        } label: {
                            Text(row.path).textSelection(.enabled)
                        }
                    }
                    Text(word("父子目录各自列出，不相加。", "Parent and child folders are shown separately and are not summed."))
                        .foregroundStyle(.secondary)
                }
                if unmeasured > 0 {
                    Text(word(
                        "\(unmeasured) 个目录证据不足，未参与排行。",
                        "\(unmeasured) folders were omitted because their evidence was incomplete."
                    )).foregroundStyle(.secondary)
                }
            }
            if !summary.laterOnly.isEmpty {
                Text(word("仅后一次观测到的目录（当次占用前五）",
                          "Folders seen only in the later snapshot (top five by allocated size)")).font(.headline)
                ForEach(summary.laterOnly) { row in
                    if let bytes = row.allocatedBytes {
                        LabeledContent {
                            Text(verbatim: GrowthDiffViewModel.formatBytes(bytes))
                        } label: {
                            Text(verbatim: row.path).textSelection(.enabled)
                        }
                    }
                }
                Text(word(
                    "仅列已核实的正占用，不代表新建、净增长或可回收空间。父子目录不相加。",
                    "Only verified positive sizes are shown. These do not imply creation, net growth or reclaimable space. Parent and child folders are not summed."
                )).foregroundStyle(.secondary)
            }
        }
    }

    private func chooseDirectory() {
        guard folderPanel == nil else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.resolvesAliases = false
        panel.prompt = word("选此目录", "Select folder")
        folderPanel = panel
        panel.begin { response in
            guard folderPanel === panel else { return }
            folderPanel = nil
            guard response == .OK, let url = panel.url else { return }
            controller.select(url)
        }
    }

    private func word(_ chinese: String, _ english: String) -> String { isEnglish ? english : chinese }
}
