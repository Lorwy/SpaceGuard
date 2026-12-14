import AppKit
import Darwin
import Foundation
@testable import SpaceGuardApp
import SpaceGuardCore
import SpaceGuardScanner
import SwiftUI
import Vision
import XCTest

#if DEBUG
@MainActor
final class DeveloperCacheCleanupTests: XCTestCase {
    private struct Sample {
        let home: URL
        let support: URL
        let root: URL
        let project: URL
        let modules: URL
        let pcm: URL
        let index: URL
        let checkout: URL
        let inventory: XcodeCacheInventory

        init() throws {
            home = URL(fileURLWithPath: "/private/tmp/SG471-" + UUID().uuidString, isDirectory: true)
            support = home.appendingPathComponent("Support")
            root = home.appendingPathComponent("Library/Developer/Xcode/DerivedData")
            modules = root.appendingPathComponent("ModuleCache.noindex")
            pcm = modules.appendingPathComponent("ABC123456/Fixture-ABCDEF12345.pcm")
            project = root.appendingPathComponent("Fixture-abcdefghijklmnopqrstuvwxyzab")
            index = project.appendingPathComponent("Index.noindex")
            checkout = project.appendingPathComponent("SourcePackages/checkouts/user.swift")
            inventory = try XCTUnwrap(XcodeCacheInventory(fixture: home, age: 0))
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
            try FileManager.default.createDirectory(at: support, withIntermediateDirectories: false)
            for file in [pcm, checkout, index.appendingPathComponent("DataStore/v5/records/AB/Fixture.swift-12345AB")] {
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data(repeating: 71, count: 16_384).write(to: file, options: .withoutOverwriting)
            }
        }
    }

    func testCandidateIsolationAndUnknownDescendants() throws {
        let f = try Sample()
        defer { try? FileManager.default.removeItem(at: f.home) }
        let rows = try f.inventory.scan()
        XCTAssertEqual(Set(rows.map(\.path)), [f.modules.path, f.index.path])
        XCTAssertTrue(rows.allSatisfy { ($0.evidence?.allocated ?? 0) >= 16_384 })
        let normalAge = try XCTUnwrap(XcodeCacheInventory(fixture: f.home))
        XCTAssertTrue(try normalAge.scan().allSatisfy { $0.evidence == nil })
        let frozen = try XCTUnwrap(rows.first { $0.path == f.modules.path }?.evidence)
        XCTAssertTrue(f.inventory.unchanged(frozen))
        try Data(repeating: 72, count: 16_384).write(to: f.pcm)
        XCTAssertFalse(f.inventory.unchanged(frozen))
        let suspicious = f.modules.appendingPathComponent("personal-file.pcm")
        try Data().write(to: suspicious, options: .withoutOverwriting)
        XCTAssertNil(try f.inventory.scan().first { $0.path == f.modules.path }?.evidence)
        try FileManager.default.removeItem(at: suspicious)
        let pointer = f.modules.appendingPathComponent("Unsafe-XCODE123.pcm")
        try FileManager.default.createSymbolicLink(at: pointer, withDestinationURL: f.checkout)
        try FileManager.default.createDirectory(at: f.index.appendingPathComponent(".git"), withIntermediateDirectories: false)
        XCTAssertTrue(try f.inventory.scan().allSatisfy { $0.evidence == nil })
        try FileManager.default.removeItem(at: pointer)
        try FileManager.default.linkItem(at: f.checkout, to: pointer)
        XCTAssertTrue(try f.inventory.scan().allSatisfy { $0.evidence == nil })
        try FileManager.default.removeItem(at: pointer)
        try FileManager.default.createDirectory(at: f.modules.appendingPathComponent("SourcePackages/checkouts"),
                                                withIntermediateDirectories: true)
        XCTAssertTrue(try f.inventory.scan().allSatisfy { $0.evidence == nil })
    }

