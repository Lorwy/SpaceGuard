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
    /// 合法连续升级 Ed25519 签名演练更新（`1.2.0-drill`）
    case validSignedUpdateV2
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
        case .validSignedUpdateV2:
            return isEnglish ? "Apply Signed Upgrade (1.2.0)" : "模拟连续升级签名热更 (1.2.0)"
        case .tamperedSignature:
            return isEnglish ? "Test Tampered Signature" : "模拟篡改签名拦截"
        case .denylistConflict:
            return isEnglish ? "Test Denylist Conflict (~/.ssh)" : "模拟 Denylist 冲突拦截"
        case .expiredManifest:
            return isEnglish ? "Test Expired Manifest" : "模拟过期清单拦截"
        }
    }
}

/// 四层优先级规则栈最终命中层（`HardcodedDenylist (R4) > local > ota > builtin`）。
enum OTARulesWinningLayer: String, Sendable, Equatable {
    case denylist
    case local
    case ota
    case builtIn
    case unmatched

    func label(isEnglish: Bool) -> String {
        switch self {
        case .denylist:
            return isEnglish ? "Denylist (R4)" : "硬编码保护 (R4)"
        case .local:
            return isEnglish ? "Local Override" : "本地沉淀 (local)"
        case .ota:
            return isEnglish ? "Signed OTA" : "签名热更 (OTA)"
        case .builtIn:
            return isEnglish ? "Built-in" : "出厂内置 (builtin)"
        case .unmatched:
            return isEnglish ? "Unmatched" : "未命中"
        }
    }
}

/// 单条合成路径在当前四层规则引擎下的实时分类探针结果。
struct OTARulesPrecedenceProbeResult: Identifiable, Sendable, Equatable {
    let id: String
    let displayPath: String
    let winningLayer: OTARulesWinningLayer
    let winningRuleID: String?
    let matchedSources: [RuleSource]
    let disposition: RuleDisposition
    let effectiveRisk: RiskLevel?
    let defaultSelected: Bool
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
    let localVersion: String = "1.0.0-local"

    private(set) var activeOTAVersion: String?
    private(set) var highestPublishedAt: Date?
    private(set) var activeRuleCount: Int = 0
    private(set) var allRulesDefaultUnselected: Bool = true
    private(set) var rollbackHistoryVersions: [String] = []
    private(set) var precedenceProbes: [OTARulesPrecedenceProbeResult] = []
    private(set) var lastOutcomeMessage: String?
    private(set) var lastOutcomeWasError: Bool = false
    private(set) var drillLogs: [OTARulesDrillLogEntry] = []

    /// 读取 `@Observable` 追踪属性，确保回滚按钮随 OTA 生效状态实时刷新。
    var canRollback: Bool {
        activeOTAVersion != nil
    }

