import AppKit
import Darwin
import SpaceGuardCore
import SpaceGuardRadar
import SpaceGuardScanner
import SpaceGuardStorage
import SwiftUI
import XCTest
@testable import SpaceGuardApp

@MainActor
final class SelectedDirectoryMonitorResumeTests: XCTestCase {
    private final class CounterBox: @unchecked Sendable {
        private let lock = NSLock()
        private var storage = 0

        func increment() {
            lock.withLock { storage += 1 }
        }

        var value: Int {
            lock.withLock { storage }
        }
    }

    private struct Fixture {
        let home: URL
        let root: URL
        let support: URL
        let dirA: URL
        let dirB: URL

        init() throws {
            let temp = try XCTUnwrap(realpath(FileManager.default.temporaryDirectory.path, nil))
            defer { free(temp) }
            home = URL(fileURLWithPath: String(cString: temp)).appendingPathComponent("monitor-resume-\(UUID())")
            root = home.appendingPathComponent("watch")
            support = home.appendingPathComponent("support")
            dirA = root.appendingPathComponent("A")
            dirB = root.appendingPathComponent("B")
            for url in [home, root, support, dirA, dirB] {
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
            }
        }

        func write(_ relativePath: String, mib: Int) throws -> Int64 {
            let target = root.appendingPathComponent(relativePath)
            try Data(repeating: 0x42, count: mib * 1_048_576).write(to: target)
            var info = stat()
            XCTAssertEqual(lstat(target.path, &info), 0)
            XCTAssertGreaterThan(info.st_blocks, 0)
            return Int64(info.st_blocks) * 512
        }

        func cleanup() {
            _ = chmod(root.path, 0o700)
            try? FileManager.default.removeItem(at: home)
        }
    }

    private enum ResumeTestTimeout: Error { case expired }

    private func waitFor(_ condition: () -> Bool) async throws {
        let timeout = ContinuousClock.now + .seconds(15)
        while !condition(), ContinuousClock.now < timeout {
            try await Task.sleep(for: .milliseconds(50))
        }
        guard condition() else { throw ResumeTestTimeout.expired }
    }

    private func saveValidRecord(in f: Fixture, mutate: (SelectedDirectoryMonitorResumeRecord) -> SelectedDirectoryMonitorResumeRecord) async throws {
        let monitor = SelectedDirectoryMonitor(support: f.support, gate: GrowthHistoryCommitGate())
        await monitor.select(f.root)
        monitor.setRememberOnNextLaunch(true)
        monitor.start()
        try await waitFor { monitor.phase == .watching }
        guard case let .loaded(record) = SelectedDirectoryMonitorResumeStore.load(in: f.support) else {
            monitor.stop()
            return XCTFail("前置条件失败：未能写入续跑配置")
        }
        monitor.stop()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let payload = try encoder.encode(mutate(record))
        let configURL = SelectedDirectoryMonitorResumeStore.fileURL(in: f.support)
        try payload.write(to: configURL, options: [.atomic])
        XCTAssertEqual(chmod(configURL.path, 0o600), 0)
    }

    private func assertResumeRejectedWithZeroTraversal(
        support: URL,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let counter = CounterBox()
        let monitor = SelectedDirectoryMonitor(
            support: support,
            gate: GrowthHistoryCommitGate(),
            prepare: { capture, scope in
                counter.increment()
                return await capture.prepare(expectedScope: scope)
            }
        )
        await monitor.resumeIfRemembered()
        XCTAssertEqual(monitor.phase, .resumeUnavailable, file: file, line: line)
        XCTAssertFalse(monitor.active, file: file, line: line)
        XCTAssertFalse(monitor.rememberOnNextLaunch, file: file, line: line)
        XCTAssertNil(monitor.latest, file: file, line: line)
        XCTAssertNil(monitor.interruptionGap, file: file, line: line)
        XCTAssertEqual(counter.value, 0, "续跑核验失败时必须零遍历", file: file, line: line)
    }

