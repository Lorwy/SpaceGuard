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

    func testClassifyAndMaskPathUsesExactHomeAndComponentBoundaries() throws {
        let home = "/Users/alice"
        let cases: [(path: String, expected: AIPathCategory)] = [
            // 标准用户库目录
            ("/Users/alice/Library/Caches", .userLibraryCache),
            ("/Users/alice/Library/Caches/com.example", .userLibraryCache),
            ("/Users/alice/Library/Logs/app.log", .userLibraryLogs),
            ("/Users/alice/Library/Containers/com.example/Data", .userLibraryContainer),
            // 系统级与其他用户目录
            ("/Library/Caches/com.apple.foo", .systemOrRootLocation),
            ("/System/Library/Caches/bar", .systemOrRootLocation),
            ("/Library/Logs/sys.log", .systemOrRootLocation),
            ("/Users/bob/Library/Caches/x", .systemOrRootLocation),
            ("/Users/alice2/Library/Caches/x", .systemOrRootLocation),
            // 同名深层目录与伪前缀
            ("/Users/alice/Projects/demo/Library/Caches/item", .userSubdirectory),
            ("/Users/alice/Projects/demo/Library/Logs/item", .userSubdirectory),
            ("/Users/alice/Projects/demo/Library/Containers/item", .userSubdirectory),
            ("/Users/alice/Library/CachesBackup/item", .userSubdirectory),
            // Agent 工作区精确边界
            ("/Users/alice/.codex/sessions", .userAgentWorkspace),
            ("/Users/alice/.claude/projects", .userAgentWorkspace),
            ("/Users/alice/.gemini/cache", .userAgentWorkspace),
            ("/Users/alice/.agent/run", .userAgentWorkspace),
            ("/Users/alice/.codex-notes/todo.md", .userSubdirectory),
            // 普通项目文档与含子串名称（不得误判为构建产物）
            ("/Users/alice/Projects/my-app/README.md", .userSubdirectory),
            ("/Users/alice/Projects/my-app/docs/target-plan.md", .userSubdirectory),
            ("/Users/alice/Documents/retarget/notes.txt", .userSubdirectory),
            ("/Users/alice/Documents/deriveddata-notes.md", .userSubdirectory),
            ("/Users/alice/Documents/node_modules_guide.md", .userSubdirectory),
            // 真实构建产物精确组件
            ("/Users/alice/Projects/my-app/target", .userDevBuildArtifact),
            ("/Users/alice/Projects/my-app/target/debug/bin", .userDevBuildArtifact),
            ("/Users/alice/Projects/Demo/.build/arm64", .userDevBuildArtifact),
            ("/Users/alice/Library/Developer/Xcode/DerivedData/App/Build", .userDevBuildArtifact),
            ("/Users/alice/Projects/web/node_modules/pkg", .userDevBuildArtifact),
            // 路径穿越越出用户根目录
            ("/Users/alice/Library/Caches/../../../Library/Caches/sys", .systemOrRootLocation)
        ]

        for entry in cases {
            let actual = try ProtocolV1Codec.classifyAndMaskPath(entry.path, homeDirectory: home)
            XCTAssertEqual(actual, entry.expected, "路径归类不符合预期: \(entry.path)")
        }

        // "/" 作为 homeDirectory 被 HardcodedDenylist 判定为非法主目录（fail-closed 拒收）
        XCTAssertThrowsError(
            try ProtocolV1Codec.classifyAndMaskPath("/Library/Caches/sys", homeDirectory: "/")
        )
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

    func testConsentGateRejectsReplayExpiredTamperedPreviewAndGenerationDriftWithZeroTransportCalls() async throws {
        final class MutableAITestClock: @unchecked Sendable {
            private let lock = NSLock()
            private var current: Date
            init(_ date: Date) { self.current = date }
            func now() -> Date { lock.withLock { current } }
            func advance(by seconds: TimeInterval) { lock.withLock { current = current.addingTimeInterval(seconds) } }
        }

        let baseDate = Date(timeIntervalSince1970: 1_786_000_000)
        let clock = MutableAITestClock(baseDate)
        let keychain = InMemoryAIKeychainStore(initialSecrets: ["spaceguard-remote-key": "sk-offline-secret-123"])
        let denylist = HardcodedDenylist(homeDirectory: "/Users/alice")
        let remoteURL = try XCTUnwrap(URL(string: "https://ai.spaceguard.test/v1/chat/completions"))
        let config = AIProviderConfiguration(
            mode: .remote,
            endpointURL: remoteURL,
            modelName: "gpt-test",
            keychainAccount: "spaceguard-remote-key",
            timeoutSeconds: 15
        )
        let actor = AIInterpreterActor(
            configuration: config,
            keychain: keychain,
            denylist: denylist
        )

        let target = AITargetSafetyContext(
            rawPath: "/Users/alice/Library/Caches/ExampleIDE",
            isDirectory: true,
            baselineClientRisk: .r3,
            hasVerifiedTargetBinding: true,
            hasTrustedEvidence: true
        )
        let responseJSON = Data("""
        {
          "schemaVersion": "1.0",
          "ownerApp": "ExampleIDE",
          "category": "cache",
          "purpose": "缓存目录，可安全评估。",
          "deleteConsequence": "重建缓存",
          "suggestedRisk": "R1",
          "confidence": 0.92,
          "recommendedAction": "trash_candidate"
        }
        """.utf8)

        let transport = CountingMockAITransport(responseBody: responseJSON)
        let authority = AIConsentAndConfigurationAuthority(
            configuration: config,
            maxOutstandingConsents: 2,
            clock: { clock.now() }
        )
        let client = AIAuthorizedTransportClient(
            authority: authority,
            keychain: keychain,
            transport: transport,
            denylist: denylist
        )

        func makePreviewForAuthority() async throws -> AIPreparedRequestPreview {
            let base = try await actor.previewRequestEnvelope(for: target, locale: .zhHans, homeDirectory: "/Users/alice")
            let state = authority.currentConfigurationState()
            return AIPreparedRequestPreview(
                targetContext: base.targetContext,
                locale: base.locale,
                envelope: base.envelope,
                canonicalRequestData: base.canonicalRequestData,
                jsonPreview: base.jsonPreview,
                envelopeSHA256: base.envelopeSHA256,
                configurationGeneration: state.generation,
                mode: state.configuration.mode,
                endpointURL: state.configuration.endpointURL
            )
        }

        // 0. 未接入有效配置的默认客户端直接拒发且零传输调用
        let unconfiguredClient = AIAuthorizedTransportClient(transport: transport, denylist: denylist)
        let initialPreview = try await makePreviewForAuthority()
        let probeToken = try authority.issueConsent(for: initialPreview, ttl: 60)
        do {
            _ = try await unconfiguredClient.executeAuthorizedExplanation(
                preview: initialPreview,
                consent: probeToken,
                homeDirectory: "/Users/alice"
            )
            XCTFail("未接入有效配置应当拒发")
        } catch let error as AIInterpreterError {
            guard case .disabledOrUnconfigured = error else {
                XCTFail("期望 disabledOrUnconfigured，实际为: \(error)")
                return
            }
        }
        XCTAssertEqual(transport.sendCount, 0)

        // 0.1 未由 authority 签发的伪造凭证 -> consentRequired 且零传输调用
        let forgedToken = AIPerRequestConsentToken(
            tokenID: UUID(),
            envelopeSHA256: initialPreview.envelopeSHA256,
            configurationGeneration: initialPreview.configurationGeneration,
            mode: initialPreview.mode,
            endpointURL: remoteURL,
            issuedAt: clock.now(),
            expiresAt: clock.now().addingTimeInterval(60)
        )
        do {
            _ = try await client.executeAuthorizedExplanation(
                preview: initialPreview,
                consent: forgedToken,
                homeDirectory: "/Users/alice"
            )
            XCTFail("未由授权边界签发的伪造凭证应当拒绝")
        } catch let error as AIInterpreterError {
            XCTAssertEqual(error, .consentRequired)
        }
        XCTAssertEqual(transport.sendCount, 0)

        // 0.2 签发容量有界：超出 maxOutstandingConsents=2 时淘汰最早未消耗的 probeToken
        let fillerA = try authority.issueConsent(for: initialPreview, ttl: 60)
        _ = try authority.issueConsent(for: initialPreview, ttl: 60)
        do {
            _ = try await client.executeAuthorizedExplanation(
                preview: initialPreview,
                consent: probeToken,
                homeDirectory: "/Users/alice"
            )
            XCTFail("被容量淘汰的旧凭证应当拒绝")
        } catch let error as AIInterpreterError {
            XCTAssertEqual(error, .consentRequired)
        }
        _ = fillerA

        // 1. 配置代次漂移 -> consentRequired 且零传输调用
        let token1 = try authority.issueConsent(for: initialPreview, ttl: 60)
        authority.updateConfiguration(config)
        do {
            _ = try await client.executeAuthorizedExplanation(
                preview: initialPreview,
                consent: token1,
                homeDirectory: "/Users/alice"
            )
            XCTFail("配置代次漂移应当拒绝")
        } catch let error as AIInterpreterError {
            XCTAssertEqual(error, .consentRequired)
        }
        XCTAssertEqual(transport.sendCount, 0)

        let currentPreview = try await makePreviewForAuthority()
        let token2 = try authority.issueConsent(for: currentPreview, ttl: 60)

        // 2. 篡改预览摘要 -> consentRequired 且零传输调用
        let tamperedPreview = AIPreparedRequestPreview(
            targetContext: currentPreview.targetContext,
            locale: currentPreview.locale,
            envelope: currentPreview.envelope,
            canonicalRequestData: Data("{\"tampered\":true}".utf8),
            jsonPreview: "{\"tampered\":true}",
            envelopeSHA256: "0000",
            configurationGeneration: currentPreview.configurationGeneration,
            mode: currentPreview.mode,
            endpointURL: currentPreview.endpointURL
        )
        do {
            _ = try await client.executeAuthorizedExplanation(
                preview: tamperedPreview,
                consent: token2,
                homeDirectory: "/Users/alice"
            )
            XCTFail("篡改预览应当拒绝")
        } catch let error as AIInterpreterError {
            XCTAssertEqual(error, .consentRequired)
        }
        XCTAssertEqual(transport.sendCount, 0)

        // 3. 过期凭证 -> consentRequired 且零传输调用
        clock.advance(by: 120)
        do {
            _ = try await client.executeAuthorizedExplanation(
                preview: currentPreview,
                consent: token2,
                homeDirectory: "/Users/alice"
            )
            XCTFail("过期凭证应当拒绝")
        } catch let error as AIInterpreterError {
            XCTAssertEqual(error, .consentRequired)
        }
        XCTAssertEqual(transport.sendCount, 0)

        // 3.1 全序状态 A（撤回先于提交）：在挂起读取 Keychain 期间调用 revokeAllAndDisable -> 拒绝且零传输启动
        let revokeFirstPreview = try await makePreviewForAuthority()
        let revokeFirstToken = try authority.issueConsent(for: revokeFirstPreview, ttl: 60)
        let suspendingKeychain = SuspendingHookAIKeychainStore(secret: "sk-offline-secret-123") {
            authority.revokeAllAndDisable()
        }
        let revokeFirstClient = AIAuthorizedTransportClient(
            authority: authority,
            keychain: suspendingKeychain,
            transport: transport,
            denylist: denylist
        )
        do {
            _ = try await revokeFirstClient.executeAuthorizedExplanation(
                preview: revokeFirstPreview,
                consent: revokeFirstToken,
                homeDirectory: "/Users/alice"
            )
            XCTFail("撤回先于提交应当拒绝且零启动")
        } catch let error as AIInterpreterError {
            XCTAssertEqual(error, .consentRequired)
        }
        XCTAssertEqual(transport.sendCount, 0)

        // 3.2 全序状态 B（提交先于撤回）：锁内同步启动在途传输后调用 revokeAllAndDisable -> 立即触发取消句柄中止返回
        authority.updateConfiguration(config)
        let dispatchFirstPreview = try await makePreviewForAuthority()
        let dispatchFirstToken = try authority.issueConsent(for: dispatchFirstPreview, ttl: 60)
        let hangingTransport = HangingMockAITransport()
        let dispatchFirstClient = AIAuthorizedTransportClient(
            authority: authority,
            keychain: keychain,
            transport: hangingTransport,
            denylist: denylist
        )
        let inFlightTask = Task {
            try await dispatchFirstClient.executeAuthorizedExplanation(
                preview: dispatchFirstPreview,
                consent: dispatchFirstToken,
                homeDirectory: "/Users/alice"
            )
        }
        defer { inFlightTask.cancel() }
        try await hangingTransport.waitUntilStarted()
        authority.revokeAllAndDisable()
        do {
            _ = try await inFlightTask.value
            XCTFail("提交先于撤回后被撤回取消的传输不应成功返回")
        } catch let error as AIInterpreterError {
            guard case .networkFailure = error else {
                XCTFail("期望取消错误 networkFailure，实际为: \(error)")
                return
            }
        }
        XCTAssertTrue(hangingTransport.wasCancelled)

        // 4. 恢复配置并签发有效一次性凭证成功执行：附带 Bearer 头、无个人路径泄露、风险只升不降（R1 -> R3）
        authority.updateConfiguration(config)
        let activePreview = try await makePreviewForAuthority()
        let freshToken = try authority.issueConsent(for: activePreview, ttl: 60)
        let evaluation = try await client.executeAuthorizedExplanation(
            preview: activePreview,
            consent: freshToken,
            homeDirectory: "/Users/alice"
        )
        XCTAssertEqual(evaluation.effectiveRisk, .r3)
        XCTAssertEqual(transport.sendCount, 1)
        XCTAssertEqual(transport.lastAuthorizationHeader, "Bearer sk-offline-secret-123")
        let bodyString = String(data: transport.lastRequestBody ?? Data(), encoding: .utf8) ?? ""
        XCTAssertFalse(bodyString.contains("/Users/alice"))

        // 5. 同一凭证二次重放 -> consentRequired 且不再触发传输
        do {
            _ = try await client.executeAuthorizedExplanation(
                preview: activePreview,
                consent: freshToken,
                homeDirectory: "/Users/alice"
            )
            XCTFail("重放同一凭证应当拒绝")
        } catch let error as AIInterpreterError {
            XCTAssertEqual(error, .consentRequired)
        }
        XCTAssertEqual(transport.sendCount, 1)
    }

    func testEndpointPolicyAndHardenedSessionRejectInsecureRemoteNonLoopbackLocalAndRedirects() async throws {
        // 1. 端点安全策略：远端禁 HTTP/凭据/query，本地禁非回环
        let insecureRemote = try XCTUnwrap(URL(string: "http://ai.spaceguard.test/v1"))
        XCTAssertThrowsError(try AIEndpointPolicy.validateEndpointURL(insecureRemote, mode: .remote))
        let credRemote = try XCTUnwrap(URL(string: "https://user:pass@ai.spaceguard.test/v1"))
        XCTAssertThrowsError(try AIEndpointPolicy.validateEndpointURL(credRemote, mode: .remote))
        let nonLoopbackLocal = try XCTUnwrap(URL(string: "http://192.168.1.20:11434/v1"))
        XCTAssertThrowsError(try AIEndpointPolicy.validateEndpointURL(nonLoopbackLocal, mode: .local))
        let validLoopback = try XCTUnwrap(URL(string: "http://127.0.0.1:11434/v1/chat/completions"))
        XCTAssertEqual(try AIEndpointPolicy.validateEndpointURL(validLoopback, mode: .local), "127.0.0.1")

        let hardened = URLSessionAIHTTPTransport.makeHardenedConfiguration(timeoutSeconds: 15)
        XCTAssertEqual(hardened.requestCachePolicy, .reloadIgnoringLocalAndRemoteCacheData)
        XCTAssertNil(hardened.urlCache)
        XCTAssertFalse(hardened.httpShouldSetCookies)
        XCTAssertNil(hardened.httpCookieStorage)
        XCTAssertNil(hardened.urlCredentialStorage)
        XCTAssertEqual(hardened.tlsMinimumSupportedProtocolVersion, .TLSv12)

        // 2. 离线 URLProtocol 实测重定向拦截、分块超限熔断与端到端授权成功
        let host = "ai-\(UUID().uuidString.lowercased()).spaceguard.test"
        let redirectHost = "ai-redirect-\(UUID().uuidString.lowercased()).spaceguard.test"
        defer {
            StubAIURLProtocol.unregister(host: host)
            StubAIURLProtocol.unregister(host: redirectHost)
        }

        let validJSON = Data("""
        {
          "schemaVersion": "1.0",
          "ownerApp": "Tool",
          "category": "cache",
          "purpose": "离线协议响应。",
          "deleteConsequence": "重建缓存",
          "suggestedRisk": "R2",
          "confidence": 0.88,
          "recommendedAction": "trash_candidate"
        }
        """.utf8)

        StubAIURLProtocol.register(host: host) { req in
            switch req.url?.lastPathComponent {
            case "completions":
                return .success(statusCode: 200, chunks: [validJSON])
            case "redirect":
                let target = URL(string: "https://\(redirectHost)/v1") ?? URL(fileURLWithPath: "/")
                return .redirect(statusCode: 302, location: target)
            default:
                return .success(
                    statusCode: 200,
                    chunks: [Data(repeating: 0x41, count: 600), Data(repeating: 0x42, count: 600)]
                )
            }
        }
        StubAIURLProtocol.register(host: redirectHost) { _ in
            .success(statusCode: 200, chunks: [validJSON])
        }

        let transport = URLSessionAIHTTPTransport(protocolClasses: [StubAIURLProtocol.self])
        let redirectReq = URLRequest(url: try XCTUnwrap(URL(string: "https://\(host)/v1/redirect")))
        do {
            _ = try await transport.send(
                redirectReq,
                maxBytes: 2048,
                timeoutSeconds: 10,
                mode: .remote,
                allowedHosts: [host, redirectHost]
            )
            XCTFail("302 重定向应当被拦截")
        } catch let error as AIInterpreterError {
            guard case .policyBlocked = error else {
                XCTFail("期望 policyBlocked，实际为: \(error)")
                return
            }
        }
        XCTAssertEqual(StubAIURLProtocol.hitCount(forHost: redirectHost), 0)

        let hugeReq = URLRequest(url: try XCTUnwrap(URL(string: "https://\(host)/v1/huge")))
        do {
            _ = try await transport.send(
                hugeReq,
                maxBytes: 1000,
                timeoutSeconds: 10,
                mode: .remote,
                allowedHosts: [host]
            )
            XCTFail("超限响应应当熔断")
        } catch let error as AIInterpreterError {
            guard case .policyBlocked = error else {
                XCTFail("期望 policyBlocked，实际为: \(error)")
                return
            }
        }

        let endpoint = try XCTUnwrap(URL(string: "https://\(host)/v1/completions"))
        let config = AIProviderConfiguration(
            mode: .remote,
            endpointURL: endpoint,
            modelName: "gpt-test",
            keychainAccount: "acct",
            timeoutSeconds: 10
        )
        let keychain = InMemoryAIKeychainStore(initialSecrets: ["acct": "secret-token"])
        let denylist = HardcodedDenylist(homeDirectory: "/Users/alice")
        let interpreter = AIInterpreterActor(configuration: config, keychain: keychain, denylist: denylist)
        let target = AITargetSafetyContext(
            rawPath: "/Users/alice/Library/Caches/Tool",
            isDirectory: true,
            baselineClientRisk: .r1,
            hasVerifiedTargetBinding: true,
            hasTrustedEvidence: true
        )
        let preview = try await interpreter.previewRequestEnvelope(for: target, locale: .zhHans, homeDirectory: "/Users/alice")
        let authority = AIConsentAndConfigurationAuthority(configuration: config)
        let token = try authority.issueConsent(for: preview)
        let client = AIAuthorizedTransportClient(
            authority: authority,
            keychain: keychain,
            transport: transport,
            denylist: denylist
        )
        let result = try await client.executeAuthorizedExplanation(
            preview: preview,
            consent: token,
            homeDirectory: "/Users/alice"
        )
        XCTAssertEqual(result.effectiveRisk, .r2)
    }

    func testOneShotTransferStateGuaranteesOrderIndependentCancelReturn() async throws {
        let state = AIOneShotTransferState()
        XCTAssertNil(state.settle(.failure(AIInterpreterError.networkFailure(reason: "请求已取消"))))

        var shouldStart = true
        do {
            _ = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<AIHTTPResponse, Error>) in
                let attachment = state.attach(continuation: continuation)
                shouldStart = attachment.shouldStartTask
                if let immediate = attachment.immediateResult {
                    continuation.resume(with: immediate)
                }
            }
            XCTFail("先取消后登记应当立即抛出错误")
        } catch let error as AIInterpreterError {
            guard case .networkFailure = error else {
                XCTFail("期望 networkFailure，实际为: \(error)")
                return
            }
        }
        XCTAssertFalse(shouldStart)
        XCTAssertNil(state.settle(.success(AIHTTPResponse(statusCode: 200, body: Data("late".utf8)))))
    }

    func testCallerTaskCancellationRejectsBeforeDispatchAndCancelsInFlightOnceWithoutDisablingAuthority() async throws {
        let denylist = HardcodedDenylist(homeDirectory: "/Users/alice")
        let remoteURL = try XCTUnwrap(URL(string: "https://ai.spaceguard.test/v1/chat/completions"))
        let config = AIProviderConfiguration(
            mode: .remote,
            endpointURL: remoteURL,
            modelName: "gpt-test",
            keychainAccount: "acct",
            timeoutSeconds: 15
        )
        let interpreter = AIInterpreterActor(
            configuration: config,
            keychain: InMemoryAIKeychainStore(initialSecrets: ["acct": "secret"]),
            denylist: denylist
        )
        let target = AITargetSafetyContext(
            rawPath: "/Users/alice/Library/Caches/Tool",
            isDirectory: true,
            baselineClientRisk: .r1,
            hasVerifiedTargetBinding: true,
            hasTrustedEvidence: true
        )
        let preview = try await interpreter.previewRequestEnvelope(for: target, locale: .zhHans, homeDirectory: "/Users/alice")
        let authority = AIConsentAndConfigurationAuthority(configuration: config)

        // 1. 提交前调用任务取消：在异步读取 Keychain 期间取消该 Task（绝不关闭 authority 配置）
        let preCancelToken = try authority.issueConsent(for: preview)
        let countingTransport = CountingMockAITransport(responseBody: Data())
        let taskHolder = TaskCancellationHolder()
        let hookKeychain = SuspendingHookAIKeychainStore(secret: "secret") {
            taskHolder.cancel()
        }
        let preCancelClient = AIAuthorizedTransportClient(
            authority: authority,
            keychain: hookKeychain,
            transport: countingTransport,
            denylist: denylist
        )
        let preCancelTask = Task {
            try await preCancelClient.executeAuthorizedExplanation(
                preview: preview,
                consent: preCancelToken,
                homeDirectory: "/Users/alice"
            )
        }
        taskHolder.set(preCancelTask)
        do {
            _ = try await preCancelTask.value
            XCTFail("提交前取消的调用任务应当拒绝外发")
        } catch let error as AIInterpreterError {
            guard case .networkFailure = error else {
                XCTFail("期望取消错误 networkFailure，实际为: \(error)")
                return
            }
        }
        XCTAssertEqual(countingTransport.sendCount, 0)
        XCTAssertEqual(authority.currentConfigurationState().configuration.mode, .remote)

        // 验证提交前取消未消费 preCancelToken：同一令牌仍可由后续未取消调用正常核销使用
        let validResponseJSON = Data("""
        {
          "schemaVersion": "1.0",
          "ownerApp": "Tool",
          "category": "cache",
          "purpose": "验证未消耗令牌",
          "deleteConsequence": "重建缓存",
          "suggestedRisk": "R1",
          "confidence": 0.9,
          "recommendedAction": "trash_candidate"
        }
        """.utf8)
        let verifyUnconsumedTransport = CountingMockAITransport(responseBody: validResponseJSON)
        let verifyUnconsumedClient = AIAuthorizedTransportClient(
            authority: authority,
            keychain: InMemoryAIKeychainStore(initialSecrets: ["acct": "secret"]),
            transport: verifyUnconsumedTransport,
            denylist: denylist
        )
        let unconsumedEval = try await verifyUnconsumedClient.executeAuthorizedExplanation(
            preview: preview,
            consent: preCancelToken,
            homeDirectory: "/Users/alice"
        )
        XCTAssertEqual(unconsumedEval.effectiveRisk, .r1)
        XCTAssertEqual(verifyUnconsumedTransport.sendCount, 1)

        // 1.1 纯内存验证 AICallDispatchGate「取消 vs 提交」原子决策
        let cancelFirstGate = AICallDispatchGate()
        XCTAssertNil(cancelFirstGate.requestCancel())
        XCTAssertFalse(cancelFirstGate.beginCommitDecision())

        final class CounterBox: @unchecked Sendable {
            private let lock = NSLock()
            private var n = 0
            var count: Int { lock.withLock { n } }
            func inc() { lock.withLock { n += 1 } }
        }
        let midCancelCounter = CounterBox()
        let commitFirstGate = AICallDispatchGate()
        XCTAssertTrue(commitFirstGate.beginCommitDecision())
        XCTAssertNil(commitFirstGate.requestCancel())
        let deferredCancel = commitFirstGate.finishCommitDecision { midCancelCounter.inc() }
        XCTAssertNotNil(deferredCancel)
        deferredCancel?()
        XCTAssertNil(commitFirstGate.requestCancel())
        XCTAssertEqual(midCancelCounter.count, 1)

        // 2. 在途时调用任务取消：仅取消调用方 Task（不撤回全局配置），单次触发取消句柄并保证只结束一次
        let inFlightToken = try authority.issueConsent(for: preview)
        let hangingTransport = HangingMockAITransport()
        let inFlightClient = AIAuthorizedTransportClient(
            authority: authority,
            keychain: InMemoryAIKeychainStore(initialSecrets: ["acct": "secret"]),
            transport: hangingTransport,
            denylist: denylist
        )
        let inFlightTask = Task {
            try await inFlightClient.executeAuthorizedExplanation(
                preview: preview,
                consent: inFlightToken,
                homeDirectory: "/Users/alice"
            )
        }
        defer { inFlightTask.cancel() }
        try await hangingTransport.waitUntilStarted()
        inFlightTask.cancel()
        do {
            _ = try await inFlightTask.value
            XCTFail("在途取消的调用任务不应成功返回")
        } catch let error as AIInterpreterError {
            guard case .networkFailure = error else {
                XCTFail("期望取消错误 networkFailure，实际为: \(error)")
                return
            }
        }
        XCTAssertTrue(hangingTransport.wasCancelled)
        XCTAssertEqual(hangingTransport.cancelCount, 1)
        // 全局配置仍保持启用，不靠全局关闭代替单次调用取消；即使随后撤回也不会二次触发该句柄
        XCTAssertEqual(authority.currentConfigurationState().configuration.mode, .remote)
        authority.revokeAllAndDisable()
        XCTAssertEqual(hangingTransport.cancelCount, 1)
    }

    func testHangingMockAITransportBoundedStartGate() async throws {
        // 1. start 先于 waitUntilStarted 完成时立即返回
        let preStarted = HangingMockAITransport(label: "ai-prestarted")
        let dummyRequest = URLRequest(url: try XCTUnwrap(URL(string: "https://ai.spaceguard.test/v1/chat/completions")))
        _ = preStarted.start(
            dummyRequest,
            maxBytes: 1024,
            timeoutSeconds: 1,
            mode: .remote,
            allowedHosts: ["ai.spaceguard.test"]
        ) { _ in }
        try await preStarted.waitUntilStarted(timeoutSeconds: 0.2)

        // 2. 未启动时短超时抛出带准确标签的超时错误，且后续 start 不会二次唤醒或崩溃
        let timedOutTransport = HangingMockAITransport(label: "ai-timeout-gate")
        do {
            try await timedOutTransport.waitUntilStarted(timeoutSeconds: 0.05)
            XCTFail("未启动的同步门应当按时抛出超时错误")
        } catch let error as AIProtocolGateTimeoutError {
            XCTAssertEqual(error.label, "ai-timeout-gate")
        }
        XCTAssertFalse(timedOutTransport.finishStart(.success(())))

        // 3. 已预先取消的任务：先确认任务取消再允许调用 waitUntilStarted，绝不登记 waiter 且立即抛出 CancellationError
        let preCancelledTransport = HangingMockAITransport(label: "ai-precancelled")
        let preCancelEntered = BoundedAIProtocolGate(label: "ai-precancel-entered")
        let allowPreCancelCall = BoundedAIProtocolGate(label: "ai-precancel-allow")
        defer {
            preCancelEntered.finish(.success(()))
            allowPreCancelCall.finish(.success(()))
        }
        let preCancelledTask = Task {
            preCancelEntered.finish(.success(()))
            try await allowPreCancelCall.wait(timeoutSeconds: 1.0, cancelOnTaskCancellation: false)
            XCTAssertTrue(Task.isCancelled)
            try await preCancelledTransport.waitUntilStarted(timeoutSeconds: 1.0)
        }
        defer { preCancelledTask.cancel() }
        try await preCancelEntered.wait(timeoutSeconds: 1.0)
        preCancelledTask.cancel()
        allowPreCancelCall.finish(.success(()))
        do {
            try await preCancelledTask.value
            XCTFail("预先取消的等待应当抛出 CancellationError")
        } catch is CancellationError {}
        XCTAssertFalse(preCancelledTransport.didRegisterWaiter)

        // 4. 等待途中外部取消：等真实 waiter 已登记后触发取消，立即唤醒并抛出 CancellationError
        let midCancelTransport = HangingMockAITransport(label: "ai-midcancel")
        let midWaiterRegistered = BoundedAIProtocolGate(label: "ai-midcancel-registered")
        defer { midWaiterRegistered.finish(.success(())) }
        let waitTask = Task {
            try await midCancelTransport.waitUntilStarted(timeoutSeconds: 1.0) {
                midWaiterRegistered.finish(.success(()))
            }
        }
        defer { waitTask.cancel() }
        try await midWaiterRegistered.wait(timeoutSeconds: 1.0)
        waitTask.cancel()
        do {
            try await waitTask.value
            XCTFail("外部取消等待任务应当抛出 CancellationError")
        } catch is CancellationError {}
        XCTAssertTrue(midCancelTransport.didRegisterWaiter)

        // 5. 同步门重复终结仅首次胜出返回 true，后续返回 false
        let singleOutcome = HangingMockAITransport(label: "ai-single-outcome")
        XCTAssertTrue(singleOutcome.finishStart(.success(())))
        XCTAssertFalse(singleOutcome.finishStart(.failure(AIProtocolGateTimeoutError(label: "duplicate"))))
    }
}

