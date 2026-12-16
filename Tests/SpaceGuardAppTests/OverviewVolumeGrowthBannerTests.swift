import AppKit
import Foundation
import os
import SpaceGuardCore
import SpaceGuardScanner
import SpaceGuardStorage
@testable import SpaceGuardApp
import SwiftUI
import Vision
import XCTest

@MainActor
final class OverviewVolumeGrowthBannerTests: XCTestCase {
    private let volumeUUID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")
    private let rootIdentity = FileIdentity(volumeID: 42, fileID: 1)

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

    private func makeRow(_ path: String, _ fileID: UInt64, _ bytes: Int64?, directory: Bool = false) -> DiskDepthSnapshot.Row {
        DiskDepthSnapshot.Row(
            relativePath: path,
            identity: FileIdentity(volumeID: 42, fileID: fileID),
            kind: directory ? .directory : .file,
            allocatedBytes: bytes
        )
    }

    private func makeSnapshot(at second: TimeInterval, rows: [DiskDepthSnapshot.Row]) throws -> DiskDepthSnapshot {
        let uuid = try XCTUnwrap(volumeUUID)
        let stamp = Date(timeIntervalSince1970: second)
        return try DiskDepthSnapshot(
            volumeUUID: uuid,
            rootIdentity: rootIdentity,
            rootPath: "/System/Volumes/Data",
            depth: 5,
            exclusionRevision: 1,
            startedAt: stamp,
            finishedAt: stamp,
            rows: rows
        )
    }

    private func makeShell(
        language: AppLanguagePreference = .zhHans,
        probe: FDAProbe = StaticProbe(outcome: .unknown),
        support: URL? = nil
    ) -> AppShellState {
        let localization = LocalizationController(
            store: InMemoryLanguagePreferenceStore(initial: language),
            catalog: LocalizedCatalog.load()
        )
        let checker = FDAChecker(probe: probe, observableScope: .unverified)
        let monitor = SelectedDirectoryMonitor(support: support, gate: GrowthHistoryCommitGate())
        let volumeGrowth = VolumeGrowthSession(support: support)
        return AppShellState(
            directoryMonitor: monitor,
            volumeGrowth: volumeGrowth,
            localization: localization,
            fdaChecker: checker
        )
    }

    /// 3x ImageRenderer 离屏光栅化并执行 OCR（适合识别文本与列表行，不依赖前台激活）。
    private func renderImageText<V: View>(_ view: V, width: CGFloat = 900, english: Bool) throws -> String {
        let renderer = ImageRenderer(
            content: view
                .frame(width: width, alignment: .leading)
                .environment(\.colorScheme, .light)
                .background(Color.white)
        )
        renderer.scale = 3.0
        let cgImage = try XCTUnwrap(renderer.cgImage)
        return try recognizeText(cgImage, english: english)
    }

    /// 离屏 NSHostingView.cacheDisplay 光栅化并执行 OCR（用于核对原生 NSButton 标题，不激活窗口）。
    private func renderHostText<V: View>(_ view: V, size: NSSize = NSSize(width: 900, height: 420), english: Bool) throws -> String {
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
        let scale: CGFloat = 3.0
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int(ceil(size.width * scale)),
            pixelsHigh: Int(ceil(size.height * scale)),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        bitmap.size = size
        host.cacheDisplay(in: host.bounds, to: bitmap)
        return try recognizeText(try XCTUnwrap(bitmap.cgImage), english: english)
    }

    private func recognizeText(_ cgImage: CGImage, english: Bool) throws -> String {
        let request = VNRecognizeTextRequest()
        request.recognitionLanguages = english ? ["en-US"] : ["zh-Hans", "en-US"]
        request.usesLanguageCorrection = false
        try VNImageRequestHandler(cgImage: cgImage).perform([request])
        return (request.results ?? [])
            .compactMap { $0.topCandidates(1).first?.string }
            .joined(separator: "\n")
            .filter { !$0.isWhitespace }
            .lowercased()
    }

    /// 渲染完整页面后裁切顶部固定横幅区域并执行严格 OCR，避免下方长列表导致 Vision 对整页垂直降采样误识。
    private func renderTopBannerRegionText<V: View>(
        _ view: V,
        width: CGFloat = 960,
        topHeight: CGFloat = 320,
        english: Bool
    ) throws -> String {
        let scale: CGFloat = 3.0
        let renderer = ImageRenderer(
            content: view
                .frame(width: width, alignment: .leading)
                .environment(\.colorScheme, .light)
                .background(Color.white)
        )
        renderer.scale = scale
        let fullImage = try XCTUnwrap(renderer.cgImage)
        let cropHeight = min(fullImage.height, Int(ceil(topHeight * scale)))
        let cropped = try XCTUnwrap(
            fullImage.cropping(to: CGRect(x: 0, y: 0, width: fullImage.width, height: cropHeight))
        )
        return try recognizeText(cropped, english: english)
    }