    func testThreeProcessResumeLifecycleSeparatesGapAndCurrentSession() async throws {
        _ = NSApplication.shared
        let f = try Fixture()
        defer { f.cleanup() }

        // 进程 1：显式勾选记住目录，但基线落盘前不得写配置；基线成功后退出且不调用 stop()。
        let firstID: Int64
        let originalPath: String
        do {
            let process1 = SelectedDirectoryMonitor(support: f.support, gate: GrowthHistoryCommitGate())
            await process1.select(f.root)
            XCTAssertFalse(process1.rememberOnNextLaunch)
            process1.setRememberOnNextLaunch(true)
            XCTAssertTrue(process1.rememberOnNextLaunch)
            XCTAssertEqual(SelectedDirectoryMonitorResumeStore.load(in: f.support), .absent)

            process1.start()
            try await waitFor { process1.phase == .watching }
            firstID = try XCTUnwrap(process1.latest?.scan.id)
            originalPath = try XCTUnwrap(process1.path)

            guard case let .loaded(saved) = SelectedDirectoryMonitorResumeStore.load(in: f.support) else {
                return XCTFail("首次完整基线落盘后应保存续跑配置")
            }
            XCTAssertEqual(saved.version, SelectedDirectoryMonitorResumeRecord.currentVersion)
            XCTAssertEqual(saved.baselineScanID, firstID)
            XCTAssertEqual(String(data: saved.rootPathUTF8, encoding: .utf8), originalPath)
            XCTAssertNotNil(SelectedDirectoryMonitorResumeStore.resolveBookmark(saved.bookmarkData))
        }

        // 退出期间的离线变更：向 A 写入 16 MiB，并将 B 移出测试树。
        let offlineA = try f.write("A/offline", mib: 16)
        try FileManager.default.moveItem(at: f.dirB, to: f.home.appendingPathComponent("moved-B"))

        // 进程 2：通过 App 级一次启动钩子恢复同一目录，核验断档与当期分离。
        let process2 = SelectedDirectoryMonitor(support: f.support, gate: GrowthHistoryCommitGate())
        let shell2 = AppShellState(directoryMonitor: process2, selectedDestination: .growth)
        await shell2.performLaunchResumeIfNeeded()
        // 再次调用应保持幂等，不重复触发恢复。
        await shell2.performLaunchResumeIfNeeded()
        try await waitFor { process2.phase == .watching }

        let gap = try XCTUnwrap(process2.interruptionGap)
        XCTAssertEqual(gap.prior.scan.id, firstID)
        let resumedBaselineID = gap.resumedBaseline.scan.id
        XCTAssertGreaterThan(resumedBaselineID, firstID)
        XCTAssertTrue(process2.rememberOnNextLaunch)
        XCTAssertNil(process2.comparison, "断档期间净差不得伪装成当期连续变化")

        guard case let .measured(gapRows, _, _) = process2.gapChanges?.growth else {
            return XCTFail("断档期间缺少可核实的净差排行")
        }
        XCTAssertEqual(gapRows.map { URL(fileURLWithPath: $0.path).lastPathComponent }, ["A"])
        XCTAssertEqual(gapRows.map(\.deltaBytes), [offlineA])

        guard case let .compared(presence) = process2.gapPresence else {
            return XCTFail("断档期间缺少目录存在性对比")
        }
        XCTAssertEqual(
            presence.disappeared(in: .path).map { URL(fileURLWithPath: $0.path).lastPathComponent },
            ["B"]
        )

        // 中英双语宿主渲染验证。
        for english in [false, true] {
            let host = NSHostingView(rootView: SelectedDirectoryMonitorView(monitor: process2, english: english))
            host.layoutSubtreeIfNeeded()
        }

        // 进程 2 运行期继续写入 4 MiB，仅计入当期，不污染断档结果。
        let liveA = try f.write("A/live", mib: 4)
        try await waitFor { process2.latest?.coverage.rootAllocatedBytes == offlineA + liveA }

        guard case let .comparison(_, liveBaseline, _) = process2.comparison,
              case let .measured(liveRows, _, _) = process2.changes?.growth else {
            return XCTFail("当期守护缺少可核实的增长排行")
        }
        XCTAssertEqual(liveBaseline.scan.id, resumedBaselineID)
        XCTAssertEqual(liveRows.map { URL(fileURLWithPath: $0.path).lastPathComponent }, ["A"])
        XCTAssertEqual(liveRows.map(\.deltaBytes), [liveA])
        XCTAssertEqual(process2.interruptionGap?.prior.scan.id, firstID)
        if case let .measured(unchangedGapRows, _, _) = process2.gapChanges?.growth {
            XCTAssertEqual(unchangedGapRows.map(\.deltaBytes), [offlineA])
        } else {
            XCTFail("运行期写入不应覆盖断档净差")
        }

        // 停止监控应立即撤销配置；进程 3 启动不会自动开启。
        process2.stop()
        XCTAssertFalse(process2.rememberOnNextLaunch)
        XCTAssertEqual(SelectedDirectoryMonitorResumeStore.load(in: f.support), .absent)

        let counter3 = CounterBox()
        let process3 = SelectedDirectoryMonitor(
            support: f.support,
            gate: GrowthHistoryCommitGate(),
            prepare: { capture, scope in
                counter3.increment()
                return await capture.prepare(expectedScope: scope)
            }
        )
        let shell3 = AppShellState(directoryMonitor: process3, selectedDestination: .growth)
        await shell3.performLaunchResumeIfNeeded()
        XCTAssertEqual(process3.phase, .idle)
        XCTAssertFalse(process3.active)
        XCTAssertEqual(counter3.value, 0)
    }

