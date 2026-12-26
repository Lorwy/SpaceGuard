import CryptoKit
import Foundation
import SpaceGuardCore
@testable import SpaceGuardRules
import SpaceGuardStorage
import SQLite3
import Testing

private let otaFixtureHome = "/Users/OTAFixture"

private enum OTATestGateError: Error, Equatable, Sendable {
    case timedOut(String)
}

/// 受锁保护的单终态同步门：无论 `finish` 发生在 `register` 之前还是之后，
/// 均只消费一次终态结果且不在持锁期间唤醒 continuation。
private final class BoundedOTAGate<Value: Sendable>: @unchecked Sendable {
    private enum State {
        case pending
        case waiting(CheckedContinuation<Value, Error>)
        case completed(Result<Value, Error>)
    }

    let label: String
    private let lock = NSLock()
    private var state: State = .pending

    init(label: String) {
        self.label = label
    }

    var isCompleted: Bool {
        lock.withLock {
            if case .completed = state {
                return true
            }
            return false
        }
    }

    @discardableResult
    func finish(_ result: Result<Value, Error>) -> Bool {
        let outcome: (didFinish: Bool, waiterToResume: CheckedContinuation<Value, Error>?) = lock.withLock {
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
        outcome.waiterToResume?.resume(with: result)
        return outcome.didFinish
    }

    func register(_ continuation: CheckedContinuation<Value, Error>) -> Result<Value, Error>? {
        lock.withLock {
            switch state {
            case .pending:
                state = .waiting(continuation)
                return nil
            case .waiting:
                return .failure(OTATestGateError.timedOut("\(label): duplicate waiter"))
            case let .completed(result):
                return result
            }
        }
    }

    func wait(timeoutSeconds: Double = 2.0) async throws -> Value {
        try await awaitBoundedOTAGate(self, timeoutSeconds: timeoutSeconds)
    }
}

private func awaitBoundedOTAGate<Value: Sendable>(
    _ gate: BoundedOTAGate<Value>,
    timeoutSeconds: Double = 2.0
) async throws -> Value {
    let timeoutTask = Task {
        try? await Task.sleep(for: .seconds(timeoutSeconds))
        guard !Task.isCancelled else { return }
        gate.finish(.failure(OTATestGateError.timedOut(gate.label)))
    }
    defer { timeoutTask.cancel() }

    return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { continuation in
            if Task.isCancelled {
                gate.finish(.failure(CancellationError()))
            }
            if let immediate = gate.register(continuation) {
                continuation.resume(with: immediate)
            }
        }
    } onCancel: {
        gate.finish(.failure(CancellationError()))
    }
}

private struct OTAFetchSuspensionHandle: Sendable {
    let enteredGate: BoundedOTAGate<Void>
    let releaseGate: BoundedOTAGate<Void>
    let timeoutSeconds: Double

    init(label: String, timeoutSeconds: Double = 2.0) {
        self.enteredGate = BoundedOTAGate<Void>(label: "\(label).entered")
        self.releaseGate = BoundedOTAGate<Void>(label: "\(label).release")
        self.timeoutSeconds = timeoutSeconds
    }

    func waitUntilEntered(timeoutSeconds: Double? = nil) async throws {
        try await enteredGate.wait(timeoutSeconds: timeoutSeconds ?? self.timeoutSeconds)
    }

    func release() {
        releaseGate.finish(.success(()))
    }

    func suspendFetch() async throws {
        enteredGate.finish(.success(()))
        try await releaseGate.wait(timeoutSeconds: timeoutSeconds)
    }
}

/// 测试用线程安全 Mock OTA 拉取器，支持受控单终态同步门挂起以验证并发隔离，不触碰任何真实网络。
private actor MockOTAFetcher: OTAFetching {
    private var nextPayload: OTAFetchPayload
    private var nextSuspension: OTAFetchSuspensionHandle?

    init(payload: OTAFetchPayload) {
        self.nextPayload = payload
    }

    func setPayload(_ payload: OTAFetchPayload) {
        self.nextPayload = payload
    }

    func armNextFetchSuspension(
        label: String = "MockOTAFetcher",
        timeoutSeconds: Double = 2.0
    ) -> OTAFetchSuspensionHandle {
        let handle = OTAFetchSuspensionHandle(label: label, timeoutSeconds: timeoutSeconds)
        self.nextSuspension = handle
        return handle
    }

    func fetchLatest() async throws -> OTAFetchPayload {
        if let suspension = nextSuspension {
            nextSuspension = nil
            try await suspension.suspendFetch()
        }
        return nextPayload
    }
}

/// 测试用线程安全可推进时钟。
private final class MutableClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(_ initial: Date) {
        self.current = initial
    }

    func now() -> Date {
        lock.withLock { current }
    }

    func advance(by seconds: TimeInterval) {
        lock.withLock {
            current = current.addingTimeInterval(seconds)
        }
    }
}

private func makeRuleEntry(
    id: String,
    packVersion: String,
    path: String,
    scope: String = "children",
    entryType: String = "directory",
    category: String = "cache",
    risk: String = "R1",
    regenerable: Bool = true,
    defaultSelected: Bool = true
) -> [String: Any] {
    [
        "id": id,
        "schemaVersion": 1,
        "packVersion": packVersion,
        "title_i18n": ["zh-Hans": "OTA 测试规则 \(id)", "en": "OTA test rule \(id)"],
        "notes_i18n": ["zh-Hans": "仅用于测试分类", "en": "For classification test only"],
        "category": category,
        "risk": risk,
        "regenerable": regenerable,
        "defaultSelected": defaultSelected,
        "match": [
            "path": path,
            "scope": scope,
            "entryType": entryType
        ]
    ]
}

private func makeRulesData(version: String, entries: [[String: Any]]) throws -> Data {
    try JSONSerialization.data(
        withJSONObject: [
            "schemaVersion": 1,
            "packVersion": version,
            "rules": entries
        ],
        options: [.sortedKeys]
    )
}

private func makeSignedPayload(
    privateKey: Curve25519.Signing.PrivateKey,
    packVersion: String,
    manifestPackVersion: String? = nil,
    rulesEntries: [[String: Any]],
    publishedAt: Date,
    expiresAt: Date,
    useBase64Signature: Bool = false
) throws -> OTAFetchPayload {
    let rulesData = try makeRulesData(version: packVersion, entries: rulesEntries)
    let digest = SHA256.hash(data: rulesData)
    let shaHex = digest.map { byte in
        let h = String(byte, radix: 16)
        return h.count == 1 ? "0" + h : h
    }.joined()

    let manifest = OTAManifest(
        schemaVersion: 1,
        packVersion: manifestPackVersion ?? packVersion,
        publishedAt: publishedAt,
        expiresAt: expiresAt,
        rulesSHA256: shaHex
    )
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    let manifestData = try encoder.encode(manifest)
    let rawSig = try privateKey.signature(for: manifestData)
    let signatureData = useBase64Signature ? Data(rawSig.base64EncodedString().utf8) : rawSig
    return OTAFetchPayload(
        manifestData: manifestData,
        rulesData: rulesData,
        signatureData: signatureData
    )
}

private func makeObservation(
    _ path: String,
    fileType: FileEntryType = .directory
) -> RuleObservation {
    RuleObservation(
        path: path,
        verifiedPath: path,
        fileType: fileType,
        permission: .accessible,
        coverage: .complete,
        residency: .local,
        regeneration: .confirmedRegenerable,
        ownership: .confirmedExclusive
    )
}

