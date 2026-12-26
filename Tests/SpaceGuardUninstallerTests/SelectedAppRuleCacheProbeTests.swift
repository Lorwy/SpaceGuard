import Foundation
import SpaceGuardCore
@testable import SpaceGuardUninstaller
import XCTest

final class SelectedAppRuleCacheProbeTests: XCTestCase {
    func testExplicitLeavesObserveOnlyRealTopLevelDirectoriesWithoutExpandingManualProof() throws {
        let fs = FileManager.default
        let home = URL(fileURLWithPath: "/private/tmp/SG-rule-cache-\(UUID())", isDirectory: true)
        let root = home.appendingPathComponent("Library/Caches", isDirectory: true)
        let id = "test.spaceguard.rules"
        let key = AppInstallationKey(volumeID: 1, fileID: 2, bundleID: id)
        let exact = root.appendingPathComponent(id, isDirectory: true)
        let render = root.appendingPathComponent(id + ".Render", isDirectory: true)
        let link = root.appendingPathComponent(id + ".Link")
        try fs.createDirectory(at: exact, withIntermediateDirectories: true)
        defer { try? fs.removeItem(at: home) }
        try fs.createDirectory(at: render, withIntermediateDirectories: false)
        try fs.createSymbolicLink(at: link, withDestinationURL: exact)
        let probe = SelectedAppCacheCandidateProbe(denylist: HardcodedDenylist(homeDirectory: home.path))

        XCTAssertEqual(probe.observeRuleCandidate(installation: key, leafName: id), .unverified(path: exact.path))
        XCTAssertEqual(probe.observeRuleCandidate(installation: key, leafName: id + ".Render"), .unverified(path: render.path))
        XCTAssertEqual(probe.observeRuleCandidate(installation: key, leafName: id + ".Absent"), .missing)
        XCTAssertEqual(probe.observeRuleCandidate(installation: key, leafName: id + ".Link"), .unavailable)
        for leaf in [id + "2", id + ".Render.Shared", "Test.spaceguard.rules.Render", id + ".Render/Child", "../Caches"] {
            XCTAssertEqual(probe.observeRuleCandidate(installation: key, leafName: leaf), .unavailable, leaf)
        }
        XCTAssertEqual(probe.manualCandidate(installation: key).1?.path, exact.path)
    }
}
