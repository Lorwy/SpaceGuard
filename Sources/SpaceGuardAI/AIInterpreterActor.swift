import CryptoKit
import Foundation
import SpaceGuardCore

/// AI 传输层注入协议：阶段稿通过此协议隔离真实网络请求，默认使用停用适配器 `DisabledAITransport`。
public protocol AITransporting: Sendable {
    /// 发送 Protocol v1 脱敏请求信封 JSON 并返回模型响应 JSON 数据。
    func send(requestData: Data, configuration: AIProviderConfiguration) async throws -> Data

    /// 检测配置端点连通性。
    func checkConnectivity(configuration: AIProviderConfiguration) async throws
}

/// 默认停用的只读拒绝传输适配器：确保未配置或未注入真实传输层时零联网、零 API 消耗。
public struct DisabledAITransport: AITransporting {
    /// 创建默认停用传输适配器。
    public init() {}

    public func send(requestData: Data, configuration: AIProviderConfiguration) async throws -> Data {
        throw AIInterpreterError.disabledOrUnconfigured(reason: "默认停用传输适配器未启用外部通信")
    }

    public func checkConnectivity(configuration: AIProviderConfiguration) async throws {
        throw AIInterpreterError.disabledOrUnconfigured(reason: "默认停用传输适配器未启用外部通信")
    }
}

/// Keychain 密钥托管注入协议：阶段稿不读写系统真实 Keychain，测试与默认实现使用内存替身。
public protocol AIKeychainStoring: Sendable {
    /// 读取指定账户的托管密钥。
    func readSecret(account: String) async throws -> String?
    /// 保存指定账户的托管密钥。
    func saveSecret(_ secret: String, account: String) async throws
    /// 删除指定账户的托管密钥。
    func deleteSecret(account: String) async throws
}

/// 内存态 Keychain 替身（严禁在阶段稿测试中读写系统真实 Keychain）。
public actor InMemoryAIKeychainStore: AIKeychainStoring {
    private var storage: [String: String] = [:]

    /// 创建内存态 Keychain 存储替身。
    public init(initialSecrets: [String: String] = [:]) {
        self.storage = initialSecrets
    }

    public func readSecret(account: String) async throws -> String? {
        storage[account]
    }

    public func saveSecret(_ secret: String, account: String) async throws {
        storage[account] = secret
    }

    public func deleteSecret(account: String) async throws {
        storage.removeValue(forKey: account)
    }
}

/// 绑定请求内容摘要、目标端点与配置代次的用户显式授权凭证。
public struct AIUserConsentGrant: Sendable, Hashable {
    /// 用户确认时所见请求信封规范化 JSON 的 SHA-256 十六进制摘要
    public let envelopeSHA256: String
    /// 用户确认时锁定的运行模式
    public let mode: AIProviderMode
    /// 用户确认时锁定的目标端点 URL
    public let endpointURL: URL?
    /// 用户确认时锁定的配置代次
    public let configurationGeneration: UInt64

    /// 创建强绑定的用户授权凭证。
    public init(
        envelopeSHA256: String,
        mode: AIProviderMode,
        endpointURL: URL?,
        configurationGeneration: UInt64
    ) {
        self.envelopeSHA256 = envelopeSHA256
        self.mode = mode
        self.endpointURL = endpointURL
        self.configurationGeneration = configurationGeneration
    }
}

/// 发送前准备好的脱敏请求预览快照（预览展示文本与实际发送字节序列来自同一份 `canonicalRequestData`）。
public struct AIPreparedRequestPreview: Sendable, Hashable {
    /// 强绑定的目标安全上下文
    public let targetContext: AITargetSafetyContext
    /// 界面语言
    public let locale: AILocale
    /// 结构化脱敏请求信封
    public let envelope: AIRequestEnvelopeV1
    /// 与实际发送完全一致的规范化 UTF-8 JSON 字节序列
    public let canonicalRequestData: Data
    /// 面向界面折叠预览的 JSON 文本（直接由 `canonicalRequestData` 解码为 UTF-8 字符串）
    public let jsonPreview: String
    /// `canonicalRequestData` 的 SHA-256 摘要
    public let envelopeSHA256: String
    /// 生成本预览时的配置代次
    public let configurationGeneration: UInt64
    /// 生成本预览时的运行模式
    public let mode: AIProviderMode
    /// 生成本预览时的端点 URL
    public let endpointURL: URL?

    /// 基于当前预览快照签发强绑定的用户授权凭证。
    public func issueConsentGrant() -> AIUserConsentGrant {
        AIUserConsentGrant(
            envelopeSHA256: envelopeSHA256,
            mode: mode,
            endpointURL: endpointURL,
            configurationGeneration: configurationGeneration
        )
    }
}

