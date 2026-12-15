import CryptoKit
import Foundation
@testable import SpaceGuardApp
import SpaceGuardCore
import SpaceGuardRules
@testable import SpaceGuardUninstaller
import Testing

@Suite
struct SelectedAppRuleCacheVerifierTests {
    @Test func actualBundleAndCacheDirectoriesIntersectWithOfflineSignedRules() async throws {
        let fs = FileManager.default
        let home = URL(fileURLWithPath: "/private/tmp/SG-rule-host-\(UUID())", isDirectory: true)
        let app = home.appendingPathComponent("Verifier.app", isDirectory: true)
        let contents = app.appendingPathComponent("Contents", isDirectory: true)
        let root = home.appendingPathComponent("Library/Caches", isDirectory: true)
        let bundle = "test.spaceguard.verifier"
        try fs.createDirectory(at: contents, withIntermediateDirectories: true)
        defer { try? fs.removeItem(at: home) }
        let appInfo = ["CFBundleIdentifier": bundle, "CFBundleName": "Verifier", "CFBundleVersion": "1"]
        let plist = try PropertyListSerialization.data(fromPropertyList: appInfo, format: .xml, options: 0)
        try plist.write(to: contents.appendingPathComponent("Info.plist"))
        for suffix in ["Render", "WrongOwner"] {
            try fs.createDirectory(at: root.appendingPathComponent(bundle + "." + suffix),
                                   withIntermediateDirectories: true)
        }
        let own = try SelectedAppSpotlightReader().observe(app).installation
        let rules = try await makeRules(home: home, bundle: bundle)
        let probe = SelectedAppCacheCandidateProbe(denylist: HardcodedDenylist(homeDirectory: home.path))

        let result = await SelectedAppRuleCacheVerifier.read(selectedURL: app, expected: own, rules: rules, probe: probe)
        #expect(result.count == 1)
        let row = try #require(result.first)
        #expect(row.path == root.appendingPathComponent(bundle + ".Render").path)
        #expect(row.ruleID == "app-cache-discovery.a")
        #expect(row.source == .ota)
        #expect(row.packVersion == "fixture.1")
        #expect(probe.manualCandidate(installation: own).1 == nil)
        let stale = AppInstallationKey(volumeID: own.volumeID, fileID: own.fileID ^ 1, bundleID: bundle)
        let staleResult = await SelectedAppRuleCacheVerifier.read(
            selectedURL: app, expected: stale, rules: rules, probe: probe
        )
        #expect(staleResult.isEmpty)
    }

    private struct LocalFetcher: OTAFetching {
        let payload: OTAFetchPayload
        func fetchLatest() async throws -> OTAFetchPayload { payload }
    }

    private func makeRules(home: URL, bundle: String) async throws -> OTAManagerActor {
        let key = Curve25519.Signing.PrivateKey()
        let now = Date()
        let version = "fixture.1"
        let entries: [[String: Any]] = [("a", "Render"), ("z", "Render"),
                                         ("b", "Missing"), ("c", "WrongOwner")].map { id, suffix in
            [
                "id": "app-cache-discovery." + id, "schemaVersion": 1, "packVersion": version,
                "title_i18n": ["zh-Hans": "缓存测试", "en": "Cache fixture"],
                "notes_i18n": ["zh-Hans": "只读测试", "en": "Read-only test"],
                "category": "cache", "risk": "R1", "regenerable": true, "defaultSelected": false,
                "owner": suffix == "WrongOwner" ? "test.spaceguard.other" : bundle,
                "match": ["path": "~/Library/Caches/\(bundle).\(suffix)", "scope": "exact", "entryType": "directory"]
            ]
        }
        let data = try JSONSerialization.data(withJSONObject: [
            "schemaVersion": 1, "packVersion": version, "rules": entries
        ], options: [.sortedKeys])
        let manifest = OTAManifest(schemaVersion: 1, packVersion: version, publishedAt: now,
                                   expiresAt: now.addingTimeInterval(3600),
                                   rulesSHA256: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined())
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let encoded = try encoder.encode(manifest)
        let payload = OTAFetchPayload(manifestData: encoded, rulesData: data, signatureData: try key.signature(for: encoded))
        let builtin = try RulePackParser.parse(Data("""
            {"schemaVersion":1,"packVersion":"builtin.1","rules":[]}
            """.utf8), source: .builtIn)
        let actor = try OTAManagerActor(archiveURL: home.appendingPathComponent("archive.json"), homeDirectory: home.path,
                                        publicKey: key.publicKey, builtinPack: builtin, fetcher: LocalFetcher(payload: payload))
        _ = try await actor.applyUpdate()
        return actor
    }
}
