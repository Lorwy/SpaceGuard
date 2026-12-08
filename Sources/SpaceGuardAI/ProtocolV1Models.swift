import Foundation
import SpaceGuardCore

/// 端内 AI 解释器运行模式（默认为 `.off`，完全零打扰）。
public enum AIProviderMode: String, Sendable, Hashable, Codable, CaseIterable {
    /// 关闭状态（默认）：不发起任何请求，不触发网络或模型推理
    case off
    /// 本地模式：对接本机 Ollama / LM Studio 等 OpenAI 兼容端点，无需 API Key
    case local
    /// 远端模式：对接自定义 OpenAI 兼容端点，密钥仅通过 Keychain 引用托管
    case remote
}

/// Protocol v1 支持的交互语言标识，跟随当前界面语言。
public enum AILocale: String, Sendable, Hashable, Codable, CaseIterable {
    /// 简体中文
    case zhHans = "zh-Hans"
    /// 英文
    case en = "en"
}

/// 结构化路径类别标签（用于彻底脱敏，绝不向模型发送真实个人目录名、项目名或仓库名）。
public enum AIPathCategory: String, Sendable, Hashable, Codable, CaseIterable {
    case userLibraryCache = "~/Library/Caches/<bucket>"
    case userLibraryLogs = "~/Library/Logs/<bucket>"
    case userLibraryContainer = "~/Library/Containers/<bucket>"
    case userAgentWorkspace = "~/.agent/<workspace>"
    case userDevBuildArtifact = "~/Projects/<dev_build>"
    case userSubdirectory = "~/<user_subdirectory>"
    case systemOrRootLocation = "/<system_location>"
}

/// 端内 AI 提供方配置（不含明文密钥，仅保留 Keychain 账户引用）。
public struct AIProviderConfiguration: Sendable, Hashable, Codable {
    /// 运行模式（默认 `.off`）
    public let mode: AIProviderMode
    /// 服务端点 URL（本地如 `http://127.0.0.1:11434/v1/chat/completions`）
    public let endpointURL: URL?
    /// 模型名称
    public let modelName: String
    /// 远端模式在 Keychain 中托管密钥的账户标识（严禁存放明文 API Key）
    public let keychainAccount: String?
    /// 请求超时时间（秒）：默认本地 30 秒、远端 15 秒
    public let timeoutSeconds: TimeInterval

    /// 默认停用配置（`mode = .off`）
    public static let disabled = AIProviderConfiguration(
        mode: .off,
        endpointURL: nil,
        modelName: "",
        keychainAccount: nil,
        timeoutSeconds: 30
    )

    /// 初始化 AI 提供方配置。
    public init(
        mode: AIProviderMode = .off,
        endpointURL: URL? = nil,
        modelName: String = "",
        keychainAccount: String? = nil,
        timeoutSeconds: TimeInterval? = nil
    ) {
        self.mode = mode
        self.endpointURL = endpointURL
        self.modelName = modelName.trimmingCharacters(in: .whitespacesAndNewlines)
        self.keychainAccount = keychainAccount?.trimmingCharacters(in: .whitespacesAndNewlines)
        let defaultTimeout: TimeInterval = (mode == .remote) ? 15 : 30
        if let timeoutSeconds, timeoutSeconds > 0 {
            self.timeoutSeconds = timeoutSeconds
        } else {
            self.timeoutSeconds = defaultTimeout
        }
    }
}

/// 端内 AI 解释器结构化错误域（对外统一使用本地固定脱敏文案，严禁透传上游原始错误或路径片段）。
public enum AIInterpreterError: Error, Sendable, Hashable, LocalizedError {
    /// AI 解释器处于关闭状态或配置不完整
    case disabledOrUnconfigured(reason: String)
    /// 尚未获得用户显式授权，或授权快照与当前请求/端点/配置代次不匹配
    case consentRequired
    /// 输入路径无法安全脱敏或包含非法字符
    case invalidInputPath(reason: String)
    /// 响应 JSON 非法、字段缺失、枚举越界或 Schema 版本不匹配
    case invalidResponseJSON(reason: String)
    /// 请求超时
    case timeout(seconds: TimeInterval)
    /// 传输层网络或端点连接失败
    case networkFailure(reason: String)
    /// 安全门禁策略阻断
    case policyBlocked(reason: String)

    /// 面向界面诊断与日志的本地固定脱敏错误说明（不含任何个人路径或上游原始响应文本）。
    public var errorDescription: String? {
        switch self {
        case .disabledOrUnconfigured:
            return "AI 解释器未启用或配置不完整。"
        case .consentRequired:
            return "必须由用户基于当前预览与端点配置显式授权后才可继续。"
        case .invalidInputPath:
            return "输入路径不符合脱敏校验规则，已拒绝构建请求。"
        case .invalidResponseJSON:
            return "模型响应不符合 Protocol v1 强校验结构。"
        case let .timeout(seconds):
            return "AI 请求超时（\(Int(seconds)) 秒）。"
        case .networkFailure:
            return "AI 传输失败，请检查本地或远端服务连通性。"
        case let .policyBlocked(reason):
            return "安全策略已阻断操作：\(reason)"
        }
    }
}

