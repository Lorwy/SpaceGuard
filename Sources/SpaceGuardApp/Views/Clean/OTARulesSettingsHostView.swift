import CryptoKit
import Foundation
import Observation
import SpaceGuardCore
import SpaceGuardRules
import SwiftUI

/// 设置页策略规则与 OTA 热更真实状态 ViewModel（默认关闭自动检查，仅在用户配置 HTTPS 源与公钥并显式触发时访问网络或写入档案）。
@MainActor
@Observable
final class OTARulesSettingsViewModel {
    /// 宿主自动检查默认关闭，严禁后台静默联网。
    let isAutomaticCheckEnabled: Bool = false

    let archiveURL: URL
    let builtinPack: DeclarativeRulePack?
    private(set) var activeOTAVersion: String?
    private(set) var rollbackVersions: [String] = []
    private(set) var highestPublishedAt: Date?
    private(set) var archiveExistsOnDisk: Bool = false
    private(set) var isArchiveCorrupted: Bool = false
    private(set) var allRulesDefaultUnselected: Bool = true
    private(set) var isPerformingOperation: Bool = false
    private(set) var statusMessage: String?
    private(set) var lastErrorMessage: String?

    var endpointURLString: String = ""
    var publicKeyBase64: String = ""

    private let homeDirectory: String
    private let fetcherFactory: (@Sendable (OTAEndpointConfiguration) -> any OTAFetching)?

    init(
        archiveURL: URL = OTARulesSettingsViewModel.defaultArchiveURL(),
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path,
        fetcherFactory: (@Sendable (OTAEndpointConfiguration) -> any OTAFetching)? = nil
    ) {
        self.archiveURL = archiveURL
        self.homeDirectory = homeDirectory
        self.fetcherFactory = fetcherFactory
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

    var canRollback: Bool {
        activeOTAVersion != nil && !isPerformingOperation && !isArchiveCorrupted
    }

    /// 只读刷新本地规则包与 OTA 持久化档案状态（若档案不存在，绝不创建目录或空文件）。
    func refreshReadOnlyState() {
        allRulesDefaultUnselected = builtinRules.allSatisfy { !$0.defaultSelected }

        let store = OTASignedArchiveStore(archiveURL: archiveURL)
        do {
            switch try store.load() {
            case .notFound:
                archiveExistsOnDisk = false
                isArchiveCorrupted = false
                activeOTAVersion = nil
                rollbackVersions = []
                highestPublishedAt = nil
            case let .loaded(state):
                archiveExistsOnDisk = true
                isArchiveCorrupted = false
                activeOTAVersion = state.activeVersion
                rollbackVersions = state.rollbackStack.reversed()
                highestPublishedAt = state.highestPublishedAt
            }
        } catch {
            archiveExistsOnDisk = FileManager.default.fileExists(atPath: archiveURL.path)
            isArchiveCorrupted = true
            activeOTAVersion = nil
            rollbackVersions = []
            highestPublishedAt = nil
            lastErrorMessage = "读取本机 OTA 持久化档案失败（已 fail-closed 锁定）：\(error.localizedDescription)"
        }
    }

    /// 解析用户配置的 HTTPS 清单端点与 32 字节 Base64 Ed25519 公钥。
    func validateInputs() throws -> (OTAEndpointConfiguration, Curve25519.Signing.PublicKey) {
        let trimmedURL = endpointURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmedURL),
              url.scheme?.lowercased() == "https" else {
            throw SpaceGuardError.invalidRulePack(reason: "请输入合法的 HTTPS 更新源 URL（仅允许 https://）")
        }
        let endpointConfig = try OTAEndpointConfiguration(baseURL: url)

        let trimmedKey = publicKeyBase64.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let keyData = Data(base64Encoded: trimmedKey), keyData.count == 32 else {
            throw SpaceGuardError.invalidRulePack(reason: "请输入有效的 32 字节 Base64 Ed25519 公钥")
        }
        let publicKey = try Curve25519.Signing.PublicKey(rawRepresentation: keyData)
        return (endpointConfig, publicKey)
    }

    /// 手动触发一次真实 OTA 检查、Ed25519 验签与冲突检查。
    func checkAndApplyUpdate() async {
        guard !isPerformingOperation else { return }
        lastErrorMessage = nil
        statusMessage = nil

        guard let builtinPack else {
            lastErrorMessage = "出厂内置规则基线不可用，已中止 OTA 更新。"
            return
        }

        let config: OTAEndpointConfiguration
        let publicKey: Curve25519.Signing.PublicKey
        do {
            (config, publicKey) = try validateInputs()
        } catch {
            lastErrorMessage = error.localizedDescription
            return
        }

        isPerformingOperation = true
        defer { isPerformingOperation = false }

        do {
            let fetcher: any OTAFetching = fetcherFactory?(config) ?? HTTPSOTAFetcher(configuration: config)
            let manager = try OTAManagerActor(
                archiveURL: archiveURL,
                homeDirectory: homeDirectory,
                publicKey: publicKey,
                builtinPack: builtinPack,
                localPack: nil,
                fetcher: fetcher
            )
            let appliedPack = try await manager.applyUpdate()
            refreshReadOnlyState()
            statusMessage = "已完成 Ed25519 验签与冲突校验，当前已激活版本：\(appliedPack.packVersion)。"
        } catch {
            refreshReadOnlyState()
            lastErrorMessage = "OTA 更新检查或验签失败（原有基线保持不变）：\(error.localizedDescription)"
        }
    }

