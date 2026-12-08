import SpaceGuardCore

public enum RuleScanCoverage: String, Sendable, Equatable {
    case complete, partial, unknown
}

public enum RuleResidency: String, Sendable, Equatable {
    case local, dataless, unknown
}

/// 再生性和共享状态来自可信观察或领域证明，不从目录名或规则自述推导。
public enum RuleRegeneration: String, Sendable, Equatable {
    case confirmedRegenerable, notRegenerable, unknown
}

public enum RuleOwnership: String, Sendable, Equatable {
    case confirmedExclusive, shared, unknown
}

/// 扫描事实由调用方注入。引擎从不尝试解析磁盘路径、探测权限或读取文件。
public struct RuleObservation: Sendable, Equatable {
    public let path: String
    public let verifiedPath: String?
    public let fileType: FileEntryType
    public let permission: PermissionState
    public let coverage: RuleScanCoverage
    public let residency: RuleResidency
    public let regeneration: RuleRegeneration
    public let ownership: RuleOwnership
    public let minimumRisk: RiskLevel?

    public init(
        path: String, verifiedPath: String? = nil, fileType: FileEntryType,
        permission: PermissionState = .unknown, coverage: RuleScanCoverage = .unknown,
        residency: RuleResidency = .unknown, regeneration: RuleRegeneration = .unknown,
        ownership: RuleOwnership = .unknown, minimumRisk: RiskLevel? = nil
    ) {
        self.path = path
        self.verifiedPath = verifiedPath
        self.fileType = fileType
        self.permission = permission
        self.coverage = coverage
        self.residency = residency
        self.regeneration = regeneration
        self.ownership = ownership
        self.minimumRisk = minimumRisk
    }
}

/// 分类、只读和不确定状态与风险数字分别表达；分类不构成操作许可。
public enum RuleDisposition: String, Sendable, Equatable {
    case protected, readOnly, unmatched, needsEvidence, candidate
}

public enum RuleDecisionReason: String, Sendable, Equatable {
    case invalidPath, denylist, protectedRisk, readOnlyRule, protectedPermission, cloudPlaceholder, sharedOwnership
    case incompleteCoverage, permissionUnconfirmed, residencyUnknown, pathUnconfirmed, fileTypeUnconfirmed
    case regenerationUnconfirmed, ownershipUnconfirmed, ruleDisagreement, outsideKnownCacheLocation
}

public struct RuleMatchEvidence: Sendable, Equatable {
    public let source: RuleSource
    public let rule: CleanupRuleDefinition
}

public struct RuleClassification: Sendable, Equatable {
    public let disposition: RuleDisposition
    /// 最终分类门禁；只读结果固定为 R0，受保护结果固定为 R4。
    public let effectiveRisk: RiskLevel?
    /// 原始观察与命中规则的最高风险，供解释保留，不替代最终分类门禁。
    public let highestEvidenceRisk: RiskLevel?
    public let defaultSelected: Bool
    /// 第一条为显示所用规则；其余命中仍参与风险上调与默认勾选判定。
    public let matches: [RuleMatchEvidence]
    public let reasons: [RuleDecisionReason]
    public let protection: DenylistMatch?
}
