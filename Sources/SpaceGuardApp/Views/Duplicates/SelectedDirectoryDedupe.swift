import AppKit
import Darwin
import Foundation
import Observation
import SpaceGuardCore
import SpaceGuardDedupe
import SpaceGuardScanner
import SwiftUI

/// 下游只拿到同批临时标识和相对显示标签，不获得文件身份或读取能力。
struct SelectedDedupePhysicalCopy: Identifiable, Equatable, Sendable {
    let id = UUID()
    let aliases: [String]
}

struct SelectedDedupeDisplayGroup: Identifiable, Equatable, Sendable {
    let id = UUID()
    let paths: [String]
    let copies: [SelectedDedupePhysicalCopy]
    /// 仅在整组物理副本均已核验且大小非负时投影单份逻辑字节数；绝不代表磁盘占用或可释放量。
    var logicalBytes: Int64? = nil
}

enum SelectedDirectoryDedupeResult: Equatable, Sendable {
    case complete([[String]])
    case completeWithPhysicalCopies([SelectedDedupeDisplayGroup])
    case partial([[String]])
    case overBudget
    case unavailable
    case cancelled

    var groups: [[String]] {
        switch self {
        case .complete(let groups), .partial(let groups): groups
        case .completeWithPhysicalCopies(let groups): groups.map(\.paths)
        default: []
        }
    }
}

/// 只使用投影后的相对路径。保留末尾的分隔符，使字节前缀比较同时满足目录边界。
private struct DedupePreferenceIndex {
    let directories: [Data]
    private let groups: [UUID: [SelectedDedupePhysicalCopy]]

    init(_ result: SelectedDirectoryDedupeResult? = nil) {
        var choices = Set<Data>()
        var eligible: [UUID: [SelectedDedupePhysicalCopy]] = [:]
        if case let .completeWithPhysicalCopies(displayed) = result {
            for group in displayed where group.copies.count >= 2 {
                let paths = group.copies.flatMap(\.aliases)
                guard Set(group.copies.map(\.id)).count == group.copies.count,
                      group.copies.allSatisfy({ !$0.aliases.isEmpty }),
                      paths.map({ Data($0.utf8) }) == group.paths.map({ Data($0.utf8) }),
                      Set(paths.map { Data($0.utf8) }).count == paths.count,
                      paths.allSatisfy(Self.validRelativePath) else { continue }
                eligible[group.id] = group.copies
                for path in paths {
                    let bytes = path.utf8
                    for index in bytes.indices where bytes[index] == 47 {
                        choices.insert(Data(bytes[...index]))
                    }
                }
            }
        }
        groups = eligible
        directories = choices.sorted { $0.lexicographicallyPrecedes($1) }
    }

    private static func validRelativePath(_ path: String) -> Bool {
        !path.isEmpty && !path.utf8.contains(0) &&
            path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy {
                !$0.isEmpty && $0 != "." && $0 != ".."
            }
    }

    func hasVerifiedPaths(_ groupID: UUID) -> Bool { groups[groupID] != nil }

    func recommendation(groupID: UUID, directory: Data) -> DedupeRecommendation? {
        guard let copies = groups[groupID] else { return nil }
        // 硬链接在物理副本内做任一匹配，不把多个别名计成平局。
        let matches = copies.filter { copy in
            copy.aliases.contains { $0.utf8.starts(with: directory) }
        }
        guard let first = matches.first else { return .noMatch }
        return matches.count == 1 ? .keep(first.id) : .multiple
    }
}

enum DedupeRecommendation: Equatable {
    case keep(UUID), multiple, noMatch
}

@MainActor @Observable
final class SelectedDirectoryDedupeController {
    typealias Analyzer = @Sendable (URL) async -> SelectedDirectoryDedupeResult

    private(set) var selectedDirectory: URL?
    private(set) var confirmation: UUID?
    private(set) var isRunning = false
    private(set) var result: SelectedDirectoryDedupeResult?
    private var preferenceIndex = DedupePreferenceIndex()
    private(set) var preferredDirectory: Data?
    private var excludedCopyIDs: [UUID: Set<UUID>] = [:]
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var worker: Task<SelectedDirectoryDedupeResult, Never>?
    @ObservationIgnored private let analyze: Analyzer

    init(analyze: @escaping Analyzer = SelectedDirectoryDedupeAnalyzer.run) { self.analyze = analyze }

