import AppKit
import Foundation
import Observation
import SpaceGuardCore
import SpaceGuardStorage
import SpaceGuardUninstaller
import SwiftUI

/// 残留治理只读宿主页数据来源类型。
package enum LeftoversSnapshotSourceKind: Sendable, Equatable {
    /// 纯内存合成离线示例，不代表本机真实应用或残留文件。
    case example
    /// 外部注入的只读观测快照，未经本机实时全盘复核，禁止参与高置信推荐。
    case injectedUnverified
}

/// 主窗口 `.leftovers` 只读残留展示条目。
package struct LeftoversReadOnlyEntry: Identifiable, Sendable, Equatable {
    package let id: UUID
    package let displayName: String
    package let path: String
    package let targetKind: CandidateTargetKind
    package let decision: LeftoverDecision
    package let estimatedBytes: Int64?
    package let isExampleSample: Bool
    package let evidenceSummary: String

    package init(
        id: UUID,
        displayName: String,
        path: String,
        targetKind: CandidateTargetKind,
        decision: LeftoverDecision,
        estimatedBytes: Int64?,
        isExampleSample: Bool,
        evidenceSummary: String
    ) {
        self.id = id
        self.displayName = displayName
        self.path = path
        self.targetKind = targetKind
        self.decision = decision
        self.estimatedBytes = estimatedBytes
        self.isExampleSample = isExampleSample
        self.evidenceSummary = evidenceSummary
    }

    /// 使用真实 `LeftoverClassifier` 对注入候选与历史账本执行只读分类并构造展示条目。
    package static func classified(
        id: UUID = UUID(),
        displayName: String,
        candidate: LeftoverCandidate,
        using classifier: LeftoverClassifier,
        history: LeftoverTrashHistory,
        estimatedBytes: Int64?,
        isExampleSample: Bool,
        evidenceSummary: String
    ) -> LeftoversReadOnlyEntry {
        let decision = classifier.classify(candidate, against: history)
        return LeftoversReadOnlyEntry(
            id: id,
            displayName: displayName,
            path: candidate.target.path,
            targetKind: candidate.target.kind,
            decision: decision,
            estimatedBytes: estimatedBytes,
            isExampleSample: isExampleSample,
            evidenceSummary: evidenceSummary
        )
    }
}

/// 主窗口 `.leftovers` 只读证据快照。
package struct LeftoversReadOnlySnapshot: Sendable, Equatable {
    package let sourceKind: LeftoversSnapshotSourceKind
    package let sourceLabel: String
    package let entries: [LeftoversReadOnlyEntry]
    package let hasHistoryOverflow: Bool
    package let hasGraphCoverageGap: Bool

    package init(
        sourceKind: LeftoversSnapshotSourceKind,
        sourceLabel: String,
        entries: [LeftoversReadOnlyEntry],
        hasHistoryOverflow: Bool = false,
        hasGraphCoverageGap: Bool = false
    ) {
        self.sourceKind = sourceKind
        self.sourceLabel = sourceLabel
        self.entries = entries
        self.hasHistoryOverflow = hasHistoryOverflow
        self.hasGraphCoverageGap = hasGraphCoverageGap
    }
}

/// 主窗口 `.leftovers` 只读快照数据源协议（禁止扫描目录、访问 `~/.Trash` 或打开磁盘 SQLite）。
package protocol LeftoversReadOnlySnapshotProviding: Sendable {
    var sourceLabel: String { get }
    func loadReadOnlySnapshot() async throws -> LeftoversReadOnlySnapshot
}

