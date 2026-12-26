import Darwin
import Foundation
import SpaceGuardCore
@testable import SpaceGuardScanner
import XCTest

final class VolumeDrillTests: XCTestCase {
    private let fm = FileManager.default

    /// 常规测试仅测自建目录；显式指定本次随机生成的独立 APFS 测试卷时走生产入口。
    private func fixture(_ body: (URL, VolumeScanTarget, [VolumeScanRow], VolumeDrill, Bool) throws -> Void) throws {
        let volume = ProcessInfo.processInfo.environment["SG_DRILL_FIXTURE_VOLUME"]
        let mounted = volume != nil
        let root: URL
        if let volume {
            guard let id = UUID(uuidString: volume), id.uuidString == volume else { return XCTFail("invalid id") }
            root = URL(fileURLWithPath: "/Volumes/SGDrill-" + volume, isDirectory: true)
        } else {
            root = URL(fileURLWithPath: "/private/tmp").appendingPathComponent(UUID().uuidString)
            try fm.createDirectory(at: root, withIntermediateDirectories: false)
        }
        defer { if !mounted { try? fm.removeItem(at: root) } }
        let target = try mounted ? VolumeScanTarget.select(root) :
            VolumeScanTarget.withRoot(root.path, requireMount: false) { _, selected in selected }
        let first = root.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: first, withIntermediateDirectories: false)
        defer { if mounted { try? fm.removeItem(at: first) } }
        let directory = first.appendingPathComponent("b/c/d/e")
        try fm.createDirectory(at: directory.appendingPathComponent("folder"), withIntermediateDirectories: true)
        try Data(repeating: 7, count: 38_001).write(to: directory.appendingPathComponent("six"))
        try Data(repeating: 8, count: 89_003).write(to: directory.appendingPathComponent("folder/seven"))
        try fm.createSymbolicLink(at: directory.appendingPathComponent("cycle"), withDestinationURL: root)
        let rows = try mounted ? VolumeScan.capture(target, depth: 5).rows :
            VolumeScan.measure(target, depth: 5, requireMount: false).rows
        let selected = try XCTUnwrap(rows.first { $0.relativePath == first.lastPathComponent + "/b/c/d/e" })
        let route = try VolumeDrill(target: target, row: selected, rows: rows)
        try body(directory, target, rows, route, mounted)
    }

    private func allocated(_ file: URL) throws -> Int64 {
        var info = stat()
        guard lstat(file.path, &info) == 0 else { throw SpaceGuardError.cancelled }
        return Int64(info.st_blocks) * 512
    }

    func testActualNextLayerAndBack() throws {
        try fixture { directory, _, rows, route, mounted in
            XCTAssertFalse(rows.contains { $0.relativePath.hasSuffix("/six") || $0.relativePath.hasSuffix("/seven") })
            let six = try allocated(directory.appendingPathComponent("six"))
            let seven = try allocated(directory.appendingPathComponent("folder/seven"))
            let page = try mounted ? route.read() : route.measure(requireMount: false)
            XCTAssertEqual(page.children.map(\.relativePath).sorted(), ["folder", "six"])
            XCTAssertEqual(page.boundaries, [.link: 1])
            XCTAssertTrue(page.complete)
            let file = try XCTUnwrap(page.children.first { $0.kind == .file })
            XCTAssertThrowsError(try page.entering(file))
            XCTAssertEqual(file.allocatedBytes, six)
            let child = try XCTUnwrap(page.children.first { $0.kind == .directory })
            XCTAssertEqual(child.allocatedBytes, seven)
            let next = try page.entering(child)
            let detail = try mounted ? next.read() : next.measure(requireMount: false)
            XCTAssertEqual(detail.children.map(\.relativePath), ["seven"])
            XCTAssertEqual(detail.children.first?.allocatedBytes, seven)
            XCTAssertEqual(next.returning(to: 5)?.names, route.names)
            XCTAssertNil(next.returning(to: 0))
            XCTAssertNil(next.returning(to: 7))
            if mounted { print("APFS drill six=\(six) seven=\(seven)") }
        }
    }

    func testAncestorReplacedWhileLeafPreserved() throws {
        try fixture { directory, _, _, route, mounted in
            let parent = directory.deletingLastPathComponent()
            let old = parent.deletingLastPathComponent().appendingPathComponent("old")
            try fm.moveItem(at: parent, to: old)
            try fm.createDirectory(at: parent, withIntermediateDirectories: false)
            try fm.moveItem(at: old.appendingPathComponent("e"), to: directory)
            XCTAssertThrowsError(try route.measure(requireMount: mounted))
        }
    }

    func testRejectChangedAfterWalkAndSymlink() throws {
        try fixture { directory, _, _, route, mounted in
            let old = directory.deletingLastPathComponent().appendingPathComponent("old")
            var walked = false
            XCTAssertThrowsError(try route.measure(requireMount: mounted) {
                walked = true
                try fm.moveItem(at: directory, to: old)
                try fm.createDirectory(at: directory, withIntermediateDirectories: false)
            })
            XCTAssertTrue(walked)
            try fm.removeItem(at: directory)
            try fm.createSymbolicLink(at: directory, withDestinationURL: old)
            XCTAssertThrowsError(try route.measure(requireMount: mounted))
        }
    }

    func testDeniedAndUnknownAreNotEmpty() throws {
        try fixture { directory, _, _, route, mounted in
            let folder = directory.appendingPathComponent("folder")
            XCTAssertEqual(chmod(folder.path, 0), 0)
            defer { _ = chmod(folder.path, 0o700) }
            let page = try route.measure(requireMount: mounted)
            XCTAssertFalse(page.complete)
            XCTAssertEqual(page.boundaries[.denied], 1)
            let denied = try XCTUnwrap(page.children.first { $0.relativePath == "folder" })
            XCTAssertNil(denied.allocatedBytes)
            XCTAssertThrowsError(try page.entering(denied).measure(requireMount: mounted))
        }
    }

    func testByteExactLineageRequired() throws {
        try fixture { directory, target, rows, route, mounted in
            let selected = try XCTUnwrap(rows.first { $0.relativePath == route.names.joined(separator: "/") })
            XCTAssertThrowsError(try VolumeDrill(target: target, row: selected, rows: [selected]))
            XCTAssertThrowsError(try VolumeDrill(target: target, row: selected, rows: rows + [selected]))
            let foreign = VolumeScanRow(relativePath: selected.relativePath,
                                        identity: FileIdentity(volumeID: target.rootIdentity.volumeID ^ 1, fileID: 1),
                                        kind: .directory, allocatedBytes: 0)
            XCTAssertThrowsError(try VolumeDrill(target: target, row: foreign, rows: rows))
            let renamed = directory.deletingLastPathComponent().appendingPathComponent("E")
            try fm.moveItem(at: directory, to: renamed)
            XCTAssertThrowsError(try route.measure(requireMount: mounted))
        }
    }
}
