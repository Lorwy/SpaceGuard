import Darwin
import Foundation
import SpaceGuardCore
@testable import SpaceGuardUninstaller
import XCTest

final class ManualCacheEvidenceTests: XCTestCase {
    private let manager = FileManager.default

    private func inspect(_ run: (URL, () -> ManualCacheEvidence?) throws -> Void) throws {
        let home = URL(fileURLWithPath: "/private/tmp/SG-cache-\(UUID())", isDirectory: true)
        try manager.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: home) }
        let key = AppInstallationKey(volumeID: 1, fileID: 1, bundleID: "test.spaceguard.unit")
        let cache = home.appendingPathComponent("Library/Caches/" + key.bundleID, isDirectory: true)
        try manager.createDirectory(at: cache, withIntermediateDirectories: true)
        let probe = SelectedAppCacheCandidateProbe(denylist: HardcodedDenylist(homeDirectory: home.path))
        try run(cache) { probe.manualCandidate(installation: key).1 }
        XCTAssertEqual(probe.observe(installation: key), .unverified(path: cache.path))
    }

    func testOneTopLevelDirectoryBindsChildrenAndParent() throws {
        try inspect { cache, observe in
            let child = cache.appendingPathComponent("thumb_cache", isDirectory: true)
            try manager.createDirectory(at: child, withIntermediateDirectories: false)
            let file = child.appendingPathComponent("test.cache")
            try Data([1]).write(to: file)
            let proof = try XCTUnwrap(observe())
            XCTAssertEqual(proof.path, cache.path)
            XCTAssertEqual(observe(), proof)
            try Data([1, 2]).write(to: file)
            let current = try XCTUnwrap(observe())
            XCTAssertNotEqual(current, proof)
            let parent = cache.deletingLastPathComponent()
            let oldParent = parent.deletingLastPathComponent().appendingPathComponent("Old")
            try manager.moveItem(at: parent, to: oldParent)
            try manager.createDirectory(at: parent, withIntermediateDirectories: false)
            try manager.moveItem(at: oldParent.appendingPathComponent(cache.lastPathComponent), to: cache)
            let replacement = try XCTUnwrap(observe())
            XCTAssertEqual(current.identity, replacement.identity)
            XCTAssertNotEqual(current.parent, replacement.parent)
        }
    }

    func testAllocatedUsageMatchesActualFixtureBlocksWithoutUsingDirectoryLogicalSize() throws {
        try inspect { cache, observe in
            let child = cache.appendingPathComponent("thumb_cache", isDirectory: true)
            try manager.createDirectory(at: child, withIntermediateDirectories: false)
            let file = child.appendingPathComponent("data.cache")
            try Data(repeating: 23, count: 65_537).write(to: file)
            let proof = try XCTUnwrap(observe())
            let expected = [cache, child, file].reduce(Int64(0)) { total, url in
                var info = stat()
                XCTAssertEqual(lstat(url.path, &info), 0, "无法 stat 自建夹具")
                return total + Int64(info.st_blocks) * 512
            }
            XCTAssertGreaterThan(expected, proof.bytes)
            XCTAssertEqual(proof.allocatedBytes, expected)
        }
    }

    func testRejectsProtectedAndUnknownDescendantsWithoutLosingClue() throws {
        for name in [".ssh", "Message", "accounts.sqlite", "note.pdf", "shared", "data.plist", ".git"] {
            try inspect { cache, observe in
                let dir = cache.appendingPathComponent("cache", isDirectory: true)
                try manager.createDirectory(at: dir, withIntermediateDirectories: false)
                try Data([1]).write(to: dir.appendingPathComponent(name))
                XCTAssertNil(observe(), name)
            }
        }
    }

    func testLinksAndIncompleteDepthFailClosed() throws {
        try inspect { cache, observe in
            try manager.createSymbolicLink(at: cache.appendingPathComponent("tmp"), withDestinationURL: cache)
            XCTAssertNil(observe())
        }
        try inspect { cache, observe in
            let file = cache.appendingPathComponent("one.tmp")
            try Data([1]).write(to: file)
            try manager.linkItem(at: file, to: cache.appendingPathComponent("two.tmp"))
            XCTAssertNil(observe())
        }
        try inspect { cache, observe in
            let nested = (1...13).reduce(cache) { result, _ in result.appendingPathComponent("tmp") }
            try manager.createDirectory(at: nested, withIntermediateDirectories: true)
            XCTAssertNil(observe())
        }
    }
}