/// 纯内存注入式只读残留证据数据源。
package struct InjectedLeftoversReadOnlySnapshotProvider: LeftoversReadOnlySnapshotProviding, Sendable {
    package let sourceLabel: String
    private let loader: @Sendable () async throws -> LeftoversReadOnlySnapshot

    package init(snapshot: LeftoversReadOnlySnapshot) {
        self.sourceLabel = snapshot.sourceLabel
        self.loader = { snapshot }
    }

    package init(
        sourceLabel: String,
        loader: @escaping @Sendable () async throws -> LeftoversReadOnlySnapshot
    ) {
        self.sourceLabel = sourceLabel
        self.loader = loader
    }

    package func loadReadOnlySnapshot() async throws -> LeftoversReadOnlySnapshot {
        try await loader()
    }

    /// 构造基于真实 `LeftoverClassifier` 与合成路径（`/Synthetic/Users/preview/...`）的确定性离线示例快照。
    package static func samplePreviewProvider() -> InjectedLeftoversReadOnlySnapshotProvider {
        let label = "合成只读示例快照（非本机真实记录）"
        return InjectedLeftoversReadOnlySnapshotProvider(sourceLabel: label) {
            let syntheticHome = "/Synthetic/Users/preview"
            let baseDate = Date(timeIntervalSince1970: 1_765_000_000)
            let streamGeneration = UUID(uuidString: "00000000-0000-0000-0000-000000000178") ?? UUID()
            let volumeGeneration = UUID(uuidString: "00000000-0000-0000-0000-000000000179") ?? UUID()

            let trashedApp = try InstalledAppRecord(
                installation: FileIdentity(volumeID: 17, fileID: 401),
                bundlePath: "/SyntheticApps/PreviewNote.app",
                bundleInfo: AppBundleInfoSignal(
                    bundleID: "com.example.previewnote",
                    displayName: "PreviewNote"
                ),
                codeSignature: AppCodeSignatureSignal(
                    teamID: "TEAMSYNTH1",
                    signatureState: .signed
                ),
                observedAt: baseDate
            )

            let activeAlpha = try InstalledAppRecord(
                installation: FileIdentity(volumeID: 17, fileID: 501),
                bundlePath: "/SyntheticApps/SuiteAlpha.app",
                bundleInfo: AppBundleInfoSignal(
                    bundleID: "com.example.suite.alpha",
                    displayName: "Suite Alpha"
                ),
                codeSignature: AppCodeSignatureSignal(
                    teamID: "TEAMSUITE1",
                    signatureState: .signed,
                    applicationGroups: ["group.example.sharedsuite"]
                ),
                observedAt: baseDate
            )
            let activeBeta = try InstalledAppRecord(
                installation: FileIdentity(volumeID: 17, fileID: 502),
                bundlePath: "/SyntheticApps/SuiteBeta.app",
                bundleInfo: AppBundleInfoSignal(
                    bundleID: "com.example.suite.beta",
                    displayName: "Suite Beta"
                ),
                codeSignature: AppCodeSignatureSignal(
                    teamID: "TEAMSUITE1",
                    signatureState: .signed,
                    applicationGroups: ["group.example.sharedsuite"]
                ),
                observedAt: baseDate
            )

            var history = LeftoverTrashHistory()
            let trashEventID = LeftoverTrashEvent.ID(sourceGeneration: streamGeneration, sequence: 1)
            history.reportCoverage(.verified, for: streamGeneration)
            _ = history.ingest(
                LeftoverTrashEvent(
                    id: trashEventID,
                    installation: trashedApp,
                    observedAt: baseDate.addingTimeInterval(60)
                )
            )

            var builder = OwnershipGraphBuilder(
                discoveryCoverage: .complete,
                denylist: HardcodedDenylist(homeDirectory: syntheticHome)
            )
            builder.addApps([activeAlpha, activeBeta])
            let graph = builder.build()
            let classifier = LeftoverClassifier(graph: graph)

            let l1Path = "\(syntheticHome)/Library/Caches/com.example.previewnote"
            let l1Object = LeftoverObjectSnapshot(
                identity: FileIdentity(volumeID: 17, fileID: 901),
                volumeGeneration: volumeGeneration,
                createdAt: baseDate.addingTimeInterval(-300),
                entryType: .directory,
                isDataless: false
            )
            let l1Candidate = LeftoverCandidate(
                target: CandidateTargetInput(
                    path: l1Path,
                    kind: .caches,
                    associatedBundleID: "com.example.previewnote"
                ),
                current: l1Object,
                observedAt: baseDate.addingTimeInterval(120),
                ownership: .verified(
                    LeftoverHistoricalBinding(
                        trashEventID: trashEventID,
                        owner: trashedApp.installationKey,
                        exactPath: l1Path,
                        object: l1Object
                    )
                ),
                references: LeftoverNegativeEvidence(
                    runningProcess: .absent,
                    startupItem: .absent,
                    otherProductReference: .absent
                )
            )

            let l2Path = "\(syntheticHome)/Library/Preferences/com.example.legacytool.plist"
            let l2Candidate = LeftoverCandidate(
                target: CandidateTargetInput(
                    path: l2Path,
                    isDirectory: false,
                    kind: .preferences
                ),
                current: LeftoverObjectSnapshot(
                    identity: FileIdentity(volumeID: 17, fileID: 902),
                    volumeGeneration: volumeGeneration,
                    createdAt: baseDate.addingTimeInterval(-300),
                    entryType: .regularFile,
                    isDataless: false
                ),
                observedAt: baseDate.addingTimeInterval(120),
                ownership: .nameOrPath,
                references: LeftoverNegativeEvidence(
                    runningProcess: .absent,
                    startupItem: .absent,
                    otherProductReference: .absent
                )
            )

            let l3Path = "\(syntheticHome)/Library/Application Support/SyntheticUncertain"
            let l3Candidate = LeftoverCandidate(
                target: CandidateTargetInput(
                    path: l3Path,
                    kind: .applicationSupport
                ),
                current: LeftoverObjectSnapshot(
                    identity: FileIdentity(volumeID: 17, fileID: 903),
                    volumeGeneration: volumeGeneration,
                    createdAt: baseDate.addingTimeInterval(-300),
                    entryType: .directory,
                    isDataless: false
                ),
                observedAt: baseDate.addingTimeInterval(120),
                ownership: .nameOrPath,
                references: LeftoverNegativeEvidence(
                    runningProcess: .absent,
                    startupItem: .unknown,
                    otherProductReference: .absent
                )
            )

            let l4ToolchainPath = "\(syntheticHome)/.cargo/bin/cargo"
            let l4ToolchainCandidate = LeftoverCandidate(
                target: CandidateTargetInput(
                    path: l4ToolchainPath,
                    isDirectory: false,
                    kind: .other
                ),
                executableName: "cargo",
                references: LeftoverNegativeEvidence(
                    runningProcess: .absent,
                    startupItem: .absent,
                    otherProductReference: .absent
                )
            )

            let l4SharedPath = "\(syntheticHome)/Library/Group Containers/group.example.sharedsuite"
            let l4SharedCandidate = LeftoverCandidate(
                target: CandidateTargetInput(
                    path: l4SharedPath,
                    kind: .groupContainer,
                    associatedAppGroupID: "group.example.sharedsuite"
                ),
                references: LeftoverNegativeEvidence(
                    runningProcess: .absent,
                    startupItem: .absent,
                    otherProductReference: .absent
                )
            )

            let entries = [
                LeftoversReadOnlyEntry.classified(
                    id: UUID(uuidString: "00000000-0000-0000-0000-000000001001") ?? UUID(),
                    displayName: "PreviewNote 缓存目录",
                    candidate: l1Candidate,
                    using: classifier,
                    history: history,
                    estimatedBytes: 12_582_912,
                    isExampleSample: true,
                    evidenceSummary: "已绑定合成移入废纸篓事件、卷世代及对象标识一致，且无进程/启动项占用。"
                ),
                LeftoversReadOnlyEntry.classified(
                    id: UUID(uuidString: "00000000-0000-0000-0000-000000001002") ?? UUID(),
                    displayName: "LegacyTool 偏好设置",
                    candidate: l2Candidate,
                    using: classifier,
                    history: history,
                    estimatedBytes: 65_536,
                    isExampleSample: true,
                    evidenceSummary: "仅有名称/路径线索，缺少同世代历史归属绑定，仅作低置信信息展示。"
                ),
                LeftoversReadOnlyEntry.classified(
                    id: UUID(uuidString: "00000000-0000-0000-0000-000000001003") ?? UUID(),
                    displayName: "UncertainApp 支持目录",
                    candidate: l3Candidate,
                    using: classifier,
                    history: history,
                    estimatedBytes: 4_194_304,
                    isExampleSample: true,
                    evidenceSummary: "启动项反证状态未知（incompleteCoverage），保守降级为 L3 不可推荐。"
                ),
                LeftoversReadOnlyEntry.classified(
                    id: UUID(uuidString: "00000000-0000-0000-0000-000000001004") ?? UUID(),
                    displayName: "Rust Cargo CLI 工具链",
                    candidate: l4ToolchainCandidate,
                    using: classifier,
                    history: history,
                    estimatedBytes: 18_874_368,
                    isExampleSample: true,
                    evidenceSummary: "命中开发/CLI 工具链白名单护栏（L4 强制保护），严禁推荐。"
                ),
                LeftoversReadOnlyEntry.classified(
                    id: UUID(uuidString: "00000000-0000-0000-0000-000000001005") ?? UUID(),
                    displayName: "Suite 共享 Group Container",
                    candidate: l4SharedCandidate,
                    using: classifier,
                    history: history,
                    estimatedBytes: 8_388_608,
                    isExampleSample: true,
                    evidenceSummary: "多个已安装应用共享该 App Group，存在共享冲突（L4 强制阻断）。"
                )
            ]

            return LeftoversReadOnlySnapshot(
                sourceKind: .example,
                sourceLabel: label,
                entries: entries,
                hasHistoryOverflow: history.hasOverflow,
                hasGraphCoverageGap: graph.hasCoverageGap
            )
        }
    }
}

