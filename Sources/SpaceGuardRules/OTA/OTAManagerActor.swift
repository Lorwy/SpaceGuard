import CryptoKit
import Foundation
import SpaceGuardCore
import SpaceGuardStorage

/// 持久化在账本同目录的轻量 OTA 版本历史索引，用于跨重启还原可回滚版本栈。
private struct OTAHistoryIndex: Codable, Sendable, Equatable {
    var activeVersion: String?
    var rollbackStack: [String]
    var knownVersions: Set<String>

    init(
        activeVersion: String? = nil,
        rollbackStack: [String] = [],
        knownVersions: Set<String> = []
    ) {
        self.activeVersion = activeVersion
        self.rollbackStack = rollbackStack
        self.knownVersions = knownVersions
    }
}

/// OTA 线上签名规则热更管理器：负责验签、Denylist 冲突拦截、原子免重启切换与持久化一键回滚。
public actor OTAManagerActor {
    private let ledger: FeatureLedger
    private let historyFileURL: URL
    private let verifier: OTASignatureVerifier
    private let validator: OTAConflictValidator
    private let builtinPack: DeclarativeRulePack
    private let localPack: DeclarativeRulePack?
    private let fetcher: any OTAFetching
    private let clock: @Sendable () -> Date

    private var currentEngine: RuleEngine
    private var currentOTAPack: DeclarativeRulePack?
    private var historyIndex: OTAHistoryIndex

    /// 初始化 OTA 热更管理器，并自动从持久化账本恢复当前生效的 OTA 规则包与可回滚历史栈。
    /// - Parameters:
    ///   - databaseURL: `FeatureLedger` SQLite 数据库文件地址。
    ///   - homeDirectory: 用户主目录路径，用于 `HardcodedDenylist` 与规则路径规范化。
    ///   - publicKey: 内置信任的 Ed25519 公钥。
    ///   - builtinPack: 内置基础规则包。
    ///   - localPack: 可选的本地覆盖规则包。
    ///   - fetcher: 可注入的 OTA 拉取实现。
    ///   - clock: 可注入时钟，默认返回当前系统时间。
    public init(
        databaseURL: URL,
        homeDirectory: String,
        publicKey: Curve25519.Signing.PublicKey,
        builtinPack: DeclarativeRulePack,
        localPack: DeclarativeRulePack? = nil,
        fetcher: any OTAFetching,
        clock: @escaping @Sendable () -> Date = { Date() }
    ) async throws {
        let storageLedger = try FeatureLedger(databaseURL: databaseURL)
        let sigVerifier = OTASignatureVerifier(publicKey: publicKey, clock: clock)
        let conflictValidator = OTAConflictValidator(homeDirectory: homeDirectory)
        let indexURL = Self.makeHistoryFileURL(for: databaseURL)

        var loadedHistory = Self.loadHistoryIndex(from: indexURL)
        let activeRecord = try await storageLedger.activeRulePack(source: .ota)

        let restoredOTAPack: DeclarativeRulePack?
        if let activeRecord, loadedHistory?.activeVersion != nil || loadedHistory == nil {
            let storedRules = try await storageLedger.cleanupRules(source: .ota, version: activeRecord.version)
            let candidatePack = try Self.rebuildPack(version: activeRecord.version, rules: storedRules)
            restoredOTAPack = candidatePack

            if loadedHistory == nil {
                loadedHistory = OTAHistoryIndex(
                    activeVersion: activeRecord.version,
                    rollbackStack: [activeRecord.version],
                    knownVersions: [activeRecord.version]
                )
            } else if var existing = loadedHistory {
                existing.activeVersion = activeRecord.version
                if !existing.rollbackStack.contains(activeRecord.version) {
                    existing.rollbackStack.append(activeRecord.version)
                }
                existing.knownVersions.insert(activeRecord.version)
                loadedHistory = existing
            }
        } else {
            restoredOTAPack = nil
            if loadedHistory == nil {
                loadedHistory = OTAHistoryIndex(activeVersion: nil, rollbackStack: [], knownVersions: [])
            }
        }

        let initialEngine = try conflictValidator.validateAndBuildEngine(
            builtinPack: builtinPack,
            localPack: localPack,
            otaPack: restoredOTAPack
        )

        self.ledger = storageLedger
        self.historyFileURL = indexURL
        self.verifier = sigVerifier
        self.validator = conflictValidator
        self.builtinPack = builtinPack
        self.localPack = localPack
        self.fetcher = fetcher
        self.clock = clock
        self.currentEngine = initialEngine
        self.currentOTAPack = restoredOTAPack
        self.historyIndex = loadedHistory ?? OTAHistoryIndex()
    }

    /// 拉取并应用最新 OTA 规则包。
    ///
    /// 执行流程：拉取 -> Ed25519 验签与 SHA-256/有效期校验 -> 强制 `defaultSelected = false` ->
    /// Denylist 静态冲突扫描与四层引擎试建 -> `FeatureLedger` 原子落盘 -> 原子切换内存引擎（免重启生效）。
    /// 任一步骤失败均保持现有运行态与持久化账本零污染。
    @discardableResult
    public func applyUpdate() async throws -> DeclarativeRulePack {
        let payload = try await fetcher.fetchLatest()
        let verified = try verifier.verify(payload: payload)

        if historyIndex.knownVersions.contains(verified.pack.packVersion) {
            throw SpaceGuardError.invalidRulePack(
                reason: "OTA 版本 \(verified.pack.packVersion) 已存在于本地账本，拒绝重复写入"
            )
        }

        let candidateEngine = try validator.validateAndBuildEngine(
            builtinPack: builtinPack,
            localPack: localPack,
            otaPack: verified.pack
        )

        let rawCleanupRules = try Self.extractCleanupRules(from: payload.rulesData)
        let packVersionRecord = RulePackVersion(
            version: verified.pack.packVersion,
            source: .ota,
            signatureEd25519: verified.signatureEd25519,
            installedAt: clock(),
            isActive: true,
            rollbackEligible: true
        )

        try await ledger.storeRulePack(packVersionRecord, rules: rawCleanupRules)

        var updatedHistory = historyIndex
        updatedHistory.activeVersion = verified.pack.packVersion
        updatedHistory.rollbackStack.append(verified.pack.packVersion)
        updatedHistory.knownVersions.insert(verified.pack.packVersion)
        try Self.saveHistoryIndex(updatedHistory, to: historyFileURL)

        historyIndex = updatedHistory
        currentEngine = candidateEngine
        currentOTAPack = verified.pack

        return verified.pack
    }

    /// 一键回滚至上一个已安装的可用 OTA 版本；若无更早版本，则安全停用 OTA 并回退至 `local + builtin` 基线。
    /// - Returns: 回滚后生效的 OTA 版本号；若回退至无 OTA 基线则返回 `nil`。
    @discardableResult
    public func rollbackToPrevious() async throws -> String? {
        guard let currentVersion = historyIndex.activeVersion else {
            return nil
        }

        let previousVersion: String?
        if let currentIndex = historyIndex.rollbackStack.lastIndex(of: currentVersion),
           currentIndex > 0 {
            previousVersion = historyIndex.rollbackStack[currentIndex - 1]
        } else {
            previousVersion = historyIndex.rollbackStack.last(where: { $0 != currentVersion })
        }

        if let targetVersion = previousVersion {
            try await rollback(to: targetVersion)
            return targetVersion
        }

        // 无更早 OTA 版本可回滚：停用当前 OTA，回退至 local + builtin 基线
        let baselineEngine = try validator.validateAndBuildEngine(
            builtinPack: builtinPack,
            localPack: localPack,
            otaPack: nil
        )
        var updatedHistory = historyIndex
        updatedHistory.activeVersion = nil
        updatedHistory.rollbackStack = []
        try Self.saveHistoryIndex(updatedHistory, to: historyFileURL)

        historyIndex = updatedHistory
        currentEngine = baselineEngine
        currentOTAPack = nil
        return nil
    }

    /// 回滚至指定的历史 OTA 版本，重新经过解析与 Denylist 冲突校验后原子生效。
    public func rollback(to targetVersion: String) async throws {
        guard historyIndex.knownVersions.contains(targetVersion) else {
            throw SpaceGuardError.invalidRulePack(reason: "目标回滚版本 \(targetVersion) 不存在")
        }

        let storedRules = try await ledger.cleanupRules(source: .ota, version: targetVersion)
        guard !storedRules.isEmpty else {
            throw SpaceGuardError.invalidRulePack(reason: "目标回滚版本 \(targetVersion) 未找到规则记录")
        }

        let candidatePack = try Self.rebuildPack(version: targetVersion, rules: storedRules)
        let candidateEngine = try validator.validateAndBuildEngine(
            builtinPack: builtinPack,
            localPack: localPack,
            otaPack: candidatePack
        )

        try await ledger.recordRulePackRollback(source: .ota, to: targetVersion)

        var updatedHistory = historyIndex
        updatedHistory.activeVersion = targetVersion
        if let idx = updatedHistory.rollbackStack.lastIndex(of: targetVersion) {
            updatedHistory.rollbackStack = Array(updatedHistory.rollbackStack.prefix(idx + 1))
        } else {
            updatedHistory.rollbackStack.append(targetVersion)
        }
        try Self.saveHistoryIndex(updatedHistory, to: historyFileURL)

        historyIndex = updatedHistory
        currentEngine = candidateEngine
        currentOTAPack = candidatePack
    }

    /// 使用当前生效的四层规则引擎对扫描观察结果进行分类（免重启实时生效）。
    public func classify(_ observation: RuleObservation) -> RuleClassification {
        currentEngine.classify(observation)
    }

    /// 返回当前生效的 OTA 规则包版本号；未启用 OTA 时返回 `nil`。
    public func activeOTAVersion() -> String? {
        currentOTAPack?.packVersion
    }

    /// 返回当前已记录的可回滚 OTA 版本历史序列（按安装顺序排列）。
    public func availableRollbackVersions() -> [String] {
        historyIndex.rollbackStack
    }

    /// 关闭底层 `FeatureLedger` 数据库连接。
    public func close() async throws {
        try await ledger.close()
    }

    // MARK: - 内部持久化与重建辅助

    private static func makeHistoryFileURL(for databaseURL: URL) -> URL {
        databaseURL
            .deletingLastPathComponent()
            .appendingPathComponent(".\(databaseURL.lastPathComponent).ota-history.json")
    }

    private static func loadHistoryIndex(from url: URL) -> OTAHistoryIndex? {
        guard let data = try? Data(contentsOf: url) else {
            return nil
        }
        return try? JSONDecoder().decode(OTAHistoryIndex.self, from: data)
    }

    private static func saveHistoryIndex(_ index: OTAHistoryIndex, to url: URL) throws {
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let data = try encoder.encode(index)
            try data.write(to: url, options: [.atomic])
        } catch {
            throw SpaceGuardError.storageError(
                reason: "写入 OTA 版本历史索引失败: \(error.localizedDescription)"
            )
        }
    }

    /// 从 `rules.json` 原始字节流提取每条规则的原始 JSON 字符串，供 `FeatureLedger.storeRulePack` 原子落盘。
    private static func extractCleanupRules(from rulesData: Data) throws -> [CleanupRule] {
        guard let root = try JSONSerialization.jsonObject(with: rulesData) as? [String: Any],
              let entries = root["rules"] as? [[String: Any]] else {
            throw SpaceGuardError.invalidRulePack(reason: "无法从 rules.json 提取规则列表")
        }

        return try entries.map { entry in
            guard let id = entry["id"] as? String else {
                throw SpaceGuardError.invalidRulePack(reason: "规则条目缺少有效 id")
            }
            let rawData = try JSONSerialization.data(withJSONObject: entry, options: [.sortedKeys])
            guard let rawJSON = String(data: rawData, encoding: .utf8) else {
                throw SpaceGuardError.invalidRulePack(reason: "规则 JSON 无法编码为 UTF-8")
            }
            return CleanupRule(id: id, definitionJSON: rawJSON, enabled: true)
        }
    }

    /// 从持久化 `CleanupRule` 列表重建完整声明式规则包，并经 `RulePackParser` 重新解析校验。
    private static func rebuildPack(version: String, rules: [CleanupRule]) throws -> DeclarativeRulePack {
        let enabledObjects: [[String: Any]] = try rules
            .filter(\.enabled)
            .map { rule in
                guard let data = rule.definitionJSON.data(using: .utf8),
                      let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    throw SpaceGuardError.invalidRulePack(reason: "已落盘规则 \(rule.id) JSON 解析失败")
                }
                return object
            }

        let envelope: [String: Any] = [
            "schemaVersion": 1,
            "packVersion": version,
            "rules": enabledObjects
        ]
        let rebuiltData = try JSONSerialization.data(withJSONObject: envelope, options: [.sortedKeys])
        return try RulePackParser.parse(rebuiltData, source: .ota)
    }
}
