import AppKit
import Foundation
import Observation
import SpaceGuardCore
import SpaceGuardRules
import SpaceGuardScanner
import SpaceGuardStorage
import SwiftUI

/// 主窗口 `.clean` 导航目标的真实本机目录子页签。
enum CleanHostSection: String, CaseIterable, Identifiable, Sendable {
    /// 选定目录只读查重（默认选中）
    case selectedDirectoryDedupe
    /// 选定目录声明式规则 R0–R4 风险分级
    case ruleRiskInspection
    /// 选定目录 AI/Dev 工程发现与 Git Worktree 保护
    case devDiscovery

    var id: String { rawValue }
}

/// 规则风险分级只读条目（来自真实本机目录扫描）。
struct CleanRulePreviewEntry: Identifiable, Sendable, Equatable {
    let id: UUID
    let displayName: String
    let path: String
    let classification: RuleClassification
    let estimatedBytes: Int64?
    let evidenceSummary: String
}

/// 可预览候选体积的有界汇总状态（绝不溢出崩溃，也不把未知或溢出显示为 0）。
enum CleanPreviewBytesTotalState: Sendable, Equatable {
    case none
    case unknownOnly
    case bounded(bytes: Int64, hasUnknown: Bool)
    case overflowUnavailable
}

/// 选定目录规则分级汇总（明确分离「底层扫描覆盖」与「预览条目截断」）。
struct CleanRulePreviewSummary: Sendable, Equatable {
    let rootPath: String
    let entries: [CleanRulePreviewEntry]
    let isScanCoverageComplete: Bool
    let totalScannedEntries: Int
    let previewLimit: Int

    var previewedCount: Int { entries.count }
    var isPreviewTruncated: Bool { totalScannedEntries > entries.count }
}

/// 目录规则分级加载状态。
enum CleanRulePreviewLoadState: Sendable, Equatable {
    case unselected
    case scanning(rootPath: String)
    case verified(CleanRulePreviewSummary)
    case failed(String)
}

/// 真实选定目录声明式规则 R0–R4 风险分级 ViewModel（严格只读、默认全未勾选）。
@MainActor
@Observable
final class SelectedDirectoryRuleScanViewModel {
    static let defaultPreviewLimit = 500

    private(set) var loadState: CleanRulePreviewLoadState = .unselected
    var riskFilter: RiskLevel?
    var selectedEntryID: UUID?

    @ObservationIgnored private var scanEpoch: UInt64 = 0
    @ObservationIgnored private var activeTask: Task<Void, Never>?

    private let homeDirectory: String
    private let previewLimit: Int
    private let runDirectoryScan: @Sendable (URL) async throws -> ScanResult

