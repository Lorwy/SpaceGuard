import AppKit
import Darwin
import SpaceGuardRadar
import SpaceGuardScanner
import SpaceGuardStorage
import SwiftUI
import XCTest
@testable import SpaceGuardApp

@MainActor
final class SelectedDirectoryMonitorTests: XCTestCase {
    private struct Fixture {
        let home: URL
        let root: URL
        let support: URL
        init() throws {
            let temp = try XCTUnwrap(realpath(FileManager.default.temporaryDirectory.path, nil))
            defer { free(temp) }
            home = URL(fileURLWithPath: String(cString: temp)).appendingPathComponent("monitor-\(UUID())")
            root = home.appendingPathComponent("watch")
            support = home.appendingPathComponent("support")
            for url in [home, root, support, root.appendingPathComponent("A"), root.appendingPathComponent("B")] {
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
            }
        }

        func write(_ name: String, mib: Int) throws -> Int64 {
            let target = root.appendingPathComponent(name)
            try Data(repeating: 0x37, count: mib * 1_048_576).write(to: target)
            var info = stat()
            XCTAssertEqual(lstat(target.path, &info), 0)
            XCTAssertGreaterThan(info.st_blocks, 0)
            return Int64(info.st_blocks) * 512
        }

        func cleanup() { try? FileManager.default.removeItem(at: home) }
    }

    private func waitFor(_ condition: () -> Bool) async throws {
        let timeout = ContinuousClock.now + .seconds(12)
        while !condition(), ContinuousClock.now < timeout { try await Task.sleep(for: .milliseconds(50)) }
        guard condition() else { throw MonitorTimeout.expired }
    }

    private enum MonitorTimeout: Error { case expired }

