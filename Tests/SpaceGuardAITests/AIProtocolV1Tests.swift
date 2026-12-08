import Foundation
import SpaceGuardCore
import SpaceGuardRules
import XCTest
@testable import SpaceGuardAI

/// 本地替身传输适配器，用于隔离测试，绝不发起任何真实网络请求。
private actor MockAITransport: AITransporting {
    enum StubBehavior: Sendable {
        case success(Data)
        case error(AIInterpreterError)
    }

    private let sendBehavior: StubBehavior
    private let connectivityError: AIInterpreterError?
    private(set) var sendCallCount: Int = 0
    private(set) var lastRequestData: Data?

    init(sendBehavior: StubBehavior, connectivityError: AIInterpreterError? = nil) {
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
        if let connectivityError {
            throw connectivityError
        }
    }
}

/// Protocol v1 脱敏信封、客户端风险门禁、错误分类与本地规则自沉淀测试。
final class AIProtocolV1Tests: XCTestCase {
    private let testHome = "/Users/alice"
    private lazy var denylist = HardcodedDenylist(homeDirectory: testHome)

    // MARK: - 1. Request Envelope 脱敏与字段约束

    func testRequestEnvelopeMasksHomePathLimitsSamplesAndForcesFileContentsReadFalse() throws {
        let samples = (1...28).map { "subitem-\($0).cache" }
        let timestamps = TimestampSet(
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            modifiedAt: Date(timeIntervalSince1970: 1_700_001_000),
            accessedAt: Date(timeIntervalSince1970: 1_700_002_000),
            firstSeenAt: Date(timeIntervalSince1970: 1_700_003_000)
        )

        let envelope = try ProtocolV1Codec.buildRequestEnvelope(
            rawPath: "/Users/alice/Library/Caches/com.example.tool",
            homeDirectory: testHome,
            locale: .zhHans,
            nodeType: .directory,
            allocatedBytes: 4_096_000,
            logicalBytes: 4_000_000,
            fileCount: 42,
            extensionHistogram: ["cache": 30, "log": 12],
            sampleEntries: samples,
            timestamps: timestamps,
            gitStatusSummary: AIGitStatusSummary(isGitRepository: false, isDirty: false, hasUnpushedCommits: false)
        )

        XCTAssertEqual(envelope.protocolVersion, "1.0")
        XCTAssertEqual(envelope.locale, .zhHans)
        XCTAssertEqual(envelope.maskedPath, "~/Library/Caches/com.example.tool")
        XCTAssertFalse(envelope.maskedPath.contains("alice"))
        XCTAssertEqual(envelope.sampleEntries.count, 20)
        XCTAssertFalse(envelope.fileContentsRead)

        let jsonPreview = try ProtocolV1Codec.encodeRequestEnvelopeJSONString(envelope)
        XCTAssertTrue(jsonPreview.contains("\"fileContentsRead\" : false"))
        XCTAssertTrue(jsonPreview.contains("\"maskedPath\" : \"~/Library/Caches/com.example.tool\""))
        XCTAssertFalse(jsonPreview.contains("/Users/alice"))
    }

    func testRequestEnvelopeRejectsInvalidOrUnmaskedPaths() {
        let now = TimestampSet(firstSeenAt: Date())
        XCTAssertThrowsError(
            try ProtocolV1Codec.buildRequestEnvelope(
                rawPath: "relative/path",
                homeDirectory: testHome,
                locale: .en,
                nodeType: .directory,
                allocatedBytes: 0,
                logicalBytes: 0,
                fileCount: 0,
                extensionHistogram: [:],
                sampleEntries: [],
                timestamps: now,
                gitStatusSummary: nil
            )
        ) { error in
            guard case .invalidInputPath = error as? AIInterpreterError else {
                return XCTFail("预期返回 invalidInputPath，实际：\(error)")
            }
        }

        XCTAssertThrowsError(
            try ProtocolV1Codec.buildRequestEnvelope(
                rawPath: "/tmp/bad\0path",
                homeDirectory: testHome,
                locale: .en,
                nodeType: .directory,
                allocatedBytes: 0,
                logicalBytes: 0,
                fileCount: 0,
                extensionHistogram: [:],
                sampleEntries: [],
                timestamps: now,
                gitStatusSummary: nil
            )
        )
    }

