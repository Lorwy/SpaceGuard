import AppKit
import Foundation
import os
@testable import SpaceGuardApp
import SpaceGuardUninstaller
import SwiftUI
import XCTest

/// 仅使用注入索引和临时自建的 App 包，不访问用户活动或实际应用。
@MainActor
final class SelectedAppsUsageTests: XCTestCase {
    private typealias Reader = SelectedAppSpotlightReader
    private typealias Controller = SelectedAppsUsageController
    private let app = URL(fileURLWithPath: "/Synthetic/First.app", isDirectory: true)
    private let date = Date(timeIntervalSinceReferenceDate: 100_000)

    private nonisolated static func sample(_ id: UInt64 = 1) -> Reader.Observation {
        (.init(name: "Editor", bundleID: "example.editor", version: "1"),
         .init(volumeID: 1, fileID: id, bundleID: "example.editor"))
    }

    private func batch(_ controller: Controller) throws -> Controller.Batch {
        guard case .pending(let value) = controller.phase else { throw TestError.unexpectedPhase }
        return value
    }

    private enum TestError: Error { case unexpectedPhase }

    func testRejectWholeInvalidBatchAndRequireCurrentConfirmation() async throws {
        let calls = OSAllocatedUnfairLock(initialState: [URL]())
        let controller = Controller(reader: Reader(observe: { url in
            calls.withLock { $0.append(url) }
            return Self.sample()
        }, lookup: { _ in nil }))
        let urls = (0...10).map { URL(fileURLWithPath: "/Synthetic/\($0).app", isDirectory: true) }
        for invalid in [[], urls, [app, URL(fileURLWithPath: "/Synthetic/a.txt", isDirectory: false)],
                        [try XCTUnwrap(URL(string: "file://remote/Editor.app"))]] {
            controller.choose(invalid)
            XCTAssertEqual(controller.phase, .invalid)
        }
        controller.choose([app])
        let stale = try batch(controller)
        controller.choose([app])
        XCTAssertNil(controller.confirm(stale))
        controller.cancel()
        let ten = Array(urls.prefix(10))
        controller.choose(ten)
        let current = try batch(controller)
        XCTAssertEqual(current.urls, ten)
        XCTAssertEqual(calls.withLock { $0.count }, 0)
        let job = try XCTUnwrap(controller.confirm(current))
        XCTAssertNil(controller.confirm(current))
        await job.value
        XCTAssertEqual(calls.withLock { $0 }, ten.flatMap { [$0, $0] })
        guard case .loaded(let comparison) = controller.phase else { return XCTFail("未完成") }
        XCTAssertEqual(comparison.unknownPaths, ten.map(\.path))
        XCTAssertTrue(comparison.known.isEmpty)
    }

    func testPartialSpotlightResponseDoesNotSupplyOpenDate() {
        var values: [String: Any] = ["kMDItemPath": app.path, "kMDItemCFBundleIdentifier": "example.editor",
                                     "kMDItemLastUsedDate": date as NSDate]
        XCTAssertEqual(Reader.record(from: values)?.lastOpened, date)
        for key in values.keys {
            var incomplete = values
            incomplete.removeValue(forKey: key)
            XCTAssertNil(Reader.record(from: incomplete))
        }
        values["kMDItemLastUsedDate"] = "2020-01-01"
        XCTAssertNil(Reader.record(from: values))
    }

    func testIndexPathBundleAndBothObservationsMustAgree() {
        var reader = Reader(observe: { _ in Self.sample() }, lookup: { _ in nil })
        XCTAssertNil(reader.read(app)?.date)
        for (path, bundle) in [("/Synthetic/Other.app", "example.editor"), (app.path, "example.other")] {
            reader.lookup = { [date] _ in .init(path: path, bundleID: bundle, lastOpened: date) }
            XCTAssertNil(reader.read(app)?.date)
        }
        reader.lookup = { [date] url in .init(path: url.path, bundleID: "example.editor", lastOpened: date) }
        XCTAssertEqual(reader.read(app)?.date, date)
        let counter = OSAllocatedUnfairLock(initialState: UInt64(0))
        reader.observe = { _ in Self.sample(counter.withLock { $0 += 1; return $0 }) }
        XCTAssertNil(reader.read(app))
    }

