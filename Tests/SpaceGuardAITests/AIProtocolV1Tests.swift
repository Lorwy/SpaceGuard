import Foundation
import SpaceGuardCore
import SpaceGuardRules
import XCTest
@testable import SpaceGuardAI

/// 本地离线模拟替身，用于隔离测试，绝不发起任何外部网络请求。
private actor MockAIOfflineSimulator: AIOfflineSimulationProviding {
    enum StubBehavior: Sendable {
        case success(Data)
        case error(Error)
    }

    private let responseBehavior: StubBehavior
    private let connectivityError: Error?
    private(set) var simulateCallCount: Int = 0
    private(set) var connectivityCallCount: Int = 0
    private(set) var lastRequestData: Data?

    init(responseBehavior: StubBehavior, connectivityError: Error? = nil) {
        self.responseBehavior = responseBehavior
        self.connectivityError = connectivityError
    }

    func simulateResponse(requestData: Data, configuration: AIProviderConfiguration) async throws -> Data {
        simulateCallCount += 1
        lastRequestData = requestData
        switch responseBehavior {
        case let .success(data):
            return data
        case let .error(error):
            throw error
        }
    }

    func simulateConnectivityCheck(configuration: AIProviderConfiguration) async throws {
        connectivityCallCount += 1
        if let connectivityError {
            throw connectivityError
        }
    }
}

/// 模拟抛出原始敏感错误的 Keychain 替身，用于验证所有密钥异常均被收敛为本地固定文案。
private actor FailingKeychainStore: AIKeychainStoring {
    struct RawKeychainSecretError: LocalizedError {
        var errorDescription: String? {
            "raw keychain failure for /Users/alice/secret-account token=sk-leaked"
        }
    }

    func readSecret(account: String) async throws -> String? {
        throw RawKeychainSecretError()
    }

    func saveSecret(_ secret: String, account: String) async throws {
        throw RawKeychainSecretError()
    }

    func deleteSecret(account: String) async throws {
        throw RawKeychainSecretError()
    }
}

/// 模拟携带敏感上游信息的底层错误，用于验证错误对外透传时已被本地固定文案屏蔽。
private struct SensitiveUpstreamError: LocalizedError {
    var errorDescription: String? {
        "upstream leaked /Users/alice/secret-project/private.key"
    }
}

/// Protocol v1 脱敏信封、纯本地离线模拟、Keychain 异常屏蔽与独立只读规则草稿测试。
final class AIProtocolV1Tests: XCTestCase {
    private let testHome = "/Users/alice"
    private lazy var denylist = HardcodedDenylist(homeDirectory: testHome)

    // MARK: - 1. 结构化脱敏与固定错误文案

    func testStructuredEnvelopeStripsPersonalSegmentsAndMatchesCanonicalBytes() async throws {
        let samples = (1...25).map { "secret-subfile-\($0).key" }
        let timestamps = TimestampSet(firstSeenAt: Date(timeIntervalSince1970: 1_700_000_000))
        let target = AITargetSafetyContext(
            rawPath: "/Users/alice/Projects/my-secret-client-repo/target",
            isDirectory: true,
            nodeType: .directory,
            allocatedBytes: 4_096_000,
            logicalBytes: 4_000_000,
            fileCount: 42,
            extensionHistogram: ["o": 30, "my_secret_ext": 12],
            sampleEntries: samples,
            timestamps: timestamps,
            gitStatusSummary: AIGitStatusSummary(isGitRepository: true, isDirty: false, hasUnpushedCommits: false),
            baselineClientRisk: .r2,
            hasVerifiedTargetBinding: true,
            hasTrustedEvidence: true
        )

        let responseJSON = """
        {
          "schemaVersion": "1.0",
          "ownerApp": "Cargo",
          "category": "dev_build",
          "purpose": "Rust 构建产物",
          "deleteConsequence": "需要重新编译",
          "suggestedRisk": "R2",
          "confidence": 0.9,
          "recommendedAction": "trash_candidate"
        }
        """
        let simulator = MockAIOfflineSimulator(responseBehavior: .success(Data(responseJSON.utf8)))
        let localConfig = AIProviderConfiguration(
            mode: .local,
            endpointURL: URL(string: "http://127.0.0.1:11434/v1/chat/completions"),
            modelName: "qwen2.5:7b"
        )
        let actor = AIInterpreterActor(configuration: localConfig, offlineSimulator: simulator, denylist: denylist)
        let (_, generation) = await actor.currentConfigurationState()

        let preview = try await actor.previewRequestEnvelope(for: target, locale: .zhHans)
        XCTAssertEqual(preview.envelope.maskedPath, AIPathCategory.userDevBuildArtifact.rawValue)
        XCTAssertFalse(preview.envelope.fileContentsRead)
        XCTAssertLessThanOrEqual(preview.envelope.sampleEntries.count, 20)

        XCTAssertFalse(preview.jsonPreview.contains("alice"))
        XCTAssertFalse(preview.jsonPreview.contains("my-secret-client-repo"))
        XCTAssertFalse(preview.jsonPreview.contains("secret-subfile"))
        XCTAssertFalse(preview.jsonPreview.contains("my_secret_ext"))
        XCTAssertEqual(preview.envelope.extensionHistogram["other"], 12)

        _ = try await actor.explainOfflineSimulation(preparedPreview: preview, expectedGeneration: generation)

        let sentData = await simulator.lastRequestData
        XCTAssertEqual(sentData, preview.canonicalRequestData)
    }

