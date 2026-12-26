import AppKit
import Foundation
import Observation
import SpaceGuardAI
import SpaceGuardCore
import SpaceGuardScanner
import SwiftUI

/// 本机目录只读索引构建摘要，显式绑定构建世代与截断/覆盖状态。
struct SelectedDirectoryIndexSummary: Sendable, Equatable {
    let generation: UInt64
    let rootPath: String
    let coverage: NLQueryIndexCoverage
    let indexedRecordCount: Int
    let observedEntryCount: Int
    let maxIndexedRecords: Int
    let wasTruncated: Bool
}

/// 基于用户显式选定本机目录扫描结果构建的脱敏只读索引提供器（零文件正文读取、零 SQL）。
actor SelectedDirectoryNLQueryIndexStore: NLQueryReadOnlyIndexProviding {
    static let defaultMaxIndexedRecords = NLQueryReadOnlyExecutor.defaultMaxSnapshotRecords

    private var activeGeneration: UInt64 = 0
    private var readyGeneration: UInt64?
    private var snapshot: NLQueryIndexSnapshot = NLQueryIndexSnapshot(coverage: .unknown, records: [])
    private(set) var currentSummary: SelectedDirectoryIndexSummary?

    private let homeDirectory: String
    private let maxIndexedRecords: Int
    private let runDirectoryScan: @Sendable (URL) async throws -> ScanResult

    init(
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path,
        maxIndexedRecords: Int = SelectedDirectoryNLQueryIndexStore.defaultMaxIndexedRecords,
        runDirectoryScan: (@Sendable (URL) async throws -> ScanResult)? = nil
    ) {
        self.homeDirectory = homeDirectory
        self.maxIndexedRecords = max(1, maxIndexedRecords)
        self.runDirectoryScan = runDirectoryScan ?? { url in
            let sampler = try SelectedDirectorySampler(selectedDirectoryURL: url)
            let scanner = ScannerActor(sampler: sampler)
            return try await scanner.scan(
                rootURL: url,
                configuration: ScanConfiguration(followMountPoints: false, maxDepth: 16),
                storage: nil,
                onProgress: nil
            )
        }
    }

    var scannedRootPath: String? {
        currentSummary?.rootPath
    }

    /// 标记新世代索引开始构建并立即清空上一世代索引，避免重建期间或失败后继续查询旧目录。
    func beginIndexBuild(generation: UInt64) throws {
        guard generation > activeGeneration else {
            throw CancellationError()
        }
        activeGeneration = generation
        readyGeneration = nil
        snapshot = NLQueryIndexSnapshot(coverage: .unknown, records: [])
        currentSummary = nil
    }

    /// 扫描用户选择的本机目录并将节点彻底脱敏后写入当前世代内存索引。
    func scanAndBuildIndex(at url: URL, generation: UInt64) async throws -> SelectedDirectoryIndexSummary {
        try Task.checkCancellation()
        guard generation == activeGeneration else {
            throw CancellationError()
        }
        let result = try await runDirectoryScan(url)
        try Task.checkCancellation()
        guard generation == activeGeneration else {
            throw CancellationError()
        }
        guard result.status == .completed else {
            throw NLQueryExecutionError.indexUnavailable
        }

        let knownHome = StorageNLQueryIndexAdapter.resolveKnownHomeDirectory(explicitHome: homeDirectory)
        var hasPermissionGap = !result.coverageScope.isComplete || result.inaccessibleCount > 0
        var wasTruncated = false
        var skippedInvalidEntry = false
        var observedEntryCount = 0

        var records: [NLQueryIndexRecord] = []
        records.reserveCapacity(min(result.entries.count, maxIndexedRecords))
        for entry in result.entries {
            try Task.checkCancellation()
            let node = entry.node
            guard node.path != result.rootPath else { continue }
            observedEntryCount += 1

            if node.permissionState != .accessible {
                hasPermissionGap = true
            }
            guard node.size.allocatedBytes >= 0 else {
                skippedInvalidEntry = true
                continue
            }
            if records.count >= maxIndexedRecords {
                wasTruncated = true
                continue
            }

            let category = StorageNLQueryIndexAdapter.classifyCategory(
                for: node.path,
                knownHomeDirectory: knownHome
            )
            let typeTag = node.fileType == .directory ? "dir" : (node.fileType == .regularFile ? "file" : node.fileType.rawValue)
            records.append(
                NLQueryIndexRecord(
                    id: UUID(),
                    displayLabel: "\(category.rawValue) [\(typeTag) #\(observedEntryCount)]",
                    entryType: node.fileType,
                    category: category,
                    allocatedBytes: UInt64(node.size.allocatedBytes),
                    modifiedAt: node.timestamps.modifiedAt
                )
            )
        }

        // 截断或跳过异常条目时绝不可标为 .complete，确保空结果与排名不会冒充全目录结论。
        let coverage: NLQueryIndexCoverage
        if hasPermissionGap {
            coverage = .partialPermissionGap
        } else if wasTruncated || skippedInvalidEntry {
            coverage = .unknown
        } else {
            coverage = .complete
        }

        guard generation == activeGeneration else {
            throw CancellationError()
        }

        let summary = SelectedDirectoryIndexSummary(
            generation: generation,
            rootPath: result.rootPath,
            coverage: coverage,
            indexedRecordCount: records.count,
            observedEntryCount: observedEntryCount,
            maxIndexedRecords: maxIndexedRecords,
            wasTruncated: wasTruncated
        )
        snapshot = NLQueryIndexSnapshot(coverage: coverage, records: records)
        readyGeneration = generation
        currentSummary = summary
        return summary
    }

    func clearIndex() {
        activeGeneration &+= 1
        readyGeneration = nil
        snapshot = NLQueryIndexSnapshot(coverage: .unknown, records: [])
        currentSummary = nil
    }

    func loadReadOnlySnapshot(maxRecords: Int) async throws -> NLQueryIndexSnapshot {
        try Task.checkCancellation()
        guard let readyGeneration, readyGeneration == activeGeneration else {
            throw NLQueryExecutionError.indexUnavailable
        }
        guard maxRecords > 0 else {
            return NLQueryIndexSnapshot(coverage: .unknown, records: [])
        }
        guard snapshot.records.count <= maxRecords else {
            let truncatedCoverage: NLQueryIndexCoverage = snapshot.coverage == .complete ? .unknown : snapshot.coverage
            return NLQueryIndexSnapshot(
                coverage: truncatedCoverage,
                records: Array(snapshot.records.prefix(maxRecords + 1))
            )
        }
        return snapshot
    }
}

