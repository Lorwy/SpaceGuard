import Foundation
import SpaceGuardCore

public enum RuleSource: String, Sendable, Equatable {
    case builtIn, ota, local

    var priority: Int {
        switch self {
        case .builtIn: 0
        case .ota: 1
        case .local: 2
        }
    }
}

public enum RuleCategory: String, Sendable, Equatable {
    case cache, userData, maintenance
}

public enum RuleScope: String, Sendable, Equatable {
    case exact, children, descendants

    func includes(distance: Int) -> Bool {
        switch self {
        case .exact: distance == 0
        case .children: distance == 1
        case .descendants: distance > 0
        }
    }
}

public enum RuleEntryType: String, Sendable, Equatable {
    case regularFile, directory, any

    func includes(_ fileType: FileEntryType) -> Bool {
        switch self {
        case .any: true
        case .regularFile: fileType == .regularFile
        case .directory: fileType == .directory
        }
    }
}

/// 显式路径、范围和条目类型是唯三支持的选择条件；不解释通配符或表达式。
public struct RuleSelector: Sendable, Equatable {
    public let path: String
    public let scope: RuleScope
    public let entryType: RuleEntryType
}

/// 规则文案和再生声明只用于解释；不能独立证明实际条目安全。
public struct CleanupRuleDefinition: Sendable, Equatable {
    public let id: String
    public let schemaVersion: Int
    public let packVersion: String
    public let title: [String: String]
    public let notes: [String: String]
    public let owner: String?
    public let category: RuleCategory
    public let match: RuleSelector
    public let regenerable: Bool
    public let risk: RiskLevel
    public let defaultSelected: Bool
}

/// 只接受已解析的声明式数据。规则来源由调用方提供，不由 JSON 自行声明。
/// .ota 只标记来源，不表示验签或激活；对应工作不在规则引擎内。
public struct DeclarativeRulePack: Sendable, Equatable {
    public let source: RuleSource
    public let schemaVersion: Int
    public let packVersion: String
    public let rules: [CleanupRuleDefinition]
}
