import Foundation
import Observation
import SpaceGuardCore
import SpaceGuardRules
import SpaceGuardStorage
import SwiftUI

/// AI/Dev 专项工程发现与脏 Git Worktree 保护只读预览加载状态。
enum DevDiscoveryPreviewLoadState: Sendable, Equatable {
    case unselected
    case verified(DevDiscoveryReport)
    case failed(String)
}

/// 纯内存 AI/Dev 工程发现与脏 Git Worktree 保护只读预览 ViewModel（零磁盘扫描、零 `git`/进程调用、零删除）。
@MainActor
@Observable
final class DevDiscoveryReadOnlyPreviewViewModel {
    static let syntheticHomeDirectory = "/Synthetic/Users/preview"
    static let fixedObservedDate = Date(timeIntervalSince1970: 1_765_000_000)

    private(set) var loadState: DevDiscoveryPreviewLoadState = .unselected
    var dispositionFilter: DevCandidateDisposition?

    init() {}

    /// 在纯内存中调用真实 `DevDiscovery` 分析合成 Rust 指纹与脏 Git Worktree 样例。
    func loadSamplePreview() {
        dispositionFilter = nil

        let now = Self.fixedObservedDate
        let staleDate = now.addingTimeInterval(-20 * 86_400)
        let scopeRoot = "\(Self.syntheticHomeDirectory)/Projects"

        let rustStaleRoot = "\(scopeRoot)/rust-stale"
        let rustActiveRoot = "\(scopeRoot)/rust-active"
        let dirtyWorktreeRoot = "\(scopeRoot)/wt-dirty"

        let anchor = Self.observedEntry(scopeRoot, id: 1, modifiedAt: staleDate, observedAt: now)
        let entries: [DevObservedEntry] = [
            anchor,
            // 1. 陈旧 Rust 指纹（20 天未使用 + 构建未活跃 -> .reviewOnly / R2）
            Self.observedEntry(rustStaleRoot, id: 10, modifiedAt: staleDate, observedAt: now),
            Self.observedEntry("\(rustStaleRoot)/Cargo.toml", id: 11, type: .regularFile, modifiedAt: staleDate, observedAt: now),
            Self.observedEntry("\(rustStaleRoot)/target", id: 12, allocated: 25_000_000, modifiedAt: staleDate, observedAt: now),
            Self.observedEntry("\(rustStaleRoot)/target/debug", id: 13, modifiedAt: staleDate, observedAt: now),
            Self.observedEntry("\(rustStaleRoot)/target/debug/.fingerprint", id: 14, modifiedAt: staleDate, observedAt: now),
            Self.observedEntry("\(rustStaleRoot)/target/debug/.fingerprint/pkg-stale", id: 15, sharing: .mayShare, modifiedAt: staleDate, observedAt: now),

            // 2. 活跃构建中的 Rust 工程（buildActivity == .active -> .keep）
            Self.observedEntry(rustActiveRoot, id: 20, modifiedAt: staleDate, observedAt: now),
            Self.observedEntry("\(rustActiveRoot)/Cargo.toml", id: 21, type: .regularFile, modifiedAt: staleDate, observedAt: now),
            Self.observedEntry("\(rustActiveRoot)/target", id: 22, allocated: 18_000_000, modifiedAt: staleDate, observedAt: now),
            Self.observedEntry("\(rustActiveRoot)/target/debug", id: 23, modifiedAt: staleDate, observedAt: now),
            Self.observedEntry("\(rustActiveRoot)/target/debug/.fingerprint", id: 24, modifiedAt: staleDate, observedAt: now),
            Self.observedEntry("\(rustActiveRoot)/target/debug/.fingerprint/pkg-active", id: 25, sharing: .mayShare, modifiedAt: staleDate, observedAt: now),

            // 3. 脏且有未推送提交的 linked Git Worktree（.git 普通文件指针 -> .keep 保护）
            Self.observedEntry(dirtyWorktreeRoot, id: 30, modifiedAt: staleDate, observedAt: now),
            Self.observedEntry("\(dirtyWorktreeRoot)/.git", id: 31, type: .regularFile, modifiedAt: staleDate, observedAt: now)
        ]

        let snapshot = DevScanSnapshot(
            rootPath: scopeRoot,
            rootIdentity: anchor.node.identity,
            completedAt: now,
            coverage: .complete,
            entries: entries
        )

        let runtimeEvidence: [DevRuntimeEvidence] = [
            DevRuntimeEvidence(
                projectPath: rustStaleRoot,
                projectIdentity: FileIdentity(volumeID: 7, fileID: 10),
                observedAt: now,
                buildActivity: .inactive,
                gitRegistration: .noRepository,
                cleanliness: .clean,
                commitRetention: .retained
            ),
            DevRuntimeEvidence(
                projectPath: rustActiveRoot,
                projectIdentity: FileIdentity(volumeID: 7, fileID: 20),
                observedAt: now,
                buildActivity: .active,
                gitRegistration: .noRepository,
                cleanliness: .clean,
                commitRetention: .retained
            ),
            DevRuntimeEvidence(
                projectPath: dirtyWorktreeRoot,
                projectIdentity: FileIdentity(volumeID: 7, fileID: 30),
                observedAt: now,
                buildActivity: .inactive,
                gitRegistration: .linkedWorktree,
                cleanliness: .dirty,
                commitRetention: .unpushed
            )
        ]

        do {
            let engine = try DevDiscovery(homeDirectory: Self.syntheticHomeDirectory)
            let report = try engine.discover(snapshot, runtime: runtimeEvidence, now: now)
            loadInjectedReport(report)
        } catch {
            loadState = .failed("AI/Dev 工程发现样例初始化失败（已 fail-closed 中止）：\(error.localizedDescription)")
        }
    }

