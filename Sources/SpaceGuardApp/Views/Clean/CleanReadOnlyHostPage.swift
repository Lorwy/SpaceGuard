import Foundation
import Observation
import SpaceGuardCore
import SpaceGuardRules
import SwiftUI

/// 主窗口 `.clean` 导航目标的只读子页签。
enum CleanHostSection: String, CaseIterable, Identifiable, Sendable {
    /// 既有选定目录只读查重（默认选中）
    case selectedDirectoryDedupe
    /// 纯内存声明式规则 R0–R4 风险分级离线演示
    case ruleRiskPreview
    /// 纯内存 AI/Dev 专项工程发现与脏 Git Worktree 保护离线演示
    case devDiscoveryPreview
    /// 纯内存不可变事务预览、分层确认与干跑授权撤销离线演练
    case transactionPreviewDrill

    var id: String { rawValue }
}

/// 规则风险分级只读预览条目。
struct CleanRulePreviewEntry: Identifiable, Sendable, Equatable {
    let id: UUID
    let displayName: String
    let path: String
    let classification: RuleClassification
    let estimatedBytes: Int64?
    let isExampleSample: Bool
    let evidenceSummary: String
}

/// 可预览候选体积的有界汇总状态（绝不溢出崩溃，也不把未知或溢出显示为 0）。
enum CleanPreviewBytesTotalState: Sendable, Equatable {
    case none
    case unknownOnly
    case bounded(bytes: Int64, hasUnknown: Bool)
    case overflowUnavailable
}

/// 规则风险分级预览加载状态。
enum CleanRulePreviewLoadState: Sendable, Equatable {
    case unselected
    case verified([CleanRulePreviewEntry])
    case failed(String)
}

/// 纯内存声明式规则 R0–R4 风险分级预览 ViewModel（零磁盘扫描、零勾选框、零删除操作）。
@MainActor
@Observable
final class CleanRuleRiskPreviewViewModel {
    static let syntheticHomeDirectory = "/Synthetic/Users/preview"

    private(set) var loadState: CleanRulePreviewLoadState = .unselected
    var riskFilter: RiskLevel?
    var selectedEntryID: UUID?

    init() {}