/// 连通性诊断状态（严格区分未配置/关闭、未授权、超时、JSON 异常、传输错误与成功；均使用固定脱敏文案）。
public enum AIConnectivityDiagnostic: Sendable, Equatable {
    /// 未启用或配置不完整
    case disabledOrUnconfigured(String)
    /// 诊断未获用户显式授权或配置代次已失效
    case consentRequired(String)
    /// 连通性正常
    case connected(String)
    /// 请求超时
    case timeout(TimeInterval)
    /// 响应 JSON 校验失败
    case invalidJSON(String)
    /// 传输或网络异常
    case networkFailure(String)
}

/// 端内 AI 解释器并发执行 Actor：默认关闭（`mode = .off`），强制预览、授权、端点与配置代次四重强绑定。
public actor AIInterpreterActor {
    private var configuration: AIProviderConfiguration
    private var configurationGeneration: UInt64 = 1
    private let transport: any AITransporting
    private let keychain: any AIKeychainStoring
    private let denylist: HardcodedDenylist

    /// 初始化端内 AI 解释器 Actor。
    public init(
        configuration: AIProviderConfiguration = .disabled,
        transport: any AITransporting = DisabledAITransport(),
        keychain: any AIKeychainStoring = InMemoryAIKeychainStore(),
        denylist: HardcodedDenylist = HardcodedDenylist()
    ) {
        self.configuration = configuration
        self.transport = transport
        self.keychain = keychain
        self.denylist = denylist
    }

    /// 读取当前提供方配置及其代次。
    public func currentConfigurationState() -> (configuration: AIProviderConfiguration, generation: UInt64) {
        (configuration, configurationGeneration)
    }

    /// 读取当前提供方配置。
    public func currentConfiguration() -> AIProviderConfiguration {
        configuration
    }

    /// 更新提供方配置并递增配置代次，自动使旧代次下的授权失效。
    @discardableResult
    public func updateConfiguration(_ newConfiguration: AIProviderConfiguration) -> UInt64 {
        configuration = newConfiguration
        configurationGeneration &+= 1
        return configurationGeneration
    }

    /// 生成发送前脱敏请求预览快照（预览与发送使用同一份 `canonicalRequestData`）。
    public func previewRequestEnvelope(
        for target: AITargetSafetyContext,
        locale: AILocale,
        homeDirectory: String? = nil
    ) throws -> AIPreparedRequestPreview {
        let resolvedHome = homeDirectory ?? denylist.homeDirectory ?? FileManager.default.homeDirectoryForCurrentUser.path
        let envelope = try ProtocolV1Codec.buildRequestEnvelope(
            rawPath: target.rawPath,
            homeDirectory: resolvedHome,
            locale: locale,
            nodeType: target.nodeType,
            allocatedBytes: target.allocatedBytes,
            logicalBytes: target.logicalBytes,
            fileCount: target.fileCount,
            extensionHistogram: target.extensionHistogram,
            sampleEntries: target.sampleEntries,
            timestamps: target.timestamps,
            gitStatusSummary: target.gitStatusSummary
        )
        let canonicalData = try ProtocolV1Codec.encodeRequestEnvelope(envelope, prettyPrinted: true)
        guard let previewString = String(data: canonicalData, encoding: .utf8) else {
            throw AIInterpreterError.invalidResponseJSON(reason: "请求编码失败")
        }
        let digest = Self.sha256Hex(canonicalData)

        return AIPreparedRequestPreview(
            targetContext: target,
            locale: locale,
            envelope: envelope,
            canonicalRequestData: canonicalData,
            jsonPreview: previewString,
            envelopeSHA256: digest,
            configurationGeneration: configurationGeneration,
            mode: configuration.mode,
            endpointURL: configuration.endpointURL
        )
    }

    /// 独立授权的连通性诊断：必须显式传入 `consentGranted: true`，且可绑定期望配置代次防跨异步漂移。
    public func diagnoseConnectivity(
        consentGranted: Bool,
        expectedGeneration: UInt64? = nil
    ) async -> AIConnectivityDiagnostic {
        guard consentGranted else {
            return .consentRequired("连通性诊断需用户显式授权后才可触发。")
        }
        if let expectedGeneration, expectedGeneration != configurationGeneration {
            return .consentRequired("配置已变更，请重新确认后再执行连通性诊断。")
        }

        let snapshotConfig = configuration
        let snapshotGeneration = configurationGeneration

        do {
            try await validateActiveConfiguration(snapshotConfig)
            guard snapshotGeneration == configurationGeneration else {
                return .consentRequired("诊断期间配置已变更，已中止旧配置检查。")
            }
            try await transport.checkConnectivity(configuration: snapshotConfig)
            return .connected("端点连通性检查通过（模式：\(snapshotConfig.mode.rawValue)）")
        } catch let error as AIInterpreterError {
            return mapDiagnostic(from: error)
        } catch {
            return .networkFailure("连通性检查失败，请确认本地或远端服务可用。")
        }
    }

    /// 解释陌生路径元数据：强制校验证书代次、端点、请求内容 SHA-256 与当前目标完全一致后才可发送。
    public func explain(
        preparedPreview: AIPreparedRequestPreview,
        consentGrant: AIUserConsentGrant,
        homeDirectory: String? = nil
    ) async throws -> AIRiskGateEvaluation {
        let snapshotConfig = configuration
        let snapshotGeneration = configurationGeneration

        // 1. 校验配置代次、模式与目标端点与用户授权时完全一致
        guard consentGrant.configurationGeneration == snapshotGeneration,
              preparedPreview.configurationGeneration == snapshotGeneration,
              consentGrant.mode == snapshotConfig.mode,
              consentGrant.endpointURL == snapshotConfig.endpointURL,
              preparedPreview.mode == snapshotConfig.mode,
              preparedPreview.endpointURL == snapshotConfig.endpointURL else {
            throw AIInterpreterError.consentRequired
        }

        // 2. 校验配置完整性（关闭或缺少端点/模型/密钥时拒绝）
        try await validateActiveConfiguration(snapshotConfig)

        // 3. 重新规范化目标并核对 SHA-256，确保用户确认的内容与实际发送字节逐比特一致
        let recomputedPreview = try previewRequestEnvelope(
            for: preparedPreview.targetContext,
            locale: preparedPreview.locale,
            homeDirectory: homeDirectory
        )
        guard recomputedPreview.envelopeSHA256 == preparedPreview.envelopeSHA256,
              consentGrant.envelopeSHA256 == preparedPreview.envelopeSHA256 else {
            throw AIInterpreterError.consentRequired
        }

        // 4. 再次校验跨异步 `await` 后配置代次仍未发生漂移
        guard snapshotGeneration == configurationGeneration else {
            throw AIInterpreterError.consentRequired
        }

        let responseData: Data
        do {
            responseData = try await transport.send(
                requestData: preparedPreview.canonicalRequestData,
                configuration: snapshotConfig
            )
        } catch let error as AIInterpreterError {
            throw normalizePublicError(error)
        } catch is CancellationError {
            throw AIInterpreterError.timeout(seconds: snapshotConfig.timeoutSeconds)
        } catch {
            // 严禁透传上游原始错误文本，统一返回本地固定脱敏文案
            throw AIInterpreterError.networkFailure(reason: "传输请求失败")
        }

        let decodedResponse = try ProtocolV1Codec.decodeResponse(responseData)
        return AIRiskPolicyGate.applyClientSafetyGate(
            response: decodedResponse,
            targetContext: preparedPreview.targetContext,
            denylist: denylist
        )
    }

    private func validateActiveConfiguration(_ config: AIProviderConfiguration) async throws {
        guard config.mode != .off else {
            throw AIInterpreterError.disabledOrUnconfigured(reason: "当前模式为关闭")
        }
        guard config.endpointURL != nil else {
            throw AIInterpreterError.disabledOrUnconfigured(reason: "未配置服务端点")
        }
        guard !config.modelName.isEmpty else {
            throw AIInterpreterError.disabledOrUnconfigured(reason: "未配置模型名称")
        }
        if config.mode == .remote {
            guard let account = config.keychainAccount, !account.isEmpty else {
                throw AIInterpreterError.disabledOrUnconfigured(reason: "远端模式缺少 Keychain 账户引用")
            }
            let secret = try await keychain.readSecret(account: account)
            guard let secret, !secret.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw AIInterpreterError.disabledOrUnconfigured(reason: "Keychain 中未找到有效密钥")
            }
        }
    }

    private func normalizePublicError(_ error: AIInterpreterError) -> AIInterpreterError {
        switch error {
        case .disabledOrUnconfigured:
            return .disabledOrUnconfigured(reason: "未启用或配置不完整")
        case .consentRequired:
            return .consentRequired
        case .invalidInputPath:
            return .invalidInputPath(reason: "路径不符合脱敏校验规则")
        case .invalidResponseJSON:
            return .invalidResponseJSON(reason: "响应结构校验失败")
        case let .timeout(seconds):
            return .timeout(seconds: seconds)
        case .networkFailure:
            return .networkFailure(reason: "传输请求失败")
        case let .policyBlocked(reason):
            return .policyBlocked(reason: reason)
        }
    }

    private func mapDiagnostic(from error: AIInterpreterError) -> AIConnectivityDiagnostic {
        switch error {
        case .disabledOrUnconfigured:
            return .disabledOrUnconfigured("AI 解释器未启用或配置不完整。")
        case .consentRequired:
            return .consentRequired("需要用户显式授权。")
        case let .timeout(seconds):
            return .timeout(seconds)
        case .invalidResponseJSON:
            return .invalidJSON("测试响应不符合 Protocol v1 格式。")
        case .networkFailure, .invalidInputPath, .policyBlocked:
            return .networkFailure("连接失败，请检查本地或远端服务配置。")
        }
    }

    private static func sha256Hex(_ data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}
