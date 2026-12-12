import Foundation
import Observation
import SpaceGuardCore
import SpaceGuardDeletion
import SpaceGuardStorage
import SwiftUI

/// 主窗口 `.operations` 只读历史展示条目（纯内存只读视图模型，可由 `OperationExecutionSummary` 或合成示例构造）。
public struct OpsReadOnlyHistoryEntry: Identifiable, Sendable, Equatable {
    public let id: UUID
    public let manifest: OperationManifest
    public let status: OperationStatus
    public let outcomes: [OperationItemOutcome]
    public let actualFreedBytes: Int64?
    public let observedVolumeDeltaBytes: Int64?
    public let pendingReconciliationRecords: [ReconciliationRecord]

    public var estimatedReclaimableBytes: Int64? {
        manifest.estimatedReclaimableBytes
    }

    public init(
        manifest: OperationManifest,
        status: OperationStatus,
        outcomes: [OperationItemOutcome],
        actualFreedBytes: Int64?,
        observedVolumeDeltaBytes: Int64?,
        pendingReconciliationRecords: [ReconciliationRecord] = []
    ) {
        self.id = manifest.id
        self.manifest = manifest
        self.status = status
        self.outcomes = outcomes
        self.actualFreedBytes = actualFreedBytes
        self.observedVolumeDeltaBytes = observedVolumeDeltaBytes
        self.pendingReconciliationRecords = pendingReconciliationRecords
    }

    public init(summary: OperationExecutionSummary) {
        self.id = summary.id
        self.manifest = summary.manifest
        self.status = summary.status
        self.outcomes = summary.outcomes
        self.actualFreedBytes = summary.actualFreedBytes
        self.observedVolumeDeltaBytes = summary.observedVolumeDeltaBytes
        self.pendingReconciliationRecords = summary.pendingReconciliationRecords
    }
}

/// 主窗口 `.operations` 只读历史数据源协议（仅接受显式注入或确定性内存离线快照，绝不打开任意磁盘 SQLite）。
public protocol OpsReadOnlyHistoryProviding: Sendable {
    /// 只读数据源描述标签（例如「离线示例快照」或注入来源标识）。
    var sourceLabel: String { get }

    /// 异步加载只读事务历史记录；无法核验或数据损坏时直接抛出错误。
    func loadReadOnlyHistory() async throws -> [OpsReadOnlyHistoryEntry]
}

/// 纯内存只读快照数据源（可用于显式离线快照注入或合成示例展示，零磁盘/SQLite 访问）。
public struct InjectedOpsReadOnlyHistoryProvider: OpsReadOnlyHistoryProviding, Sendable {
    public let sourceLabel: String
    private let loader: @Sendable () async throws -> [OpsReadOnlyHistoryEntry]

    public init(
        sourceLabel: String,
        summaries: [OpsReadOnlyHistoryEntry]
    ) {
        self.sourceLabel = sourceLabel
        self.loader = { summaries }
    }

    public init(
        sourceLabel: String,
        loader: @escaping @Sendable () async throws -> [OpsReadOnlyHistoryEntry]
    ) {
        self.sourceLabel = sourceLabel
        self.loader = loader
    }

    public func loadReadOnlyHistory() async throws -> [OpsReadOnlyHistoryEntry] {
        try await loader()
    }

