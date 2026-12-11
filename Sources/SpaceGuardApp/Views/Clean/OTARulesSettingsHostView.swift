import CryptoKit
import Foundation
import Observation
import SpaceGuardCore
import SpaceGuardRules
import SwiftUI

/// 设置页 OTA 规则包纯内存离线演练场景。
enum OTARulesDrillScenario: String, CaseIterable, Identifiable, Sendable {
    /// 合法 Ed25519 签名与 SHA-256 一致的演练更新（`1.1.0-drill`）
    case validSignedUpdate
    /// 篡改 Ed25519 签名字节的异常包（应被 `OTASignatureVerifier` 拒收）
    case tamperedSignature
    /// 规则指向 `~/.ssh/id_ed25519` 的冲突包（应被 `OTAConflictValidator` 整包拒收）
    case denylistConflict
    /// 清单已过期的包（应被 `OTASignatureVerifier` 拒收）
    case expiredManifest

    var id: String { rawValue }

    func title(isEnglish: Bool) -> String {
        switch self {
        case .validSignedUpdate:
            return isEnglish ? "Apply Valid Signed Update (1.1.0)" : "模拟合法签名热更 (1.1.0)"
        case .tamperedSignature:
            return isEnglish ? "Test Tampered Signature" : "模拟篡改签名拦截"
        case .denylistConflict:
            return isEnglish ? "Test Denylist Conflict (~/.ssh)" : "模拟 Denylist 冲突拦截"
        case .expiredManifest:
            return isEnglish ? "Test Expired Manifest" : "模拟过期清单拦截"
        }
    }
}

/// 单次 OTA 离线演练操作审计条目。
struct OTARulesDrillLogEntry: Identifiable, Sendable, Equatable {
    let id: UUID
    let title: String
    let succeeded: Bool
    let detail: String
}

/// 设置页 OTA 签名规则包纯内存离线演练 ViewModel（零网络、零磁盘写入、默认关闭自动检查）。
@MainActor
@Observable
final class OTARulesOfflineDrillViewModel {
    static let syntheticHomeDirectory = "/Synthetic/Users/preview"
    static let fixedDrillClockDate = Date(timeIntervalSince1970: 1_765_000_000)

    /// 宿主自动检查默认关闭，严禁后台静默联网。
    let isAutomaticCheckEnabled: Bool = false
    let builtinVersion: String = "1.0.0-builtin"

    private(set) var activeOTAVersion: String?
    private(set) var highestPublishedAt: Date?
    private(set) var activeRuleCount: Int = 0
    private(set) var allRulesDefaultUnselected: Bool = true
    private(set) var lastOutcomeMessage: String?
    private(set) var lastOutcomeWasError: Bool = false
    private(set) var drillLogs: [OTARulesDrillLogEntry] = []

    var canRollback: Bool {
        activeOTAPack != nil
    }

    @ObservationIgnored private let privateKey = Curve25519.Signing.PrivateKey()
    @ObservationIgnored private let verifier: OTASignatureVerifier
    @ObservationIgnored private let validator: OTAConflictValidator
    @ObservationIgnored private let builtinPack: DeclarativeRulePack?
    @ObservationIgnored private var activeOTAPack: DeclarativeRulePack?
    @ObservationIgnored private var rollbackStack: [DeclarativeRulePack] = []
    @ObservationIgnored private var activeEngine: RuleEngine?

    init() {
        let publicKey = privateKey.publicKey
        let fixedDate = Self.fixedDrillClockDate
        self.verifier = OTASignatureVerifier(publicKey: publicKey, clock: { fixedDate })
        self.validator = OTAConflictValidator(homeDirectory: Self.syntheticHomeDirectory)

        do {
            let builtinData = try Self.makeRulesData(
                version: "1.0.0-builtin",
                entries: [
                    Self.makeRuleEntry(
                        id: "builtin.preview.cache",
                        packVersion: "1.0.0-builtin",
                        path: "~/Library/Caches/com.example.builtin"
                    )
                ]
            )
            let parsedBuiltin = try RulePackParser.parse(builtinData, source: .builtIn)
            let engine = try validator.validateAndBuildEngine(
                builtinPack: parsedBuiltin,
                localPack: nil,
                otaPack: nil
            )
            self.builtinPack = parsedBuiltin
            self.activeEngine = engine
            self.activeRuleCount = parsedBuiltin.rules.count
            self.allRulesDefaultUnselected = parsedBuiltin.rules.allSatisfy { !$0.defaultSelected }
        } catch {
            self.builtinPack = nil
            self.activeEngine = nil
            self.activeRuleCount = 0
            self.lastOutcomeWasError = true
            self.lastOutcomeMessage = "内置演练基线初始化失败：\(error.localizedDescription)"
        }
    }

