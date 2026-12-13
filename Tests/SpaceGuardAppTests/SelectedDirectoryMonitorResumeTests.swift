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

        // 有限次重建（第 1 次）：等待旧监听任务实际退出后，新订阅仍保持活跃并可接收真实写入。
        monitor.receive(.historyLost(.nativeOverflow))
        XCTAssertTrue(monitor.eventLossOccurred)
        XCTAssertTrue(monitor.active)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(monitor.active, "旧 FSEvents 订阅结束回调不得误停已安装的新订阅")

        let written = try f.write("A/after-rebuild", mib: 4)
        try await waitFor { monitor.latest?.coverage.rootAllocatedBytes == written }
        XCTAssertTrue(monitor.active)
        guard case let .measured(rows, _, _) = monitor.changes?.growth else {
            return XCTFail("新订阅重建后未产生可核实的增长排行")
        }
        XCTAssertEqual(rows.map { URL(fileURLWithPath: $0.path).lastPathComponent }, ["A"])
        XCTAssertEqual(rows.map(\.deltaBytes), [written])

        // 第 2 次重建仍允许，超出上限（第 3 次）必须停止并标未知。
        monitor.receive(.historyLost(.nativeOverflow))
        XCTAssertTrue(monitor.eventLossOccurred)
        XCTAssertTrue(monitor.active)
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertTrue(monitor.active)

        monitor.receive(.historyLost(.nativeOverflow))
        XCTAssertEqual(monitor.phase, .unknown)
        XCTAssertFalse(monitor.active)
    }

    func testRevocationFailureIsReportedAndDoesNotClaimCleared() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let monitor = SelectedDirectoryMonitor(support: f.support, gate: GrowthHistoryCommitGate())
        await monitor.select(f.root)
        monitor.setRememberOnNextLaunch(true)
        monitor.start()
        try await waitFor { monitor.phase == .watching }

        let storeDir = SelectedDirectoryMonitorResumeStore.fileURL(in: f.support).deletingLastPathComponent()
        XCTAssertEqual(chmod(storeDir.path, 0o500), 0)
        defer { _ = chmod(storeDir.path, 0o700) }

        // 取消记忆失败：必须报告失败且保持 rememberOnNextLaunch 为 true。
        monitor.setRememberOnNextLaunch(false)
        XCTAssertTrue(monitor.resumeRevocationFailed)
        XCTAssertTrue(monitor.rememberOnNextLaunch)

        // 停止失败：必须转入 .storageFailure，不得显示 .stopped 或已撤销。
        monitor.stop()
        XCTAssertEqual(monitor.phase, .storageFailure)
        XCTAssertTrue(monitor.resumeRevocationFailed)
        XCTAssertTrue(monitor.rememberOnNextLaunch)

        // 恢复权限后，磁盘旧配置仍完整存在；重开仍会按旧意图恢复。
        XCTAssertEqual(chmod(storeDir.path, 0o700), 0)
        guard case .loaded = SelectedDirectoryMonitorResumeStore.load(in: f.support) else {
            return XCTFail("撤销失败时旧续跑配置仍应保留在磁盘上")
        }
        // 通过界面提供的重试撤销入口成功后，应转为 .stopped 并彻底删除磁盘配置；重开保持空闲。
        monitor.retryRevokeResumeConfig()
        XCTAssertEqual(monitor.phase, .stopped)
        XCTAssertFalse(monitor.resumeRevocationFailed)
        XCTAssertFalse(monitor.rememberOnNextLaunch)
        XCTAssertEqual(SelectedDirectoryMonitorResumeStore.load(in: f.support), .absent)

        let counter = CounterBox()
        let reopened = SelectedDirectoryMonitor(
            support: f.support,
            gate: GrowthHistoryCommitGate(),
            prepare: { capture, scope in
                counter.increment()
                return await capture.prepare(expectedScope: scope)
            }
        )
        await reopened.resumeIfRemembered()
        XCTAssertEqual(reopened.phase, .idle)
        XCTAssertFalse(reopened.active)
        XCTAssertEqual(counter.value, 0)
    }

    func testFailureThenReselectingDifferentFolderPreventsOldResumeFromReviving() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let monitor = SelectedDirectoryMonitor(support: f.support, gate: GrowthHistoryCommitGate())
        // 1. 选择并记忆目录 A（f.dirA），完成基线落盘。
        await monitor.select(f.dirA)
        monitor.setRememberOnNextLaunch(true)
        monitor.start()
        try await waitFor { monitor.phase == .watching }
        guard case .loaded = SelectedDirectoryMonitorResumeStore.load(in: f.support) else {
            return XCTFail("前置条件失败：目录 A 应已保存续跑配置")
        }

        // 2. 触发超过重建上限导致会话失败进入 .unknown，旧配置不得静默残留。
        monitor.receive(.historyLost(.nativeOverflow))
        monitor.receive(.historyLost(.nativeOverflow))
        monitor.receive(.historyLost(.nativeOverflow))
        XCTAssertEqual(monitor.phase, .unknown)
        XCTAssertEqual(SelectedDirectoryMonitorResumeStore.load(in: f.support), .absent)

        // 3. 重选目录 B（f.dirB），默认不记忆并完成基线后退出。
        await monitor.select(f.dirB)
        XCTAssertFalse(monitor.rememberOnNextLaunch)
        monitor.start()
        try await waitFor { monitor.phase == .watching }

        // 4. 重开 App 时不得恢复旧目录 A，且零遍历。
        let counter = CounterBox()
        let reopened = SelectedDirectoryMonitor(
            support: f.support,
            gate: GrowthHistoryCommitGate(),
            prepare: { capture, scope in
                counter.increment()
                return await capture.prepare(expectedScope: scope)
            }
        )
        await reopened.resumeIfRemembered()
        XCTAssertEqual(reopened.phase, .idle)
        XCTAssertFalse(reopened.active)
        XCTAssertEqual(counter.value, 0)
    }

    func testColdStartUnreadableConfigRevokedWhenSelectingAnotherFolder() async throws {
        // 子场景 A：A 的续跑文件 chmod 0o000 暂不可读（目录仍 0o700）→ 冷启动进 .resumeUnavailable →
        // 选 B 成功并彻底撤销磁盘配置 → 重开不复活 A。
        do {
            let f = try Fixture()
            defer { f.cleanup() }
            let monitor1 = SelectedDirectoryMonitor(support: f.support, gate: GrowthHistoryCommitGate())
            await monitor1.select(f.dirA)
            monitor1.setRememberOnNextLaunch(true)
            monitor1.start()
            try await waitFor { monitor1.phase == .watching }

            let configURL = SelectedDirectoryMonitorResumeStore.fileURL(in: f.support)
            XCTAssertEqual(chmod(configURL.path, 0), 0)
            defer { _ = chmod(configURL.path, 0o600) }

            let counter = CounterBox()
            let monitor2 = SelectedDirectoryMonitor(
                support: f.support,
                gate: GrowthHistoryCommitGate(),
                prepare: { capture, scope in
                    counter.increment()
                    return await capture.prepare(expectedScope: scope)
                }
            )
            await monitor2.resumeIfRemembered()
            XCTAssertEqual(monitor2.phase, .resumeUnavailable)
            XCTAssertFalse(monitor2.rememberOnNextLaunch)
            XCTAssertEqual(counter.value, 0)

            await monitor2.select(f.dirB)
            XCTAssertEqual(monitor2.phase, .selected)
            XCTAssertFalse(monitor2.resumeRevocationFailed)
            XCTAssertEqual(SelectedDirectoryMonitorResumeStore.load(in: f.support), .absent)
            monitor2.start()
            try await waitFor { monitor2.phase == .watching }

            let reopenCounter = CounterBox()
            let monitor3 = SelectedDirectoryMonitor(
                support: f.support,
                gate: GrowthHistoryCommitGate(),
                prepare: { capture, scope in
                    reopenCounter.increment()
                    return await capture.prepare(expectedScope: scope)
                }
            )
            await monitor3.resumeIfRemembered()
            XCTAssertEqual(monitor3.phase, .idle)
            XCTAssertFalse(monitor3.active)
            XCTAssertEqual(reopenCounter.value, 0)
        }

        // 子场景 B：A 的续跑文件 chmod 0o000 且私有目录 chmod 0o500 暂不可撤销 →
        // 选 B 转 .storageFailure 并置 resumeRevocationFailed → 恢复权限后重试撤销成功 → 重开保持空闲。
        do {
            let f = try Fixture()
            defer { f.cleanup() }
            let monitor1 = SelectedDirectoryMonitor(support: f.support, gate: GrowthHistoryCommitGate())
            await monitor1.select(f.dirA)
            monitor1.setRememberOnNextLaunch(true)
            monitor1.start()
            try await waitFor { monitor1.phase == .watching }

            let configURL = SelectedDirectoryMonitorResumeStore.fileURL(in: f.support)
            let storeDir = configURL.deletingLastPathComponent()
            XCTAssertEqual(chmod(configURL.path, 0), 0)
            XCTAssertEqual(chmod(storeDir.path, 0o500), 0)
            defer {
                _ = chmod(storeDir.path, 0o700)
                _ = chmod(configURL.path, 0o600)
            }

            let counter = CounterBox()
            let monitor2 = SelectedDirectoryMonitor(
                support: f.support,
                gate: GrowthHistoryCommitGate(),
                prepare: { capture, scope in
                    counter.increment()
                    return await capture.prepare(expectedScope: scope)
                }
            )
            await monitor2.resumeIfRemembered()
            XCTAssertEqual(monitor2.phase, .resumeUnavailable)
            XCTAssertEqual(counter.value, 0)

            await monitor2.select(f.dirB)
            XCTAssertEqual(monitor2.phase, .storageFailure)
            XCTAssertTrue(monitor2.resumeRevocationFailed)

            XCTAssertEqual(chmod(storeDir.path, 0o700), 0)
            XCTAssertEqual(chmod(configURL.path, 0o600), 0)
            monitor2.retryRevokeResumeConfig()
            XCTAssertEqual(monitor2.phase, .stopped)
            XCTAssertFalse(monitor2.resumeRevocationFailed)
            XCTAssertEqual(SelectedDirectoryMonitorResumeStore.load(in: f.support), .absent)

            await monitor2.select(f.dirB)
            XCTAssertEqual(monitor2.phase, .selected)

            let reopenCounter = CounterBox()
            let monitor3 = SelectedDirectoryMonitor(
                support: f.support,
                gate: GrowthHistoryCommitGate(),
                prepare: { capture, scope in
                    reopenCounter.increment()
                    return await capture.prepare(expectedScope: scope)
                }
            )
            await monitor3.resumeIfRemembered()
            XCTAssertEqual(monitor3.phase, .idle)
            XCTAssertFalse(monitor3.active)
            XCTAssertEqual(reopenCounter.value, 0)
        }
    }

    private struct SubprocessReport: Codable {
        let pid: Int32
        let phase: String
        let baselineScanID: Int64?
        let resumedBaselineScanID: Int64?
        let gapDeltaBytes: Int64?
        let liveDeltaBytes: Int64?
        let disappearedNames: [String]?
        let prepareCount: Int?
    }

    private func pumpMainRunLoop(_ seconds: TimeInterval = 0.05) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    private func mountLaunchScene(_ shell: AppShellState) -> NSWindow {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: .init(x: -4000, y: -4000, width: 1080, height: 700),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: SpaceGuardLaunchSceneView(shellState: shell))
        window.contentView?.layoutSubtreeIfNeeded()
        window.orderBack(nil)
        pumpMainRunLoop(0.05)
        return window
    }

    private func waitForWithRunLoop(_ condition: () -> Bool) async throws {
        let timeout = ContinuousClock.now + .seconds(15)
        while !condition(), ContinuousClock.now < timeout {
            pumpMainRunLoop(0.05)
            try await Task.sleep(for: .milliseconds(50))
        }
        guard condition() else { throw ResumeTestTimeout.expired }
    }

    private func runSubprocessStage(
        phase: String,
        support: URL,
        root: URL,
        reportURL: URL
    ) throws -> SubprocessReport {
        let bundlePath = Bundle(for: Self.self).bundlePath
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        process.arguments = [
            "xctest",
            "-XCTest",
            "SpaceGuardAppTests.SelectedDirectoryMonitorResumeTests/testSubprocessResumeStageDriver",
            bundlePath
        ]
        var env = ProcessInfo.processInfo.environment
        env["SPACEGUARD_RESUME_SUBPROCESS_PHASE"] = phase
        env["SPACEGUARD_RESUME_SUBPROCESS_SUPPORT"] = support.path
        env["SPACEGUARD_RESUME_SUBPROCESS_ROOT"] = root.path
        env["SPACEGUARD_RESUME_SUBPROCESS_REPORT"] = reportURL.path
        process.environment = env
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        process.waitUntilExit()
        let output = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        guard process.terminationStatus == 0 else {
            throw NSError(
                domain: "SelectedDirectoryMonitorResumeTests",
                code: Int(process.terminationStatus),
                userInfo: [NSLocalizedDescriptionKey: "Subprocess \(phase) failed (\(process.terminationStatus)): \(output)"]
            )
        }
        let data = try Data(contentsOf: reportURL)
        return try JSONDecoder().decode(SubprocessReport.self, from: data)
    }

    /// 供真实三进程测试通过 `xcrun xctest -XCTest` 独立调用；直接单测运行时自动跳过。
    func testSubprocessResumeStageDriver() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let stage = env["SPACEGUARD_RESUME_SUBPROCESS_PHASE"],
              let supportPath = env["SPACEGUARD_RESUME_SUBPROCESS_SUPPORT"],
              let rootPath = env["SPACEGUARD_RESUME_SUBPROCESS_ROOT"],
              let reportPath = env["SPACEGUARD_RESUME_SUBPROCESS_REPORT"] else {
            return
        }
        let support = URL(fileURLWithPath: supportPath)
        let root = URL(fileURLWithPath: rootPath)
        let reportURL = URL(fileURLWithPath: reportPath)
        let pid = ProcessInfo.processInfo.processIdentifier

        switch stage {
        case "process1":
            let monitor = SelectedDirectoryMonitor(support: support, gate: GrowthHistoryCommitGate())
            let shell = AppShellState(directoryMonitor: monitor, selectedDestination: .growth)
            let window = mountLaunchScene(shell)
            defer { window.close(); window.contentView = nil }
            await monitor.select(root)
            monitor.setRememberOnNextLaunch(true)
            monitor.start()
            try await waitForWithRunLoop { monitor.phase == .watching }
            let scanID = try XCTUnwrap(monitor.latest?.scan.id)
            let report = SubprocessReport(
                pid: pid, phase: stage, baselineScanID: scanID,
                resumedBaselineScanID: nil, gapDeltaBytes: nil, liveDeltaBytes: nil,
                disappearedNames: nil, prepareCount: nil
            )
            try JSONEncoder().encode(report).write(to: reportURL, options: [.atomic])

        case "process2":
            let monitor = SelectedDirectoryMonitor(support: support, gate: GrowthHistoryCommitGate())
            let shell = AppShellState(directoryMonitor: monitor, selectedDestination: .growth)
            // 通过真实 App 启动视图 `.task` 接线自动触发恢复，不手工调用 performLaunchResumeIfNeeded。
            let window = mountLaunchScene(shell)
            defer { window.close(); window.contentView = nil }
            try await waitForWithRunLoop { monitor.phase == .watching }
            let gap = try XCTUnwrap(monitor.interruptionGap)
            guard case let .measured(gapRows, _, _) = monitor.gapChanges?.growth,
                  let offlineDelta = gapRows.first?.deltaBytes else {
                return XCTFail("进程 2 断档净差缺失")
            }
            guard case let .compared(presence) = monitor.gapPresence else {
                return XCTFail("进程 2 缺少断档存在性对比")
            }
            let disappearedNames = presence.disappeared(in: .path).map { URL(fileURLWithPath: $0.path).lastPathComponent }
            XCTAssertNil(monitor.comparison)
            let liveTarget = root.appendingPathComponent("A/live-subprocess")
            try Data(repeating: 0x55, count: 4 * 1_048_576).write(to: liveTarget)
            var liveInfo = stat()
            XCTAssertEqual(lstat(liveTarget.path, &liveInfo), 0)
            let liveBytes = Int64(liveInfo.st_blocks) * 512
            try await waitForWithRunLoop {
                guard case let .measured(rows, _, _) = monitor.changes?.growth else { return false }
                return rows.first?.deltaBytes == liveBytes
            }
            if case let .measured(unchangedGapRows, _, _) = monitor.gapChanges?.growth {
                XCTAssertEqual(unchangedGapRows.first?.deltaBytes, offlineDelta)
            } else {
                XCTFail("运行期写入不应覆盖断档净差")
            }
            monitor.stop()
            XCTAssertEqual(monitor.phase, .stopped)
            let report = SubprocessReport(
                pid: pid, phase: stage, baselineScanID: gap.prior.scan.id,
                resumedBaselineScanID: gap.resumedBaseline.scan.id,
                gapDeltaBytes: offlineDelta, liveDeltaBytes: liveBytes,
                disappearedNames: disappearedNames, prepareCount: nil
            )
            try JSONEncoder().encode(report).write(to: reportURL, options: [.atomic])

        case "process3":
            let counter = CounterBox()
            let monitor = SelectedDirectoryMonitor(
                support: support,
                gate: GrowthHistoryCommitGate(),
                prepare: { capture, scope in
                    counter.increment()
                    return await capture.prepare(expectedScope: scope)
                }
            )
            let shell = AppShellState(directoryMonitor: monitor, selectedDestination: .growth)
            let window = mountLaunchScene(shell)
            defer { window.close(); window.contentView = nil }
            let deadline = Date().addingTimeInterval(0.35)
            while Date() < deadline {
                pumpMainRunLoop(0.05)
                try await Task.sleep(for: .milliseconds(50))
            }
            XCTAssertEqual(monitor.phase, .idle)
            XCTAssertFalse(monitor.active)
            let report = SubprocessReport(
                pid: pid, phase: stage, baselineScanID: nil,
                resumedBaselineScanID: nil, gapDeltaBytes: nil, liveDeltaBytes: nil,
                disappearedNames: nil, prepareCount: counter.value
            )
            try JSONEncoder().encode(report).write(to: reportURL, options: [.atomic])

        default:
            XCTFail("未知子进程阶段: \(stage)")
        }
    }

    func testThreeRealOSProcessesResumeLifecycle() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let report1URL = f.home.appendingPathComponent("report-1.json")
        let report2URL = f.home.appendingPathComponent("report-2.json")
        let report3URL = f.home.appendingPathComponent("report-3.json")

        let r1 = try runSubprocessStage(phase: "process1", support: f.support, root: f.root, reportURL: report1URL)
        let firstID = try XCTUnwrap(r1.baselineScanID)
        guard case .loaded = SelectedDirectoryMonitorResumeStore.load(in: f.support) else {
            return XCTFail("进程 1 正常退出后磁盘上应保留续跑配置")
        }

        // 退出期间离线变更：A 写入 16 MiB，B 移出测试树。
        let offlineA = try f.write("A/offline-subprocess", mib: 16)
        try FileManager.default.moveItem(at: f.dirB, to: f.home.appendingPathComponent("moved-B-subprocess"))

        let r2 = try runSubprocessStage(phase: "process2", support: f.support, root: f.root, reportURL: report2URL)
        XCTAssertEqual(r2.baselineScanID, firstID)
        XCTAssertGreaterThan(try XCTUnwrap(r2.resumedBaselineScanID), firstID)
        XCTAssertEqual(r2.gapDeltaBytes, offlineA)
        XCTAssertEqual(r2.disappearedNames, ["B"])
        XCTAssertGreaterThan(try XCTUnwrap(r2.liveDeltaBytes), 0)
        XCTAssertEqual(SelectedDirectoryMonitorResumeStore.load(in: f.support), .absent)

        let r3 = try runSubprocessStage(phase: "process3", support: f.support, root: f.root, reportURL: report3URL)
        XCTAssertEqual(r3.prepareCount, 0)

        let parentPID = ProcessInfo.processInfo.processIdentifier
        let pids = Set([r1.pid, r2.pid, r3.pid])
        XCTAssertEqual(pids.count, 3, "必须由三个独立操作系统进程完成验证")
        XCTAssertFalse(pids.contains(parentPID), "子进程 PID 必须不同于父测试进程 PID")
        print("monitor-resume-3proc: parent=\(parentPID) pids=\(r1.pid),\(r2.pid),\(r3.pid) first=\(firstID) gap=\(offlineA) live=\(r2.liveDeltaBytes ?? -1) disappeared=\(r2.disappearedNames ?? [])")
    }
}