private final class TaskCancellationHolder: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<AIRiskGateEvaluation, Error>?
    private var cancelPending = false

    func set(_ t: Task<AIRiskGateEvaluation, Error>) {
        let shouldCancel = lock.withLock { () -> Bool in
            task = t
            return cancelPending
        }
        if shouldCancel { t.cancel() }
    }

    func cancel() {
        let target = lock.withLock { () -> Task<AIRiskGateEvaluation, Error>? in
            cancelPending = true
            return task
        }
        target?.cancel()
    }
}

private actor SuspendingHookAIKeychainStore: AIKeychainStoring {
    private let secret: String
    private let onReadHook: @Sendable () async -> Void

    init(secret: String, onReadHook: @escaping @Sendable () async -> Void) {
        self.secret = secret
        self.onReadHook = onReadHook
    }

    func readSecret(account: String) async throws -> String? {
        await onReadHook()
        return secret
    }

    func saveSecret(_ secret: String, account: String) async throws {}
    func deleteSecret(account: String) async throws {}
}

private final class CountingMockAITransport: AIHTTPTransporting, @unchecked Sendable {
    private let lock = NSLock()
    private let responseBody: Data
    private var _sendCount = 0
    private var _lastAuthorizationHeader: String?
    private var _lastRequestBody: Data?