    /// 确定性内存合成示例只读事务（仅用于主窗口结构预览，明确标注非真实本机操作记录）。
    public static func samplePreviewProvider() -> InjectedOpsReadOnlyHistoryProvider {
        let fixedDate = Date(timeIntervalSince1970: 1_750_000_000)
        let sampleOpID = UUID(uuidString: "00000000-0000-0000-0000-000000000176") ?? UUID()
        let sampleItemID = UUID(uuidString: "00000000-0000-0000-0000-000000000177") ?? UUID()
        let sampleItem = OperationManifestItem(
            id: sampleItemID,
            identity: FileIdentity(volumeID: 1, fileID: 1001),
            canonicalPath: "~/Library/Caches/com.example.preview/sample.cache",
            fileType: .regularFile,
            logicalBytes: 4096,
            modifiedAt: fixedDate,
            riskLevel: .r1,
            ruleID: "preview.cache"
        )
        let manifest = OperationManifest(
            id: sampleOpID,
            createdAt: fixedDate,
            operationType: .cleanup,
            items: [sampleItem],
            estimatedReclaimableBytes: 4096
        )
        let outcome = OperationItemOutcome(
            itemID: sampleItemID,
            status: .completed,
            trashPath: "~/.Trash/sample.cache",
            error: nil
        )
        let pendingRecord = ReconciliationRecord(
            operationID: sampleOpID,
            itemID: sampleItemID,
            originalPath: sampleItem.canonicalPath,
            trashPath: outcome.trashPath,
            state: .unresolvedDestination,
            errorReason: "示例未决对账记录（只读展示，禁止撤销或重试）",
            updatedAt: fixedDate
        )
        let entry = OpsReadOnlyHistoryEntry(
            manifest: manifest,
            status: .partiallyCompleted,
            outcomes: [outcome],
            actualFreedBytes: nil,
            observedVolumeDeltaBytes: nil,
            pendingReconciliationRecords: [pendingRecord]
        )
        return InjectedOpsReadOnlyHistoryProvider(
            sourceLabel: "合成只读示例快照（非本机真实记录）",
            summaries: [entry]
        )
    }
}

/// 纯只读对账快照读取协议：
/// - 本阶段仅接受显式注入的已核验内存对账快照或不可用状态（不自行按路径打开磁盘文件或创建 `.lock` 锁文件）；
/// - 单次刷新只加载一次有界未决对账快照；无法核实或超出预算时必须抛出错误，绝不把未知当空。
protocol OpsReadOnlyReconciliationSnapshotProviding: Sendable {
    func loadPendingReconciliationSnapshot(maxRecords: Int) async throws -> [ReconciliationRecord]
}

/// 纯内存对账快照提供器（仅接受调用方显式提供的已核验记录或明确不可用态）。
enum OpsReconciliationSnapshotSource: Sendable, Equatable {
    /// 经上游同源核验有效的未决对账记录快照（允许明确为空数组 `[]`）
    case verified([ReconciliationRecord])
    /// 对账来源缺失、损坏或尚未核验（绝不可伪装为空对账，必须 fail-closed 报错）
    case unavailable(reason: String)
}

/// 基于显式已核验内存快照的对账记录提供器（零磁盘 I/O、零锁文件）。
struct InMemoryOpsReconciliationSnapshotProvider: OpsReadOnlyReconciliationSnapshotProviding, Sendable {
    private let source: OpsReconciliationSnapshotSource

    init(source: OpsReconciliationSnapshotSource) {
        self.source = source
    }

    init(records: [ReconciliationRecord]) {
        self.source = .verified(records)
    }

    func loadPendingReconciliationSnapshot(maxRecords: Int) async throws -> [ReconciliationRecord] {
        try Task.checkCancellation()
        guard (1...2_000).contains(maxRecords) else {
            throw SpaceGuardError.storageError(reason: "对账快照加载上限超出安全范围 (1...2000)")
        }
        switch source {
        case let .verified(records):
            guard records.count <= maxRecords else {
                throw SpaceGuardError.storageError(reason: "未决对账记录数超出单次只读加载上限 (\(maxRecords))，状态不可用")
            }
            return records
        case let .unavailable(reason):
            throw SpaceGuardError.storageError(reason: reason)
        }
    }
}

/// 基于已打开同源 `FeatureLedger` 与纯只读对账快照提供器的事务历史数据源：
/// - 绝不打开任意用户输入磁盘路径、绝不创建目录或 `.lock` 锁文件、绝不持有删除/撤销执行器；
/// - 每次刷新仅加载并解析**一次**有界对账快照后按事务分组，同一次展示使用同一份对账视图；
/// - 跨重启无法可靠获取实测卷变化，统一将 `observedVolumeDeltaBytes` 保持 `nil`（绝不伪造）。
struct FeatureLedgerOpsReadOnlyHistoryProvider: OpsReadOnlyHistoryProviding, Sendable {
    let sourceLabel: String
    private let ledger: FeatureLedger
    private let reconciliationProvider: any OpsReadOnlyReconciliationSnapshotProviding
    private let operationLimit: Int
    private let reconciliationLimit: Int

