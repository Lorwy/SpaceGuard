import Foundation
import Observation
import SpaceGuardAI
import SpaceGuardCore
import SwiftUI

/// 设置页自然语言只读筛选的纯内存合成索引数据集。
enum NLQuerySyntheticDataset: String, CaseIterable, Identifiable, Sendable {
    /// 完整合成索引（覆盖缓存、日志、开发构建产物与普通文件共 8 条脱敏记录）
    case completeSample
    /// 含权限缺口的合成索引（`.partialPermissionGap`）
    case permissionGapSample
    /// 空存储合成索引（覆盖完整 `.complete` 且 0 条记录）
    case emptyStoreSample

    var id: String { rawValue }

    func title(isEnglish: Bool) -> String {
        switch self {
        case .completeSample:
            return isEnglish ? "Complete Sample (8)" : "完整合成索引 (8条)"
        case .permissionGapSample:
            return isEnglish ? "Permission Gap Sample" : "权限缺口合成索引"
        case .emptyStoreSample:
            return isEnglish ? "Empty Store Sample" : "空存储合成索引"
        }
    }

    func snapshot(evaluatedAt: Date) -> NLQueryIndexSnapshot {
        let gib: UInt64 = 1_073_741_824
        let mib: UInt64 = 1_048_576
        let day: TimeInterval = 86_400

        switch self {
        case .completeSample:
            return NLQueryIndexSnapshot(
                coverage: .complete,
                records: [
                    Self.record(1, "Xcode Preview Cache (Synthetic)", .directory, .userLibraryCache, 8 * gib, evaluatedAt.addingTimeInterval(-45 * day)),
                    Self.record(2, "Browser Shader Cache (Synthetic)", .directory, .userLibraryCache, 6 * gib, evaluatedAt.addingTimeInterval(-35 * day)),
                    Self.record(3, "Package Mirror Cache (Synthetic)", .directory, .userLibraryCache, 4 * gib, evaluatedAt.addingTimeInterval(-20 * day)),
                    Self.record(4, "Image Thumb Cache (Synthetic)", .directory, .userLibraryCache, 2 * gib, evaluatedAt.addingTimeInterval(-10 * day)),
                    Self.record(5, "Temp Download Cache (Synthetic)", .directory, .userLibraryCache, 1_536 * mib, evaluatedAt.addingTimeInterval(-3 * day)),
                    Self.record(6, "App Diagnostics Logs (Synthetic)", .directory, .userLibraryLogs, 500 * mib, evaluatedAt.addingTimeInterval(-60 * day)),
                    Self.record(7, "Swift Build Artifacts (Synthetic)", .directory, .userDevBuildArtifact, 3 * gib, evaluatedAt.addingTimeInterval(-15 * day)),
                    Self.record(8, "Sample Archive File (Synthetic)", .regularFile, .userSubdirectory, 100 * mib, evaluatedAt.addingTimeInterval(-90 * day))
                ]
            )
        case .permissionGapSample:
            return NLQueryIndexSnapshot(
                coverage: .partialPermissionGap,
                records: [
                    Self.record(101, "User Cache Bucket A (Synthetic)", .directory, .userLibraryCache, 3 * gib, evaluatedAt.addingTimeInterval(-12 * day)),
                    Self.record(102, "User Cache Bucket B (Synthetic)", .directory, .userLibraryCache, 2 * gib, evaluatedAt.addingTimeInterval(-40 * day)),
                    Self.record(103, "User Cache Bucket C (Synthetic)", .directory, .userLibraryCache, 1 * gib, evaluatedAt.addingTimeInterval(-5 * day))
                ]
            )
        case .emptyStoreSample:
            return NLQueryIndexSnapshot(coverage: .complete, records: [])
        }
    }

    private static func record(
        _ suffix: Int,
        _ label: String,
        _ type: FileEntryType,
        _ category: AIPathCategory?,
        _ bytes: UInt64,
        _ modifiedAt: Date?
    ) -> NLQueryIndexRecord {
        let hex = String(format: "%012d", suffix)
        let uuid = UUID(uuidString: "00000000-0000-0000-0000-\(hex)") ?? UUID()
        return NLQueryIndexRecord(
            id: uuid,
            displayLabel: label,
            entryType: type,
            category: category,
            allocatedBytes: bytes,
            modifiedAt: modifiedAt
        )
    }
}