    var sendCount: Int { lock.withLock { _sendCount } }
    var lastAuthorizationHeader: String? { lock.withLock { _lastAuthorizationHeader } }
    var lastRequestBody: Data? { lock.withLock { _lastRequestBody } }

    init(responseBody: Data) {
        self.responseBody = responseBody
    }

    func start(
        _ request: URLRequest,
        maxBytes: Int,
        timeoutSeconds: TimeInterval,
        mode: AIProviderMode,
        allowedHosts: Set<String>,
        completion: @escaping @Sendable (Result<AIHTTPResponse, Error>) -> Void
    ) -> @Sendable () -> Void {
        lock.withLock {
            _sendCount += 1
            _lastAuthorizationHeader = request.value(forHTTPHeaderField: "Authorization")
            _lastRequestBody = request.httpBody
        }
        completion(.success(AIHTTPResponse(statusCode: 200, body: responseBody, finalURL: request.url)))
        return {}
    }
}

private struct AIProtocolGateTimeoutError: Error, Equatable, Sendable {
    let label: String
}

/// 受锁保护的单终态有界同步门：严格锁外唤醒，支持有界超时、任务取消清理及 waiter 登记观测。
private final class BoundedAIProtocolGate: @unchecked Sendable {
    private enum State {
        case pending
        case waiting(CheckedContinuation<Void, Error>)
        case completed(Result<Void, Error>)
    }