/// L1 体积汇总状态：显式区分未加载/已拦截、有界字节合计、未知体积、溢出不可用与未核验来源不统计。
package enum L1BytesTotalState: Sendable, Equatable {
    case noVerifiedSnapshot
    case notApplicableForUnverifiedSource
    case unknownOnly
    case bounded(bytes: Int64, hasUnknown: Bool)
    case overflowUnavailable
}

/// 主窗口 `.leftovers` 只读加载状态。
package enum LeftoversReadOnlyLoadState: Sendable, Equatable {
    case unselected
    case loading(sourceLabel: String)
    case verified(LeftoversReadOnlySnapshot)
    case failed(sourceLabel: String, message: String)
}

/// 主窗口 `.leftovers` 只读状态机与统计 ViewModel（严禁执行目录扫描、废纸篓读取或文件删除）。
@MainActor
@Observable
package final class LeftoversReadOnlyHostViewModel {
    package private(set) var loadState: LeftoversReadOnlyLoadState = .unselected
    package var confidenceFilter: LeftoverConfidence?
    package var selectedEntryID: UUID?

    @ObservationIgnored private var loadEpoch: UInt64 = 0
    @ObservationIgnored private var activeLoadTask: Task<LeftoversReadOnlySnapshot, Error>?

    package init() {}

    /// 从显式注入数据源异步加载只读证据，协同取消被替代的旧加载任务并以递增代次丢弃过期异步结果；
    /// 进入前已取消的调用立即无副作用返回（绝不抢占活的加载），当前最新代次在途中被外层取消时退出 `.loading` 回到 `.unselected`。
    package func load(from provider: any LeftoversReadOnlySnapshotProviding) async {
        guard !Task.isCancelled else { return }
        loadEpoch &+= 1
        let capturedEpoch = loadEpoch
        activeLoadTask?.cancel()
        activeLoadTask = nil
        confidenceFilter = nil
        selectedEntryID = nil
        loadState = .loading(sourceLabel: provider.sourceLabel)

        let loadTask = Task {
            try await provider.loadReadOnlySnapshot()
        }
        activeLoadTask = loadTask
        defer {
            if capturedEpoch == loadEpoch {
                activeLoadTask = nil
            }
        }

        do {
            let snapshot = try await withTaskCancellationHandler {
                try await loadTask.value
            } onCancel: {
                loadTask.cancel()
            }
            guard capturedEpoch == loadEpoch else { return }
            guard !Task.isCancelled else {
                loadState = .unselected
                return
            }
            if let failureReason = Self.validateFailClosed(snapshot) {
                loadState = .failed(sourceLabel: provider.sourceLabel, message: failureReason)
                return
            }
            loadState = .verified(snapshot)
        } catch {
            guard capturedEpoch == loadEpoch else { return }
            if Task.isCancelled || error is CancellationError {
                loadState = .unselected
                return
            }
            loadState = .failed(
                sourceLabel: provider.sourceLabel,
                message: "只读残留证据加载失败，已中止展示：\(error.localizedDescription)"
            )
        }
    }

    /// 加载合成只读示例快照。
    package func loadSamplePreview() async {
        await load(from: InjectedLeftoversReadOnlySnapshotProvider.samplePreviewProvider())
    }

    /// 清除当前预览并立即取消在途加载任务，避免旧证据跨状态残留。
    package func clearSelection() {
        loadEpoch &+= 1
        activeLoadTask?.cancel()
        activeLoadTask = nil
        confidenceFilter = nil
        selectedEntryID = nil
        loadState = .unselected
    }

    /// 当前已核验的只读快照（未加载或 fail-closed 失败时返回 `nil`）。
    package var currentSnapshot: LeftoversReadOnlySnapshot? {
        guard case let .verified(snapshot) = loadState else { return nil }
        return snapshot
    }

    /// 仅示例按分级展示。对未核验来源保留观测顺序，不让分级或历史筛选暗示优先级。
    package var filteredEntries: [LeftoversReadOnlyEntry] {
        guard let snapshot = currentSnapshot else { return [] }
        guard snapshot.sourceKind == .example else { return snapshot.entries }
        let sorted = snapshot.entries.sorted { lhs, rhs in
            let leftRank = Self.confidenceSortOrder(lhs.decision.confidence)
            let rightRank = Self.confidenceSortOrder(rhs.decision.confidence)
            if leftRank != rightRank {
                return leftRank < rightRank
            }
            return lhs.displayName.localizedStandardCompare(rhs.displayName) == .orderedAscending
        }
        guard let confidenceFilter else { return sorted }
        return sorted.filter { $0.decision.confidence == confidenceFilter }
    }

    /// 仅统计示例的分级条目，未核验外部数据不按供应方置信度计数。
    package func count(for confidence: LeftoverConfidence) -> Int {
        guard let snapshot = currentSnapshot, snapshot.sourceKind == .example else { return 0 }
        return snapshot.entries.filter { $0.decision.confidence == confidence }.count
    }

    /// 仅统计独立示例来源中 `L1` 且建议预览的候选条数；`.injectedUnverified` 与 `L2–L4` 永不计入推荐。
    package var l1PreviewCandidateCount: Int {
        guard let snapshot = currentSnapshot, snapshot.sourceKind == .example else { return 0 }
        return snapshot.entries.filter {
            $0.decision.confidence == .l1 && $0.decision.suggestsPreview
        }.count
    }

    /// L1 体积统计状态：有界累加，绝不溢出崩溃，也不把未知、溢出或未核验/失败状态显示为 0。
    package var l1BytesTotalState: L1BytesTotalState {
        guard let snapshot = currentSnapshot else { return .noVerifiedSnapshot }
        guard snapshot.sourceKind == .example else {
            return .notApplicableForUnverifiedSource
        }

        let l1Entries = snapshot.entries.filter {
            $0.decision.confidence == .l1 && $0.decision.suggestsPreview
        }
        guard !l1Entries.isEmpty else {
            return .bounded(bytes: 0, hasUnknown: false)
        }

        var sum: Int64 = 0
        var hasKnown = false
        var hasUnknown = false
        for entry in l1Entries {
            guard let bytes = entry.estimatedBytes else {
                hasUnknown = true
                continue
            }
            hasKnown = true
            let (nextSum, overflow) = sum.addingReportingOverflow(bytes)
            if overflow {
                return .overflowUnavailable
            }
            sum = nextSum
        }

        if !hasKnown && hasUnknown {
            return .unknownOnly
        }
        return .bounded(bytes: sum, hasUnknown: hasUnknown)
    }

    /// 仅在存在有界 L1 合计字节数时返回非空值；溢出、全未知或未核验来源均返回 `nil`。
    package var l1KnownBytes: Int64? {
        guard case let .bounded(bytes, _) = l1BytesTotalState else { return nil }
        return bytes
    }

    /// 是否存在缺少字节统计的独立示例 `L1` 条目。
    package var l1HasUnknownBytes: Bool {
        switch l1BytesTotalState {
        case .unknownOnly:
            return true
        case let .bounded(_, hasUnknown):
            return hasUnknown
        case .noVerifiedSnapshot, .notApplicableForUnverifiedSource, .overflowUnavailable:
            return false
        }
    }

    private static func confidenceSortOrder(_ confidence: LeftoverConfidence) -> Int {
        switch confidence {
        case .l1: return 0
        case .l2: return 1
        case .l3: return 2
        case .l4: return 3
        }
    }

    private static func validateFailClosed(_ snapshot: LeftoversReadOnlySnapshot) -> String? {
        var seenIDs = Set<UUID>()
        for entry in snapshot.entries {
            if !seenIDs.insert(entry.id).inserted {
                return "检测到重复条目标识，已拒绝展示存在冲突的快照。"
            }
            if let bytes = entry.estimatedBytes, bytes < 0 {
                return "检测到非法负体积统计，已拒绝展示损坏的快照。"
            }
            if entry.decision.defaultSelected {
                return "检测到非法默认勾选标记，已触发 fail-closed 拦截。"
            }
            if entry.decision.confidence == .l1 && entry.decision.reason != .verifiedHistoricalOwner {
                return "L1 置信度必须对应已核验历史归属，当前快照存在矛盾判定。"
            }
            if snapshot.sourceKind == .example && !entry.isExampleSample {
                return "示例快照中包含非示例标记条目，已拒绝混合展示。"
            }
            if snapshot.sourceKind != .example && entry.isExampleSample {
                return "非示例快照中包含示例标记条目，已拒绝混合展示。"
            }
        }
        if (snapshot.hasHistoryOverflow || snapshot.hasGraphCoverageGap)
            && snapshot.entries.contains(where: { $0.decision.confidence == .l1 }) {
            return "历史账本溢出或归属图存在覆盖缺口时禁止出现 L1 推荐，快照已 fail-closed 拒绝。"
        }
        return nil
    }
}

