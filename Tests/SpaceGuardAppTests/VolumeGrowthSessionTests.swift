import AppKit
import Darwin
import SpaceGuardScanner
import SpaceGuardStorage
import SwiftUI
import XCTest
@testable import SpaceGuardApp

@MainActor
final class VolumeGrowthSessionTests: XCTestCase {
    func testNewShellHasNoSubscriptionOrImplicitSelection() {
        let first = AppShellState()
        let second = AppShellState()
        XCTAssertFalse(first.volumeGrowth === second.volumeGrowth)
        XCTAssertFalse(first.volumeGrowth.running)
        XCTAssertNil(first.volumeGrowth.model.target)
        XCTAssertNil(second.volumeGrowth.summary)
        first.volumeGrowth.choose(URL(fileURLWithPath: "/private/tmp", isDirectory: true))
        XCTAssertEqual(first.volumeGrowth.model.failure, .invalidRoot)
        XCTAssertNil(second.volumeGrowth.model.failure)
    }

    private func wait(iterations: Int = 900, _ predicate: () -> Bool) async throws {
        for _ in 0..<iterations {
            if predicate() { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTFail("未等到预期的真实卷监控结果")
        throw CancellationError()
    }

    /// 只打开人工预建并显式指定的隔离测试卷，普通测试不监听任何设备。
    func testDisposableVolumeEventsPausingAndDurableDifference() async throws {
        guard let name = ProcessInfo.processInfo.environment["SG_DISPOSABLE_VOLUME_441"],
              name.hasPrefix("SG441-"), name.count > 6,
              name.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) ||
                  (97...122).contains($0) || $0 == 45 }) else {
            throw XCTSkip("需要显式设置本次自建的 SG441 测试卷名")
        }
        let fm = FileManager.default
        let root = URL(fileURLWithPath: "/Volumes/\(name)", isDirectory: true)
        let target = try VolumeScanTarget.select(root)
        let support = URL(fileURLWithPath: "/private/tmp", isDirectory: true).appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: support, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: support) }
        let directory = "Case-" + UUID().uuidString
        let work = root.appendingPathComponent(directory)
        try fm.createDirectory(at: work, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: work) }
        let privateFolder = work.appendingPathComponent("private", isDirectory: true)
        try fm.createDirectory(at: privateFolder, withIntermediateDirectories: false,
                               attributes: [.posixPermissions: 0o700])
        let pinned = try XCTUnwrap(VolumeRootSignals.PrivateRoot(privateFolder, target: target))
        func ignored(_ path: String) -> Bool { Data(path.utf8).withUnsafeBytes { pinned.excludes($0) } }
        XCTAssertTrue(ignored(privateFolder.path + "/depth.sqlite3-wal"))
        XCTAssertFalse(ignored(privateFolder.path + "-other/depth.sqlite3-wal"))
        try fm.moveItem(at: privateFolder, to: work.appendingPathComponent("old"))
        try fm.createDirectory(at: privateFolder, withIntermediateDirectories: false,
                               attributes: [.posixPermissions: 0o700])
        XCTAssertFalse(ignored(privateFolder.path + "/depth.sqlite3-wal"))
        let folder = work.appendingPathComponent("A/B/C/D", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let monitor = VolumeGrowthSession(support: support)
        defer { monitor.stop() }
        monitor.choose(root)
        XCTAssertEqual(monitor.model.target, target)
        monitor.start()
        try await wait { monitor.summary != nil || monitor.failure != nil }
        XCTAssertNil(monitor.failure)
        XCTAssertEqual(monitor.summary?.compared, false)
        let initial = try XCTUnwrap(monitor.summary?.baseline)
        let hidden = folder.appendingPathComponent("deep.bin")
        let visible = work.appendingPathComponent("new.bin")
        try Data(repeating: 123, count: 8_388_608).write(to: hidden, options: .withoutOverwriting)
        try Data(repeating: 17, count: 1_048_576).write(to: visible, options: .withoutOverwriting)
        try await wait { monitor.queued }
        let automatic = ProcessInfo.processInfo.environment["SG_WAIT_FOR_AUTO_441"] == "1"
        if !automatic { monitor.manual() }
        try await wait(iterations: automatic ? 13_000 : 900) {
            monitor.summary?.compared == true || monitor.failure != nil
        }
        let summary = try XCTUnwrap(monitor.summary)
        XCTAssertEqual(summary.baseline, initial)
        XCTAssertGreaterThan(summary.latest, initial)
        if automatic { XCTAssertGreaterThanOrEqual(summary.latest.timeIntervalSince(initial), 300) }
        let boundary = try XCTUnwrap(summary.changes.first { $0.path == directory + "/A/B/C/D" })
        XCTAssertEqual(boundary.bytes, 8_388_608)
        XCTAssertFalse(boundary.appeared)
        XCTAssertFalse(summary.changes.contains { $0.path.hasSuffix("deep.bin") })
        let file = try XCTUnwrap(summary.changes.first { $0.path == directory + "/new.bin" })
        XCTAssertTrue(file.appeared)
        XCTAssertEqual(file.bytes, 1_048_576)
        XCTAssertFalse(file.directory)
        let report = try XCTUnwrap(monitor.model.output?.report)
        let row = report.rows[boundary.index]
        XCTAssertEqual(row.relativePath, boundary.path)
        let drill = try VolumeDrill(target: target, row: row, rows: report.rows)
        let page = try await Task.detached { try drill.read() }.value
        XCTAssertTrue(page.children.contains { $0.relativePath == "deep.bin" && $0.allocatedBytes == 8_388_608 })
        let shell = AppShellState(volumeGrowth: monitor, selectedDestination: .growth)
        let host = NSHostingView(rootView: MainWindowView(shellState: shell))
        host.frame = NSRect(x: 0, y: 0, width: 840, height: 640)
        host.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(host.fittingSize.height, 0)
        shell.navigate(to: .overview)
        host.layoutSubtreeIfNeeded()
        XCTAssertTrue(monitor.running)
        monitor.pause()
        XCTAssertTrue(monitor.paused)
        XCTAssertTrue(monitor.interrupted)
        XCTAssertNil(monitor.summary)
        try Data(repeating: 7, count: 4_096).write(to: folder.appendingPathComponent("after"))
        try await Task.sleep(for: .seconds(1))
        XCTAssertFalse(monitor.queued)
        monitor.resume()
        monitor.sleep()
        monitor.wake()
        XCTAssertNil(monitor.summary)
        monitor.stop()
        XCTAssertFalse(monitor.running)
        try await monitor.closeHistory()
        let reopened = try DiskDepthHistory(applicationSupport: support)
        let records = try await reopened.records()
        XCTAssertEqual(records.count, 2)
        let newest = try XCTUnwrap(records.first)
        let oldest = try XCTUnwrap(records.last)
        let diff = try await reopened.difference(from: oldest.id, to: newest.id)
        XCTAssertTrue(diff.changes.contains { $0.entry.relativePath == file.path && $0.evidence == .appeared(file.bytes) })
        try await reopened.close()

        // 深度改变后重新打开同一库，不允许旧的第 5 层末次采样成为第 6 层的基线。
        let next = VolumeGrowthSession(support: support)
        defer { next.stop() }
        next.choose(root)
        next.depth = 6
        next.start()
        try await wait { next.summary != nil || next.failure != nil }
        XCTAssertNil(next.previous)
        XCTAssertEqual(next.summary?.compared, false)
        XCTAssertTrue(next.model.output?.report.rows.contains { $0.relativePath == boundary.path + "/deep.bin" } == true)
        next.stop()
        try await next.closeHistory()
    }
}