    func select(_ directory: URL) {
        invalidate()
        selectedDirectory = directory
    }

    func requestConfirmation() {
        guard selectedDirectory != nil, !isRunning else { return }
        preferredDirectory = nil
        confirmation = UUID()
    }

    func dismissConfirmation(_ token: UUID) {
        if confirmation == token { confirmation = nil }
    }

    @discardableResult
    func confirm(_ token: UUID) -> Task<Void, Never>? {
        guard confirmation == token, let directory = selectedDirectory, !isRunning else { return nil }
        invalidate()
        let generation = generation
        isRunning = true
        let worker = Task.detached(priority: .userInitiated) { [analyze] in await analyze(directory) }
        self.worker = worker
        return Task { [weak self] in
            let outcome = await worker.value
            guard let self, self.generation == generation, !worker.isCancelled else { return }
            self.worker = nil
            self.isRunning = false
            self.preferenceIndex = DedupePreferenceIndex(outcome)
            self.result = outcome
        }
    }

    func cancel() {
        guard isRunning else { return }
        invalidate()
        result = .cancelled
    }

    func leave() {
        invalidate()
        selectedDirectory = nil
    }

    /// 仅汇总同代完整核验结果中的保留预览计数，不计算或推断可释放字节数。
    struct RetentionSummary: Equatable, Sendable {
        let groupCount: Int
        let editableGroupCount: Int
        let physicalCopyCount: Int
        let uncheckedCopyCount: Int
    }

    var retentionSummary: RetentionSummary? {
        guard retentionRevision != nil, case let .completeWithPhysicalCopies(groups) = result,
              !groups.isEmpty else { return nil }
        let editableGroups = groups.filter { preferenceIndex.hasVerifiedPaths($0.id) }
        var physicalCopyCount = 0
        var uncheckedCopyCount = 0
        for group in editableGroups {
            physicalCopyCount += group.copies.count
            let excluded = excludedCopyIDs[group.id] ?? []
            uncheckedCopyCount += group.copies.reduce(into: 0) { count, copy in
                if excluded.contains(copy.id) { count += 1 }
            }
        }
        return RetentionSummary(
            groupCount: groups.count,
            editableGroupCount: editableGroups.count,
            physicalCopyCount: physicalCopyCount,
            uncheckedCopyCount: uncheckedCopyCount
        )
    }

    struct DraftGroup: Identifiable {
        struct Copy: Identifiable {
            let number: Int
            let source: SelectedDedupePhysicalCopy
            let conflictsWithPreference: Bool
            var id: UUID { source.id }
        }

        let id: UUID
        let index: Int
        let excluded: [Copy]
        let retained: [Copy]
    }

    /// 只从当前完整预览生成复核分组；保留原组序与副本编号，不按路径重复计数。
    var draftGroups: [DraftGroup] {
        guard retentionRevision != nil, case let .completeWithPhysicalCopies(groups) = result else { return [] }
        return groups.enumerated().compactMap { index, group in
            guard preferenceIndex.hasVerifiedPaths(group.id),
                  let omitted = excludedCopyIDs[group.id], !omitted.isEmpty else { return nil }
            let suggestion = recommendation(in: group.id)
            var excluded: [DraftGroup.Copy] = []
            var retained: [DraftGroup.Copy] = []
            for (offset, copy) in group.copies.enumerated() {
                let unchecked = omitted.contains(copy.id)
                let row = DraftGroup.Copy(number: offset + 1, source: copy,
                                          conflictsWithPreference: unchecked && suggestion == .keep(copy.id))
                if unchecked { excluded.append(row) } else { retained.append(row) }
            }
            guard !retained.isEmpty, !excluded.isEmpty else { return nil }
            return DraftGroup(id: group.id, index: index, excluded: excluded, retained: retained)
        }
    }

    var retentionRevision: UUID? {
        guard !isRunning, confirmation == nil, selectedDirectory != nil,
              case .completeWithPhysicalCopies = result else { return nil }
        return generation
    }

    var directoryChoices: [Data] {
        retentionRevision == nil ? [] : preferenceIndex.directories
    }

    func prefer(_ directory: Data?, revision: UUID) {
        guard revision == retentionRevision else { return }
        if let directory, !directoryChoices.contains(directory) { return }
        preferredDirectory = directory
    }

    func recommendation(in groupID: UUID) -> DedupeRecommendation? {
        guard retentionRevision != nil, let preferredDirectory else { return nil }
        return preferenceIndex.recommendation(groupID: groupID, directory: preferredDirectory)
    }

