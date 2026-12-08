import CryptoKit
import Foundation
import SpaceGuardCore

/// 本地离线模拟响应提供协议（最小阶段仅用于离线模拟与单测替身，严禁接入可外发真实网络请求）。
public protocol AIOfflineSimulationProviding: Sendable {
    /// 基于脱敏请求信封返回离线模拟的 Protocol v1 JSON 响应数据。
    func simulateResponse(requestData: Data, configuration: AIProviderConfiguration) async throws -> Data

    /// 执行离线模拟连通性检查。
    func simulateConnectivityCheck(configuration: AIProviderConfiguration) async throws
}

/// 默认停用的离线模拟提供器：未启用或未注入离线模拟数据时统一拒绝。
public struct DisabledAIOfflineSimulator: AIOfflineSimulationProviding {
    /// 创建默认停用离线模拟器。
    public init() {}

    public func simulateResponse(requestData: Data, configuration: AIProviderConfiguration) async throws -> Data {
        throw AIInterpreterError.disabledOrUnconfigured(reason: "默认停用适配器未启用离线模拟")
    }

    public func simulateConnectivityCheck(configuration: AIProviderConfiguration) async throws {
        throw AIInterpreterError.disabledOrUnconfigured(reason: "默认停用适配器未启用离线模拟")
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

/// 发送前准备好的脱敏请求预览快照（纯本地结构化脱敏预览，最小阶段不外发真实网络请求）。
public struct AIPreparedRequestPreview: Sendable, Hashable {
    /// 强绑定的目标安全上下文
    public let targetContext: AITargetSafetyContext
    /// 界面语言
    public let locale: AILocale
    /// 结构化脱敏请求信封
    public let envelope: AIRequestEnvelopeV1
    /// 规范化 UTF-8 JSON 字节序列
    public let canonicalRequestData: Data
    /// 面向界面折叠预览的 JSON 文本
    public let jsonPreview: String
    /// `canonicalRequestData` 的 SHA-256 摘要
    public let envelopeSHA256: String
    /// 生成本预览时的配置代次
    public let configurationGeneration: UInt64
    /// 生成本预览时的运行模式
    public let mode: AIProviderMode
    /// 生成本预览时的端点 URL
    public let endpointURL: URL?
}

/// 连通性诊断状态（纯本地离线模拟诊断，严格区分状态且均使用固定脱敏文案）。
public enum AIConnectivityDiagnostic: Sendable, Equatable {
    /// 未启用或配置不完整
    case disabledOrUnconfigured(String)
    /// 配置代次不匹配，需重新确认当前配置
    case staleConfiguration(String)
    /// 离线模拟连通性检查通过
    case connected(String)
    /// 请求超时
    case timeout(TimeInterval)
    /// 响应 JSON 校验失败
    case invalidJSON(String)
    /// 模拟传输失败
    case networkFailure(String)
}

/// 端内 AI 解释器并发执行 Actor：最小阶段仅保留纯本地离线模拟与脱敏预览，不接可外发的外部传输。
public actor AIInterpreterActor {
    private var configuration: AIProviderConfiguration
    private var configurationGeneration: UInt64 = 1
    private let offlineSimulator: any AIOfflineSimulationProviding
    private let keychain: any AIKeychainStoring
    private let denylist: HardcodedDenylist

    /// 初始化端内 AI 解释器 Actor（仅接受本地离线模拟提供器与内存 Keychain 替身）。
    public init(
        configuration: AIProviderConfiguration = .disabled,
        offlineSimulator: any AIOfflineSimulationProviding = DisabledAIOfflineSimulator(),
        keychain: any AIKeychainStoring = InMemoryAIKeychainStore(),
        denylist: HardcodedDenylist = HardcodedDenylist()
    ) {
        self.configuration = configuration
        self.offlineSimulator = offlineSimulator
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

    /// 更新提供方配置并递增配置代次。
    @discardableResult
    public func updateConfiguration(_ newConfiguration: AIProviderConfiguration) -> UInt64 {
        configuration = newConfiguration
        configurationGeneration &+= 1
        return configurationGeneration
    }

    /// 生成发送前脱敏请求预览快照（纯本地执行，不触发任何外部请求）。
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

        return AIPreparedRequestPreview(
            targetContext: target,
            locale: locale,
            envelope: envelope,
            canonicalRequestData: canonicalData,
            jsonPreview: previewString,
            envelopeSHA256: Self.sha256Hex(canonicalData),
            configurationGeneration: configurationGeneration,
            mode: configuration.mode,
            endpointURL: configuration.endpointURL
        )
    }

    /// 纯本地离线模拟连通性诊断：必须绑定不可省略的配置代次 `expectedGeneration`。
    public func diagnoseConnectivityOfflineSimulation(expectedGeneration: UInt64) async -> AIConnectivityDiagnostic {
        guard expectedGeneration == configurationGeneration else {
            return .staleConfiguration("配置代次已变更，请重新加载当前配置后再试。")
        }

        let snapshotConfig = configuration
        let snapshotGeneration = configurationGeneration

        do {
            try await validateActiveConfiguration(snapshotConfig)
            guard snapshotGeneration == configurationGeneration else {
                return .staleConfiguration("配置代次在校验期间发生变更，已中止离线模拟诊断。")
            }
            try await offlineSimulator.simulateConnectivityCheck(configuration: snapshotConfig)
            return .connected("离线模拟连通性检查通过（模式：\(snapshotConfig.mode.rawValue)）")
        } catch let error as AIInterpreterError {
            return mapDiagnostic(from: error)
        } catch {
            return .networkFailure("离线模拟检查失败，请确认配置状态。")
        }
    }

    /// 纯本地离线模拟解释：最小阶段不接可外发传输，仅绑定配置代次执行本地脱敏信封、模拟解析与安全门禁。
    public func explainOfflineSimulation(
        preparedPreview: AIPreparedRequestPreview,
        expectedGeneration: UInt64,
        homeDirectory: String? = nil
    ) async throws -> AIRiskGateEvaluation {
        let snapshotConfig = configuration
        let snapshotGeneration = configurationGeneration

        guard expectedGeneration == snapshotGeneration,
              preparedPreview.configurationGeneration == snapshotGeneration,
              preparedPreview.mode == snapshotConfig.mode,
              preparedPreview.endpointURL == snapshotConfig.endpointURL else {
            throw AIInterpreterError.consentRequired
        }

        try await validateActiveConfiguration(snapshotConfig)

        let recomputedPreview = try previewRequestEnvelope(
            for: preparedPreview.targetContext,
            locale: preparedPreview.locale,
            homeDirectory: homeDirectory
        )
        guard recomputedPreview.envelopeSHA256 == preparedPreview.envelopeSHA256 else {
            throw AIInterpreterError.consentRequired
        }
        guard snapshotGeneration == configurationGeneration else {
            throw AIInterpreterError.consentRequired
        }

        let responseData: Data
        do {
            responseData = try await offlineSimulator.simulateResponse(
                requestData: preparedPreview.canonicalRequestData,
                configuration: snapshotConfig
            )
        } catch let error as AIInterpreterError {
            throw normalizePublicError(error)
        } catch is CancellationError {
            throw AIInterpreterError.timeout(seconds: snapshotConfig.timeoutSeconds)
        } catch {
            throw AIInterpreterError.networkFailure(reason: "离线模拟响应失败")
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
            // 所有密钥适配器异常统一映射为固定本地文案，绝不向上冒泡原始异常
            let secret: String?
            do {
                secret = try await keychain.readSecret(account: account)
            } catch {
                throw AIInterpreterError.disabledOrUnconfigured(reason: "密钥存储访问失败，请检查配置")
            }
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
            return .networkFailure(reason: "离线模拟请求失败")
        case let .policyBlocked(reason):
            return .policyBlocked(reason: reason)
        }
    }

    private func mapDiagnostic(from error: AIInterpreterError) -> AIConnectivityDiagnostic {
        switch error {
        case .disabledOrUnconfigured:
            return .disabledOrUnconfigured("AI 解释器未启用或配置不完整。")
        case .consentRequired:
            return .staleConfiguration("配置代次不匹配，请重新确认。")
        case let .timeout(seconds):
            return .timeout(seconds)
        case .invalidResponseJSON:
            return .invalidJSON("测试响应不符合 Protocol v1 格式。")
        case .networkFailure, .invalidInputPath, .policyBlocked:
            return .networkFailure("离线模拟连接失败，请检查配置。")
        }
    }

    private static func sha256Hex(_ data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}