/// 主窗口 `.leftovers` 导航目标的纯只读残留治理宿主页（无扫描、无废纸篓读取、无勾选/删除按钮）。
/// 只将允许展示的观测投影到界面；外部行无法携带供应方归属详情。
struct LeftoversReadOnlyRowPresentation: Identifiable, Equatable {
    struct ExampleEvidence: Equatable {
        let decision: LeftoverDecision
        let summary: String
    }

    let id: UUID
    let displayName: String
    let path: String
    let reportedBytes: Int64?
    let exampleEvidence: ExampleEvidence?

    init(entry: LeftoversReadOnlyEntry, sourceKind: LeftoversSnapshotSourceKind) {
        id = entry.id
        displayName = entry.displayName
        path = entry.path
        reportedBytes = entry.estimatedBytes
        exampleEvidence = sourceKind == .example
            ? ExampleEvidence(decision: entry.decision, summary: entry.evidenceSummary)
            : nil
    }
}

/// 本页专用的双确认协调器。仅显示同名观察，不向分类快照写入。
@MainActor @Observable
final class LeftoversCachePreviewController {
    struct Selection: Equatable {
        let appGeneration: UUID
        let directoryGeneration: UUID
        let root: URL
    }

    /// 仅把本次观测关联到当时确认的快照。没有当前归属结论、候选状态或执行入口。
    struct NameEvidence: Equatable {
        let app: SelectedLocalAppPreviewController.Snapshot
        let selection: Selection
        let match: SelectedCacheNameObservation.NameObservation