    func isRetained(_ copyID: UUID, in groupID: UUID) -> Bool {
        !(excludedCopyIDs[groupID]?.contains(copyID) ?? false)
    }

    func canChangeRetention(_ copyID: UUID, in group: SelectedDedupeDisplayGroup) -> Bool {
        guard retentionRevision != nil, preferenceIndex.hasVerifiedPaths(group.id) else { return false }
        return !isRetained(copyID, in: group.id) || retainedCount(in: group) > 1
    }

    func retainedCount(in group: SelectedDedupeDisplayGroup) -> Int {
        group.copies.count - (excludedCopyIDs[group.id]?.count ?? 0)
    }

    /// 接受确切的新布尔值；即使视图显示或回调落后，也只能编辑当前完整结果里的副本。
    func setRetained(_ retained: Bool, copyID: UUID, groupID: UUID, revision: UUID) {
        guard retentionRevision == revision, case let .completeWithPhysicalCopies(groups) = result,
              let group = groups.first(where: { $0.id == groupID }),
              preferenceIndex.hasVerifiedPaths(groupID), group.copies.contains(where: { $0.id == copyID }),
              retained != isRetained(copyID, in: groupID) else { return }
        if retained {
            excludedCopyIDs[groupID]?.remove(copyID)
        } else if retainedCount(in: group) > 1 {
            excludedCopyIDs[groupID, default: []].insert(copyID)
        }
    }

    private func invalidate() {
        generation = UUID()
        preferenceIndex = DedupePreferenceIndex()
        preferredDirectory = nil
        excludedCopyIDs = [:]
        confirmation = nil
        worker?.cancel()
        worker = nil
        isRunning = false
        result = nil
    }
}

enum SelectedDirectoryDedupeAnalyzer {
    static func run(_ directory: URL) async -> SelectedDirectoryDedupeResult {
        await run(directory, budget: DedupeBatchBudget())
    }

    static func run(_ directory: URL, budget: DedupeBatchBudget) async -> SelectedDirectoryDedupeResult {
        do {
            try Task.checkCancellation()
            let sampler = try SelectedDirectorySampler(selectedDirectoryURL: directory, enableContentObservation: true)
            defer { sampler.endContentObservation() }
            let result = try await ScannerActor(sampler: sampler).scan(
                rootURL: directory, configuration: .init(followMountPoints: false, maxDepth: 16), storage: nil
            )
            try Task.checkCancellation()
            guard result.status == .completed, let volume = result.rootVolumeID, volume != 0,
                  let root = result.entries.first?.node, root.fileType == .directory,
                  root.path.utf8.elementsEqual(result.rootPath.utf8), root.identity.volumeID == volume,
                  root.identity.fileID != 0, root.permissionState == .accessible else { return .unavailable }

            var entries: [DedupeCandidateEntry] = []
            var observations: [Data: ScannedEntry] = [:]
            let prefix = Array((result.rootPath + "/").utf8)
            var hasGap = !result.coverageScope.isComplete || !result.coverageReasons.isEmpty || result.inaccessibleCount != 0
            for observation in result.entries {
                try Task.checkCancellation()
                let node = observation.node
                if node.fileType == .unknown { hasGap = true }
                guard node.fileType == .regularFile else { continue }
                guard node.path.utf8.starts(with: prefix), node.identity.volumeID == volume else {
                    hasGap = true
                    continue
                }
                guard entries.count < budget.candidateLimit else { return .overBudget }
                // 同次扫描证据才能提供标签；未核验的普通文件仍交付批次，令覆盖保守降级。
                let known = sampler.contentReadPermit(for: observation) != nil
                let candidate = DedupeCandidateEntry(
                    scannedEntry: observation, resolvedPath: known ? node.path : nil
                )
                entries.append(candidate)
                if known, observations.updateValue(observation, forKey: Data(candidate.path.utf8)) != nil { hasGap = true }
            }

            let reader = ObservedDirectoryContentReader(sampler: sampler, observations: observations)
            let pipeline = DedupePipelineActor(contentReader: reader)
            let outcome = await pipeline.runBoundedBatch(
                entries: entries, coverage: hasGap ? .incompleteOrUnverifiedSelection : .verifiedCompleteSelection,
                budget: budget
            )
            try Task.checkCancellation()
            switch outcome {
            case .complete(let report):
                return project(report.groups, prefix: prefix, volume: volume, allowsPreview: true) ?? .partial([])
            case .partial(let confirmed, _):
                return project(confirmed, prefix: prefix, volume: volume, allowsPreview: false) ?? .partial([])
            case .budgetExceeded: return .overBudget
            case .contentReaderUnavailable: return .unavailable
            case .cancelled: return .cancelled
            }
        } catch {
            return Task.isCancelled ? .cancelled : .unavailable
        }
    }