    // MARK: - 2. 风险只升不降客户端门禁

    func testRiskGateElevatesR0ToR4WhenHittingHardcodedDenylist() throws {
        let mockResponse = try AIResponseSchemaV1(
            ownerApp: "OpenSSH",
            category: .cache,
            purpose: "SSH 缓存",
            deleteConsequence: "需要重新生成",
            suggestedRisk: .r0,
            confidence: 0.99,
            recommendedAction: .trashCandidate
        )

        let context = AITargetSafetyContext(
            rawPath: "/Users/alice/.ssh",
            isDirectory: true
        )
        let evaluation = AIRiskPolicyGate.applyClientSafetyGate(
            response: mockResponse,
            targetContext: context,
            denylist: denylist
        )

        XCTAssertEqual(evaluation.suggestedRisk, .r0)
        XCTAssertEqual(evaluation.clientMinimumRisk, .r4)
        XCTAssertEqual(evaluation.effectiveRisk, .r4)
        XCTAssertTrue(evaluation.wasElevatedByClient)
        XCTAssertNotNil(evaluation.denylistMatch)
    }

    func testRiskGateElevatesR0ToR3ForDirtyGitWorktreeAndR2ForUnknownPermission() throws {
        let mockResponse = try AIResponseSchemaV1(
            ownerApp: "Cargo",
            category: .devBuild,
            purpose: "Rust 构建产物",
            deleteConsequence: "需要重新编译",
            suggestedRisk: .r0,
            confidence: 0.9,
            recommendedAction: .trashCandidate
        )

        let dirtyGitContext = AITargetSafetyContext(
            rawPath: "/Users/alice/Projects/demo/.worktrees/feature",
            isDirectory: true,
            gitStatusSummary: AIGitStatusSummary(
                isGitRepository: true,
                isDirty: true,
                hasUnpushedCommits: false,
                branch: "feat/test"
            )
        )
        let dirtyEval = AIRiskPolicyGate.applyClientSafetyGate(
            response: mockResponse,
            targetContext: dirtyGitContext,
            denylist: denylist
        )
        XCTAssertEqual(dirtyEval.effectiveRisk, .r3)
        XCTAssertTrue(dirtyEval.wasElevatedByClient)

        let unknownPermContext = AITargetSafetyContext(
            rawPath: "/Users/alice/Library/Caches/unknown-dir",
            isDirectory: true,
            hasUnknownPermission: true
        )
        let unknownPermEval = AIRiskPolicyGate.applyClientSafetyGate(
            response: mockResponse,
            targetContext: unknownPermContext,
            denylist: denylist
        )
        XCTAssertEqual(unknownPermEval.effectiveRisk, .r2)
        XCTAssertTrue(unknownPermEval.wasElevatedByClient)
    }

    // MARK: - 3. 严格区分错误类型与默认关闭状态