        init?(
            app: SelectedLocalAppPreviewController.Snapshot?,
            selection: Selection,
            match: SelectedCacheNameObservation.NameObservation
        ) {
            guard let app, app.generation == selection.appGeneration, app.installation.isValid,
                  app.installation.bundleID.utf8.elementsEqual(match.name.utf8),
                  selection.root.path.utf8.elementsEqual(match.root.path.utf8),
                  match.path.utf8.elementsEqual((match.root.path + "/" + match.name).utf8),
                  match.identity.fileID != 0, match.identity.volumeID == match.root.identity.volumeID,
                  match.identity != match.root.identity else { return nil }
            self.app = app
            self.selection = selection
            self.match = match
        }
    }

    enum Phase {
        case idle, awaiting(Selection), observing(Selection), observed(SelectedCacheNameObservation.Outcome)
        case matched(NameEvidence)
    }

    let app: SelectedLocalAppPreviewController
    private var currentPhase: Phase = .idle
    private var selectedAppGeneration: UUID?
    var phase: Phase {
        guard let selectedAppGeneration, selectedAppGeneration == confirmedApp?.generation else { return .idle }
        return currentPhase
    }
    private var generation = UUID()
    @ObservationIgnored private var worker: Task<Void, Never>?
    @ObservationIgnored private let observe: @Sendable (String, URL) async -> SelectedCacheNameObservation.Outcome

    init(
        app: SelectedLocalAppPreviewController = .init(),
        observe: @escaping @Sendable (String, URL) async -> SelectedCacheNameObservation.Outcome = LeftoversCachePreviewController.observeNames
    ) {
        self.app = app
        self.observe = observe
    }

    private nonisolated static func observeNames(
        bundleID: String, root: URL
    ) async -> SelectedCacheNameObservation.Outcome {
        let source = SelectedCacheNameObservation(confirmedBundleID: bundleID, confirmedDirectory: root)
        return await source.observe()
    }

    private var confirmedApp: SelectedLocalAppPreviewController.Snapshot? {
        // 沿用确认位置的同代、有效安装键与原始标识字节检查；显示字段不能授权观察。
        guard app.confirmedLocation != nil else { return nil }
        return app.snapshot
    }

    func prepareDirectorySelection() -> UUID? {
        clear()
        guard let appGeneration = confirmedApp?.generation else { return nil }
        selectedAppGeneration = appGeneration
        return generation
    }

    func chooseDirectory(_ root: URL?, request: UUID) {
        guard request == generation, let selectedAppGeneration, selectedAppGeneration == confirmedApp?.generation,
              case .idle = phase else { return }
        guard let root else { currentPhase = .observed(.cancelled); return }
        // 选择回调只记录 URL；实际限定根的核验与元数据读取仅在确认后的来源执行。
        currentPhase = .awaiting(.init(appGeneration: selectedAppGeneration, directoryGeneration: request, root: root))
    }

    @discardableResult
    func confirm(_ selection: Selection) -> Task<Void, Never>? {
        guard case let .awaiting(displayed) = phase, displayed == selection,
              let snapshot = confirmedApp, snapshot.generation == selection.appGeneration,
              generation == selection.directoryGeneration else { return nil }
        currentPhase = .observing(selection)
        let task = Task { [weak self, observe] in
            // 确认与任务实际启动之间也可能已经换了 App。
            guard !Task.isCancelled, self?.confirmedApp?.generation == snapshot.generation else { return }
            let result = await observe(snapshot.installation.bundleID, selection.root)
            guard !Task.isCancelled, let self, self.generation == selection.directoryGeneration,
                  self.confirmedApp?.generation == snapshot.generation else { return }
            self.worker = nil
            if case let .unverifiedNameMatch(match) = result {
                guard let evidence = NameEvidence(app: snapshot, selection: selection, match: match) else {
                    self.currentPhase = .observed(.invalidated)
                    return
                }
                self.currentPhase = .matched(evidence)
            } else {
                self.currentPhase = .observed(result)
            }
        }
        worker = task
        return task
    }

    func cancel(_ selection: Selection) {
        switch phase {
        case let .awaiting(current), let .observing(current):
            guard current == selection else { return }
        case .idle, .observed, .matched:
            return
        }
        clear()
        selectedAppGeneration = confirmedApp?.generation
        currentPhase = .observed(.cancelled)
    }

    func clear() {
        generation = UUID()
        worker?.cancel()
        worker = nil
        selectedAppGeneration = nil
        currentPhase = .idle
    }

    func leave() {
        clear()
        app.cancel()
    }
}

struct LeftoversReadOnlyHostPage: View {
    let localization: LocalizationController

    @State private var viewModel: LeftoversReadOnlyHostViewModel
    @State private var cachePreview: LeftoversCachePreviewController
    @State private var source: Source = .example
    @State private var cachePanel: NSOpenPanel?

    private enum Source: Hashable { case example, local }

    init(
        fdaChecker _: FDAChecker, // 保留原入口兼容；离线残留页不读取或请求权限。
        localization: LocalizationController,
        viewModel: LeftoversReadOnlyHostViewModel = LeftoversReadOnlyHostViewModel(),
        cachePreview: LeftoversCachePreviewController = .init()
    ) {
        self.localization = localization
        self._viewModel = State(initialValue: viewModel)
        self._cachePreview = State(initialValue: cachePreview)
    }

    private var isEnglish: Bool {
        localization.effectiveLocaleIdentifier.hasPrefix("en")
    }

    var showsConfidenceFilters: Bool {
        viewModel.currentSnapshot?.sourceKind == .example
    }

    var visibleRows: [LeftoversReadOnlyRowPresentation] {
        guard let snapshot = viewModel.currentSnapshot else { return [] }
        return viewModel.filteredEntries.map { .init(entry: $0, sourceKind: snapshot.sourceKind) }
    }