    /// 在路径展开前确认物理副本，完成后仅携带临时展示标识。覆盖不足时只保留路径。
    static func project(
        _ groups: [DuplicateGroup], prefix: [UInt8], volume: UInt64, allowsPreview: Bool
    ) -> SelectedDirectoryDedupeResult? {
        var occurrence: [FileIdentity: Int] = [:]
        var pathOccurrence: [Data: Int] = [:]
        if allowsPreview {
            for group in groups {
                for cluster in group.clusters {
                    occurrence[cluster.identity, default: 0] += 1
                    for path in cluster.paths { pathOccurrence[Data(path.utf8), default: 0] += 1 }
                }
            }
        }
        var displayed: [SelectedDedupeDisplayGroup] = []
        for group in groups {
            var paths: [String] = []
            var copies: [SelectedDedupePhysicalCopy] = []
            var eligible = allowsPreview && group.clusters.count >= 2
            for cluster in group.clusters {
                guard cluster.paths.allSatisfy({
                    $0.utf8.starts(with: prefix) && $0.utf8.count > prefix.count
                }) else { return nil }
                let relative = cluster.paths.map {
                    String(decoding: $0.utf8.dropFirst(prefix.count), as: UTF8.self)
                }
                paths.append(contentsOf: relative)
                if eligible {
                    let observed = Set(cluster.paths.map { Data($0.utf8) })
                    let resolved = Set(cluster.resolvedPaths.map { Data($0.utf8) })
                    eligible = cluster.identity.volumeID == volume && volume != 0
                        && cluster.identity.fileID != 0 && occurrence[cluster.identity] == 1
                        && !relative.isEmpty && observed == resolved
                        && observed.allSatisfy { pathOccurrence[$0] == 1 }
                    if eligible { copies.append(.init(aliases: relative)) }
                }
            }
            let verifiedBytes: Int64? = (eligible && group.logicalBytes >= 0) ? group.logicalBytes : nil
            displayed.append(.init(paths: paths, copies: eligible ? copies : [], logicalBytes: verifiedBytes))
        }
        let paths = displayed.map(\.paths)
        if !allowsPreview { return .partial(paths) }
        if displayed.contains(where: { !$0.copies.isEmpty }) {
            return .completeWithPhysicalCopies(displayed)
        }
        return .complete(paths)
    }

    /// 借用贯穿整个同步哈希；fd 和副本均不进入异步状态或返回给调用方。
    private struct ObservedDirectoryContentReader: DedupeContentReading {
        let sampler: SelectedDirectorySampler
        let observations: [Data: ScannedEntry]

        func readPreHash(entry: DedupeCandidateEntry, sampleByteCount: Int) throws -> String {
            try withReader(for: entry) { try $0.readPreHash(entry: entry, sampleByteCount: sampleByteCount) }
        }

        func readFullSHA256(entry: DedupeCandidateEntry, chunkSize: Int) throws -> String {
            try withReader(for: entry) { try $0.readFullSHA256(entry: entry, chunkSize: chunkSize) }
        }

        private func withReader(
            for entry: DedupeCandidateEntry, _ digest: (DescriptorDedupeContentReader) throws -> String
        ) throws -> String {
            guard let observation = observations[Data(entry.path.utf8)], let permit = sampler.contentReadPermit(for: observation) else {
                throw SpaceGuardError.permissionDenied(path: entry.path, errnoCode: EACCES)
            }
            return try sampler.withObservedRegularFileDescriptor(permit) { fd in
                let capability = try AuthorizedDedupeReadCapability(borrowingVerifiedDescriptor: fd, expected: entry)
                return try digest(DescriptorDedupeContentReader { _ in capability })
            }
        }
    }
}

struct SelectedDirectoryDedupeView: View {
    let isEnglish: Bool
    @State private var controller: SelectedDirectoryDedupeController
    @State private var picker: NSOpenPanel?