    /// 执行指定的纯内存 OTA 验签与冲突拦截演练场景。
    func runScenario(_ scenario: OTARulesDrillScenario) {
        guard let builtinPack else {
            recordFailure(title: scenario.title(isEnglish: false), message: "内置规则基线不可用，已 fail-closed 中止演练。")
            return
        }

        do {
            let payload = try buildPayload(for: scenario)
            let bundle = try verifier.verify(payload: payload)

            if let watermark = highestPublishedAt, bundle.manifest.publishedAt <= watermark {
                throw SpaceGuardError.invalidRulePack(reason: "拒绝重复应用或倒退至历史版本 \(bundle.pack.packVersion)")
            }

            let candidateEngine = try validator.validateAndBuildEngine(
                builtinPack: builtinPack,
                localPack: nil,
                otaPack: bundle.pack
            )

            if let previous = activeOTAPack {
                rollbackStack.append(previous)
            }
            activeOTAPack = bundle.pack
            activeOTAVersion = bundle.pack.packVersion
            highestPublishedAt = bundle.manifest.publishedAt
            activeEngine = candidateEngine
            refreshActiveMetrics(builtinPack: builtinPack)

            recordSuccess(
                title: scenario.title(isEnglish: false),
                message: "Ed25519 验签与 Denylist 冲突扫描通过，已免重启切换至 \(bundle.pack.packVersion)（all defaultSelected = false）。"
            )
        } catch {
            // 任何失败必须完整保留既有生效版本、规则引擎与水位线。
            recordFailure(
                title: scenario.title(isEnglish: false),
                message: "已 fail-closed 拒收（原配置未变更）：\(error.localizedDescription)"
            )
        }
    }

    /// 一键回滚至上一有效 OTA 版本或内置基线。
    func rollbackToPrevious() {
        guard let builtinPack else {
            recordFailure(title: "回滚", message: "内置规则基线不可用。")
            return
        }
        guard let currentVersion = activeOTAVersion else {
            recordFailure(title: "回滚", message: "当前已处于内置基线状态，无可回滚的 OTA 版本。")
            return
        }

        let targetPack = rollbackStack.popLast()
        do {
            let restoredEngine = try validator.validateAndBuildEngine(
                builtinPack: builtinPack,
                localPack: nil,
                otaPack: targetPack
            )
            activeOTAPack = targetPack
            activeOTAVersion = targetPack?.packVersion
            activeEngine = restoredEngine
            refreshActiveMetrics(builtinPack: builtinPack)

            let targetLabel = targetPack?.packVersion ?? "内置基线 (\(builtinVersion))"
            recordSuccess(
                title: "一键回滚",
                message: "已从 \(currentVersion) 安全回滚至 \(targetLabel)。"
            )
        } catch {
            recordFailure(title: "一键回滚", message: "回滚校验失败：\(error.localizedDescription)")
        }
    }

    /// 重置纯内存演练状态至初始内置基线。
    func resetDrill() {
        guard let builtinPack else { return }
        if let engine = try? validator.validateAndBuildEngine(
            builtinPack: builtinPack,
            localPack: nil,
            otaPack: nil
        ) {
            activeEngine = engine
        }
        activeOTAPack = nil
        activeOTAVersion = nil
        rollbackStack.removeAll()
        highestPublishedAt = nil
        refreshActiveMetrics(builtinPack: builtinPack)
        lastOutcomeWasError = false
        lastOutcomeMessage = "已重置为纯内存内置基线（\(builtinVersion)）。"
        drillLogs.removeAll()
    }

    private func refreshActiveMetrics(builtinPack: DeclarativeRulePack) {
        let otaRules = activeOTAPack?.rules ?? []
        activeRuleCount = builtinPack.rules.count + otaRules.count
        allRulesDefaultUnselected = builtinPack.rules.allSatisfy { !$0.defaultSelected }
            && otaRules.allSatisfy { !$0.defaultSelected }
    }

