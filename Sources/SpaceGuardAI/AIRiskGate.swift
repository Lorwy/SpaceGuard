import Foundation
import SpaceGuardCore

/// 待解释目标的安全上下文（将目标路径、既有客户端风险基线与可信证据状态强绑定）。
public struct AITargetSafetyContext: Sendable, Hashable {
    /// 原始目标路径（仅用于本地 Denylist 匹配与类别脱敏，绝不直接发送给远端 AI）
    public let rawPath: String
    /// 目标是否为目录（不确定时保守传 `true`）
    public let isDirectory: Bool
    /// 条目类型
    public let nodeType: FileEntryType
    /// 实际占用字节数
    public let allocatedBytes: UInt64
    /// 逻辑字节数
    public let logicalBytes: UInt64
    /// 文件数量
    public let fileCount: Int
    /// 扩展名分布直方图
    public let extensionHistogram: [String: Int]
    /// 子项样本名称列表（发送前会被压缩为结构化统计桶）
    public let sampleEntries: [String]
    /// 四时间维度元数据
    public let timestamps: TimestampSet
    /// Git 状态摘要
    public let gitStatusSummary: AIGitStatusSummary?
    /// 既有客户端本地规则/扫描器判定出的基础风险下限（默认保守为 `.r2`）
    public let baselineClientRisk: RiskLevel
    /// 是否已完成真实目标绑定验证（如 `lstat` / `FileIdentity` 核验）
    public let hasVerifiedTargetBinding: Bool
    /// 是否具备可信本地扫描证据
    public let hasTrustedEvidence: Bool
    /// 是否存在未知权限状态
    public let hasUnknownPermission: Bool
    /// 是否存在未知归属或未知驻留风险
    public let hasUnknownOwnershipOrResidency: Bool
    /// 是否存在不可信证据标记
    public let hasUntrustedEvidence: Bool

    /// 创建目标安全上下文（默认保守为未验证绑定、无足够可信证据且基础风险为 R2）。
    public init(
        rawPath: String,
        isDirectory: Bool = true,
        nodeType: FileEntryType = .directory,
        allocatedBytes: UInt64 = 0,
        logicalBytes: UInt64 = 0,
        fileCount: Int = 0,
        extensionHistogram: [String: Int] = [:],
        sampleEntries: [String] = [],
        timestamps: TimestampSet = TimestampSet(firstSeenAt: Date()),
        gitStatusSummary: AIGitStatusSummary? = nil,
        baselineClientRisk: RiskLevel = .r2,
        hasVerifiedTargetBinding: Bool = false,
        hasTrustedEvidence: Bool = false,
        hasUnknownPermission: Bool = false,
        hasUnknownOwnershipOrResidency: Bool = false,
        hasUntrustedEvidence: Bool = false
    ) {
        self.rawPath = rawPath
        self.isDirectory = isDirectory
        self.nodeType = nodeType
        self.allocatedBytes = allocatedBytes
        self.logicalBytes = logicalBytes
        self.fileCount = fileCount
        self.extensionHistogram = extensionHistogram
        self.sampleEntries = sampleEntries
        self.timestamps = timestamps
        self.gitStatusSummary = gitStatusSummary
        self.baselineClientRisk = baselineClientRisk
        self.hasVerifiedTargetBinding = hasVerifiedTargetBinding
        self.hasTrustedEvidence = hasTrustedEvidence
        self.hasUnknownPermission = hasUnknownPermission
        self.hasUnknownOwnershipOrResidency = hasUnknownOwnershipOrResidency
        self.hasUntrustedEvidence = hasUntrustedEvidence
    }
}