    func testDefaultOffRequiresConsentAndSeparatesTransportErrors() async throws {
        let target = AITargetSafetyContext(rawPath: "/Users/alice/Library/Caches/com.test.app")

        // 默认关闭（mode == .off）
        let defaultActor = AIInterpreterActor(denylist: denylist)
        let initialConfig = await defaultActor.currentConfiguration()
        XCTAssertEqual(initialConfig.mode, .off)

        let offDiagnostic = await defaultActor.diagnoseConnectivity()
        guard case .disabledOrUnconfigured = offDiagnostic else {
            return XCTFail("默认关闭应诊断为 disabledOrUnconfigured，实际：\(offDiagnostic)")
        }

        // 未授权不发送请求
        let mockTransport = MockAITransport(sendBehavior: .success(Data()))
        let localConfig = AIProviderConfiguration(
            mode: .local,
            endpointURL: URL(string: "http://127.0.0.1:11434/v1/chat/completions"),
            modelName: "qwen2.5:7b"
        )
        let consentActor = AIInterpreterActor(
            configuration: localConfig,
            transport: mockTransport,
            denylist: denylist
        )
        do {
            _ = try await consentActor.explain(target: target, locale: .zhHans, userConsentGranted: false)
            XCTFail("未授权应抛出 consentRequired")
        } catch let error as AIInterpreterError {
            XCTAssertEqual(error, .consentRequired)
        }
        let callCountAfterDenied = await mockTransport.sendCallCount
        XCTAssertEqual(callCountAfterDenied, 0)

        // 超时错误区分
        let timeoutTransport = MockAITransport(
            sendBehavior: .error(.timeout(seconds: 30)),
            connectivityError: .timeout(seconds: 30)
        )
        let timeoutActor = AIInterpreterActor(
            configuration: localConfig,
            transport: timeoutTransport,
            denylist: denylist
        )
        let timeoutDiag = await timeoutActor.diagnoseConnectivity()
        XCTAssertEqual(timeoutDiag, .timeout(30))
        do {
            _ = try await timeoutActor.explain(target: target, locale: .zhHans, userConsentGranted: true)
            XCTFail("预期抛出 timeout")
        } catch let error as AIInterpreterError {
            XCTAssertEqual(error, .timeout(seconds: 30))
        }

        // 传输失败区分
        let networkTransport = MockAITransport(
            sendBehavior: .error(.networkFailure(reason: "connection refused")),
            connectivityError: .networkFailure(reason: "connection refused")
        )
        let networkActor = AIInterpreterActor(
            configuration: localConfig,
            transport: networkTransport,
            denylist: denylist
        )
        let networkDiag = await networkActor.diagnoseConnectivity()
        XCTAssertEqual(networkDiag, .networkFailure("connection refused"))

        // 非法 JSON 响应（越界 confidence / schemaVersion != 1.0 / 缺失字段）
        let badPayloads = [
            #"{"schemaVersion":"2.0","ownerApp":"X","category":"cache","purpose":"P","deleteConsequence":"D","suggestedRisk":"R1","confidence":0.8,"recommendedAction":"trash_candidate"}"#,
            #"{"schemaVersion":"1.0","ownerApp":"X","category":"cache","purpose":"P","deleteConsequence":"D","suggestedRisk":"R1","confidence":1.5,"recommendedAction":"trash_candidate"}"#,
            #"{"schemaVersion":"1.0","ownerApp":"X","category":"invalid_cat","purpose":"P","deleteConsequence":"D","suggestedRisk":"R1","confidence":0.8,"recommendedAction":"trash_candidate"}"#,
            #"{"schemaVersion":"1.0","ownerApp":"X"}"#
        ]
        for badJSON in badPayloads {
            let badTransport = MockAITransport(sendBehavior: .success(Data(badJSON.utf8)))
            let badActor = AIInterpreterActor(
                configuration: localConfig,
                transport: badTransport,
                denylist: denylist
            )
            do {
                _ = try await badActor.explain(target: target, locale: .zhHans, userConsentGranted: true)
                XCTFail("非法 JSON 应当被拒绝：\(badJSON)")
            } catch let error as AIInterpreterError {
                guard case .invalidResponseJSON = error else {
                    return XCTFail("预期 invalidResponseJSON，实际：\(error)")
                }
            }
        }
    }

    // MARK: - 4. 本地规则自沉淀（Layer 1 JSON & RulePackParser 强校验）