    func testUpstreamAndKeychainErrorsMapToFixedLocalMessages() async throws {
        let target = AITargetSafetyContext(
            rawPath: "/Users/alice/Library/Caches/com.example.tool",
            baselineClientRisk: .r1,
            hasVerifiedTargetBinding: true,
            hasTrustedEvidence: true
        )
        let localConfig = AIProviderConfiguration(
            mode: .local,
            endpointURL: URL(string: "http://127.0.0.1:11434/v1/chat/completions"),
            modelName: "qwen2.5:7b"
        )
        let simulator = MockAIOfflineSimulator(
            responseBehavior: .error(SensitiveUpstreamError()),
            connectivityError: SensitiveUpstreamError()
        )
        let actor = AIInterpreterActor(configuration: localConfig, offlineSimulator: simulator, denylist: denylist)
        let (_, generation) = await actor.currentConfigurationState()

        let diag = await actor.diagnoseConnectivityOfflineSimulation(expectedGeneration: generation)
        if case let .networkFailure(message) = diag {
            XCTAssertFalse(message.contains("alice"))
            XCTAssertFalse(message.contains("secret-project"))
        } else {
            XCTFail("预期返回 networkFailure，实际：\(diag)")
        }

        let preview = try await actor.previewRequestEnvelope(for: target, locale: .zhHans)
        do {
            _ = try await actor.explainOfflineSimulation(preparedPreview: preview, expectedGeneration: generation)
            XCTFail("预期抛出 networkFailure")
        } catch let error as AIInterpreterError {
            let text = error.localizedDescription
            XCTAssertFalse(text.contains("alice"))
            XCTAssertFalse(text.contains("secret-project"))
        }

        // Keychain 适配器异常必须被映射为本地固定文案的 AIInterpreterError，绝不冒泡原始异常
        let remoteConfig = AIProviderConfiguration(
            mode: .remote,
            endpointURL: URL(string: "https://api.example.com/v1/chat/completions"),
            modelName: "gpt-4o-mini",
            keychainAccount: "alice-secret-account"
        )
        let failingKeychainActor = AIInterpreterActor(
            configuration: remoteConfig,
            offlineSimulator: simulator,
            keychain: FailingKeychainStore(),
            denylist: denylist
        )
        let (_, remoteGen) = await failingKeychainActor.currentConfigurationState()
        let remotePreview = try await failingKeychainActor.previewRequestEnvelope(for: target, locale: .zhHans)
        do {
            _ = try await failingKeychainActor.explainOfflineSimulation(
                preparedPreview: remotePreview,
                expectedGeneration: remoteGen
            )
            XCTFail("Keychain 异常应映射为 AIInterpreterError")
        } catch let error as AIInterpreterError {
            guard case .disabledOrUnconfigured = error else {
                return XCTFail("预期 disabledOrUnconfigured，实际：\(error)")
            }
            XCTAssertFalse(error.localizedDescription.contains("sk-leaked"))
            XCTAssertFalse(error.localizedDescription.contains("alice"))
        } catch {
            XCTFail("不应冒泡非 AIInterpreterError 原始异常：\(error)")
        }
    }

    // MARK: - 2. 离线模拟诊断与解释强制绑定配置代次

    func testOfflineSimulationRejectsStaleGeneration() async throws {
        let localConfig = AIProviderConfiguration(
            mode: .local,
            endpointURL: URL(string: "http://127.0.0.1:11434/v1/chat/completions"),
            modelName: "qwen2.5:7b"
        )
        let simulator = MockAIOfflineSimulator(responseBehavior: .success(Data()))
        let actor = AIInterpreterActor(configuration: localConfig, offlineSimulator: simulator, denylist: denylist)
        let (_, oldGeneration) = await actor.currentConfigurationState()

        let target = AITargetSafetyContext(
            rawPath: "/Users/alice/Library/Caches/com.example.app",
            baselineClientRisk: .r1,
            hasVerifiedTargetBinding: true,
            hasTrustedEvidence: true
        )
        let preview = try await actor.previewRequestEnvelope(for: target, locale: .zhHans)

        // 修改配置导致代次递增
        _ = await actor.updateConfiguration(
            AIProviderConfiguration(
                mode: .local,
                endpointURL: URL(string: "http://127.0.0.1:1234/v1/chat/completions"),
                modelName: "qwen2.5:7b"
            )
        )

        let diag = await actor.diagnoseConnectivityOfflineSimulation(expectedGeneration: oldGeneration)
        guard case .staleConfiguration = diag else {
            return XCTFail("旧代次诊断应返回 staleConfiguration，实际：\(diag)")
        }

        do {
            _ = try await actor.explainOfflineSimulation(preparedPreview: preview, expectedGeneration: oldGeneration)
            XCTFail("旧代次解释应被拒绝")
        } catch let error as AIInterpreterError {
            XCTAssertEqual(error, .consentRequired)
        }

        let simCalls = await simulator.simulateCallCount
        let connCalls = await simulator.connectivityCallCount
        XCTAssertEqual(simCalls, 0)
        XCTAssertEqual(connCalls, 0)
    }

