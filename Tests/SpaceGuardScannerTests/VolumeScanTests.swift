import Darwin
import Foundation
import SpaceGuardCore
@testable import SpaceGuardScanner
import XCTest

final class VolumeScanTests: XCTestCase {
    private func withTree(_ run: (URL, VolumeScanTarget) throws -> Void) throws {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true).appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let target = try DatalessPolicyGuard.withMaterializationDisabled {
            try VolumeScanTarget.withRoot(root.path, requireMount: false) { _, target in target }
        }
        try run(root, target)
    }

    private func make(_ root: URL, _ path: String, _ length: Int = 65_536) throws -> Int64 {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 137, count: length).write(to: url, options: .withoutOverwriting)
        var info = stat()
        XCTAssertEqual(lstat(url.path, &info), 0)
        return Int64(info.st_blocks) * 512
    }

    func testDepthRestrictsDetailNotAccountingAndDoesNotFollowLinks() throws {
        try withTree { root, target in
            let shallow = try make(root, "a/b/c/at4")
            let atDepth = try make(root, "a/b/c/d/at5")
            let below = try make(root, "a/b/c/d/e/at6", 2 * 1_024 * 1_024)
            try FileManager.default.createSymbolicLink(atPath: root.path + "/loop", withDestinationPath: root.path)
            let report = try VolumeScan.measure(target, depth: 5, requireMount: false)
            XCTAssertEqual(report.rows.first?.relativePath, "")
            XCTAssertEqual(report.rows.first?.allocatedBytes, shallow + atDepth + below)
            XCTAssertEqual(report.boundaries, [.link: 1])
            XCTAssertEqual(report.rows.first { $0.relativePath == "a/b/c/d/e" }?.allocatedBytes, below)
            XCTAssertEqual(report.rows.first { $0.relativePath == "a/b/c/d/at5" }?.allocatedBytes, atDepth)
            XCTAssertFalse(report.rows.contains { $0.relativePath.hasSuffix("at6") })
            let deeper = try VolumeScan.measure(target, depth: 6, requireMount: false)
            XCTAssertEqual(deeper.rows.first { $0.relativePath == "a/b/c/d/e/at6" }?.allocatedBytes, below)
        }
    }

    func testDeduplicatedAllocatedBlocksAndStableOwnerRegardlessOfEnumerationOrder() throws {
        try withTree { root, target in
            let bytes = try make(root, "b/data")
            try FileManager.default.createDirectory(at: root.appendingPathComponent("a"), withIntermediateDirectories: false)
            try FileManager.default.linkItem(atPath: root.path + "/b/data", toPath: root.path + "/a/data")
            for depth in [1, 2] {
                let report = try VolumeScan.measure(target, depth: depth, requireMount: false)
                XCTAssertEqual(report.rows.first { $0.relativePath == "a" }?.allocatedBytes, bytes)
                XCTAssertEqual(report.rows.first { $0.relativePath == "b" }?.allocatedBytes, 0)
                XCTAssertEqual(report.rows.first?.allocatedBytes, bytes)
            }
        }
    }

    func testOrdinaryDirectorySymlinksAndInvalidDepthCannotStartVolumeScan() throws {
        try withTree { root, target in
            XCTAssertThrowsError(try VolumeScanTarget.select(root))
            XCTAssertThrowsError(try VolumeScan.capture(target, depth: 5))
            for depth in [0, 9] {
                XCTAssertThrowsError(try VolumeScan.measure(target, depth: depth, requireMount: false))
            }
            let sym = root.appendingPathComponent("again")
            try FileManager.default.createSymbolicLink(at: sym, withDestinationURL: root)
            XCTAssertThrowsError(try VolumeScanTarget.withRoot(sym.path, requireMount: false) { _, _ in })
        }
    }

    func testIncompleteSummaryIsNotZeroAndBudgetPreservesObservedBytes() throws {
        try withTree { root, target in
            let bytes = try make(root, "a/b/c/private-file-name")
            let report = try VolumeScan.measure(target, depth: 5, requireMount: false, limit: 2)
            XCTAssertEqual(report.rows.count, 2)
            XCTAssertNil(report.rows.first?.allocatedBytes)
            XCTAssertNil(report.rows.last?.allocatedBytes)
            XCTAssertEqual(report.rows.first?.observedBytes, bytes)
            XCTAssertNotNil(report.boundaries[.budget])
        }
    }

    func testRealUnreadableSubtreeLeavesHealthySiblingComparable() throws {
        try withTree { root, target in
            let secret = root.path + "/private"
            _ = try make(root, "private/data")
            let bytes = try make(root, "public/data")
            XCTAssertEqual(chmod(secret, 0), 0)
            defer { _ = chmod(secret, 0o700) }
            let report = try VolumeScan.measure(target, depth: 5, requireMount: false)
            XCTAssertEqual(report.boundaries[.denied], 1)
            XCTAssertNil(report.rows.first?.allocatedBytes)
            XCTAssertEqual(report.rows.first?.observedBytes, bytes)
            XCTAssertEqual(report.rows.first { $0.relativePath == "public" }?.allocatedBytes, bytes)
            XCTAssertFalse(report.rows.contains { $0.relativePath == "private/data" })
        }
    }

    func testDeepTreeBeyondTraversalBudgetStaysUnknown() throws {
        try withTree { root, target in
            _ = try make(root, String(repeating: "d/", count: 64) + "file")
            let report = try VolumeScan.measure(target, depth: 6, requireMount: false)
            XCTAssertEqual(report.boundaries[.budget], 1)
            XCTAssertEqual(report.rows.count, 7)
            XCTAssertTrue(report.rows.allSatisfy { $0.allocatedBytes == nil })
        }
    }

    func testReplacedRootIsRejected() throws {
        try withTree { root, target in
            let moved = root.appendingPathExtension("moved")
            let fm = FileManager.default
            try fm.moveItem(at: root, to: moved)
            defer { try? fm.removeItem(at: moved) }
            try fm.createDirectory(at: root, withIntermediateDirectories: false)
            XCTAssertThrowsError(try VolumeScan.measure(target, depth: 5, requireMount: false)) { error in
                guard case .toctouMismatch = error as? SpaceGuardError else { return XCTFail("unexpected error") }
            }
        }
    }
}