    func testNoSelectionCancelStaleAndLedgerRefusal() async throws {
        let f = try Sample()
        defer { try? FileManager.default.removeItem(at: f.home) }
        let model = DeveloperCacheCleanupController(inventory: f.inventory, support: f.support)
        await model.scan()
        if model.phase == .busy { throw XCTSkip("Xcode 正在运行，按生产要求禁选") }
        let row = try XCTUnwrap(model.rows.first { $0.path == f.modules.path })
        XCTAssertNil(model.selection)
        model.review(row.id)
        XCTAssertNil(model.prompt)
        model.select(row.id, checked: true)
        model.review(row.id)
        let token = try XCTUnwrap(model.prompt?.manifest.id)
        model.cancel(token)
        XCTAssertNil(model.selection)
        model.select(row.id, checked: true)
        model.review(row.id)
        await model.confirm(token)
        let next = try XCTUnwrap(model.prompt?.manifest.id)
        XCTAssertNotEqual(token, next)
        try Data("changed".utf8).write(to: f.pcm)
        await model.confirm(next)
        XCTAssertEqual(model.phase, .retained)
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.pcm.path))
        try Data().write(to: f.support.appendingPathComponent("SpaceGuard-XcodeCache"), options: .withoutOverwriting)
        await model.scan()
        let index = try XCTUnwrap(model.rows.first { $0.path == f.index.path })
        model.select(index.id, checked: true)
        model.review(index.id)
        await model.confirm(try XCTUnwrap(model.prompt?.manifest.id))
        XCTAssertEqual(model.phase, .retained)
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.index.path))
    }

    func testRealSingleItemViaController() async throws {
        guard ProcessInfo.processInfo.environment["SG471_OPT_IN_DISPOSABLE_TRASH"] == "1"
        else { throw XCTSkip("仅在明确启用的一次性临时目录实测中使用系统废纸篓") }
        let f = try Sample()
        defer { try? FileManager.default.removeItem(at: f.home) }
        let model = DeveloperCacheCleanupController(inventory: f.inventory, support: f.support)
        await model.scan()
        XCTAssertEqual(model.phase, .ready)
        let selected = try XCTUnwrap(model.rows.first { $0.path == f.modules.path })
        let original = try XCTUnwrap(selected.evidence?.item.identity.fileID)
        var info = stat()
        XCTAssertEqual(lstat(f.checkout.path, &info), 0)
        let keep = info.st_ino
        model.select(selected.id, checked: true)
        model.review(selected.id)
        let prompt = try XCTUnwrap(model.prompt)
        XCTAssertEqual(prompt.manifest.items.map(\.canonicalPath), [f.modules.path])
        await model.confirm(prompt.manifest.id)
        XCTAssertEqual(model.phase, .moved)
        let target = try XCTUnwrap(model.destination)
        XCTAssertEqual(lstat(target, &info), 0)
        XCTAssertEqual(info.st_ino, original)
        XCTAssertEqual(lstat(f.modules.path, &info), -1)
        XCTAssertEqual(errno, ENOENT)
        XCTAssertEqual(lstat(f.checkout.path, &info), 0)
        XCTAssertEqual(info.st_ino, keep)
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.index.path))
        print("SG471 明确单选移动 inode=\(original)，原址不存在，未选索引保留，邻接源码 inode=\(keep) 未变")
    }

    func testSmallMainWindowShowsActualCacheEntryInBothLanguages() throws {
        _ = NSApplication.shared
        for pref in [AppLanguagePreference.zhHans, .en] {
            let locale = LocalizationController(store: InMemoryLanguagePreferenceStore(initial: pref),
                                                catalog: LocalizedCatalog.load())
            let shell = AppShellState(selectedDestination: .clean, localization: locale,
                                      fdaChecker: FDAChecker(probe: StaticFDAProbe(outcome: .unknown)))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 840, height: 560),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            let view = NSHostingView(rootView: MainWindowView(shellState: shell)
                .environment(\.colorScheme, .light).background(Color.white))
            window.contentView = view
            view.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            XCTAssertFalse(window.isVisible)
            let bits = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bits)
            let ocr = VNRecognizeTextRequest()
            ocr.recognitionLanguages = pref == .en ? ["en-US"] : ["zh-Hans", "en-US"]
            try VNImageRequestHandler(cgImage: XCTUnwrap(bits.cgImage)).perform([ocr])
            let text = (ocr.results ?? []).compactMap { $0.topCandidates(1).first?.string }
                .joined().filter { !$0.isWhitespace }.lowercased()
            XCTAssertTrue(text.contains(pref == .en ? "scanxcodecaches" : "扫描xcode缓存"), text)
        }
    }
}
#endif
