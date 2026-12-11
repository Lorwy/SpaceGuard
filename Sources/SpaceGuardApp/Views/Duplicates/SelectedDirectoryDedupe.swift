import AppKit
import Darwin
import Foundation
import Observation
import SpaceGuardCore
import SpaceGuardDedupe
import SpaceGuardScanner
import SwiftUI

/// 仅保留已核验分组的相对路径以供本页展示，不保存扫描清单、字节内容或读取凭据。
enum SelectedDirectoryDedupeResult: Equatable, Sendable {
    case complete([[String]])
    case partial([[String]])
    case overBudget
    case unavailable
    case cancelled

    var groups: [[String]] {
        switch self {
        case .complete(let groups), .partial(let groups): groups
        default: []
        }
    }
}

@MainActor @Observable
final class SelectedDirectoryDedupeController {
    typealias Analyzer = @Sendable (URL) async -> SelectedDirectoryDedupeResult

    private(set) var selectedDirectory: URL?
    private(set) var confirmation: UUID?
    private(set) var isRunning = false
    private(set) var result: SelectedDirectoryDedupeResult?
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

    private func invalidate() {
        generation = UUID()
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
            let groups: ([DuplicateGroup]) -> [[String]]? = { groups in
                var report: [[String]] = []
                for group in groups {
                    let paths = group.clusters.flatMap(\.paths)
                    guard paths.allSatisfy({ $0.utf8.starts(with: prefix) && $0.utf8.count > prefix.count }) else { return nil }
                    report.append(paths.map { String(decoding: $0.utf8.dropFirst(prefix.count), as: UTF8.self) })
                }
                return report
            }
            switch outcome {
            case .complete(let report):
                guard let paths = groups(report.groups) else { return .partial([]) }
                return .complete(paths)
            case .partial(let confirmed, _): return .partial(groups(confirmed) ?? [])
            case .budgetExceeded: return .overBudget
            case .contentReaderUnavailable: return .unavailable
            case .cancelled: return .cancelled
            }
        } catch {
            return Task.isCancelled ? .cancelled : .unavailable
        }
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
    @State private var controller = SelectedDirectoryDedupeController()
    @State private var picker: NSOpenPanel?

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
                LazyVStack(alignment: .leading, spacing: 10) {
                    ForEach(Array(result.groups.enumerated()), id: \.offset) { index, paths in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(word("已确认重复组 \(index + 1)", "Confirmed group \(index + 1)")).font(.caption.bold())
                            ForEach(Array(paths.enumerated()), id: \.offset) { _, path in
                                Text(path).font(.caption.monospaced()).textSelection(.enabled)
                            }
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

    func resultStatus(_ result: SelectedDirectoryDedupeResult) -> String {
        switch result {
        case .complete(let groups):
            if groups.isEmpty { return word("本次完整查重未发现重复组。", "No duplicate groups in this completed analysis.") }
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