private func makeTempArchiveURL() throws -> (directory: URL, archiveURL: URL) {
    let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("SpaceGuardOTATests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    return (tempDir, tempDir.appendingPathComponent("ota-archive.json"))
}

private func makeTempOfflineWorkspace() throws -> (directory: URL, archiveURL: URL, databaseURL: URL) {
    let (tempDir, archiveURL) = try makeTempArchiveURL()
    let databaseURL = tempDir.appendingPathComponent("ota-ledger.sqlite")
    return (tempDir, archiveURL, databaseURL)
}

/// 测试辅助：独立将已验签的 OTA 包写入临时 SQLite 版本账本，保留原始 64 字节 Ed25519 签名与规则定义原文。
/// 注意：此辅助函数仅用于对 FeatureLedger 做独立回归验证，不代表生产环境存在 OTA 到 SQLite 的自动同步入口。
private func persistVerifiedOTAPackToLedger(
    _ ledger: FeatureLedger,
    version: String,
    payload: OTAFetchPayload,
    rawSignature: Data,
    installedAt: Date
) async throws {
    let pack = RulePackVersion(
        version: version,
        source: .ota,
        signatureEd25519: rawSignature,
        installedAt: installedAt,
        isActive: true,
        rollbackEligible: true
    )
    let rulesObject = try JSONSerialization.jsonObject(with: payload.rulesData) as? [String: Any]
    let rawEntries = rulesObject?["rules"] as? [[String: Any]] ?? []
    let cleanupRules = try rawEntries.map { entry in
        let ruleID = entry["id"] as? String ?? ""
        let entryData = try JSONSerialization.data(withJSONObject: entry, options: [.sortedKeys])
        let entryJSON = String(decoding: entryData, as: UTF8.self)
        return CleanupRule(id: ruleID, definitionJSON: entryJSON, enabled: true)
    }
    try await ledger.storeRulePack(pack, rules: cleanupRules)
}

private func makeBuiltinPack(path: String = "~/Library/Caches/BuiltinApp") throws -> DeclarativeRulePack {
    let data = try makeRulesData(
        version: "builtin.1",
        entries: [makeRuleEntry(id: "builtin.cache", packVersion: "builtin.1", path: path)]
    )
    return try RulePackParser.parse(data, source: .builtIn)
}

@Suite
struct OTATests {
    @Test func validSignedOTAHotUpdateTakesEffectImmediatelyAndForcesDefaultSelectedFalse() async throws {
        let (tempDir, archiveURL) = try makeTempArchiveURL()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let keyPair = Curve25519.Signing.PrivateKey()
        let baseDate = Date(timeIntervalSince1970: 1_760_000_000)
        let builtinPack = try makeBuiltinPack()

        let otaPayload = try makeSignedPayload(
            privateKey: keyPair,
            packVersion: "v2026.12.09",
            rulesEntries: [
                makeRuleEntry(
                    id: "ota.new-cache",
                    packVersion: "v2026.12.09",
                    path: "~/Library/Caches/OTATarget",
                    defaultSelected: true
                )
            ],
            publishedAt: baseDate,
            expiresAt: baseDate.addingTimeInterval(3600),
            useBase64Signature: true
        )
        let fetcher = MockOTAFetcher(payload: otaPayload)

        let manager = try OTAManagerActor(
            archiveURL: archiveURL,
            homeDirectory: otaFixtureHome,
            publicKey: keyPair.publicKey,
            builtinPack: builtinPack,
            fetcher: fetcher,
            clock: { baseDate.addingTimeInterval(60) }
        )

        let before = await manager.classify(makeObservation(otaFixtureHome + "/Library/Caches/OTATarget/sub"))
        #expect(before.disposition == .unmatched)
        #expect(await manager.activeOTAVersion() == nil)

        let appliedPack = try await manager.applyUpdate()
        #expect(appliedPack.packVersion == "v2026.12.09")
        #expect(appliedPack.rules.allSatisfy { !$0.defaultSelected })

        let after = await manager.classify(makeObservation(otaFixtureHome + "/Library/Caches/OTATarget/sub"))
        #expect(after.disposition == .candidate)
        #expect(after.effectiveRisk == .r1)
        #expect(!after.defaultSelected)
        #expect(after.matches.first?.source == .ota)
        #expect(await manager.activeOTAVersion() == "v2026.12.09")
    }

    @Test func tamperedSignatureTamperedRulesMismatchedVersionAndExpiredManifestAreRejected() async throws {
        let (tempDir, archiveURL) = try makeTempArchiveURL()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let keyPair = Curve25519.Signing.PrivateKey()
        let baseDate = Date(timeIntervalSince1970: 1_760_000_000)
        let builtinPack = try makeBuiltinPack()

        let validV1 = try makeSignedPayload(
            privateKey: keyPair,
            packVersion: "v1",
            rulesEntries: [
                makeRuleEntry(id: "ota.v1", packVersion: "v1", path: "~/Library/Caches/V1Target", defaultSelected: false)
            ],
            publishedAt: baseDate,
            expiresAt: baseDate.addingTimeInterval(7200)
        )
        let fetcher = MockOTAFetcher(payload: validV1)

        let manager = try OTAManagerActor(
            archiveURL: archiveURL,
            homeDirectory: otaFixtureHome,
            publicKey: keyPair.publicKey,
            builtinPack: builtinPack,
            fetcher: fetcher,
            clock: { baseDate.addingTimeInterval(100) }
        )
        _ = try await manager.applyUpdate()
        #expect(await manager.activeOTAVersion() == "v1")

        // 1. 篡改签名字节
        var badSigBytes = validV1.signatureData
        badSigBytes[0] ^= 0xFF
        await fetcher.setPayload(
            OTAFetchPayload(
                manifestData: validV1.manifestData,
                rulesData: validV1.rulesData,
                signatureData: badSigBytes
            )
        )
        await #expect(throws: SpaceGuardError.self) {
            try await manager.applyUpdate()
        }

        // 2. 篡改 rules.json 字节
        let tamperedRules = try makeRulesData(
            version: "v2",
            entries: [makeRuleEntry(id: "ota.v2", packVersion: "v2", path: "~/Library/Caches/EvilTarget", defaultSelected: false)]
        )
        let validV2 = try makeSignedPayload(
            privateKey: keyPair,
            packVersion: "v2",
            rulesEntries: [
                makeRuleEntry(id: "ota.v2", packVersion: "v2", path: "~/Library/Caches/V2Target", defaultSelected: false)
            ],
            publishedAt: baseDate.addingTimeInterval(10),
            expiresAt: baseDate.addingTimeInterval(7200)
        )
        await fetcher.setPayload(
            OTAFetchPayload(
                manifestData: validV2.manifestData,
                rulesData: tamperedRules,
                signatureData: validV2.signatureData
            )
        )
        await #expect(throws: SpaceGuardError.self) {
            try await manager.applyUpdate()
        }

        // 3. manifest 与 rules.json 版本号不一致
        let mismatchedPayload = try makeSignedPayload(
            privateKey: keyPair,
            packVersion: "v2",
            manifestPackVersion: "v2.1",
            rulesEntries: [
                makeRuleEntry(id: "ota.v2", packVersion: "v2", path: "~/Library/Caches/V2Target", defaultSelected: false)
            ],
            publishedAt: baseDate.addingTimeInterval(10),
            expiresAt: baseDate.addingTimeInterval(7200)
        )
        await fetcher.setPayload(mismatchedPayload)
        await #expect(throws: SpaceGuardError.self) {
            try await manager.applyUpdate()
        }

        // 4. 过期清单
        let expiredPayload = try makeSignedPayload(
            privateKey: keyPair,
            packVersion: "v3",
            rulesEntries: [
                makeRuleEntry(id: "ota.v3", packVersion: "v3", path: "~/Library/Caches/V3Target", defaultSelected: false)
            ],
            publishedAt: baseDate.addingTimeInterval(10),
            expiresAt: baseDate.addingTimeInterval(50)
        )
        await fetcher.setPayload(expiredPayload)
        await #expect(throws: SpaceGuardError.self) {
            try await manager.applyUpdate()
        }

        #expect(await manager.activeOTAVersion() == "v1")
        #expect(await manager.classify(makeObservation(otaFixtureHome + "/Library/Caches/V1Target/item")).disposition == .candidate)
        #expect(await manager.classify(makeObservation(otaFixtureHome + "/Library/Caches/V2Target/item")).disposition == .unmatched)
    }

    @Test func rulesTargetingDenylistOrUncertainPathsAreRejectedAsWholePack() async throws {
        let (tempDir, archiveURL) = try makeTempArchiveURL()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let keyPair = Curve25519.Signing.PrivateKey()
        let baseDate = Date(timeIntervalSince1970: 1_760_000_000)
        let builtinPack = try makeBuiltinPack()

        let dangerousPaths = [
            "/System/Library/Caches",
            "~/.ssh",
            "~/Library/Keychains",
            "~/Library/Containers/com.tencent.xinWeChat/Data/Library/Application Support/com.tencent.xinWeChat/2.0b4.0.9/Message",
            "~/Library/Caches/*"
        ]

        let fetcher = MockOTAFetcher(
            payload: try makeSignedPayload(
                privateKey: keyPair,
                packVersion: "v0",
                rulesEntries: [makeRuleEntry(id: "ota.safe", packVersion: "v0", path: "~/Library/Caches/Safe", defaultSelected: false)],
                publishedAt: baseDate,
                expiresAt: baseDate.addingTimeInterval(3600)
            )
        )

        let manager = try OTAManagerActor(
            archiveURL: archiveURL,
            homeDirectory: otaFixtureHome,
            publicKey: keyPair.publicKey,
            builtinPack: builtinPack,
            fetcher: fetcher,
            clock: { baseDate.addingTimeInterval(10) }
        )

        for (index, badPath) in dangerousPaths.enumerated() {
            let version = "v-bad-\(index)"
            let payload = try makeSignedPayload(
                privateKey: keyPair,
                packVersion: version,
                rulesEntries: [
                    makeRuleEntry(id: "ota.good.\(index)", packVersion: version, path: "~/Library/Caches/ShouldNotActivate", defaultSelected: false),
                    makeRuleEntry(id: "ota.bad.\(index)", packVersion: version, path: badPath, defaultSelected: false)
                ],
                publishedAt: baseDate.addingTimeInterval(TimeInterval(index + 1)),
                expiresAt: baseDate.addingTimeInterval(3600)
            )
            await fetcher.setPayload(payload)
            await #expect(throws: SpaceGuardError.self) {
                try await manager.applyUpdate()
            }
            #expect(await manager.activeOTAVersion() == nil)
            #expect(await manager.classify(makeObservation(otaFixtureHome + "/Library/Caches/ShouldNotActivate/item")).disposition == .unmatched)
        }
    }

    @Test func fourLayerPriorityPrecedenceDenylistOverLocalOverOTAOverBuiltin() throws {
        let builtinData = try makeRulesData(
            version: "builtin.1",
            entries: [
                makeRuleEntry(
                    id: "builtin.shared",
                    packVersion: "builtin.1",
                    path: "~/Library/Caches/LayeredTarget",
                    risk: "R1",
                    regenerable: true,
                    defaultSelected: false
                ),
                makeRuleEntry(
                    id: "builtin.only",
                    packVersion: "builtin.1",
                    path: "~/Library/Caches/OTAOverridesBuiltin",
                    risk: "R1",
                    regenerable: true,
                    defaultSelected: false
                )
            ]
        )
        let otaData = try makeRulesData(
            version: "ota.1",
            entries: [
                makeRuleEntry(
                    id: "ota.shared",
                    packVersion: "ota.1",
                    path: "~/Library/Caches/LayeredTarget",
                    risk: "R2",
                    regenerable: false,
                    defaultSelected: false
                ),
                makeRuleEntry(
                    id: "ota.overrides-builtin",
                    packVersion: "ota.1",
                    path: "~/Library/Caches/OTAOverridesBuiltin",
                    risk: "R2",
                    regenerable: false,
                    defaultSelected: false
                )
            ]
        )
        let localData = try makeRulesData(
            version: "local.1",
            entries: [
                makeRuleEntry(
                    id: "local.shared",
                    packVersion: "local.1",
                    path: "~/Library/Caches/LayeredTarget",
                    category: "userData",
                    risk: "R0",
                    regenerable: false,
                    defaultSelected: false
                )
            ]
        )

        let builtinPack = try RulePackParser.parse(builtinData, source: .builtIn)
        let otaPack = try RulePackParser.parse(otaData, source: .ota)
        let localPack = try RulePackParser.parse(localData, source: .local)

        let validator = OTAConflictValidator(homeDirectory: otaFixtureHome)
        let engine = try validator.validateAndBuildEngine(
            builtinPack: builtinPack,
            localPack: localPack,
            otaPack: otaPack
        )

        let denylistHit = engine.classify(makeObservation(otaFixtureHome + "/.ssh/id_ed25519", fileType: .regularFile))
        #expect(denylistHit.disposition == .protected && denylistHit.effectiveRisk == .r4)

        let localWin = engine.classify(makeObservation(otaFixtureHome + "/Library/Caches/LayeredTarget/file"))
        #expect(localWin.matches.map(\.source) == [.local, .ota, .builtIn])
        #expect(localWin.matches.first?.rule.id == "local.shared")
        #expect(localWin.disposition == .readOnly && localWin.effectiveRisk == .r0)

        let otaWin = engine.classify(makeObservation(otaFixtureHome + "/Library/Caches/OTAOverridesBuiltin/file"))
        #expect(otaWin.matches.map(\.source) == [.ota, .builtIn])
        #expect(otaWin.matches.first?.rule.id == "ota.overrides-builtin")
    }

    @Test func rollbackAfterV1ToV2UpdatePersistsAcrossRestartAndCanRevertToBaseline() async throws {
        let (tempDir, archiveURL) = try makeTempArchiveURL()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let keyPair = Curve25519.Signing.PrivateKey()
        let baseDate = Date(timeIntervalSince1970: 1_760_000_000)
        let builtinPack = try makeBuiltinPack(path: "~/Library/Caches/BuiltinOnly")

        let payloadV1 = try makeSignedPayload(
            privateKey: keyPair,
            packVersion: "v1",
            rulesEntries: [
                makeRuleEntry(id: "ota.v1.rule", packVersion: "v1", path: "~/Library/Caches/TargetV1", defaultSelected: false)
            ],
            publishedAt: baseDate,
            expiresAt: baseDate.addingTimeInterval(3600)
        )
        let payloadV2 = try makeSignedPayload(
            privateKey: keyPair,
            packVersion: "v2",
            rulesEntries: [
                makeRuleEntry(id: "ota.v2.rule", packVersion: "v2", path: "~/Library/Caches/TargetV2", defaultSelected: false)
            ],
            publishedAt: baseDate.addingTimeInterval(10),
            expiresAt: baseDate.addingTimeInterval(7200)
        )

        let fetcher = MockOTAFetcher(payload: payloadV1)

        // 第一阶段：安装 v1 -> 升级 v2
        let firstManager = try OTAManagerActor(
            archiveURL: archiveURL,
            homeDirectory: otaFixtureHome,
            publicKey: keyPair.publicKey,
            builtinPack: builtinPack,
            fetcher: fetcher,
            clock: { baseDate.addingTimeInterval(20) }
        )
        _ = try await firstManager.applyUpdate()
        #expect(await firstManager.activeOTAVersion() == "v1")

        await fetcher.setPayload(payloadV2)
        _ = try await firstManager.applyUpdate()
        #expect(await firstManager.activeOTAVersion() == "v2")
        #expect(await firstManager.classify(makeObservation(otaFixtureHome + "/Library/Caches/TargetV2/a")).disposition == .candidate)
        #expect(await firstManager.classify(makeObservation(otaFixtureHome + "/Library/Caches/TargetV1/a")).disposition == .unmatched)

        // 第二阶段：重启恢复，从单一档案重新验签加载 v2 并一键回滚至 v1
        let restartedManager = try OTAManagerActor(
            archiveURL: archiveURL,
            homeDirectory: otaFixtureHome,
            publicKey: keyPair.publicKey,
            builtinPack: builtinPack,
            fetcher: fetcher,
            clock: { baseDate.addingTimeInterval(30) }
        )
        #expect(await restartedManager.activeOTAVersion() == "v2")
        #expect(await restartedManager.availableRollbackVersions() == ["v1", "v2"])

        let rolledBackTo = try await restartedManager.rollbackToPrevious()
        #expect(rolledBackTo == "v1")
        #expect(await restartedManager.activeOTAVersion() == "v1")
        #expect(await restartedManager.classify(makeObservation(otaFixtureHome + "/Library/Caches/TargetV1/a")).disposition == .candidate)
        #expect(await restartedManager.classify(makeObservation(otaFixtureHome + "/Library/Caches/TargetV2/a")).disposition == .unmatched)

        // 第三阶段：再次重启确认 v1 已持久化为活动版本，继续回滚退回无 OTA 基线
        let thirdManager = try OTAManagerActor(
            archiveURL: archiveURL,
            homeDirectory: otaFixtureHome,
            publicKey: keyPair.publicKey,
            builtinPack: builtinPack,
            fetcher: fetcher,
            clock: { baseDate.addingTimeInterval(40) }
        )
        #expect(await thirdManager.activeOTAVersion() == "v1")
        let baselineResult = try await thirdManager.rollbackToPrevious()
        #expect(baselineResult == nil)
        #expect(await thirdManager.activeOTAVersion() == nil)
        #expect(await thirdManager.classify(makeObservation(otaFixtureHome + "/Library/Caches/TargetV1/a")).disposition == .unmatched)
        #expect(await thirdManager.classify(makeObservation(otaFixtureHome + "/Library/Caches/BuiltinOnly/a")).disposition == .candidate)
    }

    @Test func runtimeClockExpirationInvalidatesCachedOTAPackImmediately() async throws {
        let (tempDir, archiveURL) = try makeTempArchiveURL()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let keyPair = Curve25519.Signing.PrivateKey()
        let baseDate = Date(timeIntervalSince1970: 1_760_000_000)
        let clock = MutableClock(baseDate.addingTimeInterval(10))
        let builtinPack = try makeBuiltinPack(path: "~/Library/Caches/BuiltinOnly")

        let payload = try makeSignedPayload(
            privateKey: keyPair,
            packVersion: "v-expiring",
            rulesEntries: [
                makeRuleEntry(id: "ota.expiring", packVersion: "v-expiring", path: "~/Library/Caches/ExpiringTarget", defaultSelected: false)
            ],
            publishedAt: baseDate,
            expiresAt: baseDate.addingTimeInterval(100)
        )
        let fetcher = MockOTAFetcher(payload: payload)

        let manager = try OTAManagerActor(
            archiveURL: archiveURL,
            homeDirectory: otaFixtureHome,
            publicKey: keyPair.publicKey,
            builtinPack: builtinPack,
            fetcher: fetcher,
            clock: { clock.now() }
        )
        _ = try await manager.applyUpdate()

        // 有效期内生效
        #expect(await manager.activeOTAVersion() == "v-expiring")
        #expect(await manager.classify(makeObservation(otaFixtureHome + "/Library/Caches/ExpiringTarget/item")).disposition == .candidate)

        // 推进时钟越过 expiresAt：缓存的当前 OTA 规则立即失效，退回 builtin 基线
        clock.advance(by: 120)
        #expect(await manager.activeOTAVersion() == nil)
        #expect(await manager.classify(makeObservation(otaFixtureHome + "/Library/Caches/ExpiringTarget/item")).disposition == .unmatched)
        #expect(await manager.classify(makeObservation(otaFixtureHome + "/Library/Caches/BuiltinOnly/item")).disposition == .candidate)
    }

    @Test func tamperedOrExpiredArchiveRecordIsRejectedOnRestartAndRollback() async throws {
        let (tempDir, archiveURL) = try makeTempArchiveURL()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let keyPair = Curve25519.Signing.PrivateKey()
        let baseDate = Date(timeIntervalSince1970: 1_760_000_000)
        let clock = MutableClock(baseDate.addingTimeInterval(10))
        let builtinPack = try makeBuiltinPack(path: "~/Library/Caches/BuiltinOnly")

        // v1 有效期很短（50s），v2 有效期较长（5000s）
        let payloadV1 = try makeSignedPayload(
            privateKey: keyPair,
            packVersion: "v1-short",
            rulesEntries: [
                makeRuleEntry(id: "ota.v1.short", packVersion: "v1-short", path: "~/Library/Caches/ShortV1", defaultSelected: false)
            ],
            publishedAt: baseDate,
            expiresAt: baseDate.addingTimeInterval(50)
        )
        let payloadV2 = try makeSignedPayload(
            privateKey: keyPair,
            packVersion: "v2-long",
            rulesEntries: [
                makeRuleEntry(id: "ota.v2.long", packVersion: "v2-long", path: "~/Library/Caches/LongV2", defaultSelected: false)
            ],
            publishedAt: baseDate.addingTimeInterval(5),
            expiresAt: baseDate.addingTimeInterval(5000)
        )

        let fetcher = MockOTAFetcher(payload: payloadV1)
        let manager = try OTAManagerActor(
            archiveURL: archiveURL,
            homeDirectory: otaFixtureHome,
            publicKey: keyPair.publicKey,
            builtinPack: builtinPack,
            fetcher: fetcher,
            clock: { clock.now() }
        )
        _ = try await manager.applyUpdate()
        await fetcher.setPayload(payloadV2)
        _ = try await manager.applyUpdate()

        // 时钟推进至 100s：v1-short 已过期，v2-long 仍有效
        clock.advance(by: 90)
        // 显式回滚到已过期的 v1-short 必须被拒绝
        await #expect(throws: SpaceGuardError.self) {
            try await manager.rollback(to: "v1-short")
        }
        // rollbackToPrevious 跳过已过期的 v1-short 并安全停用回退基线
        let fallback = try await manager.rollbackToPrevious()
        #expect(fallback == nil)
        #expect(await manager.activeOTAVersion() == nil)

        // 篡改持久化档案中 v2-long 的 rulesData 后重启恢复：必须拒收、锁定切换并停留在安全基线
        let store = OTASignedArchiveStore(archiveURL: archiveURL)
        if case let .loaded(loadedState) = try store.load(),
           let v2Record = loadedState.records["v2-long"] {
            var tamperedState = loadedState
            tamperedState.activeVersion = "v2-long"
            tamperedState.records["v2-long"] = OTASignedArchiveRecord(
                manifestData: v2Record.manifestData,
                rulesData: Data("{\"tampered\":true}".utf8),
                signatureData: v2Record.signatureData
            )
            try store.save(tamperedState)
        }

        let recovered = try OTAManagerActor(
            archiveURL: archiveURL,
            homeDirectory: otaFixtureHome,
            publicKey: keyPair.publicKey,
            builtinPack: builtinPack,
            fetcher: fetcher,
            clock: { clock.now() }
        )
        #expect(await recovered.isArchivePausedForRecovery())
        #expect(await recovered.activeOTAVersion() == nil)
        #expect(await recovered.classify(makeObservation(otaFixtureHome + "/Library/Caches/LongV2/item")).disposition == .unmatched)
        #expect(await recovered.classify(makeObservation(otaFixtureHome + "/Library/Caches/BuiltinOnly/item")).disposition == .candidate)
    }

    @Test func corruptedOrInconsistentArchiveLocksTransitionsWithoutOverwritingDisk() async throws {
        let (tempDir, archiveURL) = try makeTempArchiveURL()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let keyPair = Curve25519.Signing.PrivateKey()
        let baseDate = Date(timeIntervalSince1970: 1_760_000_000)
        let builtinPack = try makeBuiltinPack(path: "~/Library/Caches/BuiltinOnly")

        let payloadV1 = try makeSignedPayload(
            privateKey: keyPair,
            packVersion: "v1",
            rulesEntries: [
                makeRuleEntry(id: "ota.v1", packVersion: "v1", path: "~/Library/Caches/ArchiveV1", defaultSelected: false)
            ],
            publishedAt: baseDate,
            expiresAt: baseDate.addingTimeInterval(3600)
        )
        let payloadV2 = try makeSignedPayload(
            privateKey: keyPair,
            packVersion: "v2",
            rulesEntries: [
                makeRuleEntry(id: "ota.v2", packVersion: "v2", path: "~/Library/Caches/ArchiveV2", defaultSelected: false)
            ],
            publishedAt: baseDate.addingTimeInterval(20),
            expiresAt: baseDate.addingTimeInterval(7200)
        )

        // 1. 档案 JSON 损坏：启动必须锁定切换，不覆盖磁盘原文件，且拒绝合法新包激活
        let corruptedBytes = Data("{corrupted-ota-archive".utf8)
        try corruptedBytes.write(to: archiveURL, options: [.atomic])

        let fetcher = MockOTAFetcher(payload: payloadV2)
        let corruptedManager = try OTAManagerActor(
            archiveURL: archiveURL,
            homeDirectory: otaFixtureHome,
            publicKey: keyPair.publicKey,
            builtinPack: builtinPack,
            fetcher: fetcher,
            clock: { baseDate.addingTimeInterval(30) }
        )
        #expect(await corruptedManager.isArchivePausedForRecovery())
        #expect(await corruptedManager.activeOTAVersion() == nil)
        #expect(await corruptedManager.classify(makeObservation(otaFixtureHome + "/Library/Caches/BuiltinOnly/item")).disposition == .candidate)
        #expect((try? Data(contentsOf: archiveURL)) == corruptedBytes)

        await #expect(throws: SpaceGuardError.self) {
            try await corruptedManager.applyUpdate()
        }
        await #expect(throws: SpaceGuardError.self) {
            try await corruptedManager.rollbackToPrevious()
        }
        #expect((try? Data(contentsOf: archiveURL)) == corruptedBytes)

        // 2. 独立正常安装 v1 后验证两类不可恢复场景：
        // (a) 档案不可访问（chmod 000）：不得误判为首次运行，必须锁定并保留原档案与水位；恢复权限后可完整恢复
        let (permDir, permArchiveURL) = try makeTempArchiveURL()
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: permArchiveURL.path)
            try? FileManager.default.removeItem(at: permDir)
        }

        let permFetcher = MockOTAFetcher(payload: payloadV1)
        let normalManager = try OTAManagerActor(
            archiveURL: permArchiveURL,
            homeDirectory: otaFixtureHome,
            publicKey: keyPair.publicKey,
            builtinPack: builtinPack,
            fetcher: permFetcher,
            clock: { baseDate.addingTimeInterval(30) }
        )
        _ = try await normalManager.applyUpdate()
        #expect(await normalManager.activeOTAVersion() == "v1")

        // 设为不可读（chmod 000）
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: permArchiveURL.path)
        await permFetcher.setPayload(payloadV2)

        let unreadableManager = try OTAManagerActor(
            archiveURL: permArchiveURL,
            homeDirectory: otaFixtureHome,
            publicKey: keyPair.publicKey,
            builtinPack: builtinPack,
            fetcher: permFetcher,
            clock: { baseDate.addingTimeInterval(30) }
        )
        #expect(await unreadableManager.isArchivePausedForRecovery())
        #expect(await unreadableManager.activeOTAVersion() == nil)
        #expect(await unreadableManager.classify(makeObservation(otaFixtureHome + "/Library/Caches/BuiltinOnly/item")).disposition == .candidate)
        await #expect(throws: SpaceGuardError.self) {
            try await unreadableManager.applyUpdate()
        }

        // 恢复读取权限后重启：原档案 v1 与防倒退水位丝毫未损
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: permArchiveURL.path)
        let restoredAfterPermission = try OTAManagerActor(
            archiveURL: permArchiveURL,
            homeDirectory: otaFixtureHome,
            publicKey: keyPair.publicKey,
            builtinPack: builtinPack,
            fetcher: permFetcher,
            clock: { baseDate.addingTimeInterval(30) }
        )
        #expect(await !restoredAfterPermission.isArchivePausedForRecovery())
        #expect(await restoredAfterPermission.activeOTAVersion() == "v1")

        // (b) 篡改档案防倒退水位（highestPublishedAt 回拨）：重启后必须锁定并拒绝合法 v2，不覆写磁盘原档案
        let store = OTASignedArchiveStore(archiveURL: permArchiveURL)
        guard case let .loaded(validState) = try store.load() else {
            Issue.record("预期应成功读取有效档案")
            return
        }
        var inconsistentState = validState
        inconsistentState.highestPublishedAt = baseDate.addingTimeInterval(-100)
        try store.save(inconsistentState)
        let inconsistentDiskBytes = try Data(contentsOf: permArchiveURL)

        let lockedManager = try OTAManagerActor(
            archiveURL: permArchiveURL,
            homeDirectory: otaFixtureHome,
            publicKey: keyPair.publicKey,
            builtinPack: builtinPack,
            fetcher: permFetcher,
            clock: { baseDate.addingTimeInterval(30) }
        )
        #expect(await lockedManager.isArchivePausedForRecovery())
        #expect(await lockedManager.activeOTAVersion() == nil)
        #expect(await lockedManager.classify(makeObservation(otaFixtureHome + "/Library/Caches/ArchiveV1/item")).disposition == .unmatched)
        await #expect(throws: SpaceGuardError.self) {
            try await lockedManager.applyUpdate()
        }
        #expect((try? Data(contentsOf: permArchiveURL)) == inconsistentDiskBytes)
    }

    @Test func antiRollbackRejectsOlderOrReplayedVersionsOnApplyUpdate() async throws {
        let (tempDir, archiveURL) = try makeTempArchiveURL()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let keyPair = Curve25519.Signing.PrivateKey()
        let baseDate = Date(timeIntervalSince1970: 1_760_000_000)
        let builtinPack = try makeBuiltinPack()

        let newerPayload = try makeSignedPayload(
            privateKey: keyPair,
            packVersion: "v2026.12.10",
            rulesEntries: [
                makeRuleEntry(id: "ota.newer", packVersion: "v2026.12.10", path: "~/Library/Caches/NewerTarget", defaultSelected: false)
            ],
            publishedAt: baseDate.addingTimeInterval(100),
            expiresAt: baseDate.addingTimeInterval(7200)
        )
        let olderTimestampPayload = try makeSignedPayload(
            privateKey: keyPair,
            packVersion: "v2026.12.09",
            rulesEntries: [
                makeRuleEntry(id: "ota.older", packVersion: "v2026.12.09", path: "~/Library/Caches/OlderTarget", defaultSelected: false)
            ],
            publishedAt: baseDate.addingTimeInterval(50),
            expiresAt: baseDate.addingTimeInterval(7200)
        )

        let fetcher = MockOTAFetcher(payload: newerPayload)
        let manager = try OTAManagerActor(
            archiveURL: archiveURL,
            homeDirectory: otaFixtureHome,
            publicKey: keyPair.publicKey,
            builtinPack: builtinPack,
            fetcher: fetcher,
            clock: { baseDate.addingTimeInterval(120) }
        )
        _ = try await manager.applyUpdate()

        // 1. 同版本重放拒绝
        await #expect(throws: SpaceGuardError.self) {
            try await manager.applyUpdate()
        }

        // 2. 旧时间戳降级包拒绝
        await fetcher.setPayload(olderTimestampPayload)
        await #expect(throws: SpaceGuardError.self) {
            try await manager.applyUpdate()
        }
        #expect(await manager.activeOTAVersion() == "v2026.12.10")
    }

    @Test func concurrentApplyUpdateAndRollbackAreSerializedWithoutInterleaving() async throws {
        let (tempDir, archiveURL) = try makeTempArchiveURL()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let keyPair = Curve25519.Signing.PrivateKey()
        let baseDate = Date(timeIntervalSince1970: 1_760_000_000)
        let builtinPack = try makeBuiltinPack()

        let payloadV1 = try makeSignedPayload(
            privateKey: keyPair,
            packVersion: "v1",
            rulesEntries: [
                makeRuleEntry(id: "ota.v1", packVersion: "v1", path: "~/Library/Caches/ConcurrentV1", defaultSelected: false)
            ],
            publishedAt: baseDate,
            expiresAt: baseDate.addingTimeInterval(3600)
        )
        let payloadV2 = try makeSignedPayload(
            privateKey: keyPair,
            packVersion: "v2",
            rulesEntries: [
                makeRuleEntry(id: "ota.v2", packVersion: "v2", path: "~/Library/Caches/ConcurrentV2", defaultSelected: false)
            ],
            publishedAt: baseDate.addingTimeInterval(20),
            expiresAt: baseDate.addingTimeInterval(3600)
        )

        let fetcher = MockOTAFetcher(payload: payloadV1)
        let manager = try OTAManagerActor(
            archiveURL: archiveURL,
            homeDirectory: otaFixtureHome,
            publicKey: keyPair.publicKey,
            builtinPack: builtinPack,
            fetcher: fetcher,
            clock: { baseDate.addingTimeInterval(30) }
        )
        _ = try await manager.applyUpdate()

        await fetcher.setPayload(payloadV2)
        let suspension = await fetcher.armNextFetchSuspension(label: "applyUpdate.v2")
        defer { suspension.release() }

        let updateTask = Task {
            try await manager.applyUpdate()
        }
        try await suspension.waitUntilEntered()

        // 在 applyUpdate 挂起期间发起并发回滚：必须被互斥门禁拒绝，不得交错破坏状态
        await #expect(throws: SpaceGuardError.self) {
            try await manager.rollbackToPrevious()
        }

        suspension.release()
        let applied = try await updateTask.value
        #expect(applied.packVersion == "v2")
        #expect(await manager.activeOTAVersion() == "v2")
    }

    /// 离线签名档案与 SQLite 版本账本两套独立离线回归（重启自动恢复与四层优先级）：
    /// 当前 OTAManagerActor 与 FeatureLedger 尚未接入同一生产同步入口，
    /// 本测试独立验证两者各自跨重启持久化与恢复能力，不覆盖两者间自动同步或双写失败一致性。
    @Test func offlineSignedArchiveAndSQLiteLedgerIndependentlyRestoreActiveVersionAcrossRestart() async throws {
        let (tempDir, archiveURL, databaseURL) = try makeTempOfflineWorkspace()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let keyPair = Curve25519.Signing.PrivateKey()
        let baseDate = Date(timeIntervalSince1970: 1_760_100_000)

        let builtinData = try makeRulesData(
            version: "builtin.1",
            entries: [
                makeRuleEntry(
                    id: "builtin.layered",
                    packVersion: "builtin.1",
                    path: "~/Library/Caches/LayeredSQLite",
                    risk: "R1",
                    regenerable: true,
                    defaultSelected: false
                ),
                makeRuleEntry(
                    id: "builtin.ota-override",
                    packVersion: "builtin.1",
                    path: "~/Library/Caches/OTAOverridesSQLite",
                    risk: "R1",
                    regenerable: true,
                    defaultSelected: false
                )
            ]
        )
        let localData = try makeRulesData(
            version: "local.1",
            entries: [
                makeRuleEntry(
                    id: "local.layered",
                    packVersion: "local.1",
                    path: "~/Library/Caches/LayeredSQLite",
                    category: "userData",
                    risk: "R0",
                    regenerable: false,
                    defaultSelected: false
                )
            ]
        )
        let builtinPack = try RulePackParser.parse(builtinData, source: .builtIn)
        let localPack = try RulePackParser.parse(localData, source: .local)

        let payloadV1 = try makeSignedPayload(
            privateKey: keyPair,
            packVersion: "v1",
            rulesEntries: [
                makeRuleEntry(id: "ota.v1.only", packVersion: "v1", path: "~/Library/Caches/SQLiteV1Only", defaultSelected: true)
            ],
            publishedAt: baseDate,
            expiresAt: baseDate.addingTimeInterval(3600)
        )
        let payloadV2 = try makeSignedPayload(
            privateKey: keyPair,
            packVersion: "v2",
            rulesEntries: [
                makeRuleEntry(
                    id: "ota.v2.layered",
                    packVersion: "v2",
                    path: "~/Library/Caches/LayeredSQLite",
                    risk: "R2",
                    regenerable: false,
                    defaultSelected: false
                ),
                makeRuleEntry(
                    id: "ota.v2.override",
                    packVersion: "v2",
                    path: "~/Library/Caches/OTAOverridesSQLite",
                    risk: "R2",
                    regenerable: false,
                    defaultSelected: false
                ),
                makeRuleEntry(
                    id: "ota.v2.only",
                    packVersion: "v2",
                    path: "~/Library/Caches/SQLiteV2Only",
                    risk: "R1",
                    regenerable: true,
                    defaultSelected: true
                )
            ],
            publishedAt: baseDate.addingTimeInterval(60),
            expiresAt: baseDate.addingTimeInterval(7200)
        )

        let fetcher = MockOTAFetcher(payload: payloadV1)

        // 第一阶段：首次启动热更激活 v1 -> v2，并写入临时 SQLite 版本账本后关闭释放实例
        do {
            let ledger = try FeatureLedger(databaseURL: databaseURL)
            let manager = try OTAManagerActor(
                archiveURL: archiveURL,
                homeDirectory: otaFixtureHome,
                publicKey: keyPair.publicKey,
                builtinPack: builtinPack,
                localPack: localPack,
                fetcher: fetcher,
                clock: { baseDate.addingTimeInterval(120) }
            )

            let appliedV1 = try await manager.applyUpdate()
            #expect(appliedV1.packVersion == "v1")
            try await persistVerifiedOTAPackToLedger(
                ledger,
                version: "v1",
                payload: payloadV1,
                rawSignature: payloadV1.signatureData,
                installedAt: baseDate.addingTimeInterval(120)
            )

            await fetcher.setPayload(payloadV2)
            let appliedV2 = try await manager.applyUpdate()
            #expect(appliedV2.packVersion == "v2")
            try await persistVerifiedOTAPackToLedger(
                ledger,
                version: "v2",
                payload: payloadV2,
                rawSignature: payloadV2.signatureData,
                installedAt: baseDate.addingTimeInterval(180)
            )
            try await ledger.close()
        }

        // 第二阶段：重开同一临时 SQLite 数据库与签名档案目录，重建 OTAManagerActor 验证自动恢复与四层优先级
        let reopenedLedger = try FeatureLedger(databaseURL: databaseURL)
        let restoredManager = try OTAManagerActor(
            archiveURL: archiveURL,
            homeDirectory: otaFixtureHome,
            publicKey: keyPair.publicKey,
            builtinPack: builtinPack,
            localPack: localPack,
            fetcher: fetcher,
            clock: { baseDate.addingTimeInterval(240) }
        )

        #expect(await restoredManager.activeOTAVersion() == "v2")
        let activeRecord = try await reopenedLedger.activeRulePack(source: .ota)
        #expect(activeRecord?.version == "v2")
        #expect(activeRecord?.signatureEd25519 == payloadV2.signatureData)
        let storedRules = try await reopenedLedger.cleanupRules(source: .ota, version: "v2")
        #expect(storedRules.map(\.id) == ["ota.v2.layered", "ota.v2.only", "ota.v2.override"])

        // 验证四层优先级：Denylist > local > ota > built-in
        let denylistHit = await restoredManager.classify(makeObservation(otaFixtureHome + "/.ssh/id_ed25519", fileType: .regularFile))
        #expect(denylistHit.disposition == .protected && denylistHit.effectiveRisk == .r4)

        let localWin = await restoredManager.classify(makeObservation(otaFixtureHome + "/Library/Caches/LayeredSQLite/item"))
        #expect(localWin.matches.map(\.source) == [.local, .ota, .builtIn])
        #expect(localWin.disposition == .readOnly && localWin.effectiveRisk == .r0)

        let otaWin = await restoredManager.classify(makeObservation(otaFixtureHome + "/Library/Caches/OTAOverridesSQLite/item"))
        #expect(otaWin.matches.map(\.source) == [.ota, .builtIn])
        #expect(otaWin.matches.first?.rule.id == "ota.v2.override")
        #expect(!otaWin.defaultSelected)

        let otaOnly = await restoredManager.classify(makeObservation(otaFixtureHome + "/Library/Caches/SQLiteV2Only/item"))
        #expect(otaOnly.disposition == .candidate)
        #expect(!otaOnly.defaultSelected)

        try await reopenedLedger.close()
    }

    /// 离线签名档案独立回归（篡改与 Denylist 越界包拒收不覆盖）：
    /// 坏包仅进入 OTAManagerActor 签名档案入口并被拒收，不会向 FeatureLedger SQLite 写入；
    /// 本测试独立验证签名档案在跨重启后遭遇篡改/越界包时的整包拒收与既有激活版本保护。
    @Test func tamperedAndDenylistPackagesRejectedBySignedArchiveWithoutAffectingActiveVersion() async throws {
        let (tempDir, archiveURL) = try makeTempArchiveURL()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let keyPair = Curve25519.Signing.PrivateKey()
        let baseDate = Date(timeIntervalSince1970: 1_760_200_000)
        let builtinPack = try makeBuiltinPack()

        let payloadV1 = try makeSignedPayload(
            privateKey: keyPair,
            packVersion: "v1",
            rulesEntries: [
                makeRuleEntry(id: "ota.v1.safe", packVersion: "v1", path: "~/Library/Caches/SafeActiveV1", defaultSelected: true)
            ],
            publishedAt: baseDate,
            expiresAt: baseDate.addingTimeInterval(7200)
        )
        let fetcher = MockOTAFetcher(payload: payloadV1)

        do {
            let manager = try OTAManagerActor(
                archiveURL: archiveURL,
                homeDirectory: otaFixtureHome,
                publicKey: keyPair.publicKey,
                builtinPack: builtinPack,
                fetcher: fetcher,
                clock: { baseDate.addingTimeInterval(30) }
            )
            _ = try await manager.applyUpdate()
        }

        // 构造三类非法包：篡改 Ed25519 签名、篡改规则体、命中 HardcodedDenylist
        let validV2 = try makeSignedPayload(
            privateKey: keyPair,
            packVersion: "v2",
            rulesEntries: [
                makeRuleEntry(id: "ota.v2.clean", packVersion: "v2", path: "~/Library/Caches/ShouldNeverInstall", defaultSelected: false)
            ],
            publishedAt: baseDate.addingTimeInterval(60),
            expiresAt: baseDate.addingTimeInterval(7200)
        )
        var tamperedSig = validV2.signatureData
        tamperedSig[0] ^= 0xFF
        let tamperedSigPayload = OTAFetchPayload(
            manifestData: validV2.manifestData,
            rulesData: validV2.rulesData,
            signatureData: tamperedSig
        )
        let tamperedRulesData = try makeRulesData(
            version: "v2",
            entries: [
                makeRuleEntry(id: "ota.v2.evil", packVersion: "v2", path: "~/Library/Caches/TamperedBody", defaultSelected: false)
            ]
        )
        let tamperedBodyPayload = OTAFetchPayload(
            manifestData: validV2.manifestData,
            rulesData: tamperedRulesData,
            signatureData: validV2.signatureData
        )
        let denylistPayload = try makeSignedPayload(
            privateKey: keyPair,
            packVersion: "v3",
            rulesEntries: [
                makeRuleEntry(id: "ota.v3.denylist", packVersion: "v3", path: "~/.ssh", defaultSelected: false)
            ],
            publishedAt: baseDate.addingTimeInterval(90),
            expiresAt: baseDate.addingTimeInterval(7200)
        )

        // 重启后向签名档案推送三类非法包：均须整包拒收，且不得污染内存与磁盘档案（未向账本写入）
        do {
            let manager = try OTAManagerActor(
                archiveURL: archiveURL,
                homeDirectory: otaFixtureHome,
                publicKey: keyPair.publicKey,
                builtinPack: builtinPack,
                fetcher: fetcher,
                clock: { baseDate.addingTimeInterval(120) }
            )

            for badPayload in [tamperedSigPayload, tamperedBodyPayload, denylistPayload] {
                await fetcher.setPayload(badPayload)
                await #expect(throws: SpaceGuardError.self) {
                    try await manager.applyUpdate()
                }
                #expect(await manager.activeOTAVersion() == "v1")
            }
        }

        // 再次重启打开签名档案，确认原 v1 完整保留且未受污染
        let finalManager = try OTAManagerActor(
            archiveURL: archiveURL,
            homeDirectory: otaFixtureHome,
            publicKey: keyPair.publicKey,
            builtinPack: builtinPack,
            fetcher: fetcher,
            clock: { baseDate.addingTimeInterval(180) }
        )

        #expect(await finalManager.activeOTAVersion() == "v1")
        let v1Classification = await finalManager.classify(makeObservation(otaFixtureHome + "/Library/Caches/SafeActiveV1/item"))
        #expect(v1Classification.disposition == .candidate)
        #expect(!v1Classification.defaultSelected)
        #expect(await finalManager.classify(makeObservation(otaFixtureHome + "/Library/Caches/ShouldNeverInstall/item")).disposition == .unmatched)
        #expect(await finalManager.classify(makeObservation(otaFixtureHome + "/Library/Caches/TamperedBody/item")).disposition == .unmatched)
    }

    /// 离线签名档案与 SQLite 版本账本两套独立离线回归（跨重启回滚上一有效版本）：
    /// 当前 OTAManagerActor 与 FeatureLedger 尚未接入同一生产同步入口；
    /// 本测试中，抗回滚水位线与篡改校验仅由签名档案（OTAManagerActor）验证，
    /// FeatureLedger（SQLite）仅验证显式调用 recordRulePackRollback 写入后跨重启重开能读回 v1，不覆盖两者间自动同步或双写失败一致性。
    @Test func crossRestartRollbackInSignedArchiveAndSQLiteLedgerIndependently() async throws {
        let (tempDir, archiveURL, databaseURL) = try makeTempOfflineWorkspace()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let keyPair = Curve25519.Signing.PrivateKey()
        let baseDate = Date(timeIntervalSince1970: 1_760_300_000)
        let builtinPack = try makeBuiltinPack()

        let payloadV1 = try makeSignedPayload(
            privateKey: keyPair,
            packVersion: "v1",
            rulesEntries: [
                makeRuleEntry(id: "ota.v1.rule", packVersion: "v1", path: "~/Library/Caches/RollbackSQLiteV1", defaultSelected: true)
            ],
            publishedAt: baseDate,
            expiresAt: baseDate.addingTimeInterval(7200)
        )
        let payloadV2 = try makeSignedPayload(
            privateKey: keyPair,
            packVersion: "v2",
            rulesEntries: [
                makeRuleEntry(id: "ota.v2.rule", packVersion: "v2", path: "~/Library/Caches/RollbackSQLiteV2", defaultSelected: true)
            ],
            publishedAt: baseDate.addingTimeInterval(60),
            expiresAt: baseDate.addingTimeInterval(7200)
        )
        let fetcher = MockOTAFetcher(payload: payloadV1)

        // 第一阶段：先后激活 v1 -> v2 并关闭释放实例
        do {
            let ledger = try FeatureLedger(databaseURL: databaseURL)
            let manager = try OTAManagerActor(
                archiveURL: archiveURL,
                homeDirectory: otaFixtureHome,
                publicKey: keyPair.publicKey,
                builtinPack: builtinPack,
                fetcher: fetcher,
                clock: { baseDate.addingTimeInterval(100) }
            )
            _ = try await manager.applyUpdate()
            try await persistVerifiedOTAPackToLedger(
                ledger,
                version: "v1",
                payload: payloadV1,
                rawSignature: payloadV1.signatureData,
                installedAt: baseDate.addingTimeInterval(100)
            )

            await fetcher.setPayload(payloadV2)
            _ = try await manager.applyUpdate()
            try await persistVerifiedOTAPackToLedger(
                ledger,
                version: "v2",
                payload: payloadV2,
                rawSignature: payloadV2.signatureData,
                installedAt: baseDate.addingTimeInterval(110)
            )
            try await ledger.close()
        }

        // 第二阶段：重启重建 OTAManagerActor + 重开 SQLite 版本账本，执行回滚至 v1
        do {
            let ledger = try FeatureLedger(databaseURL: databaseURL)
            let manager = try OTAManagerActor(
                archiveURL: archiveURL,
                homeDirectory: otaFixtureHome,
                publicKey: keyPair.publicKey,
                builtinPack: builtinPack,
                fetcher: fetcher,
                clock: { baseDate.addingTimeInterval(200) }
            )
            #expect(await manager.activeOTAVersion() == "v2")
            #expect(try await ledger.activeRulePack(source: .ota)?.version == "v2")

            let rolledBack = try await manager.rollbackToPrevious()
            #expect(rolledBack == "v1")
            try await ledger.recordRulePackRollback(source: .ota, to: "v1")

            #expect(await manager.activeOTAVersion() == "v1")
            #expect(try await ledger.activeRulePack(source: .ota)?.version == "v1")
            try await ledger.close()
        }

        // 第三阶段：再次重启确认回滚后的 v1 激活状态持久化，且抗回滚与篡改检查依然生效
        let finalLedger = try FeatureLedger(databaseURL: databaseURL)
        let finalManager = try OTAManagerActor(
            archiveURL: archiveURL,
            homeDirectory: otaFixtureHome,
            publicKey: keyPair.publicKey,
            builtinPack: builtinPack,
            fetcher: fetcher,
            clock: { baseDate.addingTimeInterval(300) }
        )

        #expect(await finalManager.activeOTAVersion() == "v1")
        #expect(try await finalLedger.activeRulePack(source: .ota)?.version == "v1")
        let v1Hit = await finalManager.classify(makeObservation(otaFixtureHome + "/Library/Caches/RollbackSQLiteV1/item"))
        #expect(v1Hit.disposition == .candidate)
        #expect(!v1Hit.defaultSelected)
        #expect(await finalManager.classify(makeObservation(otaFixtureHome + "/Library/Caches/RollbackSQLiteV2/item")).disposition == .unmatched)

        // 重放 v2（已被记录在 seenVersions/highestPublishedAt 中）必须被签名档案的抗回滚机制拒绝；
        // SQLite 账本本身不承担抗回滚水位线判定，此处仅确认显式回滚后重开仍保持 v1 留档
        await fetcher.setPayload(payloadV2)
        await #expect(throws: SpaceGuardError.self) {
            try await finalManager.applyUpdate()
        }

        // 篡改签名的新包 v3 同样被签名档案拒绝，档案与账本 v1 状态均保持不变
        let validV3 = try makeSignedPayload(
            privateKey: keyPair,
            packVersion: "v3",
            rulesEntries: [
                makeRuleEntry(id: "ota.v3.rule", packVersion: "v3", path: "~/Library/Caches/RollbackSQLiteV3", defaultSelected: false)
            ],
            publishedAt: baseDate.addingTimeInterval(120),
            expiresAt: baseDate.addingTimeInterval(7200)
        )
        var badSig = validV3.signatureData
        badSig[0] ^= 0xAA
        await fetcher.setPayload(
            OTAFetchPayload(manifestData: validV3.manifestData, rulesData: validV3.rulesData, signatureData: badSig)
        )
        await #expect(throws: SpaceGuardError.self) {
            try await finalManager.applyUpdate()
        }

        #expect(await finalManager.activeOTAVersion() == "v1")
        #expect(try await finalLedger.activeRulePack(source: .ota)?.version == "v1")
        try await finalLedger.close()
    }
}