    init(
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path,
        previewLimit: Int = SelectedDirectoryRuleScanViewModel.defaultPreviewLimit,
        runDirectoryScan: (@Sendable (URL) async throws -> ScanResult)? = nil
    ) {
        self.homeDirectory = homeDirectory
        self.previewLimit = max(1, previewLimit)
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

    /// 扫描用户显式选定的真实目录并用内置规则引擎执行 R0–R4 分类。
    func scanDirectory(_ url: URL) async {
        guard !Task.isCancelled else { return }
        scanEpoch &+= 1
        let capturedEpoch = scanEpoch
        activeTask?.cancel()
        riskFilter = nil
        selectedEntryID = nil
        loadState = .scanning(rootPath: url.path)

        let home = homeDirectory
        let limit = previewLimit
        let executeScan = runDirectoryScan
        let worker = Task.detached(priority: .userInitiated) { () throws -> CleanRulePreviewSummary in
            try Task.checkCancellation()
            let scanResult = try await executeScan(url)
            try Task.checkCancellation()
            guard scanResult.status != .cancelled else {
                throw CancellationError()
            }
            guard scanResult.status == .completed else {
                throw SpaceGuardError.invalidPath(path: url.path, reason: "目录扫描未完成，无法进行规则分级")
            }

            let engine = try BuiltInRulePack.makeEngine(homeDirectory: home)
            let isScanCoverageComplete = scanResult.coverageScope.isComplete && scanResult.inaccessibleCount == 0
            let coverage: RuleScanCoverage = isScanCoverageComplete ? .complete : .partial

            var totalScannedEntries = 0
            var entries: [CleanRulePreviewEntry] = []
            entries.reserveCapacity(min(scanResult.entries.count, limit))
            for scanned in scanResult.entries {
                try Task.checkCancellation()
                let node = scanned.node
                guard node.path != scanResult.rootPath else { continue }
                totalScannedEntries += 1
                guard entries.count < limit else { continue }
                let permission: PermissionState = node.permissionState == .accessible ? .accessible : .denied
                let residency: RuleResidency = scanned.datalessState == .local ? .local : .dataless
                let observation = RuleObservation(
                    path: node.path,
                    verifiedPath: node.path,
                    fileType: node.fileType,
                    permission: permission,
                    coverage: coverage,
                    residency: residency,
                    regeneration: .unknown,
                    ownership: .unknown
                )
                let classification = engine.classify(observation)
                let bytes: Int64? = node.size.allocatedBytes >= 0 ? node.size.allocatedBytes : nil
                let summary = Self.describeClassification(classification)
                entries.append(
                    CleanRulePreviewEntry(
                        id: UUID(),
                        displayName: node.name,
                        path: node.path,
                        classification: classification,
                        estimatedBytes: bytes,
                        evidenceSummary: summary
                    )
                )
            }
            return CleanRulePreviewSummary(
                rootPath: scanResult.rootPath,
                entries: entries,
                isScanCoverageComplete: isScanCoverageComplete,
                totalScannedEntries: totalScannedEntries,
                previewLimit: limit
            )
        }
        activeTask = Task { [weak self] in
            do {
                let summary = try await withTaskCancellationHandler {
                    try await worker.value
                } onCancel: {
                    worker.cancel()
                }
                guard let self, self.scanEpoch == capturedEpoch else { return }
                self.activeTask = nil
                if let failure = Self.validateFailClosed(summary.entries) {
                    self.loadState = .failed(failure)
                    return
                }
                self.loadState = .verified(summary)
            } catch is CancellationError {
                guard let self, self.scanEpoch == capturedEpoch else { return }
                self.activeTask = nil
                self.loadState = .unselected
            } catch {
                guard let self, self.scanEpoch == capturedEpoch else { return }
                self.activeTask = nil
                self.loadState = .failed("目录规则分级失败：\(error.localizedDescription)")
            }
        }
        await activeTask?.value
    }

    /// 取消当前扫描或清空已有结果。
    func cancelOrClear() {
        scanEpoch &+= 1
        activeTask?.cancel()
        activeTask = nil
        riskFilter = nil
        selectedEntryID = nil
        loadState = .unselected
    }

    var currentSummary: CleanRulePreviewSummary? {
        guard case let .verified(summary) = loadState else { return nil }
        return summary
    }

    var isPreviewTruncated: Bool {
        currentSummary?.isPreviewTruncated ?? false
    }

    var currentEntries: [CleanRulePreviewEntry] {
        currentSummary?.entries ?? []
    }

    var filteredEntries: [CleanRulePreviewEntry] {
        let sorted = currentEntries.sorted { lhs, rhs in
            let leftRisk = Self.riskSortOrder(lhs.classification.effectiveRisk)
            let rightRisk = Self.riskSortOrder(rhs.classification.effectiveRisk)
            if leftRisk != rightRisk {
                return leftRisk < rightRisk
            }
            return lhs.displayName.localizedStandardCompare(rhs.displayName) == .orderedAscending
        }
        guard let riskFilter else { return sorted }
        return sorted.filter { $0.classification.effectiveRisk == riskFilter }
    }

    func count(for risk: RiskLevel) -> Int {
        currentEntries.filter { $0.classification.effectiveRisk == risk }.count
    }

    var reviewableCandidateCount: Int {
        currentEntries.filter(Self.isReviewableCandidate).count
    }

    var reviewableBytesTotalState: CleanPreviewBytesTotalState {
        guard !currentEntries.isEmpty else { return .none }
        let candidates = currentEntries.filter(Self.isReviewableCandidate)
        guard !candidates.isEmpty else { return .bounded(bytes: 0, hasUnknown: false) }

        var sum: Int64 = 0
        var hasKnown = false
        var hasUnknown = false
        for entry in candidates {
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

    private nonisolated static func describeClassification(_ classification: RuleClassification) -> String {
        switch classification.disposition {
        case .protected:
            return "命中 HardcodedDenylist 保护规则，强制锁定为 protected / R4。"
        case .readOnly:
            return "命中 R0 只读说明规则，仅作空间归因解释，绝不进入可清理候选。"
        case .candidate:
            return "命中规则且证据有效，默认仍保持未勾选。"
        case .needsEvidence:
            return "存在覆盖缺口或安全证据不足，已保守降级为需补充证据。"
        case .unmatched:
            return "未命中内置声明式规则，保留只读观察状态。"
        }
    }

    private static func isReviewableCandidate(_ entry: CleanRulePreviewEntry) -> Bool {
        guard entry.classification.disposition == .candidate,
              let risk = entry.classification.effectiveRisk else {
            return false
        }
        return risk != .r0 && risk != .r4
    }

    private static func riskSortOrder(_ risk: RiskLevel?) -> Int {
        switch risk {
        case .r1: return 0
        case .r2: return 1
        case .r3: return 2
        case .r0: return 3
        case .r4: return 4
        case nil: return 5
        }
    }

    private nonisolated static func validateFailClosed(_ entries: [CleanRulePreviewEntry]) -> String? {
        var seenIDs = Set<UUID>()
        for entry in entries {
            if !seenIDs.insert(entry.id).inserted {
                return "检测到重复条目标识，已拒绝展示存在冲突的规则结果。"
            }
            if let bytes = entry.estimatedBytes, bytes < 0 {
                return "检测到非法负体积统计，已拒绝展示损坏的规则结果。"
            }
            if entry.classification.defaultSelected {
                return "检测到非法默认勾选标记，已触发 fail-closed 拦截。"
            }
            if entry.classification.disposition == .candidate,
               let risk = entry.classification.effectiveRisk,
               risk == .r0 || risk == .r4 {
                return "R0/R4 不可作为可清理候选输出，当前快照存在矛盾判定。"
            }
        }
        return nil
    }
}

/// 真实选定目录 AI/Dev 工程发现状态。
enum DevDiscoveryScanLoadState: Sendable, Equatable {
    case unselected
    case scanning(rootPath: String)
    case verified(rootPath: String, report: DevDiscoveryReport)
    case failed(String)
}

/// 真实选定目录 AI/Dev 工程发现与 Git Worktree 保护 ViewModel（严格只读、零删除）。
@MainActor
@Observable
final class SelectedDirectoryDevDiscoveryViewModel {
    private(set) var loadState: DevDiscoveryScanLoadState = .unselected
    var dispositionFilter: DevCandidateDisposition?

    @ObservationIgnored private var scanEpoch: UInt64 = 0
    @ObservationIgnored private var activeTask: Task<Void, Never>?

    private let homeDirectory: String
    private let runDirectoryScan: @Sendable (URL) async throws -> ScanResult

    init(
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path,
        runDirectoryScan: (@Sendable (URL) async throws -> ScanResult)? = nil
    ) {
        self.homeDirectory = homeDirectory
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

    /// 扫描用户显式选定的真实本地代码目录并运行 `DevDiscovery`。
    func scanDirectory(_ url: URL) async {
        guard !Task.isCancelled else { return }
        scanEpoch &+= 1
        let capturedEpoch = scanEpoch
        activeTask?.cancel()
        dispositionFilter = nil
        loadState = .scanning(rootPath: url.path)

        let home = homeDirectory
        let executeScan = runDirectoryScan
        let worker = Task.detached(priority: .userInitiated) { () throws -> (String, DevDiscoveryReport) in
            try Task.checkCancellation()
            let scanResult = try await executeScan(url)
            try Task.checkCancellation()
            guard scanResult.status != .cancelled else {
                throw CancellationError()
            }
            guard scanResult.status == .completed,
                  let rootEntry = scanResult.entries.first(where: { $0.node.path == scanResult.rootPath }) else {
                throw SpaceGuardError.invalidPath(path: url.path, reason: "工程目录扫描未完成或缺少根快照")
            }

            let coverage: DevScanCoverage = (scanResult.coverageScope.isComplete && scanResult.inaccessibleCount == 0)
                ? .complete
                : .partial
            let observedEntries: [DevObservedEntry] = scanResult.entries.map { entry in
                let residency: DevResidency = entry.datalessState == .local ? .local : .dataless
                return DevObservedEntry(
                    node: entry.node,
                    verifiedPath: entry.node.path,
                    residency: residency,
                    blockSharing: .unknown
                )
            }
            let snapshot = DevScanSnapshot(
                rootPath: scanResult.rootPath,
                rootIdentity: rootEntry.node.identity,
                completedAt: scanResult.finishedAt,
                coverage: coverage,
                entries: observedEntries
            )
            let engine = try DevDiscovery(homeDirectory: home)
            let report = try engine.discover(snapshot, runtime: [], now: scanResult.finishedAt)
            return (scanResult.rootPath, report)
        }

        activeTask = Task { [weak self] in
            do {
                let (rootPath, report) = try await withTaskCancellationHandler {
                    try await worker.value
                } onCancel: {
                    worker.cancel()
                }
                guard let self, self.scanEpoch == capturedEpoch else { return }
                self.activeTask = nil
                if let failure = Self.validateFailClosed(report) {
                    self.loadState = .failed(failure)
                    return
                }
                self.loadState = .verified(rootPath: rootPath, report: report)
            } catch is CancellationError {
                guard let self, self.scanEpoch == capturedEpoch else { return }
                self.activeTask = nil
                self.loadState = .unselected
            } catch {
                guard let self, self.scanEpoch == capturedEpoch else { return }
                self.activeTask = nil
                self.loadState = .failed("开发工程发现失败：\(error.localizedDescription)")
            }
        }
        await activeTask?.value
    }

    func cancelOrClear() {
        scanEpoch &+= 1
        activeTask?.cancel()
        activeTask = nil
        dispositionFilter = nil
        loadState = .unselected
    }

    var currentReport: DevDiscoveryReport? {
        guard case let .verified(_, report) = loadState else { return nil }
        return report
    }

    var filteredCandidates: [DevCandidate] {
        guard let report = currentReport else { return [] }
        guard let dispositionFilter else { return report.candidates }
        return report.candidates.filter { $0.disposition == dispositionFilter }
    }

    func count(for disposition: DevCandidateDisposition) -> Int {
        guard let report = currentReport else { return 0 }
        return report.candidates.filter { $0.disposition == disposition }.count
    }

    var reviewOnlyCount: Int {
        count(for: .reviewOnly)
    }

    private nonisolated static func validateFailClosed(_ report: DevDiscoveryReport) -> String? {
        guard report.skippedEntries >= 0 else {
            return "检测到非法负跳过计数，已 fail-closed 拦截。"
        }
        var seenKeys = Set<String>()
        for candidate in report.candidates {
            let key = "\(candidate.kind.rawValue)::\(candidate.path)"
            if !seenKeys.insert(key).inserted {
                return "检测到重复工程发现候选，已拒绝展示存在冲突的报告。"
            }
            if candidate.defaultSelected {
                return "检测到非法默认勾选标记，已触发 fail-closed 拦截。"
            }
            if let entryBytes = candidate.size.entryAllocatedBytes, entryBytes < 0 {
                return "检测到非法负字节统计，已 fail-closed 拦截。"
            }
        }
        return nil
    }
}

/// 主窗口 `.clean` 导航目标真实只读宿主页：查重、目录规则分级与开发工程发现均走真实选定目录扫描。
struct CleanHostPage: View {
    let localization: LocalizationController

    @State private var selectedSection: CleanHostSection
    @State private var ruleScanViewModel: SelectedDirectoryRuleScanViewModel
    @State private var devDiscoveryViewModel: SelectedDirectoryDevDiscoveryViewModel
    @State private var activePicker: NSOpenPanel?

    init(
        fdaChecker _: FDAChecker,
        localization: LocalizationController,
        initialSection: CleanHostSection = .selectedDirectoryDedupe,
        ruleScanViewModel: SelectedDirectoryRuleScanViewModel = SelectedDirectoryRuleScanViewModel(),
        devDiscoveryViewModel: SelectedDirectoryDevDiscoveryViewModel = SelectedDirectoryDevDiscoveryViewModel()
    ) {
        self.localization = localization
        self._selectedSection = State(initialValue: initialSection)
        self._ruleScanViewModel = State(initialValue: ruleScanViewModel)
        self._devDiscoveryViewModel = State(initialValue: devDiscoveryViewModel)
    }

    private var isEnglish: Bool {
        localization.effectiveLocaleIdentifier.hasPrefix("en")
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                headerSection
                DeveloperCacheCleanupView(english: isEnglish)
                Text(isEnglish ? "Other read-only tools" : "其他只读工具").font(.headline)

                Text(verbatim: scopedAccessDisclosure)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)

                Picker(isEnglish ? "Mode" : "子视图", selection: $selectedSection) {
                    Text(isEnglish ? "Selected Folder Dedupe" : "选定目录查重").tag(CleanHostSection.selectedDirectoryDedupe)
                    Text(isEnglish ? "Rule Risk Inspection" : "目录规则分级").tag(CleanHostSection.ruleRiskInspection)
                    Text(isEnglish ? "Dev Builds & Git Guard" : "开发工程与 Git 保护").tag(CleanHostSection.devDiscovery)
                }
                .pickerStyle(.segmented)

                switch selectedSection {
                case .selectedDirectoryDedupe:
                    VStack(alignment: .leading, spacing: 12) {
                        SelectedDirectoryDedupeView(isEnglish: isEnglish)
                        readOnlyFooter(text: localization.text("app.readonly.notice"))
                    }
                    .padding(16)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 12))

                case .ruleRiskInspection:
                    ruleRiskInspectionContent

                case .devDiscovery:
                    devDiscoveryContent
                }
            }
            .padding(24)
        }
        .onDisappear {
            let panel = activePicker
            activePicker = nil
            panel?.cancel(nil)
        }
    }

    var scopedAccessDisclosure: String {
        if isEnglish {
            return "Full Disk Access is not required. Every mode reads only the local folder you explicitly choose and confirm; anything outside your selection remains unknown."
        }
        return "无需开启「完全磁盘访问权限」。所有模式均仅读取你显式选择并允许的本机目录；未选择或不可读的范围保持未知。"
    }

    private var headerSection: some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: AppDestination.clean.symbolName)
                .font(.title2)
                .foregroundStyle(.tint)
                .frame(width: 36, height: 36)
                .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))

            VStack(alignment: .leading, spacing: 2) {
                Text(localization.text(AppDestination.clean.titleKey))
                    .font(.title2.bold())
                Text(localization.text(AppDestination.clean.subtitleKey))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func readOnlyFooter(text: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "eye.fill")
                .foregroundStyle(.secondary)
            Text(text)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - 目录规则分级

    private var ruleRiskInspectionContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "lock.shield")
                    .foregroundStyle(.secondary)
                Text(
                    isEnglish
                        ? "Select a local folder to run real RuleEngine & HardcodedDenylist R0–R4 classification (read-only, zero default selection)."
                        : "选择本机目录运行真实 RuleEngine 与 HardcodedDenylist 的 R0–R4 风险分级（只读展示、默认全未勾选）。"
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                Spacer()
                Button(isEnglish ? "Choose Folder & Inspect" : "选择目录并分级") {
                    chooseFolder { url in
                        Task { await ruleScanViewModel.scanDirectory(url) }
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(activePicker != nil)

                if case .unselected = ruleScanViewModel.loadState {
                    EmptyView()
                } else {
                    Button(isEnglish ? "Clear" : "取消/清除") {
                        ruleScanViewModel.cancelOrClear()
                    }
                    .buttonStyle(.bordered)
                }
            }
            .padding(12)
            .background(.quaternary.opacity(0.28), in: RoundedRectangle(cornerRadius: 10))

            switch ruleScanViewModel.loadState {
            case .unselected:
                emptyPromptCard(
                    isEnglish
                        ? "Choose a local folder to classify its entries across R0 through R4."
                        : "请选择一个本地目录，系统将对其中条目执行真实 R0–R4 风险分级。"
                )

            case let .scanning(rootPath):
                scanningCard(rootPath: rootPath)

            case let .failed(message):
                errorCard(message)

            case let .verified(summary):
                verifiedRuleContent(summary: summary)
            }
        }
    }

    func ruleScanCoverageLabel(for summary: CleanRulePreviewSummary) -> String {
        isEnglish
            ? "Scan coverage: \(summary.isScanCoverageComplete ? "Complete" : "Partial")"
            : "扫描覆盖：\(summary.isScanCoverageComplete ? "完整" : "部分覆盖")"
    }

    func rulePreviewScopeLabel(for summary: CleanRulePreviewSummary) -> String {
        if summary.isPreviewTruncated {
            return isEnglish
                ? "Preview showing \(summary.previewedCount)/\(summary.totalScannedEntries) (truncated; candidate counts and bytes reflect previewed subset only)"
                : "预览仅显示 \(summary.previewedCount)/\(summary.totalScannedEntries)（已截断，候选数与体积仅为预览子集，非全目录统计）"
        }
        return isEnglish
            ? "Preview showing \(summary.previewedCount)/\(summary.totalScannedEntries)"
            : "预览显示 \(summary.previewedCount)/\(summary.totalScannedEntries)"
    }

    func ruleCandidateCountTitle(isTruncated: Bool) -> String {
        if isTruncated {
            return isEnglish ? "Reviewable Candidates (R1/R3 · Preview Subset)" : "可预览候选数（R1/R3 · 仅预览子集）"
        }
        return isEnglish ? "Reviewable Candidates (R1/R3)" : "可预览候选数（仅 R1/R3）"
    }

    func ruleCandidateBytesTitle(isTruncated: Bool) -> String {
        if isTruncated {
            return isEnglish ? "Candidate Bytes (Preview Subset Only)" : "候选体积（仅预览子集）"
        }
        return isEnglish ? "Candidate Bytes" : "候选体积（不含 R0/R4/缺证据）"
    }

    private func verifiedRuleContent(summary: CleanRulePreviewSummary) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 10) {
                Text(summary.rootPath)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)

                HStack(spacing: 16) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(ruleCandidateCountTitle(isTruncated: summary.isPreviewTruncated))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text("\(ruleScanViewModel.reviewableCandidateCount)")
                            .font(.title3.bold().monospacedDigit())
                    }

                    Divider().frame(height: 28)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(ruleCandidateBytesTitle(isTruncated: summary.isPreviewTruncated))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(formattedCandidateBytes)
                            .font(.title3.bold().monospacedDigit())
                    }

                    Spacer()

                    VStack(alignment: .trailing, spacing: 2) {
                        Text(ruleScanCoverageLabel(for: summary))
                            .font(.caption)
                            .foregroundStyle(summary.isScanCoverageComplete ? Color.secondary : Color.orange)
                        Text(rulePreviewScopeLabel(for: summary))
                            .font(.caption2)
                            .foregroundStyle(summary.isPreviewTruncated ? Color.orange : Color.secondary)
                    }
                }

                if summary.isPreviewTruncated {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text(rulePreviewScopeLabel(for: summary))
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
                }

                HStack(spacing: 8) {
                    riskFilterButton(risk: nil, title: isEnglish ? "All" : "全部")
                    ForEach(RiskLevel.allCases, id: \.self) { level in
                        riskFilterButton(
                            risk: level,
                            title: "\(level.rawValue) (\(ruleScanViewModel.count(for: level)))"
                        )
                    }
                }
            }
            .padding(12)
            .background(.quaternary.opacity(0.2), in: RoundedRectangle(cornerRadius: 10))

            if ruleScanViewModel.filteredEntries.isEmpty {
                emptyPromptCard(isEnglish ? "No entries match the active risk filter." : "当前筛选条件下没有条目。")
            } else {
                ForEach(ruleScanViewModel.filteredEntries) { entry in
                    ruleEntryRow(entry)
                }
            }
        }
    }

    private var formattedCandidateBytes: String {
        switch ruleScanViewModel.reviewableBytesTotalState {
        case .none:
            return isEnglish ? "Unavailable" : "暂无"
        case .unknownOnly:
            return isEnglish ? "Unknown" : "体积未知"
        case .overflowUnavailable:
            return isEnglish ? "Total unavailable" : "合计不可用"
        case let .bounded(bytes, hasUnknown):
            let base = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
            return hasUnknown ? (isEnglish ? "\(base) + unknown" : "\(base)（含未知体积）") : base
        }
    }

    private func riskFilterButton(risk: RiskLevel?, title: String) -> some View {
        let isSelected = ruleScanViewModel.riskFilter == risk
        return Button(title) {
            ruleScanViewModel.riskFilter = risk
        }
        .buttonStyle(.bordered)
        .tint(isSelected ? .accentColor : .secondary)
    }

    private func ruleEntryRow(_ entry: CleanRulePreviewEntry) -> some View {
        let riskLabel = entry.classification.effectiveRisk?.rawValue ?? "N/A"
        let riskColor = badgeColor(for: entry.classification.effectiveRisk)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(riskLabel)
                    .font(.caption.bold().monospaced())
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(riskColor.opacity(0.18), in: Capsule())
                    .foregroundStyle(riskColor)

                Text(entry.displayName)
                    .font(.headline)

                Spacer()

                if let bytes = entry.estimatedBytes {
                    Text(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }

            Text(entry.path)
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .textSelection(.enabled)

            HStack(spacing: 8) {
                Text(localizedDisposition(entry.classification.disposition))
                    .font(.caption.weight(.medium))
                Text("·")
                    .foregroundStyle(.secondary)
                Text(isEnglish ? "Read-only · Default unchecked" : "只读展示 · 默认未勾选")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Text(entry.evidenceSummary)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
    }

    // MARK: - 开发工程与 Git 保护发现

    private var devDiscoveryContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "hammer.fill")
                    .foregroundStyle(.secondary)
                Text(
                    isEnglish
                        ? "Choose a local projects folder to run real DevDiscovery for Rust build artifacts & Git worktrees (read-only)."
                        : "选择本地项目目录运行真实 DevDiscovery，识别 Rust 构建缓存与 Git Worktree（只读，绝不伪造可释放空间）。"
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                Spacer()
                Button(isEnglish ? "Choose Projects Folder" : "选择项目目录扫描") {
                    chooseFolder { url in
                        Task { await devDiscoveryViewModel.scanDirectory(url) }
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(activePicker != nil)

                if case .unselected = devDiscoveryViewModel.loadState {
                    EmptyView()
                } else {
                    Button(isEnglish ? "Clear" : "取消/清除") {
                        devDiscoveryViewModel.cancelOrClear()
                    }
                    .buttonStyle(.bordered)
                }
            }
            .padding(12)
            .background(.quaternary.opacity(0.28), in: RoundedRectangle(cornerRadius: 10))

            switch devDiscoveryViewModel.loadState {
            case .unselected:
                emptyPromptCard(
                    isEnglish
                        ? "Choose a local folder containing Rust or Git projects to inspect real discovery findings."
                        : "请选择包含 Rust 或 Git 工程的本地目录，系统将执行真实工程发现与保护评估。"
                )

            case let .scanning(rootPath):
                scanningCard(rootPath: rootPath)

            case let .failed(message):
                errorCard(message)

            case let .verified(rootPath, report):
                verifiedDevReportView(rootPath: rootPath, report: report)
            }
        }
    }

    private func verifiedDevReportView(rootPath: String, report: DevDiscoveryReport) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 10) {
                Text(rootPath)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)

                HStack(spacing: 16) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(isEnglish ? "Discovered Projects" : "已发现工程数")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text("\(report.projects.count)")
                            .font(.title3.bold().monospacedDigit())
                    }

                    Divider().frame(height: 28)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(isEnglish ? "Review-Only Candidates" : "仅预览候选项")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text("\(devDiscoveryViewModel.reviewOnlyCount)")
                            .font(.title3.bold().monospacedDigit())
                    }

                    Divider().frame(height: 28)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(isEnglish ? "Reclaimable Space" : "可释放空间")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(isEnglish ? "Unknown (Tree/APFS)" : "未知（不估算整树与快照）")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }

                    Spacer()
                }

                HStack(spacing: 8) {
                    devFilterButton(disposition: nil, title: isEnglish ? "All" : "全部")
                    devFilterButton(
                        disposition: .reviewOnly,
                        title: (isEnglish ? "Review Only" : "仅预览") + " (\(devDiscoveryViewModel.count(for: .reviewOnly)))"
                    )
                    devFilterButton(
                        disposition: .keep,
                        title: (isEnglish ? "Keep / Protected" : "保留保护") + " (\(devDiscoveryViewModel.count(for: .keep)))"
                    )
                    devFilterButton(
                        disposition: .needsEvidence,
                        title: (isEnglish ? "Needs Evidence" : "缺证据") + " (\(devDiscoveryViewModel.count(for: .needsEvidence)))"
                    )
                }
            }
            .padding(12)
            .background(.quaternary.opacity(0.2), in: RoundedRectangle(cornerRadius: 10))

            if devDiscoveryViewModel.filteredCandidates.isEmpty {
                emptyPromptCard(isEnglish ? "No matching dev candidates found in this folder." : "当前目录下未发现匹配的开发工程候选项。")
            } else {
                ForEach(Array(devDiscoveryViewModel.filteredCandidates.enumerated()), id: \.offset) { _, candidate in
                    devCandidateCard(candidate)
                }
            }
        }
    }

    private func devFilterButton(disposition: DevCandidateDisposition?, title: String) -> some View {
        let isSelected = devDiscoveryViewModel.dispositionFilter == disposition
        return Button(title) {
            devDiscoveryViewModel.dispositionFilter = disposition
        }
        .buttonStyle(.bordered)
        .tint(isSelected ? .accentColor : .secondary)
    }

    private func devCandidateCard(_ candidate: DevCandidate) -> some View {
        let color = devDispositionColor(candidate.disposition)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(localizedDevDisposition(candidate.disposition))
                    .font(.caption.bold())
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(color.opacity(0.18), in: Capsule())
                    .foregroundStyle(color)

                Text(
                    candidate.kind == .rustFingerprint
                        ? (isEnglish ? "Rust Fingerprint" : "Rust 指纹目录")
                        : "Git Worktree"
                )
                .font(.headline)

                Text(candidate.risk.rawValue)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)

                Spacer()

                Text(isEnglish ? "Default unchecked" : "默认未勾选")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Text(candidate.path)
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .textSelection(.enabled)

            if !candidate.reasons.isEmpty {
                Text(candidate.reasons.map(localizedDevReason).joined(separator: " · "))
                    .font(.caption)
                    .foregroundStyle(.primary)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
    }

    // MARK: - 共用辅助

    private func chooseFolder(onSelected: @escaping @MainActor (URL) -> Void) {
        guard activePicker == nil else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.resolvesAliases = false
        panel.prompt = isEnglish ? "Scan (Read-Only)" : "只读扫描"
        activePicker = panel
        panel.begin { response in
            guard activePicker === panel else { return }
            activePicker = nil
            guard response == .OK, let url = panel.url else { return }
            onSelected(url)
        }
    }

    private func emptyPromptCard(_ text: String) -> some View {
        Text(text)
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.2), in: RoundedRectangle(cornerRadius: 12))
    }

    private func scanningCard(rootPath: String) -> some View {
        HStack(spacing: 10) {
            ProgressView().controlSize(.small)
            Text((isEnglish ? "Scanning (read-only): " : "正在只读扫描：") + rootPath)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.2), in: RoundedRectangle(cornerRadius: 12))
    }

    private func errorCard(_ message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
            Text(message)
                .font(.subheadline)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.red.opacity(0.1), in: RoundedRectangle(cornerRadius: 12))
    }

    private func badgeColor(for risk: RiskLevel?) -> Color {
        switch risk {
        case .r0: return .secondary
        case .r1: return .green
        case .r2: return .blue
        case .r3: return .orange
        case .r4: return .red
        case nil: return .secondary
        }
    }

    private func localizedDisposition(_ disposition: RuleDisposition) -> String {
        switch disposition {
        case .readOnly:
            return isEnglish ? "Read-only (never candidate)" : "只读解释（不入候选）"
        case .candidate:
            return isEnglish ? "Candidate preview" : "候选预览"
        case .needsEvidence:
            return isEnglish ? "Needs more evidence" : "需补充证据"
        case .protected:
            return isEnglish ? "Denylist / Protected" : "硬编码保护锁定"
        case .unmatched:
            return isEnglish ? "Unmatched" : "未命中规则"
        }
    }

    private func devDispositionColor(_ disposition: DevCandidateDisposition) -> Color {
        switch disposition {
        case .reviewOnly: return .blue
        case .keep: return .orange
        case .needsEvidence: return .secondary
        case .protected: return .red
        }
    }

    private func localizedDevDisposition(_ disposition: DevCandidateDisposition) -> String {
        switch disposition {
        case .reviewOnly: return isEnglish ? "Review Only" : "仅预览"
        case .keep: return isEnglish ? "Keep (Protected)" : "保留（保护）"
        case .needsEvidence: return isEnglish ? "Needs Evidence" : "需补充证据"
        case .protected: return isEnglish ? "Protected" : "强制保护"
        }
    }

    private func localizedDevReason(_ reason: DevCandidateReason) -> String {
        switch reason {
        case .activeBuild: return isEnglish ? "Active build in progress" : "正在活跃构建"
        case .dirtyWorktree: return isEnglish ? "Dirty Git worktree" : "脏工作区存在未提交更改"
        case .unpushedCommits: return isEnglish ? "Unpushed commits" : "存在未推送提交"
        case .recentFingerprint: return isEnglish ? "Recently used fingerprint" : "近期活跃指纹"
        case .scopeIncomplete: return isEnglish ? "Scope incomplete" : "扫描覆盖不完整"
        case .staleSnapshot: return isEnglish ? "Stale snapshot" : "快照已过期"
        case .permissionUnconfirmed: return isEnglish ? "Permission unconfirmed" : "权限未确认"
        case .residencyUnconfirmed: return isEnglish ? "Residency unconfirmed" : "驻留状态未确认"
        case .pathUnconfirmed: return isEnglish ? "Path unconfirmed" : "路径未实证"
        case .markerUnconfirmed: return isEnglish ? "Marker unconfirmed" : "工程标志未核验"
        case .protectedPath: return isEnglish ? "Denylist protected path" : "命中 Denylist 保护"
        case .protectedPermission: return isEnglish ? "Protected permission" : "受保护权限"
        case .dataless: return isEnglish ? "Cloud dataless placeholder" : "云端占位条目"
        case .activityUnknown: return isEnglish ? "Build activity unknown" : "构建活跃度未知"
        case .staleRuntimeEvidence: return isEnglish ? "Stale runtime evidence" : "运行态证据过期"
        case .gitRegistrationUnconfirmed: return isEnglish ? "Git registration unconfirmed" : "Git 注册未确认"
        case .worktreeStateUnknown: return isEnglish ? "Worktree cleanliness unknown" : "工作区状态未知"
        case .commitRetentionUnknown: return isEnglish ? "Commit retention unknown" : "提交保留状态未知"
        case .fingerprintTimeUnknown: return isEnglish ? "Fingerprint timestamp unknown" : "指纹时间未知"
        }
    }
}
