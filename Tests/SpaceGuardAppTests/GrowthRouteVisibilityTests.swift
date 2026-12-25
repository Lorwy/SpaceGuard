import AppKit
import os
import SpaceGuardCore
@testable import SpaceGuardApp
import SwiftUI
import Vision
import XCTest

@MainActor
final class GrowthRouteVisibilityTests: XCTestCase {
    private final class Probe: FDAProbe {
        private let calls = OSAllocatedUnfairLock(initialState: 0)
        var count: Int { calls.withLock { $0 } }
        func probeOutcome() -> FDAProbeOutcome {
            calls.withLock { $0 += 1 }
            return .unknown
        }
    }

    /// 真实列表切换后即使分段控件已选中，也可能整页在窗口外。检查几何和实际渲染，不能只看导航状态。
    func testSidebarOpensVisibleVolumeControlsAtMinimumAndNormalSizes() async throws {
        _ = NSApplication.shared
        for language in [AppLanguagePreference.zhHans, .en] {
            let probe = Probe()
            let shell = AppShellState(
                directoryMonitor: SelectedDirectoryMonitor(support: nil, gate: GrowthHistoryCommitGate()),
                volumeGrowth: VolumeGrowthSession(support: nil),
                localization: LocalizationController(
                    store: InMemoryLanguagePreferenceStore(initial: language), catalog: LocalizedCatalog.load()
                ),
                fdaChecker: FDAChecker(probe: probe, observableScope: .unverified)
            )
            let before = probe.count
            let minimum = NSRect(x: 0, y: 0, width: 840, height: 560)
            let window = NSWindow(contentRect: minimum, styleMask: [.titled, .resizable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            let host = NSHostingView(rootView: SpaceGuardLaunchSceneView(shellState: shell)
                .environment(\.colorScheme, .light).background(Color.white))
            host.frame = minimum
            window.contentView = host
            let routes = AppDestination.v1SidebarDestinations
            for size in [minimum.size, NSSize(width: 1100, height: 780)] {
                window.setContentSize(size)
                try await settle(host, window) { shell.selectedDestination == .overview && self.sidebar(host) != nil }
                let table = try XCTUnwrap(sidebar(host))
                table.selectRowIndexes(IndexSet(integer: try XCTUnwrap(routes.firstIndex(of: .growth))), byExtendingSelection: false)
                let titles = language == .en ? ["Growing & Burst"] : ["暴增与增长榜单"]
                try await settle(host, window) {
                    shell.selectedDestination == .growth && titles.allSatisfy { self.visible($0, in: host) }
                }
                XCTAssertEqual(shell.selectedDestination, .growth)
                for title in titles { XCTAssertTrue(visible(title, in: host), title) }
                let text = try rendered(host, english: language == .en)
                XCTAssertTrue(text.contains(language == .en ? "StartRadar" : "开始雷达监控"), text)
                XCTAssertFalse(window.isVisible || window.isKeyWindow)
                table.selectRowIndexes(IndexSet(integer: try XCTUnwrap(routes.firstIndex(of: .overview))), byExtendingSelection: false)
            }
            XCTAssertFalse(shell.burstRadar.isRunning || shell.burstRadar.isBusyScanning)
            XCTAssertEqual(probe.count, before)
        }
    }

    private func settle(_ host: NSView, _ window: NSWindow, until ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        repeat {
            try await Task.sleep(for: .milliseconds(20))
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            if ready() { return }
        } while ContinuousClock.now < deadline
        XCTFail("正式侧栏路由未在可视范围内完成布局")
    }

    private func views(_ root: NSView) -> [NSView] {
        [root] + root.subviews.flatMap { views($0) }
    }

    private func sidebar(_ host: NSView) -> NSTableView? {
        views(host).compactMap { $0 as? NSTableView }.first { $0.numberOfRows == AppDestination.v1SidebarDestinations.count }
    }

    private func visible(_ title: String, in host: NSView) -> Bool {
        views(host).compactMap { $0 as? NSSegmentedControl }.contains { picker in
            picker.segmentCount > 0 && picker.label(forSegment: 0) == title && picker.selectedSegment == 0
                && !picker.isHiddenOrHasHiddenAncestor && !picker.bounds.isEmpty
                && host.bounds.contains(picker.convert(picker.bounds, to: host))
        }
    }

    private func rendered(_ host: NSView, english: Bool) throws -> String {
        let size = host.bounds.size
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(size.width * 3), pixelsHigh: Int(size.height * 3),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        bitmap.size = size
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let request = VNRecognizeTextRequest()
        request.recognitionLanguages = english ? ["en-US"] : ["zh-Hans", "en-US"]
        request.usesLanguageCorrection = false
        try VNImageRequestHandler(cgImage: XCTUnwrap(bitmap.cgImage)).perform([request])
        return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
            .joined().filter { !$0.isWhitespace }
    }
}