// MARK: - HTTPS OTA 更新源与传输安全门禁测试（100% 离线）

/// 线程安全的离线 HTTP 传输替身，用于记录请求顺序、请求头与返回注入响应，绝不触网。
private actor MockOTAHTTPTransport: OTAHTTPTransporting {
    struct RecordedRequest: Sendable {
        let url: URL
        let method: String?
        let cachePolicy: URLRequest.CachePolicy
        let shouldHandleCookies: Bool
        let maxBytes: Int
        let allowedHosts: Set<String>
    }

    private var responders: [String: @Sendable (URLRequest, Int, Set<String>) throws -> OTAHTTPResponse] = [:]
    private var recordedRequests: [RecordedRequest] = []

    func setResponse(
        forPathSuffix suffix: String,
        handler: @escaping @Sendable (URLRequest, Int, Set<String>) throws -> OTAHTTPResponse
    ) {
        responders[suffix] = handler
    }

    func requests() -> [RecordedRequest] {
        recordedRequests
    }

    func send(_ request: URLRequest, maxBytes: Int, allowedHosts: Set<String>) async throws -> OTAHTTPResponse {
        guard let url = request.url else {
            throw SpaceGuardError.invalidRulePack(reason: "缺少请求 URL")
        }
        recordedRequests.append(
            RecordedRequest(
                url: url,
                method: request.httpMethod,
                cachePolicy: request.cachePolicy,
                shouldHandleCookies: request.httpShouldHandleCookies,
                maxBytes: maxBytes,
                allowedHosts: allowedHosts
            )
        )
        let lastComponent = url.lastPathComponent
        guard let handler = responders[lastComponent] else {
            throw SpaceGuardError.invalidRulePack(reason: "未配置离线响应: \(lastComponent)")
        }
        return try handler(request, maxBytes, allowedHosts)
    }
}

/// 仅通过 `URLSessionConfiguration.protocolClasses` 注入单次测试会话的离线 `URLProtocol`，按唯一主机名隔离路由。
private final class StubOTAURLProtocol: URLProtocol, @unchecked Sendable {
    enum StubAction: Sendable {
        case success(statusCode: Int, headers: [String: String], chunks: [Data])
        case redirect(statusCode: Int, location: URL)
        case rawFinishWithoutResponse
        case hangUntilStopped(onStarted: (@Sendable () -> Void)? = nil)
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

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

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
        case let .success(statusCode, headers, chunks):
            guard !isStopped,
                  let response = HTTPURLResponse(
                      url: url,
                      statusCode: statusCode,
                      httpVersion: "HTTP/1.1",
                      headerFields: headers
                  ) else {
                return
            }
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
                  ) else {
                return
            }
            let nextRequest = URLRequest(url: location)
            client?.urlProtocol(self, wasRedirectedTo: nextRequest, redirectResponse: response)
        case .rawFinishWithoutResponse:
            if !isStopped {
                client?.urlProtocolDidFinishLoading(self)
            }
        case let .hangUntilStopped(onStarted):
            guard !isStopped,
                  let response = HTTPURLResponse(
                      url: url,
                      statusCode: 200,
                      httpVersion: "HTTP/1.1",
                      headerFields: [:]
                  ) else {
                return
            }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            onStarted?()
        }
    }

    override func stopLoading() {
        isStopped = true
    }
}

@Suite("HTTPS OTA 更新源与传输安全门禁测试")
struct HTTPSOTAFetcherTests {
    @Test("端点配置拒绝非 HTTPS、凭据、查询参数、片段、路径穿越与非法边界")
    func endpointConfigurationRejectsInsecureSchemesCredentialsQueryFragmentAndInvalidBounds() throws {
        let invalidURLStrings = [
            "http://ota.spaceguard.test/v1",
            "file:///tmp/ota",
            "https://user:pass@ota.spaceguard.test/v1",
            "https://ota.spaceguard.test/v1?token=abc",
            "https://ota.spaceguard.test/v1#frag",
            "https://ota.spaceguard.test/v1/../secret",
            "https:///missing-host/v1"
        ]
        for urlString in invalidURLStrings {
            let url = try #require(URL(string: urlString))
            #expect(throws: SpaceGuardError.self) {
                try OTAEndpointConfiguration(baseURL: url)
            }
        }