/// 脱敏后的 Git 状态摘要（仅传递布尔状态，绝不传递分支名、仓库名或文件内容）。
public struct AIGitStatusSummary: Sendable, Codable, Hashable {
    /// 是否为 Git 仓库或 Worktree
    public let isGitRepository: Bool
    /// 是否存在未提交更改（脏工作区）
    public let isDirty: Bool
    /// 是否存在尚未推送至远端的本地提交
    public let hasUnpushedCommits: Bool

    /// 创建脱敏 Git 状态摘要。
    public init(
        isGitRepository: Bool,
        isDirty: Bool,
        hasUnpushedCommits: Bool
    ) {
        self.isGitRepository = isGitRepository
        self.isDirty = isDirty
        self.hasUnpushedCommits = hasUnpushedCommits
    }
}

/// Protocol v1 标准脱敏请求信封：仅使用有界结构化类别与粗粒度统计，`fileContentsRead` 恒为 `false`。
public struct AIRequestEnvelopeV1: Sendable, Codable, Hashable {
    /// 协议版本号（固定为 `"1.0"`）
    public let protocolVersion: String
    /// 当前界面语言
    public let locale: AILocale
    /// 结构化脱敏路径类别（绝不含用户真实目录名、项目名或仓库名）
    public let maskedPath: String
    /// 文件系统条目类型
    public let nodeType: FileEntryType
    /// 实际占用磁盘字节数
    public let allocatedBytes: UInt64
    /// 逻辑字节数
    public let logicalBytes: UInt64
    /// 包含的文件数量
    public let fileCount: Int
    /// 受控有界扩展名分布统计（仅保留受控扩展名桶与 `other`）
    public let extensionHistogram: [String: Int]
    /// 有界结构化条目类别统计（最多 20 项，绝不含真实文件名）
    public let sampleEntries: [String]
    /// 四时间维度元数据
    public let timestamps: TimestampSet
    /// 脱敏 Git 状态摘要（仅布尔标志）
    public let gitStatusSummary: AIGitStatusSummary?
    /// 硬编码声明：是否读取过任何文件内容（恒为 `false`）
    public let fileContentsRead: Bool

    /// 内部构建入口，确保经由结构化脱敏校验后创建。
    init(
        locale: AILocale,
        maskedPath: String,
        nodeType: FileEntryType,
        allocatedBytes: UInt64,
        logicalBytes: UInt64,
        fileCount: Int,
        extensionHistogram: [String: Int],
        sampleEntries: [String],
        timestamps: TimestampSet,
        gitStatusSummary: AIGitStatusSummary?
    ) {
        self.protocolVersion = "1.0"
        self.locale = locale
        self.maskedPath = maskedPath
        self.nodeType = nodeType
        self.allocatedBytes = allocatedBytes
        self.logicalBytes = logicalBytes
        self.fileCount = fileCount
        self.extensionHistogram = extensionHistogram
        self.sampleEntries = sampleEntries
        self.timestamps = timestamps
        self.gitStatusSummary = gitStatusSummary
        self.fileContentsRead = false
    }

    private enum CodingKeys: String, CodingKey {
        case protocolVersion
        case locale
        case maskedPath
        case nodeType
        case allocatedBytes
        case logicalBytes
        case fileCount
        case extensionHistogram
        case sampleEntries
        case timestamps
        case gitStatusSummary
        case fileContentsRead
    }

    /// 自定义解码以强校验 `protocolVersion == "1.0"`、`sampleEntries.count <= 20` 与 `fileContentsRead == false`。
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let version = try container.decode(String.self, forKey: .protocolVersion)
        guard version == "1.0" else {
            throw DecodingError.dataCorruptedError(
                forKey: .protocolVersion,
                in: container,
                debugDescription: "protocolVersion 必须为 1.0"
            )
        }
        let readFlag = try container.decode(Bool.self, forKey: .fileContentsRead)
        guard readFlag == false else {
            throw DecodingError.dataCorruptedError(
                forKey: .fileContentsRead,
                in: container,
                debugDescription: "fileContentsRead 必须恒为 false"
            )
        }
        let entries = try container.decode([String].self, forKey: .sampleEntries)
        guard entries.count <= 20 else {
            throw DecodingError.dataCorruptedError(
                forKey: .sampleEntries,
                in: container,
                debugDescription: "sampleEntries 不得超过 20 项"
            )
        }