    /// 在纯内存中调用真实 `RulePackParser`、`RuleEngine` 与 `HardcodedDenylist` 生成 R0–R4 离线分级示例。
    func loadSamplePreview() {
        riskFilter = nil
        selectedEntryID = nil

        do {
            let entriesJSON: [[String: Any]] = [
                Self.makeRuleEntry(
                    id: "sample.r0.logs",
                    path: "~/Library/Logs/com.example.readonly",
                    category: "maintenance",
                    risk: "R0",
                    regenerable: false
                ),
                Self.makeRuleEntry(
                    id: "sample.r1.cache",
                    path: "~/Library/Caches/com.example.cache",
                    category: "cache",
                    risk: "R1",
                    regenerable: true
                ),
                Self.makeRuleEntry(
                    id: "sample.r1.partial_cache",
                    path: "~/Library/Caches/com.example.partial",
                    category: "cache",
                    risk: "R1",
                    regenerable: true
                ),
                Self.makeRuleEntry(
                    id: "sample.r3.app_support",
                    path: "~/Library/Application Support/com.example.highrisk",
                    category: "userData",
                    risk: "R3",
                    regenerable: false
                )
            ]

            let rulesData = try JSONSerialization.data(
                withJSONObject: [
                    "schemaVersion": 1,
                    "packVersion": "1.0.0-clean-preview",
                    "rules": entriesJSON
                ],
                options: [.sortedKeys]
            )
            let pack = try RulePackParser.parse(rulesData, source: .builtIn)
            let engine = try RuleEngine(packs: [pack], homeDirectory: Self.syntheticHomeDirectory)

            let home = Self.syntheticHomeDirectory
            let r0Path = "\(home)/Library/Logs/com.example.readonly/app.log"
            let r1Path = "\(home)/Library/Caches/com.example.cache/blob"
            let r2Path = "\(home)/Library/Caches/com.example.partial/blob"
            let r3Path = "\(home)/Library/Application Support/com.example.highrisk/store"
            let r4Path = "\(home)/.ssh/id_ed25519"

            let sampleEntries = [
                CleanRulePreviewEntry(
                    id: UUID(uuidString: "00000000-0000-0000-0000-000000004001") ?? UUID(),
                    displayName: "应用诊断日志（R0 只读）",
                    path: r0Path,
                    classification: engine.classify(
                        RuleObservation(
                            path: r0Path,
                            verifiedPath: r0Path,
                            fileType: .directory,
                            permission: .accessible,
                            coverage: .complete,
                            residency: .local,
                            regeneration: .notRegenerable,
                            ownership: .confirmedExclusive
                        )
                    ),
                    estimatedBytes: 2_097_152,
                    isExampleSample: true,
                    evidenceSummary: "命中 R0 只读说明规则，仅作空间归因解释，绝不进入可清理候选。"
                ),
                CleanRulePreviewEntry(
                    id: UUID(uuidString: "00000000-0000-0000-0000-000000004002") ?? UUID(),
                    displayName: "合成应用缓存（R1 候选预览）",
                    path: r1Path,
                    classification: engine.classify(
                        RuleObservation(
                            path: r1Path,
                            verifiedPath: r1Path,
                            fileType: .directory,
                            permission: .accessible,
                            coverage: .complete,
                            residency: .local,
                            regeneration: .confirmedRegenerable,
                            ownership: .confirmedExclusive
                        )
                    ),
                    estimatedBytes: 16_777_216,
                    isExampleSample: true,
                    evidenceSummary: "完整覆盖、标准缓存根、已确认可再生且独占归属，默认仍未勾选。"
                ),
                CleanRulePreviewEntry(
                    id: UUID(uuidString: "00000000-0000-0000-0000-000000004003") ?? UUID(),
                    displayName: "部分覆盖缓存（R2 需补充证据）",
                    path: r2Path,
                    classification: engine.classify(
                        RuleObservation(
                            path: r2Path,
                            verifiedPath: r2Path,
                            fileType: .directory,
                            permission: .accessible,
                            coverage: .partial,
                            residency: .local,
                            regeneration: .confirmedRegenerable,
                            ownership: .confirmedExclusive
                        )
                    ),
                    estimatedBytes: 8_388_608,
                    isExampleSample: true,
                    evidenceSummary: "规则基准为 R1，但因扫描覆盖为 partial，RuleEngine 自动降级为 needsEvidence 并升至 R2。"
                ),
                CleanRulePreviewEntry(
                    id: UUID(uuidString: "00000000-0000-0000-0000-000000004004") ?? UUID(),
                    displayName: "高风险应用数据（R3 候选预览）",
                    path: r3Path,
                    classification: engine.classify(
                        RuleObservation(
                            path: r3Path,
                            verifiedPath: r3Path,
                            fileType: .directory,
                            permission: .accessible,
                            coverage: .complete,
                            residency: .local,
                            regeneration: .notRegenerable,
                            ownership: .confirmedExclusive
                        )
                    ),
                    estimatedBytes: 33_554_432,
                    isExampleSample: true,
                    evidenceSummary: "命中 R3 规则且证据完整，实际执行必须经二次显式高风险确认。"
                ),
                CleanRulePreviewEntry(
                    id: UUID(uuidString: "00000000-0000-0000-0000-000000004005") ?? UUID(),
                    displayName: "SSH 私钥（R4 Denylist 锁定）",
                    path: r4Path,
                    classification: engine.classify(
                        RuleObservation(
                            path: r4Path,
                            verifiedPath: r4Path,
                            fileType: .regularFile,
                            permission: .accessible,
                            coverage: .complete,
                            residency: .local,
                            regeneration: .notRegenerable,
                            ownership: .confirmedExclusive
                        )
                    ),
                    estimatedBytes: 4_096,
                    isExampleSample: true,
                    evidenceSummary: "命中 HardcodedDenylist 保护规则，强制锁定为 protected / R4。"
                )
            ]

            loadInjectedPreview(sampleEntries)
        } catch {
            loadState = .failed("离线规则分级样例初始化失败（已 fail-closed 中止）：\(error.localizedDescription)")
        }
    }

    /// 校验并载入只读分级预览条目；任何矛盾或损坏条目立即 fail-closed 拦截。
    func loadInjectedPreview(_ entries: [CleanRulePreviewEntry]) {
        riskFilter = nil
        selectedEntryID = nil
        if let reason = Self.validateFailClosed(entries) {
            loadState = .failed(reason)
            return
        }
        loadState = .verified(entries)
    }

    /// 清除当前规则预览，回到未加载空态。
    func clearPreview() {
        riskFilter = nil
        selectedEntryID = nil
        loadState = .unselected
    }