        let validURL = try #require(URL(string: "https://ota.spaceguard.test/rules"))
        #expect(throws: SpaceGuardError.self) {
            try OTAEndpointConfiguration(baseURL: validURL, allowedHosts: [])
        }
        #expect(throws: SpaceGuardError.self) {
            try OTAEndpointConfiguration(baseURL: validURL, allowedHosts: ["cdn.spaceguard.test"])
        }
        #expect(throws: SpaceGuardError.self) {
            try OTAEndpointConfiguration(baseURL: validURL, manifestPathComponent: "../manifest.json")
        }
        #expect(throws: SpaceGuardError.self) {
            try OTAEndpointConfiguration(baseURL: validURL, manifestPathComponent: "same.json", rulesPathComponent: "same.json")
        }
        #expect(throws: SpaceGuardError.self) {
            try OTAEndpointConfiguration(baseURL: validURL, timeoutInterval: 0.5)
        }
        #expect(throws: SpaceGuardError.self) {
            try OTAEndpointConfiguration(baseURL: validURL, timeoutInterval: 61)
        }
        #expect(throws: SpaceGuardError.self) {
            try OTAEndpointConfiguration(baseURL: validURL, maxSignatureBytes: 32)
        }
        #expect(throws: SpaceGuardError.self) {
            try OTAEndpointConfiguration(baseURL: validURL, maxManifestBytes: 2_000_000)
        }
        #expect(throws: SpaceGuardError.self) {
            try OTAEndpointConfiguration(baseURL: validURL, maxRulesBytes: 32_000_000)
        }

        let validConfig = try OTAEndpointConfiguration(baseURL: validURL, allowedHosts: ["OTA.SpaceGuard.TEST"])
        #expect(validConfig.allowedHosts == ["ota.spaceguard.test"])
        #expect(try validConfig.signatureURL().lastPathComponent == "manifest.sig")
        #expect(try validConfig.manifestURL().lastPathComponent == "manifest.json")
        #expect(try validConfig.rulesURL().lastPathComponent == "rules.json")
    }

    @Test("HTTPSOTAFetcher 顺序拉取三元组并接入 OTAManagerActor 完成验签生效与异常保护")
    func httpsFetcherEndToEndAppliesVerifiedUpdateAndRollsBackWithOTAManagerActor() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("spaceguard-https-ota-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let keyPair = Curve25519.Signing.PrivateKey()
        let baseDate = Date(timeIntervalSince1970: 1_780_000_000)
        let builtinPack = try makeBuiltinPack()
        let payloadV1 = try makeSignedPayload(
            privateKey: keyPair,
            packVersion: "1.0.0",
            rulesEntries: [
                makeRuleEntry(id: "ota.https.v1", packVersion: "1.0.0", path: "~/Library/Caches/HTTPSV1", defaultSelected: false)
            ],
            publishedAt: baseDate,
            expiresAt: baseDate.addingTimeInterval(3600)
        )

        let config = try OTAEndpointConfiguration(
            baseURL: try #require(URL(string: "https://ota.spaceguard.test/prod")),
            maxSignatureBytes: 512,
            maxManifestBytes: 65_536,
            maxRulesBytes: 1_048_576
        )
        let transport = MockOTAHTTPTransport()
        await transport.setResponse(forPathSuffix: "manifest.sig") { req, _, _ in
            OTAHTTPResponse(statusCode: 200, body: payloadV1.signatureData, finalURL: req.url)
        }
        await transport.setResponse(forPathSuffix: "manifest.json") { req, _, _ in
            OTAHTTPResponse(statusCode: 200, body: payloadV1.manifestData, finalURL: req.url)
        }
        await transport.setResponse(forPathSuffix: "rules.json") { req, _, _ in
            OTAHTTPResponse(statusCode: 200, body: payloadV1.rulesData, finalURL: req.url)
        }

        let fetcher = HTTPSOTAFetcher(configuration: config, transport: transport)
        let archiveURL = tempDir.appendingPathComponent("ota-archive.json")
        let manager = try OTAManagerActor(
            archiveURL: archiveURL,
            homeDirectory: otaFixtureHome,
            publicKey: keyPair.publicKey,
            builtinPack: builtinPack,
            fetcher: fetcher,
            clock: { baseDate.addingTimeInterval(60) }
        )

        let applied = try await manager.applyUpdate()
        #expect(applied.packVersion == "1.0.0")
        #expect(await manager.activeOTAVersion() == "1.0.0")

        let recorded = await transport.requests()
        #expect(recorded.map(\.url.lastPathComponent) == ["manifest.sig", "manifest.json", "rules.json"])
        #expect(recorded.map(\.maxBytes) == [512, 65_536, 1_048_576])
        for req in recorded {
            #expect(req.method == "GET")
            #expect(req.cachePolicy == .reloadIgnoringLocalAndRemoteCacheData)
            #expect(!req.shouldHandleCookies)
        }

        // 后续更新遇到 500、空载荷、跨主机 finalURL 或超限载荷时，绝不覆盖现有已激活规则包
        await transport.setResponse(forPathSuffix: "manifest.sig") { req, _, _ in
            OTAHTTPResponse(statusCode: 500, body: Data("err".utf8), finalURL: req.url)
        }
        await #expect(throws: SpaceGuardError.self) {
            try await manager.applyUpdate()
        }
        #expect(await manager.activeOTAVersion() == "1.0.0")

        let evilHostURL = try #require(URL(string: "https://evil.other-host.test/manifest.sig"))
        await transport.setResponse(forPathSuffix: "manifest.sig") { _, _, _ in
            OTAHTTPResponse(statusCode: 200, body: payloadV1.signatureData, finalURL: evilHostURL)
        }
        await #expect(throws: SpaceGuardError.self) {
            try await manager.applyUpdate()
        }
        #expect(await manager.activeOTAVersion() == "1.0.0")

        await transport.setResponse(forPathSuffix: "manifest.sig") { req, _, _ in
            OTAHTTPResponse(statusCode: 200, body: Data(repeating: 0x41, count: 600), finalURL: req.url)
        }
        await #expect(throws: SpaceGuardError.self) {
            try await manager.applyUpdate()
        }
        #expect(await manager.activeOTAVersion() == "1.0.0")

        await transport.setResponse(forPathSuffix: "manifest.sig") { req, _, _ in
            OTAHTTPResponse(statusCode: 200, body: Data(), finalURL: req.url)
        }
        await #expect(throws: SpaceGuardError.self) {
            try await manager.applyUpdate()
        }
        #expect(await manager.activeOTAVersion() == "1.0.0")

        // 回滚至内置基线验证档案完整
        let rolled = try await manager.rollbackToPrevious()
        #expect(rolled == nil)
        #expect(await manager.activeOTAVersion() == nil)
    }

    @Test("加固 URLSession 配置强制禁用 Cookie、缓存、持久凭据并要求 TLS 1.2+")
    func urlSessionHardenedConfigurationDisablesCookiesCacheCredentialsAndEnforcesTLS() {
        let config = URLSessionOTAHTTPTransport.makeHardenedConfiguration(timeoutInterval: 12)
        #expect(config.requestCachePolicy == .reloadIgnoringLocalAndRemoteCacheData)
        #expect(config.urlCache == nil)
        #expect(!config.httpShouldSetCookies)
        #expect(config.httpCookieAcceptPolicy == .never)
        #expect(config.httpCookieStorage == nil)
        #expect(config.urlCredentialStorage == nil)
        #expect(!config.waitsForConnectivity)
        #expect(config.tlsMinimumSupportedProtocolVersion == .TLSv12)
        #expect(config.timeoutIntervalForRequest == 12)
        #expect(config.timeoutIntervalForResource == 12)
    }

    @Test("真实 URLSession 注入离线 URLProtocol 拦截重定向、超限分块、空响应与非 200 状态")
    func urlSessionTransportRealURLProtocolBlocksRedirectsOversizedChunksAndReadsValidTripleOffline() async throws {
        let host = "ota-\(UUID().uuidString.lowercased()).spaceguard.test"
        let redirectHost = "redirect-\(UUID().uuidString.lowercased()).spaceguard.test"
        defer {
            StubOTAURLProtocol.unregister(host: host)
            StubOTAURLProtocol.unregister(host: redirectHost)
        }

        let keyPair = Curve25519.Signing.PrivateKey()
        let baseDate = Date(timeIntervalSince1970: 1_780_100_000)
        let payload = try makeSignedPayload(
            privateKey: keyPair,
            packVersion: "2.0.0",
            rulesEntries: [
                makeRuleEntry(id: "ota.proto.v2", packVersion: "2.0.0", path: "~/Library/Caches/ProtoV2", defaultSelected: false)
            ],
            publishedAt: baseDate,
            expiresAt: baseDate.addingTimeInterval(3600)
        )

        StubOTAURLProtocol.register(host: host) { req in
            switch req.url?.lastPathComponent {
            case "manifest.sig":
                return .success(statusCode: 200, headers: [:], chunks: [payload.signatureData])
            case "manifest.json":
                return .success(statusCode: 200, headers: [:], chunks: [payload.manifestData])
            case "rules.json":
                let mid = payload.rulesData.count / 2
                return .success(
                    statusCode: 200,
                    headers: [:],
                    chunks: [Data(payload.rulesData.prefix(mid)), Data(payload.rulesData.dropFirst(mid))]
                )
            case "redirect.sig":
                let target = URL(string: "https://\(redirectHost)/evil.sig") ?? URL(fileURLWithPath: "/")
                return .redirect(statusCode: 302, location: target)
            case "header-too-large.json":
                return .success(
                    statusCode: 200,
                    headers: ["Content-Length": "1000"],
                    chunks: [Data(repeating: 0x42, count: 100)]
                )
            case "chunk-too-large.json":
                return .success(
                    statusCode: 200,
                    headers: [:],
                    chunks: [
                        Data(repeating: 0x41, count: 100),
                        Data(repeating: 0x42, count: 100),
                        Data(repeating: 0x43, count: 100)
                    ]
                )
            case "empty.json":
                return .success(statusCode: 200, headers: ["Content-Length": "0"], chunks: [])
            default:
                return .success(statusCode: 404, headers: [:], chunks: [Data("not found".utf8)])
            }
        }
        StubOTAURLProtocol.register(host: redirectHost) { _ in
            .success(statusCode: 200, headers: [:], chunks: [Data("redirected".utf8)])
        }

        let transport = URLSessionOTAHTTPTransport(
            timeoutInterval: 10,
            protocolClasses: [StubOTAURLProtocol.self]
        )
        let config = try OTAEndpointConfiguration(
            baseURL: try #require(URL(string: "https://\(host)/ota"))
        )
        let fetcher = HTTPSOTAFetcher(configuration: config, transport: transport)

        // 1. 离线真实 URLSession 拉取分块三元组并通过 Ed25519 验签
        let fetched = try await fetcher.fetchLatest()
        let verifier = OTASignatureVerifier(publicKey: keyPair.publicKey, clock: { baseDate.addingTimeInterval(30) })
        let verified = try verifier.verify(payload: fetched)
        #expect(verified.pack.packVersion == "2.0.0")

        // 2. 302 重定向被彻底阻断且二次目标请求计数严格为 0
        let redirectReq = URLRequest(url: try #require(URL(string: "https://\(host)/ota/redirect.sig")))
        await #expect(throws: SpaceGuardError.self) {
            try await transport.send(redirectReq, maxBytes: 512, allowedHosts: [host, redirectHost])
        }
        #expect(StubOTAURLProtocol.hitCount(forHost: redirectHost) == 0)

        // 3. Content-Length 声明超限与流式分块超限均触发熔断
        let headerLargeReq = URLRequest(url: try #require(URL(string: "https://\(host)/ota/header-too-large.json")))
        await #expect(throws: SpaceGuardError.self) {
            try await transport.send(headerLargeReq, maxBytes: 250, allowedHosts: [host])
        }

        let chunkLargeReq = URLRequest(url: try #require(URL(string: "https://\(host)/ota/chunk-too-large.json")))
        await #expect(throws: SpaceGuardError.self) {
            try await transport.send(chunkLargeReq, maxBytes: 250, allowedHosts: [host])
        }

        // 4. 空响应与 404 状态均被拒绝
        let emptyReq = URLRequest(url: try #require(URL(string: "https://\(host)/ota/empty.json")))
        await #expect(throws: SpaceGuardError.self) {
            try await transport.send(emptyReq, maxBytes: 250, allowedHosts: [host])
        }

        let notFoundReq = URLRequest(url: try #require(URL(string: "https://\(host)/ota/missing.json")))
        await #expect(throws: SpaceGuardError.self) {
            try await transport.send(notFoundReq, maxBytes: 250, allowedHosts: [host])
        }
    }

    @Test("顺序无关一次性状态机保证先取消后登记及途中取消均确定性返回")
    func oneShotTransferStateIsOrderIndependentAcrossCancelBeforeAttachAndAfterAttach() async throws {
        // 1. 先 settle(.cancelled) 再 attach(continuation)：必须立即返回 cancelled 且不启动任务，后续 settle 忽略
        let preSettledState = OTAOneShotTransferState()
        let firstSettle = preSettledState.settle(.failure(SpaceGuardError.cancelled))
        #expect(firstSettle == nil)

        var shouldStartFromAttach = true
        do {
            _ = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<OTAHTTPResponse, Error>) in
                let attachment = preSettledState.attach(continuation: continuation)
                shouldStartFromAttach = attachment.shouldStartTask
                if let immediate = attachment.immediateResult {
                    continuation.resume(with: immediate)
                }
            }
            Issue.record("先取消后登记应当抛出 SpaceGuardError.cancelled")
        } catch let error as SpaceGuardError {
            #expect(error == .cancelled)
        }
        #expect(!shouldStartFromAttach)

        let duplicateSettle = preSettledState.settle(
            .success(OTAHTTPResponse(statusCode: 200, body: Data("late".utf8), finalURL: nil))
        )
        #expect(duplicateSettle == nil)

        // 2. 先 attach(continuation) 再 settle(.cancelled)：必须立即唤醒等待者并拒绝后续重复 settle
        let postSettledState = OTAOneShotTransferState()
        do {
            _ = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<OTAHTTPResponse, Error>) in
                let attachment = postSettledState.attach(continuation: continuation)
                #expect(attachment.immediateResult == nil)
                #expect(attachment.shouldStartTask)
                let pending = postSettledState.settle(.failure(SpaceGuardError.cancelled))
                #expect(pending != nil)
                if let pending {
                    pending.continuation.resume(with: pending.result)
                }
            }
            Issue.record("先登记后取消应当抛出 SpaceGuardError.cancelled")
        } catch let error as SpaceGuardError {
            #expect(error == .cancelled)
        }
        #expect(postSettledState.settle(.failure(SpaceGuardError.cancelled)) == nil)

        // 3. 提前已取消的 Task 与挂起请求途中取消，均在离线环境下确定性返回 .cancelled
        let host = "cancel-\(UUID().uuidString.lowercased()).spaceguard.test"
        defer { StubOTAURLProtocol.unregister(host: host) }
        let inFlightStarted = BoundedOTAGate<Void>(label: "StubOTAURLProtocol.inFlightStarted")
        StubOTAURLProtocol.register(host: host) { _ in
            .hangUntilStopped(onStarted: {
                inFlightStarted.finish(.success(()))
            })
        }

        let transport = URLSessionOTAHTTPTransport(
            timeoutInterval: 10,
            protocolClasses: [StubOTAURLProtocol.self]
        )
        let hangURL = try #require(URL(string: "https://\(host)/ota/hang.json"))

        let preCancelStarted = BoundedOTAGate<Void>(label: "transport.preCancelStarted")
        let preCancelProceed = BoundedOTAGate<Void>(label: "transport.preCancelProceed")
        defer { preCancelProceed.finish(.success(())) }
        let preCancelledTask = Task {
            preCancelStarted.finish(.success(()))
            _ = try? await preCancelProceed.wait(timeoutSeconds: 2.0)
            #expect(Task.isCancelled)
            return try await transport.send(URLRequest(url: hangURL), maxBytes: 512, allowedHosts: [host])
        }
        defer { preCancelledTask.cancel() }
        try await preCancelStarted.wait(timeoutSeconds: 2.0)
        preCancelledTask.cancel()
        preCancelProceed.finish(.success(()))
        do {
            _ = try await preCancelledTask.value
            Issue.record("提前取消的 Task 不应成功返回")
        } catch let error as SpaceGuardError {
            #expect(error == .cancelled)
        }
        #expect(StubOTAURLProtocol.hitCount(forHost: host) == 0)

        let inFlightTask = Task {
            try await transport.send(URLRequest(url: hangURL), maxBytes: 512, allowedHosts: [host])
        }
        defer { inFlightTask.cancel() }
        try await inFlightStarted.wait(timeoutSeconds: 2.0)
        #expect(StubOTAURLProtocol.hitCount(forHost: host) == 1)
        inFlightTask.cancel()
        do {
            _ = try await inFlightTask.value
            Issue.record("运行中取消的传输不应成功返回")
        } catch let error as SpaceGuardError {
            #expect(error == .cancelled)
        }
    }

    @Test("缺少运输层状态或最终 URL 证据必须拒绝，绝不默认 HTTP 200")
    func missingTransportEvidenceRejectedWithoutDefaultingToHTTP200() async throws {
        let host = "evidence-\(UUID().uuidString.lowercased()).spaceguard.test"
        defer { StubOTAURLProtocol.unregister(host: host) }
        StubOTAURLProtocol.register(host: host) { _ in .rawFinishWithoutResponse }

        let transport = URLSessionOTAHTTPTransport(
            timeoutInterval: 10,
            protocolClasses: [StubOTAURLProtocol.self]
        )
        let missingRespReq = URLRequest(url: try #require(URL(string: "https://\(host)/ota/no-response.json")))
        do {
            _ = try await transport.send(missingRespReq, maxBytes: 512, allowedHosts: [host])
            Issue.record("缺少 URLResponse 的传输完成绝不能默认成 HTTP 200")
        } catch let error as SpaceGuardError {
            guard case .invalidRulePack = error else {
                Issue.record("期望 invalidRulePack，实际为: \(error)")
                return
            }
        }

        // MockOTAHTTPTransport 返回 statusCode 200 但 finalURL 为 nil 时，HTTPSOTAFetcher 同样必须拒绝且不影响已激活版本
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("spaceguard-ota-no-url-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let keyPair = Curve25519.Signing.PrivateKey()
        let baseDate = Date(timeIntervalSince1970: 1_780_200_000)
        let builtinPack = try makeBuiltinPack()
        let validV1 = try makeSignedPayload(
            privateKey: keyPair,
            packVersion: "1.0.0",
            rulesEntries: [
                makeRuleEntry(id: "ota.evidence.v1", packVersion: "1.0.0", path: "~/Library/Caches/EvidenceV1", defaultSelected: false)
            ],
            publishedAt: baseDate,
            expiresAt: baseDate.addingTimeInterval(3600)
        )

        let config = try OTAEndpointConfiguration(baseURL: try #require(URL(string: "https://\(host)/ota")))
        let mockTransport = MockOTAHTTPTransport()
        await mockTransport.setResponse(forPathSuffix: "manifest.sig") { req, _, _ in
            OTAHTTPResponse(statusCode: 200, body: validV1.signatureData, finalURL: req.url)
        }
        await mockTransport.setResponse(forPathSuffix: "manifest.json") { req, _, _ in
            OTAHTTPResponse(statusCode: 200, body: validV1.manifestData, finalURL: req.url)
        }
        await mockTransport.setResponse(forPathSuffix: "rules.json") { req, _, _ in
            OTAHTTPResponse(statusCode: 200, body: validV1.rulesData, finalURL: req.url)
        }

        let fetcher = HTTPSOTAFetcher(configuration: config, transport: mockTransport)
        let manager = try OTAManagerActor(
            archiveURL: tempDir.appendingPathComponent("ota-archive.json"),
            homeDirectory: otaFixtureHome,
            publicKey: keyPair.publicKey,
            builtinPack: builtinPack,
            fetcher: fetcher,
            clock: { baseDate.addingTimeInterval(30) }
        )
        _ = try await manager.applyUpdate()
        #expect(await manager.activeOTAVersion() == "1.0.0")

        // 下一次更新返回 finalURL: nil（缺失最终 URL 证据）-> 拒绝，且 1.0.0 完好
        await mockTransport.setResponse(forPathSuffix: "manifest.sig") { _, _, _ in
            OTAHTTPResponse(statusCode: 200, body: validV1.signatureData, finalURL: nil)
        }
        await #expect(throws: SpaceGuardError.self) {
            try await manager.applyUpdate()
        }
        #expect(await manager.activeOTAVersion() == "1.0.0")
    }
}

// MARK: - OTA 可信恢复与显式更新调度器测试（100% 离线）

private actor CountingOTAFetcher: OTAFetching {
    private var nextPayload: OTAFetchPayload
    private var nextSuspension: OTAFetchSuspensionHandle?
    private(set) var fetchCount = 0

    init(payload: OTAFetchPayload) {
        self.nextPayload = payload
    }

    func setPayload(_ payload: OTAFetchPayload) {
        self.nextPayload = payload
    }

    func armNextFetchSuspension(
        label: String = "CountingOTAFetcher",
        timeoutSeconds: Double = 2.0
    ) -> OTAFetchSuspensionHandle {
        let handle = OTAFetchSuspensionHandle(label: label, timeoutSeconds: timeoutSeconds)
        self.nextSuspension = handle
        return handle
    }

    func fetchLatest() async throws -> OTAFetchPayload {
        fetchCount += 1
        if let suspension = nextSuspension {
            nextSuspension = nil
            try await suspension.suspendFetch()
        }
        return nextPayload
    }
}

@Suite("OTA 可信恢复与显式更新调度器测试")
struct OTARecoveryAndSyncCoordinatorTests {
    @Test("锁定档案拒绝无效或降级恢复包并保留原损坏文件，校验通过后备份并保留水位线解除锁定")
    func lockedArchiveRecoveryRejectsInvalidOrDowngradedPayloadAndPreservesCorruptFileUntilVerified() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("spaceguard-ota-recovery-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let keyPair = Curve25519.Signing.PrivateKey()
        let baseDate = Date(timeIntervalSince1970: 1_785_000_000)
        let builtinPack = try makeBuiltinPack()
        let v1 = try makeSignedPayload(
            privateKey: keyPair,
            packVersion: "1.0.0",
            rulesEntries: [
                makeRuleEntry(id: "ota.rec.v1", packVersion: "1.0.0", path: "~/Library/Caches/RecV1", defaultSelected: false)
            ],
            publishedAt: baseDate,
            expiresAt: baseDate.addingTimeInterval(7200)
        )
        let v2 = try makeSignedPayload(
            privateKey: keyPair,
            packVersion: "2.0.0",
            rulesEntries: [
                makeRuleEntry(id: "ota.rec.v2", packVersion: "2.0.0", path: "~/Library/Caches/RecV2", defaultSelected: false)
            ],
            publishedAt: baseDate.addingTimeInterval(120),
            expiresAt: baseDate.addingTimeInterval(7200)
        )

        let archiveURL = tempDir.appendingPathComponent("ota-archive.json")
        let fetcher = CountingOTAFetcher(payload: v1)

        // 1. 正常安装 v1，随后写入不一致的伪造索引导致重启进入锁定状态（但保留 decodedWatermark）
        do {
            let manager = try OTAManagerActor(
                archiveURL: archiveURL,
                homeDirectory: otaFixtureHome,
                publicKey: keyPair.publicKey,
                builtinPack: builtinPack,
                fetcher: fetcher,
                clock: { baseDate.addingTimeInterval(10) }
            )
            _ = try await manager.applyUpdate()
            // 未锁定时拒绝恢复
            await #expect(throws: SpaceGuardError.self) {
                try await manager.recoverLockedArchiveToBaseline(trustedMinimumPublishedAt: baseDate)
            }
        }

        let store = OTASignedArchiveStore(archiveURL: archiveURL)
        guard case var .loaded(corruptedState) = try store.load() else {
            Issue.record("期望读取到已保存的 OTA 档案")
            return
        }
        corruptedState.rollbackStack.append("9.9.9-missing")
        // 故意篡改未签名的 highestPublishedAt 为更早时间，验证不会被当成可信水位
        corruptedState.highestPublishedAt = baseDate.addingTimeInterval(-10_000)
        try store.save(corruptedState)
        let corruptSnapshotBytes = try Data(contentsOf: archiveURL)

        let lockedManager = try OTAManagerActor(
            archiveURL: archiveURL,
            homeDirectory: otaFixtureHome,
            publicKey: keyPair.publicKey,
            builtinPack: builtinPack,
            fetcher: fetcher,
            clock: { baseDate.addingTimeInterval(200) }
        )
        #expect(await lockedManager.isArchivePausedForRecovery())
        #expect(await lockedManager.activeOTAVersion() == nil)
        #expect(await lockedManager.currentStatusSnapshot().highestPublishedAt == nil)

        // 2. 无可信外部水位下限时（nil），两条恢复路径均必须拒绝且保持锁定、原损坏文件完好且不产生备份
        await #expect(throws: SpaceGuardError.self) {
            try await lockedManager.recoverLockedArchiveToBaseline(trustedMinimumPublishedAt: nil)
        }
        await #expect(throws: SpaceGuardError.self) {
            try await lockedManager.recoverLockedArchive(with: v2, trustedMinimumPublishedAt: nil)
        }
        // 即使传入较早的外部下限，损坏签名或早于等于已签名记录 v1 水位线的包仍被拒绝
        var tamperedV2Sig = v2.signatureData
        tamperedV2Sig[0] ^= 0xFF
        let badV2 = OTAFetchPayload(manifestData: v2.manifestData, rulesData: v2.rulesData, signatureData: tamperedV2Sig)
        await #expect(throws: SpaceGuardError.self) {
            try await lockedManager.recoverLockedArchive(with: badV2, trustedMinimumPublishedAt: baseDate.addingTimeInterval(-500))
        }
        await #expect(throws: SpaceGuardError.self) {
            try await lockedManager.recoverLockedArchive(with: v1, trustedMinimumPublishedAt: baseDate.addingTimeInterval(-500))
        }
        #expect(await lockedManager.isArchivePausedForRecovery())
        #expect(try Data(contentsOf: archiveURL) == corruptSnapshotBytes)
        let filesBeforeValidRecovery = try FileManager.default.contentsOfDirectory(atPath: tempDir.path)
        #expect(!filesBeforeValidRecovery.contains(where: { $0.contains(".corrupt.") }))

        // 3. 提供可信外部水位下限与已验签高于水位线的 v2 成功恢复：原损坏档案被备份，v2 立即生效并持久保留水位线
        let recoveryResult = try await lockedManager.recoverLockedArchive(with: v2, trustedMinimumPublishedAt: baseDate)
        #expect(recoveryResult.activeVersion == "2.0.0")
        #expect(recoveryResult.preservedWatermark == baseDate.addingTimeInterval(120))
        if let backupPath = recoveryResult.backupArchivePath {
            #expect(try Data(contentsOf: URL(fileURLWithPath: backupPath)) == corruptSnapshotBytes)
        } else {
            Issue.record("期望生成损坏档案取证备份")
        }
        #expect(!(await lockedManager.isArchivePausedForRecovery()))
        #expect(await lockedManager.activeOTAVersion() == "2.0.0")

        // 4. 模拟 JSON 彻底损坏后：缺失可信下限拒绝恢复；提供可信下限后基线模式恢复成功并保留防倒退水位线
        let rawGarbage = Data("{not-json".utf8)
        try rawGarbage.write(to: archiveURL, options: [.atomic])
        let garbageLockedManager = try OTAManagerActor(
            archiveURL: archiveURL,
            homeDirectory: otaFixtureHome,
            publicKey: keyPair.publicKey,
            builtinPack: builtinPack,
            fetcher: fetcher,
            clock: { baseDate.addingTimeInterval(250) }
        )
        #expect(await garbageLockedManager.isArchivePausedForRecovery())
        #expect(await garbageLockedManager.currentStatusSnapshot().highestPublishedAt == nil)

        await #expect(throws: SpaceGuardError.self) {
            try await garbageLockedManager.recoverLockedArchiveToBaseline(trustedMinimumPublishedAt: nil)
        }
        #expect(await garbageLockedManager.isArchivePausedForRecovery())
        #expect(try Data(contentsOf: archiveURL) == rawGarbage)

        let baselineResult = try await garbageLockedManager.recoverLockedArchiveToBaseline(
            trustedMinimumPublishedAt: baseDate.addingTimeInterval(120)
        )
        #expect(baselineResult.activeVersion == nil)
        #expect(baselineResult.preservedWatermark == baseDate.addingTimeInterval(120))
        #expect(!(await garbageLockedManager.isArchivePausedForRecovery()))

        // 恢复后旧包 v1 仍被水位线拒绝，绝不发生版本倒退
        await fetcher.setPayload(v1)
        await #expect(throws: SpaceGuardError.self) {
            try await garbageLockedManager.applyUpdate()
        }
    }

    @Test("OTASyncCoordinator 默认关闭自动检查、节流冷却并支持单飞互斥与手动触发")
    func syncCoordinatorDefaultsDisabledThrottlesScheduledChecksAndForwardsManualAndRollback() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("spaceguard-ota-sync-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let keyPair = Curve25519.Signing.PrivateKey()
        let baseDate = Date(timeIntervalSince1970: 1_785_100_000)
        let clock = MutableClock(baseDate)
        let builtinPack = try makeBuiltinPack()

        let v1 = try makeSignedPayload(
            privateKey: keyPair,
            packVersion: "1.0.0",
            rulesEntries: [
                makeRuleEntry(id: "ota.sync.v1", packVersion: "1.0.0", path: "~/Library/Caches/SyncV1", defaultSelected: false)
            ],
            publishedAt: baseDate,
            expiresAt: baseDate.addingTimeInterval(86_400)
        )
        let v2 = try makeSignedPayload(
            privateKey: keyPair,
            packVersion: "2.0.0",
            rulesEntries: [
                makeRuleEntry(id: "ota.sync.v2", packVersion: "2.0.0", path: "~/Library/Caches/SyncV2", defaultSelected: false)
            ],
            publishedAt: baseDate.addingTimeInterval(300),
            expiresAt: baseDate.addingTimeInterval(86_400)
        )

        let fetcher = CountingOTAFetcher(payload: v1)
        let manager = try OTAManagerActor(
            archiveURL: tempDir.appendingPathComponent("ota-archive.json"),
            homeDirectory: otaFixtureHome,
            publicKey: keyPair.publicKey,
            builtinPack: builtinPack,
            fetcher: fetcher,
            clock: { clock.now() }
        )

        let coordinator = OTASyncCoordinator(manager: manager, clock: { clock.now() })

        // 1. 默认关闭自动检查：scheduled 直接跳过且零网络调用
        let initialScheduled = try await coordinator.checkForUpdates(trigger: .scheduled)
        #expect(initialScheduled == .skippedDisabled)
        #expect(await fetcher.fetchCount == 0)

        // 2. 显式手动触发绕过自动开关，成功拉取激活 v1
        let manualOutcome = try await coordinator.checkForUpdates(trigger: .manual)
        #expect(manualOutcome == .updated(packVersion: "1.0.0"))
        #expect(await fetcher.fetchCount == 1)

        // 3. 开启自动检查（最小冷却 3600s）：冷却期内跳过，跨过冷却期后拉取 v2
        await coordinator.updatePolicy(try OTASyncPolicy(isAutomaticCheckEnabled: true, minimumCheckInterval: 3600))
        clock.advance(by: 600)
        let cooldownOutcome = try await coordinator.checkForUpdates(trigger: .scheduled)
        if case let .skippedCooldown(nextAllowedAt) = cooldownOutcome {
            #expect(nextAllowedAt == baseDate.addingTimeInterval(3600))
        } else {
            Issue.record("期望处于冷却期跳过，实际为: \(cooldownOutcome)")
        }
        #expect(await fetcher.fetchCount == 1)

        await fetcher.setPayload(v2)
        clock.advance(by: 3100)
        let scheduledSuccess = try await coordinator.checkForUpdates(trigger: .scheduled)
        #expect(scheduledSuccess == .updated(packVersion: "2.0.0"))
        #expect(await fetcher.fetchCount == 2)

        // 4. 单飞互斥：并发检查时后发请求被拒绝且不触发额外拉取
        let v3 = try makeSignedPayload(
            privateKey: keyPair,
            packVersion: "3.0.0",
            rulesEntries: [
                makeRuleEntry(id: "ota.sync.v3", packVersion: "3.0.0", path: "~/Library/Caches/SyncV3", defaultSelected: false)
            ],
            publishedAt: baseDate.addingTimeInterval(600),
            expiresAt: baseDate.addingTimeInterval(86_400)
        )
        await fetcher.setPayload(v3)
        let suspension = await fetcher.armNextFetchSuspension(label: "syncCoordinator.v3")
        defer { suspension.release() }

        let firstTask = Task {
            try await coordinator.checkForUpdates(trigger: .manual)
        }
        try await suspension.waitUntilEntered()
        await #expect(throws: SpaceGuardError.self) {
            try await coordinator.checkForUpdates(trigger: .manual)
        }
        suspension.release()
        let firstOutcome = try await firstTask.value
        #expect(firstOutcome == .updated(packVersion: "3.0.0"))
        #expect(await fetcher.fetchCount == 3)

        // 5. 一键回滚与状态快照校验
        let rolledBack = try await coordinator.rollbackToPrevious()
        #expect(rolledBack == "2.0.0")
        let status = await coordinator.status()
        #expect(status.managerSnapshot.activeVersion == "2.0.0")
        #expect(status.lastErrorMessage == nil)
    }

    @Test("调度器在首次挂起前占位单飞，并在挂起期间用户关闭后跳过且不更新拉取时间")
    func syncCoordinatorClaimsSingleFlightBeforeFirstSuspensionAndRespectsMidFlightDisableWithoutUpdatingLastAttempt() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("spaceguard-ota-sync-race-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let keyPair = Curve25519.Signing.PrivateKey()
        let baseDate = Date(timeIntervalSince1970: 1_785_200_000)
        let builtinPack = try makeBuiltinPack()
        let v1 = try makeSignedPayload(
            privateKey: keyPair,
            packVersion: "1.0.0",
            rulesEntries: [
                makeRuleEntry(id: "ota.race.v1", packVersion: "1.0.0", path: "~/Library/Caches/RaceV1", defaultSelected: false)
            ],
            publishedAt: baseDate,
            expiresAt: baseDate.addingTimeInterval(86_400)
        )

        let fetcher = CountingOTAFetcher(payload: v1)
        let manager = try OTAManagerActor(
            archiveURL: tempDir.appendingPathComponent("ota-archive.json"),
            homeDirectory: otaFixtureHome,
            publicKey: keyPair.publicKey,
            builtinPack: builtinPack,
            fetcher: fetcher,
            clock: { baseDate.addingTimeInterval(30) }
        )

        actor CoordinatorBox {
            weak var coordinator: OTASyncCoordinator?
            func set(_ c: OTASyncCoordinator) { coordinator = c }
        }
        let box = CoordinatorBox()
        let reentrantRejected = ManagedAtomicFlag()

        let coordinator = OTASyncCoordinator(
            manager: manager,
            policy: try OTASyncPolicy(isAutomaticCheckEnabled: true, minimumCheckInterval: 3600),
            clock: { baseDate.addingTimeInterval(30) },
            afterSnapshotSuspendHook: {
                guard let coord = await box.coordinator else { return }
                do {
                    _ = try await coord.checkForUpdates(trigger: .scheduled)
                } catch {
                    reentrantRejected.mark()
                }
                // 模拟首次挂起期间用户关闭自动更新
                if let disabledPolicy = try? OTASyncPolicy(isAutomaticCheckEnabled: false, minimumCheckInterval: 3600) {
                    await coord.updatePolicy(disabledPolicy)
                }
            }
        )
        await box.set(coordinator)

        let outcome = try await coordinator.checkForUpdates(trigger: .scheduled)
        #expect(outcome == .skippedDisabled)
        #expect(reentrantRejected.value)
        #expect(await fetcher.fetchCount == 0)

        let status = await coordinator.status()
        #expect(status.lastCheckAttemptAt == nil)
        #expect(!status.isChecking)
    }

    @Test("OTAManagerActor 与 FeatureLedger 全生命周期双写同步及跨重启一致性核验")
    func otaManagerAndFeatureLedgerLifecycleSyncAcrossRestarts() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SpaceGuardOTALedgerSync-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let archiveURL = tempDir.appendingPathComponent("ota-archive.json")
        let dbURL = tempDir.appendingPathComponent("ota-ledger.sqlite")
        let keyPair = Curve25519.Signing.PrivateKey()
        let baseDate = Date(timeIntervalSince1970: 1_750_000_000)
        let builtinPack = try makeBuiltinPack()

        let v1 = try makeSignedPayload(
            privateKey: keyPair,
            packVersion: "1.0.0",
            rulesEntries: [
                makeRuleEntry(id: "ota.sync.v1", packVersion: "1.0.0", path: "~/Library/Caches/OTASyncV1", defaultSelected: false)
            ],
            publishedAt: baseDate,
            expiresAt: baseDate.addingTimeInterval(86_400)
        )
        let v2 = try makeSignedPayload(
            privateKey: keyPair,
            packVersion: "2.0.0",
            rulesEntries: [
                makeRuleEntry(id: "ota.sync.v2", packVersion: "2.0.0", path: "~/Library/Caches/OTASyncV2", defaultSelected: false)
            ],
            publishedAt: baseDate.addingTimeInterval(120),
            expiresAt: baseDate.addingTimeInterval(86_400)
        )

        let ledger1 = try FeatureLedger(databaseURL: dbURL)
        let fetcher = MockOTAFetcher(payload: v1)
        let manager1 = try await OTAManagerActor.openWithLedger(
            archiveURL: archiveURL,
            ledger: ledger1,
            homeDirectory: otaFixtureHome,
            publicKey: keyPair.publicKey,
            builtinPack: builtinPack,
            fetcher: fetcher,
            clock: { baseDate.addingTimeInterval(180) }
        )
        #expect(await !manager1.isArchivePausedForRecovery())

        _ = try await manager1.applyUpdate()
        await fetcher.setPayload(v2)
        _ = try await manager1.applyUpdate()

        #expect(try await ledger1.activeRulePack(source: .ota)?.version == "2.0.0")
        #expect(try await ledger1.cleanupRules(source: .ota, version: "2.0.0").map(\.id) == ["ota.sync.v2"])
        try await ledger1.close()

        // 重启后用新 Ledger 实例打开并审计一致性
        let ledger2 = try FeatureLedger(databaseURL: dbURL)
        let manager2 = try await OTAManagerActor.openWithLedger(
            archiveURL: archiveURL,
            ledger: ledger2,
            homeDirectory: otaFixtureHome,
            publicKey: keyPair.publicKey,
            builtinPack: builtinPack,
            fetcher: fetcher,
            clock: { baseDate.addingTimeInterval(240) }
        )
        let snap2 = await manager2.currentStatusSnapshot()
        #expect(!snap2.isArchiveLocked)
        #expect(snap2.activeVersion == "2.0.0")

        // 回滚至 v1，再回滚至无 OTA 基线，均同步更新账本并在重启后通过一致性审计
        let rolledToV1 = try await manager2.rollbackToPrevious()
        #expect(rolledToV1 == "1.0.0")
        #expect(try await ledger2.activeRulePack(source: .ota)?.version == "1.0.0")

        let rolledToBaseline = try await manager2.rollbackToPrevious()
        #expect(rolledToBaseline == nil)
        #expect(try await ledger2.activeRulePack(source: .ota) == nil)
        try await ledger2.close()

        let ledger3 = try FeatureLedger(databaseURL: dbURL)
        let manager3 = try await OTAManagerActor.openWithLedger(
            archiveURL: archiveURL,
            ledger: ledger3,
            homeDirectory: otaFixtureHome,
            publicKey: keyPair.publicKey,
            builtinPack: builtinPack,
            fetcher: fetcher,
            clock: { baseDate.addingTimeInterval(300) }
        )
        let snap3 = await manager3.currentStatusSnapshot()
        #expect(!snap3.isArchiveLocked)
        #expect(snap3.activeVersion == nil)
        try await ledger3.close()
    }

    @Test("启动发现 OTA 档案与 FeatureLedger 漂移时立即 fail-closed 锁定并降级基线")
    func otaManagerLocksFailClosedWhenStartupLedgerDivergesFromArchive() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SpaceGuardOTALedgerDiverge-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let archiveURL = tempDir.appendingPathComponent("ota-archive.json")
        let dbURL = tempDir.appendingPathComponent("ota-ledger.sqlite")
        let keyPair = Curve25519.Signing.PrivateKey()
        let baseDate = Date(timeIntervalSince1970: 1_750_000_000)
        let builtinPack = try makeBuiltinPack()

        let v1 = try makeSignedPayload(
            privateKey: keyPair,
            packVersion: "1.0.0",
            rulesEntries: [
                makeRuleEntry(id: "ota.diverge.v1", packVersion: "1.0.0", path: "~/Library/Caches/OTADivergeV1", defaultSelected: false)
            ],
            publishedAt: baseDate,
            expiresAt: baseDate.addingTimeInterval(86_400)
        )

        // 先仅用无 ledger 管理器写入档案 v1，此时账本内没有任何记录 -> 启动审计必须锁定
        let fetcher = MockOTAFetcher(payload: v1)
        let archiveOnlyManager = try OTAManagerActor(
            archiveURL: archiveURL,
            homeDirectory: otaFixtureHome,
            publicKey: keyPair.publicKey,
            builtinPack: builtinPack,
            fetcher: fetcher,
            clock: { baseDate.addingTimeInterval(60) }
        )
        _ = try await archiveOnlyManager.applyUpdate()

        let emptyLedger = try FeatureLedger(databaseURL: dbURL)
        let lockedManager = try await OTAManagerActor.openWithLedger(
            archiveURL: archiveURL,
            ledger: emptyLedger,
            homeDirectory: otaFixtureHome,
            publicKey: keyPair.publicKey,
            builtinPack: builtinPack,
            fetcher: fetcher,
            clock: { baseDate.addingTimeInterval(120) }
        )
        let snap = await lockedManager.currentStatusSnapshot()
        #expect(snap.isArchiveLocked)
        #expect(snap.activeVersion == nil)
        #expect(snap.lockReason != nil)
        try await emptyLedger.close()
    }

    @Test("OTA 双写账本中途失败时立即 fail-closed 锁定并在可信恢复后对齐解锁")
    func otaManagerDualWriteFailureLocksAndSupportsTrustedRecoveryAlignment() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SpaceGuardOTALedgerFail-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let archiveURL = tempDir.appendingPathComponent("ota-archive.json")
        let dbURL = tempDir.appendingPathComponent("ota-ledger.sqlite")
        let keyPair = Curve25519.Signing.PrivateKey()
        let baseDate = Date(timeIntervalSince1970: 1_750_000_000)
        let builtinPack = try makeBuiltinPack()

        let v1 = try makeSignedPayload(
            privateKey: keyPair,
            packVersion: "1.0.0",
            rulesEntries: [
                makeRuleEntry(id: "ota.dual.v1", packVersion: "1.0.0", path: "~/Library/Caches/OTADualV1", defaultSelected: false)
            ],
            publishedAt: baseDate,
            expiresAt: baseDate.addingTimeInterval(86_400)
        )
        let v2 = try makeSignedPayload(
            privateKey: keyPair,
            packVersion: "2.0.0",
            rulesEntries: [
                makeRuleEntry(id: "ota.dual.v2", packVersion: "2.0.0", path: "~/Library/Caches/OTADualV2", defaultSelected: false)
            ],
            publishedAt: baseDate.addingTimeInterval(180),
            expiresAt: baseDate.addingTimeInterval(86_400)
        )

        let failNextSync = ManagedAtomicFlag()
        failNextSync.mark()

        let ledger1 = try FeatureLedger(databaseURL: dbURL)
        let fetcher = MockOTAFetcher(payload: v1)
        let manager1 = try await OTAManagerActor.openWithLedger(
            archiveURL: archiveURL,
            ledger: ledger1,
            beforeLedgerSyncHook: {
                if failNextSync.value {
                    throw SpaceGuardError.storageError(reason: "模拟 FeatureLedger 双写中断")
                }
            },
            homeDirectory: otaFixtureHome,
            publicKey: keyPair.publicKey,
            builtinPack: builtinPack,
            fetcher: fetcher,
            clock: { baseDate.addingTimeInterval(60) }
        )

        do {
            _ = try await manager1.applyUpdate()
            Issue.record("双写中断应抛出 SpaceGuardError")
        } catch is SpaceGuardError {}
        let lockedSnap = await manager1.currentStatusSnapshot()
        #expect(lockedSnap.isArchiveLocked)
        #expect(lockedSnap.activeVersion == nil)
        #expect(try await ledger1.activeRulePack(source: .ota) == nil)

        // 账本同步钩子仍失败时，recoverLockedArchiveToBaseline 必须拒绝解锁且不动档案
        do {
            _ = try await manager1.recoverLockedArchiveToBaseline(trustedMinimumPublishedAt: baseDate)
            Issue.record("账本同步失败时应拒绝恢复并抛出 SpaceGuardError")
        } catch is SpaceGuardError {}
        #expect(await manager1.isArchivePausedForRecovery())
        try await ledger1.close()

        // 取消故障注入并用新 Ledger 实例启动：启动审计仍保持锁定；执行可信恢复后对齐解锁
        let ledger2 = try FeatureLedger(databaseURL: dbURL)
        let manager2 = try await OTAManagerActor.openWithLedger(
            archiveURL: archiveURL,
            ledger: ledger2,
            homeDirectory: otaFixtureHome,
            publicKey: keyPair.publicKey,
            builtinPack: builtinPack,
            fetcher: fetcher,
            clock: { baseDate.addingTimeInterval(240) }
        )
        #expect(await manager2.isArchivePausedForRecovery())

        let recoveryResult = try await manager2.recoverLockedArchive(
            with: v2,
            trustedMinimumPublishedAt: baseDate
        )
        #expect(recoveryResult.activeVersion == "2.0.0")
        #expect(await !manager2.isArchivePausedForRecovery())
        #expect(try await ledger2.activeRulePack(source: .ota)?.version == "2.0.0")
        try await ledger2.close()

        // 再次重启以正常账本核验完全一致
        let ledger3 = try FeatureLedger(databaseURL: dbURL)
        let manager3 = try await OTAManagerActor.openWithLedger(
            archiveURL: archiveURL,
            ledger: ledger3,
            homeDirectory: otaFixtureHome,
            publicKey: keyPair.publicKey,
            builtinPack: builtinPack,
            fetcher: fetcher,
            clock: { baseDate.addingTimeInterval(300) }
        )
        let snap3 = await manager3.currentStatusSnapshot()
        #expect(!snap3.isArchiveLocked)
        #expect(snap3.activeVersion == "2.0.0")
        try await ledger3.close()
    }

    @Test("账本等价 JSON 定义可通过核验恢复；规则正文或启用状态篡改在启动和回滚前均被锁定拒绝")
    func otaManagerVerifiesFullRuleContentAndEnabledFlagOnStartupAndBeforeRollback() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SpaceGuardOTAContentVerify-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let keyPair = Curve25519.Signing.PrivateKey()
        let baseDate = Date(timeIntervalSince1970: 1_750_000_000)
        let builtinPack = try makeBuiltinPack()

        let v1 = try makeSignedPayload(
            privateKey: keyPair,
            packVersion: "1.0.0",
            rulesEntries: [
                makeRuleEntry(id: "ota.content.v1", packVersion: "1.0.0", path: "~/Library/Caches/ContentV1", defaultSelected: false)
            ],
            publishedAt: baseDate,
            expiresAt: baseDate.addingTimeInterval(86_400)
        )
        let v2 = try makeSignedPayload(
            privateKey: keyPair,
            packVersion: "2.0.0",
            rulesEntries: [
                makeRuleEntry(id: "ota.content.v2", packVersion: "2.0.0", path: "~/Library/Caches/ContentV2", defaultSelected: false)
            ],
            publishedAt: baseDate.addingTimeInterval(120),
            expiresAt: baseDate.addingTimeInterval(86_400)
        )

        // 1. 同 ID/同定义（不同空白/键序的等价 JSON）正常合成记录写入档案与账本 -> 启动核验通过并恢复激活
        let validArchiveURL = tempDir.appendingPathComponent("valid-archive.json")
        let validDBURL = tempDir.appendingPathComponent("valid-ledger.sqlite")
        let fetcher = MockOTAFetcher(payload: v1)
        let seedManager = try OTAManagerActor(
            archiveURL: validArchiveURL,
            homeDirectory: otaFixtureHome,
            publicKey: keyPair.publicKey,
            builtinPack: builtinPack,
            fetcher: fetcher,
            clock: { baseDate.addingTimeInterval(60) }
        )
        _ = try await seedManager.applyUpdate()

        let equivLedger = try FeatureLedger(databaseURL: validDBURL)
        let v1RulesObj = try #require(try JSONSerialization.jsonObject(with: v1.rulesData) as? [String: Any])
        let v1RuleDict = try #require((v1RulesObj["rules"] as? [[String: Any]])?.first)
        let prettyRuleData = try JSONSerialization.data(withJSONObject: v1RuleDict, options: [.prettyPrinted])
        let prettyRuleJSON = String(decoding: prettyRuleData, as: UTF8.self)
        try await equivLedger.storeRulePack(
            RulePackVersion(
                version: "1.0.0",
                source: .ota,
                signatureEd25519: v1.signatureData,
                installedAt: baseDate.addingTimeInterval(60),
                isActive: true,
                rollbackEligible: true
            ),
            rules: [CleanupRule(id: "ota.content.v1", definitionJSON: prettyRuleJSON, enabled: true)]
        )
        let restoredManager = try await OTAManagerActor.openWithLedger(
            archiveURL: validArchiveURL,
            ledger: equivLedger,
            homeDirectory: otaFixtureHome,
            publicKey: keyPair.publicKey,
            builtinPack: builtinPack,
            fetcher: fetcher,
            clock: { baseDate.addingTimeInterval(90) }
        )
        #expect(await restoredManager.activeOTAVersion() == "1.0.0")
        #expect(await !restoredManager.isArchivePausedForRecovery())
        try await equivLedger.close()

        // 2. 同 ID、同数量、同签名，但账本规则正文被篡改或 enabled=false -> 启动核验必须锁定
        for (idx, tamperedEnabled, tamperedPath) in [(0, false, "~/Library/Caches/ContentV1"), (1, true, "~/Library/Caches/TamperedPath")] {
            let badDBURL = tempDir.appendingPathComponent("bad-ledger-\(idx).sqlite")
            let badLedger = try FeatureLedger(databaseURL: badDBURL)
            var badDict = v1RuleDict
            var matchDict = (badDict["match"] as? [String: Any]) ?? [:]
            matchDict["path"] = tamperedPath
            badDict["match"] = matchDict
            let badJSON = String(decoding: try JSONSerialization.data(withJSONObject: badDict, options: [.sortedKeys]), as: UTF8.self)
            try await badLedger.storeRulePack(
                RulePackVersion(
                    version: "1.0.0",
                    source: .ota,
                    signatureEd25519: v1.signatureData,
                    installedAt: baseDate.addingTimeInterval(60),
                    isActive: true,
                    rollbackEligible: true
                ),
                rules: [CleanupRule(id: "ota.content.v1", definitionJSON: badJSON, enabled: tamperedEnabled)]
            )
            let lockedManager = try await OTAManagerActor.openWithLedger(
                archiveURL: validArchiveURL,
                ledger: badLedger,
                homeDirectory: otaFixtureHome,
                publicKey: keyPair.publicKey,
                builtinPack: builtinPack,
                fetcher: fetcher,
                clock: { baseDate.addingTimeInterval(90) }
            )
            #expect(await lockedManager.isArchivePausedForRecovery())
            #expect(await lockedManager.activeOTAVersion() == nil)
            try await badLedger.close()
        }

        // 3. 运行期回滚前目标账本规则内容被篡改（v2 活跃、回滚栈含 v1，但账本 v1 规则被改）：
        //    回滚前必须拒绝激活 v1 并立即进入锁定，保持档案不切向 v1
        let rbArchiveURL = tempDir.appendingPathComponent("rb-archive.json")
        let rbDBURL = tempDir.appendingPathComponent("rb-ledger.sqlite")
        let rbSeedManager = try OTAManagerActor(
            archiveURL: rbArchiveURL,
            homeDirectory: otaFixtureHome,
            publicKey: keyPair.publicKey,
            builtinPack: builtinPack,
            fetcher: fetcher,
            clock: { baseDate.addingTimeInterval(60) }
        )
        _ = try await rbSeedManager.applyUpdate()
        await fetcher.setPayload(v2)
        _ = try await rbSeedManager.applyUpdate()

        // 构造一个 v2 一致、但 v1 规则正文被篡改的账本（通过无 ledger 打开？不，用 openWithLedger 前先写入，
        // 这里先用正常一致账本打开后再在同库另建不一致？直接构造先开后：为了测回滚前拦住，
        // 我们使用 v1 正确入库 + applyUpdate v2 后，再在同 SQLite 用 SQL UPDATE 仅改 v1 definition_json？
        // 没有直接 SQL 入口就用两条记录分别 store：v1 篡改版 + v2 正常版，先验证启动审计锁住它；
        // 更进一步验证运行时直接对回滚目标做校验：当 v1 与 v2 在账本中且 v1 规则被改时，
        // rollback(to: "1.0.0") 在调用时会先于 recordRulePackRollback 校验并锁定）
        let rbLedger = try FeatureLedger(databaseURL: rbDBURL)
        var tamperedV1Dict = v1RuleDict
        var tamperedV1Match = (tamperedV1Dict["match"] as? [String: Any]) ?? [:]
        tamperedV1Match["path"] = "~/Library/Caches/TamperedRollbackTarget"
        tamperedV1Dict["match"] = tamperedV1Match
        let tamperedV1JSON = String(decoding: try JSONSerialization.data(withJSONObject: tamperedV1Dict, options: [.sortedKeys]), as: UTF8.self)
        try await rbLedger.storeRulePack(
            RulePackVersion(
                version: "1.0.0",
                source: .ota,
                signatureEd25519: v1.signatureData,
                installedAt: baseDate.addingTimeInterval(60),
                isActive: false,
                rollbackEligible: true
            ),
            rules: [CleanupRule(id: "ota.content.v1", definitionJSON: tamperedV1JSON, enabled: true)]
        )
        let v2RulesObj = try #require(try JSONSerialization.jsonObject(with: v2.rulesData) as? [String: Any])
        let v2RuleDict = try #require((v2RulesObj["rules"] as? [[String: Any]])?.first)
        let v2RuleJSON = String(decoding: try JSONSerialization.data(withJSONObject: v2RuleDict, options: [.sortedKeys]), as: UTF8.self)
        try await rbLedger.storeRulePack(
            RulePackVersion(
                version: "2.0.0",
                source: .ota,
                signatureEd25519: v2.signatureData,
                installedAt: baseDate.addingTimeInterval(150),
                isActive: true,
                rollbackEligible: true
            ),
            rules: [CleanupRule(id: "ota.content.v2", definitionJSON: v2RuleJSON, enabled: true)]
        )

        let rbLockedOnStartup = try await OTAManagerActor.openWithLedger(
            archiveURL: rbArchiveURL,
            ledger: rbLedger,
            homeDirectory: otaFixtureHome,
            publicKey: keyPair.publicKey,
            builtinPack: builtinPack,
            fetcher: fetcher,
            clock: { baseDate.addingTimeInterval(200) }
        )
        #expect(await rbLockedOnStartup.isArchivePausedForRecovery())
        #expect(await rbLockedOnStartup.activeOTAVersion() == nil)
        do {
            try await rbLockedOnStartup.rollback(to: "1.0.0")
            Issue.record("目标回滚版本账本规则内容不一致时必须保持锁定并拒绝回滚")
        } catch is SpaceGuardError {}
        #expect(try await rbLedger.activeRulePack(source: .ota)?.version == "2.0.0")
        try await rbLedger.close()

        // 3b. 已解锁运行期回滚前拦截：正常启动并连续热更 v1 -> v2 后，在运行期篡改账本 v1 规则 enabled=0 或正文，
        //     分别验证 rollbackToPrevious() 与 rollback(to: "1.0.0") 均在修改档案/账本前锁定并拒绝激活
        for (idx, sqlUpdate) in [
            "UPDATE CleanupRule SET enabled = 0 WHERE source = 'ota' AND pack_version = '1.0.0';",
            "UPDATE CleanupRule SET definition_json = '{\"id\":\"ota.content.v1\",\"tampered\":true}' WHERE source = 'ota' AND pack_version = '1.0.0';"
        ].enumerated() {
            let liveArchiveURL = tempDir.appendingPathComponent("live-rb-archive-\(idx).json")
            let liveDBURL = tempDir.appendingPathComponent("live-rb-ledger-\(idx).sqlite")
            let liveFetcher = MockOTAFetcher(payload: v1)
            let liveLedger = try FeatureLedger(databaseURL: liveDBURL)
            let liveManager = try await OTAManagerActor.openWithLedger(
                archiveURL: liveArchiveURL,
                ledger: liveLedger,
                homeDirectory: otaFixtureHome,
                publicKey: keyPair.publicKey,
                builtinPack: builtinPack,
                fetcher: liveFetcher,
                clock: { baseDate.addingTimeInterval(60) }
            )
            _ = try await liveManager.applyUpdate()
            await liveFetcher.setPayload(v2)
            _ = try await liveManager.applyUpdate()
            #expect(await !liveManager.isArchivePausedForRecovery())
            #expect(await liveManager.activeOTAVersion() == "2.0.0")

            try executeRawSQL(sqlUpdate, databaseURL: liveDBURL)

            do {
                if idx == 0 {
                    _ = try await liveManager.rollbackToPrevious()
                } else {
                    try await liveManager.rollback(to: "1.0.0")
                }
                Issue.record("已解锁运行期回滚目标规则内容或启用状态被篡改时必须锁定并拒绝")
            } catch is SpaceGuardError {}

            #expect(await liveManager.isArchivePausedForRecovery())
            #expect(await liveManager.activeOTAVersion() == nil)
            #expect(try await liveLedger.activeRulePack(source: .ota)?.version == "2.0.0")
            try await liveLedger.close()
        }

        // 4. SQLite 字节不同但 Swift Unicode 规范等价的重复 rule.id（NFC vs NFD）不得触发 Dictionary(uniqueKeysWithValues:) 崩溃，
        //    必须可失败查重并进入锁定降级基线
        let unicodeArchiveURL = tempDir.appendingPathComponent("unicode-dup-archive.json")
        let unicodeDBURL = tempDir.appendingPathComponent("unicode-dup-ledger.sqlite")
        let nfcID = "ota.dup.\u{00E9}"
        let nfdID = "ota.dup.e\u{0301}"
        let dupArchivePayload = try makeSignedPayload(
            privateKey: keyPair,
            packVersion: "1.0.0",
            rulesEntries: [
                makeRuleEntry(id: "ota.dup.first", packVersion: "1.0.0", path: "~/Library/Caches/DupFirst", defaultSelected: false),
                makeRuleEntry(id: "ota.dup.second", packVersion: "1.0.0", path: "~/Library/Caches/DupSecond", defaultSelected: false)
            ],
            publishedAt: baseDate,
            expiresAt: baseDate.addingTimeInterval(86_400)
        )
        let dupSeedManager = try OTAManagerActor(
            archiveURL: unicodeArchiveURL,
            homeDirectory: otaFixtureHome,
            publicKey: keyPair.publicKey,
            builtinPack: builtinPack,
            fetcher: MockOTAFetcher(payload: dupArchivePayload),
            clock: { baseDate.addingTimeInterval(60) }
        )
        _ = try await dupSeedManager.applyUpdate()

        let dupLedger = try FeatureLedger(databaseURL: unicodeDBURL)
        let dupRuleJSON1 = String(
            decoding: try JSONSerialization.data(
                withJSONObject: makeRuleEntry(id: nfcID, packVersion: "1.0.0", path: "~/Library/Caches/DupNFC", defaultSelected: false),
                options: [.sortedKeys]
            ),
            as: UTF8.self
        )
        let dupRuleJSON2 = String(
            decoding: try JSONSerialization.data(
                withJSONObject: makeRuleEntry(id: nfdID, packVersion: "1.0.0", path: "~/Library/Caches/DupNFD", defaultSelected: false),
                options: [.sortedKeys]
            ),
            as: UTF8.self
        )
        try await dupLedger.storeRulePack(
            RulePackVersion(
                version: "1.0.0",
                source: .ota,
                signatureEd25519: dupArchivePayload.signatureData,
                installedAt: baseDate.addingTimeInterval(60),
                isActive: true,
                rollbackEligible: true
            ),
            rules: [
                CleanupRule(id: nfcID, definitionJSON: dupRuleJSON1, enabled: true),
                CleanupRule(id: nfdID, definitionJSON: dupRuleJSON2, enabled: true)
            ]
        )

        let dupLockedManager = try await OTAManagerActor.openWithLedger(
            archiveURL: unicodeArchiveURL,
            ledger: dupLedger,
            homeDirectory: otaFixtureHome,
            publicKey: keyPair.publicKey,
            builtinPack: builtinPack,
            fetcher: MockOTAFetcher(payload: dupArchivePayload),
            clock: { baseDate.addingTimeInterval(90) }
        )
        #expect(await dupLockedManager.isArchivePausedForRecovery())
        #expect(await dupLockedManager.activeOTAVersion() == nil)
        try await dupLedger.close()
    }

    @Test("OTASyncCoordinator 单飞互斥覆盖回滚与锁定恢复并收敛错误状态")
    func syncCoordinatorExclusiveMutexProtectsRollbacksAndClearsStaleErrorMessage() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("spaceguard-ota-mutex-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let keyPair = Curve25519.Signing.PrivateKey()
        let baseDate = Date(timeIntervalSince1970: 1_785_200_000)
        let clock = MutableClock(baseDate)
        let builtinPack = try makeBuiltinPack()

        let v1 = try makeSignedPayload(
            privateKey: keyPair,
            packVersion: "1.0.0",
            rulesEntries: [
                makeRuleEntry(id: "ota.mutex.v1", packVersion: "1.0.0", path: "~/Library/Caches/MutexV1", defaultSelected: false)
            ],
            publishedAt: baseDate,
            expiresAt: baseDate.addingTimeInterval(86_400)
        )
        let v2 = try makeSignedPayload(
            privateKey: keyPair,
            packVersion: "2.0.0",
            rulesEntries: [
                makeRuleEntry(id: "ota.mutex.v2", packVersion: "2.0.0", path: "~/Library/Caches/MutexV2", defaultSelected: false)
            ],
            publishedAt: baseDate.addingTimeInterval(60),
            expiresAt: baseDate.addingTimeInterval(86_400)
        )
        let v3 = try makeSignedPayload(
            privateKey: keyPair,
            packVersion: "3.0.0",
            rulesEntries: [
                makeRuleEntry(id: "ota.mutex.v3", packVersion: "3.0.0", path: "~/Library/Caches/MutexV3", defaultSelected: false)
            ],
            publishedAt: baseDate.addingTimeInterval(120),
            expiresAt: baseDate.addingTimeInterval(86_400)
        )

        let fetcher = CountingOTAFetcher(payload: v1)
        let manager = try OTAManagerActor(
            archiveURL: tempDir.appendingPathComponent("ota-archive.json"),
            homeDirectory: otaFixtureHome,
            publicKey: keyPair.publicKey,
            builtinPack: builtinPack,
            fetcher: fetcher,
            clock: { clock.now() }
        )
        let coordinator = OTASyncCoordinator(manager: manager, clock: { clock.now() })

        #expect(try await coordinator.checkForUpdates(trigger: .manual) == .updated(packVersion: "1.0.0"))
        await fetcher.setPayload(v2)
        #expect(try await coordinator.checkForUpdates(trigger: .manual) == .updated(packVersion: "2.0.0"))

        // 检查 v3 通过可控同步点精确挂起在 fetch 内部，并发调用均必须精确命中“协调器忙”而非其他错误
        let gatedFetcher = CountingOTAFetcher(payload: v3)
        let gatedManager = try OTAManagerActor(
            archiveURL: tempDir.appendingPathComponent("ota-gated-archive.json"),
            homeDirectory: otaFixtureHome,
            publicKey: keyPair.publicKey,
            builtinPack: builtinPack,
            fetcher: gatedFetcher,
            clock: { clock.now() }
        )
        let gatedCoordinator = OTASyncCoordinator(manager: gatedManager, clock: { clock.now() })
        let expectedBusyReason = "OTA 更新检查或状态切换正在进行中，拒绝并发重入"

        await gatedFetcher.setPayload(v1)
        #expect(try await gatedCoordinator.checkForUpdates(trigger: .manual) == .updated(packVersion: "1.0.0"))
        await gatedFetcher.setPayload(v2)
        #expect(try await gatedCoordinator.checkForUpdates(trigger: .manual) == .updated(packVersion: "2.0.0"))

        await gatedFetcher.setPayload(v3)
        let v3Suspension = await gatedFetcher.armNextFetchSuspension(label: "gatedCoordinator.v3")
        defer { v3Suspension.release() }

        let inFlight = Task {
            try await gatedCoordinator.checkForUpdates(trigger: .manual)
        }
        try await v3Suspension.waitUntilEntered()

        let busyStatus = await gatedCoordinator.status()
        #expect(busyStatus.isChecking)
        #expect(busyStatus.managerSnapshot.activeVersion == "2.0.0")
        let fetchCountDuringFlight = await gatedFetcher.fetchCount
        #expect(fetchCountDuringFlight == 3)

        try await assertThrowsBusy(reason: expectedBusyReason) {
            try await gatedCoordinator.rollbackToPrevious()
        }
        try await assertThrowsBusy(reason: expectedBusyReason) {
            try await gatedCoordinator.rollback(to: "1.0.0")
        }
        try await assertThrowsBusy(reason: expectedBusyReason) {
            try await gatedCoordinator.recoverLockedArchiveToBaseline(trustedMinimumPublishedAt: baseDate)
        }
        try await assertThrowsBusy(reason: expectedBusyReason) {
            try await gatedCoordinator.recoverLockedArchive(with: v3, trustedMinimumPublishedAt: baseDate)
        }

        // 被拒并发请求不得修改任何在途状态或触发额外拉取
        let statusAfterRejections = await gatedCoordinator.status()
        #expect(statusAfterRejections.managerSnapshot.activeVersion == "2.0.0")
        #expect(statusAfterRejections.lastErrorMessage == nil)
        #expect(await gatedFetcher.fetchCount == 3)

        v3Suspension.release()
        #expect(try await inFlight.value == .updated(packVersion: "3.0.0"))
        #expect(!(await gatedCoordinator.status()).isChecking)

        // 验证真实处于锁定状态时，挂起检查期间调用恢复同样被协调器单飞拒绝（而非进入锁定恢复逻辑）
        let lockedArchiveURL = tempDir.appendingPathComponent("ota-locked-busy.json")
        try Data("{corrupted".utf8).write(to: lockedArchiveURL)
        let lockedManager = try OTAManagerActor(
            archiveURL: lockedArchiveURL,
            homeDirectory: otaFixtureHome,
            publicKey: keyPair.publicKey,
            builtinPack: builtinPack,
            fetcher: gatedFetcher,
            clock: { clock.now() }
        )
        let hookGate = AsyncGate(label: "lockedCoordinator.afterSnapshot")
        defer { hookGate.release() }
        let lockedCoordinator = OTASyncCoordinator(
            manager: lockedManager,
            clock: { clock.now() },
            afterSnapshotSuspendHook: {
                await hookGate.enterAndWait()
            }
        )
        let lockedCheckTask = Task {
            try await lockedCoordinator.checkForUpdates(trigger: .manual)
        }
        try await hookGate.waitUntilEntered()
        try await assertThrowsBusy(reason: expectedBusyReason) {
            try await lockedCoordinator.recoverLockedArchiveToBaseline(trustedMinimumPublishedAt: baseDate)
        }
        try await assertThrowsBusy(reason: expectedBusyReason) {
            try await lockedCoordinator.recoverLockedArchive(with: v3, trustedMinimumPublishedAt: baseDate)
        }
        #expect((await lockedCoordinator.status()).managerSnapshot.isArchiveLocked)
        hookGate.release()
        let lockedOutcome = try await lockedCheckTask.value
        guard case .skippedLocked = lockedOutcome else {
            Issue.record("预期锁定档案返回 skippedLocked，实际：\(lockedOutcome)")
            return
        }

        // 放行后使用原 gatedCoordinator 验证：失败更新产生 lastErrorMessage，成功回滚清空错误且不篡改时间戳
        let invalidPayload = OTAFetchPayload(
            manifestData: Data("invalid".utf8),
            rulesData: Data("{}".utf8),
            signatureData: Data()
        )
        await gatedFetcher.setPayload(invalidPayload)
        let statusBeforeFailure = await gatedCoordinator.status()
        let failedOutcome = try await gatedCoordinator.checkForUpdates(trigger: .manual)
        guard case .failed = failedOutcome else {
            Issue.record("预期无效载荷失败，实际：\(failedOutcome)")
            return
        }
        let statusWithError = await gatedCoordinator.status()
        #expect(statusWithError.lastErrorMessage != nil)
        let recordedAttemptAt = statusWithError.lastCheckAttemptAt
        let recordedSuccessAt = statusWithError.lastSuccessAt
        #expect(recordedSuccessAt == statusBeforeFailure.lastSuccessAt)

        try await gatedCoordinator.rollbackToPrevious()
        let statusAfterRollback = await gatedCoordinator.status()
        #expect(statusAfterRollback.managerSnapshot.activeVersion == "2.0.0")
        #expect(statusAfterRollback.lastErrorMessage == nil)
        #expect(statusAfterRollback.lastCheckAttemptAt == recordedAttemptAt)
        #expect(statusAfterRollback.lastSuccessAt == recordedSuccessAt)

        try await gatedCoordinator.rollback(to: "1.0.0")
        let statusAfterTargetRollback = await gatedCoordinator.status()
        #expect(statusAfterTargetRollback.managerSnapshot.activeVersion == "1.0.0")
        #expect(statusAfterTargetRollback.lastErrorMessage == nil)
    }

    private func assertThrowsBusy<T>(
        reason expectedReason: String,
        operation: () async throws -> T
    ) async throws {
        do {
            _ = try await operation()
            Issue.record("预期抛出单飞互斥错误 \(expectedReason)，但实际执行成功")
        } catch let error as SpaceGuardError {
            #expect(error == .invalidRulePack(reason: expectedReason))
        }
    }

    @Test("OTASyncCoordinator 受控恢复锁定档案（基线与已验签包模式 + expectedLockReason 守卫）")
    func syncCoordinatorRecoversLockedArchiveViaBaselineAndSignedPayloadWithReasonGuard() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("spaceguard-ota-recover-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let keyPair = Curve25519.Signing.PrivateKey()
        let baseDate = Date(timeIntervalSince1970: 1_785_300_000)
        let builtinPack = try makeBuiltinPack()
        let archiveURL = tempDir.appendingPathComponent("ota-archive.json")

        // 写入损坏档案触发启动锁定
        try Data("{corrupted-ota-archive".utf8).write(to: archiveURL)

        let v1 = try makeSignedPayload(
            privateKey: keyPair,
            packVersion: "1.0.0",
            rulesEntries: [
                makeRuleEntry(id: "ota.recover.v1", packVersion: "1.0.0", path: "~/Library/Caches/RecoverV1", defaultSelected: false)
            ],
            publishedAt: baseDate.addingTimeInterval(60),
            expiresAt: baseDate.addingTimeInterval(86_400)
        )
        let fetcher = CountingOTAFetcher(payload: v1)
        let lockedManager = try OTAManagerActor(
            archiveURL: archiveURL,
            homeDirectory: otaFixtureHome,
            publicKey: keyPair.publicKey,
            builtinPack: builtinPack,
            fetcher: fetcher,
            clock: { baseDate }
        )
        let coordinator = OTASyncCoordinator(manager: lockedManager, clock: { baseDate })

        let skipped = try await coordinator.checkForUpdates(trigger: .manual)
        guard case let .skippedLocked(lockReason) = skipped else {
            Issue.record("预期损坏档案返回 skippedLocked，实际：\(skipped)")
            return
        }
        #expect(lockReason != nil)

        // expectedLockReason 不匹配时必须拒绝恢复并保持锁定
        await #expect(throws: SpaceGuardError.self) {
            try await coordinator.recoverLockedArchiveToBaseline(
                trustedMinimumPublishedAt: baseDate,
                expectedLockReason: "mismatched-lock-reason"
            )
        }
        #expect((await coordinator.status()).managerSnapshot.isArchiveLocked)

        // 传入精确 expectedLockReason 恢复至内置基线，清空错误后可继续正常激活 v1
        let baselineRecovery = try await coordinator.recoverLockedArchiveToBaseline(
            trustedMinimumPublishedAt: baseDate,
            expectedLockReason: lockReason
        )
        #expect(baselineRecovery.activeVersion == nil)
        let unlockedStatus = await coordinator.status()
        #expect(!unlockedStatus.managerSnapshot.isArchiveLocked)
        #expect(unlockedStatus.lastErrorMessage == nil)
        #expect(try await coordinator.checkForUpdates(trigger: .manual) == .updated(packVersion: "1.0.0"))

        // 再次构造损坏档案并通过 coordinator 经由已验签包直接恢复至 v2
        let secondArchiveURL = tempDir.appendingPathComponent("ota-archive-2.json")
        try Data("{corrupted-ota-archive-2".utf8).write(to: secondArchiveURL)
        let v2 = try makeSignedPayload(
            privateKey: keyPair,
            packVersion: "2.0.0",
            rulesEntries: [
                makeRuleEntry(id: "ota.recover.v2", packVersion: "2.0.0", path: "~/Library/Caches/RecoverV2", defaultSelected: false)
            ],
            publishedAt: baseDate.addingTimeInterval(120),
            expiresAt: baseDate.addingTimeInterval(86_400)
        )
        let secondManager = try OTAManagerActor(
            archiveURL: secondArchiveURL,
            homeDirectory: otaFixtureHome,
            publicKey: keyPair.publicKey,
            builtinPack: builtinPack,
            fetcher: CountingOTAFetcher(payload: v2),
            clock: { baseDate }
        )
        let secondCoordinator = OTASyncCoordinator(manager: secondManager, clock: { baseDate })
        let secondLockReason = (await secondCoordinator.status()).managerSnapshot.lockReason
        let payloadRecovery = try await secondCoordinator.recoverLockedArchive(
            with: v2,
            trustedMinimumPublishedAt: baseDate,
            expectedLockReason: secondLockReason
        )
        #expect(payloadRecovery.activeVersion == "2.0.0")
        let finalStatus = await secondCoordinator.status()
        #expect(!finalStatus.managerSnapshot.isArchiveLocked)
        #expect(finalStatus.managerSnapshot.activeVersion == "2.0.0")
        #expect(finalStatus.lastErrorMessage == nil)
    }

    @Test("受锁单终态同步门在超时、取消与先终结后登记场景下均确定性收敛")
    func boundedOTAGateCleansUpOnTimeoutCancelAndPreCompletedRegistration() async throws {
        // 1. 有限超时自动收敛为 OTATestGateError.timedOut，且后续 finish 不会再触发唤醒
        let timedOutGate = BoundedOTAGate<Void>(label: "selfTest.timeout")
        do {
            try await timedOutGate.wait(timeoutSeconds: 0.03)
            Issue.record("超时门控应当抛出 OTATestGateError.timedOut")
        } catch let error as OTATestGateError {
            #expect(error == .timedOut("selfTest.timeout"))
        }
        #expect(timedOutGate.isCompleted)
        #expect(!timedOutGate.finish(.success(())))
        #expect(!timedOutGate.finish(.failure(OTATestGateError.timedOut("selfTest.timeout"))))

        // 2. 挂起中取消自动收敛为 CancellationError，且后续无论同类还是异类 finish 均返回 false
        let cancelledGate = BoundedOTAGate<Void>(label: "selfTest.cancelInFlight")
        let startedGate = BoundedOTAGate<Void>(label: "selfTest.cancelStarted")
        let waitingTask = Task {
            startedGate.finish(.success(()))
            try await cancelledGate.wait(timeoutSeconds: 2.0)
        }
        defer { waitingTask.cancel() }
        try await startedGate.wait(timeoutSeconds: 2.0)
        waitingTask.cancel()
        do {
            try await waitingTask.value
            Issue.record("取消门控应当抛出 CancellationError")
        } catch is CancellationError {
            // 预期行为
        }
        #expect(cancelledGate.isCompleted)
        #expect(!cancelledGate.finish(.success(())))
        #expect(!cancelledGate.finish(.failure(CancellationError())))

        // 3. 先终结后登记：立即可得终态不挂起，且仅有首次迁移返回 true
        let preTimedOutGate = BoundedOTAGate<Void>(label: "selfTest.preTimeout")
        #expect(preTimedOutGate.finish(.failure(OTATestGateError.timedOut("selfTest.preTimeout"))))
        #expect(!preTimedOutGate.finish(.failure(OTATestGateError.timedOut("selfTest.preTimeout"))))
        do {
            try await preTimedOutGate.wait(timeoutSeconds: 2.0)
            Issue.record("先超时后登记应当立即抛出 OTATestGateError.timedOut")
        } catch let error as OTATestGateError {
            #expect(error == .timedOut("selfTest.preTimeout"))
        }

        // 3b. 同类重复信号（先 .success(1) 再 .success(2)、以及两次 CancellationError）均仅首次返回 true
        let valueRaceGate = BoundedOTAGate<Int>(label: "selfTest.valueRace")
        #expect(valueRaceGate.finish(.success(1)))
        #expect(!valueRaceGate.finish(.success(2)))
        #expect(!valueRaceGate.finish(.failure(CancellationError())))
        #expect(try await valueRaceGate.wait(timeoutSeconds: 2.0) == 1)

        let cancelRaceGate = BoundedOTAGate<Void>(label: "selfTest.cancelRace")
        #expect(cancelRaceGate.finish(.failure(CancellationError())))
        #expect(!cancelRaceGate.finish(.failure(CancellationError())))
        #expect(!cancelRaceGate.finish(.success(())))

        // 4. 提前已取消的 Task 调用 wait 立即抛出 CancellationError 并收敛
        let preCancelledGate = BoundedOTAGate<Void>(label: "selfTest.preCancelled")
        let preCancelReady = BoundedOTAGate<Void>(label: "selfTest.preCancelReady")
        let preCancelGo = BoundedOTAGate<Void>(label: "selfTest.preCancelGo")
        defer { preCancelGo.finish(.success(())) }
        let preCancelledTask = Task {
            preCancelReady.finish(.success(()))
            _ = try? await preCancelGo.wait(timeoutSeconds: 2.0)
            try await preCancelledGate.wait(timeoutSeconds: 2.0)
        }
        defer { preCancelledTask.cancel() }
        try await preCancelReady.wait(timeoutSeconds: 2.0)
        preCancelledTask.cancel()
        preCancelGo.finish(.success(()))
        do {
            try await preCancelledTask.value
            Issue.record("提前取消的 Task 等待门控应当抛出 CancellationError")
        } catch is CancellationError {
            // 预期行为
        }
        #expect(preCancelledGate.isCompleted)
    }

    @Test("OTAManagerActor 预取消与非协作拉取器返回后取消均在落盘前中止且不污染状态")
    func otaManagerAbortsOnPreCancelAndNonCooperativeFetchCancelBeforeCommit() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SpaceGuardOTACancel-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let keyPair = Curve25519.Signing.PrivateKey()
        let baseDate = Date(timeIntervalSince1970: 1_785_300_000)
        let builtinPack = try makeBuiltinPack()
        let v1 = try makeSignedPayload(
            privateKey: keyPair,
            packVersion: "1.0.0",
            rulesEntries: [
                makeRuleEntry(id: "ota.cancel.v1", packVersion: "1.0.0", path: "~/Library/Caches/CancelV1", defaultSelected: false)
            ],
            publishedAt: baseDate,
            expiresAt: baseDate.addingTimeInterval(86_400)
        )
        let archiveURL = tempDir.appendingPathComponent("ota-archive.json")
        let fetcher = CancelThenReturnPayloadOTAFetcher(payload: v1, cancelCurrentTaskOnFetch: true)
        let manager = try OTAManagerActor(
            archiveURL: archiveURL,
            homeDirectory: otaFixtureHome,
            publicKey: keyPair.publicKey,
            builtinPack: builtinPack,
            fetcher: fetcher,
            clock: { baseDate }
        )

        // 1. 预取消子任务调用 applyUpdate：零拉取、不落盘
        let preCancelledTask = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await manager.applyUpdate()
        }
        do {
            _ = try await preCancelledTask.value
            Issue.record("预取消任务调用 applyUpdate 应当抛出 CancellationError")
        } catch is CancellationError {
            // 预期行为
        } catch {
            Issue.record("预取消任务抛出了非 CancellationError: \(error)")
        }
        #expect(await fetcher.fetchCount == 0)
        #expect(!FileManager.default.fileExists(atPath: archiveURL.path))
        let preCancelSnapshot = await manager.currentStatusSnapshot()
        #expect(preCancelSnapshot.activeVersion == nil)
        #expect(preCancelSnapshot.availableRollbackVersions.isEmpty)
        #expect(preCancelSnapshot.highestPublishedAt == nil)

        // 2. 非协作拉取器在拉取时同步取消当前任务但仍返回有效载荷：必须在验签和落盘前中止
        let midFetchTask = Task {
            try await manager.applyUpdate()
        }
        do {
            _ = try await midFetchTask.value
            Issue.record("非协作拉取器返回载荷时若任务已取消应抛出 CancellationError")
        } catch is CancellationError {
            // 预期行为
        } catch {
            Issue.record("非协作拉取取消抛出了非 CancellationError: \(error)")
        }
        #expect(await fetcher.fetchCount == 1)
        #expect(await fetcher.didCancelCurrentTask)
        #expect(!FileManager.default.fileExists(atPath: archiveURL.path))
        let midCancelSnapshot = await manager.currentStatusSnapshot()
        #expect(midCancelSnapshot.activeVersion == nil)
        #expect(midCancelSnapshot.availableRollbackVersions.isEmpty)
        #expect(midCancelSnapshot.highestPublishedAt == nil)

        // 3. 模拟生产 HTTPSOTAFetcher 取消时抛出 SpaceGuardError.cancelled：应统一收敛为 CancellationError 且不落盘
        await fetcher.setCancelCurrentTaskOnFetch(false)
        await fetcher.setFailureError(SpaceGuardError.cancelled)
        do {
            _ = try await manager.applyUpdate()
            Issue.record("传输抛出 SpaceGuardError.cancelled 时应当统一抛出 CancellationError")
        } catch is CancellationError {
            // 预期行为
        } catch {
            Issue.record("SpaceGuardError.cancelled 未统一收敛为 CancellationError: \(error)")
        }
        #expect(await fetcher.fetchCount == 2)
        #expect(!FileManager.default.fileExists(atPath: archiveURL.path))
        let transportCancelSnapshot = await manager.currentStatusSnapshot()
        #expect(transportCancelSnapshot.activeVersion == nil)
        #expect(transportCancelSnapshot.highestPublishedAt == nil)

        // 4. 清除注入后再次调用应正常激活（证明 isTransitioning 与 seenVersions 未被污染）
        await fetcher.setFailureError(nil)
        let applied = try await manager.applyUpdate()
        #expect(applied.packVersion == "1.0.0")
        let finalSnapshot = await manager.currentStatusSnapshot()
        #expect(finalSnapshot.activeVersion == "1.0.0")
        #expect(finalSnapshot.highestPublishedAt == baseDate)
    }

    @Test("OTASyncCoordinator 取消原样传播 CancellationError、释放单飞锁且不污染冷却时间或错误信息")
    func otaSyncCoordinatorPropagatesCancellationWithoutPollutingCooldownOrErrorState() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SpaceGuardOTASyncCancel-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let keyPair = Curve25519.Signing.PrivateKey()
        let baseDate = Date(timeIntervalSince1970: 1_785_400_000)
        let builtinPack = try makeBuiltinPack()
        let v1 = try makeSignedPayload(
            privateKey: keyPair,
            packVersion: "1.0.0",
            rulesEntries: [
                makeRuleEntry(id: "ota.sync.cancel.v1", packVersion: "1.0.0", path: "~/Library/Caches/SyncCancelV1", defaultSelected: false)
            ],
            publishedAt: baseDate,
            expiresAt: baseDate.addingTimeInterval(86_400)
        )

        let fetcher = CountingOTAFetcher(payload: v1)
        let manager = try OTAManagerActor(
            archiveURL: tempDir.appendingPathComponent("ota-archive.json"),
            homeDirectory: otaFixtureHome,
            publicKey: keyPair.publicKey,
            builtinPack: builtinPack,
            fetcher: fetcher,
            clock: { baseDate }
        )

        // 1. 预取消 + 2. afterSnapshotSuspendHook 内同步取消当前子任务
        let hookCancelledFlag = ManagedAtomicFlag()
        let coordinator = OTASyncCoordinator(
            manager: manager,
            policy: try OTASyncPolicy(isAutomaticCheckEnabled: true, minimumCheckInterval: 3600),
            clock: { baseDate },
            afterSnapshotSuspendHook: {
                withUnsafeCurrentTask { task in
                    if let task {
                        task.cancel()
                        hookCancelledFlag.mark()
                    }
                }
            }
        )

        let preCancelledTask = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await coordinator.checkForUpdates(trigger: .scheduled)
        }
        do {
            _ = try await preCancelledTask.value
            Issue.record("预取消 checkForUpdates 应当抛出 CancellationError")
        } catch is CancellationError {
            // 预期行为
        } catch {
            Issue.record("预取消 checkForUpdates 抛出了非 CancellationError: \(error)")
        }
        #expect(await fetcher.fetchCount == 0)
        let afterPreCancel = await coordinator.status()
        #expect(!afterPreCancel.isChecking)
        #expect(afterPreCancel.lastCheckAttemptAt == nil)
        #expect(afterPreCancel.lastErrorMessage == nil)

        // 2. 在挂起钩子期间取消
        let hookCancelTask = Task {
            try await coordinator.checkForUpdates(trigger: .scheduled)
        }
        do {
            _ = try await hookCancelTask.value
            Issue.record("挂起钩子中取消 checkForUpdates 应当抛出 CancellationError")
        } catch is CancellationError {
            // 预期行为
        } catch {
            Issue.record("挂起钩子取消抛出了非 CancellationError: \(error)")
        }
        #expect(hookCancelledFlag.value)
        #expect(await fetcher.fetchCount == 0)
        let afterHookCancel = await coordinator.status()
        #expect(!afterHookCancel.isChecking)
        #expect(afterHookCancel.lastCheckAttemptAt == nil)
        #expect(afterHookCancel.lastErrorMessage == nil)

        // 3. 拉取中途取消：原样抛出 CancellationError、释放单飞锁、回滚 lastCheckAttemptAt 且不写入错误
        let cleanCoordinator = OTASyncCoordinator(
            manager: manager,
            policy: try OTASyncPolicy(isAutomaticCheckEnabled: true, minimumCheckInterval: 3600),
            clock: { baseDate }
        )
        let suspension = await fetcher.armNextFetchSuspension(label: "syncCoordinator.midCancel")
        let midFetchTask = Task {
            try await cleanCoordinator.checkForUpdates(trigger: .scheduled)
        }
        defer {
            midFetchTask.cancel()
            suspension.release()
        }
        try await suspension.waitUntilEntered()
        midFetchTask.cancel()
        do {
            _ = try await midFetchTask.value
            Issue.record("拉取中途取消应当抛出 CancellationError")
        } catch is CancellationError {
            // 预期行为
        } catch {
            Issue.record("拉取中途取消抛出了非 CancellationError: \(error)")
        }
        let afterMidCancel = await cleanCoordinator.status()
        #expect(!afterMidCancel.isChecking)
        #expect(afterMidCancel.lastCheckAttemptAt == nil)
        #expect(afterMidCancel.lastErrorMessage == nil)
        #expect(afterMidCancel.managerSnapshot.activeVersion == nil)

        // 不推进时钟立即再次触发 scheduled：因冷却期未受污染，应立即成功更新至 1.0.0
        let retryOutcome = try await cleanCoordinator.checkForUpdates(trigger: .scheduled)
        #expect(retryOutcome == .updated(packVersion: "1.0.0"))

        // 4. 回滚预取消：原样抛出 CancellationError，且保留已激活版本 1.0.0 与清零错误状态
        let rollbackPreCancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await cleanCoordinator.rollbackToPrevious()
        }
        do {
            _ = try await rollbackPreCancelled.value
            Issue.record("回滚预取消应当抛出 CancellationError")
        } catch is CancellationError {
            // 预期行为
        } catch {
            Issue.record("回滚预取消抛出了非 CancellationError: \(error)")
        }
        let afterRollbackCancel = await cleanCoordinator.status()
        #expect(!afterRollbackCancel.isChecking)
        #expect(afterRollbackCancel.lastErrorMessage == nil)
        #expect(afterRollbackCancel.managerSnapshot.activeVersion == "1.0.0")

        // 5. 传输层直接抛出与 HTTPSOTAFetcher 相同的 SpaceGuardError.cancelled：
        // 必须统一为 CancellationError、不写错误、不写冷却时间，且不推进时钟立即可再检查成功
        let transportCancelArchiveURL = tempDir.appendingPathComponent("ota-transport-cancel.json")
        let transportCancelFetcher = CancelThenReturnPayloadOTAFetcher(
            payload: v1,
            cancelCurrentTaskOnFetch: false,
            failureError: SpaceGuardError.cancelled
        )
        let transportCancelManager = try OTAManagerActor(
            archiveURL: transportCancelArchiveURL,
            homeDirectory: otaFixtureHome,
            publicKey: keyPair.publicKey,
            builtinPack: builtinPack,
            fetcher: transportCancelFetcher,
            clock: { baseDate }
        )
        let transportCancelCoordinator = OTASyncCoordinator(
            manager: transportCancelManager,
            policy: try OTASyncPolicy(isAutomaticCheckEnabled: true, minimumCheckInterval: 3600),
            clock: { baseDate }
        )
        do {
            _ = try await transportCancelCoordinator.checkForUpdates(trigger: .scheduled)
            Issue.record("传输抛出 SpaceGuardError.cancelled 时协调器应当抛出 CancellationError")
        } catch is CancellationError {
            // 预期行为
        } catch {
            Issue.record("协调器未将 SpaceGuardError.cancelled 收敛为 CancellationError: \(error)")
        }
        let afterTransportCancel = await transportCancelCoordinator.status()
        #expect(!afterTransportCancel.isChecking)
        #expect(afterTransportCancel.lastCheckAttemptAt == nil)
        #expect(afterTransportCancel.lastErrorMessage == nil)
        #expect(!FileManager.default.fileExists(atPath: transportCancelArchiveURL.path))

        await transportCancelFetcher.setFailureError(nil)
        let afterTransportCancelRetry = try await transportCancelCoordinator.checkForUpdates(trigger: .scheduled)
        #expect(afterTransportCancelRetry == .updated(packVersion: "1.0.0"))
    }

    @Test("单一生产入口 openWithLedger 热更双写、跨重启自动恢复、四层优先级、真实回滚与抗重放验收（#66）")
    func unifiedOpenWithLedgerHotUpdateRestartRecoveryAndCrossRestartRollback() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SpaceGuardOTAUnifiedE2E-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let archiveURL = tempDir.appendingPathComponent("ota-archive.json")
        let databaseURL = tempDir.appendingPathComponent("ota-ledger.sqlite")
        let keyPair = Curve25519.Signing.PrivateKey()
        let baseDate = Date(timeIntervalSince1970: 1_785_500_000)
        let v2PublishedAt = baseDate.addingTimeInterval(60)

        let builtinData = try makeRulesData(
            version: "builtin.e2e",
            entries: [
                makeRuleEntry(id: "builtin.layered", packVersion: "builtin.e2e", path: "~/Library/Caches/UnifiedLayered", risk: "R1", regenerable: true, defaultSelected: false),
                makeRuleEntry(id: "builtin.override", packVersion: "builtin.e2e", path: "~/Library/Caches/UnifiedOverride", risk: "R1", regenerable: true, defaultSelected: false)
            ]
        )
        let localData = try makeRulesData(
            version: "local.e2e",
            entries: [
                makeRuleEntry(id: "local.layered", packVersion: "local.e2e", path: "~/Library/Caches/UnifiedLayered", category: "userData", risk: "R0", regenerable: false, defaultSelected: false)
            ]
        )
        let builtinPack = try RulePackParser.parse(builtinData, source: .builtIn)
        let localPack = try RulePackParser.parse(localData, source: .local)

        let v1 = try makeSignedPayload(
            privateKey: keyPair,
            packVersion: "1.0.0",
            rulesEntries: [
                makeRuleEntry(id: "ota.unified.v1", packVersion: "1.0.0", path: "~/Library/Caches/UnifiedV1Only", risk: "R1", regenerable: true, defaultSelected: true)
            ],
            publishedAt: baseDate,
            expiresAt: baseDate.addingTimeInterval(86_400)
        )
        let v2 = try makeSignedPayload(
            privateKey: keyPair,
            packVersion: "2.0.0",
            rulesEntries: [
                makeRuleEntry(id: "ota.unified.v2.layered", packVersion: "2.0.0", path: "~/Library/Caches/UnifiedLayered", risk: "R1", regenerable: true, defaultSelected: true),
                makeRuleEntry(id: "ota.unified.v2.override", packVersion: "2.0.0", path: "~/Library/Caches/UnifiedOverride", risk: "R2", regenerable: true, defaultSelected: false),
                makeRuleEntry(id: "ota.unified.v2.only", packVersion: "2.0.0", path: "~/Library/Caches/UnifiedV2Only", risk: "R1", regenerable: true, defaultSelected: true)
            ],
            publishedAt: v2PublishedAt,
            expiresAt: baseDate.addingTimeInterval(86_400)
        )

        let fetcher = MockOTAFetcher(payload: v1)

        // 第一阶段：首次启动经单一生产入口 openWithLedger 依次激活 1.0.0 -> 2.0.0
        let ledger1 = try FeatureLedger(databaseURL: databaseURL)
        do {
            let manager1 = try await OTAManagerActor.openWithLedger(
                archiveURL: archiveURL,
                ledger: ledger1,
                homeDirectory: otaFixtureHome,
                publicKey: keyPair.publicKey,
                builtinPack: builtinPack,
                localPack: localPack,
                fetcher: fetcher,
                clock: { baseDate.addingTimeInterval(120) }
            )
            let appliedV1 = try await manager1.applyUpdate()
            #expect(appliedV1.packVersion == "1.0.0")

            await fetcher.setPayload(v2)
            let appliedV2 = try await manager1.applyUpdate()
            #expect(appliedV2.packVersion == "2.0.0")

            let activeV2 = try await ledger1.activeRulePack(source: .ota)
            #expect(activeV2?.version == "2.0.0")
            #expect(activeV2?.signatureEd25519 == v2.signatureData)
            #expect(v2.signatureData.count == 64)
            #expect(
                try await ledger1.cleanupRules(source: .ota, version: "2.0.0").map(\.id)
                    == ["ota.unified.v2.layered", "ota.unified.v2.only", "ota.unified.v2.override"]
            )
            try await ledger1.close()
        } catch {
            try? await ledger1.close()
            throw error
        }

        // 第二阶段：跨重启重建并自动恢复 2.0.0，实测四层优先级后回滚至 1.0.0
        let ledger2 = try FeatureLedger(databaseURL: databaseURL)
        do {
            let manager2 = try await OTAManagerActor.openWithLedger(
                archiveURL: archiveURL,
                ledger: ledger2,
                homeDirectory: otaFixtureHome,
                publicKey: keyPair.publicKey,
                builtinPack: builtinPack,
                localPack: localPack,
                fetcher: fetcher,
                clock: { baseDate.addingTimeInterval(180) }
            )
            let snap2 = await manager2.currentStatusSnapshot()
            #expect(!snap2.isArchiveLocked)
            #expect(snap2.activeVersion == "2.0.0")
            #expect(snap2.availableRollbackVersions == ["1.0.0", "2.0.0"])

            // 四层优先级：Denylist > local > ota > built-in，且 OTA 命中条目强制 defaultSelected == false
            let denylistHit = await manager2.classify(makeObservation(otaFixtureHome + "/.ssh/id_ed25519", fileType: .regularFile))
            #expect(denylistHit.disposition == .protected && denylistHit.effectiveRisk == .r4)

            let localWin = await manager2.classify(makeObservation(otaFixtureHome + "/Library/Caches/UnifiedLayered/item"))
            #expect(localWin.matches.map(\.source) == [.local, .ota, .builtIn])
            #expect(localWin.disposition == .readOnly && localWin.effectiveRisk == .r0)

            let otaWin = await manager2.classify(makeObservation(otaFixtureHome + "/Library/Caches/UnifiedOverride/item"))
            #expect(otaWin.matches.map(\.source) == [.ota, .builtIn])
            #expect(otaWin.matches.first?.rule.id == "ota.unified.v2.override")
            #expect(!otaWin.defaultSelected)

            let otaV2Only = await manager2.classify(makeObservation(otaFixtureHome + "/Library/Caches/UnifiedV2Only/item"))
            #expect(otaV2Only.disposition == .candidate)
            #expect(!otaV2Only.defaultSelected)

            let rolledBack = try await manager2.rollbackToPrevious()
            #expect(rolledBack == "1.0.0")
            #expect(try await ledger2.activeRulePack(source: .ota)?.version == "1.0.0")

            let v1Active = await manager2.classify(makeObservation(otaFixtureHome + "/Library/Caches/UnifiedV1Only/item"))
            #expect(v1Active.matches.first?.rule.id == "ota.unified.v1")
            #expect(!v1Active.defaultSelected)

            let v2Gone = await manager2.classify(makeObservation(otaFixtureHome + "/Library/Caches/UnifiedV2Only/item"))
            #expect(v2Gone.matches.isEmpty)
            try await ledger2.close()
        } catch {
            try? await ledger2.close()
            throw error
        }

        // 第三阶段：回滚后再次跨重启一致恢复 1.0.0，并验证抗重放/倒退保护
        let ledger3 = try FeatureLedger(databaseURL: databaseURL)
        do {
            let manager3 = try await OTAManagerActor.openWithLedger(
                archiveURL: archiveURL,
                ledger: ledger3,
                homeDirectory: otaFixtureHome,
                publicKey: keyPair.publicKey,
                builtinPack: builtinPack,
                localPack: localPack,
                fetcher: fetcher,
                clock: { baseDate.addingTimeInterval(240) }
            )
            let snap3 = await manager3.currentStatusSnapshot()
            #expect(!snap3.isArchiveLocked)
            #expect(snap3.activeVersion == "1.0.0")
            #expect(snap3.highestPublishedAt == v2PublishedAt)
            #expect(try await ledger3.activeRulePack(source: .ota)?.version == "1.0.0")

            await fetcher.setPayload(v2)
            await #expect(throws: SpaceGuardError.self) {
                try await manager3.applyUpdate()
            }
            let snapAfterReplay = await manager3.currentStatusSnapshot()
            #expect(!snapAfterReplay.isArchiveLocked)
            #expect(snapAfterReplay.activeVersion == "1.0.0")
            #expect(try await ledger3.activeRulePack(source: .ota)?.version == "1.0.0")
            try await ledger3.close()
        } catch {
            try? await ledger3.close()
            throw error
        }
    }

    @Test("单一生产入口 openWithLedger 整包拒收篡改签名、篡改规则与 Denylist 越界包且不污染档案或账本（#66）")
    func unifiedOpenWithLedgerRejectsTamperedAndDenylistPackagesWithoutMutatingArchiveOrLedger() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SpaceGuardOTAUnifiedReject-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let archiveURL = tempDir.appendingPathComponent("ota-archive.json")
        let databaseURL = tempDir.appendingPathComponent("ota-ledger.sqlite")
        let keyPair = Curve25519.Signing.PrivateKey()
        let baseDate = Date(timeIntervalSince1970: 1_785_600_000)
        let builtinPack = try makeBuiltinPack()

        let v1 = try makeSignedPayload(
            privateKey: keyPair,
            packVersion: "1.0.0",
            rulesEntries: [
                makeRuleEntry(id: "ota.reject.v1", packVersion: "1.0.0", path: "~/Library/Caches/RejectBaseV1", defaultSelected: true)
            ],
            publishedAt: baseDate,
            expiresAt: baseDate.addingTimeInterval(86_400)
        )
        let validV2 = try makeSignedPayload(
            privateKey: keyPair,
            packVersion: "2.0.0",
            rulesEntries: [
                makeRuleEntry(id: "ota.reject.v2", packVersion: "2.0.0", path: "~/Library/Caches/RejectV2", defaultSelected: false)
            ],
            publishedAt: baseDate.addingTimeInterval(60),
            expiresAt: baseDate.addingTimeInterval(86_400)
        )
        var tamperedSignature = validV2.signatureData
        tamperedSignature[0] ^= 0xFF
        let badSignaturePayload = OTAFetchPayload(
            manifestData: validV2.manifestData,
            rulesData: validV2.rulesData,
            signatureData: tamperedSignature
        )
        let badRulesPayload = OTAFetchPayload(
            manifestData: validV2.manifestData,
            rulesData: try makeRulesData(
                version: "2.0.0",
                entries: [
                    makeRuleEntry(id: "ota.reject.tampered", packVersion: "2.0.0", path: "~/Library/Caches/TamperedV2", defaultSelected: false)
                ]
            ),
            signatureData: validV2.signatureData
        )
        let denylistPayload = try makeSignedPayload(
            privateKey: keyPair,
            packVersion: "2.0.0",
            rulesEntries: [
                makeRuleEntry(id: "ota.reject.ssh", packVersion: "2.0.0", path: "~/.ssh", defaultSelected: false)
            ],
            publishedAt: baseDate.addingTimeInterval(60),
            expiresAt: baseDate.addingTimeInterval(86_400)
        )

        let fetcher = MockOTAFetcher(payload: v1)
        let ledger1 = try FeatureLedger(databaseURL: databaseURL)
        do {
            let manager1 = try await OTAManagerActor.openWithLedger(
                archiveURL: archiveURL,
                ledger: ledger1,
                homeDirectory: otaFixtureHome,
                publicKey: keyPair.publicKey,
                builtinPack: builtinPack,
                fetcher: fetcher,
                clock: { baseDate.addingTimeInterval(120) }
            )
            #expect(try await manager1.applyUpdate().packVersion == "1.0.0")
            #expect(try await ledger1.activeRulePack(source: .ota)?.version == "1.0.0")

            for badPayload in [badSignaturePayload, badRulesPayload, denylistPayload] {
                await fetcher.setPayload(badPayload)
                await #expect(throws: SpaceGuardError.self) {
                    try await manager1.applyUpdate()
                }
                let snap = await manager1.currentStatusSnapshot()
                #expect(!snap.isArchiveLocked)
                #expect(snap.activeVersion == "1.0.0")
                #expect(try await ledger1.activeRulePack(source: .ota)?.version == "1.0.0")
                #expect(try await ledger1.rulePackVersion(source: .ota, version: "2.0.0") == nil)
                #expect(try await ledger1.cleanupRules(source: .ota, version: "2.0.0").isEmpty)
            }
            try await ledger1.close()
        } catch {
            try? await ledger1.close()
            throw error
        }

        // 跨重启重开核验原 1.0.0 档案与 SQLite 账本完好未受坏包污染
        let ledger2 = try FeatureLedger(databaseURL: databaseURL)
        do {
            let manager2 = try await OTAManagerActor.openWithLedger(
                archiveURL: archiveURL,
                ledger: ledger2,
                homeDirectory: otaFixtureHome,
                publicKey: keyPair.publicKey,
                builtinPack: builtinPack,
                fetcher: fetcher,
                clock: { baseDate.addingTimeInterval(180) }
            )
            let snap2 = await manager2.currentStatusSnapshot()
            #expect(!snap2.isArchiveLocked)
            #expect(snap2.activeVersion == "1.0.0")
            #expect(try await ledger2.activeRulePack(source: .ota)?.version == "1.0.0")
            let v1Hit = await manager2.classify(makeObservation(otaFixtureHome + "/Library/Caches/RejectBaseV1/item"))
            #expect(v1Hit.matches.first?.rule.id == "ota.reject.v1")
            #expect(!v1Hit.defaultSelected)
            try await ledger2.close()
        } catch {
            try? await ledger2.close()
            throw error
        }
    }

    // MARK: - #298 回滚首次提交前协作取消保护确定性回归

    private enum RollbackTestAction: Sendable {
        case previous
        case target(String)
    }

    private struct RollbackFixture {
        let tempDir: URL
        let archiveURL: URL
        let databaseURL: URL
        let ledger: FeatureLedger
        let manager: OTAManagerActor
        let hookState: RollbackHookController

        func cleanup() async {
            try? await ledger.close()
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    private actor RollbackHookController {
        enum Mode: Sendable {
            case pass
            case suspendCooperative(BoundedOTAGate<Void>)
            case suspendNonCooperative(AsyncGate)
            case throwError(any Error & Sendable)
            case cancelThenThrow(any Error & Sendable)
        }

        private var verifyMode: Mode = .pass
        private var syncMode: Mode = .pass
        private(set) var verifyCalls = 0
        private(set) var syncCalls = 0

        func setVerifyMode(_ mode: Mode) {
            verifyMode = mode
        }

        func setSyncMode(_ mode: Mode) {
            syncMode = mode
        }

        func runVerifyHook() async throws {
            verifyCalls += 1
            try await execute(verifyMode)
        }

        func runSyncHook() async throws {
            syncCalls += 1
            try await execute(syncMode)
        }

        private func execute(_ mode: Mode) async throws {
            switch mode {
            case .pass:
                return
            case let .suspendCooperative(gate):
                gate.finish(.success(()))
                let release = BoundedOTAGate<Void>(label: "rollback.verify.release")
                try await release.wait(timeoutSeconds: 2.0)
            case let .suspendNonCooperative(gate):
                await gate.enterAndWait()
            case let .throwError(error):
                throw error
            case let .cancelThenThrow(error):
                withUnsafeCurrentTask { $0?.cancel() }
                throw error
            }
        }
    }

    private func makeRollbackFixture(
        versions: [String], clock: MutableClock? = nil, shortLived: String? = nil
    ) async throws -> RollbackFixture {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SpaceGuardOTARollbackCancel-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        let archiveURL = tempDir.appendingPathComponent("ota-archive.json")
        let databaseURL = tempDir.appendingPathComponent("ota-ledger.sqlite")
        let keyPair = Curve25519.Signing.PrivateKey()
        let baseDate = Date(timeIntervalSince1970: 1_785_700_000)
        let builtinPack = try makeBuiltinPack()

        let payloads = try versions.enumerated().map { index, version in
            try makeSignedPayload(
                privateKey: keyPair,
                packVersion: version,
                rulesEntries: [
                    makeRuleEntry(
                        id: "ota.rollback.cancel.\(version)",
                        packVersion: version,
                        path: "~/Library/Caches/RollbackCancel/\(version)",
                        defaultSelected: false
                    )
                ],
                publishedAt: baseDate.addingTimeInterval(Double(index) * 60),
                expiresAt: baseDate.addingTimeInterval(version == shortLived ? 301 : 86_400)
            )
        }
        guard let firstPayload = payloads.first else {
            throw SpaceGuardError.invalidRulePack(reason: "测试 fixture 至少需要一个 OTA 版本")
        }

        let fetcher = MockOTAFetcher(payload: firstPayload)
        let ledger = try FeatureLedger(databaseURL: databaseURL)
        let hookState = RollbackHookController()
        let manager = try await OTAManagerActor.openWithLedger(
            archiveURL: archiveURL,
            ledger: ledger,
            beforeLedgerSyncHook: { try await hookState.runSyncHook() },
            rollbackLedgerVerifyHook: { try await hookState.runVerifyHook() },
            homeDirectory: otaFixtureHome,
            publicKey: keyPair.publicKey,
            builtinPack: builtinPack,
            fetcher: fetcher,
            clock: { clock?.now() ?? baseDate.addingTimeInterval(300) }
        )
        for payload in payloads {
            await fetcher.setPayload(payload)
            _ = try await manager.applyUpdate()
        }
        return RollbackFixture(
            tempDir: tempDir,
            archiveURL: archiveURL,
            databaseURL: databaseURL,
            ledger: ledger,
            manager: manager,
            hookState: hookState
        )
    }

    private func assertRollbackUnchanged(
        _ fixture: RollbackFixture,
        expectedBytes: Data,
        expectedVersion: String,
        expectedStack: [String]
    ) async throws {
        let snap = await fixture.manager.currentStatusSnapshot()
        #expect(!snap.isArchiveLocked)
        #expect(snap.activeVersion == expectedVersion)
        #expect(snap.availableRollbackVersions == expectedStack)
        #expect(try Data(contentsOf: fixture.archiveURL) == expectedBytes)
        #expect(try await fixture.ledger.activeRulePack(source: .ota)?.version == expectedVersion)
    }

    private func invokeRollback(_ action: RollbackTestAction, on manager: OTAManagerActor) async throws -> String? {
        switch action {
        case .previous:
            return try await manager.rollbackToPrevious()
        case let .target(version):
            try await manager.rollback(to: version)
            return version
        }
    }

    @Test("查账期间目标到期：指定回滚保持原样，自动回滚跳过或回到基线", arguments: [0, 1, 2])
    func expiryDuringRollbackLedgerWait(_ scenario: Int) async throws {
        let clock = MutableClock(Date(timeIntervalSince1970: 1_785_700_300))
        let versions = scenario == 2 ? ["2.0.0", "3.0.0"] : ["1.0.0", "2.0.0", "3.0.0"]
        let fixture = try await makeRollbackFixture(versions: versions, clock: clock, shortLived: "2.0.0")
        do {
            let bytes = try Data(contentsOf: fixture.archiveURL)
            let gate = AsyncGate(label: "rollback.expiry")
            await fixture.hookState.setVerifyMode(.suspendNonCooperative(gate))
            let task = Task {
                try await invokeRollback(scenario == 0 ? .target("2.0.0") : .previous, on: fixture.manager)
            }
            try await gate.waitUntilEntered()
            clock.advance(by: 1)
            await fixture.hookState.setVerifyMode(.pass)
            gate.release()
            if scenario == 0 {
                do {
                    _ = try await task.value
                    Issue.record("不能报告到期的指定版本回滚成功")
                } catch SpaceGuardError.signatureVerificationFailed(let reason) {
                    #expect(reason.contains("过期"))
                }
                try await assertRollbackUnchanged(fixture, expectedBytes: bytes,
                                                  expectedVersion: "3.0.0", expectedStack: versions)
                #expect(await fixture.hookState.syncCalls == versions.count)
            } else {
                let expected: String? = scenario == 1 ? "1.0.0" : nil
                #expect(try await task.value == expected)
                #expect(await fixture.manager.activeOTAVersion() == expected)
                #expect(try await fixture.ledger.activeRulePack(source: .ota)?.version == expected)
                #expect(await fixture.hookState.syncCalls == versions.count + 1)
            }
        } catch {
            await fixture.cleanup()
            throw error
        }
        await fixture.cleanup()
    }

    @Test("签名恢复和更新在首次写入前再次取时，等于到期点时不得产生备份或新版本",
          arguments: [false, true])
    func expiryBeforeArchiveMutation(_ recovering: Bool) async throws {
        let (directory, archive, database) = try makeTempOfflineWorkspace()
        defer { try? FileManager.default.removeItem(at: directory) }
        let original = Data("合成待恢复档案".utf8)
        if recovering { try original.write(to: archive) }
        let key = Curve25519.Signing.PrivateKey()
        let base = Date(timeIntervalSince1970: 1_785_700_000)
        let payload = try makeSignedPayload(
            privateKey: key, packVersion: "1.0.0",
            rulesEntries: [makeRuleEntry(id: "ota.expiry", packVersion: "1.0.0",
                                         path: "~/Library/Caches/Expiry", defaultSelected: false)],
            publishedAt: base, expiresAt: base.addingTimeInterval(301)
        )
        let ledger = try FeatureLedger(databaseURL: database)
        do {
            let clock = MutableClock(base.addingTimeInterval(300))
            let manager = try await OTAManagerActor.openWithLedger(
                archiveURL: archive, ledger: ledger, homeDirectory: otaFixtureHome,
                publicKey: key.publicKey, builtinPack: makeBuiltinPack(), fetcher: MockOTAFetcher(payload: payload),
                clock: {
                    let observed = clock.now()
                    clock.advance(by: 1)
                    return observed
                }
            )
            let before = await manager.currentStatusSnapshot()
            #expect(before.isArchiveLocked == recovering)
            let files = try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
            do {
                if recovering {
                    _ = try await manager.recoverLockedArchive(with: payload, trustedMinimumPublishedAt: base.addingTimeInterval(-1))
                } else {
                    _ = try await manager.applyUpdate()
                }
                Issue.record("不得提交过期包")
            } catch SpaceGuardError.signatureVerificationFailed(let reason) {
                #expect(reason.contains("过期"))
            }
            #expect(clock.now() == base.addingTimeInterval(302))
            #expect(await manager.currentStatusSnapshot() == before)
            #expect(try await ledger.rulePackVersion(source: .ota, version: "1.0.0") == nil)
            #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted() == files)
            if recovering { #expect(try Data(contentsOf: archive) == original) }
            try await ledger.close()
        } catch {
            try? await ledger.close()
            throw error
        }
    }

    @Test("回滚直接预取消时不改版本、历史、档案或账本且可立即重试（#298）")
    func rollbackPreCancelledLeavesStateIntactAndAllowsRetry() async throws {
        // 1. 双版本：rollbackToPrevious() 与 rollback(to: "1.0.0")
        for action in [RollbackTestAction.previous, .target("1.0.0")] {
            let fixture = try await makeRollbackFixture(versions: ["1.0.0", "2.0.0"])
            do {
                let bytesBefore = try Data(contentsOf: fixture.archiveURL)
                let task = Task {
                    withUnsafeCurrentTask { $0?.cancel() }
                    _ = try await invokeRollback(action, on: fixture.manager)
                }
                do {
                    try await task.value
                    Issue.record("预取消回滚应当抛出 CancellationError")
                } catch is CancellationError {
                    // 预期
                }
                try await assertRollbackUnchanged(
                    fixture,
                    expectedBytes: bytesBefore,
                    expectedVersion: "2.0.0",
                    expectedStack: ["1.0.0", "2.0.0"]
                )
                #expect(await fixture.hookState.verifyCalls == 0)

                // 立即重试应成功切换至 1.0.0
                _ = try await invokeRollback(action, on: fixture.manager)
                let snapAfter = await fixture.manager.currentStatusSnapshot()
                #expect(!snapAfter.isArchiveLocked)
                #expect(snapAfter.activeVersion == "1.0.0")
                #expect(snapAfter.availableRollbackVersions == ["1.0.0"])
                #expect(try await fixture.ledger.activeRulePack(source: .ota)?.version == "1.0.0")
                await fixture.cleanup()
            } catch {
                await fixture.cleanup()
                throw error
            }
        }

        // 2. 单版本基线回退预取消
        let baselineFixture = try await makeRollbackFixture(versions: ["1.0.0"])
        do {
            let bytesBefore = try Data(contentsOf: baselineFixture.archiveURL)
            let task = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                return try await baselineFixture.manager.rollbackToPrevious()
            }
            do {
                _ = try await task.value
                Issue.record("基线回退预取消应当抛出 CancellationError")
            } catch is CancellationError {
                // 预期
            }
            try await assertRollbackUnchanged(
                baselineFixture,
                expectedBytes: bytesBefore,
                expectedVersion: "1.0.0",
                expectedStack: ["1.0.0"]
            )
            let retried = try await baselineFixture.manager.rollbackToPrevious()
            #expect(retried == nil)
            let snapAfter = await baselineFixture.manager.currentStatusSnapshot()
            #expect(!snapAfter.isArchiveLocked)
            #expect(snapAfter.activeVersion == nil)
            #expect(try await baselineFixture.ledger.activeRulePack(source: .ota) == nil)
            await baselineFixture.cleanup()
        } catch {
            await baselineFixture.cleanup()
            throw error
        }
    }

    @Test("回滚查账等待中协作与非协作取消均收敛为 CancellationError 且不误设分歧锁（#298）")
    func rollbackCancelledDuringLedgerVerificationDoesNotLockOrMutate() async throws {
        let actions: [RollbackTestAction] = [.previous, .target("1.0.0")]
        for action in actions {
            // 2a. 协作挂起取消
            let coopFixture = try await makeRollbackFixture(versions: ["1.0.0", "2.0.0"])
            do {
                let bytesBefore = try Data(contentsOf: coopFixture.archiveURL)
                let enteredGate = BoundedOTAGate<Void>(label: "rollback.coop.entered")
                await coopFixture.hookState.setVerifyMode(.suspendCooperative(enteredGate))

                let task = Task {
                    _ = try await invokeRollback(action, on: coopFixture.manager)
                }
                try await enteredGate.wait(timeoutSeconds: 2.0)
                task.cancel()
                do {
                    try await task.value
                    Issue.record("查账协作取消应当抛出 CancellationError")
                } catch is CancellationError {
                    // 预期
                }
                try await assertRollbackUnchanged(
                    coopFixture,
                    expectedBytes: bytesBefore,
                    expectedVersion: "2.0.0",
                    expectedStack: ["1.0.0", "2.0.0"]
                )
                await coopFixture.hookState.setVerifyMode(.pass)
                _ = try await invokeRollback(action, on: coopFixture.manager)
                #expect(await coopFixture.manager.currentStatusSnapshot().activeVersion == "1.0.0")
                await coopFixture.cleanup()
            } catch {
                await coopFixture.cleanup()
                throw error
            }

            // 2b. 查账抛出 SpaceGuardError.cancelled 同样收敛为 CancellationError 且不误锁
            let mappedFixture = try await makeRollbackFixture(versions: ["1.0.0", "2.0.0"])
            do {
                let bytesBefore = try Data(contentsOf: mappedFixture.archiveURL)
                await mappedFixture.hookState.setVerifyMode(.throwError(SpaceGuardError.cancelled))
                do {
                    _ = try await invokeRollback(action, on: mappedFixture.manager)
                    Issue.record("查账抛出 SpaceGuardError.cancelled 应当收敛为 CancellationError")
                } catch is CancellationError {
                    // 预期
                }
                try await assertRollbackUnchanged(
                    mappedFixture,
                    expectedBytes: bytesBefore,
                    expectedVersion: "2.0.0",
                    expectedStack: ["1.0.0", "2.0.0"]
                )
                await mappedFixture.hookState.setVerifyMode(.pass)
                _ = try await invokeRollback(action, on: mappedFixture.manager)
                #expect(await mappedFixture.manager.currentStatusSnapshot().activeVersion == "1.0.0")
                await mappedFixture.cleanup()
            } catch {
                await mappedFixture.cleanup()
                throw error
            }

            // 2c. 非协作等待正常返回后，提交前仍被 Task.checkCancellation() 拦截
            let nonCoopFixture = try await makeRollbackFixture(versions: ["1.0.0", "2.0.0"])
            do {
                let bytesBefore = try Data(contentsOf: nonCoopFixture.archiveURL)
                let gate = AsyncGate(label: "rollback.noncoop")
                await nonCoopFixture.hookState.setVerifyMode(.suspendNonCooperative(gate))

                let task = Task {
                    _ = try await invokeRollback(action, on: nonCoopFixture.manager)
                }
                try await gate.waitUntilEntered(timeoutSeconds: 2.0)
                task.cancel()
                gate.release()
                do {
                    try await task.value
                    Issue.record("非协作查账返回后若任务已取消应当抛出 CancellationError")
                } catch is CancellationError {
                    // 预期
                }
                try await assertRollbackUnchanged(
                    nonCoopFixture,
                    expectedBytes: bytesBefore,
                    expectedVersion: "2.0.0",
                    expectedStack: ["1.0.0", "2.0.0"]
                )
                await nonCoopFixture.hookState.setVerifyMode(.pass)
                _ = try await invokeRollback(action, on: nonCoopFixture.manager)
                #expect(await nonCoopFixture.manager.currentStatusSnapshot().activeVersion == "1.0.0")
                await nonCoopFixture.cleanup()
            } catch {
                await nonCoopFixture.cleanup()
                throw error
            }
        }
    }

    @Test("回滚首次落盘后取消不中断双写提交，同步失败仍按原语义锁定（#298）")
    func rollbackAfterDiskWritePreservesCommitAndDivergenceLockSemantics() async throws {
        // 3a. 首次落盘后取消：完成账本同步，双端一致停留在 1.0.0 且不锁定
        let commitFixture = try await makeRollbackFixture(versions: ["1.0.0", "2.0.0"])
        do {
            let syncGate = AsyncGate(label: "rollback.afterwrite.cancel")
            await commitFixture.hookState.setSyncMode(.suspendNonCooperative(syncGate))
            let task = Task {
                try await commitFixture.manager.rollbackToPrevious()
            }
            try await syncGate.waitUntilEntered(timeoutSeconds: 2.0)
            task.cancel()
            syncGate.release()
            let version = try await task.value
            #expect(version == "1.0.0")
            let snap = await commitFixture.manager.currentStatusSnapshot()
            #expect(!snap.isArchiveLocked)
            #expect(snap.activeVersion == "1.0.0")
            #expect(try await commitFixture.ledger.activeRulePack(source: .ota)?.version == "1.0.0")
            await commitFixture.cleanup()
        } catch {
            await commitFixture.cleanup()
            throw error
        }

        // 3b. 首次落盘后账本同步失败：保持抛出 storageError 并进入分歧锁
        let lockFixture = try await makeRollbackFixture(versions: ["1.0.0", "2.0.0"])
        await lockFixture.hookState.setSyncMode(
            .throwError(SpaceGuardError.storageError(reason: "模拟双写同步失败"))
        )
        await #expect(throws: SpaceGuardError.self) {
            try await lockFixture.manager.rollback(to: "1.0.0")
        }
        let lockSnap = await lockFixture.manager.currentStatusSnapshot()
        #expect(lockSnap.isArchiveLocked)
        #expect(lockSnap.activeVersion == nil)
        await lockFixture.cleanup()

        // 3c. 查账抛出真实账本一致性错误且此刻子任务 Task.isCancelled == true：保留原错误诊断并进入分歧锁，绝不被取消覆盖
        // 必须放在独立 Task 中执行，避免 cancelThenThrow 取消 Swift Testing 自身测试任务。
        let mismatchFixture = try await makeRollbackFixture(versions: ["1.0.0", "2.0.0"])
        await mismatchFixture.hookState.setVerifyMode(
            .cancelThenThrow(SpaceGuardError.storageError(reason: "模拟并发取消下真实账本校验失败"))
        )
        let mismatchTask = Task<Void, Error> {
            try await mismatchFixture.manager.rollback(to: "1.0.0")
        }
        do {
            try await mismatchTask.value
            Issue.record("查账并发取消时预期保留 SpaceGuardError.storageError")
        } catch let error as SpaceGuardError {
            guard case let .storageError(reason) = error else {
                Issue.record("预期抛出 SpaceGuardError.storageError，实际为: \(error)")
                await mismatchFixture.cleanup()
                return
            }
            #expect(reason.contains("模拟并发取消下真实账本校验失败"))
        } catch {
            Issue.record("预期抛出 SpaceGuardError.storageError，实际为: \(error)")
        }
        let mismatchSnap = await mismatchFixture.manager.currentStatusSnapshot()
        #expect(mismatchSnap.isArchiveLocked)
        #expect(mismatchSnap.activeVersion == nil)
        await mismatchFixture.cleanup()
    }

    private func executeRawSQL(_ sql: String, databaseURL: URL) throws {
        var db: OpaquePointer?
        guard sqlite3_open_v2(databaseURL.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK,
              let openedDB = db else {
            if let db { sqlite3_close(db) }
            throw SpaceGuardError.storageError(reason: "无法打开临时 SQLite 执行篡改测试")
        }
        defer { sqlite3_close(openedDB) }
        sqlite3_busy_timeout(openedDB, 3000)
        guard sqlite3_exec(openedDB, sql, nil, nil, nil) == SQLITE_OK else {
            throw SpaceGuardError.storageError(reason: "临时 SQLite 执行更新失败")
        }
    }
}

private final class ManagedAtomicFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    var value: Bool { lock.withLock { flag } }
    func mark() { lock.withLock { flag = true } }
}