    // MARK: - 3. 风险下限与独立只读规则草稿（绝不兼容 RulePack）

    func testRiskGateRespectsBaselineAndRefusesLowRiskWithoutTrustedEvidence() throws {
        let mockLowRiskResponse = try AIResponseSchemaV1(
            ownerApp: "UnknownTool",
            category: .cache,
            purpose: "临时目录",
            deleteConsequence: "未知",
            suggestedRisk: .r0,
            confidence: 0.99,
            recommendedAction: .trashCandidate
        )

        let unverifiedContext = AITargetSafetyContext(
            rawPath: "/Users/alice/Library/Caches/UnknownTool",
            isDirectory: true,
            baselineClientRisk: .r1,
            hasVerifiedTargetBinding: false,
            hasTrustedEvidence: false
        )
        let unverifiedEval = AIRiskPolicyGate.applyClientSafetyGate(
            response: mockLowRiskResponse,
            targetContext: unverifiedContext,
            denylist: denylist
        )
        XCTAssertEqual(unverifiedEval.effectiveRisk, .r2)
        XCTAssertTrue(unverifiedEval.wasElevatedByClient)

        let sshContext = AITargetSafetyContext(
            rawPath: "/Users/alice/.ssh",
            isDirectory: true,
            baselineClientRisk: .r1,
            hasVerifiedTargetBinding: true,
            hasTrustedEvidence: true
        )
        let sshEval = AIRiskPolicyGate.applyClientSafetyGate(
            response: mockLowRiskResponse,
            targetContext: sshContext,
            denylist: denylist
        )
        XCTAssertEqual(sshEval.effectiveRisk, .r4)
    }

    func testLocalRuleDistillerProducesIncompatibleDraftNeverLoadableByRulePackParser() throws {
        let cacheResponse = try AIResponseSchemaV1(
            ownerApp: "ExampleIDE",
            category: .cache,
            purpose: "索引缓存目录",
            deleteConsequence: "下次启动自动重建索引",
            suggestedRisk: .r1,
            confidence: 0.92,
            recommendedAction: .trashCandidate
        )

        let unverifiedContext = AITargetSafetyContext(
            rawPath: "/Users/alice/Library/Caches/ExampleIDE",
            isDirectory: true,
            baselineClientRisk: .r1,
            hasVerifiedTargetBinding: false,
            hasTrustedEvidence: false
        )
        let unverifiedEval = AIRiskPolicyGate.applyClientSafetyGate(
            response: cacheResponse,
            targetContext: unverifiedContext,
            denylist: denylist
        )
        let unverifiedResult = try LocalRuleDistiller.distillDraft(from: unverifiedEval, denylist: denylist)
        XCTAssertEqual(unverifiedResult.draft.verificationState, .unverifiedTargetBinding)
        XCTAssertFalse(unverifiedResult.draft.isLoadableByRuleEngine)
        XCTAssertFalse(unverifiedResult.draft.defaultSelected)
        XCTAssertTrue(unverifiedResult.draft.previewOnly)
        XCTAssertThrowsError(try RulePackParser.parse(unverifiedResult.jsonData, source: .local))

        let verifiedContext = AITargetSafetyContext(
            rawPath: "/Users/alice/Library/Caches/ExampleIDE",
            isDirectory: true,
            baselineClientRisk: .r1,
            hasVerifiedTargetBinding: true,
            hasTrustedEvidence: true
        )
        let verifiedEval = AIRiskPolicyGate.applyClientSafetyGate(
            response: cacheResponse,
            targetContext: verifiedContext,
            denylist: denylist
        )
        let verifiedResult = try LocalRuleDistiller.distillDraft(from: verifiedEval, denylist: denylist)
        XCTAssertEqual(verifiedResult.draft.verificationState, .verifiedEvidenceBound)
        XCTAssertFalse(verifiedResult.draft.isLoadableByRuleEngine)
        XCTAssertFalse(verifiedResult.draft.defaultSelected)
        XCTAssertTrue(verifiedResult.draft.previewOnly)
        // 铁证：独立草稿结构与 RulePack 完全不兼容，绝不可被 RulePackParser 解析加载
        XCTAssertThrowsError(try RulePackParser.parse(verifiedResult.jsonData, source: .local))

        let sshContext = AITargetSafetyContext(
            rawPath: "/Users/alice/.ssh",
            isDirectory: true,
            baselineClientRisk: .r1,
            hasVerifiedTargetBinding: true,
            hasTrustedEvidence: true
        )
        let sshEval = AIRiskPolicyGate.applyClientSafetyGate(
            response: cacheResponse,
            targetContext: sshContext,
            denylist: denylist
        )
        XCTAssertThrowsError(try LocalRuleDistiller.distillDraft(from: sshEval, denylist: denylist))
    }
}