    private func recordSuccess(title: String, message: String) {
        lastOutcomeWasError = false
        lastOutcomeMessage = message
        drillLogs.insert(
            OTARulesDrillLogEntry(id: UUID(), title: title, succeeded: true, detail: message),
            at: 0
        )
    }

    private func recordFailure(title: String, message: String) {
        lastOutcomeWasError = true
        lastOutcomeMessage = message
        drillLogs.insert(
            OTARulesDrillLogEntry(id: UUID(), title: title, succeeded: false, detail: message),
            at: 0
        )
    }

    private func buildPayload(for scenario: OTARulesDrillScenario) throws -> OTAFetchPayload {
        let now = Self.fixedDrillClockDate
        let packVersion: String
        let entries: [[String: Any]]
        let publishedAt: Date
        let expiresAt: Date
        var tamperSignature = false

        switch scenario {
        case .validSignedUpdate:
            packVersion = "1.1.0-drill"
            publishedAt = now.addingTimeInterval(-60)
            expiresAt = now.addingTimeInterval(86_400)
            entries = [
                Self.makeRuleEntry(
                    id: "ota.drill.cache",
                    packVersion: packVersion,
                    path: "~/Library/Caches/com.example.drill"
                )
            ]
        case .tamperedSignature:
            packVersion = "1.2.0-tampered"
            publishedAt = now
            expiresAt = now.addingTimeInterval(86_400)
            entries = [
                Self.makeRuleEntry(
                    id: "ota.drill.tampered",
                    packVersion: packVersion,
                    path: "~/Library/Caches/com.example.tampered"
                )
            ]
            tamperSignature = true
        case .denylistConflict:
            packVersion = "1.3.0-conflict"
            publishedAt = now
            expiresAt = now.addingTimeInterval(86_400)
            entries = [
                Self.makeRuleEntry(
                    id: "ota.drill.conflict.ssh",
                    packVersion: packVersion,
                    path: "~/.ssh/id_ed25519",
                    scope: "exact",
                    entryType: "regularFile"
                )
            ]
        case .expiredManifest:
            packVersion = "1.4.0-expired"
            publishedAt = now.addingTimeInterval(-7_200)
            expiresAt = now.addingTimeInterval(-60)
            entries = [
                Self.makeRuleEntry(
                    id: "ota.drill.expired",
                    packVersion: packVersion,
                    path: "~/Library/Caches/com.example.expired"
                )
            ]
        }

        let rulesData = try Self.makeRulesData(version: packVersion, entries: entries)
        let digest = SHA256.hash(data: rulesData)
        let shaHex = digest.map { byte in
            let hex = String(byte, radix: 16)
            return hex.count == 1 ? "0" + hex : hex
        }.joined()

        let manifest = OTAManifest(
            schemaVersion: 1,
            packVersion: packVersion,
            publishedAt: publishedAt,
            expiresAt: expiresAt,
            rulesSHA256: shaHex
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let manifestData = try encoder.encode(manifest)

        var signatureData = try privateKey.signature(for: manifestData)
        if tamperSignature, !signatureData.isEmpty {
            signatureData[0] ^= 0xFF
        }

        return OTAFetchPayload(
            manifestData: manifestData,
            rulesData: rulesData,
            signatureData: signatureData
        )
    }

    private static func makeRulesData(version: String, entries: [[String: Any]]) throws -> Data {
        try JSONSerialization.data(
            withJSONObject: [
                "schemaVersion": 1,
                "packVersion": version,
                "rules": entries
            ],
            options: [.sortedKeys]
        )
    }

    private static func makeRuleEntry(
        id: String,
        packVersion: String,
        path: String,
        scope: String = "children",
        entryType: String = "directory"
    ) -> [String: Any] {
        [
            "id": id,
            "schemaVersion": 1,
            "packVersion": packVersion,
            "title_i18n": ["zh-Hans": "演练规则 \(id)", "en": "Drill rule \(id)"],
            "notes_i18n": ["zh-Hans": "纯内存演练规则", "en": "In-memory drill rule"],
            "category": "cache",
            "risk": "R1",
            "regenerable": true,
            "defaultSelected": false,
            "match": [
                "path": path,
                "scope": scope,
                "entryType": entryType
            ]
        ]
    }
}

/// 设置页 OTA 签名规则包纯内存离线演练宿主视图。
struct OTARulesSettingsHostView: View {
    let localization: LocalizationController
    @Bindable var viewModel: OTARulesOfflineDrillViewModel

