import Darwin
import Foundation
import SpaceGuardCore
@testable import SpaceGuardUninstaller
import XCTest

final class SelectedAppCacheCandidateProbeTests: XCTestCase {
    private func withHome(_ run: (URL, SelectedAppCacheCandidateProbe) throws -> Void) throws {
        let pointer = try XCTUnwrap(realpath(FileManager.default.temporaryDirectory.path, nil))
        defer { free(pointer) }
        let home = URL(fileURLWithPath: String(cString: pointer), isDirectory: true)
            .appendingPathComponent("SG421-\(UUID())", isDirectory: true)
        let root = home.appendingPathComponent("Library/Caches", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        try run(root, .init(denylist: HardcodedDenylist(homeDirectory: home.path)))
    }

    private func app(_ bundle: String = "org.example.Editor") -> AppInstallationKey {
        .init(volumeID: 8, fileID: 3, bundleID: bundle)
    }

    func testDeniedReadIsNeitherMissingNorAConfirmedCache() throws {
        try withHome { root, probe in
            let folder = root.appendingPathComponent(app().bundleID, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            for target in [folder, root] {
                XCTAssertEqual(chmod(target.path, 0o000), 0)
                defer { _ = chmod(target.path, 0o700) }
                XCTAssertEqual(probe.observe(installation: app()), .readDenied)
            }
        }
    }

    func testOnlyExactEntryAndMissingUnderVerifiedParent() throws {
        try withHome { root, probe in
            let folder = root.appendingPathComponent(app().bundleID, isDirectory: true)
            XCTAssertEqual(probe.observe(installation: app()), .missing)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("cycle"), withDestinationURL: folder)
            XCTAssertEqual(probe.observe(installation: app()), .unverified(path: folder.path))
            let otherCase = probe.observe(installation: app("org.example.editor"))
            XCTAssertTrue(otherCase == .unavailable || otherCase == .missing)
            try FileManager.default.removeItem(at: root)
            XCTAssertEqual(probe.observe(installation: app()), .unavailable)
        }
    }

    func testSymlinkParentChildAndFileAreNeverCandidates() throws {
        try withHome { root, probe in
            let manager = FileManager.default
            let entry = root.appendingPathComponent(app().bundleID)
            try Data([1]).write(to: entry)
            XCTAssertEqual(probe.observe(installation: app()), .unavailable)
            try manager.removeItem(at: entry)
            try manager.createSymbolicLink(at: entry, withDestinationURL: root)
            XCTAssertEqual(probe.observe(installation: app()), .unavailable)
            try manager.removeItem(at: entry)
            let other = root.deletingLastPathComponent().appendingPathComponent("Other")
            try manager.moveItem(at: root, to: other)
            try manager.createSymbolicLink(at: root, withDestinationURL: other)
            XCTAssertEqual(probe.observe(installation: app()), .unavailable)
        }
    }

    func testInvalidAndProtectedIdentifiersNeverRevealPresence() throws {
        try withHome { _, probe in
            for value in ["", "../test", "x", "x..a", ".a", "x.", "x.空", "a.b ", "a.b/c", "a.\u{0}b",
                          "a." + String(repeating: "x", count: 254)] {
                XCTAssertEqual(probe.observe(installation: app(value)), .unavailable)
            }
            XCTAssertEqual(probe.observe(installation: .init(volumeID: 1, fileID: 0, bundleID: "ok.id")), .unavailable)
            XCTAssertEqual(probe.observe(installation: app("com.tencent.xinWeChat")), .protected)
        }
    }
}
