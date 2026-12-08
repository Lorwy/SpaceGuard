import Foundation
import SpaceGuardCore
import SpaceGuardRules
import XCTest
@testable import SpaceGuardAI

/// 本地替身传输适配器，用于隔离测试，绝不发起任何真实网络请求。
private actor MockAITransport: AITransporting {
    enum StubBehavior: Sendable {
        case success(Data)
        case error(Error)
    }

    private let sendBehavior: StubBehavior
    private let connectivityError: Error?
    private(set) var sendCallCount: Int = 0
    private(set) var connectivityCallCount: Int = 0
    private(set) var lastRequestData: Data?

    init(sendBehavior: StubBehavior, connectivityError: Error? = nil) {
        self.sendBehavior = sendBehavior
        self.connectivityError = connectivityError
    }

    func send(requestData: Data, configuration: AIProviderConfiguration) async throws -> Data {
        sendCallCount += 1
        lastRequestData = requestData
        switch sendBehavior {
        case let .success(data):
            return data
        case let .error(error):
            throw error
        }
    }

    func checkConnectivity(configuration: AIProviderConfiguration) async throws {
        connectivityCallCount += 1
        if let connectivityError {
            throw connectivityError
        }
    }
}

/// 模拟携带敏感上游信息的底层错误，用于验证错误对外透传时已被本地固定文案屏蔽。
private struct SensitiveUpstreamError: LocalizedError {
    var errorDescription: String? {
        "upstream leaked /Users/alice/secret-project/private.key"
    }
}