    var externalOwnershipDisclosure: String {
        isEnglish ? "File ownership not verified." : "文件归属未经核验。"
    }

    var emptyEntriesMessage: String {
        if showsConfidenceFilters {
            return isEnglish ? "No entries match the active confidence filter." : "当前筛选条件下没有可展示条目。"
        }
        return isEnglish
            ? "The external snapshot reports no entries. Leftovers on this Mac are unknown."
            : "外部快照未报告条目。本机是否有残留仍未知。"
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                headerSection

                Picker(isEnglish ? "Source" : "来源", selection: $source) {
                    Text(isEnglish ? "Offline sample" : "离线示例").tag(Source.example)
                    Text(isEnglish ? "Local cache names" : "本机缓存名称").tag(Source.local)
                }
                .pickerStyle(.segmented)

                if source == .example {
                    readOnlyGuardBanner
                    contentSection
                } else {
                    localCacheSection
                }
            }
            .padding(24)
        }
        .onChange(of: source) { _, newSource in
            if newSource == .example { leaveLocalCache() }
            else { viewModel.clearSelection() }
        }
        .onDisappear { leaveLocalCache() }
    }

    private func leaveLocalCache() {
        closeCachePanel()
        cachePreview.leave()
    }

    private func closeCachePanel() {
        let active = cachePanel
        cachePanel = nil
        active?.cancel(nil)
    }

    static let localCacheFolderHint = "~/Library/Caches"

    var cacheFolderNavigationMessage: String {
        isEnglish ? "In the folder picker, press ⌘⇧G, enter the path below, and choose that folder."
                  : "在目录选择框按 ⌘⇧G，输入下方路径并选择该文件夹。"
    }

    private var localCacheSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(isEnglish ? "Read only: confirm the app and your own cache folder to inspect one level of names. No file contents, ownership check or cleanup."
                 : "只读：分别确认应用与当前用户的缓存目录后，仅查看一层名称。不读取文件内容，不判断归属，不提供清理。")
                .foregroundStyle(.secondary)

            SelectedLocalAppPreviewPage(controller: cachePreview.app, embedded: true) {
                closeCachePanel()
                cachePreview.clear()
            }
            if cachePreview.app.confirmedLocation != nil {
                Text(verbatim: cacheFolderNavigationMessage).foregroundStyle(.secondary)
                Text(verbatim: Self.localCacheFolderHint).font(.body.monospaced()).textSelection(.enabled)
                Button(isEnglish ? "Choose local cache folder" : "选择本机缓存目录", action: pickCache)
                    .disabled(cachePanel != nil)
                switch cachePreview.phase {
                case .idle: EmptyView()
                case let .awaiting(selection):
                    Text(verbatim: selection.root.path).textSelection(.enabled)
                    HStack {
                        Button(isEnglish ? "Confirm read-only name check" : "确认只读名称检查") {
                            cachePreview.confirm(selection)
                        }
                        Button(isEnglish ? "Cancel" : "取消") { cachePreview.cancel(selection) }
                    }
                case let .observing(selection):
                    ProgressView().controlSize(.small)
                    Button(isEnglish ? "Cancel check" : "取消检查") { cachePreview.cancel(selection) }
                case let .matched(evidence):
                    Text(isEnglish ? "Previously confirmed app snapshot" : "上次确认的 App 快照")
                        .font(.caption.bold())
                    Text(verbatim: evidence.app.path).textSelection(.enabled)
                    Text(isEnglish ? "The app was not rechecked. Shared or unverified items cannot be selected."
                         : "本次未重新核验 App，无法排除其他副本。共享或归属未知的项目不可选。")
                        .foregroundStyle(.secondary)
                    localCacheEvidence(.unverifiedNameMatch(evidence.match))
                case let .observed(outcome):
                    localCacheEvidence(outcome)
                }
            }
        }
    }

    func cacheEvidenceMessage(_ outcome: SelectedCacheNameObservation.Outcome) -> String {
        switch outcome {
        case .unverifiedNameMatch:
            isEnglish ? "Matching name only. Ownership and whether this is a leftover are unverified."
                      : "仅名称匹配，未核实归属或是否为残留。"
        case .empty: isEnglish ? "No matching folder was shown in this check." : "本次未显示匹配目录"
        case .protected:
            isEnglish ? "Skipped by protection rules; whether a related folder exists is unknown."
                      : "按保护规则跳过；是否有相关目录未知"
        case .incomplete: isEnglish ? "The folder could not be checked completely." : "目录观测不完整"
        case .cancelled: isEnglish ? "Check cancelled." : "已取消检查"
        case .invalidated: isEnglish ? "The selection changed. Confirm the app and folder again." : "所选范围已失效，请重新确认 App 与目录"
        case .unavailable: isEnglish ? "This check could not be completed. You can choose the folder again." : "本次检查未完成，可以重新选择目录"
        }
    }

    @ViewBuilder
    private func localCacheEvidence(_ outcome: SelectedCacheNameObservation.Outcome) -> some View {
        InstalledAppDataReviewSection(
            source: .localCache(message: cacheEvidenceMessage(outcome), matchingPath: matchingCachePath),
            isEnglish: isEnglish
        )
        Button(isEnglish ? "Clear check result" : "清除检查结果") { cachePreview.clear() }
    }

    // 不保存第二份结果。取消、重选或离开来源时，控制器立即撤下旧线索。
    var matchingCachePath: String? {
        guard case let .matched(evidence) = cachePreview.phase else { return nil }
        return evidence.match.path
    }

    private func pickCache() {
        guard cachePanel == nil, let request = cachePreview.prepareDirectorySelection() else { return }
        let picker = NSOpenPanel()
        picker.canChooseDirectories = true
        picker.canChooseFiles = false
        picker.treatsFilePackagesAsDirectories = false
        picker.resolvesAliases = false
        picker.allowsMultipleSelection = false
        cachePanel = picker
        picker.begin { response in
            guard cachePanel === picker else { return }
            cachePanel = nil
            cachePreview.chooseDirectory(response == .OK ? picker.url : nil, request: request)
        }
    }

    private var headerSection: some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: AppDestination.leftovers.symbolName)
                .font(.title2)
                .foregroundStyle(.tint)
                .frame(width: 36, height: 36)
                .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))

            VStack(alignment: .leading, spacing: 2) {
                Text(localization.text(AppDestination.leftovers.titleKey))
                    .font(.title2.bold())
                Text(localization.text(AppDestination.leftovers.subtitleKey))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            if source == .example {
                Button(isEnglish ? "Load Sample Leftovers" : "加载离线示例残留快照") {
                    Task { await viewModel.loadSamplePreview() }
                }
                .buttonStyle(.borderedProminent)

                if case .unselected = viewModel.loadState {
                    EmptyView()
                } else {
                    Button(isEnglish ? "Clear" : "清除预览") {
                        viewModel.clearSelection()
                    }
                    .buttonStyle(.bordered)
                }
            }
        }
    }

    var offlineScopeDisclosure: String {
        isEnglish
            ? "This page has not scanned your Mac for leftovers. The offline sample does not require Full Disk Access."
            : "此页面未扫描本机残留。查看离线示例无需开启「完全磁盘访问权限」。"
    }

    private var readOnlyGuardBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "lock.shield")
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: offlineScopeDisclosure)
                    .fontWeight(.medium)
                Text(
                    isEnglish
                        ? "Read-only: no Trash or system directory scans and no delete or selection controls. L1 only suggests review; L2–L4 are excluded from recommendations."
                        : "只读模式：不访问废纸篓、不扫描本机目录、不提供勾选或删除操作；L1 仅建议后续预览而非删除授权，L2–L4 不计入推荐量。"
                )
                .foregroundStyle(.secondary)
            }
            .font(.caption)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 10))
    }

    @ViewBuilder
    private var contentSection: some View {
        switch viewModel.loadState {
        case .unselected:
            VStack(alignment: .leading, spacing: 8) {
                Text(isEnglish ? "No leftover snapshot loaded" : "尚未加载残留证据快照")
                    .font(.headline)
                Text(
                    isEnglish
                        ? "Your Mac’s leftovers are unknown. Click \"Load Sample Leftovers\" to inspect L1–L4 classification using synthetic paths."
                        : "本机残留情况未知。可点击右上角「加载离线示例残留快照」查看基于合成路径的 L1–L4 只读置信度分类示例。"
                )
                .font(.subheadline)
                .foregroundStyle(.secondary)
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.22), in: RoundedRectangle(cornerRadius: 12))

        case let .loading(sourceLabel):
            HStack(spacing: 10) {
                ProgressView()
                Text((isEnglish ? "Verifying read-only snapshot: " : "正在核验只读残留快照：") + sourceLabel)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.22), in: RoundedRectangle(cornerRadius: 12))

        case let .failed(sourceLabel, message):
            VStack(alignment: .leading, spacing: 6) {
                Label(
                    isEnglish ? "Snapshot verification failed (fail-closed)" : "残留快照核验失败（已 fail-closed 拦截）",
                    systemImage: "exclamationmark.triangle.fill"
                )
                .font(.headline)
                .foregroundStyle(.red)
                Text(sourceLabel)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                Text(message)
                    .font(.subheadline)
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.red.opacity(0.1), in: RoundedRectangle(cornerRadius: 12))

        case let .verified(snapshot):
            verifiedContent(snapshot)
        }
    }

    private func verifiedContent(_ snapshot: LeftoversReadOnlySnapshot) -> some View {
        let rows = visibleRows
        return VStack(alignment: .leading, spacing: 14) {
            sourceBanner(snapshot)

            if snapshot.hasHistoryOverflow || snapshot.hasGraphCoverageGap {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.circle.fill")
                        .foregroundStyle(.orange)
                    Text(
                        coverageGapMessage(isExample: snapshot.sourceKind == .example)
                    )
                    .font(.caption)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
            }

            summaryAndFilters(snapshot)

            if rows.isEmpty {
                Text(verbatim: emptyEntriesMessage)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .padding(12)
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(rows) { row in
                        entryRow(row)
                    }
                }
            }
        }
    }

    private func coverageGapMessage(isExample: Bool) -> String {
        if isExample {
            return isEnglish
                ? "Coverage gap or ledger overflow reported: uncertain items remain conservative (L3/L4)."
                : "存在覆盖缺口或账本溢出：不确定条目已保持保守降级（L3/L4）。"
        }
        return isEnglish
            ? "The external source reports missing coverage or ledger overflow; ownership remains unverified."
            : "外部来源报告覆盖缺口或账本溢出；文件归属仍未经核验。"
    }

    private func sourceBanner(_ snapshot: LeftoversReadOnlySnapshot) -> some View {
        let isExample = snapshot.sourceKind == .example
        return HStack(spacing: 8) {
            Image(systemName: isExample ? "sparkles.rectangle.stack" : "doc.text.magnifyingglass")
                .foregroundStyle(isExample ? .blue : .orange)
            Text(
                isExample
                    ? (isEnglish
                        ? "Synthetic offline example only — not real files or trash events on this Mac."
                        : "仅供离线结构示例预览 —— 非本机真实文件或废纸篓事件。")
                    : (isEnglish
                        ? "Injected external observations — unverified against live disk state."
                        : "外部注入观测快照 —— 未经本机实时磁盘核验。")
            )
            .font(.caption.weight(.medium))
            Spacer()
            Text(verbatim: snapshot.sourceLabel)
                .font(.caption2.monospaced())
                .foregroundStyle(.secondary)
        }
        .padding(10)
        .background((isExample ? Color.blue : Color.orange).opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
    }

    private func summaryAndFilters(_ snapshot: LeftoversReadOnlySnapshot) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 16) {
                if snapshot.sourceKind == .example {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(isEnglish ? "Sample L1 Preview Candidates" : "示例 L1 建议预览数（非删除授权）")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text("\(viewModel.l1PreviewCandidateCount)")
                            .font(.title3.bold().monospacedDigit())
                    }

                    Divider().frame(height: 28)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(isEnglish ? "Sample L1 Known Bytes (L2–L4 Excluded)" : "示例 L1 已知体积（不含 L2–L4）")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(formattedL1Bytes)
                            .font(.title3.bold().monospacedDigit())
                    }
                } else {
                    Text(
                        isEnglish
                            ? "Unverified source: observations only, with no ownership ratings or recommendations."
                            : "外部来源未经核验：仅展示观测记录，不提供归属分级或推荐。"
                    )
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.orange)
                }

                Spacer()

                Text(
                    isEnglish
                        ? "Total entries: \(snapshot.entries.count)"
                        : "总观测条目：\(snapshot.entries.count)"
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            if showsConfidenceFilters {
                HStack(spacing: 8) {
                    filterButton(confidence: nil, title: isEnglish ? "All" : "全部")
                    ForEach(LeftoverConfidence.allCases, id: \.self) { level in
                        filterButton(
                            confidence: level,
                            title: "\(level.rawValue.uppercased()) (\(viewModel.count(for: level)))"
                        )
                    }
                }
            }
        }
        .padding(12)
        .background(.quaternary.opacity(0.2), in: RoundedRectangle(cornerRadius: 10))
    }

    private var formattedL1Bytes: String {
        switch viewModel.l1BytesTotalState {
        case .noVerifiedSnapshot:
            return isEnglish ? "Unavailable" : "暂无"
        case .notApplicableForUnverifiedSource:
            return isEnglish ? "Excluded (unverified source)" : "不计入（未核验来源）"
        case .unknownOnly:
            return isEnglish ? "Unknown" : "体积未知"
        case .overflowUnavailable:
            return isEnglish ? "Total unavailable" : "合计不可用"
        case let .bounded(bytes, hasUnknown):
            let base = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
            if hasUnknown {
                return isEnglish ? "\(base) + unknown" : "\(base)（含未知体积）"
            }
            return base
        }
    }

    private func filterButton(confidence: LeftoverConfidence?, title: String) -> some View {
        let isSelected = viewModel.confidenceFilter == confidence
        return Button(title) {
            viewModel.confidenceFilter = confidence
        }
        .buttonStyle(.bordered)
        .tint(isSelected ? .accentColor : .secondary)
    }

    @ViewBuilder
    private func entryRow(_ row: LeftoversReadOnlyRowPresentation) -> some View {
        if row.exampleEvidence != nil {
            let isSelected = viewModel.selectedEntryID == row.id
            rowContent(row)
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    isSelected ? Color.accentColor.opacity(0.08) : Color.secondary.opacity(0.08),
                    in: RoundedRectangle(cornerRadius: 10)
                )
                .contentShape(RoundedRectangle(cornerRadius: 10))
                .onTapGesture {
                    viewModel.selectedEntryID = isSelected ? nil : row.id
                }
        } else {
            rowContent(row)
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
        }
    }

    private func rowContent(_ row: LeftoversReadOnlyRowPresentation) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 8) {
                if let example = row.exampleEvidence {
                    let confidence = example.decision.confidence
                    Text(confidence.rawValue.uppercased())
                        .font(.caption.bold().monospaced())
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(badgeColor(for: confidence).opacity(0.18), in: Capsule())
                        .foregroundStyle(badgeColor(for: confidence))
                }

                Text(verbatim: row.displayName).font(.headline)
                Spacer()
                Text(verbatim: displayedSize(for: row))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            Text(verbatim: row.path)
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .textSelection(.enabled)

            if let example = row.exampleEvidence {
                HStack(spacing: 8) {
                    Text(localizedReason(example.decision.reason))
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.primary)
                    Text("·").foregroundStyle(.secondary)
                    Text(example.decision.suggestsPreview
                         ? (isEnglish ? "Sample preview · Unchecked" : "示例建议预览 · 默认未勾选")
                         : (isEnglish ? "Not recommended · Unchecked" : "不计入推荐 · 默认未勾选"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Text(verbatim: example.summary).font(.caption).foregroundStyle(.secondary)
            } else {
                Text(verbatim: externalOwnershipDisclosure)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func displayedSize(for row: LeftoversReadOnlyRowPresentation) -> String {
        guard let bytes = row.reportedBytes else { return isEnglish ? "Unknown size" : "体积未知" }
        let formatted = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
        if row.exampleEvidence != nil { return formatted }
        return isEnglish ? "Reported size: \(formatted)" : "来源报告体积：\(formatted)"
    }

    private func badgeColor(for confidence: LeftoverConfidence) -> Color {
        switch confidence {
        case .l1: return .green
        case .l2: return .blue
        case .l3: return .orange
        case .l4: return .red
        }
    }

    private func localizedReason(_ reason: LeftoverReason) -> String {
        switch reason {
        case .verifiedHistoricalOwner:
            return isEnglish ? "Verified historical owner" : "已核验历史归属"
        case .nameOrPathOnly:
            return isEnglish ? "Name or path clue only" : "仅名称或路径线索"
        case .insufficientEvidence:
            return isEnglish ? "Insufficient evidence" : "证据不足"
        case .ambiguousOwnership:
            return isEnglish ? "Ambiguous ownership" : "归属关系不明确"
        case .incompleteCoverage:
            return isEnglish ? "Incomplete coverage" : "扫描或反证覆盖不完整"
        case .outsideAppDataScope:
            return isEnglish ? "Outside app data scope" : "超出受限应用数据范围"
        case .cliToolchain:
            return isEnglish ? "CLI toolchain protection" : "CLI 工具链白名单保护"
        case .protectedTarget:
            return isEnglish ? "Protected target / Denylist" : "受保护目标 / Denylist 阻断"
        case .installedApp:
            return isEnglish ? "Installed app present" : "存在已安装应用副本"
        case .activeReference:
            return isEnglish ? "Active runtime reference" : "存在运行或引用占用"
        case .sharingConflict:
            return isEnglish ? "Shared app group or component" : "共享应用组或组件冲突"
        }
    }
}