    func testSelfCreatedCopiesSortOldestFirstAndKeepMissingFutureAndBadPackages() async throws {
        let manager = FileManager.default
        let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true).appendingPathComponent(UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: root) }
        let urls = ["New", "Old", "Missing", "Future", "Invalid"].map {
            root.appendingPathComponent($0 + ".app", isDirectory: true)
        }
        for url in urls.dropLast() {
            let contents = url.appendingPathComponent("Contents", isDirectory: true)
            try manager.createDirectory(at: contents, withIntermediateDirectories: true)
            let data = try PropertyListSerialization.data(fromPropertyList: [
                "CFBundleIdentifier": "example.editor", "CFBundleName": "Editor", "CFBundleShortVersionString": "1"
            ], format: .binary, options: 0)
            try data.write(to: contents.appendingPathComponent("Info.plist"))
        }
        let calls = OSAllocatedUnfairLock(initialState: [URL]())
        let controller = Controller(reader: Reader(lookup: { [date] url in
            calls.withLock { $0.append(url) }
            if url == urls[2] { return nil }
            let opened = url == urls[3] ? Date.distantFuture : date.addingTimeInterval(url == urls[0] ? 86_400 : 0)
            return .init(path: url.path, bundleID: "example.editor", lastOpened: opened)
        }))
        controller.choose(urls)
        let job = try XCTUnwrap(controller.confirm(batch(controller)))
        await job.value
        XCTAssertEqual(calls.withLock { $0 }, Array(urls.dropLast()))
        guard case .loaded(let result) = controller.phase else { return XCTFail("未完成") }
        XCTAssertEqual(result.known.map(\.path), [urls[1].path, urls[0].path])
        XCTAssertEqual(Set(result.unknownPaths), Set(urls.dropFirst(2).map(\.path)))
        controller.cancel()
        XCTAssertEqual(controller.phase, .idle)
    }

    func testReplacementAndCancellationIgnoreSuspendedLookup() async throws {
        for replace in [true, false] {
            let started = OSAllocatedUnfairLock(initialState: false)
            let release = DispatchSemaphore(value: 0)
            let controller = Controller(reader: Reader(observe: { _ in Self.sample() }, lookup: { [date] url in
                started.withLock { $0 = true }
                _ = release.wait(timeout: .now() + 5)
                return .init(path: url.path, bundleID: "example.editor", lastOpened: date)
            }))
            controller.choose([app])
            let job = try XCTUnwrap(controller.confirm(batch(controller)))
            for _ in 0..<200 where !started.withLock({ $0 }) {
                try await Task.sleep(for: .milliseconds(5))
            }
            XCTAssertTrue(started.withLock { $0 })
            if replace { controller.choose([app]) } else { controller.cancel() }
            let expected = controller.phase
            release.signal()
            await job.value
            XCTAssertEqual(controller.phase, expected)
        }
    }

    func testOffscreenComparisonClearsOnDeparture() async throws {
        _ = NSApplication.shared
        let controller = Controller(reader: Reader(observe: { _ in Self.sample() }, lookup: { [date] url in
            .init(path: url.path, bundleID: "example.editor", lastOpened: date)
        }))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 420),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: AnyView(SelectedAppsUsageView(controller: controller, close: {})))
        window.contentView = host
        controller.choose([app])
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(try batch(controller).urls.map(\.path), [app.path])
        let job = try XCTUnwrap(controller.confirm(batch(controller)))
        await job.value
        host.layoutSubtreeIfNeeded()
        guard case .loaded(let result) = controller.phase else { return XCTFail("未完成") }
        XCTAssertEqual(result.known.first?.state, .recordedLastOpened(date))
        host.rootView = AnyView(EmptyView())
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(controller.phase, .idle)
        XCTAssertFalse(window.isVisible)
    }
}