        self.protocolVersion = version
        self.locale = try container.decode(AILocale.self, forKey: .locale)
        self.maskedPath = try container.decode(String.self, forKey: .maskedPath)
        self.nodeType = try container.decode(FileEntryType.self, forKey: .nodeType)
        self.allocatedBytes = try container.decode(UInt64.self, forKey: .allocatedBytes)
        self.logicalBytes = try container.decode(UInt64.self, forKey: .logicalBytes)
        self.fileCount = try container.decode(Int.self, forKey: .fileCount)
        self.extensionHistogram = try container.decode([String: Int].self, forKey: .extensionHistogram)
        self.sampleEntries = entries
        self.timestamps = try container.decode(TimestampSet.self, forKey: .timestamps)
        self.gitStatusSummary = try container.decodeIfPresent(AIGitStatusSummary.self, forKey: .gitStatusSummary)
        self.fileContentsRead = false
    }
}

/// Protocol v1 响应语义分类枚举。
public enum AICategoryV1: String, Sendable, Hashable, Codable, CaseIterable {
    case cache = "cache"
    case devBuild = "dev_build"
    case agentSandbox = "agent_sandbox"
    case modelWeights = "model_weights"
    case userData = "user_data"
    case unknown = "unknown"
}

/// Protocol v1 响应建议动作枚举。
public enum AIRecommendedActionV1: String, Sendable, Hashable, Codable, CaseIterable {
    case keep = "keep"
    case trashCandidate = "trash_candidate"
    case inspectManually = "inspect_manually"
    case useOfficialTool = "use_official_tool"
}

/// Protocol v1 强校验响应结构（严格校验 `schemaVersion == "1.0"` 与 `confidence` 范围 `0...1`）。
public struct AIResponseSchemaV1: Sendable, Codable, Hashable {
    /// 响应 Schema 版本（必须为 `"1.0"`）
    public let schemaVersion: String
    /// 推断归属应用或工具名称
    public let ownerApp: String
    /// 推断目录/文件语义类别
    public let category: AICategoryV1
    /// 用途说明
    public let purpose: String
    /// 删除后果说明
    public let deleteConsequence: String
    /// 模型建议风险等级（将由客户端只升不降门禁进一步约束）
    public let suggestedRisk: RiskLevel
    /// 置信度（严格限定在 `0.0...1.0`）
    public let confidence: Double
    /// 建议处理方式
    public let recommendedAction: AIRecommendedActionV1
    /// 推断依据列表（可选）
    public let evidenceBasis: [String]

    /// 初始化并校验 Protocol v1 响应模型。
    public init(
        schemaVersion: String = "1.0",
        ownerApp: String,
        category: AICategoryV1,
        purpose: String,
        deleteConsequence: String,
        suggestedRisk: RiskLevel,
        confidence: Double,
        recommendedAction: AIRecommendedActionV1,
        evidenceBasis: [String] = []
    ) throws {
        guard schemaVersion == "1.0" else {
            throw AIInterpreterError.invalidResponseJSON(reason: "schemaVersion 不匹配")
        }
        let trimmedOwner = ownerApp.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedPurpose = purpose.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedConsequence = deleteConsequence.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedOwner.isEmpty, !trimmedPurpose.isEmpty, !trimmedConsequence.isEmpty else {
            throw AIInterpreterError.invalidResponseJSON(reason: "必填说明字段为空")
        }
        guard confidence.isFinite, (0.0...1.0).contains(confidence) else {
            throw AIInterpreterError.invalidResponseJSON(reason: "confidence 越界")
        }

        self.schemaVersion = schemaVersion
        self.ownerApp = trimmedOwner
        self.category = category
        self.purpose = trimmedPurpose
        self.deleteConsequence = trimmedConsequence
        self.suggestedRisk = suggestedRisk
        self.confidence = confidence
        self.recommendedAction = recommendedAction
        self.evidenceBasis = evidenceBasis
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case ownerApp
        case category
        case purpose
        case deleteConsequence
        case suggestedRisk
        case confidence
        case recommendedAction
        case evidenceBasis
    }

    /// 严格解码并校验所有必填字段、枚举值、版本号与置信度区间。
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let version = try container.decode(String.self, forKey: .schemaVersion)
        let owner = try container.decode(String.self, forKey: .ownerApp)
        let category = try container.decode(AICategoryV1.self, forKey: .category)
        let purpose = try container.decode(String.self, forKey: .purpose)
        let consequence = try container.decode(String.self, forKey: .deleteConsequence)
        let risk = try container.decode(RiskLevel.self, forKey: .suggestedRisk)
        let confidence = try container.decode(Double.self, forKey: .confidence)
        let action = try container.decode(AIRecommendedActionV1.self, forKey: .recommendedAction)
        let basis = try container.decodeIfPresent([String].self, forKey: .evidenceBasis) ?? []

        do {
            try self.init(
                schemaVersion: version,
                ownerApp: owner,
                category: category,
                purpose: purpose,
                deleteConsequence: consequence,
                suggestedRisk: risk,
                confidence: confidence,
                recommendedAction: action,
                evidenceBasis: basis
            )
        } catch let error as AIInterpreterError {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(codingPath: decoder.codingPath, debugDescription: error.localizedDescription)
            )
        }
    }
}