    /// 对注入报告执行 fail-closed 一致性核验。
    func loadInjectedReport(_ report: DevDiscoveryReport) {
        dispositionFilter = nil
        if let reason = Self.validateFailClosed(report) {
            loadState = .failed(reason)
            return
        }
        loadState = .verified(report)
    }

    /// 清除预览状态。
    func clearPreview() {
        dispositionFilter = nil
        loadState = .unselected
    }

    var currentReport: DevDiscoveryReport? {
        guard case let .verified(report) = loadState else { return nil }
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

    /// 仅统计 `.reviewOnly` 候选条数；`.keep` / `.needsEvidence` / `.protected` 永不计入推荐。
    var reviewOnlyCount: Int {
        count(for: .reviewOnly)
    }

    /// 不变量校验：所有候选整树与快照可释放空间均为未知（`nil`）。
    var allReclaimableUnknown: Bool {
        guard let report = currentReport else { return true }
        return report.candidates.allSatisfy { $0.size.estimatedReclaimableBytes == nil }
    }

    private static func validateFailClosed(_ report: DevDiscoveryReport) -> String? {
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

    private static func observedEntry(
        _ path: String,
        id: UInt64,
        type: FileEntryType = .directory,
        sharing: DevBlockSharing = .unknown,
        allocated: Int64 = 4_096,
        modifiedAt: Date,
        observedAt: Date
    ) -> DevObservedEntry {
        DevObservedEntry(
            node: FileNode(
                name: String(path.split(separator: "/").last ?? ""),
                path: path,
                identity: FileIdentity(volumeID: 7, fileID: id),
                fileType: type,
                size: SizeMetrics(
                    logicalBytes: allocated,
                    allocatedBytes: allocated,
                    estimatedReclaimableBytes: allocated
                ),
                timestamps: TimestampSet(
                    modifiedAt: modifiedAt,
                    accessedAt: modifiedAt,
                    firstSeenAt: observedAt
                ),
                lastSeenAt: observedAt,
                permissionState: .accessible
            ),
            verifiedPath: path,
            residency: .local,
            blockSharing: sharing
        )
    }
}

/// 主窗口 `.clean` 第 3 子页签：AI/Dev 专项工程发现与脏 Git Worktree 保护纯只读预览视图。
struct DevDiscoveryReadOnlyPreviewView: View {
    let localization: LocalizationController
    @Bindable var viewModel: DevDiscoveryReadOnlyPreviewViewModel

    private var isEnglish: Bool {
        localization.effectiveLocaleIdentifier.hasPrefix("en")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "hammer.fill")
                    .foregroundStyle(.secondary)
                Text(
                    isEnglish
                        ? "Offline AI/Dev sample only: uses synthetic paths, runs zero disk scans or git/process checks, and never estimates whole-tree reclaimable bytes."
                        : "仅离线 AI/Dev 样例：使用合成路径、零磁盘扫描、零 git/进程调用，绝不把单条目字节估算为整树可释放空间。"
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                Spacer()
                Button(isEnglish ? "Load AI/Dev Sample" : "加载 AI/Dev 离线样例") {
                    viewModel.loadSamplePreview()
                }
                .buttonStyle(.borderedProminent)

                if case .unselected = viewModel.loadState {
                    EmptyView()
                } else {
                    Button(isEnglish ? "Clear" : "清除") {
                        viewModel.clearPreview()
                    }
                    .buttonStyle(.bordered)
                }
            }
            .padding(12)
            .background(.quaternary.opacity(0.28), in: RoundedRectangle(cornerRadius: 10))

            switch viewModel.loadState {
            case .unselected:
                Text(
                    isEnglish
                        ? "Click \"Load AI/Dev Sample\" to inspect how DevDiscovery separates stale Rust fingerprints from active builds and dirty/unpushed Git worktrees."
                        : "点击「加载 AI/Dev 离线样例」查看真实 DevDiscovery 引擎如何区分陈旧 Rust 指纹、活跃构建与脏/未推送 Git Worktree。"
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

            case let .verified(report):
                verifiedReportView(report)
            }
        }
    }

    private func verifiedReportView(_ report: DevDiscoveryReport) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 16) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(isEnglish ? "Synthetic Projects" : "合成工程数")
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
                        Text("\(viewModel.reviewOnlyCount)")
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
                    ForEach(filterOptions) { option in
                        filterButton(disposition: option.disposition, title: option.title)
                    }
                }

                if let skippedNotice = skippedEntriesNotice(for: report) {
                    Text(verbatim: skippedNotice)
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }
            .padding(12)
            .background(.quaternary.opacity(0.2), in: RoundedRectangle(cornerRadius: 10))

            if viewModel.filteredCandidates.isEmpty {
                Text(verbatim: emptyFilterNotice)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .padding(16)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.quaternary.opacity(0.15), in: RoundedRectangle(cornerRadius: 10))
            } else {
                ForEach(Array(viewModel.filteredCandidates.enumerated()), id: \.offset) { _, candidate in
                    candidateCard(candidate)
                }
            }
        }
    }

    /// 候选处置筛选按钮项（内部可测投影，与界面渲染单一来源）。
    struct FilterOption: Identifiable, Equatable {
        let disposition: DevCandidateDisposition?
        let title: String

        var id: String { disposition?.rawValue ?? "all" }
    }

    /// 按固定顺序输出全部五项筛选按钮与精确计数，明确区分 `.keep` 与 `.protected`。
    var filterOptions: [FilterOption] {
        let total = viewModel.currentReport?.candidates.count ?? 0
        return [
            FilterOption(disposition: nil, title: isEnglish ? "All (\(total))" : "全部 (\(total))"),
            FilterOption(
                disposition: .reviewOnly,
                title: (isEnglish ? "Review Only" : "仅预览") + " (\(viewModel.count(for: .reviewOnly)))"
            ),
            FilterOption(
                disposition: .keep,
                title: (isEnglish ? "Keep" : "保留") + " (\(viewModel.count(for: .keep)))"
            ),
            FilterOption(
                disposition: .protected,
                title: (isEnglish ? "Protected" : "强制保护") + " (\(viewModel.count(for: .protected)))"
            ),
            FilterOption(
                disposition: .needsEvidence,
                title: (isEnglish ? "Needs Evidence" : "缺证据") + " (\(viewModel.count(for: .needsEvidence)))"
            )
        ]
    }

    /// 仅当报告存在跳过条目（`> 0`）时输出披露提示。
    func skippedEntriesNotice(for report: DevDiscoveryReport) -> String? {
        guard report.skippedEntries > 0 else { return nil }
        return isEnglish
            ? "Skipped \(report.skippedEntries) unverified or incomplete entries."
            : "已跳过 \(report.skippedEntries) 条未核验或不完整条目。"
    }

    /// 当前筛选无匹配项时的空态提示。
    var emptyFilterNotice: String {
        isEnglish ? "No candidates match the selected filter." : "当前筛选条件下无匹配候选项。"
    }

    private func filterButton(disposition: DevCandidateDisposition?, title: String) -> some View {
        let isSelected = viewModel.dispositionFilter == disposition
        return Button(title) {
            viewModel.dispositionFilter = disposition
        }
        .buttonStyle(.bordered)
        .tint(isSelected ? .accentColor : .secondary)
    }

    private func candidateCard(_ candidate: DevCandidate) -> some View {
        let color = dispositionColor(candidate.disposition)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(localizedDisposition(candidate.disposition))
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
                Text(candidate.reasons.map(localizedReason).joined(separator: " · "))
                    .font(.caption)
                    .foregroundStyle(.primary)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
    }

    private func dispositionColor(_ disposition: DevCandidateDisposition) -> Color {
        switch disposition {
        case .reviewOnly: return .blue
        case .keep: return .orange
        case .needsEvidence: return .secondary
        case .protected: return .red
        }
    }

    private func localizedDisposition(_ disposition: DevCandidateDisposition) -> String {
        switch disposition {
        case .reviewOnly: return isEnglish ? "Review Only" : "仅预览"
        case .keep: return isEnglish ? "Keep" : "保留"
        case .needsEvidence: return isEnglish ? "Needs Evidence" : "需补充证据"
        case .protected: return isEnglish ? "Protected" : "强制保护"
        }
    }

    private func localizedReason(_ reason: DevCandidateReason) -> String {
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