    func testIdleVolumeGrowthHidesBannerAndDoesNotProbeFDA() throws {
        let probe = CountingProbe()
        let shell = makeShell(language: .zhHans, probe: probe, support: nil)
        let window = MainWindowView(shellState: shell)
        XCTAssertNil(window.overviewPage.liveVolumeGrowthSummary)
        XCTAssertFalse(shell.volumeGrowth.running)

        let beforeCalls = probe.callCount
        for language in [AppLanguagePreference.zhHans, .en] {
            let english = language == .en
            shell.localization.setPreference(language)
            let text = try renderImageText(window.overviewPage, width: 960, english: english)
            XCTAssertFalse(text.contains(english ? "livediskvolumemonitor" : "实时磁盘卷守护"), text)
        }
        XCTAssertEqual(probe.callCount, beforeCalls)
    }

    func testRealSessionHistoryFailureAppearsInOverviewAndRoutesWithoutRevealingDirectoryMonitor() throws {
        let shell = makeShell(language: .zhHans, support: nil)
        let window = MainWindowView(shellState: shell)
        XCTAssertNil(window.overviewPage.liveVolumeGrowthSummary)

        shell.volumeGrowth.choose(URL(fileURLWithPath: VolumeScanTarget.startupData, isDirectory: true))
        shell.volumeGrowth.start()
        XCTAssertEqual(shell.volumeGrowth.failure, .history)
        XCTAssertFalse(shell.volumeGrowth.running)

        let summary = try XCTUnwrap(window.overviewPage.liveVolumeGrowthSummary)
        XCTAssertNotNil(summary.failureMessage)

        for language in [AppLanguagePreference.zhHans, .en] {
            let english = language == .en
            shell.localization.setPreference(language)
            let page = MainWindowView(shellState: shell).overviewPage

            XCTAssertEqual(
                OverviewVolumeGrowthBannerView.titleText(english: english),
                english ? "Live Disk Volume Monitor" : "实时磁盘卷守护"
            )
            XCTAssertEqual(
                page.liveVolumeGrowthSummary?.failureMessage,
                english ? "History unavailable or write limit reached. Retry later." : "历史库不可用或写入过快，请稍后重试。"
            )

            // 在完整 OverviewPage 上裁切顶部固定横幅区域执行严格 OCR，绝不放宽字符匹配
            let bodyText = try renderTopBannerRegionText(page, width: 960, topHeight: 320, english: english)
            XCTAssertTrue(bodyText.contains(english ? "livediskvolumemonitor" : "实时磁盘卷守护"), bodyText)
            XCTAssertTrue(
                bodyText.contains(english ? "historyunavailableorwritelimitreached" : "历史库不可用或写入过快"),
                bodyText
            )
            let buttonText = try renderHostText(
                page.liveVolumeGrowthBanner(try XCTUnwrap(page.liveVolumeGrowthSummary)),
                size: NSSize(width: 900, height: 220),
                english: english
            )
            XCTAssertTrue(buttonText.contains(english ? "uninstallapp" : "卸载app"), buttonText)
            XCTAssertTrue(buttonText.contains(english ? "openspacemonitor" : "打开空间守护"), buttonText)
        }

        let beforeReveal = shell.directoryMonitor.revealRequest
        window.overviewPage.openVolumeMonitor()
        XCTAssertEqual(shell.selectedDestination, .growth)
        XCTAssertEqual(shell.directoryMonitor.revealRequest, beforeReveal)
    }

