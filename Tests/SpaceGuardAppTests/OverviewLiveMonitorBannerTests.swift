import AppKit
import Darwin
import os
import SpaceGuardCore
import SwiftUI
import Vision
import XCTest
@testable import SpaceGuardApp

@MainActor
final class OverviewLiveMonitorBannerTests: XCTestCase {
    private struct Fixture {
        let home: URL
        let root: URL
        let support: URL

        init(folderNames: [String] = []) throws {
            let temp = try XCTUnwrap(realpath(FileManager.default.temporaryDirectory.path, nil))
            defer { free(temp) }
            home = URL(fileURLWithPath: String(cString: temp)).appendingPathComponent("overview-banner-\(UUID())")
            root = home.appendingPathComponent("watch")
            support = home.appendingPathComponent("support")
            for url in [home, root, support] + folderNames.map({ root.appendingPathComponent($0) }) {
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
            }
        }

        func write(_ relativePath: String, mib: Int) throws -> Int64 {
            let target = root.appendingPathComponent(relativePath)
            try Data(repeating: 0x2A, count: mib * 1_048_576).write(to: target)
            var info = stat()
            XCTAssertEqual(lstat(target.path, &info), 0)
            XCTAssertGreaterThan(info.st_blocks, 0)
            return Int64(info.st_blocks) * 512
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

    private func makeContext(
        monitor: SelectedDirectoryMonitor,
        language: AppLanguagePreference = .zhHans,
        probe: FDAProbe = StaticProbe(outcome: .unknown),
        onNavigate: @escaping (OverviewGuideDestination) -> Void = { _ in }
    ) -> (OverviewPage, LocalizationController, FDAChecker) {
        let localization = LocalizationController(
            store: InMemoryLanguagePreferenceStore(initial: language),
            catalog: LocalizedCatalog.load()
        )
        let checker = FDAChecker(probe: probe, observableScope: .unverified)
        let page = OverviewPage(
            monitor: monitor,
            fdaChecker: checker,
            localization: localization,
            onOpenUninstall: {},
            onGuideNavigate: onNavigate
        )
        return (page, localization, checker)
    }

    private func renderImage<V: View>(_ view: V, size: NSSize, scale: CGFloat) throws -> CGImage {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let host = NSHostingView(
            rootView: view
                .environment(\.colorScheme, .light)
                .background(Color.white)
        )
        host.frame = NSRect(origin: .zero, size: size)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        XCTAssertFalse(window.isVisible || window.isKeyWindow)
        defer {
            window.orderOut(nil)
            window.contentView = nil
            window.close()
        }
        let size = host.bounds.size
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int(ceil(size.width * scale)),
            pixelsHigh: Int(ceil(size.height * scale)),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        bitmap.size = size
        host.cacheDisplay(in: host.bounds, to: bitmap)
        return try XCTUnwrap(bitmap.cgImage)
    }

    private func renderNormalizedView<V: View>(
        _ view: V, english: Bool, size: NSSize = NSSize(width: 960, height: 680)
    ) throws -> String {
        let image = try renderImage(view, size: size, scale: 2)
        let request = VNRecognizeTextRequest()
        request.recognitionLanguages = english ? ["en-US"] : ["zh-Hans", "en-US"]
        try VNImageRequestHandler(cgImage: image).perform([request])
        return (request.results ?? [])
            .compactMap { $0.topCandidates(1).first?.string }
            .joined(separator: "\n")
            .filter { !$0.isWhitespace }
            .lowercased()
    }

    /// 离屏宿主不暴露按钮子节点。只识别右上方失败提示行的按钮，避免整页缩放误识小号中文。
    private func assertRetryButton(_ page: OverviewPage, english: Bool) throws {
        let size = NSSize(width: 960, height: 680)
        let scale: CGFloat = 4
        let image = try renderImage(page, size: size, scale: scale)
        // 图像坐标从左上角起算；不包含上方的导航按钮或左侧的错误说明。
        let region = CGRect(x: size.width - 200, y: 78, width: 200, height: 54)
        let crop = try XCTUnwrap(image.cropping(to: region.applying(.init(scaleX: scale, y: scale))))
        let request = VNRecognizeTextRequest()
        request.recognitionLanguages = english ? ["en-US"] : ["zh-Hans"]
        request.usesLanguageCorrection = false
        try VNImageRequestHandler(cgImage: crop).perform([request])
        let titles = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
        XCTAssertEqual(titles, [english ? "Retry revoking resume" : "重试撤销续跑"])
    }

    private func renderNormalizedText(_ page: OverviewPage, english: Bool) throws -> String {
        try renderNormalizedView(page, english: english)
    }

    /// 真实主窗口最小尺寸，离屏检查首屏：默认空闲总览不再显示顶部突兀裸按钮，仅在实时监控横幅激活时展示横幅操作。
    private func assertMainActions(_ window: MainWindowView, english: Bool, expectsBannerButtons: Bool = true) throws {
        let text = try renderNormalizedView(window, english: english, size: NSSize(width: 840, height: 560))
        XCTAssertTrue(text.contains(english ? "spaceguardoverview" : "spaceguard总览"), text)
        if expectsBannerButtons {
            XCTAssertTrue(text.contains(english ? "uninstallapp" : "卸载app"), text)
            XCTAssertEqual(text.components(separatedBy: english ? "openspacemonitor" : "打开空间守护").count, 2, text)
        } else {
            XCTAssertFalse(text.contains(english ? "uninstallapp" : "卸载app"), text)
            XCTAssertFalse(text.contains(english ? "openspacemonitor" : "打开空间守护"), text)
        }
    }

    func testMainWindowOffersBothActionsAndRoutesWithoutStartingAnything() throws {
        for language in [AppLanguagePreference.zhHans, .en] {
            let monitor = SelectedDirectoryMonitor(support: nil, gate: GrowthHistoryCommitGate())
            let probe = CountingProbe()
            let (_, localization, checker) = makeContext(monitor: monitor, language: language, probe: probe)
            let shell = AppShellState(directoryMonitor: monitor, localization: localization, fdaChecker: checker)
            let window = MainWindowView(shellState: shell)
            let beforeCalls = probe.callCount
            try assertMainActions(window, english: language == .en, expectsBannerButtons: false)
            XCTAssertEqual(probe.callCount, beforeCalls)
            XCTAssertEqual(shell.selectedDestination, .overview)
            XCTAssertEqual(monitor.phase, .idle)

            // 使用生产 switch 的同一构造与回调，避免另造一套测试导航。
            let open = try XCTUnwrap(window.overviewPage.onOpenUninstall)
            open()
            XCTAssertEqual(shell.selectedDestination, .uninstall)
            shell.navigate(to: .overview)
            let before = monitor.revealRequest
            window.overviewPage.openSpaceMonitor()
            XCTAssertEqual(shell.selectedDestination, .growth)
            XCTAssertNotEqual(monitor.revealRequest, before)
            XCTAssertEqual(monitor.phase, .idle)
        }
    }

    func testIdleMonitorHidesOverviewBannerWithoutProbingFDA() throws {
        let probe = CountingProbe()
        let monitor = SelectedDirectoryMonitor(support: nil, gate: GrowthHistoryCommitGate())
        let (page, localization, _) = makeContext(monitor: monitor, language: .zhHans, probe: probe)
        XCTAssertNil(page.liveMonitorSummary)

        let beforeCalls = probe.callCount
        for language in [AppLanguagePreference.zhHans, .en] {
            let english = language == .en
            localization.setPreference(language)
            let text = try renderNormalizedText(page, english: english)
            XCTAssertFalse(text.contains(english ? "livespacemonitor" : "实时空间守护"), text)
        }
        XCTAssertEqual(probe.callCount, beforeCalls)
    }

    func testActiveRootWriteShowsLiveMonitorBannerAndNetChangeInBothLanguages() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let monitor = SelectedDirectoryMonitor(support: f.support, gate: GrowthHistoryCommitGate())
        defer { monitor.stop() }
        let (page, localization, checker) = makeContext(monitor: monitor)
        let shell = AppShellState(directoryMonitor: monitor, localization: localization, fdaChecker: checker)

        await monitor.select(f.root)
        monitor.start()
        try await waitFor { monitor.phase == .watching }

        let written = try f.write("root-only", mib: 4)
        try await waitFor { monitor.latest?.coverage.rootAllocatedBytes == written }

        let summary = try XCTUnwrap(page.liveMonitorSummary)
        XCTAssertEqual(summary.currentRootDeltaBytes, written)
        XCTAssertFalse(summary.hasInterruptionGap)
        let formatted = GrowthDiffViewModel.formatDeltaBytes(written).filter { !$0.isWhitespace }.lowercased()

        for language in [AppLanguagePreference.zhHans, .en] {
            let english = language == .en
            localization.setPreference(language)
            let text = try renderNormalizedText(page, english: english)
            try assertMainActions(MainWindowView(shellState: shell), english: english)
            XCTAssertTrue(text.contains(english ? "livespacemonitor" : "实时空间守护"), text)
            XCTAssertTrue(text.contains(english ? "watchedfoldernetchange" : "监控目录净变化"), text)
            XCTAssertTrue(text.contains(formatted), "缺少格式化净变化 \(formatted)：\(text)")
        }
    }