    init(
        sourceLabel: String,
        ledger: FeatureLedger,
        reconciliationProvider: any OpsReadOnlyReconciliationSnapshotProviding,
        operationLimit: Int = 50,
        reconciliationLimit: Int = 500
    ) {
        self.sourceLabel = sourceLabel
        self.ledger = ledger
        self.reconciliationProvider = reconciliationProvider
        self.operationLimit = operationLimit
        self.reconciliationLimit = reconciliationLimit
    }

    func loadReadOnlyHistory() async throws -> [OpsReadOnlyHistoryEntry] {
        try Task.checkCancellation()
        guard (1...500).contains(operationLimit) else {
            throw SpaceGuardError.storageError(reason: "只读事务历史加载上限超出安全范围 (1...500)")
        }

        // 单次刷新仅加载一次有界对账快照并按 operationID 分组，避免重复解析并保证视图一致。
        let pendingSnapshot = try await reconciliationProvider.loadPendingReconciliationSnapshot(
            maxRecords: reconciliationLimit
        )
        let operations = try await ledger.recentOperations(limit: operationLimit)
        try Task.checkCancellation()
        if operations.isEmpty, !pendingSnapshot.isEmpty {
            throw OpsReadOnlyEvidenceMismatch.emptyHistoryWithPendingReconciliation
        }
        let pendingByOperationID = Dictionary(grouping: pendingSnapshot, by: \.operationID)
        var seenOperationIDs = Set<UUID>()
        var entries: [OpsReadOnlyHistoryEntry] = []
        entries.reserveCapacity(operations.count)

        for operation in operations {
            try Task.checkCancellation()
            let opID = operation.manifest.id
            guard seenOperationIDs.insert(opID).inserted else {
                throw SpaceGuardError.storageError(reason: "检测到重复事务标识 \(opID.uuidString)，已 fail-closed 中止展示")
            }
            if let actual = operation.actualFreedBytes, actual < 0 {
                throw SpaceGuardError.storageError(reason: "检测到非法负实测释放字节数，已 fail-closed 中止展示")
            }
            if let estimated = operation.manifest.estimatedReclaimableBytes, estimated < 0 {
                throw SpaceGuardError.storageError(reason: "检测到非法负估算可回收字节数，已 fail-closed 中止展示")
            }

            entries.append(
                OpsReadOnlyHistoryEntry(
                    manifest: operation.manifest,
                    status: operation.status,
                    outcomes: operation.outcomes,
                    actualFreedBytes: operation.actualFreedBytes,
                    observedVolumeDeltaBytes: nil,
                    pendingReconciliationRecords: pendingByOperationID[opID] ?? []
                )
            )
        }

        return entries
    }
}

/// 两个只读来源不一致时不给出空历史结论，也不输出条目的路径和标识。
enum OpsReadOnlyEvidenceMismatch: LocalizedError {
    case emptyHistoryWithPendingReconciliation

    var errorDescription: String? { message(isEnglish: false) }

    func message(isEnglish: Bool) -> String {
        switch self {
        case .emptyHistoryWithPendingReconciliation:
            return isEnglish
                ? "Operation history is unavailable: the ledger returned no operations, but the reconciliation snapshot has pending records."
                : "事务历史不可用：账本未返回事务，但对账快照仍有未决记录。"
        }
    }
}

/// 主窗口 `.operations` 只读宿主页状态。
public enum OpsReadOnlyHostState: Sendable, Equatable {
    case unselected
    case loading
    case verified([OpsReadOnlyHistoryEntry])
    case failed(String)
}

/// 主窗口 `.operations` 专用只读 ViewModel（绝不暴露或触发任何删除/撤销写操作）。
@MainActor
@Observable
public final class OpsReadOnlyHostViewModel {
    public private(set) var activeSourceLabel: String?
    public private(set) var state: OpsReadOnlyHostState = .unselected
    private(set) var evidenceMismatch: OpsReadOnlyEvidenceMismatch?

    private var activeProvider: (any OpsReadOnlyHistoryProviding)?
    @ObservationIgnored private var loadEpoch: UInt64 = 0
    @ObservationIgnored private var activeLoadID: UUID?

