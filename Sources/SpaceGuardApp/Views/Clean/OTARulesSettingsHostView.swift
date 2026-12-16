import Foundation
import Observation
import SpaceGuardCore
import SpaceGuardRules
import SwiftUI

/// 设置页策略规则与 OTA 本地档案只读状态 ViewModel（在完成受信源与清理消费者闭环前，严格只读且绝不联网或写盘）。
@MainActor
@Observable
final class OTARulesSettingsViewModel {
    /// 宿主自动检查默认关闭，严禁后台静默联网。
    let isAutomaticCheckEnabled: Bool = false

    let archiveURL: URL
    let builtinPack: DeclarativeRulePack?
    /// 仅表示磁盘持久化档案中记录的 OTA 版本（只读探测结果，尚未接入清理预览消费者）。
    private(set) var archivedOTAVersion: String?
    private(set) var rollbackVersions: [String] = []
    private(set) var highestPublishedAt: Date?
    private(set) var archiveExistsOnDisk: Bool = false
    private(set) var isArchiveCorrupted: Bool = false
    private(set) var allRulesDefaultUnselected: Bool = true
    private(set) var lastErrorMessage: String?

    init(archiveURL: URL = OTARulesSettingsViewModel.defaultArchiveURL()) {
        self.archiveURL = archiveURL
        self.builtinPack = try? BuiltInRulePack.load()
        refreshReadOnlyState()
    }

    static func defaultArchiveURL() -> URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return support
            .appendingPathComponent("SpaceGuard", isDirectory: true)
            .appendingPathComponent("Rules", isDirectory: true)
            .appendingPathComponent("ota-archive.json", isDirectory: false)
    }

    var builtinRules: [CleanupRuleDefinition] {
        builtinPack?.rules ?? []
    }

    var builtinVersion: String {
        builtinPack?.packVersion ?? BuiltInRulePack.version
    }

    /// 只读刷新本地规则包与 OTA 持久化档案状态（若档案不存在，绝不创建目录或空文件）。
    func refreshReadOnlyState() {
        lastErrorMessage = nil
        allRulesDefaultUnselected = builtinRules.allSatisfy { !$0.defaultSelected }

        let store = OTASignedArchiveStore(archiveURL: archiveURL)
        do {
            switch try store.load() {
            case .notFound:
                archiveExistsOnDisk = false
                isArchiveCorrupted = false
                archivedOTAVersion = nil
                rollbackVersions = []
                highestPublishedAt = nil
            case let .loaded(state):
                archiveExistsOnDisk = true
                isArchiveCorrupted = false
                archivedOTAVersion = state.activeVersion
                rollbackVersions = state.rollbackStack.reversed()
                highestPublishedAt = state.highestPublishedAt
            }
        } catch {
            archiveExistsOnDisk = FileManager.default.fileExists(atPath: archiveURL.path)
            isArchiveCorrupted = true
            archivedOTAVersion = nil
            rollbackVersions = []
            highestPublishedAt = nil
            lastErrorMessage = "读取本机 OTA 持久化档案失败（已 fail-closed 锁定）：\(error.localizedDescription)"
        }
    }
}

/// 设置页策略规则与 OTA 状态宿主页（严格只读：清理预览当前仅使用内置规则基线，不开放写盘/应用/回滚操作）。
struct OTARulesSettingsHostView: View {
    let localization: LocalizationController
    @Bindable var viewModel: OTARulesSettingsViewModel

    private var isEnglish: Bool {
        localization.effectiveLocaleIdentifier.hasPrefix("en")
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                policyBoundaryBanner
                statusSummaryCard
                builtinRulesSection

                if let error = viewModel.lastErrorMessage {
                    outcomeBanner(message: error, isError: true)
                }
            }
        }
    }

    private var policyBoundaryBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "signature")
                .foregroundStyle(.secondary)
            Text(
                isEnglish
                    ? "Read-only status view. Cleanup previews currently use only the built-in rule baseline; OTA check, apply, and rollback remain disabled until trusted source and consumer wiring are complete."
                    : "当前为严格只读状态页：清理预览仅使用出厂内置规则基线；OTA 检查、应用与回滚在完成受信源与消费者闭环前保持停用，绝不自动联网或写入磁盘档案。"
            )
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 8))
    }

    private var statusSummaryCard: some View {
        GroupBox(isEnglish ? "Local Rule Stack & OTA Archive (Read-Only)" : "本地规则栈与 OTA 持久化档案（只读）") {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(isEnglish ? "Built-in Baseline:" : "内置基线版本：")
                        .foregroundStyle(.secondary)
                    Text(viewModel.builtinVersion)
                        .font(.body.monospaced())
                    Spacer()
                    Text(isEnglish ? "Auto Check:" : "自动检查：")
                        .foregroundStyle(.secondary)
                    Text(isEnglish ? "Off (Default)" : "关闭（默认）")
                        .font(.caption.weight(.semibold))
                }

                HStack {
                    Text(isEnglish ? "Active Consumer Source:" : "清理预览生效源：")
                        .foregroundStyle(.secondary)
                    Text(isEnglish ? "Built-in baseline only" : "仅内置基线")
                        .font(.body.monospaced())
                    Spacer()
                    Text(
                        isEnglish
                            ? "Built-in rules: \(viewModel.builtinRules.count) · defaultSelected: \(viewModel.allRulesDefaultUnselected ? "false" : "mixed")"
                            : "内置规则数：\(viewModel.builtinRules.count) · 默认未勾选：\(viewModel.allRulesDefaultUnselected ? "是" : "异常")"
                    )
                    .font(.caption.monospaced())
                    .foregroundStyle(viewModel.allRulesDefaultUnselected ? .green : .red)
                }

                HStack {
                    Text(isEnglish ? "Disk OTA Archive:" : "磁盘 OTA 档案版本：")
                        .foregroundStyle(.secondary)
                    Text(
                        viewModel.archivedOTAVersion
                        ?? (isEnglish ? "None (Not wired to cleanup)" : "无（仅只读探测，未接入清理）")
                    )
                    .font(.body.monospaced())
                    .foregroundStyle(.secondary)
                    Spacer()
                    Button(isEnglish ? "Refresh Local Status" : "刷新本地状态") {
                        viewModel.refreshReadOnlyState()
                    }
                    .buttonStyle(.bordered)
                }

                Text(
                    (isEnglish ? "Archive path: " : "本机档案路径：")
                    + viewModel.archiveURL.path
                    + (viewModel.archiveExistsOnDisk ? "" : (isEnglish ? " (not created yet)" : "（尚未生成）"))
                )
                .font(.caption2.monospaced())
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
            }
            .padding(6)
        }
    }

    private var builtinRulesSection: some View {
        GroupBox(isEnglish ? "Active Built-in Rules (Read-Only)" : "已加载出厂内置规则（只读）") {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(viewModel.builtinRules, id: \.id) { rule in
                    HStack(alignment: .center, spacing: 8) {
                        Text(rule.risk.rawValue)
                            .font(.caption2.bold().monospaced())
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(.quaternary.opacity(0.5), in: Capsule())
                        Text(rule.match.path)
                            .font(.caption.monospaced())
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                        Text(rule.id)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .padding(6)
        }
    }

    private func outcomeBanner(message: String, isError: Bool) -> some View {
        HStack(spacing: 8) {
            Image(systemName: isError ? "xmark.shield.fill" : "checkmark.shield.fill")
                .foregroundStyle(isError ? .orange : .green)
            Text(message)
                .font(.caption)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background((isError ? Color.orange : Color.green).opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
    }
}