    var currentEntries: [CleanRulePreviewEntry] {
        guard case let .verified(entries) = loadState else { return [] }
        return entries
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

    /// 仅统计有效候选条目（`disposition == .candidate` 且排除 `R0`、`R4` 与 `.needsEvidence`）。
    var reviewableCandidateCount: Int {
        currentEntries.filter(Self.isReviewableCandidate).count
    }

    /// 有界累加可预览候选体积，绝不溢出崩溃，也不把未知或溢出显示为 0。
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

    private static func validateFailClosed(_ entries: [CleanRulePreviewEntry]) -> String? {
        var seenIDs = Set<UUID>()
        for entry in entries {
            if !seenIDs.insert(entry.id).inserted {
                return "检测到重复条目标识，已拒绝展示存在冲突的规则预览。"
            }
            if let bytes = entry.estimatedBytes, bytes < 0 {
                return "检测到非法负体积统计，已拒绝展示损坏的规则预览。"
            }
            if !entry.isExampleSample {
                return "主窗口规则预览仅允许展示离线示例条目，已拒绝未标记来源的条目。"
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

    private static func makeRuleEntry(
        id: String,
        path: String,
        category: String,
        risk: String,
        regenerable: Bool
    ) -> [String: Any] {
        [
            "id": id,
            "schemaVersion": 1,
            "packVersion": "1.0.0-clean-preview",
            "title_i18n": ["zh-Hans": "示例规则 \(id)", "en": "Sample rule \(id)"],
            "notes_i18n": ["zh-Hans": "仅用于只读风险分层预览", "en": "Read-only risk tier preview"],
            "category": category,
            "risk": risk,
            "regenerable": regenerable,
            "defaultSelected": false,
            "match": [
                "path": path,
                "scope": "children",
                "entryType": "directory"
            ]
        ]
    }
}

/// 主窗口 `.clean` 导航目标的纯只读宿主页：默认展示选定目录查重，并支持切换至 R0–R4 规则分级离线演示。
struct CleanReadOnlyHostPage: View {
    let localization: LocalizationController

    @State private var selectedSection: CleanHostSection
    @State private var rulePreviewViewModel: CleanRuleRiskPreviewViewModel
    @State private var devDiscoveryViewModel: DevDiscoveryReadOnlyPreviewViewModel
    @State private var transactionPreviewViewModel: TransactionPreviewDrillViewModel

    init(
        fdaChecker _: FDAChecker, // 保留原路由构造兼容；只读清理候选不请求全盘权限。
        localization: LocalizationController,
        initialSection: CleanHostSection = .selectedDirectoryDedupe,
        rulePreviewViewModel: CleanRuleRiskPreviewViewModel = CleanRuleRiskPreviewViewModel(),
        devDiscoveryViewModel: DevDiscoveryReadOnlyPreviewViewModel = DevDiscoveryReadOnlyPreviewViewModel(),
        transactionPreviewViewModel: TransactionPreviewDrillViewModel = TransactionPreviewDrillViewModel()
    ) {
        self.localization = localization
        self._selectedSection = State(initialValue: initialSection)
        self._rulePreviewViewModel = State(initialValue: rulePreviewViewModel)
        self._devDiscoveryViewModel = State(initialValue: devDiscoveryViewModel)
        self._transactionPreviewViewModel = State(initialValue: transactionPreviewViewModel)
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

                ScrollView(.horizontal) {
                    Picker(isEnglish ? "Mode" : "子视图", selection: $selectedSection) {
                        Text(isEnglish ? "Selected Folder Dedupe" : "选定目录查重").tag(CleanHostSection.selectedDirectoryDedupe)
                        Text(isEnglish ? "Rule Risk Tiers (Offline Sample)" : "规则风险分级（离线样例）").tag(CleanHostSection.ruleRiskPreview)
                        Text(isEnglish ? "Dev Builds & Git Guard (Sample)" : "开发构建与 Git 保护（样例）").tag(CleanHostSection.devDiscoveryPreview)
                        Text(isEnglish ? "Tx Preview & Tiered Confirm (Dry-Run)" : "事务预览与分层确认（干跑）").tag(CleanHostSection.transactionPreviewDrill)
                    }
                    .pickerStyle(.segmented)
                }

                switch selectedSection {
                case .selectedDirectoryDedupe:
                    VStack(alignment: .leading, spacing: 12) {
                        SelectedDirectoryDedupeView(isEnglish: isEnglish)
                        readOnlyFooter(text: localization.text("app.readonly.notice"))
                    }
                    .padding(16)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 12))

                case .ruleRiskPreview:
                    ruleRiskPreviewContent

                case .devDiscoveryPreview:
                    DevDiscoveryReadOnlyPreviewView(
                        localization: localization,
                        viewModel: devDiscoveryViewModel
                    )

                case .transactionPreviewDrill:
                    VStack(alignment: .leading, spacing: 12) {
                        TransactionPreviewDrillView(
                            isEnglish: isEnglish,
                            viewModel: transactionPreviewViewModel
                        )
                        readOnlyFooter(text: localization.text("app.readonly.notice"))
                    }
                }
            }
            .padding(24)
        }
    }