    public init(provider: (any OpsReadOnlyHistoryProviding)? = nil) {
        self.activeProvider = provider
        self.activeSourceLabel = provider?.sourceLabel
    }

    public func load(provider: any OpsReadOnlyHistoryProviding) async {
        activeProvider = provider
        activeSourceLabel = provider.sourceLabel
        await reload()
    }

    public func reload() async {
        evidenceMismatch = nil
        guard let provider = activeProvider else {
            invalidateInFlightLoads()
            state = .unselected
            return
        }

        loadEpoch &+= 1
        let capturedEpoch = loadEpoch
        let loadID = UUID()
        activeLoadID = loadID
        state = .loading

        do {
            let loaded = try await provider.loadReadOnlyHistory()
            guard activeLoadID == loadID, capturedEpoch == loadEpoch else {
                return
            }
            activeLoadID = nil
            state = .verified(loaded)
        } catch {
            guard activeLoadID == loadID, capturedEpoch == loadEpoch else {
                return
            }
            activeLoadID = nil
            evidenceMismatch = error as? OpsReadOnlyEvidenceMismatch
            state = .failed("只读核验历史快照失败，已暂停展示：\(error.localizedDescription)")
        }
    }

    public func clearProvider() {
        activeProvider = nil
        activeSourceLabel = nil
        invalidateInFlightLoads()
        evidenceMismatch = nil
        state = .unselected
    }

    private func invalidateInFlightLoads() {
        loadEpoch &+= 1
        activeLoadID = nil
    }
}

/// 主窗口 `.operations` 目的地的纯只读事务中心宿主页（不开放任意本地 SQLite 文件选择，绝不渲染撤销/删除按钮）。
struct OpsReadOnlyHostPage: View {
    let localization: LocalizationController
    private let hasSuppliedHistorySource: Bool

    @State private var viewModel: OpsReadOnlyHostViewModel

    init(
        fdaChecker _: FDAChecker, // 保留原路由构造兼容；此页不请求权限。
        localization: LocalizationController,
        provider: (any OpsReadOnlyHistoryProviding)? = nil
    ) {
        self.init(localization: localization, viewModel: OpsReadOnlyHostViewModel(provider: provider))
    }

    init(localization: LocalizationController, viewModel: OpsReadOnlyHostViewModel) {
        self.localization = localization
        self.hasSuppliedHistorySource = viewModel.activeSourceLabel != nil
        self._viewModel = State(initialValue: viewModel)
    }