/// 线程安全纯内存只读索引数据提供器。
actor SyntheticNLQueryIndexStore: NLQueryReadOnlyIndexProviding {
    private var dataset: NLQuerySyntheticDataset
    private var datasetEpoch: UInt64 = 0
    private let evaluatedAt: Date

    init(
        dataset: NLQuerySyntheticDataset = .completeSample,
        evaluatedAt: Date
    ) {
        self.dataset = dataset
        self.evaluatedAt = evaluatedAt
    }

    func setDataset(_ newDataset: NLQuerySyntheticDataset, epoch: UInt64) {
        guard epoch >= datasetEpoch else { return }
        datasetEpoch = epoch
        dataset = newDataset
    }

    func currentDataset() -> NLQuerySyntheticDataset {
        dataset
    }

    func loadReadOnlySnapshot(maxRecords: Int) async throws -> NLQueryIndexSnapshot {
        try Task.checkCancellation()
        let snapshot = dataset.snapshot(evaluatedAt: evaluatedAt)
        guard snapshot.records.count <= maxRecords else {
            return NLQueryIndexSnapshot(
                coverage: snapshot.coverage,
                records: Array(snapshot.records.prefix(maxRecords + 1))
            )
        }
        return snapshot
    }
}

/// 设置页自然语言只读筛选宿主 ViewModel（默认关闭、有界分页、过期代次丢弃）。
@MainActor
@Observable
final class NLQueryReadOnlyHostViewModel {
    static let fixedEvaluatedAt = Date(timeIntervalSince1970: 1_765_000_000)
    static let defaultPageSize = 3

