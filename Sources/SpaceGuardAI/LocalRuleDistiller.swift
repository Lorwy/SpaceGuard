import Foundation
import SpaceGuardCore
import SpaceGuardRules

/// 本地规则草稿状态（阶段稿仅展示不可直接生效的只读草稿，未通过真实目标绑定验证前严禁产出可加载规则）。
public enum AIRuleDraftStatus: Sendable, Equatable {
    /// 未验证目标绑定或缺乏可信证据：仅提供不可被清理规则引擎加载的只读草稿预览
    case unverifiedReadOnlyPreview(reason: String)
    /// 已通过目标绑定与可信证据校验的只读草稿（`defaultSelected` 恒为 `false`，且不自动激活写入规则库）
    case verifiedReadOnlyDraft
}

/// 本地规则自沉淀草稿结果（强制绑定同一份 `AIRiskGateEvaluation` 证据）。
public struct DistilledLocalRuleDraft: Sendable, Equatable {
    /// 草稿状态
    public let status: AIRuleDraftStatus
    /// 是否允许被清理规则引擎加载（未验证目标绑定时严格为 `false`；阶段稿一律不自动激活）
    public let isLoadableByRuleEngine: Bool
    /// 草稿 JSON 预览数据
    public let jsonData: Data
    /// 仅当目标与可信证据均已验证通过时才附带通过 `RulePackParser.parse(..., source: .local)` 校验的规则包，否则为 `nil`
    public let validatedRulePack: DeclarativeRulePack?
    /// 默认勾选状态（恒为 `false`）
    public let defaultSelected: Bool = false
}

/// 将绑定同一份可信证据的 `AIRiskGateEvaluation` 沉淀为只读本地规则草稿。
public enum LocalRuleDistiller {
    /// 基于已绑定目标和可信证据的评估结果生成只读规则草稿。
    /// - Parameters:
    ///   - evaluation: 强绑定了 `targetContext` 的客户端安全门禁评估结果。
    ///   - denylist: 硬编码不可删保护清单。
    ///   - packVersion: 规则包版本号（默认 `"1.0.0"`）。
    /// - Returns: 只读规则草稿结果；未验证目标绑定/可信证据时仅返回不可加载预览，不产出可被清理规则引擎加载的候选。
    public static func distillDraft(
        from evaluation: AIRiskGateEvaluation,
        denylist: HardcodedDenylist,
        packVersion: String = "1.0.0"
    ) throws -> DistilledLocalRuleDraft {
        let context = evaluation.targetContext

        // 1. 绝不允许命中硬编码 Denylist 的目标沉淀为清理规则或草稿
        if let hit = evaluation.denylistMatch ?? denylist.match(path: context.rawPath, isDirectory: context.isDirectory) {
            throw AIInterpreterError.policyBlocked(
                reason: "目标命中硬编码 Denylist（\(hit.matchedRule)），禁止生成本地清理规则草稿"
            )
        }

        // 2. 绝不允许 R4（不可删红线）或 R0（只读展示）沉淀为可清理规则
        guard evaluation.effectiveRisk != .r4 && evaluation.effectiveRisk != .r0 else {
            throw AIInterpreterError.policyBlocked(
                reason: "最终风险等级为 \(evaluation.effectiveRisk.rawValue)，不允许生成可清理规则草稿"
            )
        }

        // 3. 验证目标路径必须可精确匹配且不含通配符/非法片段
        let home = denylist.homeDirectory ?? FileManager.default.homeDirectoryForCurrentUser.path
        let localRulePath = try ProtocolV1Codec.maskPathForLocalRule(context.rawPath, homeDirectory: home)
        guard localRulePath != "~", localRulePath != "/" else {
            throw AIInterpreterError.policyBlocked(reason: "根目录或用户主目录不可作为规则草稿目标")
        }
        guard !localRulePath.contains(where: { "*?[]{}\\".contains($0) }) else {
            throw AIInterpreterError.policyBlocked(reason: "路径包含通配符或不可精确匹配字符，禁止生成规则草稿")
        }

        let mappedCategory = mapCategory(evaluation.response.category)
        let isRegenerable = (mappedCategory == .cache)
        let ruleRisk: RiskLevel = (evaluation.effectiveRisk == .r1 && !isRegenerable) ? .r2 : evaluation.effectiveRisk

        let ruleID = makeRuleID(from: localRulePath)
        let ownerToken = makeOptionalToken(from: evaluation.response.ownerApp)
        let titleZh = truncatedText("\(evaluation.response.ownerApp) - \(evaluation.response.purpose)", limit: 256)
        let titleEn = truncatedText("\(evaluation.response.ownerApp) - \(evaluation.response.category.rawValue)", limit: 256)
        let notesZh = truncatedText(
            "AI 只读规则草稿（默认不勾选）：\(evaluation.response.purpose)。删除后果：\(evaluation.response.deleteConsequence)",
            limit: 1_024
        )
        let notesEn = truncatedText(
            "AI read-only rule draft (defaultSelected=false): \(evaluation.response.purpose). Consequence: \(evaluation.response.deleteConsequence)",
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
                "path": localRulePath,
                "scope": RuleScope.exact.rawValue,
                "entryType": (context.isDirectory ? RuleEntryType.directory : RuleEntryType.regularFile).rawValue
            ],
            "regenerable": isRegenerable,
            "risk": ruleRisk.rawValue,
            // 铁律：AI 生成的规则草稿强制默认不勾选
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

        // 4. 在真正验证目标绑定与可信证据之前，仅展示不可生效的只读草稿，绝不产出可被清理规则引擎加载的候选
        let hasVerifiedEvidence = context.hasVerifiedTargetBinding
            && context.hasTrustedEvidence
            && !context.hasUntrustedEvidence
            && !context.hasUnknownPermission
            && !context.hasUnknownOwnershipOrResidency

        guard hasVerifiedEvidence else {
            return DistilledLocalRuleDraft(
                status: .unverifiedReadOnlyPreview(reason: "目标尚未完成真实绑定验证或缺少可信本地证据，仅可作为只读草稿展示，不可被规则引擎加载"),
                isLoadableByRuleEngine: false,
                jsonData: jsonData,
                validatedRulePack: nil
            )
        }

        // 5. 已验证绑定与可信证据时校验 Schema 合规性，但仍作为只读草稿返回（不写入生效规则目录）
        let parsedPack = try RulePackParser.parse(jsonData, source: .local)
        return DistilledLocalRuleDraft(
            status: .verifiedReadOnlyDraft,
            isLoadableByRuleEngine: false,
            jsonData: jsonData,
            validatedRulePack: parsedPack
        )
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

    private static func makeRuleID(from path: String) -> String {
        let slug = sanitizeTokenCharacters(path.lowercased())
        let prefix = "ai.draft."
        let maxSlugCount = max(1, 120 - prefix.utf8.count)
        let boundedSlug = String(slug.prefix(maxSlugCount))
        return boundedSlug.isEmpty ? "ai.draft.custom-rule" : prefix + boundedSlug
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