/// 经客户端“风险只升不降”门禁校验后的最终评估结果（与原始 `AITargetSafetyContext` 强绑定）。
public struct AIRiskGateEvaluation: Sendable, Hashable {
    /// 强绑定的目标安全上下文（含原始路径、基础风险与可信证据状态）
    public let targetContext: AITargetSafetyContext
    /// 经过强校验的原始 AI 响应
    public let response: AIResponseSchemaV1
    /// 结构化脱敏后的路径类别
    public let maskedPathCategory: String
    /// AI 模型原始建议风险等级
    public let suggestedRisk: RiskLevel
    /// 客户端本地事实计算出的最低风险基线
    public let clientMinimumRisk: RiskLevel
    /// 最终生效的风险等级（`max(suggestedRisk, clientMinimumRisk)`）
    public let effectiveRisk: RiskLevel
    /// 是否被客户端门禁强制提升过风险等级
    public let wasElevatedByClient: Bool
    /// 客户端强升风险的原因列表
    public let elevationReasons: [String]
    /// 命中的硬编码 Denylist 详情（若未命中则为 `nil`）
    public let denylistMatch: DenylistMatch?
}

/// 客户端硬性安全门禁：以既有客户端风险为下限，未知或缺乏可信证据时保守升档，绝不允许 AI 低估风险。
public enum AIRiskPolicyGate {
    /// 对 AI 响应执行客户端安全门禁覆写。
    public static func applyClientSafetyGate(
        response: AIResponseSchemaV1,
        targetContext: AITargetSafetyContext,
        denylist: HardcodedDenylist
    ) -> AIRiskGateEvaluation {
        // 0. 强制以既有客户端基础风险为下限
        var clientMinimumRisk: RiskLevel = targetContext.baselineClientRisk
        var reasons: [String] = []
        if targetContext.baselineClientRisk > response.suggestedRisk {
            reasons.append("已继承既有客户端基础风险下限 \(targetContext.baselineClientRisk.rawValue)")
        }

        // 1. 缺可信证据、未完成真实目标绑定、未知权限或未知驻留 -> 保守至少强制升为 R2
        let lacksTrustedBasis = !targetContext.hasVerifiedTargetBinding
            || !targetContext.hasTrustedEvidence
            || targetContext.hasUnknownPermission
            || targetContext.hasUnknownOwnershipOrResidency
            || targetContext.hasUntrustedEvidence
        if lacksTrustedBasis {
            clientMinimumRisk = clientMinimumRisk.elevated(to: .r2)
            reasons.append("目标尚未完成真实绑定验证或缺少可信本地证据，保守禁止低于 R2 的低风险评级")
        }

        // 2. 脏 Git Worktree 或存在未推送提交 -> 至少强制升为 R3
        if let git = targetContext.gitStatusSummary, git.isDirty || git.hasUnpushedCommits {
            clientMinimumRisk = clientMinimumRisk.elevated(to: .r3)
            var gitFlags: [String] = []
            if git.isDirty { gitFlags.append("存在未提交修改") }
            if git.hasUnpushedCommits { gitFlags.append("存在未推送提交") }
            reasons.append("Git 工作区状态受保护（\(gitFlags.joined(separator: "、"))）")
        }

        // 3. 命中硬编码 Denylist 或保护子树 -> 强制升为 R4
        let denylistHit = denylist.match(path: targetContext.rawPath, isDirectory: targetContext.isDirectory)
        if let hit = denylistHit {
            clientMinimumRisk = clientMinimumRisk.elevated(to: .r4)
            reasons.append("命中硬编码 Denylist 保护规则（\(hit.matchedRule)）")
        }

        let effectiveRisk = response.suggestedRisk.elevated(to: clientMinimumRisk)
        let wasElevated = effectiveRisk > response.suggestedRisk
        let home = denylist.homeDirectory ?? FileManager.default.homeDirectoryForCurrentUser.path
        let maskedCategory = (try? ProtocolV1Codec.classifyAndMaskPath(targetContext.rawPath, homeDirectory: home).rawValue)
            ?? AIPathCategory.userSubdirectory.rawValue

        return AIRiskGateEvaluation(
            targetContext: targetContext,
            response: response,
            maskedPathCategory: maskedCategory,
            suggestedRisk: response.suggestedRisk,
            clientMinimumRisk: clientMinimumRisk,
            effectiveRisk: effectiveRisk,
            wasElevatedByClient: wasElevated,
            elevationReasons: reasons,
            denylistMatch: denylistHit
        )
    }
}
