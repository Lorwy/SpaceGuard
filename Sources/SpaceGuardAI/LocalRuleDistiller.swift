import Foundation
import SpaceGuardCore

/// 只读规则草稿的证据绑定校验状态。
public enum AIRuleDraftVerificationState: String, Sendable, Codable, Equatable {
    /// 目标尚未完成真实绑定验证或缺少可信本地证据
    case unverifiedTargetBinding = "unverified_target_binding"
    /// 已完成目标绑定与可信证据校验（阶段稿仍仅作只读草稿展示，不可被规则引擎加载）
    case verifiedEvidenceBound = "verified_evidence_bound"
}

/// 与 `SpaceGuardRules` (`RulePack` / `RulePackParser`) 完全不兼容的独立只读规则草稿结构。
///
/// 本结构故意不采用 `RulePack` Schema（不含 `schemaVersion`/`packVersion`/`rules` 数组），
/// 确保任何情况下都无法被 `RulePackParser` 解析或被清理规则引擎加载生效。
public struct AIRuleDraftPreview: Sendable, Codable, Equatable {
    /// 独立草稿格式标识（与 RulePack Schema 完全隔离）
    public let draftFormat: String
    /// 是否仅为只读预览（恒为 `true`）
    public let previewOnly: Bool
    /// 是否可被清理规则引擎加载（恒为 `false`）
    public let isLoadableByRuleEngine: Bool
    /// 默认勾选状态（恒为 `false`）
    public let defaultSelected: Bool
    /// 证据绑定验证状态
    public let verificationState: AIRuleDraftVerificationState
    /// 建议规则路径（已做 `~` 脱敏，仅用于界面展示）
    public let candidateRulePath: String
    /// 客户端安全门禁覆写后的最终风险等级
    public let effectiveRisk: RiskLevel
    /// 归属应用名称
    public let ownerApp: String
    /// 中文只读摘要
    public let summaryZh: String
    /// 英文只读摘要
    public let summaryEn: String
}

/// 本地规则草稿生成器：仅基于绑定了目标与可信证据的 `AIRiskGateEvaluation` 生成独立只读草稿。
public enum LocalRuleDistiller {
    /// 基于已绑定目标和可信证据的评估结果生成与 `RulePack` 完全不兼容的独立只读草稿。
    /// - Parameters:
    ///   - evaluation: 强绑定了 `targetContext` 的客户端安全门禁评估结果。
    ///   - denylist: 硬编码不可删保护清单。
    /// - Returns: 独立只读草稿模型与编码后的 JSON 数据（`isLoadableByRuleEngine` 恒为 `false`）。
    public static func distillDraft(
        from evaluation: AIRiskGateEvaluation,
        denylist: HardcodedDenylist
    ) throws -> (draft: AIRuleDraftPreview, jsonData: Data) {
        let context = evaluation.targetContext

        // 1. 绝不允许命中硬编码 Denylist 的目标生成任何规则草稿
        if let hit = evaluation.denylistMatch ?? denylist.match(path: context.rawPath, isDirectory: context.isDirectory) {
            throw AIInterpreterError.policyBlocked(
                reason: "目标命中硬编码 Denylist（\(hit.matchedRule)），禁止生成规则草稿"
            )
        }

        // 2. 绝不允许 R4（不可删红线）或 R0（只读展示）生成规则草稿
        guard evaluation.effectiveRisk != .r4 && evaluation.effectiveRisk != .r0 else {
            throw AIInterpreterError.policyBlocked(
                reason: "最终风险等级为 \(evaluation.effectiveRisk.rawValue)，不允许生成规则草稿"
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

        let hasVerifiedEvidence = context.hasVerifiedTargetBinding
            && context.hasTrustedEvidence
            && !context.hasUntrustedEvidence
            && !context.hasUnknownPermission
            && !context.hasUnknownOwnershipOrResidency

        let state: AIRuleDraftVerificationState = hasVerifiedEvidence
            ? .verifiedEvidenceBound
            : .unverifiedTargetBinding

        let draft = AIRuleDraftPreview(
            draftFormat: "spaceguard.ai.readonly_draft.v1",
            previewOnly: true,
            isLoadableByRuleEngine: false,
            defaultSelected: false,
            verificationState: state,
            candidateRulePath: localRulePath,
            effectiveRisk: evaluation.effectiveRisk,
            ownerApp: evaluation.response.ownerApp,
            summaryZh: "仅只读草稿（不可被规则引擎加载，默认不勾选）：\(evaluation.response.purpose)。删除后果：\(evaluation.response.deleteConsequence)",
            summaryEn: "Read-only draft (not loadable by rule engine, defaultSelected=false): \(evaluation.response.purpose). Consequence: \(evaluation.response.deleteConsequence)"
        )

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let jsonData = try encoder.encode(draft)
        return (draft, jsonData)
    }
}
