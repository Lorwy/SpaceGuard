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
        throw AIInterpreterError.disabledOrUnconfigured(reason: "默认停用传输适配器未启用外部网络通信")
    }

    public func checkConnectivity(configuration: AIProviderConfiguration) async throws {
        throw AIInterpreterError.disabledOrUnconfigured(reason: "默认停用传输适配器未启用外部网络通信")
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

/// 连通性诊断状态（严格区分未配置/关闭、超时、JSON 异常、传输错误与成功）。
public enum AIConnectivityDiagnostic: Sendable, Equatable {
    /// 未启用或配置不完整
    case disabledOrUnconfigured(String)
    /// 连通性正常
    case connected(String)
    /// 请求超时
    case timeout(TimeInterval)
    /// 响应 JSON 校验失败
    case invalidJSON(String)
    /// 传输或网络异常
    case networkFailure(String)
}

/// 端内 AI 解释器并发执行 Actor：默认关闭（`mode = .off`），强制先经用户授权与脱敏信封再走客户端安全门禁。
public actor AIInterpreterActor {
    private var configuration: AIProviderConfiguration
    private let transport: any AITransporting
    private let keychain: any AIKeychainStoring
    private let denylist: HardcodedDenylist

    /// 初始化端内 AI 解释器 Actor。
    /// - Parameters:
    ///   - configuration: 提供方配置，默认 `.disabled`（`mode = .off`）。
    ///   - transport: 传输层适配器，默认 `DisabledAITransport()`（不触碰真实网络）。
    ///   - keychain: 密钥托管存储，默认 `InMemoryAIKeychainStore()`（不触碰真实系统 Keychain）。
    ///   - denylist: 硬编码 Denylist 护栏实例。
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

    /// 读取当前提供方配置。
    public func currentConfiguration() -> AIProviderConfiguration {
        configuration
    }

    /// 更新提供方配置。
    public func updateConfiguration(_ newConfiguration: AIProviderConfiguration) {
        configuration = newConfiguration
    }

    /// 生成发送前脱敏请求信封与折叠预览 JSON（不触发网络，不读取文件内容）。
    public func previewRequestEnvelope(
        for target: AITargetSafetyContext,
        locale: AILocale,
        homeDirectory: String? = nil
    ) throws -> (envelope: AIRequestEnvelopeV1, jsonPreview: String) {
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
        let preview = try ProtocolV1Codec.encodeRequestEnvelopeJSONString(envelope)
        return (envelope, preview)
    }

    /// 检测当前配置的连通性，严格区分关闭/未配置、超时、JSON 异常与传输错误。
    public func diagnoseConnectivity() async -> AIConnectivityDiagnostic {
        do {
            try await validateActiveConfiguration()
            try await transport.checkConnectivity(configuration: configuration)
            return .connected("端点连通性检查通过（模式：\(configuration.mode.rawValue)）")
        } catch let error as AIInterpreterError {
            return mapDiagnostic(from: error)
        } catch {
            return .networkFailure(error.localizedDescription)
        }
    }

    /// 解释陌生路径元数据并执行客户端“风险只升不降”门禁校验。
    /// - Parameters:
    ///   - target: 目标安全上下文。
    ///   - locale: 当前界面语言。
    ///   - homeDirectory: 用户主目录，默认使用 Denylist 配置的主目录。
    ///   - userConsentGranted: 是否已获得用户显式发起授权；为 `false` 时直接拒绝。
    /// - Returns: 经过客户端风险门禁覆写后的最终评估结果。
    public func explain(
        target: AITargetSafetyContext,
        locale: AILocale,
        homeDirectory: String? = nil,
        userConsentGranted: Bool
    ) async throws -> AIRiskGateEvaluation {
        guard userConsentGranted else {
            throw AIInterpreterError.consentRequired
        }
        try await validateActiveConfiguration()

        let preview = try previewRequestEnvelope(for: target, locale: locale, homeDirectory: homeDirectory)
        let requestData = try ProtocolV1Codec.encodeRequestEnvelope(preview.envelope, prettyPrinted: false)

        let responseData: Data
        do {
            responseData = try await transport.send(requestData: requestData, configuration: configuration)
        } catch let error as AIInterpreterError {
            throw error
        } catch is CancellationError {
            throw AIInterpreterError.timeout(seconds: configuration.timeoutSeconds)
        } catch {
            throw AIInterpreterError.networkFailure(reason: error.localizedDescription)
        }

        let decodedResponse = try ProtocolV1Codec.decodeResponse(responseData)
        return AIRiskPolicyGate.applyClientSafetyGate(
            response: decodedResponse,
            targetContext: target,
            denylist: denylist
        )
    }

    private func validateActiveConfiguration() async throws {
        guard configuration.mode != .off else {
            throw AIInterpreterError.disabledOrUnconfigured(reason: "当前模式为关闭（off）")
        }
        guard configuration.endpointURL != nil else {
            throw AIInterpreterError.disabledOrUnconfigured(reason: "未配置有效的服务端点 URL")
        }
        guard !configuration.modelName.isEmpty else {
            throw AIInterpreterError.disabledOrUnconfigured(reason: "未配置模型名称")
        }
        if configuration.mode == .remote {
            guard let account = configuration.keychainAccount, !account.isEmpty else {
                throw AIInterpreterError.disabledOrUnconfigured(reason: "远端模式缺少 Keychain 密钥账户引用")
            }
            let secret = try await keychain.readSecret(account: account)
            guard let secret, !secret.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw AIInterpreterError.disabledOrUnconfigured(reason: "Keychain 中未找到有效 API 密钥")
            }
        }
    }

    private func mapDiagnostic(from error: AIInterpreterError) -> AIConnectivityDiagnostic {
        switch error {
        case let .disabledOrUnconfigured(reason):
            return .disabledOrUnconfigured(reason)
        case let .timeout(seconds):
            return .timeout(seconds)
        case let .invalidResponseJSON(reason):
            return .invalidJSON(reason)
        case let .networkFailure(reason):
            return .networkFailure(reason)
        case .consentRequired:
            return .disabledOrUnconfigured("未授权")
        case let .invalidInputPath(reason), let .policyBlocked(reason):
            return .networkFailure(reason)
        }
    }
}