/// 设置页自然语言只读筛选宿主 ViewModel（默认关闭、基于真实选定目录索引或注入索引、有界分页）。
@MainActor
@Observable
final class NLQueryReadOnlyHostViewModel {
    static let defaultPageSize = 3

    private(set) var isEnabled: Bool = false
    private(set) var indexSummary: SelectedDirectoryIndexSummary?
    private(set) var isIndexing: Bool = false
    var queryText: String = "查找缓存 且 至少占用1 MiB 且 按占用从大到小 且 最多10条" {
        didSet {
            if oldValue != queryText {
                invalidateInFlightAndResetPagination()
            }
        }
    }
    private(set) var currentOffset: Int = 0
    private(set) var isRunning: Bool = false
    private(set) var outcome: NLQueryExecutionOutcome?
    private(set) var errorMessage: String?

    var indexedRootPath: String? {
        indexSummary?.rootPath
    }

    var isCurrentIndexTruncated: Bool {
        indexSummary?.wasTruncated ?? false
    }

    @ObservationIgnored private let localIndexStore: SelectedDirectoryNLQueryIndexStore?
    @ObservationIgnored private let executor: NLQueryReadOnlyExecutor
    @ObservationIgnored private let onBeforeApplyExecutorEnabled: (@Sendable (Bool) async -> Void)?
    @ObservationIgnored private var toggleIntentGeneration: UInt64 = 0
    @ObservationIgnored private var indexBuildGeneration: UInt64 = 0
    @ObservationIgnored private var requestEpoch: UInt64 = 0
    @ObservationIgnored private var activeTask: Task<Void, Never>?
    @ObservationIgnored private var activeIndexTask: Task<SelectedDirectoryIndexSummary, Error>?

