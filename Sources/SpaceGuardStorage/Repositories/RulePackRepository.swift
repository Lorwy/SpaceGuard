import Foundation
import SpaceGuardCore

extension FeatureLedger {
    /// 保存一个新规则包及其规则。同源活动版本的切换与整包写入共用一个事务。
    /// 调用方须在传入活动 OTA 包之前完成验签及硬保护冲突检查。
    public func storeRulePack(_ pack: RulePackVersion, rules: [CleanupRule]) throws {
        guard pack.signatureEd25519.map({ $0.count == 64 }) ?? (pack.source != .ota) else {
            throw invalid("invalid Ed25519 signature storage shape")
        }
        try database.transaction {
            if pack.isActive { try clearRulePackActivation(pack.source) }
            try database.run(
                """
                INSERT INTO RulePackVersion (version, source, signature_ed25519, installed_at, is_active, rollback_eligible)
                VALUES (?, ?, ?, ?, ?, ?)
                """,
                [.ledgerText(pack.version), .text(pack.source.rawValue), .ledgerText(pack.signatureEd25519?.base64EncodedString()),
                 .ledgerTime(pack.installedAt), .ledgerFlag(pack.isActive), .ledgerFlag(pack.rollbackEligible)]
            )
            _ = try database.batchInsert(
                "INSERT INTO CleanupRule (id, pack_version, source, definition_json, enabled) VALUES (?, ?, ?, ?, ?)",
                records: rules
            ) { rule in
                guard let document = try? JSONSerialization.jsonObject(with: Data(rule.definitionJSON.utf8)),
                      document is [String: Any] else {
                    throw invalid("rule definition must be a JSON object")
                }
                return try [.ledgerText(rule.id), .text(pack.version), .text(pack.source.rawValue),
                            .text(rule.definitionJSON), .ledgerFlag(rule.enabled)]
            }
        }
    }

    /// 读取指定来源的活动版本留档。此信息不能替代运行时的规则安全判断。
    public func activeRulePack(source: RulePackSource) throws -> RulePackVersion? {
        try database.query(
            """
            SELECT version, source, signature_ed25519, installed_at, is_active, rollback_eligible
            FROM RulePackVersion WHERE source = ? AND is_active = 1
            """,
            [.text(source.rawValue)]
        ) { try decodeRulePackVersion($0) }.first
    }

    /// 停用指定来源的活动版本留档（保留历史记录与回滚资格，用于回退至无 OTA 基线或可信基线恢复）。
    public func deactivateRulePack(source: RulePackSource) throws {
        try database.transaction {
            try clearRulePackActivation(source)
        }
    }

    /// 按来源与版本号精确读取规则包留档记录。
    public func rulePackVersion(source: RulePackSource, version: String) throws -> RulePackVersion? {
        try database.query(
            """
            SELECT version, source, signature_ed25519, installed_at, is_active, rollback_eligible
            FROM RulePackVersion WHERE source = ? AND version = ?
            """,
            [.text(source.rawValue), .ledgerText(version)]
        ) { try decodeRulePackVersion($0) }.first
    }

    /// 读取指定来源的全部规则包留档记录（按安装时间与版本号升序）。
    public func allRulePackVersions(source: RulePackSource) throws -> [RulePackVersion] {
        try database.query(
            """
            SELECT version, source, signature_ed25519, installed_at, is_active, rollback_eligible
            FROM RulePackVersion WHERE source = ? ORDER BY installed_at ASC, version ASC
            """,
            [.text(source.rawValue)]
        ) { try decodeRulePackVersion($0) }
    }

    private func decodeRulePackVersion(_ row: SQLRow) throws -> RulePackVersion {
        let signature: Data?
        if let encoded = try row.optionalText(2) {
            guard let decoded = Data(base64Encoded: encoded), decoded.count == 64 else {
                throw invalid("invalid stored Ed25519 signature bytes")
            }
            signature = decoded
        } else {
            signature = nil
        }
        return try RulePackVersion(
            version: row.text(0),
            source: row.ledgerCode(1),
            signatureEd25519: signature,
            installedAt: row.ledgerTime(3),
            isActive: row.integer(4) == 1,
            rollbackEligible: row.integer(5) == 1
        )
    }

    /// 针对已具备回滚资格的版本登记活动状态。资格策略和回滚校验由规则模块承担。
    public func recordRulePackRollback(source: RulePackSource, to version: String) throws {
        try database.transaction {
            try clearRulePackActivation(source)
            let count = try database.run(
                "UPDATE RulePackVersion SET is_active = 1 WHERE source = ? AND version = ? AND rollback_eligible = 1",
                [.text(source.rawValue), .ledgerText(version)]
            )
            guard count == 1 else { throw invalid("no eligible rule pack to restore") }
        }
    }

    /// 按规则 ID 定序读取指定版本的规则；返回定义原文，不改变 JSON 内签名覆盖的内容。
    public func cleanupRules(source: RulePackSource, version: String) throws -> [CleanupRule] {
        try database.query(
            "SELECT id, definition_json, enabled FROM CleanupRule WHERE source = ? AND pack_version = ? ORDER BY id",
            [.text(source.rawValue), .ledgerText(version)]
        ) { try CleanupRule(id: $0.text(0), definitionJSON: $0.text(1), enabled: $0.integer(2) == 1) }
    }

    private func clearRulePackActivation(_ source: RulePackSource) throws {
        try database.run(
            "UPDATE RulePackVersion SET is_active = 0 WHERE source = ? AND is_active = 1",
            [.text(source.rawValue)]
        )
    }
}
