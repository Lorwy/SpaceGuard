import AppKit
import Foundation
import SpaceGuardCore
import SpaceGuardStorage
@testable import SpaceGuardApp
import SwiftUI
import Vision
import XCTest

@MainActor
final class MenuBarVolumeGrowthSummaryTests: XCTestCase {
    private let volumeUUID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")
    private let rootIdentity = FileIdentity(volumeID: 42, fileID: 1)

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

    func testIdleVolumeSessionProducesNilSummaryAndKeepsMenuBarClean() {
        let shell = AppShellState()
        XCTAssertNil(MenuBarVolumeGrowthSummary.from(shell.volumeGrowth, english: false))
        XCTAssertNil(MenuBarVolumeGrowthSummary.from(shell.volumeGrowth, english: true))

        let menu = MenuBarSentinelView(shellState: shell)
        XCTAssertNil(menu.volumeGrowthSummary)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 360, height: 520),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }

        let host = NSHostingView(rootView: menu)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        XCTAssertFalse(window.isVisible || window.isKeyWindow)
        XCTAssertFalse(shell.volumeGrowth.running)
    }

    func testBaselineOnlySummaryShowsBaselineWithoutFakeDelta() throws {
        let baseline = try makeSnapshot(
            at: 1_765_000_000,
            rows: [makeRow("", 1, 4_096, directory: true), makeRow("a", 2, 4_096)]
        )
        let bridge = try VolumeSnapshotBridge.Summary(baseline, prior: nil)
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
                english: false
            )
        )
        XCTAssertEqual(summary.rootPath, "/System/Volumes/Data")
        XCTAssertEqual(summary.baselineAt, baseline.finishedAt)
        XCTAssertFalse(summary.isCompared)
        XCTAssertNil(summary.rootNetBytes)
        XCTAssertEqual(summary.uncertainCount, 0)
        XCTAssertTrue(summary.topGrowingRows.isEmpty)
        XCTAssertTrue(summary.topAppearedRows.isEmpty)
        XCTAssertTrue(summary.canPause)
        XCTAssertFalse(summary.canResume)
        XCTAssertTrue(summary.canStop)
    }

    func testComparedSummarySeparatesTop3GrowthAndAppearedAndPreservesUnknownNet() throws {
        // healthy 子树前后均完整覆盖；gap 子树覆盖不全，使卷根净变化保持未知。
        let prior = try makeSnapshot(
            at: 1_765_000_000,
            rows: [
                makeRow("", 1, nil, directory: true),
                makeRow("gap", 2, nil, directory: true),
                makeRow("healthy", 3, 450, directory: true),
                makeRow("healthy/grow1", 11, 100),
                makeRow("healthy/grow2", 12, 100),
                makeRow("healthy/grow3", 13, 100),
                makeRow("healthy/grow4", 14, 100),
                makeRow("healthy/replaced", 20, 50)
            ]
        )
        let latest = try makeSnapshot(
            at: 1_765_000_600,
            rows: [
                makeRow("", 1, nil, directory: true),
                makeRow("gap", 2, nil, directory: true),
                makeRow("healthy", 3, 44_450, directory: true),
                makeRow("healthy/grow1", 11, 5_100),
                makeRow("healthy/grow2", 12, 4_100),
                makeRow("healthy/grow3", 13, 3_100),
                makeRow("healthy/grow4", 14, 2_100),
                makeRow("healthy/new1", 31, 9_000),
                makeRow("healthy/new2", 32, 8_000),
                makeRow("healthy/new3", 33, 7_000),
                makeRow("healthy/new4", 34, 6_000),
                makeRow("healthy/replaced", 21, 50)
            ]
        )
        let bridge = try VolumeSnapshotBridge.Summary(latest, prior: prior)
        let summary = try XCTUnwrap(
            MenuBarVolumeGrowthSummary.project(
                rootPath: "/System/Volumes/Data",
                running: true,
                paused: false,
                interrupted: false,
                writing: false,
                queued: true,
                failure: nil,
                summary: bridge,
                english: true
            )
        )
        XCTAssertTrue(summary.isCompared)
        XCTAssertTrue(summary.isQueued)
        XCTAssertNil(summary.rootNetBytes)
        XCTAssertEqual(summary.uncertainCount, bridge.uncertain)
        XCTAssertGreaterThan(summary.uncertainCount, 0)
        // healthy 父目录本身净增 44_000，排名在最前，随后是 grow1 (5_000) 与 grow2 (4_000)
        XCTAssertEqual(summary.topGrowingRows.map(\.path), ["healthy", "healthy/grow1", "healthy/grow2"])
        XCTAssertEqual(summary.topGrowingRows.map(\.bytes), [44_000, 5_000, 4_000])
        XCTAssertTrue(summary.topGrowingRows.allSatisfy { !$0.isAppeared })
        XCTAssertEqual(summary.topAppearedRows.map(\.path), ["healthy/new1", "healthy/new2", "healthy/new3"])
        XCTAssertEqual(summary.topAppearedRows.map(\.bytes), [9_000, 8_000, 7_000])
        XCTAssertTrue(summary.topAppearedRows.allSatisfy(\.isAppeared))
    }

    func testInterruptedFailureAndWritingFlags() throws {
        let writingPaused = try XCTUnwrap(
            MenuBarVolumeGrowthSummary.project(
                rootPath: "/Volumes/Test",
                running: true,
                paused: true,
                interrupted: true,
                writing: true,
                queued: true,
                failure: nil,
                summary: nil,
                english: false
            )
        )
        XCTAssertFalse(writingPaused.canPause)
        XCTAssertFalse(writingPaused.canResume)
        XCTAssertFalse(writingPaused.canStop)
        XCTAssertFalse(writingPaused.isQueued)
        XCTAssertTrue(writingPaused.isInterruptedWithoutSummary)

        let allFailures: [VolumeGrowthSession.Failure] = [.listener, .history, .incomplete, .identity, .scan]
        for english in [false, true] {
            let messages = allFailures.map { MenuBarVolumeGrowthSummary.message(for: $0, english: english) }
            XCTAssertEqual(Set(messages).count, allFailures.count)
            XCTAssertTrue(messages.allSatisfy { !$0.isEmpty })
        }

        let failed = try XCTUnwrap(
            MenuBarVolumeGrowthSummary.project(
                rootPath: "/Volumes/Test",
                running: false,
                paused: false,
                interrupted: true,
                writing: false,
                queued: false,
                failure: .identity,
                summary: nil,
                english: false
            )
        )
        XCTAssertFalse(failed.isInterruptedWithoutSummary)
        XCTAssertEqual(failed.failureMessage, MenuBarVolumeGrowthSummary.message(for: .identity, english: false))
    }

    func testOffscreenBilingualSectionRendersExpectedTextViaVisionOCR() throws {
        _ = NSApplication.shared
        let prior = try makeSnapshot(
            at: 1_765_000_000,
            rows: [
                makeRow("", 1, nil, directory: true),
                makeRow("gap", 2, nil, directory: true),
                makeRow("ok", 3, 1_024, directory: true),
                makeRow("ok/alpha", 11, 1_024)
            ]
        )
        let latest = try makeSnapshot(
            at: 1_765_000_600,
            rows: [
                makeRow("", 1, nil, directory: true),
                makeRow("gap", 2, nil, directory: true),
                makeRow("ok", 3, 3_146_752, directory: true),
                makeRow("ok/alpha", 11, 2_098_176),
                makeRow("ok/freshdir", 21, 1_048_576)
            ]
        )
        let bridge = try VolumeSnapshotBridge.Summary(latest, prior: prior)

        for english in [false, true] {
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
            let view = MenuBarVolumeGrowthSectionView(
                summary: summary,
                english: english,
                onOpenMonitor: {},
                onPause: {},
                onResume: {},
                onStop: {}
            )
            .padding(14)
            .frame(width: 340, alignment: .leading)
            .environment(\.colorScheme, .light)
            .background(Color.white)

            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 360, height: 500),
                styleMask: [.titled],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            defer { window.close() }
            let host = NSHostingView(rootView: view)
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            XCTAssertFalse(window.isVisible || window.isKeyWindow)

            let recognized = try recognizeNormalizedText(in: host)
            if english {
                XCTAssertTrue(recognized.contains("diskvolumemonitor"), "英文标题未识别: \(recognized)")
                XCTAssertTrue(recognized.contains("volumenetchange"), "英文净变化未识别: \(recognized)")
                XCTAssertTrue(recognized.contains("unknown"), "英文未知状态未识别: \(recognized)")
                XCTAssertTrue(recognized.contains("alpha"), "英文增长项未识别: \(recognized)")
                XCTAssertTrue(recognized.contains("freshdir"), "英文新增项未识别: \(recognized)")
            } else {
                XCTAssertTrue(recognized.contains("磁盘卷守护"), "中文标题未识别: \(recognized)")
                XCTAssertTrue(recognized.contains("卷根净变化"), "中文净变化未识别: \(recognized)")
                XCTAssertTrue(recognized.contains("未知"), "中文未知状态未识别: \(recognized)")
                XCTAssertTrue(recognized.contains("alpha"), "中文增长项未识别: \(recognized)")
                XCTAssertTrue(recognized.contains("freshdir"), "中文新增项未识别: \(recognized)")
            }
        }
    }

    private func recognizeNormalizedText(in view: NSView) throws -> String {
        let bounds = view.bounds
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: bounds))
        view.cacheDisplay(in: bounds, to: bitmap)
        let cgImage = try XCTUnwrap(bitmap.cgImage)

        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["zh-Hans", "en-US"]
        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        try handler.perform([request])

        let observations = request.results ?? []
        let combined = observations.compactMap { $0.topCandidates(1).first?.string }.joined(separator: " ")
        return combined.filter { !$0.isWhitespace }.lowercased()
    }
}