    var scopedAccessDisclosure: String {
        if isEnglish {
            return "Full Disk Access is not required. Duplicate checking is limited to the local folder you choose and allow. Confirm separately before reading file contents; anything that cannot be checked remains unknown. The three demos use sample data, not files on your Mac."
        }
        return "无需开启「完全磁盘访问权限」。查重仅限你选择并允许读取的本机目录，读取文件内容前需另行确认。无法检查的范围仍是未知。另三个模式仅使用演示数据，不读取本机文件。"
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
                Text(isEnglish ? "Developer caches and duplicate checks" : "开发缓存与重复文件检查")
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

    private var ruleRiskPreviewContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "lock.shield")
                    .foregroundStyle(.secondary)
                Text(
                    isEnglish
                        ? "Offline rule-tier demo only: uses synthetic paths, performs zero disk scans, and renders zero checkboxes or delete buttons."
                        : "仅离线规则分级演示：使用合成路径、零磁盘扫描、零勾选框、零删除按钮；R0/R4 与缺证据项绝不计入候选推荐。"
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                Spacer()
                Button(isEnglish ? "Load R0–R4 Sample" : "加载 R0–R4 规则样例") {
                    rulePreviewViewModel.loadSamplePreview()
                }
                .buttonStyle(.borderedProminent)

                if case .unselected = rulePreviewViewModel.loadState {
                    EmptyView()
                } else {
                    Button(isEnglish ? "Clear" : "清除") {
                        rulePreviewViewModel.clearPreview()
                    }
                    .buttonStyle(.bordered)
                }
            }
            .padding(12)
            .background(.quaternary.opacity(0.28), in: RoundedRectangle(cornerRadius: 10))

            switch rulePreviewViewModel.loadState {
            case .unselected:
                Text(
                    isEnglish
                        ? "Click \"Load R0–R4 Sample\" to inspect how RuleEngine and HardcodedDenylist classify synthetic targets across R0 through R4."
                        : "点击「加载 R0–R4 规则样例」查看真实 RuleEngine 与 HardcodedDenylist 对合成目标的 R0–R4 风险分层结果。"
                )
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.quaternary.opacity(0.2), in: RoundedRectangle(cornerRadius: 12))

            case let .failed(message):
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                    Text(message)
                        .font(.subheadline)
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.red.opacity(0.1), in: RoundedRectangle(cornerRadius: 12))

            case let .verified(entries):
                verifiedPreviewContent(totalCount: entries.count)
            }
        }
    }

    private func verifiedPreviewContent(totalCount: Int) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 16) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(isEnglish ? "Reviewable Candidates (R1/R3 Only)" : "可预览候选数（仅 R1/R3）")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text("\(rulePreviewViewModel.reviewableCandidateCount)")
                            .font(.title3.bold().monospacedDigit())
                    }

                    Divider().frame(height: 28)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(isEnglish ? "Candidate Bytes (Excludes R0/R4/NeedsEvidence)" : "候选体积（不含 R0/R4/缺证据）")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(formattedCandidateBytes)
                            .font(.title3.bold().monospacedDigit())
                    }

                    Spacer()

                    Text(isEnglish ? "Total sample entries: \(totalCount)" : "总样例条目：\(totalCount)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                HStack(spacing: 8) {
                    riskFilterButton(risk: nil, title: isEnglish ? "All" : "全部")
                    ForEach(RiskLevel.allCases, id: \.self) { level in
                        riskFilterButton(
                            risk: level,
                            title: "\(level.rawValue) (\(rulePreviewViewModel.count(for: level)))"
                        )
                    }
                }
            }
            .padding(12)
            .background(.quaternary.opacity(0.2), in: RoundedRectangle(cornerRadius: 10))

            ForEach(rulePreviewViewModel.filteredEntries) { entry in
                entryRow(entry)
            }
        }
    }

    private var formattedCandidateBytes: String {
        switch rulePreviewViewModel.reviewableBytesTotalState {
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
        let isSelected = rulePreviewViewModel.riskFilter == risk
        return Button(title) {
            rulePreviewViewModel.riskFilter = risk
        }
        .buttonStyle(.bordered)
        .tint(isSelected ? .accentColor : .secondary)
    }

    private func entryRow(_ entry: CleanRulePreviewEntry) -> some View {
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
}
