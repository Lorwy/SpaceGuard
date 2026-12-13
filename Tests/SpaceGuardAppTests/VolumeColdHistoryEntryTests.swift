import Foundation
@testable import SpaceGuardApp
@testable import SpaceGuardScanner
@testable import SpaceGuardStorage
import XCTest

@MainActor
final class VolumeColdHistoryEntryTests: XCTestCase {
    func testNoVolumeAndInvalidVolumeDoNotOpenLibrary() async throws {
        let session = VolumeGrowthSession(support: nil)
        XCTAssertNil(session.savedHistoryRequest)
        let target = VolumeScanTarget(rootPath: "/private/tmp/" + UUID().uuidString,
                                      rootIdentity: .init(volumeID: 1, fileID: 2), volumeUUID: UUID())
        let request = VolumeColdHistory.Request(id: UUID(), target: target, existing: nil)
        do {
            _ = try await VolumeColdHistory.open(request) { throw CancellationError() }
            XCTFail("失效卷不得打开历史")
        } catch VolumeColdHistory.Failure.changed {}
    }

    /// 在一次性测试卷上实采，用测试专属私库替换默认位置，禁止碰触用户的真实库。
    func testRealCapturesWithoutNewScanOrWriter() async throws {
        guard let token = ProcessInfo.processInfo.environment["SG_COLD_VOLUME_457"],
              UUID(uuidString: token)?.uuidString == token else { throw XCTSkip("需要独立测试卷") }
        let root = URL(fileURLWithPath: "/Volumes/SGCold-" + token)
        let support = URL(fileURLWithPath: "/private/tmp").appendingPathComponent(UUID().uuidString)
        let file = root.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: false,
                                                 attributes: [.posixPermissions: 0o700])
        defer {
            try? FileManager.default.removeItem(at: file)
            try? FileManager.default.removeItem(at: support)
        }
        let session = VolumeGrowthSession(support: support)
        session.choose(root)
        let first = try XCTUnwrap(session.savedHistoryRequest)
        session.choose(root)
        let request = try XCTUnwrap(session.savedHistoryRequest)
        XCTAssertNotEqual(first.id, request.id)
        XCTAssertNil(request.existing)
        let writer = try DiskDepthHistory(applicationSupport: support)
        for depth in [5, 5, 6] {
            if FileManager.default.fileExists(atPath: file.path) {
                try await Task.sleep(for: .milliseconds(10_100))
            }
            let report = try VolumeScan.capture(request.target, depth: depth)
            _ = try await writer.append(VolumeSnapshotBridge.snapshot(report))
            if !FileManager.default.fileExists(atPath: file.path) {
                try Data(repeating: 64, count: 262_144).write(to: file, options: .withoutOverwriting)
            }
        }
        let borrowed = VolumeColdHistory.Request(id: UUID(), target: request.target, existing: writer)
        let live = try await VolumeColdHistory.open(borrowed) { throw CancellationError() }
        XCTAssertTrue(live.history === writer)
        await live.release()
        let records = try await writer.records()
        XCTAssertEqual(records.count, 3)
        try await writer.close()
        let cold = try await VolumeColdHistory.open(request) { try DiskDepthHistory(readOnlySupport: support) }
        XCTAssertTrue(cold.independent)
        XCTAssertEqual(cold.depths, [5, 6])
        let scope = VolumeHistoryScope(request.target, depth: 5)
        let headers = try await scope.headers(cold.history)
        XCTAssertEqual(headers.count, 2)
        let old = try XCTUnwrap(headers.last)
        let new = try XCTUnwrap(headers.first)
        let change = try await scope.compare(cold.history, from: old, to: new)
        XCTAssertTrue(change.changes.contains {
            $0.entry.relativePath == file.lastPathComponent && $0.evidence == .appeared(262_144)
        })
        XCTAssertFalse(session.running)
        XCTAssertNil(session.model.output)
        XCTAssertNil(session.historyEntry)
        XCTAssertNil(session.savedHistoryRequest?.existing)
        await cold.release()
        do { _ = try await cold.history.records(); XCTFail("应已关闭独立副本") } catch {}
    }
}