    init(
        indexProvider: (any NLQueryReadOnlyIndexProviding)? = nil,
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path,
        maxIndexedRecords: Int = SelectedDirectoryNLQueryIndexStore.defaultMaxIndexedRecords,
        runDirectoryScan: (@Sendable (URL) async throws -> ScanResult)? = nil,
        onBeforeApplyExecutorEnabled: (@Sendable (Bool) async -> Void)? = nil
    ) {
        self.onBeforeApplyExecutorEnabled = onBeforeApplyExecutorEnabled
        if let indexProvider {
            self.localIndexStore = nil
            self.executor = NLQueryReadOnlyExecutor(indexProvider: indexProvider, isEnabled: false)
        } else {
            let store = SelectedDirectoryNLQueryIndexStore(
                homeDirectory: homeDirectory,
                maxIndexedRecords: maxIndexedRecords,
                runDirectoryScan: runDirectoryScan
            )
            self.localIndexStore = store
            self.executor = NLQueryReadOnlyExecutor(indexProvider: store, isEnabled: false)
        }
    }

    var usesLocalDirectoryPicker: Bool {
        localIndexStore != nil
    }

    /// 扫描用户选择的本机真实目录以构建脱敏只读索引（开始即失效上一世代索引，失败或取消绝不回退旧目录）。
    func buildIndex(for url: URL, locale: AILocale = .zhHans) async {
        guard let localIndexStore else { return }
        activeIndexTask?.cancel()
        invalidateInFlightAndResetPagination()
        indexBuildGeneration &+= 1
        let capturedBuildGeneration = indexBuildGeneration
        indexSummary = nil
        isIndexing = true
        errorMessage = nil

        let task = Task<SelectedDirectoryIndexSummary, Error> {
            try await localIndexStore.beginIndexBuild(generation: capturedBuildGeneration)
            return try await localIndexStore.scanAndBuildIndex(at: url, generation: capturedBuildGeneration)
        }
        activeIndexTask = task

        let result: Result<SelectedDirectoryIndexSummary, Error> = await withTaskCancellationHandler {
            do {
                return .success(try await task.value)
            } catch {
                return .failure(error)
            }
        } onCancel: {
            task.cancel()
        }

        guard capturedBuildGeneration == indexBuildGeneration else {
            return
        }
        activeIndexTask = nil
        isIndexing = false

        switch result {
        case let .success(summary):
            indexSummary = summary
            errorMessage = nil
        case let .failure(error) where error is CancellationError:
            indexSummary = nil
            errorMessage = locale == .en
                ? "Directory index build was cancelled; select a folder to rebuild before querying."
                : "目录只读索引构建已取消，请重新选择目录构建后再查询。"
        case let .failure(error):
            indexSummary = nil
            errorMessage = locale == .en
                ? "Failed to build directory read-only index: \(error.localizedDescription)"
                : "构建目录只读索引失败：\(error.localizedDescription)"
        }
    }

    /// 显式开启或关闭只读筛选。
    func setEnabled(_ enabled: Bool) async {
        if isEnabled != enabled {
            invalidateInFlightAndResetPagination()
            isEnabled = enabled
        }
        toggleIntentGeneration &+= 1
        let capturedIntentGeneration = toggleIntentGeneration
        await onBeforeApplyExecutorEnabled?(enabled)
        guard capturedIntentGeneration == toggleIntentGeneration else {
            return
        }
        await executor.setEnabled(enabled, intentGeneration: capturedIntentGeneration)
    }