private final class AsyncGate: Sendable {
    private let enteredGate: BoundedOTAGate<Void>
    private let releaseGate: BoundedOTAGate<Void>
    private let timeoutSeconds: Double

    init(label: String, timeoutSeconds: Double = 2.0) {
        self.enteredGate = BoundedOTAGate<Void>(label: "\(label).entered")
        self.releaseGate = BoundedOTAGate<Void>(label: "\(label).release")
        self.timeoutSeconds = timeoutSeconds
    }

    func enterAndWait() async {
        enteredGate.finish(.success(()))
        _ = try? await releaseGate.wait(timeoutSeconds: timeoutSeconds)
    }

    func waitUntilEntered(timeoutSeconds: Double? = nil) async throws {
        try await enteredGate.wait(timeoutSeconds: timeoutSeconds ?? self.timeoutSeconds)
    }

    func release() {
        releaseGate.finish(.success(()))
    }
}

/// 模拟忽略协作取消、在拉取期间同步取消当前任务并仍返回有效载荷的测试拉取器。
private actor CancelThenReturnPayloadOTAFetcher: OTAFetching {
    private let payload: OTAFetchPayload
    private var cancelCurrentTaskOnFetch: Bool
    private var failureError: (any Error & Sendable)?
    private(set) var fetchCount = 0
    private(set) var didCancelCurrentTask = false

    init(
        payload: OTAFetchPayload,
        cancelCurrentTaskOnFetch: Bool,
        failureError: (any Error & Sendable)? = nil
    ) {
        self.payload = payload
        self.cancelCurrentTaskOnFetch = cancelCurrentTaskOnFetch
        self.failureError = failureError
    }

    func setCancelCurrentTaskOnFetch(_ enabled: Bool) {
        cancelCurrentTaskOnFetch = enabled
    }

    func setFailureError(_ error: (any Error & Sendable)?) {
        failureError = error
    }

    func fetchLatest() async throws -> OTAFetchPayload {
        fetchCount += 1
        if cancelCurrentTaskOnFetch {
            let cancelled = withUnsafeCurrentTask { task -> Bool in
                guard let task else { return false }
                task.cancel()
                return true
            }
            if cancelled {
                didCancelCurrentTask = true
            }
        }
        if let failureError {
            throw failureError
        }
        return payload
    }
}