    private let label: String
    private let lock = NSLock()
    private var state: State = .pending
    private var registeredWaiter = false

    init(label: String) {
        self.label = label
    }

    var didRegisterWaiter: Bool {
        lock.withLock { registeredWaiter }
    }

    @discardableResult
    func finish(_ result: Result<Void, Error>) -> Bool {
        let outcome: (didTransition: Bool, continuation: CheckedContinuation<Void, Error>?) = lock.withLock {
            switch state {
            case .pending:
                state = .completed(result)
                return (true, nil)
            case let .waiting(continuation):
                state = .completed(result)
                return (true, continuation)
            case .completed:
                return (false, nil)
            }
        }
        outcome.continuation?.resume(with: result)
        return outcome.didTransition
    }

    func wait(
        timeoutSeconds: TimeInterval = 2.0,
        cancelOnTaskCancellation: Bool = true,
        onWaiterRegistered: (@Sendable () -> Void)? = nil
    ) async throws {
        let timeoutTask = Task.detached { [weak self] in
            try? await Task.sleep(for: .seconds(timeoutSeconds))
            guard !Task.isCancelled, let self else { return }
            self.finish(.failure(AIProtocolGateTimeoutError(label: self.label)))
        }
        defer { timeoutTask.cancel() }

        let registerAndAwait: () async throws -> Void = {
            try await withCheckedThrowingContinuation { continuation in
                if cancelOnTaskCancellation, Task.isCancelled {
                    self.finish(.failure(CancellationError()))
                }
                let outcome: (immediate: Result<Void, Error>?, didWait: Bool) = self.lock.withLock {
                    switch self.state {
                    case .pending:
                        self.state = .waiting(continuation)
                        self.registeredWaiter = true
                        return (nil, true)
                    case .waiting:
                        return (.failure(AIProtocolGateTimeoutError(label: "\(self.label):duplicate-waiter")), false)
                    case let .completed(result):
                        return (result, false)
                    }
                }
                if outcome.didWait {
                    onWaiterRegistered?()
                }
                if let immediate = outcome.immediate {
                    continuation.resume(with: immediate)
                }
            }
        }

        if cancelOnTaskCancellation {
            try await withTaskCancellationHandler {
                try await registerAndAwait()
            } onCancel: {
                self.finish(.failure(CancellationError()))
            }
        } else {
            try await registerAndAwait()
        }
    }
}

