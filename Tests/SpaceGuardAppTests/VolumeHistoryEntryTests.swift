import AppKit
import SpaceGuardScanner
import SpaceGuardStorage
import SwiftUI
import XCTest
@testable import SpaceGuardApp

@MainActor
final class VolumeHistoryEntryTests: XCTestCase {
    func testOpeningPageAloneDoesNotCreateHistory() throws {
        let support = URL(fileURLWithPath: "/private/tmp").appendingPathComponent(UUID().uuidString)
        let monitor = VolumeGrowthSession(support: support)
        let page = VolumeGrowthView(session: monitor, english: true, changes: .constant(false))
        let host = NSHostingView(rootView: page)
        host.layoutSubtreeIfNeeded()
        XCTAssertNil(monitor.historyEntry)
        XCTAssertFalse(monitor.running)
        XCTAssertFalse(FileManager.default.fileExists(atPath: support.path))
    }

    private func waitForSample(_ session: VolumeGrowthSession, after date: Date) async throws {
        let deadline = ContinuousClock.now + .seconds(25)
        while ContinuousClock.now < deadline, session.failure == nil {
            if let current = session.summary?.latest, current > date { return }
            try await Task.sleep(for: .milliseconds(80))
        }
        XCTFail("守护未产生下一次采样")
        throw CancellationError()
    }

    /// 仅在显式指定一次性测试卷时开启正式守护。历史页不能触发额外写入或改变实时对比。
    func testEntryUsesActiveHistoryAndPreservesLivePair() async throws {
        guard let name = ProcessInfo.processInfo.environment["SG_HISTORY_VOLUME_451"],
              UUID(uuidString: name)?.uuidString == name else { throw XCTSkip("需要本次自建的历史卷") }
        let volume = URL(fileURLWithPath: "/Volumes/SGHistory-" + name)
        let target = try VolumeScanTarget.select(volume)
        let support = URL(fileURLWithPath: "/private/tmp").appendingPathComponent(UUID().uuidString)
        let branch = volume.appendingPathComponent(UUID().uuidString)
        for directory in [support, branch] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                     attributes: [.posixPermissions: 0o700])
        }
        defer { for directory in [branch, support] { try? FileManager.default.removeItem(at: directory) } }
        let session = VolumeGrowthSession(support: support)
        defer { session.stop() }
        session.choose(volume)
        XCTAssertNil(session.historyEntry)
        session.start()
        try await waitForSample(session, after: .distantPast)
        let entry = try XCTUnwrap(session.historyEntry)
        XCTAssertEqual(entry.target, target)
        XCTAssertEqual(entry.depth, 5)
        for index in 1...2 {
            let latest = try XCTUnwrap(session.summary?.latest)
            try Data(repeating: 91, count: 1_048_576 * index)
                .write(to: branch.appendingPathComponent("part-\(index)"), options: .withoutOverwriting)
            session.manual()
            try await waitForSample(session, after: latest)
        }
        let page = VolumeGrowthView(session: session, english: false, changes: .constant(true))
        let host = NSHostingView(rootView: page)
        host.frame = NSRect(x: 0, y: 0, width: 800, height: 220)
        host.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(host.fittingSize.height, 0)
        let picker = VolumeHistoricalComparison(history: entry.history, target: entry.target,
                                                depth: entry.depth, english: false)
        let scope = VolumeHistoryScope(picker.target, depth: picker.depth, revision: picker.exclusionRevision)
        let headers = try await scope.headers(picker.history)
        XCTAssertEqual(headers.count, 3)
        guard headers.count == 3 else { return }
        for (index, growth) in [(2, Int64(3_145_728)), (1, Int64(2_097_152))] {
            let result = try await scope.compare(picker.history, from: headers[index], to: headers[0])
            XCTAssertTrue(result.changes.contains {
                $0.entry.relativePath == branch.lastPathComponent && $0.evidence == .net(growth)
            })
        }
        XCTAssertEqual(session.historyEntry?.id, entry.id)
        XCTAssertTrue(session.historyEntry?.history === entry.history)
        let live = try XCTUnwrap(session.summary)
        XCTAssertEqual(live.baseline.timeIntervalSince(headers[1].end), 0, accuracy: 0.000_001)
        XCTAssertEqual(live.latest.timeIntervalSince(headers[0].end), 0, accuracy: 0.000_001)
        session.stop()
        session.depth = 6
        XCTAssertEqual(session.historyEntry?.depth, 5)
        let after = try await scope.headers(entry.history)
        XCTAssertEqual(after, headers)
        session.choose(volume)
        XCTAssertNil(session.historyEntry)
        try await session.closeHistory()
    }
}
