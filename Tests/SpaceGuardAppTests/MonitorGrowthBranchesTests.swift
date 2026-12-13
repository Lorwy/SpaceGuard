import AppKit
import Darwin
import SpaceGuardCore
@testable import SpaceGuardStorage
import SwiftUI
import Vision
import XCTest
@testable import SpaceGuardApp

@MainActor
final class MonitorGrowthBranchesTests: XCTestCase {
    private typealias Item = (name: String, file: UInt64, bytes: Int64?)

    private func comparison(_ first: [Item], _ second: [Item], missing: Int64 = 0) -> ScanSnapshotHistoryRead {
        let volume = UUID()
        func batch(_ id: Int64, _ items: [Item]) -> ScanSnapshotBatch {
            let date = Date(timeIntervalSince1970: 1_800_000_000 + Double(id))
            let root = FileIdentity(volumeID: 1, fileID: 1)
            let all: [Item] = [("", 1, 500_000)] + items
            let directories = all.map { item in
                ScanSnapshotDirectory(path: "/" + item.name, identity: .init(volumeID: 1, fileID: item.file))
            }
            return .init(
                scan: .init(id: id, rootPath: "/", volumeUUID: volume, startedAt: date, finishedAt: date,
                            inaccessibleCount: missing, status: .completed),
                coverage: .init(volumeUUID: volume, rootIdentity: root, rootAllocatedBytes: 500_000,
                                minimumAllocatedBytes: 0, directoryCount: all.count),
                directories: directories,
                snapshots: zip(directories, all).compactMap { directory, item -> DirectorySnapshot? in
                    guard let size = item.bytes else { return nil }
                    return .init(identity: directory.identity, path: directory.path, capturedAt: date,
                                 allocatedBytes: size, fileCount: 1)
                }
            )
        }
        return .comparison(current: batch(2, second), baseline: batch(1, first), actualSpan: 1)
    }

    func testPositiveChildrenDoNotInventParentGrowthOrInferZeroFromTruncatedDecreases() throws {
        let drops: [Item] = (10...16).map { ("loss\($0)", UInt64($0), 500) }
        let before: [Item] = [
            ("flat", 2, 100), ("down", 3, 101), ("swap", 4, 100), ("missing", 5, nil),
            ("flat/a", 6, 5), ("down/a", 7, 5), ("swap/a", 8, 5), ("missing/a", 9, 5)
        ] + drops
        let after: [Item] = [
            ("flat", 2, 100), ("down", 3, 100), ("swap", 40, 200), ("missing", 5, 200),
            ("flat/a", 6, 15), ("down/a", 7, 15), ("swap/a", 8, 15), ("missing/a", 9, 15),
            ("later", 99, 400)
        ] + drops.map { ($0.name, $0.file, 1) }
        let result = try XCTUnwrap(MonitorGrowthBranches(comparison(before, after)))
        XCTAssertTrue(result.growing.isEmpty)
        XCTAssertEqual(result.excluded, 3)
        XCTAssertEqual(result.other.map(\.name), ["down", "flat", "missing", "swap"])
        XCTAssertEqual(result.other.map(\.net), [-1, 0, nil, nil])
        XCTAssertEqual(result.other.compactMap { $0.descendants.first?.deltaBytes }, [10, 10, 10, 10])
        XCTAssertNil(MonitorGrowthBranches(comparison(before, after, missing: 1)))
        XCTAssertNil(MonitorGrowthBranches(nil))
    }