private final class HangingMockAITransport: AIHTTPTransporting, @unchecked Sendable {
    private let startGate: BoundedAIProtocolGate
    private let lock = NSLock()
    private var _cancelCount = 0

    init(label: String = "HangingMockAITransport.start") {
        self.startGate = BoundedAIProtocolGate(label: label)
    }

    var wasCancelled: Bool { lock.withLock { _cancelCount > 0 } }
    var cancelCount: Int { lock.withLock { _cancelCount } }
    var didRegisterWaiter: Bool { startGate.didRegisterWaiter }

    @discardableResult
    func finishStart(_ result: Result<Void, Error>) -> Bool {
        startGate.finish(result)
    }

    func waitUntilStarted(
        timeoutSeconds: TimeInterval = 2.0,
        onWaiterRegistered: (@Sendable () -> Void)? = nil
    ) async throws {
        try await startGate.wait(
            timeoutSeconds: timeoutSeconds,
            onWaiterRegistered: onWaiterRegistered
        )
    }

    func start(
        _ request: URLRequest,
        maxBytes: Int,
        timeoutSeconds: TimeInterval,
        mode: AIProviderMode,
        allowedHosts: Set<String>,
        completion: @escaping @Sendable (Result<AIHTTPResponse, Error>) -> Void
    ) -> @Sendable () -> Void {
        finishStart(.success(()))

        return { [weak self] in
            self?.lock.withLock {
                self?._cancelCount += 1
            }
            completion(.failure(AIInterpreterError.networkFailure(reason: "请求已取消")))
        }
    }
}