    func testDefaultUncheckedDoesNotRememberOnNextLaunch() async throws {
        let f = try Fixture()
        defer { f.cleanup() }

        do {
            let process1 = SelectedDirectoryMonitor(support: f.support, gate: GrowthHistoryCommitGate())
            await process1.select(f.root)
            XCTAssertFalse(process1.rememberOnNextLaunch)
            process1.start()
            try await waitFor { process1.phase == .watching }
            XCTAssertEqual(SelectedDirectoryMonitorResumeStore.load(in: f.support), .absent)
        }

        let counter = CounterBox()
        let process2 = SelectedDirectoryMonitor(
            support: f.support,
            gate: GrowthHistoryCommitGate(),
            prepare: { capture, scope in
                counter.increment()
                return await capture.prepare(expectedScope: scope)
            }
        )
        await process2.resumeIfRemembered()
        XCTAssertEqual(process2.phase, .idle)
        XCTAssertFalse(process2.active)
        XCTAssertEqual(counter.value, 0)
    }

    func testUncheckingOrLateCancelledSamplingCannotWriteConfigBack() async throws {
        let f = try Fixture()
        defer { f.cleanup() }

        // 场景 A：采样进行中停止，迟到任务不得将配置写回。
        let stoppedMonitor = SelectedDirectoryMonitor(
            support: f.support,
            gate: GrowthHistoryCommitGate(),
            prepare: { capture, scope in
                let value = await capture.prepare(expectedScope: scope)
                try? await Task.sleep(for: .milliseconds(800))
                return value
            }
        )
        await stoppedMonitor.select(f.root)
        stoppedMonitor.setRememberOnNextLaunch(true)
        stoppedMonitor.start()
        try await Task.sleep(for: .milliseconds(150))
        stoppedMonitor.stop()
        try await waitFor { stoppedMonitor.canSelect }
        XCTAssertEqual(stoppedMonitor.phase, .stopped)
        XCTAssertEqual(SelectedDirectoryMonitorResumeStore.load(in: f.support), .absent)

        // 场景 B：采样进行中仅取消记忆，监控可继续运行但不得写盘。
        let uncheckedMonitor = SelectedDirectoryMonitor(
            support: f.support,
            gate: GrowthHistoryCommitGate(),
            prepare: { capture, scope in
                let value = await capture.prepare(expectedScope: scope)
                try? await Task.sleep(for: .milliseconds(800))
                return value
            }
        )
        defer { uncheckedMonitor.stop() }
        await uncheckedMonitor.select(f.root)
        uncheckedMonitor.setRememberOnNextLaunch(true)
        uncheckedMonitor.start()
        try await Task.sleep(for: .milliseconds(150))
        uncheckedMonitor.setRememberOnNextLaunch(false)
        try await waitFor { uncheckedMonitor.phase == .watching }
        XCTAssertFalse(uncheckedMonitor.rememberOnNextLaunch)
        XCTAssertEqual(SelectedDirectoryMonitorResumeStore.load(in: f.support), .absent)
    }