    @ObservationIgnored private let privateKey = Curve25519.Signing.PrivateKey()
    @ObservationIgnored private let verifier: OTASignatureVerifier
    @ObservationIgnored private let validator: OTAConflictValidator
    @ObservationIgnored private let builtinPack: DeclarativeRulePack?
    @ObservationIgnored private let localPack: DeclarativeRulePack?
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
                    ),
                    Self.makeRuleEntry(
                        id: "builtin.shared.cache",
                        packVersion: "1.0.0-builtin",
                        path: "~/Library/Caches/com.example.shared"
                    )
                ]
            )
            let parsedBuiltin = try RulePackParser.parse(builtinData, source: .builtIn)

            let localData = try Self.makeRulesData(
                version: "1.0.0-local",
                entries: [
                    Self.makeRuleEntry(
                        id: "local.drill.shared",
                        packVersion: "1.0.0-local",
                        path: "~/Library/Caches/com.example.shared",
                        risk: "R2"
                    )
                ]
            )
            let parsedLocal = try RulePackParser.parse(localData, source: .local)

            let engine = try validator.validateAndBuildEngine(
                builtinPack: parsedBuiltin,
                localPack: parsedLocal,
                otaPack: nil
            )
            self.builtinPack = parsedBuiltin
            self.localPack = parsedLocal
            self.activeEngine = engine
            refreshActiveMetrics(builtinPack: parsedBuiltin, localPack: parsedLocal)
        } catch {
            self.builtinPack = nil
            self.localPack = nil
            self.activeEngine = nil
            self.activeRuleCount = 0
            self.rollbackHistoryVersions = []
            self.precedenceProbes = []
            self.lastOutcomeWasError = true
            self.lastOutcomeMessage = "内置演练基线初始化失败：\(error.localizedDescription)"
        }
    }

    /// 返回下一次一键回滚将恢复的目标标签。
    func nextRollbackTargetLabel(isEnglish: Bool) -> String? {
        guard canRollback else { return nil }
        if let previousVersion = rollbackHistoryVersions.first {
            return previousVersion
        }
        return isEnglish
            ? "Baseline (\(builtinVersion) + \(localVersion))"
            : "内置与本地基线 (\(builtinVersion) + \(localVersion))"
    }

    /// 格式化当前防版本倒退水位线。
    func formattedWatermark(isEnglish: Bool) -> String {
        guard let highestPublishedAt else {
            return isEnglish ? "Not set" : "未设置"
        }
        return Self.isoFormatter.string(from: highestPublishedAt)
    }

    /// 执行指定的纯内存 OTA 验签与冲突拦截演练场景。
    func runScenario(_ scenario: OTARulesDrillScenario) {
        guard let builtinPack, let localPack else {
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
                localPack: localPack,
                otaPack: bundle.pack
            )

            if let previous = activeOTAPack {
                rollbackStack.append(previous)
            }
            activeOTAPack = bundle.pack
            activeOTAVersion = bundle.pack.packVersion
            highestPublishedAt = bundle.manifest.publishedAt
            activeEngine = candidateEngine
            refreshActiveMetrics(builtinPack: builtinPack, localPack: localPack)

            recordSuccess(
                title: scenario.title(isEnglish: false),
                message: "Ed25519 验签与 Denylist 冲突扫描通过，已免重启切换至 \(bundle.pack.packVersion)（all defaultSelected = false）。"
            )
        } catch {
            // 任何失败必须完整保留既有生效版本、回滚栈、规则引擎与水位线。
            recordFailure(
                title: scenario.title(isEnglish: false),
                message: "已 fail-closed 拒收（原配置未变更）：\(error.localizedDescription)"
            )
        }
    }

    /// 一键原子回滚至上一有效 OTA 版本或本地+内置基线（保持最高水位线不变，防止回滚后重放攻击）。
    func rollbackToPrevious() {
        guard let builtinPack, let localPack else {
            recordFailure(title: "回滚", message: "内置规则基线不可用。")
            return
        }
        guard let currentVersion = activeOTAVersion else {
            recordFailure(title: "回滚", message: "当前已处于基线状态，无可回滚的 OTA 版本。")
            return
        }

        // 先构造并校验目标引擎，校验通过后再原子出栈（fail-closed）。
        let targetPack = rollbackStack.last
        do {
            let restoredEngine = try validator.validateAndBuildEngine(
                builtinPack: builtinPack,
                localPack: localPack,
                otaPack: targetPack
            )
            if !rollbackStack.isEmpty {
                _ = rollbackStack.popLast()
            }
            activeOTAPack = targetPack
            activeOTAVersion = targetPack?.packVersion
            activeEngine = restoredEngine
            refreshActiveMetrics(builtinPack: builtinPack, localPack: localPack)

            let targetLabel = targetPack?.packVersion ?? "基线 (\(builtinVersion) + \(localVersion))"
            recordSuccess(
                title: "一键回滚",
                message: "已从 \(currentVersion) 安全回滚至 \(targetLabel)（防重放水位线继续保留）。"
            )
        } catch {
            recordFailure(title: "一键回滚", message: "回滚校验失败：\(error.localizedDescription)")
        }
    }

    /// 重置纯内存演练状态至初始本地+内置基线。
    func resetDrill() {
        guard let builtinPack, let localPack else { return }
        if let engine = try? validator.validateAndBuildEngine(
            builtinPack: builtinPack,
            localPack: localPack,
            otaPack: nil
        ) {
            activeEngine = engine
        }
        activeOTAPack = nil
        activeOTAVersion = nil
        rollbackStack.removeAll()
        highestPublishedAt = nil
        refreshActiveMetrics(builtinPack: builtinPack, localPack: localPack)
        lastOutcomeWasError = false
        lastOutcomeMessage = "已重置为纯内存基线（\(builtinVersion) + \(localVersion)）。"
        drillLogs.removeAll()
    }

    private func refreshActiveMetrics(builtinPack: DeclarativeRulePack, localPack: DeclarativeRulePack) {
        let otaRules = activeOTAPack?.rules ?? []
        activeRuleCount = builtinPack.rules.count + localPack.rules.count + otaRules.count
        rollbackHistoryVersions = rollbackStack.reversed().map(\.packVersion)

        let probes = evaluatePrecedenceProbes()
        precedenceProbes = probes

        let definitionsUnselected = builtinPack.rules.allSatisfy { !$0.defaultSelected }
            && localPack.rules.allSatisfy { !$0.defaultSelected }
            && otaRules.allSatisfy { !$0.defaultSelected }
        let probesUnselected = probes.allSatisfy { !$0.defaultSelected }
        allRulesDefaultUnselected = definitionsUnselected && probesUnselected
    }

    private func evaluatePrecedenceProbes() -> [OTARulesPrecedenceProbeResult] {
        guard let activeEngine else { return [] }
        return Self.probeSpecifications.map { spec in
            let fullPath = Self.syntheticHomeDirectory + "/" + spec.relativePath
            let observation = RuleObservation(
                path: fullPath,
                verifiedPath: fullPath,
                fileType: spec.fileType,
                permission: .accessible,
                coverage: .complete,
                residency: .local,
                regeneration: .confirmedRegenerable,
                ownership: .confirmedExclusive
            )
            let classification = activeEngine.classify(observation)
            let winningLayer: OTARulesWinningLayer
            if classification.disposition == .protected {
                winningLayer = .denylist
            } else if let topSource = classification.matches.first?.source {
                switch topSource {
                case .local:
                    winningLayer = .local
                case .ota:
                    winningLayer = .ota
                case .builtIn:
                    winningLayer = .builtIn
                }
            } else {
                winningLayer = .unmatched
            }

            return OTARulesPrecedenceProbeResult(
                id: spec.id,
                displayPath: "~/" + spec.relativePath,
                winningLayer: winningLayer,
                winningRuleID: classification.matches.first?.rule.id,
                matchedSources: classification.matches.map(\.source),
                disposition: classification.disposition,
                effectiveRisk: classification.effectiveRisk,
                defaultSelected: classification.defaultSelected
            )
        }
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
                ),
                Self.makeRuleEntry(
                    id: "ota.drill.shared",
                    packVersion: packVersion,
                    path: "~/Library/Caches/com.example.shared"
                )
            ]
        case .validSignedUpdateV2:
            packVersion = "1.2.0-drill"
            publishedAt = now.addingTimeInterval(-30)
            expiresAt = now.addingTimeInterval(86_400)
            entries = [
                Self.makeRuleEntry(
                    id: "ota.drill.cache",
                    packVersion: packVersion,
                    path: "~/Library/Caches/com.example.drill"
                ),
                Self.makeRuleEntry(
                    id: "ota.drill.shared",
                    packVersion: packVersion,
                    path: "~/Library/Caches/com.example.shared"
                ),
                Self.makeRuleEntry(
                    id: "ota.drill.v2.logs",
                    packVersion: packVersion,
                    path: "~/Library/Caches/com.example.drill-v2",
                    category: "maintenance",
                    risk: "R2"
                )
            ]
        case .tamperedSignature:
            packVersion = "1.3.0-tampered"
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
            packVersion = "1.4.0-conflict"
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
            packVersion = "1.5.0-expired"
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

    private struct ProbeSpecification: Sendable {
        let id: String
        let relativePath: String
        let fileType: FileEntryType
    }

    private static let probeSpecifications: [ProbeSpecification] = [
        ProbeSpecification(id: "probe.denylist", relativePath: ".ssh/id_ed25519", fileType: .regularFile),
        ProbeSpecification(id: "probe.shared", relativePath: "Library/Caches/com.example.shared/item", fileType: .directory),
        ProbeSpecification(id: "probe.ota.v1", relativePath: "Library/Caches/com.example.drill/item", fileType: .directory),
        ProbeSpecification(id: "probe.ota.v2", relativePath: "Library/Caches/com.example.drill-v2/item", fileType: .directory),
        ProbeSpecification(id: "probe.builtin", relativePath: "Library/Caches/com.example.builtin/item", fileType: .directory)
    ]

    private static let isoFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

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
        entryType: String = "directory",
        category: String = "cache",
        risk: String = "R1"
    ) -> [String: Any] {
        [
            "id": id,
            "schemaVersion": 1,
            "packVersion": packVersion,
            "title_i18n": ["zh-Hans": "演练规则 \(id)", "en": "Drill rule \(id)"],
            "notes_i18n": ["zh-Hans": "纯内存演练规则", "en": "In-memory drill rule"],
            "category": category,
            "risk": risk,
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
                precedenceVerificationSection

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
                    Text(isEnglish ? "Baseline Stack:" : "基础规则栈：")
                        .foregroundStyle(.secondary)
                    Text("\(viewModel.builtinVersion) + \(viewModel.localVersion)")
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
                    Text(viewModel.activeOTAVersion ?? (isEnglish ? "None (Baseline)" : "未启用（本地+内置基线）"))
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

                HStack(alignment: .top) {
                    Text(isEnglish ? "Rollback Stack:" : "可回滚栈：")
                        .foregroundStyle(.secondary)
                    Text(rollbackStackSummaryText)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(isEnglish ? "Watermark:" : "防重放水位线：")
                        .foregroundStyle(.secondary)
                    Text(viewModel.formattedWatermark(isEnglish: isEnglish))
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
            }
            .padding(6)
        }
    }

    private var rollbackStackSummaryText: String {
        if !viewModel.canRollback {
            return isEnglish ? "Empty (Already at baseline)" : "空（已处于基线）"
        }
        let baselineTag = isEnglish ? "baseline" : "基线"
        if viewModel.rollbackHistoryVersions.isEmpty {
            return baselineTag
        }
        return (viewModel.rollbackHistoryVersions + [baselineTag]).joined(separator: " → ")
    }

    private var drillActionsSection: some View {
        GroupBox(isEnglish ? "Ed25519 Verification, Conflict Interception & Multi-Step Rollback" : "Ed25519 验签、冲突拦截与多版本回滚演练") {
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
                    Button(rollbackButtonTitle) {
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

    private var rollbackButtonTitle: String {
        if let target = viewModel.nextRollbackTargetLabel(isEnglish: isEnglish) {
            return isEnglish ? "Rollback → \(target)" : "一键回滚 → \(target)"
        }
        return isEnglish ? "Rollback to Previous" : "一键回滚至上一版本"
    }

    private var precedenceVerificationSection: some View {
        GroupBox(isEnglish ? "4-Layer Precedence Probe (Denylist > Local > OTA > Built-in)" : "四层优先级实时探测（硬编码保护 > 本地沉淀 > OTA > 内置）") {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(viewModel.precedenceProbes) { probe in
                    HStack(alignment: .center, spacing: 8) {
                        Text(probe.displayPath)
                            .font(.caption.monospaced())
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                        Text(probe.winningLayer.label(isEnglish: isEnglish))
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(.quaternary.opacity(0.45), in: Capsule())
                        if let ruleID = probe.winningRuleID {
                            Text(ruleID)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                        }
                        if let risk = probe.effectiveRisk {
                            Text(risk.rawValue)
                                .font(.caption2.monospaced().weight(.semibold))
                                .foregroundStyle(risk == .r4 ? .red : .secondary)
                        }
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
