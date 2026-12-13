import Darwin
import Foundation
@testable import SpaceGuardApp
import SpaceGuardCore
@testable import SpaceGuardScanner
import XCTest

@MainActor
final class VolumeBranchBaselineTests: XCTestCase {
    private func item(_ name: String, _ id: UInt64, _ bytes: Int64?) -> VolumeScanRow {
        .init(relativePath: name, identity: FileIdentity(volumeID: 1, fileID: id),
              kind: .file, allocatedBytes: bytes)
    }

    func testByteExactNamesAndOneSidedOccupancy() {
        let old = [item("written", 1, 7), item("\u{e9}", 2, 12), item("stable", 3, 7)]
        let new = [item("written", 1, 2), item("e\u{301}", 2, 12), item("stable", 3, 7)]
        do {
            let (changes, missing) = try VolumeBranchBaseline.compareRows(old, new)
            XCTAssertEqual(changes[Data("written".utf8)], .net(-5))
            XCTAssertEqual(changes[Data("e\u{301}".utf8)], .appeared(12))
            XCTAssertNil(changes[Data("\u{e9}".utf8)])
            XCTAssertEqual(missing.map { Data($0.relativePath.utf8) }, [Data("\u{e9}".utf8)])
            XCTAssertNil(changes[Data("stable".utf8)])
        } catch { XCTFail("unexpected comparison failure") }
    }

    func testIncompleteOrReplacedIsNotGrowth() {
        let old = [item("folder", 1, 10)]
        XCTAssertThrowsError(try VolumeBranchBaseline.compareRows(old, [item("folder", 2, 40)]))
        XCTAssertThrowsError(try VolumeBranchBaseline.compareRows(old, [item("folder", 1, nil)]))
        XCTAssertThrowsError(try VolumeBranchBaseline.compareRows([item("lost", 2, nil)], old))
    }

    private func waitForRead(_ session: VolumeBranchSession) async throws {
        for _ in 0..<500 where session.busy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(session.busy)
    }

    private func write(_ url: URL, count: Int) throws -> Int64 {
        try Data(repeating: 23, count: count).write(to: url, options: .withoutOverwriting)
        var info = stat()
        guard lstat(url.path, &info) == 0 else { throw SpaceGuardError.cancelled }
        return Int64(info.st_blocks) * 512
    }

    /// 仅显式指定本次创建的 APFS 临时卷时走正式入口，从不回退到用户主卷。
    func testOptInRealBranchOnDisposableMount() async throws {
        guard let name = ProcessInfo.processInfo.environment["SG_BRANCH_VOLUME_452"],
              UUID(uuidString: name)?.uuidString == name else { throw XCTSkip("Requires SG452 scratch volume") }
        let fm = FileManager.default
        let root = URL(fileURLWithPath: "/Volumes/SGBranch-" + name)
        let target = try VolumeScanTarget.select(root)
        let top = root.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: top, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: top) }
        let five = top.appendingPathComponent("b/c/d/e")
        let six = five.appendingPathComponent("six")
        let seven = six.appendingPathComponent("seven")
        try fm.createDirectory(at: seven, withIntermediateDirectories: true)
        let report = try VolumeScan.capture(target, depth: 5)
        let selected = try XCTUnwrap(report.rows.first { $0.relativePath == top.lastPathComponent + "/b/c/d/e" })
        let start = try VolumeDrill(target: target, row: selected, rows: report.rows)
        let preview = try start.read()
        let sixRow = try XCTUnwrap(preview.children.first { $0.relativePath == "six" })
        let deeper = try preview.entering(sixRow)
        let session = VolumeBranchSession()
        XCTAssertNil(session.since)
        XCTAssertNil(session.result)
        let prior = try write(seven.appendingPathComponent("before"), count: 11_000)
        let before = Date()
        session.sample(deeper)
        try await waitForRead(session)
        let since = try XCTUnwrap(session.since)
        XCTAssertGreaterThanOrEqual(since, before)
        XCTAssertNil(session.result)
        XCTAssertEqual(session.latest?.children.first?.allocatedBytes, prior)

        let direct = try write(six.appendingPathComponent("direct"), count: 44_321)
        let nested = try write(seven.appendingPathComponent("inside"), count: 89_101)
        session.sample(deeper)
        try await waitForRead(session)
        let result = try XCTUnwrap(session.result)
        XCTAssertEqual(result.changes[Data("seven".utf8)], .net(nested))
        XCTAssertEqual(result.changes[Data("direct".utf8)], .appeared(direct))
        XCTAssertEqual(result.net, direct + nested)
        XCTAssertGreaterThan(result.finished, since)
        print("APFS branch direct=\(direct) nested=\(nested) net=\(result.net)")

        session.sample(deeper)
        session.stop()
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertNil(session.result)
        XCTAssertNil(session.since)
        XCTAssertFalse(session.failed)

        session.sample(deeper)
        try await waitForRead(session)
        XCTAssertNotNil(session.since)
        XCTAssertEqual(chmod(seven.path, 0), 0)
        defer { _ = chmod(seven.path, 0o700) }
        session.sample(deeper)
        try await waitForRead(session)
        XCTAssertTrue(session.failed)
        XCTAssertNil(session.result)
        XCTAssertNil(session.since)
        XCTAssertEqual(chmod(seven.path, 0o700), 0)

        session.sample(deeper)
        try await waitForRead(session)
        XCTAssertNotNil(session.since)
        try fm.moveItem(at: six, to: five.appendingPathComponent("original"))
        try fm.createDirectory(at: six, withIntermediateDirectories: false)
        session.sample(deeper)
        try await waitForRead(session)
        XCTAssertTrue(session.failed)
        XCTAssertNil(session.result)
        XCTAssertNil(session.since)
        session.stop(leaving: true)
        XCTAssertNil(session.latest)
        XCTAssertNil(session.observedAt)
    }
}