    func testNegativeResumeConditionsRejectWithZeroTraversal() async throws {
        // 1. 损坏 JSON、超长配置、错误版本
        do {
            let f = try Fixture()
            defer { f.cleanup() }
            let configURL = SelectedDirectoryMonitorResumeStore.fileURL(in: f.support)
            let dir = configURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try Data("{invalid json".utf8).write(to: configURL)
            XCTAssertEqual(chmod(configURL.path, 0o600), 0)
            try await assertResumeRejectedWithZeroTraversal(support: f.support)

            let oversized = Data(repeating: 0x61, count: SelectedDirectoryMonitorResumeStore.maximumFileSize + 1)
            try oversized.write(to: configURL)
            XCTAssertEqual(chmod(configURL.path, 0o600), 0)
            try await assertResumeRejectedWithZeroTraversal(support: f.support)
        }

        // 2. 错误版本号、损坏书签、篡改路径、快照 ID 或时间不匹配
        do {
            let f = try Fixture()
            defer { f.cleanup() }
            try await saveValidRecord(in: f) { r in
                SelectedDirectoryMonitorResumeRecord(
                    version: 99, bookmarkData: r.bookmarkData, rootPathUTF8: r.rootPathUTF8,
                    volumeUUID: r.volumeUUID, deviceID: r.deviceID, rootFileID: r.rootFileID,
                    rootBirthTime: r.rootBirthTime, baselineScanID: r.baselineScanID,
                    baselineFinishedAtSince1970: r.baselineFinishedAtSince1970
                )
            }
            try await assertResumeRejectedWithZeroTraversal(support: f.support)

            try await saveValidRecord(in: f) { r in
                SelectedDirectoryMonitorResumeRecord(
                    version: r.version, bookmarkData: Data([1, 2, 3, 4]), rootPathUTF8: r.rootPathUTF8,
                    volumeUUID: r.volumeUUID, deviceID: r.deviceID, rootFileID: r.rootFileID,
                    rootBirthTime: r.rootBirthTime, baselineScanID: r.baselineScanID,
                    baselineFinishedAtSince1970: r.baselineFinishedAtSince1970
                )
            }
            try await assertResumeRejectedWithZeroTraversal(support: f.support)

            try await saveValidRecord(in: f) { r in
                SelectedDirectoryMonitorResumeRecord(
                    version: r.version, bookmarkData: r.bookmarkData, rootPathUTF8: Data("/tmp/other".utf8),
                    volumeUUID: r.volumeUUID, deviceID: r.deviceID, rootFileID: r.rootFileID,
                    rootBirthTime: r.rootBirthTime, baselineScanID: r.baselineScanID,
                    baselineFinishedAtSince1970: r.baselineFinishedAtSince1970
                )
            }
            try await assertResumeRejectedWithZeroTraversal(support: f.support)

            try await saveValidRecord(in: f) { r in
                SelectedDirectoryMonitorResumeRecord(
                    version: r.version, bookmarkData: r.bookmarkData, rootPathUTF8: r.rootPathUTF8,
                    volumeUUID: r.volumeUUID, deviceID: r.deviceID, rootFileID: r.rootFileID,
                    rootBirthTime: r.rootBirthTime, baselineScanID: r.baselineScanID + 999,
                    baselineFinishedAtSince1970: r.baselineFinishedAtSince1970
                )
            }
            try await assertResumeRejectedWithZeroTraversal(support: f.support)

            try await saveValidRecord(in: f) { r in
                SelectedDirectoryMonitorResumeRecord(
                    version: r.version, bookmarkData: r.bookmarkData, rootPathUTF8: r.rootPathUTF8,
                    volumeUUID: r.volumeUUID, deviceID: r.deviceID, rootFileID: r.rootFileID,
                    rootBirthTime: r.rootBirthTime, baselineScanID: r.baselineScanID,
                    baselineFinishedAtSince1970: r.baselineFinishedAtSince1970 + 12.0
                )
            }
            try await assertResumeRejectedWithZeroTraversal(support: f.support)
        }

        // 3. 根路径权限不足
        do {
            let f = try Fixture()
            defer { f.cleanup() }
            try await saveValidRecord(in: f) { $0 }
            XCTAssertEqual(chmod(f.root.path, 0), 0)
            defer { _ = chmod(f.root.path, 0o700) }
            try await assertResumeRejectedWithZeroTraversal(support: f.support)
        }

        // 4. 同名换根（移动原目录并新建同名目录）
        do {
            let f = try Fixture()
            defer { f.cleanup() }
            try await saveValidRecord(in: f) { $0 }
            try FileManager.default.moveItem(at: f.root, to: f.home.appendingPathComponent("renamed-root"))
            try FileManager.default.createDirectory(at: f.root, withIntermediateDirectories: false)
            try await assertResumeRejectedWithZeroTraversal(support: f.support)
        }

        // 5. 根目录被替换为符号链接
        do {
            let f = try Fixture()
            defer { f.cleanup() }
            try await saveValidRecord(in: f) { $0 }
            let moved = f.home.appendingPathComponent("symlink-target")
            try FileManager.default.moveItem(at: f.root, to: moved)
            try FileManager.default.createSymbolicLink(at: f.root, withDestinationURL: moved)
            try await assertResumeRejectedWithZeroTraversal(support: f.support)
        }
    }

    func testEventLossWhileWatchingMarksUnknownAndCapsRebuilds() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let monitor = SelectedDirectoryMonitor(support: f.support, gate: GrowthHistoryCommitGate())
        defer { monitor.stop() }
        await monitor.select(f.root)
        monitor.start()
        try await waitFor { monitor.phase == .watching }
        XCTAssertFalse(monitor.eventLossOccurred)

        // 有限次重建（第 1、2 次）
        monitor.receive(.historyLost(.nativeOverflow))
        XCTAssertTrue(monitor.eventLossOccurred)
        XCTAssertTrue(monitor.active)

        monitor.receive(.historyLost(.nativeOverflow))
        XCTAssertTrue(monitor.eventLossOccurred)
        XCTAssertTrue(monitor.active)

        // 超出上限（第 3 次）必须停止并标未知
        monitor.receive(.historyLost(.nativeOverflow))
        XCTAssertEqual(monitor.phase, .unknown)
        XCTAssertFalse(monitor.active)
    }
}