    func testLocalRuleDistillerProducesValidDefaultUnselectedRuleAndBlocksDenylist() throws {
        let validResponse = try AIResponseSchemaV1(
            ownerApp: "ExampleIDE",
            category: .cache,
            purpose: "索引缓存目录",
            deleteConsequence: "下次启动自动重建索引",
            suggestedRisk: .r1,
            confidence: 0.92,
            recommendedAction: .trashCandidate
        )

        let cachePath = "/Users/alice/Library/Caches/ExampleIDE"
        let cacheEval = AIRiskPolicyGate.applyClientSafetyGate(
            response: validResponse,
            targetContext: AITargetSafetyContext(rawPath: cachePath, isDirectory: true),
            denylist: denylist
        )
        let distilled = try LocalRuleDistiller.distill(
            evaluation: cacheEval,
            rawPath: cachePath,
            isDirectory: true,
            denylist: denylist
        )

        XCTAssertEqual(distilled.rulePack.source, .local)
        XCTAssertEqual(distilled.rule.risk, .r1)
        XCTAssertFalse(distilled.rule.defaultSelected)
        XCTAssertEqual(distilled.rule.match.path, "~/Library/Caches/ExampleIDE")
        XCTAssertEqual(distilled.rule.match.scope, .exact)

        // 验证可再次通过 RulePackParser.parse(..., source: .local)
        let reparsed = try RulePackParser.parse(distilled.jsonData, source: .local)
        XCTAssertEqual(reparsed.rules.count, 1)
        XCTAssertFalse(reparsed.rules[0].defaultSelected)

        // 命中 Denylist 时拒绝沉淀为可清理规则
        let sshPath = "/Users/alice/.ssh"
        let sshEval = AIRiskPolicyGate.applyClientSafetyGate(
            response: validResponse,
            targetContext: AITargetSafetyContext(rawPath: sshPath, isDirectory: true),
            denylist: denylist
        )
        XCTAssertThrowsError(
            try LocalRuleDistiller.distill(
                evaluation: sshEval,
                rawPath: sshPath,
                isDirectory: true,
                denylist: denylist
            )
        ) { error in
            guard case .policyBlocked = error as? AIInterpreterError else {
                return XCTFail("命中 Denylist 沉淀规则应返回 policyBlocked，实际：\(error)")
            }
        }
    }

    // MARK: - 5. 端到端 Mock 解释闭环与预览脱敏

    func testEndToEndMockExplainWithRemoteKeychainReference() async throws {
        let keychain = InMemoryAIKeychainStore(initialSecrets: ["remote-openai-account": "sk-test-token"])
        let responseJSON = """
        {
          "schemaVersion": "1.0",
          "ownerApp": "Homebrew",
          "category": "cache",
          "purpose": "Homebrew 下载缓存",
          "deleteConsequence": "清理后仅在下次安装时重新下载归档包",
          "suggestedRisk": "R1",
          "confidence": 0.95,
          "recommendedAction": "trash_candidate",
          "evidenceBasis": ["目录位于 ~/Library/Caches/Homebrew"]
        }
        """
        let transport = MockAITransport(sendBehavior: .success(Data(responseJSON.utf8)))
        let remoteConfig = AIProviderConfiguration(
            mode: .remote,
            endpointURL: URL(string: "https://api.example.com/v1/chat/completions"),
            modelName: "gpt-4o-mini",
            keychainAccount: "remote-openai-account"
        )
        let actor = AIInterpreterActor(
            configuration: remoteConfig,
            transport: transport,
            keychain: keychain,
            denylist: denylist
        )

        let target = AITargetSafetyContext(
            rawPath: "/Users/alice/Library/Caches/Homebrew",
            isDirectory: true,
            allocatedBytes: 12_345_678,
            logicalBytes: 12_000_000,
            fileCount: 15,
            sampleEntries: ["downloads", "api"]
        )

        let preview = try await actor.previewRequestEnvelope(for: target, locale: .en)
        XCTAssertEqual(preview.envelope.locale, .en)
        XCTAssertEqual(preview.envelope.maskedPath, "~/Library/Caches/Homebrew")
        XCTAssertFalse(preview.envelope.fileContentsRead)

        let evaluation = try await actor.explain(
            target: target,
            locale: .en,
            userConsentGranted: true
        )
        XCTAssertEqual(evaluation.effectiveRisk, .r1)
        XCTAssertFalse(evaluation.wasElevatedByClient)
        XCTAssertEqual(evaluation.response.ownerApp, "Homebrew")
    }
}