private final class StubAIURLProtocol: URLProtocol, @unchecked Sendable {
    enum StubAction: Sendable {
        case success(statusCode: Int, chunks: [Data])
        case redirect(statusCode: Int, location: URL)
    }

    private static let lock = NSLock()
    private nonisolated(unsafe) static var routes: [String: @Sendable (URLRequest) -> StubAction] = [:]
    private nonisolated(unsafe) static var hitCounts: [String: Int] = [:]

    static func register(host: String, handler: @escaping @Sendable (URLRequest) -> StubAction) {
        lock.withLock {
            routes[host.lowercased()] = handler
            hitCounts[host.lowercased()] = 0
        }
    }

    static func unregister(host: String) {
        lock.withLock {
            routes.removeValue(forKey: host.lowercased())
            hitCounts.removeValue(forKey: host.lowercased())
        }
    }

    static func hitCount(forHost host: String) -> Int {
        lock.withLock { hitCounts[host.lowercased()] ?? 0 }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        guard let host = request.url?.host?.lowercased() else { return false }
        return lock.withLock { routes[host] != nil }
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    private var isStopped = false

    override func startLoading() {
        guard let url = request.url, let host = url.host?.lowercased() else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let handler: (@Sendable (URLRequest) -> StubAction)? = Self.lock.withLock {
            Self.hitCounts[host, default: 0] += 1
            return Self.routes[host]
        }
        guard let handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }

        switch handler(request) {
        case let .success(statusCode, chunks):
            guard !isStopped,
                  let response = HTTPURLResponse(
                      url: url,
                      statusCode: statusCode,
                      httpVersion: "HTTP/1.1",
                      headerFields: [:]
                  ) else { return }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            for chunk in chunks {
                if isStopped { return }
                client?.urlProtocol(self, didLoad: chunk)
            }
            if !isStopped {
                client?.urlProtocolDidFinishLoading(self)
            }
        case let .redirect(statusCode, location):
            guard !isStopped,
                  let response = HTTPURLResponse(
                      url: url,
                      statusCode: statusCode,
                      httpVersion: "HTTP/1.1",
                      headerFields: ["Location": location.absoluteString]
                  ) else { return }
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: location), redirectResponse: response)
        }
    }

    override func stopLoading() {
        isStopped = true
    }
}
