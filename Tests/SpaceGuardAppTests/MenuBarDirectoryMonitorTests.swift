import AppKit
import Darwin
import os
import SpaceGuardCore
import SpaceGuardRadar
import SpaceGuardStorage
import SwiftUI
import Vision
import XCTest
@testable import SpaceGuardApp

@MainActor
final class MenuBarDirectoryMonitorTests: XCTestCase {
    private struct Fixture {
        let home: URL
        let root: URL
        let support: URL

        init(folderNames: [String] = ["A", "B", "C", "D"]) throws {
            let temp = try XCTUnwrap(realpath(FileManager.default.temporaryDirectory.path, nil))
            defer { free(temp) }
            home = URL(fileURLWithPath: String(cString: temp)).appendingPathComponent("menubar-monitor-\(UUID())")
            root = home.appendingPathComponent("watch")
            support = home.appendingPathComponent("support")
            for url in [home, root, support] + folderNames.map({ root.appendingPathComponent($0) }) {
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
            }
        }

        func write(_ relativePath: String, mib: Int) throws -> Int64 {
            let target = root.appendingPathComponent(relativePath)
            try Data(repeating: 0x39, count: mib * 1_048_576).write(to: target)
            var info = stat()
            XCTAssertEqual(lstat(target.path, &info), 0)
            XCTAssertGreaterThan(info.st_blocks, 0)
            return Int64(info.st_blocks) * 512
        }

        func createFolder(_ name: String) throws {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: false)
        }