    private var isEnglish: Bool {
        localization.effectiveLocaleIdentifier.hasPrefix("en")
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                headerSection

                contentSection
            }
            .padding(20)
        }
        .task {
            if viewModel.activeSourceLabel != nil, case .unselected = viewModel.state {
                await viewModel.reload()
            }
        }
    }

    var historySourceDisclosure: String {
        if hasSuppliedHistorySource {
            return isEnglish
                ? "Only the supplied read-only snapshot is shown. It may not contain all operation records."
                : "仅显示提供的只读快照，不代表全部事务记录。"
        }
        return isEnglish
            ? "The local operation ledger is not connected. The offline sample does not require Full Disk Access."
            : "当前未接入本机事务账本。离线示例无需开启「完全磁盘访问权限」。"
    }

    private var headerSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(localization.text(AppDestination.operations.titleKey))
                        .font(.title2.bold())
                    Text(
                        isEnglish
                        ? "Read-only operations & reconciliation host (deletion and undo are disabled in this window)."
                        : "只读事务中心与对账状态宿主页（主窗口完全停用删除执行与撤销操作）。"
                    )
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                }
                Spacer()
                if viewModel.activeSourceLabel != nil {
                    Button(isEnglish ? "Reload" : "刷新核验") {
                        Task { await viewModel.reload() }
                    }
                    .buttonStyle(.bordered)

                    Button(isEnglish ? "Clear" : "清除快照") {
                        viewModel.clearProvider()
                    }
                    .buttonStyle(.bordered)
                } else {
                    Button(isEnglish ? "Load Sample Snapshot" : "加载只读示例快照") {
                        Task {
                            await viewModel.load(provider: InjectedOpsReadOnlyHistoryProvider.samplePreviewProvider())
                        }
                    }
                    .buttonStyle(.borderedProminent)
                }
            }

            Text(verbatim: historySourceDisclosure)
                .font(.caption)
                .foregroundStyle(.secondary)

            if let sourceLabel = viewModel.activeSourceLabel {
                Text((isEnglish ? "Data source: " : "当前只读数据源：") + sourceLabel)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 12))
    }

    var failureDisclosure: String? {
        guard case let .failed(reason) = viewModel.state else { return nil }
        return viewModel.evidenceMismatch?.message(isEnglish: isEnglish) ?? reason
    }

    @ViewBuilder
    private var contentSection: some View {
        switch viewModel.state {
        case .unselected:
            Text(
                isEnglish
                ? "No snapshot loaded. Load the offline sample to preview transaction history and pending reconciliation."
                : "尚未加载快照。可加载离线示例，预览事务历史与未决对账。"
            )
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.2), in: RoundedRectangle(cornerRadius: 12))

        case .loading:
            HStack(spacing: 10) {
                ProgressView()
                    .controlSize(.small)
                Text(isEnglish ? "Loading read-only operation snapshot..." : "正在加载只读事务快照...")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .padding(16)

        case let .failed(reason):
            Text(verbatim: failureDisclosure ?? reason)
                .font(.subheadline)
                .foregroundStyle(.red)
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.red.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))

        case let .verified(summaries):
            if summaries.isEmpty {
                Text(isEnglish ? "Verified: no operation records in this snapshot." : "已核验：当前只读快照内暂无事务记录。")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .padding(16)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.quaternary.opacity(0.2), in: RoundedRectangle(cornerRadius: 12))
            } else {
                ForEach(summaries) { summary in
                    readOnlyOperationCard(summary)
                }
            }
        }
    }

    /// 生成只读历史卡片的中英标题。
    func operationTitle(for id: UUID) -> String {
        isEnglish ? "Operation \(id.uuidString)" : "事务 \(id.uuidString)"
    }

    /// 将事务类型映射为中英可读标签。
    func operationTypeLabel(for type: OperationType) -> String {
        switch type {
        case .trash:
            return isEnglish ? "Move to Trash" : "移入废纸篓"
        case .uninstall:
            return isEnglish ? "App Uninstall" : "应用卸载"
        case .dedupeTrash:
            return isEnglish ? "Duplicate Cleanup" : "重复文件清理"
        case .cleanup:
            return isEnglish ? "Rule Cleanup" : "规则清理"
        }
    }

    /// 仅应用卸载事务提示“不提供应用内撤销”，其余类型返回 `nil`。
    func uninstallNoInAppUndoNotice(for type: OperationType) -> String? {
        guard type == .uninstall else { return nil }
        return isEnglish
            ? "App uninstall records are history only and do not support in-app undo."
            : "应用卸载仅保留历史记录，不提供应用内撤销。"
    }

    /// 格式化只读非负字节数；`nil` 或负数统一回退为“未知 / Unknown”，真实零固定显示 `"0 B"`。
    private func formatReadOnlyBytes(_ bytes: Int64?) -> String {
        guard let bytes, bytes >= 0 else {
            return isEnglish ? "Unknown" : "未知"
        }
        if bytes == 0 {
            return "0 B"
        }
        return SpaceMetricFormatter.formatBytes(bytes)
    }

    /// 格式化只读带符号卷容量变化；`nil` 或 `Int64.min` 统一回退为“未知 / Unknown”。
    private func formatReadOnlySignedDelta(_ deltaBytes: Int64?) -> String {
        guard let deltaBytes, deltaBytes != Int64.min else {
            return isEnglish ? "Unknown" : "未知"
        }
        return SpaceMetricFormatter.formatSignedDelta(deltaBytes)
    }

    /// 生成只读历史卡片三项空间指标的双语文案。
    func operationMetricsTexts(
        for summary: OpsReadOnlyHistoryEntry
    ) -> (estimated: String, observedDelta: String, actualFreed: String) {
        let estimatedValue = formatReadOnlyBytes(summary.estimatedReclaimableBytes)
        let observedValue = formatReadOnlySignedDelta(summary.observedVolumeDeltaBytes)
        let actualValue = formatReadOnlyBytes(summary.actualFreedBytes)
        return (
            estimated: isEnglish ? "Estimated reclaimable: \(estimatedValue)" : "估算可回收：\(estimatedValue)",
            observedDelta: isEnglish ? "Observed volume change: \(observedValue)" : "实测卷容量变化：\(observedValue)",
            actualFreed: isEnglish ? "Ledger recorded freed: \(actualValue)" : "账本记录释放：\(actualValue)"
        )
    }

    private func readOnlyOperationCard(_ summary: OpsReadOnlyHistoryEntry) -> some View {
        // 注入快照也必须严格匹配当前事务，外部事务的记录不能覆盖本行历史。
        let pendingRecords = summary.pendingReconciliationRecords.filter { $0.operationID == summary.id }
        let pendingItemIDs = Set(pendingRecords.map(\.itemID))
        let metrics = operationMetricsTexts(for: summary)
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(verbatim: operationTitle(for: summary.id))
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Text(verbatim: operationTypeLabel(for: summary.manifest.operationType))
                    .font(.caption.weight(.medium))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2)
                    .background(Color.secondary.opacity(0.12), in: Capsule())
                Text(summary.status.rawValue)
                    .font(.caption.monospaced())
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2)
                    .background(Color.secondary.opacity(0.16), in: Capsule())
            }

            HStack(spacing: 16) {
                Text(verbatim: metrics.estimated)
                Text(verbatim: metrics.observedDelta)
                Text(verbatim: metrics.actualFreed)
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)

            if let uninstallNotice = uninstallNoInAppUndoNotice(for: summary.manifest.operationType) {
                Text(verbatim: uninstallNotice)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if !pendingRecords.isEmpty {
                Text(
                    isEnglish
                    ? "Pending reconciliation records: \(pendingRecords.count). Undo and retry are unavailable."
                    : "存在 \(pendingRecords.count) 条未决对账记录（只读展示，禁止撤销或重试）"
                )
                .font(.caption)
                .foregroundStyle(.orange)
            }

            ForEach(summary.manifest.items) { item in
                let isPending = pendingItemIDs.contains(item.id)
                let recordedStatus = summary.outcomes.first(where: { $0.itemID == item.id })?.status
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(item.canonicalPath)
                        .font(.caption.monospaced())
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Text(verbatim: itemDisplayStatus(isPending: isPending, recordedStatus: recordedStatus))
                    .font(.caption.weight(isPending ? .semibold : .regular))
                    .foregroundStyle(isPending ? Color.orange : Color.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .layoutPriority(1)
                }
                .padding(8)
                .background(.quaternary.opacity(0.2), in: RoundedRectangle(cornerRadius: 8))
                .accessibilityElement(children: .combine)
            }
        }
        .padding(14)
        .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 12))
    }

    /// 返回单条只读历史行的展示状态：未决对账优先于历史记录，绝不将历史当作当前对象或还原结果凭证。
    func itemDisplayStatus(isPending: Bool, recordedStatus: OperationItemStatus?) -> String {
        if isPending {
            return isEnglish
                ? "Pending reconciliation · Cannot undo or retry"
                : "待核对 · 当前不可撤销或重试"
        }
        return historicalItemStatusText(recordedStatus)
    }

    /// 只展示账本历史，不将已有状态当作当前对象或还原结果的凭证。
    private func historicalItemStatusText(_ status: OperationItemStatus?) -> String {
        guard let status else {
            return isEnglish ? "No recorded result" : "无已记录结果"
        }
        let label: String
        switch status {
        case .pending: label = isEnglish ? "Awaiting execution" : "等待执行"
        case .completed: label = isEnglish ? "Moved to Trash" : "已移入废纸篓"
        case .skipped: label = isEnglish ? "Skipped" : "已跳过"
        case .toctouMismatch: label = isEnglish ? "Item did not match" : "条目核验不一致"
        case .failed: label = isEnglish ? "Failed" : "失败"
        case .restored: label = isEnglish ? "Restored" : "已还原"
        }
        return (isEnglish ? "Ledger recorded: " : "账本记载：") + label
    }
}