    /// 执行当前查询；默认重置至第一页。本地目录模式下仅允许查询当前已成功构建的世代索引。
    func runQuery(locale: AILocale, resetOffset: Bool = true) async {
        if usesLocalDirectoryPicker {
            guard isEnabled else {
                invalidateInFlightAndResetPagination()
                errorMessage = NLQueryExecutionError.featureDisabled.message(locale: locale)
                return
            }
            guard !isIndexing else {
                invalidateInFlightAndResetPagination()
                errorMessage = locale == .en
                    ? "Directory index is currently rebuilding; querying the previous directory is disabled until build succeeds."
                    : "目录只读索引正在重建中，已禁止查询上一目录，请等待构建完成。"
                return
            }
            guard indexSummary != nil else {
                invalidateInFlightAndResetPagination()
                errorMessage = locale == .en
                    ? "No valid directory index is available; please select a folder and build the index first."
                    : "当前没有可用的目录只读索引，请先选择目录并完成索引构建。"
                return
            }
        }

        if resetOffset {
            currentOffset = 0
        }
        requestEpoch &+= 1
        let capturedEpoch = requestEpoch
        let capturedIndexGeneration = indexSummary?.generation
        let capturedQuery = queryText
        let capturedOffset = currentOffset

        activeTask?.cancel()
        isRunning = true
        errorMessage = nil

        let task = Task { [weak self] in
            guard let self else { return }
            guard !Task.isCancelled, self.requestEpoch == capturedEpoch else { return }
            let result = await self.executor.execute(
                query: capturedQuery,
                page: NLQueryPageRequest(offset: capturedOffset, pageSize: Self.defaultPageSize),
                evaluatedAt: Date()
            )
            self.applyResult(
                result,
                epoch: capturedEpoch,
                boundIndexGeneration: capturedIndexGeneration,
                locale: locale
            )
        }
        activeTask = task
        await task.value
    }

    /// 翻至下一页。
    func goToNextPage(locale: AILocale) async {
        guard case let .matched(page) = outcome, page.hasMoreWithinLimit else { return }
        currentOffset += Self.defaultPageSize
        await runQuery(locale: locale, resetOffset: false)
    }

    /// 翻回上一页。
    func goToPreviousPage(locale: AILocale) async {
        guard currentOffset >= Self.defaultPageSize else { return }
        currentOffset -= Self.defaultPageSize
        await runQuery(locale: locale, resetOffset: false)
    }

    /// 填入预设筛选语句并执行。
    func applyPresetQuery(_ text: String, locale: AILocale) async {
        queryText = text
        await runQuery(locale: locale, resetOffset: true)
    }

    /// 清空当前结果与错误并取消在途查询。
    func clearResults() {
        invalidateInFlightAndResetPagination()
    }

    private func invalidateInFlightAndResetPagination() {
        requestEpoch &+= 1
        activeTask?.cancel()
        activeTask = nil
        isRunning = false
        currentOffset = 0
        outcome = nil
        errorMessage = nil
    }

    private func applyResult(
        _ result: Result<NLQueryExecutionOutcome, NLQueryExecutionError>,
        epoch: UInt64,
        boundIndexGeneration: UInt64?,
        locale: AILocale
    ) {
        guard epoch == requestEpoch else { return }
        if usesLocalDirectoryPicker {
            guard !isIndexing, boundIndexGeneration != nil, boundIndexGeneration == indexSummary?.generation else {
                isRunning = false
                activeTask = nil
                outcome = nil
                return
            }
        }
        isRunning = false
        activeTask = nil
        switch result {
        case let .success(executionOutcome):
            outcome = executionOutcome
            errorMessage = nil
        case let .failure(error):
            outcome = nil
            errorMessage = error.message(locale: locale)
        }
    }
}

/// 设置页 AI 面板中的自然语言只读筛选（NLQuery）真实目录宿主视图。
struct NLQueryReadOnlyHostView: View {
    let localization: LocalizationController
    @Bindable var viewModel: NLQueryReadOnlyHostViewModel
    @State private var folderPicker: NSOpenPanel?

    private var isEnglish: Bool {
        localization.effectiveLocaleIdentifier.hasPrefix("en")
    }

    private var aiLocale: AILocale {
        isEnglish ? .en : .zhHans
    }

    var currentCoverageWarning: String? {
        guard let outcome = viewModel.outcome else { return nil }
        return coverageWarningText(for: outcome)
    }