        func cleanup() {
            let storeDir = SelectedDirectoryMonitorResumeStore.fileURL(in: support).deletingLastPathComponent()
            _ = chmod(storeDir.path, 0o700)
            try? FileManager.default.removeItem(at: home)
        }
    }

    private enum Timeout: Error { case expired }

    private func waitFor(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(15)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        guard condition() else { throw Timeout.expired }
    }

    private func makeShell(
        monitor: SelectedDirectoryMonitor,
        language: AppLanguagePreference = .zhHans,
        probe: FDAProbe = StaticProbe(outcome: .unknown)
    ) -> AppShellState {
        let localization = LocalizationController(
            store: InMemoryLanguagePreferenceStore(initial: language),
            catalog: LocalizedCatalog.load()
        )
        return AppShellState(
            directoryMonitor: monitor,
            localization: localization,
            fdaChecker: FDAChecker(probe: probe, observableScope: .unverified)
        )
    }

    func testIdleSummaryIsEmptyAndReadOnly() {
        let monitor = SelectedDirectoryMonitor(support: nil, gate: GrowthHistoryCommitGate())
        let shell = makeShell(monitor: monitor, language: .zhHans)
        let menu = MenuBarSentinelView(shellState: shell)
        let zh = menu.monitorSummary

        XCTAssertNil(zh.monitoredPath)
        XCTAssertEqual(zh.statusText, "尚未监控目录")
        XCTAssertNil(zh.currentRootDeltaBytes)
        XCTAssertTrue(zh.topGrowingRows.isEmpty)
        XCTAssertTrue(zh.laterOnly.isEmpty)
        XCTAssertFalse(zh.hasInterruptionGap)
        XCTAssertNil(zh.gapRootDeltaBytes)
        XCTAssertFalse(zh.showsEventLossNotice)
        XCTAssertFalse(zh.showsRevocationFailure)
        XCTAssertFalse(zh.canStop)
        XCTAssertFalse(menu.radarControls.canPause)

        shell.localization.setPreference(.en)
        let en = menu.monitorSummary
        XCTAssertEqual(en.statusText, "No folder monitored")
        XCTAssertFalse(menu.radarControls.canPause)
    }

    func testActiveMonitorProjectsTopThreeGrowingFoldersInDescendingOrder() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let monitor = SelectedDirectoryMonitor(support: f.support, gate: GrowthHistoryCommitGate())
        defer { monitor.stop() }
        let shell = makeShell(monitor: monitor)
        let menu = MenuBarSentinelView(shellState: shell)

        await monitor.select(f.root)
        monitor.start()
        try await waitFor { monitor.phase == .watching }

        let a = try f.write("A/file", mib: 8)
        let b = try f.write("B/file", mib: 4)
        let c = try f.write("C/file", mib: 2)
        let d = try f.write("D/file", mib: 1)
        try await waitFor { monitor.latest?.coverage.rootAllocatedBytes == a + b + c + d }

        let summary = menu.monitorSummary
        XCTAssertEqual(summary.monitoredPath, f.root.path)
        XCTAssertTrue(summary.canStop)
        XCTAssertFalse(summary.hasInterruptionGap)
        XCTAssertEqual(summary.currentRootDeltaBytes, a + b + c + d)
        XCTAssertEqual(summary.topGrowingRows.map(\.displayName), ["A", "B", "C"])
        XCTAssertEqual(summary.topGrowingRows.map(\.deltaBytes), [a, b, c])
    }

    func testClosedWindowMenuReportsDeepGrowthOncePerTopLevelFolder() async throws {
        _ = NSApplication.shared
        let f = try Fixture(folderNames: ["Downloads", "Mixed", "Mixed/grow"])
        defer { f.cleanup() }
        let deep = "Projects/a/build/debug/cache"
        try FileManager.default.createDirectory(at: f.root.appendingPathComponent(deep), withIntermediateDirectories: true)
        let old = try f.write("Mixed/old", mib: 8)
        let samples = OSAllocatedUnfairLock(initialState: 0)
        let monitor = SelectedDirectoryMonitor(support: f.support, gate: GrowthHistoryCommitGate()) { capture, scope in
            samples.withLock { $0 += 1 }
            return await capture.prepare(expectedScope: scope)
        }
        defer { monitor.stop() }
        let probe = CountingProbe()
        let shell = makeShell(monitor: monitor, probe: probe)
        shell.navigate(to: .growth)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 720),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: MainWindowView(shellState: shell))
        window.contentView?.layoutSubtreeIfNeeded()
        await monitor.select(f.root)
        monitor.start()
        try await waitFor { monitor.phase == .watching }
        XCTAssertFalse(window.isVisible || window.isKeyWindow)
        window.contentView = nil
        window.close()

        let projects = try f.write(deep + "/payload", mib: 16)
        let downloads = try f.write("Downloads/other", mib: 4)
        let child = try f.write("Mixed/grow/file", mib: 2)
        try FileManager.default.moveItem(at: f.root.appendingPathComponent("Mixed/old"),
                                         to: f.home.appendingPathComponent("kept"))
        let expected = projects + downloads + child
        try await waitFor { monitor.phase == .watching && monitor.latest?.coverage.rootAllocatedBytes == expected }
        let count = samples.withLock { $0 }
        let probes = probe.callCount
        let menu = MenuBarSentinelView(shellState: shell)
        let summary = menu.monitorSummary
        XCTAssertEqual(summary.currentRootDeltaBytes, expected - old)
        XCTAssertEqual(summary.topGrowingRows.map(\.displayName), ["Projects", "Downloads"])
        XCTAssertEqual(summary.topGrowingRows.map(\.deltaBytes), [projects, downloads])
        XCTAssertEqual(summary.topGrowingRows.map(\.id), ["Projects", "Downloads"].map {
            Data(f.root.appendingPathComponent($0).path.utf8)
        })
        XCTAssertTrue(summary.laterOnly.isEmpty)
        for language in [AppLanguagePreference.zhHans, .en] {
            shell.localization.setPreference(language)
            let localized = try menuText(shell, english: language == .en).lowercased().filter { !$0.isWhitespace }
            XCTAssertTrue(localized.contains(language == .en ? "top3bynetgrowth" : "一级目录净增长"), localized)
            // 菜单语言不变；拉丁文件名用英文识别，避免中文 OCR 把 Downloads 误判成 Downioads。
            let text = language == .en ? localized : try menuText(shell, english: true).lowercased().filter { !$0.isWhitespace }
            for name in ["projects", "downloads"] {
                XCTAssertEqual(text.components(separatedBy: name).count, 2, text)
            }
            for delta in [projects, downloads] {
                let value = GrowthDiffViewModel.formatDeltaBytes(delta).lowercased().filter { !$0.isWhitespace }
                XCTAssertEqual(localized.components(separatedBy: value).count, 2, localized)
            }
            XCTAssertFalse(text.contains("mixed"), text)
        }
        XCTAssertEqual(samples.withLock { $0 }, count)
        XCTAssertEqual(probe.callCount, probes)
        print("menu-branches: Projects=\(projects), Downloads=\(downloads), root=\(expected - old), samples=\(count)")
        monitor.stop()
        XCTAssertEqual(menu.monitorSummary.topGrowingRows, summary.topGrowingRows)
        await monitor.select(f.root)
        XCTAssertNotNil(monitor.comparison)
        XCTAssertTrue(menu.monitorSummary.topGrowingRows.isEmpty)
    }

    func testRootLevelWriteWithoutSubfolderGrowthStillShowsNetChange() async throws {
        _ = NSApplication.shared
        let f = try Fixture(folderNames: [])
        defer { f.cleanup() }
        let monitor = SelectedDirectoryMonitor(support: f.support, gate: GrowthHistoryCommitGate())
        defer { monitor.stop() }
        let shell = makeShell(monitor: monitor, language: .zhHans)
        let menu = MenuBarSentinelView(shellState: shell)

        await monitor.select(f.root)
        monitor.start()
        try await waitFor { monitor.phase == .watching }

        let rootFileBytes = try f.write("root-only-file", mib: 4)
        try await waitFor { monitor.latest?.coverage.rootAllocatedBytes == rootFileBytes }

        let summary = menu.monitorSummary
        XCTAssertTrue(summary.topGrowingRows.isEmpty, "仅根目录写入不应出现虚构的子目录排行")
        XCTAssertEqual(summary.currentRootDeltaBytes, rootFileBytes)

        let formattedDelta = GrowthDiffViewModel.formatDeltaBytes(rootFileBytes)
        for language in [AppLanguagePreference.zhHans, .en] {
            let english = language == .en
            shell.localization.setPreference(language)
            let text = try menuText(shell, english: english)
            if english {
                XCTAssertTrue(text.contains("Watched folder net change"), "英文离屏文本缺少净变化标签：\(text)")
                XCTAssertFalse(text.contains("Top 3 by net growth"), "无子目录增长时不应显示排行标题：\(text)")
            } else {
                XCTAssertTrue(text.contains("监控目录净变化"), "中文离屏文本缺少净变化标签：\(text)")
                XCTAssertFalse(text.contains("一级目录净增长前三"), "无子目录增长时不应显示排行标题：\(text)")
            }
            let normalizedText = text.filter { !$0.isWhitespace }.lowercased()
            let normalizedDelta = formattedDelta.filter { !$0.isWhitespace }.lowercased()
            XCTAssertTrue(normalizedText.contains(normalizedDelta), "离屏文本缺少净变化数值 \(formattedDelta)：\(text)")
        }
    }

    private func menuText(_ shell: AppShellState, english: Bool) throws -> String {
        let host = NSHostingView(rootView: MenuBarSentinelView(shellState: shell)
            .environment(\.colorScheme, .light).background(Color.white))
        let frame = NSRect(x: 0, y: 0, width: 320, height: max(520, ceil(host.fittingSize.height)))
        let window = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer {
            window.contentView = nil
            window.close()
        }
        host.frame = frame
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        XCTAssertFalse(window.isVisible || window.isKeyWindow)
        return try renderedText(in: host, english: english)
    }

    func testMenuSeparatesLaterOccupancyFromGrowthInBothLanguages() async throws {
        _ = NSApplication.shared
        let f = try Fixture(folderNames: ["Alpha", "Replaced"])
        defer { f.cleanup() }
        let monitor = SelectedDirectoryMonitor(support: f.support, gate: GrowthHistoryCommitGate())
        defer { monitor.stop() }
        let probe = CountingProbe()
        let shell = makeShell(monitor: monitor, probe: probe)
        let menu = MenuBarSentinelView(shellState: shell)
        await monitor.select(f.root)
        monitor.start()
        try await waitFor { monitor.phase == .watching }

        // 旧对象保留在夹具内但移出观察范围，避免文件系统复用同一 inode。
        try FileManager.default.moveItem(at: f.root.appendingPathComponent("Replaced"),
                                         to: f.home.appendingPathComponent("old"))
        try f.createFolder("Replaced")
        try f.createFolder("Bravo")
        let replaced = try f.write("Replaced/file", mib: 16)
        let growth = try f.write("Alpha/file", mib: 4)
        let later = try f.write("Bravo/file", mib: 8)
        try await waitFor { monitor.latest?.coverage.rootAllocatedBytes == replaced + growth + later }
        let before = probe.callCount
        let summary = menu.monitorSummary
        XCTAssertEqual(summary.topGrowingRows.map(\.displayName), ["Alpha"])
        XCTAssertEqual(summary.topGrowingRows.map(\.deltaBytes), [growth])
        XCTAssertEqual(summary.laterOnly.map(\.path), [f.root.appendingPathComponent("Bravo").path])
        XCTAssertEqual(summary.laterOnly.map(\.allocatedBytes), [later])
        for language in [AppLanguagePreference.zhHans, .en] {
            shell.localization.setPreference(language)
            let english = language == .en
            let text = try menuText(shell, english: english)
            let normalized = text.filter { !$0.isWhitespace }.lowercased()
            let value = GrowthDiffViewModel.formatBytes(later).filter { !$0.isWhitespace }.lowercased()
            XCTAssertTrue(normalized.contains(english ? "latersnapshotonly" : "仅在后一次出现"), text)
            XCTAssertTrue(normalized.contains(english ? "allocatedsize" : "已分配空间"), text)
            XCTAssertTrue(normalized.contains("bravo"), text)
            XCTAssertTrue(normalized.contains(value), text)
            XCTAssertFalse(normalized.contains("+" + value), text)
            XCTAssertTrue(normalized.contains("alpha"), text)
            XCTAssertFalse(normalized.contains("replaced"), text)
        }
        XCTAssertEqual(probe.callCount, before)
        monitor.stop()
        XCTAssertEqual(menu.monitorSummary.laterOnly, summary.laterOnly)
        await monitor.select(f.root)
        XCTAssertEqual(monitor.phase, .selected)
        XCTAssertNotNil(monitor.comparison)
        XCTAssertTrue(menu.monitorSummary.laterOnly.isEmpty)
    }

    func testLaterOnlyUsesDistinctPathsAndStopsOnIncompleteCoverage() async throws {
        let f = try Fixture(folderNames: ["Left", "Right"])
        defer { f.cleanup() }
        let monitor = SelectedDirectoryMonitor(support: f.support, gate: GrowthHistoryCommitGate())
        defer { monitor.stop() }
        let menu = MenuBarSentinelView(shellState: makeShell(monitor: monitor))
        await monitor.select(f.root)
        monitor.start()
        try await waitFor { monitor.phase == .watching }
        var total: Int64 = 0
        for (name, size) in [("Right/Shared", 2), ("Left/Shared", 2), ("Small", 1), ("Larger", 3)] {
            try f.createFolder(name)
            total += try f.write(name + "/file", mib: size)
        }
        try f.createFolder("Empty")
        try await waitFor { monitor.latest?.coverage.rootAllocatedBytes == total }
        let paths = ["Larger", "Left/Shared", "Right/Shared"].map { f.root.appendingPathComponent($0).path }
        XCTAssertEqual(menu.monitorSummary.laterOnly.map(\.id), paths.map { Data($0.utf8) })
        let blocked = f.root.appendingPathComponent("Larger").path
        XCTAssertEqual(chmod(blocked, 0), 0)
        defer { _ = chmod(blocked, 0o700) }
        _ = try f.write("trigger", mib: 1)
        try await waitFor { monitor.phase == .unknown }
        XCTAssertTrue(menu.monitorSummary.laterOnly.isEmpty)
    }

    /// 仅识别离屏合成窗口位图中的文字，不请求无障碍或截屏权限，也不写入磁盘图片。
    private func renderedText(in host: NSView, english: Bool) throws -> String {
        let size = host.bounds.size
        guard size.width > 0, size.height > 0,
              let bitmap = NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: Int(ceil(size.width * 3)),
                pixelsHigh: Int(ceil(size.height * 3)),
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
              ) else {
            return ""
        }
        bitmap.size = size
        host.cacheDisplay(in: host.bounds, to: bitmap)
        guard let image = bitmap.cgImage else { return "" }
        let request = VNRecognizeTextRequest()
        request.recognitionLanguages = english ? ["en-US"] : ["zh-Hans", "en-US"]
        try VNImageRequestHandler(cgImage: image).perform([request])
        return (request.results ?? [])
            .compactMap { $0.topCandidates(1).first?.string }
            .joined(separator: "\n")
    }

    func testResumedSessionKeepsGapDeltaSeparateFromCurrentTopThree() async throws {
        let f = try Fixture(folderNames: ["A", "B"])
        defer { f.cleanup() }

        do {
            let process1 = SelectedDirectoryMonitor(support: f.support, gate: GrowthHistoryCommitGate())
            await process1.select(f.root)
            process1.setRememberOnNextLaunch(true)
            process1.start()
            try await waitFor { process1.phase == .watching }
        }

        try f.createFolder("OfflineBig")
        let offlineBig = try f.write("OfflineBig/offline", mib: 12)
        let offlineA = try f.write("A/offline", mib: 8)

        let process2 = SelectedDirectoryMonitor(support: f.support, gate: GrowthHistoryCommitGate())
        defer { process2.stop() }
        let shell2 = makeShell(monitor: process2)
        let menu2 = MenuBarSentinelView(shellState: shell2)
        await process2.resumeIfRemembered()
        try await waitFor { process2.phase == .watching }

        let afterResume = menu2.monitorSummary
        XCTAssertTrue(afterResume.hasInterruptionGap)
        XCTAssertEqual(afterResume.gapRootDeltaBytes, offlineA + offlineBig)
        XCTAssertTrue(afterResume.topGrowingRows.isEmpty, "重启断档净差不得混入当期前三排行")
        XCTAssertNil(afterResume.currentRootDeltaBytes)

        XCTAssertTrue(afterResume.laterOnly.isEmpty)
        try f.createFolder("LiveOnly")
        let liveOnly = try f.write("LiveOnly/file", mib: 2)
        let liveB = try f.write("B/live", mib: 4)
        try await waitFor { process2.latest?.coverage.rootAllocatedBytes == offlineA + offlineBig + liveB + liveOnly }

        let afterLive = menu2.monitorSummary
        XCTAssertTrue(afterLive.hasInterruptionGap)
        XCTAssertEqual(afterLive.gapRootDeltaBytes, offlineA + offlineBig)
        XCTAssertEqual(afterLive.currentRootDeltaBytes, liveB + liveOnly)
        XCTAssertEqual(afterLive.laterOnly.map(\.path), [f.root.appendingPathComponent("LiveOnly").path])
        XCTAssertEqual(afterLive.laterOnly.map(\.allocatedBytes), [liveOnly])
        XCTAssertEqual(afterLive.topGrowingRows.map(\.displayName), ["B"])
        XCTAssertEqual(afterLive.topGrowingRows.map(\.deltaBytes), [liveB])
    }

    func testEventLossAndRevocationFailureRetryProjections() async throws {
        let f = try Fixture(folderNames: ["A"])
        defer { f.cleanup() }
        let monitor = SelectedDirectoryMonitor(support: f.support, gate: GrowthHistoryCommitGate())
        let shell = makeShell(monitor: monitor)
        let menu = MenuBarSentinelView(shellState: shell)

        await monitor.select(f.root)
        monitor.setRememberOnNextLaunch(true)
        monitor.start()
        try await waitFor { monitor.phase == .watching }

        monitor.receive(.historyLost(.nativeOverflow))
        XCTAssertTrue(menu.monitorSummary.showsEventLossNotice)
        XCTAssertTrue(menu.monitorSummary.canStop)

        let storeDir = SelectedDirectoryMonitorResumeStore.fileURL(in: f.support).deletingLastPathComponent()
        XCTAssertEqual(chmod(storeDir.path, 0o500), 0)
        defer { _ = chmod(storeDir.path, 0o700) }

        monitor.stop()
        XCTAssertTrue(menu.monitorSummary.showsRevocationFailure)
        XCTAssertFalse(menu.monitorSummary.canStop)

        XCTAssertEqual(chmod(storeDir.path, 0o700), 0)
        monitor.retryRevokeResumeConfig()
        XCTAssertFalse(menu.monitorSummary.showsRevocationFailure)
        XCTAssertEqual(monitor.phase, .stopped)
    }

    func testMenuBarViewMountsOffscreenInBothLanguagesAcrossStates() async throws {
        _ = NSApplication.shared
        let probe = CountingProbe()

        func assertMount(_ shell: AppShellState) {
            let beforeCalls = probe.callCount
            for language in [AppLanguagePreference.zhHans, .en] {
                shell.localization.setPreference(language)
                let host = NSHostingView(rootView: MenuBarSentinelView(shellState: shell))
                host.frame = NSRect(x: 0, y: 0, width: 320, height: 480)
                host.layoutSubtreeIfNeeded()
                XCTAssertGreaterThan(host.bounds.width, 0)
                XCTAssertGreaterThan(host.bounds.height, 0)
            }
            XCTAssertEqual(probe.callCount, beforeCalls)
        }

        // 1. 空闲态
        let idleShell = makeShell(
            monitor: SelectedDirectoryMonitor(support: nil, gate: GrowthHistoryCommitGate()),
            probe: probe
        )
        assertMount(idleShell)

        // 2. 活跃且包含前三排行态 + 丢事件告警
        let f = try Fixture()
        defer { f.cleanup() }
        let activeMonitor = SelectedDirectoryMonitor(support: f.support, gate: GrowthHistoryCommitGate())
        defer { activeMonitor.stop() }
        let activeShell = makeShell(monitor: activeMonitor, probe: probe)
        await activeMonitor.select(f.root)
        activeMonitor.setRememberOnNextLaunch(true)
        activeMonitor.start()
        try await waitFor { activeMonitor.phase == .watching }
        let a = try f.write("A/file", mib: 4)
        let b = try f.write("B/file", mib: 2)
        let c = try f.write("C/file", mib: 1)
        try await waitFor { activeMonitor.latest?.coverage.rootAllocatedBytes == a + b + c }
        activeMonitor.receive(.historyLost(.nativeOverflow))
        assertMount(activeShell)

        // 3. 撤销失败态
        let storeDir = SelectedDirectoryMonitorResumeStore.fileURL(in: f.support).deletingLastPathComponent()
        XCTAssertEqual(chmod(storeDir.path, 0o500), 0)
        defer { _ = chmod(storeDir.path, 0o700) }
        activeMonitor.stop()
        assertMount(activeShell)
        XCTAssertEqual(chmod(storeDir.path, 0o700), 0)
        activeMonitor.retryRevokeResumeConfig()
    }

    private struct StaticProbe: FDAProbe {
        let outcome: FDAProbeOutcome
        func probeOutcome() -> FDAProbeOutcome { outcome }
    }

    private final class CountingProbe: FDAProbe {
        private let counter = OSAllocatedUnfairLock(initialState: 0)
        var callCount: Int { counter.withLock { $0 } }
        func probeOutcome() -> FDAProbeOutcome {
            counter.withLock { $0 += 1 }
            return .unknown
        }
    }
}
