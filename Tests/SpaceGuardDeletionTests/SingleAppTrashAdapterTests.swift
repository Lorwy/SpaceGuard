import Foundation
import SpaceGuardCore
@testable import SpaceGuardDeletion
import XCTest

/// 仅用一次性宿主与注入搬移闭包；自动测试不会调用系统废纸篓。
final class SingleAppTrashAdapterTests: XCTestCase {
    private struct Fixture {
        let root: URL
        let source: URL
        let destination: URL
        let parent: FileIdentity
        let item: OperationManifestItem
        let manifest: OperationManifest

        init() throws {
            let manager = FileManager.default
            let path = try XCTUnwrap(realpath(manager.temporaryDirectory.path, nil))
            defer { free(path) }
            root = URL(fileURLWithPath: String(cString: path)).appendingPathComponent(UUID().uuidString)
            source = root.appendingPathComponent("Sample.app")
            destination = root.appendingPathComponent("Moved.app")
            try manager.createDirectory(at: source, withIntermediateDirectories: true)
            let facts = try SingleAppTrashAdapter.inspect(source)
            parent = facts.parent
            item = .init(identity: facts.identity, canonicalPath: source.path, fileType: .directory,
                         logicalBytes: facts.bytes, modifiedAt: facts.modifiedAt, riskLevel: .r3)
            manifest = .init(operationType: .uninstall, items: [item])
        }

        func adapter(
            parentOverride: FileIdentity? = nil, time: Int = 60,
            verify: @escaping @Sendable () throws -> Void = {},
            move: @escaping @Sendable (URL) throws -> URL? = { _ in
                XCTFail("不应调用搬移闭包")
                return nil
            }
        ) throws -> SingleAppTrashAdapter {
            try .init(manifest: manifest, parent: parentOverride ?? parent,
                      deadline: .now.advanced(by: .seconds(time)), verifyBundle: verify, trash: move)
        }

        func execute(_ adapter: SingleAppTrashAdapter) throws -> String {
            try adapter.moveToTrash(verifiedItem: item, resolvedPath: source.path)
        }
    }

    func testSystemDenialReportedOnlyAtActualMoveBoundary() throws {
        let f = try Fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let reported = expectation(description: "只报告一次系统拒绝")
        reported.assertForOverFulfill = true
        let adapter = try SingleAppTrashAdapter(
            manifest: f.manifest, parent: f.parent, deadline: .now.advanced(by: .seconds(60)),
            onFailure: { failure in
                guard case .systemTrash(let error) = failure else { return XCTFail("不能归因为预检") }
                XCTAssertEqual(error.code, NSFileWriteNoPermissionError)
                XCTAssertTrue(error.userInfo.isEmpty)
                reported.fulfill()
            },
            verifyBundle: {},
            trash: { url in throw CocoaError(.fileWriteNoPermission, userInfo: [NSFilePathErrorKey: url.path]) }
        )
        XCTAssertThrowsError(try f.execute(adapter)) { error in
            guard case .storageError = error as? SpaceGuardError else { return XCTFail("对账仍必须未知") }
        }
        wait(for: [reported], timeout: 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.source.path))
    }

    func testSingleConfirmedAppHasToMatchBothEnds() throws {
        let f = try Fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let destination = f.destination
        let adapter = try f.adapter(move: { url in
            try FileManager.default.moveItem(at: url, to: destination)
            return destination
        })
        XCTAssertEqual(try f.execute(adapter), destination.path)
        XCTAssertThrowsError(try f.execute(adapter))
    }

    func testRejectsLegacyPathExpiredApprovalAndLastMinuteRevalidationFailure() throws {
        let f = try Fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let adapter = try f.adapter()
        XCTAssertThrowsError(try adapter.moveToTrash(at: f.source.path))
        XCTAssertThrowsError(try adapter.moveToTrash(verifiedItem: f.item, resolvedPath: f.destination.path))
        XCTAssertThrowsError(try f.execute(f.adapter(time: -1)))
        XCTAssertThrowsError(try f.execute(f.adapter(verify: { throw SpaceGuardError.cancelled })))
        let different = FileIdentity(volumeID: f.parent.volumeID, fileID: f.parent.fileID &+ 5)
        XCTAssertThrowsError(try f.execute(f.adapter(parentOverride: different)))
    }

    func testRejectsMissingDestinationWrongObjectOrOriginalStillPresent() throws {
        let f = try Fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        XCTAssertThrowsError(try f.execute(f.adapter(move: { _ in nil })))
        XCTAssertThrowsError(try f.execute(f.adapter(move: { url in url })))
        let destination = f.destination
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        XCTAssertThrowsError(try f.execute(f.adapter(move: { _ in destination })))
    }

    func testReplacedApplicationStopsBeforeMove() throws {
        let f = try Fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let adapter = try f.adapter()
        try FileManager.default.moveItem(at: f.source, to: f.destination)
        try FileManager.default.createDirectory(at: f.source, withIntermediateDirectories: false)
        XCTAssertThrowsError(try f.execute(adapter))
    }
}