    func testAbsentParentAndOneSidedEvidenceDoNotBecomeMeasuredBranches() throws {
        let before: [Item] = [("absent/leaf", 3, 1), ("steady", 4, 0)]
        let after: [Item] = [("absent/leaf", 3, 3), ("steady", 4, 0), ("later", 5, 999)]
        let value = try XCTUnwrap(MonitorGrowthBranches(comparison(before, after)))
        XCTAssertTrue(value.growing.isEmpty)
        XCTAssertEqual(value.other.map(\.name), ["absent"])
        XCTAssertNil(value.other.first?.net)
        XCTAssertEqual(value.other.first?.descendants.first?.deltaBytes, 2)
        let onlyLater = try XCTUnwrap(MonitorGrowthBranches(comparison([("steady", 4, 0)], after)))
        XCTAssertTrue(onlyLater.growing.isEmpty && onlyLater.other.isEmpty)
        XCTAssertEqual(onlyLater.excluded, 2)
    }

    func testByteDistinctTiesLimitsAndHiddenPositiveBranchesNeverLeakIntoOther() throws {
        let names = ["A", "e\u{301}", "é", "À", "Z", "x", "y"]
        var before: [Item] = names.enumerated().map { ($0.element, UInt64($0.offset + 2), 0) }
        var after: [Item] = before.map { ($0.name, $0.file, 200) }
        for index in 0..<12 {
            for (prefix, id) in [("A", 20), ("é", 40)] {
                let path = "\(prefix)/\(index)"
                before.append((path, UInt64(id + index), 0))
                after.append((path, UInt64(id + index), 10))
            }
        }
        let result = try XCTUnwrap(MonitorGrowthBranches(comparison(before, after)))
        XCTAssertEqual(result.growing.map(\.id), ["A", "e\u{301}", "Z", "x", "y"].map { Data(("/" + $0).utf8) }.sorted {
            $0.lexicographicallyPrecedes($1)
        })
        XCTAssertEqual(result.growing.first?.descendantCount, 12)
        XCTAssertEqual(result.growing.first?.descendants.count, 10)
        XCTAssertTrue(result.other.isEmpty)
    }