/// 离线签名与固定时钟；所有路径只是规则文本，不创建或读取实际缓存。
@Suite
struct AppCacheDiscoveryTests {
    private let app = "com.example.photos"
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    private func rule(_ id: String, leaf: String, version: String = "d1") -> [String: Any] {
        var entry = makeRuleEntry(id: "app-cache-discovery." + id, packVersion: version,
                                  path: "~/Library/Caches/" + leaf, scope: "exact")
        entry["owner"] = app
        return entry
    }

    @Test func onlySignedExactCacheLeavesSurviveLocalProtections() async throws {
        let (directory, archive) = try makeTempArchiveURL()
        defer { try? FileManager.default.removeItem(at: directory) }
        let key = Curve25519.Signing.PrivateKey()
        let now = MutableClock(start)
        var entries = [rule("z", leaf: app), rule("a", leaf: app), rule("render", leaf: app + ".RenderCache"),
                       rule("r0", leaf: app + ".Readonly"), rule("r4", leaf: app + ".Protected")]
        for (index, suffix) in ["2", ".", ".a.b", ".a/b", ".\u{0301}a", ".xx test", "._other"].enumerated() {
            entries.append(rule("invalid\(index)", leaf: app + suffix))
        }
        for (key, value) in [("owner", "com.example.Photos"), ("owner", nil),
                             ("id", "ordinary.cache"), ("id", "app-cache-discovery.")] {
            var entry = rule("entry\(entries.count)", leaf: app + ".test\(entries.count)")
            entry[key] = value
            entries.append(entry)
        }
        var nonCache = rule("data", leaf: app + ".Data")
        nonCache["category"] = "userData"
        nonCache["risk"] = "R3"
        nonCache["defaultSelected"] = false
        entries.append(nonCache)
        for (path, scope, type) in [("~/Library/Caches", "exact", "directory"),
                                    ("~/Library/Caches/" + app + ".Child", "children", "directory"),
                                    ("~/Library/Caches/" + app + ".File", "exact", "regularFile"),
                                    ("~/Library/Caches/" + app + ".Any", "exact", "any"),
                                    ("~/Library/Caches/com.example.Photos", "exact", "directory"),
                                    ("~/Library/Other/" + app, "exact", "directory")] {
            var entry = rule("selector\(entries.count)", leaf: app)
            entry["match"] = ["path": path, "scope": scope, "entryType": type]
            entries.append(entry)
        }
        let local = try RulePackParser.parse(makeRulesData(version: "l1", entries: [
            makeRuleEntry(id: "protect", packVersion: "l1", path: "~/Library/Caches/" + app + ".Protected",
                          scope: "exact", risk: "R4", defaultSelected: false),
            makeRuleEntry(id: "readonly", packVersion: "l1", path: "~/Library/Caches/" + app + ".Readonly",
                          scope: "exact", risk: "R0", defaultSelected: false)
        ]), source: .local)
        let expiry = start.addingTimeInterval(600)
        let payload = try makeSignedPayload(privateKey: key, packVersion: "d1", rulesEntries: entries,
                                            publishedAt: start, expiresAt: expiry)
        let parsed = try RulePackParser.parse(payload.rulesData, source: .ota)
        #expect(parsed.rules.count == entries.count)
        let bad = OTAFetchPayload(manifestData: payload.manifestData, rulesData: payload.rulesData,
                                  signatureData: Data(repeating: 0, count: 64))
        let fetcher = MockOTAFetcher(payload: bad)
        let manager = try OTAManagerActor(archiveURL: archive, homeDirectory: otaFixtureHome,
                                          publicKey: key.publicKey, builtinPack: makeBuiltinPack(),
                                          localPack: local, fetcher: fetcher, clock: { now.now() })
        await #expect(throws: SpaceGuardError.self) { try await manager.applyUpdate() }
        #expect(await manager.appCacheDiscoveryPlan(for: app).isEmpty)
        await fetcher.setPayload(payload)
        _ = try await manager.applyUpdate()
        let result = await manager.appCacheDiscoveryPlan(for: app)
        #expect(result.map(\.leafName) == [app, app + ".RenderCache"])
        #expect(result.map(\.ruleID) == ["app-cache-discovery.a", "app-cache-discovery.render"])
        #expect(result.allSatisfy {
            $0.status == .unverified && $0.expiresAt == expiry && $0.source == .ota && $0.packVersion == "d1"
        })
        #expect(await manager.appCacheDiscoveryPlan(for: "com.example.Photos").isEmpty)
        now.advance(by: 600)
        #expect(await manager.appCacheDiscoveryPlan(for: app).isEmpty)
        now.advance(by: -1)
        #expect(await manager.appCacheDiscoveryPlan(for: app).isEmpty)
    }

    @Test func stableCapAndNoHintsDuringTransitionOrAfterRollback() async throws {
        let (directory, archive) = try makeTempArchiveURL()
        defer { try? FileManager.default.removeItem(at: directory) }
        let key = Curve25519.Signing.PrivateKey()
        let base = start
        let leaves = (0..<24).map { app + ".x\($0)" }
        let first = try makeSignedPayload(privateKey: key, packVersion: "d1",
                                           rulesEntries: leaves.reversed().map { rule($0, leaf: $0) },
                                           publishedAt: base, expiresAt: base.addingTimeInterval(600))
        let fetcher = MockOTAFetcher(payload: first)
        let manager = try OTAManagerActor(archiveURL: archive, homeDirectory: otaFixtureHome,
                                          publicKey: key.publicKey, builtinPack: makeBuiltinPack(),
                                          fetcher: fetcher, clock: { base.addingTimeInterval(10) })
        _ = try await manager.applyUpdate()
        let initial = await manager.appCacheDiscoveryPlan(for: app)
        #expect(initial.map(\.leafName) == Array(leaves.sorted().prefix(16)))
        let second = try makeSignedPayload(privateKey: key, packVersion: "d2",
                                            rulesEntries: [rule("base", leaf: app, version: "d2")],
                                            publishedAt: base.addingTimeInterval(1), expiresAt: base.addingTimeInterval(600))
        await fetcher.setPayload(second)
        let gate = await fetcher.armNextFetchSuspension(label: "discovery.d2")
        defer { gate.release() }
        let update = Task { try await manager.applyUpdate() }
        try await gate.waitUntilEntered()
        #expect(await manager.appCacheDiscoveryPlan(for: app).isEmpty)
        gate.release()
        _ = try await update.value
        #expect(await manager.appCacheDiscoveryPlan(for: app).map(\.packVersion) == ["d2"])
        _ = try await manager.rollbackToPrevious()
        #expect(await manager.activeOTAVersion() == "d1")
        #expect(await manager.appCacheDiscoveryPlan(for: app).isEmpty)
    }
}