    private(set) var isEnabled: Bool = false
    var selectedDataset: NLQuerySyntheticDataset = .completeSample {
        didSet {
            if oldValue != selectedDataset {
                invalidateInFlightAndResetPagination()
            }
        }
    }
    var queryText: String = "查找缓存 且 至少占用1 GiB 且 按占用从大到小 且 最多10条" {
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

    @ObservationIgnored private let syntheticStore: SyntheticNLQueryIndexStore?
    @ObservationIgnored private let executor: NLQueryReadOnlyExecutor
    @ObservationIgnored private let onBeforeApplyExecutorEnabled: (@Sendable (Bool) async -> Void)?
    @ObservationIgnored private var toggleIntentGeneration: UInt64 = 0
    @ObservationIgnored private var requestEpoch: UInt64 = 0
    @ObservationIgnored private var activeTask: Task<Void, Never>?

    init(
        indexProvider: (any NLQueryReadOnlyIndexProviding)? = nil,
        onBeforeApplyExecutorEnabled: (@Sendable (Bool) async -> Void)? = nil
    ) {
        self.onBeforeApplyExecutorEnabled = onBeforeApplyExecutorEnabled
        if let indexProvider {
            self.syntheticStore = nil
            self.executor = NLQueryReadOnlyExecutor(indexProvider: indexProvider, isEnabled: false)
        } else {
            let store = SyntheticNLQueryIndexStore(evaluatedAt: Self.fixedEvaluatedAt)
            self.syntheticStore = store
            self.executor = NLQueryReadOnlyExecutor(indexProvider: store, isEnabled: false)
        }
    }

    /// 显式开启或关闭只读筛选：仅在开关状态实际变化时取消在途请求与重置分页（同值点击不干扰在途合法查询），
    /// 并按严格单调意图代次更新底层执行器，过期并发切换在抵达执行器时直接丢弃。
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

    /// 执行当前查询；默认重置至第一页。
    func runQuery(locale: AILocale, resetOffset: Bool = true) async {
        if resetOffset {
            currentOffset = 0
        }
        requestEpoch &+= 1
        let capturedEpoch = requestEpoch
        let capturedDataset = selectedDataset
        let capturedQuery = queryText
        let capturedOffset = currentOffset

        activeTask?.cancel()
        isRunning = true
        errorMessage = nil

        let task = Task { [weak self] in
            guard let self else { return }
            guard !Task.isCancelled, self.requestEpoch == capturedEpoch else { return }
            await self.syntheticStore?.setDataset(capturedDataset, epoch: capturedEpoch)
            guard !Task.isCancelled, self.requestEpoch == capturedEpoch else { return }
            let result = await self.executor.execute(
                query: capturedQuery,
                page: NLQueryPageRequest(offset: capturedOffset, pageSize: Self.defaultPageSize),
                evaluatedAt: Self.fixedEvaluatedAt
            )
            self.applyResult(result, epoch: capturedEpoch, locale: locale)
        }
        activeTask = task
        await task.value
    }

    /// 翻至下一页（仅当前快照有界窗口内存在更多条目时有效）。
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

    /// 填入预设演练查询并执行。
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
        locale: AILocale
    ) {
        guard epoch == requestEpoch else { return }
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

/// 设置页 AI 面板中的自然语言只读筛选（NLQuery）纯内存演练宿主视图。
struct NLQueryReadOnlyHostView: View {
    let localization: LocalizationController
    @Bindable var viewModel: NLQueryReadOnlyHostViewModel

    private var isEnglish: Bool {
        localization.effectiveLocaleIdentifier.hasPrefix("en")
    }

    private var aiLocale: AILocale {
        isEnglish ? .en : .zhHans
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
    }

    private var safetyBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "line.3.horizontal.decrease.circle")
                .foregroundStyle(.secondary)
            Text(
                isEnglish
                    ? "Disabled by default · Pure in-memory NLQuery filter drill: compiles allowlisted syntax into bounded index filters only (zero SQL, zero network, zero disk reads, single-snapshot paging)."
                    : "默认关闭 · 纯内存自然语言只读筛选演练：仅编译白名单受限筛选计划（零 SQL、零网络、零真实文件读取、单次快照内有界分页）。"
            )
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 8))
    }

    private var controlsCard: some View {
        GroupBox(isEnglish ? "Enable & Synthetic Index" : "开关与合成只读索引") {
            VStack(alignment: .leading, spacing: 10) {
                Toggle(
                    isEnglish
                        ? "Enable Natural-Language Read-Only Filter (Offline Synthetic Index)"
                        : "启用自然语言只读筛选（离线合成索引）",
                    isOn: Binding(
                        get: { viewModel.isEnabled },
                        set: { newValue in
                            Task { await viewModel.setEnabled(newValue) }
                        }
                    )
                )

                Picker(
                    isEnglish ? "Synthetic Dataset" : "合成数据集",
                    selection: $viewModel.selectedDataset
                ) {
                    ForEach(NLQuerySyntheticDataset.allCases) { dataset in
                        Text(dataset.title(isEnglish: isEnglish)).tag(dataset)
                    }
                }
                .pickerStyle(.segmented)
            }
            .padding(6)
        }
    }

    private var queryInputCard: some View {
        GroupBox(isEnglish ? "Allowlisted Query" : "受限筛选语句") {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    TextField(
                        isEnglish ? "e.g. list caches and limit 10" : "例如：查找缓存 且 至少占用1 GiB 且 最多10条",
                        text: $viewModel.queryText
                    )
                    .textFieldStyle(.roundedBorder)

                    Button(isEnglish ? "Run Filter" : "执行只读筛选") {
                        Task { await viewModel.runQuery(locale: aiLocale) }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(viewModel.isRunning)

                    Button(isEnglish ? "Clear" : "清除") {
                        viewModel.clearResults()
                    }
                    .buttonStyle(.bordered)
                }

                HStack(spacing: 8) {
                    Button(isEnglish ? "Caches >= 1 GiB" : "缓存 >= 1 GiB") {
                        let preset = isEnglish
                            ? "show caches and using at least 1 GiB and sort by allocated size descending and limit 10"
                            : "查找缓存 且 至少占用1 GiB 且 按占用从大到小 且 最多10条"
                        Task { await viewModel.applyPresetQuery(preset, locale: aiLocale) }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Button(isEnglish ? "Build Artifacts" : "开发构建产物") {
                        let preset = isEnglish ? "list build artifacts and limit 10" : "列出开发构建产物 且 最多10条"
                        Task { await viewModel.applyPresetQuery(preset, locale: aiLocale) }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Button(isEnglish ? "Test Mutating Rejection" : "演练写意图拦截") {
                        let preset = isEnglish ? "list files and delete them" : "删除临时文件"
                        Task { await viewModel.applyPresetQuery(preset, locale: aiLocale) }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
            .padding(6)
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
        switch outcome {
        case .emptyNoStoredData:
            Text(isEnglish ? "No stored index records in complete snapshot." : "索引覆盖完整，当前没有已存储记录（安全空态）。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.quaternary.opacity(0.2), in: RoundedRectangle(cornerRadius: 10))

        case let .emptyWithCoverageGap(coverage):
            Text(
                isEnglish
                    ? "No records visible, and index coverage is incomplete (\(coverage.rawValue))."
                    : "未观测到记录，但索引存在覆盖缺口（\(coverage.rawValue)），不可视为无数据。"
            )
            .font(.subheadline)
            .foregroundStyle(.orange)
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))

        case let .noMatches(_, coverage):
            Text(
                isEnglish
                    ? "No records matched the filter (coverage: \(coverage.rawValue))."
                    : "已有数据中无记录命中当前筛选条件（覆盖状态：\(coverage.rawValue)）。"
            )
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.2), in: RoundedRectangle(cornerRadius: 10))

        case let .matched(page):
            matchedPageView(page)
        }
    }

    private func matchedPageView(_ page: NLQueryPageResult) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if page.coverage != .complete {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.circle.fill")
                        .foregroundStyle(.orange)
                    Text(
                        isEnglish
                            ? "Index coverage has permission gaps (\(page.coverage.rawValue)); results may be incomplete."
                            : "当前索引存在权限缺口（\(page.coverage.rawValue)），结果可能不完整。"
                    )
                    .font(.caption)
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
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
                .disabled(viewModel.currentOffset < NLQueryReadOnlyHostViewModel.defaultPageSize || viewModel.isRunning)

                Button(isEnglish ? "Next" : "下一页") {
                    Task { await viewModel.goToNextPage(locale: aiLocale) }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(!page.hasMoreWithinLimit || viewModel.isRunning)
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