    /// 回滚至上一已验签 OTA 版本或内置基线。
    func rollbackToPrevious() async {
        guard !isPerformingOperation else { return }
        lastErrorMessage = nil
        statusMessage = nil

        guard let builtinPack else {
            lastErrorMessage = "出厂内置规则基线不可用，无法执行回滚。"
            return
        }
        guard activeOTAVersion != nil else {
            lastErrorMessage = "当前已处于内置基线状态，无可回滚的 OTA 版本。"
            return
        }

        let config: OTAEndpointConfiguration
        let publicKey: Curve25519.Signing.PublicKey
        do {
            (config, publicKey) = try validateInputs()
        } catch {
            lastErrorMessage = error.localizedDescription
            return
        }

        isPerformingOperation = true
        defer { isPerformingOperation = false }

        do {
            let fetcher: any OTAFetching = fetcherFactory?(config) ?? HTTPSOTAFetcher(configuration: config)
            let manager = try OTAManagerActor(
                archiveURL: archiveURL,
                homeDirectory: homeDirectory,
                publicKey: publicKey,
                builtinPack: builtinPack,
                localPack: nil,
                fetcher: fetcher
            )
            let rolledBackVersion = try await manager.rollbackToPrevious()
            refreshReadOnlyState()
            let target = rolledBackVersion ?? "内置基线 (\(builtinVersion))"
            statusMessage = "已安全回滚至 \(target)。"
        } catch {
            refreshReadOnlyState()
            lastErrorMessage = "OTA 回滚失败：\(error.localizedDescription)"
        }
    }
}

/// 设置页策略规则与 OTA 热更宿主页（全真实路径）。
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
                remoteSourceCard
                builtinRulesSection

                if let error = viewModel.lastErrorMessage {
                    outcomeBanner(message: error, isError: true)
                } else if let status = viewModel.statusMessage {
                    outcomeBanner(message: status, isError: false)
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
                    ? "Automatic background checks are OFF by default. Updates only fetch over HTTPS when you configure an endpoint + Ed25519 public key and trigger a manual check."
                    : "默认关闭后台自动检查。仅在配置 HTTPS 更新源与 Ed25519 公钥并手动触发时，才拉取并验签规则包。"
            )
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 8))
    }

    private var statusSummaryCard: some View {
        GroupBox(isEnglish ? "Local Rule Stack & OTA Archive" : "本地规则栈与 OTA 持久化档案") {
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
                    Text(isEnglish ? "Active OTA Version:" : "当前生效 OTA 版本：")
                        .foregroundStyle(.secondary)
                    Text(viewModel.activeOTAVersion ?? (isEnglish ? "None (Built-in baseline)" : "未启用（仅内置基线）"))
                        .font(.body.monospaced())
                        .foregroundStyle(viewModel.activeOTAVersion == nil ? .secondary : .primary)
                    Spacer()
                    Text(
                        isEnglish
                            ? "Built-in rules: \(viewModel.builtinRules.count) · defaultSelected: \(viewModel.allRulesDefaultUnselected ? "false" : "mixed")"
                            : "内置规则数：\(viewModel.builtinRules.count) · 默认未勾选：\(viewModel.allRulesDefaultUnselected ? "是" : "异常")"
                    )
                    .font(.caption.monospaced())
                    .foregroundStyle(viewModel.allRulesDefaultUnselected ? .green : .red)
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

    private var remoteSourceCard: some View {
        GroupBox(isEnglish ? "Manual Signed OTA Check" : "手动签名规则热更") {
            VStack(alignment: .leading, spacing: 10) {
                TextField(
                    isEnglish ? "HTTPS Base URL (e.g. https://rules.example.org/ota)" : "HTTPS 更新源地址（例如 https://...）",
                    text: $viewModel.endpointURLString
                )
                .textFieldStyle(.roundedBorder)

                TextField(
                    isEnglish ? "Ed25519 Public Key (32-byte Base64)" : "Ed25519 公钥（32 字节 Base64）",
                    text: $viewModel.publicKeyBase64
                )
                .textFieldStyle(.roundedBorder)

                HStack(spacing: 10) {
                    Button(isEnglish ? "Check & Apply Update" : "检查并验签更新") {
                        Task { await viewModel.checkAndApplyUpdate() }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(viewModel.isPerformingOperation)

                    Button(isEnglish ? "Rollback" : "回滚至上一版本") {
                        Task { await viewModel.rollbackToPrevious() }
                    }
                    .buttonStyle(.bordered)
                    .disabled(!viewModel.canRollback)

                    Button(isEnglish ? "Refresh Local Status" : "刷新本地状态") {
                        viewModel.refreshReadOnlyState()
                    }
                    .buttonStyle(.bordered)
                    .disabled(viewModel.isPerformingOperation)

                    if viewModel.isPerformingOperation {
                        ProgressView().controlSize(.small)
                    }
                }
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
