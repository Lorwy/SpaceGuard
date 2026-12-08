import CryptoKit
import Foundation
import SpaceGuardCore
import SpaceGuardRules
import Testing

private let otaFixtureHome = "/Users/OTAFixture"

/// 测试用线程安全 Mock OTA 拉取器，不触碰任何真实网络。
private actor MockOTAFetcher: OTAFetching {
    private var nextPayload: OTAFetchPayload

    init(payload: OTAFetchPayload) {
        self.nextPayload = payload
    }

    func setPayload(_ payload: OTAFetchPayload) {
        self.nextPayload = payload
    }

    func fetchLatest() async throws -> OTAFetchPayload {
        nextPayload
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
    let signatureData: Data
    if useBase64Signature {
        signatureData = Data(rawSig.base64EncodedString().utf8)
    } else {
        signatureData = rawSig
    }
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

private func makeTempDatabaseURL() throws -> (directory: URL, databaseURL: URL) {
    let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("SpaceGuardOTATests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    return (tempDir, tempDir.appendingPathComponent("ledger.sqlite"))
}

@Suite
struct OTATests {
    @Test func validSignedOTAHotUpdateTakesEffectImmediatelyAndForcesDefaultSelectedFalse() async throws {
        let (tempDir, dbURL) = try makeTempDatabaseURL()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let keyPair = Curve25519.Signing.PrivateKey()
        let baseDate = Date(timeIntervalSince1970: 1_760_000_000)

        let builtinData = try makeRulesData(
            version: "builtin.1",
            entries: [makeRuleEntry(id: "builtin.cache", packVersion: "builtin.1", path: "~/Library/Caches/BuiltinApp")]
        )
        let builtinPack = try RulePackParser.parse(builtinData, source: .builtIn)

        // 即使 OTA JSON 中故意声明 defaultSelected = true，也必须被强制覆写为 false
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

        let manager = try await OTAManagerActor(
            databaseURL: dbURL,
            homeDirectory: otaFixtureHome,
            publicKey: keyPair.publicKey,
            builtinPack: builtinPack,
            fetcher: fetcher,
            clock: { baseDate.addingTimeInterval(60) }
        )

        // 更新前未命中 OTA 目标
        let before = await manager.classify(makeObservation(otaFixtureHome + "/Library/Caches/OTATarget/sub"))
        #expect(before.disposition == .unmatched)
        #expect(await manager.activeOTAVersion() == nil)

        // 执行热更：免重启立即生效，且 defaultSelected 强制为 false
        let appliedPack = try await manager.applyUpdate()
        #expect(appliedPack.packVersion == "v2026.12.09")
        #expect(appliedPack.rules.allSatisfy { !$0.defaultSelected })

        let after = await manager.classify(makeObservation(otaFixtureHome + "/Library/Caches/OTATarget/sub"))
        #expect(after.disposition == .candidate)
        #expect(after.effectiveRisk == .r1)
        #expect(!after.defaultSelected)
        #expect(after.matches.first?.source == .ota)
        #expect(await manager.activeOTAVersion() == "v2026.12.09")

        try await manager.close()
    }

    @Test func tamperedSignatureTamperedRulesMismatchedVersionAndExpiredManifestAreRejected() async throws {
        let (tempDir, dbURL) = try makeTempDatabaseURL()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let keyPair = Curve25519.Signing.PrivateKey()
        let baseDate = Date(timeIntervalSince1970: 1_760_000_000)

        let builtinData = try makeRulesData(
            version: "builtin.1",
            entries: [makeRuleEntry(id: "builtin.cache", packVersion: "builtin.1", path: "~/Library/Caches/BuiltinApp")]
        )
        let builtinPack = try RulePackParser.parse(builtinData, source: .builtIn)

        // 先成功安装 v1，用于验证后续非法更新不会污染已有有效配置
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

        let manager = try await OTAManagerActor(
            databaseURL: dbURL,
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

        // 2. 篡改 rules.json 字节（即使 manifest 签名有效，SHA-256 不匹配也必须拒绝）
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
            publishedAt: baseDate,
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
            publishedAt: baseDate,
            expiresAt: baseDate.addingTimeInterval(7200)
        )
        await fetcher.setPayload(mismatchedPayload)
        await #expect(throws: SpaceGuardError.self) {
            try await manager.applyUpdate()
        }

        // 4. 过期清单（expiresAt <= clock()）
        let expiredPayload = try makeSignedPayload(
            privateKey: keyPair,
            packVersion: "v3",
            rulesEntries: [
                makeRuleEntry(id: "ota.v3", packVersion: "v3", path: "~/Library/Caches/V3Target", defaultSelected: false)
            ],
            publishedAt: baseDate,
            expiresAt: baseDate.addingTimeInterval(50)
        )
        await fetcher.setPayload(expiredPayload)
        await #expect(throws: SpaceGuardError.self) {
            try await manager.applyUpdate()
        }

        // 验证原有效 v1 配置分毫未损
        #expect(await manager.activeOTAVersion() == "v1")
        let v1Result = await manager.classify(makeObservation(otaFixtureHome + "/Library/Caches/V1Target/item"))
        #expect(v1Result.disposition == .candidate)
        let v2Result = await manager.classify(makeObservation(otaFixtureHome + "/Library/Caches/V2Target/item"))
        #expect(v2Result.disposition == .unmatched)

        try await manager.close()
    }

    @Test func rulesTargetingDenylistOrUncertainPathsAreRejectedAsWholePack() async throws {
        let (tempDir, dbURL) = try makeTempDatabaseURL()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let keyPair = Curve25519.Signing.PrivateKey()
        let baseDate = Date(timeIntervalSince1970: 1_760_000_000)

        let builtinData = try makeRulesData(
            version: "builtin.1",
            entries: [makeRuleEntry(id: "builtin.cache", packVersion: "builtin.1", path: "~/Library/Caches/BuiltinApp")]
        )
        let builtinPack = try RulePackParser.parse(builtinData, source: .builtIn)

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

        let manager = try await OTAManagerActor(
            databaseURL: dbURL,
            homeDirectory: otaFixtureHome,
            publicKey: keyPair.publicKey,
            builtinPack: builtinPack,
            fetcher: fetcher,
            clock: { baseDate.addingTimeInterval(10) }
        )

        for (index, badPath) in dangerousPaths.enumerated() {
            let version = "v-bad-\(index)"
            // 故意混入一条合法规则 + 一条高危规则，验证整包拒收
            let payload = try makeSignedPayload(
                privateKey: keyPair,
                packVersion: version,
                rulesEntries: [
                    makeRuleEntry(id: "ota.good.\(index)", packVersion: version, path: "~/Library/Caches/ShouldNotActivate", defaultSelected: false),
                    makeRuleEntry(id: "ota.bad.\(index)", packVersion: version, path: badPath, defaultSelected: false)
                ],
                publishedAt: baseDate,
                expiresAt: baseDate.addingTimeInterval(3600)
            )
            await fetcher.setPayload(payload)
            await #expect(throws: SpaceGuardError.self) {
                try await manager.applyUpdate()
            }
            #expect(await manager.activeOTAVersion() == nil)
            let leaked = await manager.classify(makeObservation(otaFixtureHome + "/Library/Caches/ShouldNotActivate/item"))
            #expect(leaked.disposition == .unmatched)
        }

        try await manager.close()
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

        // 1. HardcodedDenylist (R4) 永远最高优先级
        let denylistHit = engine.classify(makeObservation(otaFixtureHome + "/.ssh/id_ed25519", fileType: .regularFile))
        #expect(denylistHit.disposition == .protected && denylistHit.effectiveRisk == .r4)

        // 2. local > ota > builtin（LayeredTarget 首选命中应为 local.shared，且 R0 只读）
        let localWin = engine.classify(makeObservation(otaFixtureHome + "/Library/Caches/LayeredTarget/file"))
        #expect(localWin.matches.map(\.source) == [.local, .ota, .builtIn])
        #expect(localWin.matches.first?.rule.id == "local.shared")
        #expect(localWin.disposition == .readOnly && localWin.effectiveRisk == .r0)

        // 3. ota > builtin（OTAOverridesBuiltin 首选命中应为 ota.overrides-builtin）
        let otaWin = engine.classify(makeObservation(otaFixtureHome + "/Library/Caches/OTAOverridesBuiltin/file"))
        #expect(otaWin.matches.map(\.source) == [.ota, .builtIn])
        #expect(otaWin.matches.first?.rule.id == "ota.overrides-builtin")
    }

    @Test func rollbackAfterV1ToV2UpdatePersistsAcrossRestartAndCanRevertToBaseline() async throws {
        let (tempDir, dbURL) = try makeTempDatabaseURL()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let keyPair = Curve25519.Signing.PrivateKey()
        let baseDate = Date(timeIntervalSince1970: 1_760_000_000)

        let builtinData = try makeRulesData(
            version: "builtin.1",
            entries: [makeRuleEntry(id: "builtin.cache", packVersion: "builtin.1", path: "~/Library/Caches/BuiltinOnly")]
        )
        let builtinPack = try RulePackParser.parse(builtinData, source: .builtIn)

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
        let firstManager = try await OTAManagerActor(
            databaseURL: dbURL,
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
        try await firstManager.close()

        // 第二阶段：模拟应用重启，新建 OTAManagerActor 从真实 SQLite 恢复并一键回滚到 v1
        let restartedManager = try await OTAManagerActor(
            databaseURL: dbURL,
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
        try await restartedManager.close()

        // 第三阶段：再次重启确认 v1 已持久化为活动版本，再回滚一次回到无 OTA 基线
        let thirdManager = try await OTAManagerActor(
            databaseURL: dbURL,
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

        try await thirdManager.close()
    }
}
