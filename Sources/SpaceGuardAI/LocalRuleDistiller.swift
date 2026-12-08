import Foundation
import SpaceGuardCore
import SpaceGuardRules

/// 本地规则自沉淀结果，包含符合 `RulePackParser` Schema v1 的 JSON 数据与已强校验的规则包模型。
public struct DistilledLocalRuleResult: Sendable, Equatable {
    /// 可直接持久化为 Layer 1 本地规则文件的 UTF-8 JSON 数据
    public let jsonData: Data
    /// 经 `RulePackParser.parse(..., source: .local)` 强校验通过的规则包对象
    public let rulePack: DeclarativeRulePack
    /// 沉淀后的规则定义（`defaultSelected` 恒为 `false`）
    public var rule: CleanupRuleDefinition { rulePack.rules[0] }
}

/// 将经过客户端安全门禁评估的 AI 解释结果沉淀为 Layer 1 本地声明式 JSON 规则。
public enum LocalRuleDistiller {
    /// 生成并校验 Layer 1 本地规则包。
    /// - Parameters:
    ///   - evaluation: 经 `AIRiskPolicyGate` 校验后的评估结果。
    ///   - rawPath: 目标原始路径。
    ///   - isDirectory: 目标是否为目录。
    ///   - denylist: 硬编码不可删保护清单。
    ///   - packVersion: 规则包版本号（默认 `"1.0.0"`）。
    /// - Returns: 已通过 `RulePackParser.parse(..., source: .local)` 强校验的本地规则结果。
    public static func distill(
        evaluation: AIRiskGateEvaluation,
        rawPath: String,
        isDirectory: Bool = true,
        denylist: HardcodedDenylist,
        packVersion: String = "1.0.0"
    ) throws -> DistilledLocalRuleResult {
        // 1. 绝不允许命中硬编码 Denylist 的目标沉淀为可清理规则
        if let hit = evaluation.denylistMatch ?? denylist.match(path: rawPath, isDirectory: isDirectory) {
            throw AIInterpreterError.policyBlocked(
                reason: "目标命中硬编码 Denylist（\(hit.matchedRule)），禁止沉淀为本地清理规则"
            )
        }

        // 2. 绝不允许 R4（不可删红线）或 R0（只读展示）沉淀为可清理规则
        guard evaluation.effectiveRisk != .r4 && evaluation.effectiveRisk != .r0 else {
            throw AIInterpreterError.policyBlocked(
                reason: "最终风险等级为 \(evaluation.effectiveRisk.rawValue)，不允许沉淀为可清理规则"
            )
        }

        // 3. 验证目标路径必须可精确匹配且不含通配符/非法片段
        let home = denylist.homeDirectory ?? FileManager.default.homeDirectoryForCurrentUser.path
        let maskedPath = try ProtocolV1Codec.maskAndValidatePath(rawPath, homeDirectory: home)
        guard maskedPath != "~", maskedPath != "/" else {
            throw AIInterpreterError.policyBlocked(reason: "根目录或用户主目录不可作为可清理规则目标")
        }
        guard !maskedPath.contains(where: { "*?[]{}\\".contains($0) }) else {
            throw AIInterpreterError.policyBlocked(reason: "路径包含通配符或不可精确匹配字符，禁止沉淀规则")
        }

        let mappedCategory = mapCategory(evaluation.response.category)
        let isRegenerable = (mappedCategory == .cache)
        // RulePackParser 要求 R1 必须为可再生缓存；若非缓存类别则保守提升为 R2
        let ruleRisk: RiskLevel = (evaluation.effectiveRisk == .r1 && !isRegenerable) ? .r2 : evaluation.effectiveRisk

        let ruleID = makeRuleID(from: maskedPath)
        let ownerToken = makeOptionalToken(from: evaluation.response.ownerApp)
        let titleZh = truncatedText("\(evaluation.response.ownerApp) - \(evaluation.response.purpose)", limit: 256)
        let titleEn = truncatedText("\(evaluation.response.ownerApp) - \(evaluation.response.category.rawValue)", limit: 256)
        let notesZh = truncatedText(
            "AI 解释沉淀（默认不勾选）：\(evaluation.response.purpose)。删除后果：\(evaluation.response.deleteConsequence)",
            limit: 1_024
        )
        let notesEn = truncatedText(
            "Distilled from AI explanation (defaultSelected=false): \(evaluation.response.purpose). Consequence: \(evaluation.response.deleteConsequence)",
            limit: 1_024
        )

        var ruleObject: [String: Any] = [
            "id": ruleID,
            "schemaVersion": 1,
            "packVersion": packVersion,
            "title_i18n": [
                "zh-Hans": titleZh,
                "en": titleEn
            ],
            "notes_i18n": [
                "zh-Hans": notesZh,
                "en": notesEn
            ],
            "category": mappedCategory.rawValue,
            "match": [
                "path": maskedPath,
                "scope": RuleScope.exact.rawValue,
                "entryType": (isDirectory ? RuleEntryType.directory : RuleEntryType.regularFile).rawValue
            ],
            "regenerable": isRegenerable,
            "risk": ruleRisk.rawValue,
            // 铁律：AI 沉淀的本地规则强制默认不勾选
            "defaultSelected": false
        ]
        if let ownerToken {
            ruleObject["owner"] = ownerToken
        }

        let packObject: [String: Any] = [
            "schemaVersion": 1,
            "packVersion": packVersion,
            "rules": [ruleObject]
        ]

        let jsonData = try JSONSerialization.data(
            withJSONObject: packObject,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        )

        // 4. 必须经 RulePackParser.parse(..., source: .local) 强校验通过
        let parsedPack = try RulePackParser.parse(jsonData, source: .local)
        return DistilledLocalRuleResult(jsonData: jsonData, rulePack: parsedPack)
    }