/// Protocol v1 脱敏信封、预览授权强绑定、客户端风险下限与规则草稿测试。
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
        let transport = MockAITransport(sendBehavior: .success(Data(responseJSON.utf8)))
        let localConfig = AIProviderConfiguration(
            mode: .local,
            endpointURL: URL(string: "http://127.0.0.1:11434/v1/chat/completions"),
            modelName: "qwen2.5:7b"
        )
        let actor = AIInterpreterActor(configuration: localConfig, transport: transport, denylist: denylist)

        let preview = try await actor.previewRequestEnvelope(for: target, locale: .zhHans)
        XCTAssertEqual(preview.envelope.maskedPath, AIPathCategory.userDevBuildArtifact.rawValue)
        XCTAssertFalse(preview.envelope.fileContentsRead)
        XCTAssertLessThanOrEqual(preview.envelope.sampleEntries.count, 20)

        // 严格确认预览 JSON 不包含个人用户名、项目名、真实样本文件名与自定义扩展名
        XCTAssertFalse(preview.jsonPreview.contains("alice"))
        XCTAssertFalse(preview.jsonPreview.contains("my-secret-client-repo"))
        XCTAssertFalse(preview.jsonPreview.contains("secret-subfile"))
        XCTAssertFalse(preview.jsonPreview.contains("my_secret_ext"))
        XCTAssertEqual(preview.envelope.extensionHistogram["other"], 12)

        let grant = preview.issueConsentGrant()
        _ = try await actor.explain(preparedPreview: preview, consentGrant: grant)

        // 确认预览 JSON 字节与实际传输字节完全一致
        let sentData = await transport.lastRequestData
        XCTAssertEqual(sentData, preview.canonicalRequestData)
    }

    func testUpstreamErrorsUseFixedLocalMessagesWithoutLeakingPaths() async throws {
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
        let transport = MockAITransport(
            sendBehavior: .error(SensitiveUpstreamError()),
            connectivityError: SensitiveUpstreamError()
        )
        let actor = AIInterpreterActor(configuration: localConfig, transport: transport, denylist: denylist)

        let diag = await actor.diagnoseConnectivity(consentGranted: true)
        if case let .networkFailure(message) = diag {
            XCTAssertFalse(message.contains("alice"))
            XCTAssertFalse(message.contains("secret-project"))
        } else {
            XCTFail("预期返回 networkFailure，实际：\(diag)")
        }

        let preview = try await actor.previewRequestEnvelope(for: target, locale: .zhHans)
        do {
            _ = try await actor.explain(preparedPreview: preview, consentGrant: preview.issueConsentGrant())
            XCTFail("预期抛出 networkFailure")
        } catch let error as AIInterpreterError {
            let text = error.localizedDescription
            XCTAssertFalse(text.contains("alice"))
            XCTAssertFalse(text.contains("secret-project"))
        }
    }

    // MARK: - 2. 预览、授权与配置代次/端点强绑定

    func testConnectivityAndExplainRequireBoundConsentAndGeneration() async throws {
        let localConfig = AIProviderConfiguration(
            mode: .local,
            endpointURL: URL(string: "http://127.0.0.1:11434/v1/chat/completions"),
            modelName: "qwen2.5:7b"
        )
        let transport = MockAITransport(sendBehavior: .success(Data()))
        let actor = AIInterpreterActor(configuration: localConfig, transport: transport, denylist: denylist)

        // 1. 连通性诊断未授权时绝不调用传输层
        let deniedDiag = await actor.diagnoseConnectivity(consentGranted: false)
        guard case .consentRequired = deniedDiag else {
            return XCTFail("未授权诊断应返回 consentRequired，实际：\(deniedDiag)")
        }
        let connCalls = await transport.connectivityCallCount
        XCTAssertEqual(connCalls, 0)

        // 2. 预览并签发授权后，若配置代次变更（例如切换了端点），旧授权必须失效
        let target = AITargetSafetyContext(
            rawPath: "/Users/alice/Library/Caches/com.example.app",
            baselineClientRisk: .r1,
            hasVerifiedTargetBinding: true,
            hasTrustedEvidence: true
        )
        let preview = try await actor.previewRequestEnvelope(for: target, locale: .zhHans)
        let staleGrant = preview.issueConsentGrant()

        // 修改配置端点导致代次递增
        _ = await actor.updateConfiguration(
            AIProviderConfiguration(
                mode: .local,
                endpointURL: URL(string: "http://127.0.0.1:1234/v1/chat/completions"),
                modelName: "qwen2.5:7b"
            )
        )

        do {
            _ = try await actor.explain(preparedPreview: preview, consentGrant: staleGrant)
            XCTFail("配置代次变更后旧授权必须被拒绝")
        } catch let error as AIInterpreterError {
            XCTAssertEqual(error, .consentRequired)
        }
        let sendCalls = await transport.sendCallCount
        XCTAssertEqual(sendCalls, 0)
    }

    // MARK: - 3. 风险下限与证据绑定规则草稿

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

        // 缺证据且未验证绑定时，即使 baselineClientRisk 传入 .r1，也不得保留低于 R2 的评级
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

        // 既有客户端基础风险为 R3 时，以 R3 为下限
        let baselineR3Context = AITargetSafetyContext(
            rawPath: "/Users/alice/Library/Caches/Important",
            isDirectory: true,
            baselineClientRisk: .r3,
            hasVerifiedTargetBinding: true,
            hasTrustedEvidence: true
        )
        let baselineR3Eval = AIRiskPolicyGate.applyClientSafetyGate(
            response: mockLowRiskResponse,
            targetContext: baselineR3Context,
            denylist: denylist
        )
        XCTAssertEqual(baselineR3Eval.effectiveRisk, .r3)

        // 命中 Denylist 时升为 R4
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

    func testLocalRuleDistillerBindsEvaluationEvidenceAndBlocksUnverifiedLoadableCandidates() throws {
        let cacheResponse = try AIResponseSchemaV1(
            ownerApp: "ExampleIDE",
            category: .cache,
            purpose: "索引缓存目录",
            deleteConsequence: "下次启动自动重建索引",
            suggestedRisk: .r1,
            confidence: 0.92,
            recommendedAction: .trashCandidate
        )

        // 1. 未验证目标绑定/缺可信证据时：只产出不可被规则引擎加载的只读预览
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
        let unverifiedDraft = try LocalRuleDistiller.distillDraft(from: unverifiedEval, denylist: denylist)
        XCTAssertFalse(unverifiedDraft.isLoadableByRuleEngine)
        XCTAssertNil(unverifiedDraft.validatedRulePack)
        XCTAssertFalse(unverifiedDraft.defaultSelected)
        if case .unverifiedReadOnlyPreview = unverifiedDraft.status {
            // 预期命中
        } else {
            XCTFail("未验证绑定时不应产出已验证草稿")
        }

        // 2. 已验证绑定且具备可信证据时：产出通过 RulePackParser 校验的只读草稿，且 defaultSelected == false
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
        let verifiedDraft = try LocalRuleDistiller.distillDraft(from: verifiedEval, denylist: denylist)
        XCTAssertEqual(verifiedDraft.status, .verifiedReadOnlyDraft)
        XCTAssertFalse(verifiedDraft.isLoadableByRuleEngine)
        XCTAssertFalse(verifiedDraft.defaultSelected)
        XCTAssertEqual(verifiedDraft.validatedRulePack?.rules.first?.defaultSelected, false)

        // 3. 命中 Denylist 时拒绝生成任何规则草稿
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