    func coverageWarningText(for outcome: NLQueryExecutionOutcome) -> String? {
        let coverage: NLQueryIndexCoverage
        switch outcome {
        case .emptyNoStoredData:
            coverage = .complete
        case let .emptyWithCoverageGap(gapCoverage), let .noMatches(_, gapCoverage):
            coverage = gapCoverage
        case let .matched(page):
            coverage = page.coverage
        }

        if let summary = viewModel.indexSummary, summary.wasTruncated {
            let baseText = isEnglish
                ? "Index truncated: only \(summary.indexedRecordCount) of \(summary.observedEntryCount) observed entries were indexed (cap \(summary.maxIndexedRecords)). Unindexed files are excluded, so empty results and rankings are not full-directory conclusions."
                : "索引已达上限并发生截断：共观测到 \(summary.observedEntryCount) 项，仅索引前 \(summary.indexedRecordCount) 项（上限 \(summary.maxIndexedRecords)）。截断之外的文件未被检索，空结果与排名均不能代表全目录结论。"
            if coverage == .partialPermissionGap {
                return baseText + (isEnglish ? " (Permission gaps were also detected.)" : "（同时存在权限缺口。）")
            }
            return baseText
        }

        guard coverage != .complete else {
            return nil
        }
        return isEnglish
            ? "Index coverage is incomplete (\(coverage.rawValue)); empty results and rankings do not represent the full directory."
            : "当前索引覆盖不完整（\(coverage.rawValue)），空结果与排名均不能代表全目录结论。"
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                safetyBanner
                controlsCard
                queryInputCard

                if let errorMessage = viewModel.errorMessage {
                    errorBanner(errorMessage)
                }

                if let outcome = viewModel.outcome {
                    outcomeView(outcome)
                }
            }
            .padding(4)
        }
        .onDisappear {
            let panel = folderPicker
            folderPicker = nil
            panel?.cancel(nil)
        }
    }

    private var safetyBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "line.3.horizontal.decrease.circle")
                .foregroundStyle(.secondary)
            Text(
                isEnglish
                    ? "Disabled by default · Compiles allowlisted syntax into bounded read-only index filters (zero SQL, zero file content reads)."
                    : "默认关闭 · 仅编译白名单受限筛选计划（零 SQL、零文件内容读取、单次快照内有界分页）。"
            )
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 8))
    }

    private var controlsCard: some View {
        GroupBox(isEnglish ? "Enable & Local Index Source" : "开关与本机索引来源") {
            VStack(alignment: .leading, spacing: 10) {
                Toggle(
                    isEnglish
                        ? "Enable Natural-Language Read-Only Filter"
                        : "启用自然语言只读筛选",
                    isOn: Binding(
                        get: { viewModel.isEnabled },
                        set: { newValue in
                            Task { await viewModel.setEnabled(newValue) }
                        }
                    )
                )

                if viewModel.usesLocalDirectoryPicker {
                    HStack(spacing: 10) {
                        Button(isEnglish ? "Choose Folder & Index" : "选择本地目录构建只读索引") {
                            chooseFolder()
                        }
                        .buttonStyle(.bordered)
                        .disabled(folderPicker != nil || viewModel.isIndexing)

                        if viewModel.isIndexing {
                            ProgressView().controlSize(.small)
                        }

                        if let summary = viewModel.indexSummary {
                            Text(summary.rootPath)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            if summary.wasTruncated {
                                Text(isEnglish ? "Truncated (\(summary.indexedRecordCount)/\(summary.observedEntryCount))" : "已截断 (\(summary.indexedRecordCount)/\(summary.observedEntryCount))")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.orange)
                            }
                        } else {
                            Text(
                                viewModel.isIndexing
                                    ? (isEnglish ? "Rebuilding index..." : "正在重建目录索引...")
                                    : (isEnglish ? "No folder indexed yet" : "尚未索引任何本机目录")
                            )
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .padding(6)
        }
    }

    private var queryInputCard: some View {
        GroupBox(isEnglish ? "Allowlisted Query" : "受限筛选语句") {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    TextField(
                        isEnglish ? "e.g. list caches and limit 10" : "例如：查找缓存 且 至少占用1 MiB 且 最多10条",
                        text: $viewModel.queryText
                    )
                    .textFieldStyle(.roundedBorder)

                    Button(isEnglish ? "Run Filter" : "执行只读筛选") {
                        Task { await viewModel.runQuery(locale: aiLocale) }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(viewModel.isRunning || viewModel.isIndexing)

                    Button(isEnglish ? "Clear" : "清除") {
                        viewModel.clearResults()
                    }
                    .buttonStyle(.bordered)
                }

                HStack(spacing: 8) {
                    Button(isEnglish ? "Caches >= 1 MiB" : "缓存 >= 1 MiB") {
                        let preset = isEnglish
                            ? "show caches and using at least 1 MiB and sort by allocated size descending and limit 10"
                            : "查找缓存 且 至少占用1 MiB 且 按占用从大到小 且 最多10条"
                        Task { await viewModel.applyPresetQuery(preset, locale: aiLocale) }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(viewModel.isRunning || viewModel.isIndexing)

                    Button(isEnglish ? "Build Artifacts" : "开发构建产物") {
                        let preset = isEnglish ? "list build artifacts and limit 10" : "列出开发构建产物 且 最多10条"
                        Task { await viewModel.applyPresetQuery(preset, locale: aiLocale) }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(viewModel.isRunning || viewModel.isIndexing)
                }
            }
            .padding(6)
        }
    }

    private func chooseFolder() {
        guard folderPicker == nil else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.resolvesAliases = false
        panel.prompt = isEnglish ? "Index (Read-Only)" : "构建只读索引"
        folderPicker = panel
        panel.begin { response in
            guard folderPicker === panel else { return }
            folderPicker = nil
            guard response == .OK, let url = panel.url else { return }
            let locale = aiLocale
            Task { await viewModel.buildIndex(for: url, locale: locale) }
        }
    }

    private func errorBanner(_ message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Text(message)
                .font(.caption)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
    }

    @ViewBuilder
    private func outcomeView(_ outcome: NLQueryExecutionOutcome) -> some View {
        let warning = coverageWarningText(for: outcome)
        switch outcome {
        case .emptyNoStoredData:
            Text(isEnglish ? "No stored index records in complete snapshot." : "索引覆盖完整，当前没有已存储记录（安全空态）。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.quaternary.opacity(0.2), in: RoundedRectangle(cornerRadius: 10))

        case .emptyWithCoverageGap:
            Text(
                warning ?? (isEnglish
                    ? "No records visible, and index coverage is incomplete."
                    : "未观测到记录，且索引存在覆盖缺口，不可视为无数据。")
            )
            .font(.subheadline)
            .foregroundStyle(.orange)
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))

        case let .noMatches(_, coverage):
            VStack(alignment: .leading, spacing: 8) {
                if let warning {
                    errorBanner(warning)
                }
                Text(
                    isEnglish
                        ? "No records matched the filter within the indexed subset (coverage: \(coverage.rawValue))."
                        : "已入索引子集内无记录命中当前筛选条件（覆盖状态：\(coverage.rawValue)）。"
                )
                .font(.subheadline)
                .foregroundStyle(warning == nil ? Color.secondary : Color.orange)
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background((warning == nil ? Color.secondary.opacity(0.08) : Color.orange.opacity(0.08)), in: RoundedRectangle(cornerRadius: 10))
            }

        case let .matched(page):
            matchedPageView(page, coverageWarning: warning)
        }
    }

    private func matchedPageView(_ page: NLQueryPageResult, coverageWarning: String?) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if let coverageWarning {
                errorBanner(coverageWarning)
            }

            HStack {
                Text(
                    isEnglish
                        ? "Matched \(page.totalMatchedInSnapshot) (limit \(page.effectiveLimit) · offset \(page.offset))"
                        : "命中 \(page.totalMatchedInSnapshot) 条（单次上限 \(page.effectiveLimit) · 偏移 \(page.offset)）"
                )
                .font(.caption.weight(.medium))
                Spacer()
                Button(isEnglish ? "Prev" : "上一页") {
                    Task { await viewModel.goToPreviousPage(locale: aiLocale) }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(viewModel.currentOffset < NLQueryReadOnlyHostViewModel.defaultPageSize || viewModel.isRunning || viewModel.isIndexing)

                Button(isEnglish ? "Next" : "下一页") {
                    Task { await viewModel.goToNextPage(locale: aiLocale) }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(!page.hasMoreWithinLimit || viewModel.isRunning || viewModel.isIndexing)
            }

            ForEach(page.items) { item in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.displayLabel)
                            .font(.subheadline.weight(.medium))
                        Text(item.category?.rawValue ?? item.entryType.rawValue)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text(ByteCountFormatter.string(fromByteCount: Int64(clamping: item.allocatedBytes), countStyle: .file))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                .padding(10)
                .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
            }
        }
    }
}