    func testLiveFolderChangesSurviveClosingHostAndReopenAsHistory() async throws {
        _ = NSApplication.shared
        let f = try Fixture()
        defer { f.cleanup() }
        let monitor = SelectedDirectoryMonitor(support: f.support, gate: GrowthHistoryCommitGate())
        let shell = AppShellState(directoryMonitor: monitor, selectedDestination: .growth)
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 1080, height: 700),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: MainWindowView(shellState: shell))
        window.contentView?.layoutSubtreeIfNeeded()
        await monitor.select(f.root)
        XCTAssertTrue(monitor.canStart)
        monitor.start()
        defer { monitor.stop() }
        try await waitFor { monitor.phase == .watching }
        let firstID = try XCTUnwrap(monitor.latest?.scan.id)
        window.close()
        window.contentView = nil
        shell.navigate(to: .overview)
        XCTAssertTrue(shell.directoryMonitor.active)
        let a = try f.write("A/large", mib: 16)
        let b = try f.write("B/small", mib: 4)
        try await waitFor { monitor.latest?.coverage.rootAllocatedBytes == a + b }
        let secondID = try XCTUnwrap(monitor.latest?.scan.id)
        XCTAssertGreaterThan(secondID, firstID)
        let menu = NSHostingView(rootView: MenuBarSentinelView(shellState: shell))
        menu.layoutSubtreeIfNeeded()
        shell.directoryMonitor.reveal()
        shell.navigate(to: .growth)
        let reopened = NSHostingView(rootView: MainWindowView(shellState: shell))
        reopened.layoutSubtreeIfNeeded()
        guard case let .measured(rows, _, _) = shell.directoryMonitor.changes?.growth else {
            return XCTFail("没有可核实的增长排行")
        }
        XCTAssertEqual(rows.map { URL(fileURLWithPath: $0.path).lastPathComponent }, ["A", "B"])
        XCTAssertEqual(rows.map(\.deltaBytes), [a, b])
        print("monitor-live: \(firstID) → \(secondID), A=\(a), B=\(b)")
        monitor.stop()
        _ = try f.write("A/after-stop", mib: 1)
        try await Task.sleep(for: .seconds(3))
        let next = SelectedDirectoryMonitor(support: f.support)
        await next.select(f.root)
        XCTAssertEqual(next.phase, .selected)
        XCTAssertEqual(next.latest?.scan.id, secondID)
        XCTAssertEqual(next.changes?.growth, monitor.changes?.growth)
        XCTAssertFalse(next.active)
    }

    func testSmallLaterWriteDoesNotDisplaceEarlierGrowth() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let monitor = SelectedDirectoryMonitor(support: f.support)
        defer { monitor.stop() }
        await monitor.select(f.root)
        monitor.start()
        try await waitFor { monitor.phase == .watching }
        let initial = monitor.latest?.scan.id
        let a = try f.write("A/large", mib: 16)
        try await waitFor { monitor.latest?.coverage.rootAllocatedBytes == a }
        let b = try f.write("B/later", mib: 1)
        try await waitFor { monitor.latest?.coverage.rootAllocatedBytes == a + b }
        guard case let .measured(rows, _, _) = monitor.changes?.growth,
              case let .comparison(_, baseline, _) = monitor.comparison else { return XCTFail("缺失本轮基线") }
        XCTAssertEqual(baseline.scan.id, initial)
        XCTAssertEqual(rows.map { $0.deltaBytes }, [a, b])
        print("monitor-later: A=\(a), B=\(b)")
    }

    func testStorageAncestorAndCapacityStopWithoutWriting() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let monitor = SelectedDirectoryMonitor(support: f.support)
        defer { monitor.stop() }
        await monitor.select(f.root)
        let database = GrowthHistoryLocalStore.databaseURL(in: f.support)
        let folder = database.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        XCTAssertTrue(FileManager.default.createFile(atPath: database.path, contents: nil))
        let file = try FileHandle(forWritingTo: database)
        try file.truncate(atOffset: 120 * 1_048_576)
        try file.close()
        monitor.start()
        try await waitFor { monitor.phase != .sampling }
        XCTAssertEqual(monitor.phase, .storageFailure)
        XCTAssertFalse(monitor.active)
        await monitor.select(folder)
        XCTAssertEqual(monitor.phase, .unknown)
        await monitor.select(f.support)
        XCTAssertEqual(monitor.phase, .unknown)
    }

    func testEventLossAndLateSamplingCannotSaveOrRestoreUI() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let monitor = SelectedDirectoryMonitor(support: f.support, prepare: { capture, scope in
            let value = await capture.prepare(expectedScope: scope)
            try? await Task.sleep(for: .seconds(1))
            return value
        })
        await monitor.select(f.root)
        monitor.start()
        try await Task.sleep(for: .milliseconds(150))
        monitor.receive(.historyLost(.nativeOverflow))
        try await waitFor { monitor.canSelect }
        XCTAssertEqual(monitor.phase, .unknown)
        XCTAssertNil(monitor.latest)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: f.support.path).isEmpty)
        await monitor.select(f.root)
        monitor.start()
        try await Task.sleep(for: .milliseconds(150))
        monitor.stop()
        try await waitFor { monitor.canSelect }
        XCTAssertEqual(monitor.phase, .stopped)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: f.support.path).isEmpty)
    }

    func testRootReplacementAndHistoryDirectoryAreNotAdmitted() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let monitor = SelectedDirectoryMonitor(support: f.support)
        await monitor.select(f.home)
        XCTAssertEqual(monitor.phase, .unknown)
        await monitor.select(f.root)
        let original = try XCTUnwrap(SelectedDirectorySampler(selectedDirectoryURL: f.root).historyVolumeIdentity())
        try FileManager.default.moveItem(at: f.root, to: f.home.appendingPathComponent("renamed"))
        try FileManager.default.createDirectory(at: f.root, withIntermediateDirectories: false)
        monitor.start()
        XCTAssertEqual(monitor.phase, .unknown)
        let capture = try SelectedDirectoryHistoryCapture(selectedDirectoryURL: f.root)
        guard case .unavailable = await capture.prepare(expectedScope: original) else { return XCTFail("错误采集替换根") }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: f.support.path).isEmpty)
    }

    func testInaccessibleChildPreventsBaseline() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let monitor = SelectedDirectoryMonitor(support: f.support)
        defer { monitor.stop() }
        await monitor.select(f.root)
        let folder = f.root.appendingPathComponent("A").path
        XCTAssertEqual(chmod(folder, 0), 0)
        defer { _ = chmod(folder, 0o700) }
        monitor.start()
        try await waitFor { monitor.phase != .sampling }
        XCTAssertEqual(monitor.phase, .unknown)
        XCTAssertNil(monitor.latest)
    }

    func testSharedWriteGateAndNoChange() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let gate = GrowthHistoryCommitGate()
        let monitor = SelectedDirectoryMonitor(support: f.support, gate: gate)
        defer { monitor.stop() }
        await monitor.select(f.root)
        let lock = try XCTUnwrap(gate.acquire())
        monitor.start()
        XCTAssertFalse(monitor.active)
        gate.release(lock)
        monitor.start()
        try await waitFor { monitor.phase == .watching }
        let first = try XCTUnwrap(monitor.latest?.scan.id)
        for _ in 0..<30 { monitor.receive(.changes([.init(eventID: 1, path: f.root.path)])) }
        try await Task.sleep(for: .seconds(3))
        XCTAssertEqual(monitor.latest?.scan.id, first)
        monitor.receive(.changes([.init(eventID: 2, path: f.root.path + "-peer")]))
        XCTAssertEqual(monitor.phase, .unknown)
        XCTAssertNil(monitor.latest)
    }

    func testDebounceHasMaximumAndTrailingMinimum() {
        var schedule = MonitorSchedule()
        let start = ContinuousClock.now
        for i in 0...49 { schedule.note(at: start + .milliseconds(100 * i)) }
        XCTAssertEqual(schedule.deadline, start + .seconds(5))
        schedule.consume()
        XCTAssertNil(schedule.deadline)
        schedule.note(at: start + .seconds(6))
        schedule.finished(at: start + .seconds(9))
        XCTAssertEqual(schedule.deadline, start + .seconds(11))
    }
}
