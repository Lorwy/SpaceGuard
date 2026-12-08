import Foundation
import SpaceGuardCore
import SpaceGuardRules
import Testing

private let home = "/Users/RulesFixture"
private let standard = home + "/Library/Caches"
private let candidate = standard + "/com.fixture.Compiler"
private let version = "fixture.1"

private func entry(
    id: String = "fixture.cache", path: String = "~/Library/Caches", scope: String = "children",
    type: String = "directory", category: String = "cache", risk: String = "R1",
    regeneration: Bool = true, selected: Bool = true
) -> [String: Any] {
    [
        "id": id, "schemaVersion": 1, "packVersion": version,
        "title_i18n": ["zh-Hans": "示例规则", "en": "Fixture rule"],
        "notes_i18n": ["zh-Hans": "只验证分类", "en": "For classification only"],
        "category": category, "risk": risk, "regenerable": regeneration, "defaultSelected": selected,
        "match": ["path": path, "scope": scope, "entryType": type]
    ]
}

private func dataFor(_ entries: [[String: Any]], schema: Any = 1) throws -> Data {
    try JSONSerialization.data(withJSONObject: ["schemaVersion": schema, "packVersion": version, "rules": entries])
}

private func pack(_ entries: [[String: Any]], source: RuleSource = .builtIn) throws -> DeclarativeRulePack {
    try RulePackParser.parse(dataFor(entries), source: source)
}

private func observation(
    _ path: String = candidate, verified: Bool = true, type: FileEntryType = .directory,
    permission: PermissionState = .accessible, coverage: RuleScanCoverage = .complete,
    residency: RuleResidency = .local, regeneration: RuleRegeneration = .confirmedRegenerable,
    ownership: RuleOwnership = .confirmedExclusive, minimum: RiskLevel? = nil
) -> RuleObservation {
    RuleObservation(
        path: path, verifiedPath: verified ? path : nil, fileType: type, permission: permission,
        coverage: coverage, residency: residency, regeneration: regeneration, ownership: ownership,
        minimumRisk: minimum
    )
}