    init(isEnglish: Bool, controller: SelectedDirectoryDedupeController = SelectedDirectoryDedupeController()) {
        self.isEnglish = isEnglish
        _controller = State(initialValue: controller)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(word("重复文件（只读）", "Duplicate files (read only)")).font(.headline)
            Text(word(
                "只在确认后读取所选本机目录内符合条件的文件内容用于比对。不保存内容，不删除或移动文件。",
                "After confirmation, only eligible file contents in the selected local folder are read for comparison. Nothing is saved, removed or moved."
            )).foregroundStyle(.secondary)
            HStack {
                Button(word("选择本机目录", "Choose local folder"), action: chooseDirectory).disabled(picker != nil)
                if controller.isRunning {
                    ProgressView().controlSize(.small)
                    Button(word("取消查重", "Cancel analysis")) { controller.cancel() }
                } else {
                    Button(word("确认并读取内容查重", "Confirm and read contents for duplicates")) {
                        controller.requestConfirmation()
                    }.disabled(controller.selectedDirectory == nil || picker != nil)
                }
            }
            if let selection = controller.selectedDirectory {
                Text(selection.path).font(.caption.monospaced()).textSelection(.enabled)
            }
            if let token = controller.confirmation {
                VStack(alignment: .leading, spacing: 6) {
                    Text(word("允许本次读取这一目录中的合格文件内容吗？", "Read eligible file contents in this folder for this analysis?"))
                    HStack {
                        Button(word("开始本次只读查重", "Start read-only analysis")) { controller.confirm(token) }
                            .buttonStyle(.borderedProminent)
                        Button(word("不读取", "Do not read")) { controller.dismissConfirmation(token) }
                    }
                }
            }
            if let result = controller.result {
                Text(resultStatus(result)).font(.subheadline.weight(.semibold))
                if case let .completeWithPhysicalCopies(groups) = result {
                    Text(word(
                        "保留策略预览（仅本次分析）｜默认全保留，每组至少留一份，不移动、删除或生成清单。",
                        "Retention preview for this analysis only. Keep all by default and at least one copy per group. No files are moved or deleted, and no plan is created."
                    )).font(.caption).foregroundStyle(.secondary)
                    Text(verbatim: logicalSizeBoundaryNotice())
                        .font(.caption2).foregroundStyle(.secondary)
                    if let summary = controller.retentionSummary {
                        Text(verbatim: retentionSummaryText(summary))
                            .font(.caption.weight(.medium))
                    }
                    if let revision = controller.retentionRevision, !controller.directoryChoices.isEmpty {
                        Picker(word("优先保留目录", "Preferred folder"), selection: Binding(
                            get: { controller.preferredDirectory },
                            set: { controller.prefer($0, revision: revision) }
                        )) {
                            Text(word("不指定", "No preference")).tag(nil as Data?)
                            ForEach(controller.directoryChoices, id: \.self) { path in
                                Text(verbatim: String(decoding: path, as: UTF8.self)).tag(Optional(path))
                            }
                        }
                        .pickerStyle(.menu)
                        Text(word("含子目录。仅提供建议，不会自动更改勾选。",
                                  "Includes subfolders. Suggestions do not change your selections."))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if let revision = controller.retentionRevision {
                        let drafts = controller.draftGroups
                        if !drafts.isEmpty {
                            DisclosureGroup(draftTitle(drafts.count)) {
                                LazyVStack(alignment: .leading, spacing: 8) {
                                    ForEach(drafts) { draft in
                                        groupHeading(draft.index)
                                        draftCopies(draft.excluded, in: draft.id, revision: revision, excluded: true)
                                        draftCopies(draft.retained, in: draft.id, revision: revision, excluded: false)
                                        Divider()
                                    }
                                }
                            }.id(revision)
                        }
                    }
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(Array(groups.enumerated()), id: \.element.id) { index, group in
                            if group.copies.isEmpty {
                                groupWithPaths(index, paths: group.paths, showUnknownSize: true)
                            } else {
                                retentionGroup(index, group: group)
                            }
                        }
                    }
                } else {
                    let showUnknownSize = showsUnknownSizeForGroups(result)
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(Array(result.groups.enumerated()), id: \.offset) { index, paths in
                            groupWithPaths(index, paths: paths, showUnknownSize: showUnknownSize)
                        }
                    }
                }
            }
        }
        .onDisappear {
            controller.leave()
            let previous = picker
            picker = nil
            previous?.cancel(nil)
        }
    }

    private func groupWithPaths(_ index: Int, paths: [String], showUnknownSize: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            groupHeading(index)
            if showUnknownSize {
                Text(verbatim: singleCopyLogicalSizeText(nil))
                    .font(.caption2).foregroundStyle(.secondary)
            }
            displayPaths(paths)
        }
    }

    private func groupHeading(_ index: Int) -> some View {
        Text(word("已确认重复组 \(index + 1)", "Confirmed group \(index + 1)")).font(.caption.bold())
    }

    private func displayPaths(_ paths: [String]) -> some View {
        ForEach(Array(paths.enumerated()), id: \.offset) { _, path in
            Text(verbatim: path).font(.caption.monospaced()).textSelection(.enabled)
        }
    }

    func draftTitle(_ count: Int) -> String {
        word("复核保留草稿 · 已改 \(count) 组（不删除文件）",
             "Review retention draft · Changed groups: \(count) (no deletion)")
    }

    func draftConflictNotice() -> String {
        word("你取消保留了优先目录中唯一命中的副本。", "You unchecked the only matching copy in your preferred folder.")
    }

    private func draftCopies(_ rows: [SelectedDirectoryDedupeController.DraftGroup.Copy],
                             in groupID: UUID, revision: UUID, excluded: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(excluded ? word("暂拟不保留 \(rows.count) 份", "Unchecked: \(rows.count)")
                          : word("保留 \(rows.count) 份", "Keeping: \(rows.count)")).font(.caption.bold())
            ForEach(rows) { row in
                HStack {
                    Text(word("独立副本 \(row.number) · \(row.source.aliases.count) 条路径",
                              "Physical copy \(row.number) · Paths: \(row.source.aliases.count)"))
                    if excluded {
                        Button(word("改为保留", "Keep this copy")) {
                            controller.setRetained(true, copyID: row.id, groupID: groupID, revision: revision)
                        }
                        .accessibilityLabel(Text(verbatim: word("改为保留", "Keep this copy") + " · " +
                            row.source.aliases.joined(separator: " · ")))
                    }
                }.font(.caption)
                if row.conflictsWithPreference {
                    Text(verbatim: draftConflictNotice()).font(.caption.bold())
                }
                displayPaths(row.source.aliases)
            }
        }
    }

    private func retentionGroup(_ index: Int, group: SelectedDedupeDisplayGroup) -> some View {
        let revision = controller.retentionRevision
        let retainedCount = controller.retainedCount(in: group)
        let suggestion = controller.recommendation(in: group.id)
        return VStack(alignment: .leading, spacing: 5) {
            groupHeading(index)
            Text(verbatim: singleCopyLogicalSizeText(group.logicalBytes))
                .font(.caption2).foregroundStyle(.secondary)
            Text(word(
                "保留 \(retainedCount)／\(group.copies.count) 份独立副本",
                "Keeping \(retainedCount) of \(group.copies.count) physical copies"
            )).font(.caption)
            if let message = manualDecision(suggestion) {
                Text(verbatim: message).font(.caption).foregroundStyle(.secondary)
            }
            ForEach(Array(group.copies.enumerated()), id: \.element.id) { offset, copy in
                DedupeRetentionCheckbox(
                    identifier: retentionControlID(copy.id),
                    title: copyTitle(offset + 1, suggested: suggestion == .keep(copy.id)),
                    isRetained: controller.isRetained(copy.id, in: group.id),
                    isEnabled: controller.canChangeRetention(copy.id, in: group)
                ) { retained in
                    if let revision {
                        controller.setRetained(retained, copyID: copy.id, groupID: group.id, revision: revision)
                    }
                    return controller.isRetained(copy.id, in: group.id)
                }.fixedSize()
                if copy.aliases.count > 1 {
                    Text(word("下列路径指向同一副本", "These paths point to the same copy"))
                        .font(.caption2).foregroundStyle(.secondary)
                }
                displayPaths(copy.aliases)
            }
        }
    }

    func showsUnknownSizeForGroups(_ result: SelectedDirectoryDedupeResult) -> Bool {
        if case .complete = result { return true }
        return false
    }

    func singleCopyLogicalSizeText(_ bytes: Int64?) -> String {
        guard let bytes, bytes >= 0 else {
            return word("单份逻辑大小：未知", "Single-copy logical size: Unknown")
        }
        let formatted = GrowthDiffViewModel.formatBytes(bytes)
        return word("单份逻辑大小：\(formatted)", "Single-copy logical size: \(formatted)")
    }

    func retentionSummaryText(_ summary: SelectedDirectoryDedupeController.RetentionSummary) -> String {
        word(
            "共 \(summary.groupCount) 组重复（\(summary.editableGroupCount) 组可预览）· \(summary.physicalCopyCount) 份已核实物理副本 · 当前暂拟不保留 \(summary.uncheckedCopyCount) 份（仅预览，不代表可释放空间）",
            "\(summary.groupCount) duplicate groups (\(summary.editableGroupCount) previewable) · \(summary.physicalCopyCount) verified physical copies · \(summary.uncheckedCopyCount) unchecked for preview (not reclaimable space)"
        )
    }

    func logicalSizeBoundaryNotice() -> String {
        word(
            "单份逻辑大小仅反映单份文件内容长度；受 APFS 克隆、快照或硬链接影响，不代表磁盘实际占用或可释放空间。",
            "Single-copy logical size reflects file content length only and does not represent actual disk usage or reclaimable space due to APFS clones, snapshots, or hard links."
        )
    }

    func copyTitle(_ number: Int, suggested: Bool) -> String {
        let label = word("保留物理副本 \(number)", "Keep physical copy \(number)")
        return suggested ? label + word(" · 建议保留", " · Suggested to keep") : label
    }

    func manualDecision(_ recommendation: DedupeRecommendation?) -> String? {
        switch recommendation {
        case .multiple: word("优先目录中有多份副本，请手动判断。", "Multiple copies in this folder. Choose manually.")
        case .noMatch: word("优先目录中没有副本，请手动判断。", "No copy in this folder. Choose manually.")
        case .keep, nil: nil
        }
    }

    func retentionControlID(_ copyID: UUID) -> NSUserInterfaceItemIdentifier {
        NSUserInterfaceItemIdentifier("selected-dedupe-retention-\(copyID.uuidString)")
    }

    func resultStatus(_ result: SelectedDirectoryDedupeResult) -> String {
        switch result {
        case .complete, .completeWithPhysicalCopies:
            if result.groups.isEmpty { return word("本次完整查重未发现重复组。", "No duplicate groups in this completed analysis.") }
            return word("本次查重已完成，仅涵盖所选目录中符合条件的文件。",
                        "Analysis complete for eligible files in the selected folder only.")
        case .partial:
            return word("仅部分覆盖；已列分组不代表全部结果。", "Coverage is partial. These groups do not represent all results.")
        case .overBudget:
            return word("超过本次查重范围预算，未读取文件内容。", "Analysis budget exceeded. No file contents were read.")
        case .unavailable:
            return word("无法验证所选本机目录或读取能力。", "The local folder or reading capability could not be verified.")
        case .cancelled:
            return word("已取消，不保留结果。", "Cancelled. No results were retained.")
        }
    }

    private func chooseDirectory() {
        guard picker == nil else { return }
        if let token = controller.confirmation { controller.dismissConfirmation(token) }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.resolvesAliases = false
        panel.prompt = word("选择目录", "Select folder")
        picker = panel
        panel.begin { response in
            guard picker === panel else { return }
            picker = nil
            guard response == .OK, let url = panel.url else { return }
            controller.select(url)
        }
    }

    private func word(_ chinese: String, _ english: String) -> String { isEnglish ? english : chinese }
}


/// 使用原生复选框承接预览动作；只把新布尔值交给同代 Controller，不提供任何文件能力。
private struct DedupeRetentionCheckbox: NSViewRepresentable {
    let identifier: NSUserInterfaceItemIdentifier
    let title: String
    let isRetained: Bool
    let isEnabled: Bool
    let updateRetention: @MainActor (Bool) -> Bool

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSButton {
        let button = NSButton(checkboxWithTitle: title, target: context.coordinator, action: #selector(Coordinator.activate(_:)))
        button.identifier = identifier
        return button
    }

    func updateNSView(_ button: NSButton, context: Context) {
        context.coordinator.updateRetention = updateRetention
        button.title = title
        button.state = isRetained ? .on : .off
        button.isEnabled = isEnabled
    }

    @MainActor final class Coordinator: NSObject {
        var updateRetention: (@MainActor (Bool) -> Bool)?

        @objc func activate(_ button: NSButton) {
            guard button.isEnabled, let updateRetention else { return }
            button.state = updateRetention(button.state == .on) ? .on : .off
        }
    }
}