    private static func mapCategory(_ category: AICategoryV1) -> RuleCategory {
        switch category {
        case .cache, .devBuild:
            return .cache
        case .agentSandbox, .modelWeights, .userData:
            return .userData
        case .unknown:
            return .maintenance
        }
    }

    private static func makeRuleID(from maskedPath: String) -> String {
        let slug = sanitizeTokenCharacters(maskedPath.lowercased())
        let prefix = "ai.local."
        let maxSlugCount = max(1, 120 - prefix.utf8.count)
        let boundedSlug = String(slug.prefix(maxSlugCount))
        return boundedSlug.isEmpty ? "ai.local.custom-rule" : prefix + boundedSlug
    }

    private static func makeOptionalToken(from raw: String) -> String? {
        let cleaned = sanitizeTokenCharacters(raw.lowercased())
        guard !cleaned.isEmpty else { return nil }
        return String(cleaned.prefix(128))
    }

    private static func sanitizeTokenCharacters(_ input: String) -> String {
        var scalars: [Unicode.Scalar] = []
        scalars.reserveCapacity(input.unicodeScalars.count)
        var lastWasDash = false
        for scalar in input.unicodeScalars {
            let v = scalar.value
            let isAllowed = (48...57).contains(v) || (65...90).contains(v)
                || (97...122).contains(v) || v == 45 || v == 46 || v == 95
            if isAllowed {
                scalars.append(scalar)
                lastWasDash = (v == 45)
            } else if !lastWasDash && !scalars.isEmpty {
                scalars.append(Unicode.Scalar(45))
                lastWasDash = true
            }
        }
        while scalars.last?.value == 45 {
            scalars.removeLast()
        }
        return String(String.UnicodeScalarView(scalars))
    }

    private static func truncatedText(_ input: String, limit: Int) -> String {
        let cleaned = input.replacingOccurrences(of: "\0", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return "AI Explanation" }
        if cleaned.utf8.count <= limit {
            return cleaned
        }
        var result = ""
        for ch in cleaned {
            let next = result + String(ch)
            if next.utf8.count > limit {
                break
            }
            result = next
        }
        return result.isEmpty ? "AI Explanation" : result
    }
}