    func testResumedGapStaysSeparateFromCurrentNetChangeInOverviewBanner() async throws {
        let f = try Fixture(folderNames: ["A", "B"])
        defer { f.cleanup() }

        do {
            let process1 = SelectedDirectoryMonitor(support: f.support, gate: GrowthHistoryCommitGate())
            await process1.select(f.root)
            process1.setRememberOnNextLaunch(true)
            process1.start()
            try await waitFor { process1.phase == .watching }
        }

        let offlineA = try f.write("A/offline", mib: 8)

        let process2 = SelectedDirectoryMonitor(support: f.support, gate: GrowthHistoryCommitGate())
        defer { process2.stop() }
        let (page, localization, _) = makeContext(monitor: process2)
        await process2.resumeIfRemembered()
        try await waitFor { process2.phase == .watching }

        let afterResume = try XCTUnwrap(page.liveMonitorSummary)
        XCTAssertTrue(afterResume.hasInterruptionGap)
        XCTAssertEqual(afterResume.gapRootDeltaBytes, offlineA)
        XCTAssertNil(afterResume.currentRootDeltaBytes)
        let formattedGap = GrowthDiffViewModel.formatDeltaBytes(offlineA).filter { !$0.isWhitespace }.lowercased()

        for language in [AppLanguagePreference.zhHans, .en] {
            let english = language == .en
            localization.setPreference(language)
            let text = try renderNormalizedText(page, english: english)
            XCTAssertTrue(text.contains(english ? "restartgapnetdelta" : "含重启断档净差"), text)
            XCTAssertTrue(text.contains(formattedGap), "缺少断档净差 \(formattedGap)：\(text)")
        }

        // 无可比端点（gapRootDeltaBytes == nil）时，必须提示断档净变化未知，绝不误称已记录净差。
        let unknownGapSummary = OverviewPage.LiveMonitorSummary(
            monitoredPath: f.root.path,
            statusText: process2.status(english: false),
            currentRootDeltaBytes: nil,
            hasInterruptionGap: true,
            gapRootDeltaBytes: nil,
            showsEventLossNotice: false,
            showsRevocationFailure: false
        )
        for language in [AppLanguagePreference.zhHans, .en] {
            let english = language == .en
            localization.setPreference(language)
            let text = try renderNormalizedView(page.liveMonitorBanner(unknownGapSummary), english: english)
            XCTAssertTrue(text.contains(english ? "gapdeltaunknown" : "断档净变化未知"), text)
            XCTAssertTrue(text.contains(english ? "notcontinuous" : "退出期间未连续监控"), text)
            XCTAssertFalse(text.contains(english ? "restartgapnetdelta" : "含重启断档净差"), text)
        }

        let liveB = try f.write("B/live", mib: 4)
        try await waitFor { process2.latest?.coverage.rootAllocatedBytes == offlineA + liveB }

        let afterLive = try XCTUnwrap(page.liveMonitorSummary)
        XCTAssertEqual(afterLive.gapRootDeltaBytes, offlineA)
        XCTAssertEqual(afterLive.currentRootDeltaBytes, liveB)
    }