    private var isEnglish: Bool {
        localization.effectiveLocaleIdentifier.hasPrefix("en")
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                drillBoundaryBanner
                statusSummaryCard
                drillActionsSection

                if let message = viewModel.lastOutcomeMessage {
                    outcomeBanner(message: message, isError: viewModel.lastOutcomeWasError)
                }

                if !viewModel.drillLogs.isEmpty {
                    logsSection
                }
            }
        }
    }

    private var drillBoundaryBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "signature")
                .foregroundStyle(.secondary)
            Text(
                isEnglish
                    ? "In-memory offline drill only: automatic background checks are OFF, zero network requests, zero disk archive writes, and never alters real host rules."
                    : "纯内存离线演练模式：默认关闭后台自动检查、零网络拉取、零磁盘档案写入，绝不修改本机真实规则档案。"
            )
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 8))
    }

    private var statusSummaryCard: some View {
        GroupBox(isEnglish ? "Active Rule Stack (In-Memory Drill)" : "当前规则栈状态（纯内存演练）") {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(isEnglish ? "Built-in Baseline:" : "内置基线版本：")
                        .foregroundStyle(.secondary)
                    Text(viewModel.builtinVersion)
                        .font(.body.monospaced())
                    Spacer()
                    Text(isEnglish ? "Auto Check:" : "自动检查：")
                        .foregroundStyle(.secondary)
                    Text(
                        viewModel.isAutomaticCheckEnabled
                            ? (isEnglish ? "Enabled" : "已开启")
                            : (isEnglish ? "Off (Default)" : "关闭（默认）")
                    )
                    .font(.caption.weight(.semibold))
                }

                HStack {
                    Text(isEnglish ? "Active OTA Version:" : "当前生效 OTA 版本：")
                        .foregroundStyle(.secondary)
                    Text(viewModel.activeOTAVersion ?? (isEnglish ? "None (Built-in baseline)" : "未启用（内置基线）"))
                        .font(.body.monospaced())
                        .foregroundStyle(viewModel.activeOTAVersion == nil ? .secondary : .primary)
                    Spacer()
                    Text(
                        isEnglish
                            ? "Rules: \(viewModel.activeRuleCount) · defaultSelected: \(viewModel.allRulesDefaultUnselected ? "false" : "mixed")"
                            : "规则数：\(viewModel.activeRuleCount) · 默认未勾选：\(viewModel.allRulesDefaultUnselected ? "是" : "异常")"
                    )
                    .font(.caption.monospaced())
                    .foregroundStyle(viewModel.allRulesDefaultUnselected ? .green : .red)
                }
            }
            .padding(6)
        }
    }

    private var drillActionsSection: some View {
        GroupBox(isEnglish ? "Ed25519 Verification, Conflict Interception & Rollback" : "Ed25519 验签、冲突拦截与回滚演练") {
            VStack(alignment: .leading, spacing: 10) {
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
                    ForEach(OTARulesDrillScenario.allCases) { scenario in
                        Button(scenario.title(isEnglish: isEnglish)) {
                            viewModel.runScenario(scenario)
                        }
                        .buttonStyle(.bordered)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }

                HStack(spacing: 10) {
                    Button(isEnglish ? "Rollback to Previous" : "一键回滚至上一版本") {
                        viewModel.rollbackToPrevious()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!viewModel.canRollback)

                    Button(isEnglish ? "Reset Drill" : "重置演练") {
                        viewModel.resetDrill()
                    }
                    .buttonStyle(.bordered)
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

    private var logsSection: some View {
        GroupBox(isEnglish ? "Drill Audit Log" : "演练审计记录") {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(viewModel.drillLogs) { log in
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: log.succeeded ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                            .foregroundStyle(log.succeeded ? .green : .orange)
                            .font(.caption)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(log.title)
                                .font(.caption.weight(.semibold))
                            Text(log.detail)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(6)
        }
    }
}
