import Foundation
import SpaceGuardCore

/// 待解释目标的安全上下文（由本地扫描器与 Git 探测事实提供）。
public struct AITargetSafetyContext: Sendable, Hashable {
    /// 原始目标路径（仅用于本地 Denylist 匹配与脱敏构建，绝不直接发送给远端 AI）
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
    /// 子项样本名称列表
    public let sampleEntries: [String]
    /// 四时间维度元数据
    public let timestamps: TimestampSet
    /// Git 状态摘要
    public let gitStatusSummary: AIGitStatusSummary?
    /// 是否存在未知权限状态
    public let hasUnknownPermission: Bool
    /// 是否存在未知归属或未知驻留风险
    public let hasUnknownOwnershipOrResidency: Bool
    /// 是否存在不可信证据
    public let hasUntrustedEvidence: Bool

    /// 创建目标安全上下文。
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
        self.hasUnknownPermission = hasUnknownPermission
        self.hasUnknownOwnershipOrResidency = hasUnknownOwnershipOrResidency
        self.hasUntrustedEvidence = hasUntrustedEvidence
    }
}

/// 经客户端“风险只升不降”门禁校验后的最终评估结果。
public struct AIRiskGateEvaluation: Sendable, Hashable {
    /// 经过强校验的原始 AI 响应
    public let response: AIResponseSchemaV1
    /// 脱敏后路径
    public let maskedPath: String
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

/// 客户端硬性安全门禁：强制执行“风险只升不降”，忽略 AI 对高危路径的低估。
public enum AIRiskPolicyGate {
    /// 对 AI 响应执行客户端安全门禁覆写。
    /// - Parameters:
    ///   - response: 通过 Schema v1 强校验的 AI 响应。
    ///   - targetContext: 本地目标安全上下文。
    ///   - denylist: 硬编码不可删保护路径清单。
    /// - Returns: 覆写后的完整安全评估结果。
    public static func applyClientSafetyGate(
        response: AIResponseSchemaV1,
        targetContext: AITargetSafetyContext,
        denylist: HardcodedDenylist
    ) -> AIRiskGateEvaluation {
        var clientMinimumRisk: RiskLevel = .r0
        var reasons: [String] = []

        // 1. 命中硬编码 Denylist 或保护子树 -> 强制升为 R4（绝不允许模型低估）
        let denylistHit = denylist.match(path: targetContext.rawPath, isDirectory: targetContext.isDirectory)
        if let hit = denylistHit {
            clientMinimumRisk = clientMinimumRisk.elevated(to: .r4)
            reasons.append("命中硬编码 Denylist 保护规则（\(hit.matchedRule)）：\(hit.reason)")
        }

        // 2. 脏 Git Worktree 或存在未推送提交 -> 至少强制升为 R3
        if let git = targetContext.gitStatusSummary, git.isDirty || git.hasUnpushedCommits {
            clientMinimumRisk = clientMinimumRisk.elevated(to: .r3)
            var gitFlags: [String] = []
            if git.isDirty { gitFlags.append("存在未提交修改") }
            if git.hasUnpushedCommits { gitFlags.append("存在未推送提交") }
            reasons.append("Git 工作区状态受保护（\(gitFlags.joined(separator: "、"))）")
        }

        // 3. 未知权限 / 未知驻留 / 不可信证据 -> 至少强制升为 R2
        if targetContext.hasUnknownPermission || targetContext.hasUnknownOwnershipOrResidency || targetContext.hasUntrustedEvidence {
            clientMinimumRisk = clientMinimumRisk.elevated(to: .r2)
            reasons.append("存在未知权限、未知归属驻留或不可信证据，禁止高置信自动清理")
        }

        let effectiveRisk = response.suggestedRisk.elevated(to: clientMinimumRisk)
        let wasElevated = effectiveRisk > response.suggestedRisk
        let home = denylist.homeDirectory ?? FileManager.default.homeDirectoryForCurrentUser.path
        let masked = (try? ProtocolV1Codec.maskAndValidatePath(targetContext.rawPath, homeDirectory: home)) ?? targetContext.rawPath

        return AIRiskGateEvaluation(
            response: response,
            maskedPath: masked,
            suggestedRisk: response.suggestedRisk,
            clientMinimumRisk: clientMinimumRisk,
            effectiveRisk: effectiveRisk,
            wasElevatedByClient: wasElevated,
            elevationReasons: reasons,
            denylistMatch: denylistHit
        )
    }
}