    func testResumeUnavailableAndRevocationFailureRetryFromOverviewBanner() async throws {
        // 1. 冷启动配置损坏 → .resumeUnavailable 可见，且按钮可推进 reveal 并跳转 .growth
        do {
            let f = try Fixture()
            defer { f.cleanup() }
            let configURL = SelectedDirectoryMonitorResumeStore.fileURL(in: f.support)
            let dir = configURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(
                at: dir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try Data("{broken".utf8).write(to: configURL)
            XCTAssertEqual(chmod(configURL.path, 0o600), 0)

            var navigated: [OverviewGuideDestination] = []
            let monitor = SelectedDirectoryMonitor(support: f.support, gate: GrowthHistoryCommitGate())
            let (page, localization, checker) = makeContext(monitor: monitor, onNavigate: { navigated.append($0) })
            await monitor.resumeIfRemembered()
            XCTAssertEqual(monitor.phase, .resumeUnavailable)
            XCTAssertNotNil(page.liveMonitorSummary)
            let shell = AppShellState(directoryMonitor: monitor, localization: localization, fdaChecker: checker)
            for language in [AppLanguagePreference.zhHans, .en] {
                localization.setPreference(language)
                try assertMainActions(MainWindowView(shellState: shell), english: language == .en)
            }

            let beforeReveal = monitor.revealRequest
            page.openSpaceMonitor()
            XCTAssertNotEqual(monitor.revealRequest, beforeReveal)
            XCTAssertEqual(navigated, [.growth])
        }

        // 2. 撤销失败 → 双语离屏 OCR 显示「重试撤销续跑」，恢复权限后可成功撤销
        do {
            let f = try Fixture(folderNames: ["A"])
            defer { f.cleanup() }
            let monitor = SelectedDirectoryMonitor(support: f.support, gate: GrowthHistoryCommitGate())
            let (page, localization, _) = makeContext(monitor: monitor)
            await monitor.select(f.root)
            monitor.setRememberOnNextLaunch(true)
            monitor.start()
            try await waitFor { monitor.phase == .watching }

            let storeDir = SelectedDirectoryMonitorResumeStore.fileURL(in: f.support).deletingLastPathComponent()
            XCTAssertEqual(chmod(storeDir.path, 0o500), 0)
            defer { _ = chmod(storeDir.path, 0o700) }
            monitor.stop()

            XCTAssertEqual(page.liveMonitorSummary?.showsRevocationFailure, true)
            for language in [AppLanguagePreference.zhHans, .en] {
                let english = language == .en
                localization.setPreference(language)
                try assertRetryButton(page, english: english)
            }

            XCTAssertEqual(chmod(storeDir.path, 0o700), 0)
            monitor.retryRevokeResumeConfig()
            XCTAssertEqual(page.liveMonitorSummary?.showsRevocationFailure, false)
            XCTAssertEqual(monitor.phase, .stopped)
        }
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