@Suite
struct RuleEngineTests {
    @Test func checkedInCatalogUsesPublicParserAndDistinguishesCacheFromUserData() throws {
        let testFile = URL(fileURLWithPath: #filePath)
        let repo = testFile.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let file = repo.appendingPathComponent("Rules/built-in-rules.json")
        let factory = try RulePackParser.parse(Data(contentsOf: file), source: .builtIn)
        let engine = try RuleEngine(packs: [factory], homeDirectory: home)
        #expect(factory.schemaVersion == 1)
        #expect(factory.rules.count == 3)
        #expect(factory.rules.allSatisfy { !$0.defaultSelected && $0.packVersion == factory.packVersion })

        let cache = engine.classify(observation(candidate))
        #expect(cache.disposition == .candidate && cache.effectiveRisk == .r2 && !cache.defaultSelected)
        #expect(cache.matches.first?.rule.category == .cache)
        #expect(cache.matches.first?.rule.title["zh-Hans"] == "用户缓存目录（需确认）")

        let data = engine.classify(observation(home + "/Library/Application Support/com.fixture.Compiler/Caches"))
        #expect(data.disposition == .readOnly && data.effectiveRisk == .r0 && !data.defaultSelected)
        #expect(data.matches.first?.rule.category == .userData)

        let xcode = engine.classify(observation(home + "/Library/Developer/Xcode/DerivedData/Fixture"))
        #expect(xcode.matches.first?.rule.id == "dev.xcode.derived-data" && !xcode.defaultSelected)
        #expect(engine.classify(observation(home + "/Library/Developer/Xcode/Archives/Fixture")).disposition == .unmatched)
        #expect(engine.classify(observation(home + "/Documents/com.fixture.Compiler/Caches")).disposition == .unmatched)
    }

    @Test func malformedOrUnboundedRuleDocumentsAreRejectedEntirely() throws {
        var mismatched = entry(id: "fixture.mismatched")
        mismatched["packVersion"] = "fixture.2"
        var missingLanguage = entry(id: "fixture.language")
        missingLanguage["notes_i18n"] = ["en": "Only one language"]
        var unknownField = entry(id: "fixture.unknown")
        unknownField["unrecognized"] = "metadata"
        var incorrectFlag = entry(id: "fixture.flag")
        incorrectFlag["defaultSelected"] = 1
        let encodedFixture = #"{"schemaVersion":1,"packVersion":"fixture.1","rules":[]}"#
        let utf16 = try #require(encodedFixture.data(using: .utf16LittleEndian))
        let invalid = try [
            dataFor([entry(), mismatched]),
            dataFor([entry(), missingLanguage]),
            dataFor([entry(), unknownField]),
            dataFor([entry(), incorrectFlag]),
            dataFor([entry(), entry()]),
            dataFor([entry()], schema: true),
            dataFor([entry()], schema: 2),
            dataFor([entry(risk: "R2")]),
            dataFor([entry(regeneration: false)]),
            dataFor([entry(scope: "unknown")]),
            dataFor([entry(type: "unknown")]),
            dataFor([entry(path: "Library/Caches")]),
            Data(#"{"schemaVersion":1,"schemaVersion":1,"packVersion":"fixture.1","rules":[]}"#.utf8),
            utf16,
            Data(repeating: 32, count: 262_145)
        ]
        for document in invalid {
            #expect(throws: SpaceGuardError.self) { try RulePackParser.parse(document, source: .builtIn) }
        }
    }

    @Test func explicitPathComponentsDistanceAndTypeDoNotConflateNames() throws {
        let rules = try pack([entry()])
        let engine = try RuleEngine(packs: [rules], homeDirectory: home)
        #expect(engine.classify(observation()).defaultSelected)
        #expect(engine.classify(observation(standard)).disposition == .unmatched)
        #expect(engine.classify(observation(candidate + "/nested")).disposition == .unmatched)
        #expect(engine.classify(observation(home + "/Library/CachesBackup/com.fixture.Compiler")).disposition == .unmatched)
        #expect(engine.classify(observation(home + "/Projects/Caches/com.fixture.Compiler")).disposition == .unmatched)
        #expect(engine.classify(observation(candidate, type: .regularFile)).disposition == .unmatched)

        let local = try pack([entry(path: candidate + "/artifact", scope: "exact", type: "regularFile")], source: .local)
        let exact = try RuleEngine(packs: [local], homeDirectory: home)
        #expect(exact.classify(observation(candidate + "/artifact", type: .regularFile)).defaultSelected)
        #expect(exact.classify(observation(candidate + "/artifact-copy", type: .regularFile)).disposition == .unmatched)
        #expect(exact.classify(observation(candidate + "/Artifact", type: .regularFile)).disposition == .unmatched)
    }

    @Test func incompleteOrUnknownFactsNeverEnableDefaults() throws {
        let engine = try RuleEngine(packs: [pack([entry()])], homeDirectory: home)
        let good = engine.classify(observation())
        #expect(good.disposition == .candidate && good.effectiveRisk == .r1 && good.defaultSelected)
        let incomplete: [(RuleObservation, RuleDecisionReason)] = [
            (observation(coverage: .partial), .incompleteCoverage),
            (observation(coverage: .unknown), .incompleteCoverage),
            (observation(permission: .unknown), .permissionUnconfirmed),
            (observation(permission: .fullDiskAccessRequired), .permissionUnconfirmed),
            (observation(residency: .unknown), .residencyUnknown),
            (observation(verified: false), .pathUnconfirmed),
            (observation(regeneration: .unknown), .regenerationUnconfirmed),
            (observation(regeneration: .notRegenerable), .regenerationUnconfirmed),
            (observation(ownership: .unknown), .ownershipUnconfirmed)
        ]
        for (facts, reason) in incomplete {
            let result = engine.classify(facts)
            #expect(result.reasons.contains(reason))
            #expect(result.disposition == .needsEvidence && result.effectiveRisk == .r2 && !result.defaultSelected)
        }
        let scannerFactsOnly = RuleObservation(path: candidate, fileType: .directory)
        #expect(!engine.classify(scannerFactsOnly).defaultSelected)
    }

    @Test func systemAndConservativeProtectionCannotBeDowngraded() throws {
        let engine = try RuleEngine(packs: [pack([entry()])], homeDirectory: home)
        let system = engine.classify(observation("/System/Library"))
        #expect(system.disposition == .protected && system.effectiveRisk == .r4 && !system.defaultSelected)
        #expect(system.protection?.matchedRule == "/System")
        let facts: [(RuleObservation, RuleDecisionReason)] = [
            (observation(permission: .sipProtected), .protectedPermission),
            (observation(residency: .dataless), .cloudPlaceholder),
            (observation(ownership: .shared), .sharedOwnership),
            (observation(minimum: .r4), .protectedRisk)
        ]
        for (fact, reason) in facts {
            let result = engine.classify(fact)
            #expect(result.reasons == [reason] && result.effectiveRisk == .r4 && !result.defaultSelected)
        }
        #expect(engine.classify(observation(minimum: .r0)).disposition == .readOnly)
        #expect(engine.classify(observation(minimum: .r3)).effectiveRisk == .r3)
        #expect(!engine.classify(observation(minimum: .r3)).defaultSelected)

        let protectedScope = try pack([entry(path: "/System", risk: "R2", regeneration: false, selected: false)], source: .ota)
        #expect(throws: SpaceGuardError.self) { try RuleEngine(packs: [protectedScope], homeDirectory: home) }
        #expect(throws: SpaceGuardError.self) { try RuleEngine(packs: [], homeDirectory: "relative-home") }
    }

    @Test func sourceOrderIsDeterministicAndRiskNeverDropsAcrossPacks() throws {
        let local = try pack([entry(id: "local.choice")], source: .local)
        let ota = try pack([entry(id: "ota.caution", risk: "R2", selected: false)], source: .ota)
        let builtin = try pack([entry(id: "z.high-risk", risk: "R3", selected: false),
                                entry(id: "a.builtin", risk: "R2", selected: false)])
        let engine = try RuleEngine(packs: [builtin, local, ota], homeDirectory: home)
        let decision = engine.classify(observation())
        #expect(decision.matches.map(\.rule.id) == ["local.choice", "ota.caution", "a.builtin", "z.high-risk"])
        #expect(decision.effectiveRisk == .r3 && !decision.defaultSelected)
        #expect(decision.reasons.contains(.ruleDisagreement))
        #expect(throws: SpaceGuardError.self) { try RuleEngine(packs: [builtin, builtin], homeDirectory: home) }
    }

    @Test func explicitKeepRuleAndUserDataLocationDoNotBecomeCacheSelections() throws {
        let keeper = try pack([entry(id: "local.keep", category: "userData", risk: "R0", regeneration: false, selected: false)],
                              source: .local)
        let other = try pack([entry()])
        let keepEngine = try RuleEngine(packs: [other, keeper], homeDirectory: home)
        let kept = keepEngine.classify(observation())
        #expect(kept.disposition == .readOnly && kept.reasons == [.readOnlyRule] && !kept.defaultSelected)
        #expect(kept.effectiveRisk == .r0 && kept.effectiveRisk?.isDeletable == false)
        #expect(kept.highestEvidenceRisk == .r1)
        let severeButKept = keepEngine.classify(observation(minimum: .r3))
        #expect(severeButKept.effectiveRisk == .r0 && severeButKept.highestEvidenceRisk == .r3)

        let generic = try pack([entry(path: "~/Documents/Projects")], source: .local)
        let dataEngine = try RuleEngine(packs: [generic], homeDirectory: home)
        let result = dataEngine.classify(observation(home + "/Documents/Projects/Caches"))
        #expect(result.disposition == .needsEvidence && result.effectiveRisk == .r2 && !result.defaultSelected)
        #expect(result.reasons.contains(.outsideKnownCacheLocation))
    }

    @Test func OTARequestedDefaultIsSuppressedEvenWhenEveryObservationIsConfirmed() throws {
        let remote = try pack([entry()], source: .ota)
        #expect(remote.source == .ota && remote.rules.first?.defaultSelected == false)
        let engine = try RuleEngine(packs: [remote], homeDirectory: home)
        let result = engine.classify(observation())
        #expect(result.disposition == .candidate && result.effectiveRisk == .r1 && !result.defaultSelected)
        #expect(result.matches.first?.source == .ota)
    }
}