    func testRealDeepChangesAcrossResumeOnProductionPage() async throws {
        _ = NSApplication.shared
        let fm = FileManager.default
        let canonical = try XCTUnwrap(realpath(fm.temporaryDirectory.path, nil))
        defer { free(canonical) }
        let base = URL(fileURLWithPath: String(cString: canonical)).appendingPathComponent("branches-\(UUID())")
        let root = base.appendingPathComponent("watch")
        let support = base.appendingPathComponent("support")
        let leaf = "Projects/a/build/debug/cache"
        for folder in [leaf, "Downloads", "Mixed/grow", "Offline"] {
            try fm.createDirectory(at: root.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        defer { try? fm.removeItem(at: base) }
        try fm.createDirectory(at: support, withIntermediateDirectories: false)
        func write(_ path: String, _ mib: Int) throws -> Int64 {
            let target = root.appendingPathComponent(path)
            try Data(repeating: 0x54, count: mib << 20).write(to: target)
            var info = stat()
            XCTAssertEqual(lstat(target.path, &info), 0)
            XCTAssertGreaterThan(info.st_blocks, 0)
            return Int64(info.st_blocks) * 512
        }
        let old = try write("Mixed/old", 8)
        do {
            let first = SelectedDirectoryMonitor(support: support, gate: GrowthHistoryCommitGate())
            await first.select(root)
            XCTAssertEqual(first.phase, .selected)
            first.setRememberOnNextLaunch(true)
            first.start()
            try await waitUntil(first) { first.phase == .watching }
        }
        let offline = try write("Offline/big", 20)
        try await Task.sleep(for: .milliseconds(1100))
        let monitor = SelectedDirectoryMonitor(support: support, gate: GrowthHistoryCommitGate())
        defer { monitor.stop() }
        await monitor.resumeIfRemembered()
        try await waitUntil(monitor) { monitor.phase == .watching }
        XCTAssertEqual(MonitorGrowthBranches(monitor.interruptionGap?.comparison)?.growing.first?.net, offline)
        XCTAssertNil(MonitorGrowthBranches(monitor.comparison))
        let deep = try write(leaf + "/large", 16)
        let independent = try write("Downloads/file", 4)
        let inner = try write("Mixed/grow/file", 2)
        try fm.moveItem(at: root.appendingPathComponent("Mixed/old"), to: base.appendingPathComponent("old"))
        try await waitUntil(monitor) { monitor.latest?.coverage.rootAllocatedBytes == offline + deep + independent + inner }
        let projection = try XCTUnwrap(MonitorGrowthBranches(monitor.comparison))
        XCTAssertEqual(projection.growing.map(\.name), ["Projects", "Downloads"])
        XCTAssertEqual(projection.growing.map(\.net), [deep, independent])
        let project = try XCTUnwrap(projection.growing.first)
        XCTAssertEqual(project.descendants.last?.path, leaf)
        XCTAssertEqual(project.descendants.map(\.deltaBytes), Array(repeating: deep, count: 4))
        XCTAssertEqual(projection.other.map(\.name), ["Mixed"])
        let mixed = try XCTUnwrap(projection.other.first)
        XCTAssertEqual(mixed.net, inner - old)
        XCTAssertEqual(mixed.descendants.map(\.deltaBytes), [inner])
        print("branches-live: Projects=\(deep), Downloads=\(independent), Mixed=\(inner - old), child=\(inner), gap=\(offline)")
        for english in [false, true] {
            let page = SelectedDirectoryMonitorView(monitor: monitor, english: english,
                                                    expandedBranches: [project.id, mixed.id])
            let text = try render(page, english: english)
            XCTAssertTrue(text.contains(english ? "netgrowth" : "一级目录净增长"), text)
            XCTAssertTrue(text.contains("downloads"), text)
            XCTAssertTrue(text.contains("projects/a/build/debug/cache"), text)
            XCTAssertTrue(text.contains("mixed/grow"), text)
            let inflated = GrowthDiffViewModel.formatDeltaBytes(deep * 5).filter { !$0.isWhitespace }.lowercased()
            XCTAssertFalse(text.contains(inflated), text)
        }
    }

    private func waitUntil(_ monitor: SelectedDirectoryMonitor, _ condition: () -> Bool) async throws {
        let limit = ContinuousClock.now + .seconds(15)
        while !condition() && ContinuousClock.now < limit {
            try await Task.sleep(for: .milliseconds(50))
        }
        guard condition() else {
            XCTFail("等待快照超时，阶段：\(monitor.phase)")
            throw CocoaError(.fileReadUnknown)
        }
    }

    /// 只识别离屏视图，不读取桌面或抢占用户前台。
    private func render(_ view: SelectedDirectoryMonitorView, english: Bool) throws -> String {
        let host = NSHostingView(rootView: view.environment(\.colorScheme, .light).background(Color.white))
        let rect = NSRect(x: 0, y: 0, width: 940, height: 1600)
        let window = NSWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.contentView = nil; window.close() }
        window.contentView = host
        host.frame = rect
        host.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        XCTAssertFalse(window.isVisible)
        // 固定高分辨率渲染；不依赖当前显示器缩放或字典纠正文件名。
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(rect.width * 3), pixelsHigh: Int(rect.height * 3),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        bitmap.size = rect.size
        host.cacheDisplay(in: host.bounds, to: bitmap)
        // 路径是拉丁字符；中文识别器可能把 build 识别成 buid。对同一帧分别识别标题和路径。
        let image = try XCTUnwrap(bitmap.cgImage)
        var lines: [String] = []
        for language in english ? ["en-US"] : ["zh-Hans", "en-US"] {
            let ocr = VNRecognizeTextRequest()
            ocr.usesLanguageCorrection = false
            ocr.recognitionLanguages = [language]
            try VNImageRequestHandler(cgImage: image).perform([ocr])
            lines += (ocr.results ?? []).compactMap { $0.topCandidates(1).first?.string }
        }
        return lines.joined().filter { !$0.isWhitespace }.lowercased()
    }
}