    func testComparedSummaryWithPartialCoverageAndTopThreeRowsRendersInBothLanguages() throws {
        let prior = try makeSnapshot(
            at: 1_765_000_000,
            rows: [
                makeRow("", 1, nil, directory: true),
                makeRow("gap", 2, nil, directory: true),
                makeRow("healthy", 3, 1_000, directory: true),
                makeRow("healthy/alpha", 11, 1_000)
            ]
        )
        let latest = try makeSnapshot(
            at: 1_765_000_600,
            rows: [
                makeRow("", 1, nil, directory: true),
                makeRow("gap", 2, nil, directory: true),
                makeRow("healthy", 3, 17_000, directory: true),
                makeRow("healthy/alpha", 11, 9_000),
                makeRow("healthy/bravo", 12, 8_000)
            ]
        )
        let bridge = try VolumeSnapshotBridge.Summary(latest, prior: prior)
        XCTAssertTrue(bridge.compared)
        XCTAssertNil(bridge.net)

        let shell = makeShell(language: .zhHans, support: nil)
        for language in [AppLanguagePreference.zhHans, .en] {
            let english = language == .en
            shell.localization.setPreference(language)
            let summary = try XCTUnwrap(
                MenuBarVolumeGrowthSummary.project(
                    rootPath: "/System/Volumes/Data",
                    running: true,
                    paused: false,
                    interrupted: false,
                    writing: false,
                    queued: false,
                    failure: nil,
                    summary: bridge,
                    english: english
                )
            )
            XCTAssertNil(summary.rootNetBytes)
            XCTAssertEqual(summary.topGrowingRows.map(\.path), ["healthy", "healthy/alpha"])
            XCTAssertEqual(summary.topAppearedRows.map(\.path), ["healthy/bravo"])

            let banner = MainWindowView(shellState: shell).overviewPage.liveVolumeGrowthBanner(summary)
            let bodyText = try renderImageText(banner, width: 900, english: english)
            let buttonText = try renderHostText(banner, size: NSSize(width: 900, height: 340), english: english)

            if english {
                XCTAssertTrue(bodyText.contains("livediskvolumemonitor"), bodyText)
                XCTAssertTrue(bodyText.contains("volumenetchange"), bodyText)
                XCTAssertTrue(bodyText.contains("unknown(partial)"), bodyText)
                XCTAssertTrue(bodyText.contains("top3netgrowth"), bodyText)
                XCTAssertTrue(bodyText.contains("donotaddnestedsizes"), bodyText)
                XCTAssertTrue(bodyText.contains("latersnapshotonly"), bodyText)
                XCTAssertTrue(bodyText.contains("notgrowthorreclaimablespace"), bodyText)
                XCTAssertTrue(bodyText.contains("alpha"), bodyText)
                XCTAssertTrue(bodyText.contains("bravo"), bodyText)
                XCTAssertTrue(buttonText.contains("uninstallapp"), buttonText)
                XCTAssertTrue(buttonText.contains("openspacemonitor"), buttonText)
                XCTAssertTrue(buttonText.contains("pause"), buttonText)
                XCTAssertTrue(buttonText.contains("stop"), buttonText)
                XCTAssertFalse(buttonText.contains("delete"), buttonText)
                XCTAssertFalse(buttonText.contains("movetotrash"), buttonText)
            } else {
                XCTAssertTrue(bodyText.contains("实时磁盘卷守护"), bodyText)
                XCTAssertTrue(bodyText.contains("卷根净变化"), bodyText)
                XCTAssertTrue(bodyText.contains("未知（覆盖不完整）"), bodyText)
                XCTAssertTrue(bodyText.contains("净增长前三"), bodyText)
                XCTAssertTrue(bodyText.contains("父子目录不相加"), bodyText)
                XCTAssertTrue(bodyText.contains("仅后次可见"), bodyText)
                XCTAssertTrue(bodyText.contains("不代表净增或可释放空间"), bodyText)
                XCTAssertTrue(bodyText.contains("alpha"), bodyText)
                XCTAssertTrue(bodyText.contains("bravo"), bodyText)
                XCTAssertTrue(buttonText.contains("卸载app"), buttonText)
                XCTAssertTrue(buttonText.contains("打开空间守护"), buttonText)
                XCTAssertTrue(buttonText.contains("暂停"), buttonText)
                XCTAssertTrue(buttonText.contains("停止守护"), buttonText)
                XCTAssertFalse(buttonText.contains("删除"), buttonText)
                XCTAssertFalse(buttonText.contains("移到废纸篓"), buttonText)
            }
        }
    }

    func testBothMonitorsActiveHidesDuplicateUninstallButtonOnVolumeBanner() throws {
        let summary = try XCTUnwrap(
            MenuBarVolumeGrowthSummary.project(
                rootPath: "/System/Volumes/Data",
                running: true,
                paused: false,
                interrupted: false,
                writing: false,
                queued: false,
                failure: nil,
                summary: nil,
                english: false
            )
        )
        var events: [String] = []
        let banner = OverviewVolumeGrowthBannerView(
            summary: summary,
            english: false,
            onOpenUninstall: nil,
            onOpenMonitor: { events.append("open") },
            onPause: { events.append("pause") },
            onResume: { events.append("resume") },
            onStop: { events.append("stop") }
        )
        let buttonText = try renderHostText(banner, size: NSSize(width: 900, height: 220), english: false)
        XCTAssertFalse(buttonText.contains("卸载app"), buttonText)
        XCTAssertTrue(buttonText.contains("打开空间守护"), buttonText)
        XCTAssertTrue(buttonText.contains("暂停"), buttonText)
        XCTAssertTrue(buttonText.contains("停止守护"), buttonText)

        banner.onOpenMonitor()
        banner.onPause()
        banner.onResume()
        banner.onStop()
        XCTAssertEqual(events, ["open", "pause", "resume", "stop"])
    }
}
