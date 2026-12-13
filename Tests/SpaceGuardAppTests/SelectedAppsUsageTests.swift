import AppKit
import Darwin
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

    func testReturnDraftDistinguishesKnownRemovalFailureAndUnknownWithoutReadingAgain() async throws {
        let peer = URL(fileURLWithPath: "/Synthetic/Backup/First.app", isDirectory: true)
        let reader = Reader(observe: { url in Self.sample(url == peer ? 2 : 1) }, lookup: { _ in nil })
        let controller = Controller(reader: reader)
        controller.choose([app, peer])
        await controller.confirm(try batch(controller))?.value
        guard case .loaded(let list) = controller.phase else { return XCTFail("比较") }
        let draft = try XCTUnwrap(controller.takeSelection(at: app.path, generation: list.generation)).draft
        let success = try XCTUnwrap(draft.restore(outcome: .movedToSystemTrash, verificationFailed: false, reader: reader))
        XCTAssertEqual(try batch(success).urls, [peer])
        XCTAssertFalse(success.requiresReselection)
        let failed = try XCTUnwrap(draft.restore(outcome: .notExecuted, verificationFailed: false, reader: reader))
        XCTAssertEqual(try batch(failed).urls, [peer])
        XCTAssertTrue(failed.requiresReselection)
        failed.cancel()
        XCTAssertFalse(failed.requiresReselection)
        XCTAssertNil(draft.restore(outcome: .unknown, verificationFailed: false, reader: reader))
    }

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

    func testAddAcrossFoldersThenRemoveReadsOnlyFinalConfirmedCopies() async throws {
        let other = URL(fileURLWithPath: "/Synthetic/Backup/First.app", isDirectory: true)
        let removed = URL(fileURLWithPath: "/Synthetic/Removed.app", isDirectory: true)
        let calls = OSAllocatedUnfairLock(initialState: [URL]())
        let controller = Controller(reader: Reader(observe: { url in
            calls.withLock { $0.append(url) }
            return Self.sample(url == other ? 2 : 1)
        }, lookup: { url in
            calls.withLock { $0.append(url) }
            return nil
        }))
        controller.choose([app, removed, app])
        let start = try batch(controller)
        XCTAssertEqual(start.urls, [app, removed])
        controller.appendSelection(nil, to: start)
        XCTAssertEqual(try batch(controller), start)
        controller.appendSelection([app, other, other], to: start)
        let added = try batch(controller)
        XCTAssertEqual(added.urls, [app, removed, other])
        controller.remove(at: 1, from: added)
        let final = try batch(controller)
        XCTAssertEqual(final.urls, [app, other])
        controller.remove(at: 0, from: start)
        controller.appendSelection([removed], to: added)
        XCTAssertEqual(try batch(controller), final)
        XCTAssertNil(controller.confirm(start))
        XCTAssertNil(controller.confirm(added))
        XCTAssertTrue(calls.withLock { $0.isEmpty })
        await controller.confirm(final)?.value
        XCTAssertEqual(calls.withLock { $0 }, [app, app, app, other, other, other])
        guard case .loaded(let comparison) = controller.phase else { return XCTFail("未加载") }
        XCTAssertEqual(comparison.copies(at: app.path)?.unknownPaths, [app.path, other.path])
    }

    func testRejectEntireAdditionAtLimitAndInvalidateEvenRestoredList() throws {
        let controller = Controller(reader: Reader(observe: { _ in
            XCTFail("未确认不能读取")
            return Self.sample()
        }, lookup: { _ in nil }))
        let urls = (0...10).map { URL(fileURLWithPath: "/Synthetic/\($0).app", isDirectory: true) }
        controller.choose(Array(urls.prefix(9)))
        let nine = try batch(controller)
        for invalid in [[urls[9], urls[10]], [urls[9], URL(fileURLWithPath: "/Synthetic/b.txt", isDirectory: false)]] {
            controller.appendSelection(invalid, to: nine)
            XCTAssertTrue(controller.additionRejected)
            XCTAssertEqual(try batch(controller), nine)
        }
        controller.appendSelection([urls[0], urls[9]], to: nine)
        XCTAssertFalse(controller.additionRejected)
        let ten = try batch(controller)
        XCTAssertEqual(ten.urls, Array(urls.prefix(10)))
        controller.remove(at: 9, from: ten)
        XCTAssertEqual(try batch(controller).urls, nine.urls)
        XCTAssertNil(controller.confirm(nine))
        controller.choose([app])
        let only = try batch(controller)
        controller.remove(at: 0, from: only)
        XCTAssertEqual(controller.phase, .idle)
        controller.appendSelection([urls[0]], to: only)
        XCTAssertNil(controller.confirm(only))
        XCTAssertEqual(controller.phase, .idle)
    }

    func testDraftPreservesByteDistinctPathsAndDiscardsStalePanelOnClear() throws {
        let controller = Controller()
        let paths = ["/Synthetic/\u{e9}.app", "/Synthetic/e\u{301}.app"]
        // fileURLWithPath 可能在构造前分解字符；用原始转义串保留两种不同的路径字节。
        let urls = try ["file:///Synthetic/%C3%A9.app", "file:///Synthetic/e%CC%81.app"].map {
            try XCTUnwrap(URL(string: $0))
        }
        XCTAssertFalse(urls[0].path.utf8.elementsEqual(urls[1].path.utf8))
        controller.choose([urls[0]])
        controller.appendSelection([urls[1]], to: try batch(controller))
        let draft = try batch(controller)
        XCTAssertEqual(draft.urls.map { Data($0.path.utf8) }, paths.map { Data($0.utf8) })
        controller.cancel()
        controller.appendSelection([app], to: draft)
        XCTAssertEqual(controller.phase, .idle)
    }

    func testReferenceSampledOnceAfterFinalObservationAcrossMidnight() async throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 8 * 3600))
        let start = try XCTUnwrap(calendar.date(from: DateComponents(
            year: 2026, month: 12, day: 12, hour: 23, minute: 59, second: 59
        )))
        let finish = start.addingTimeInterval(3)
        let urls = ["Yesterday", "During", "AtEnd", "Future", "Mismatch", "Missing"].map {
            URL(fileURLWithPath: "/Synthetic/\($0).app", isDirectory: true)
        }
        let events = OSAllocatedUnfairLock(initialState: [String]())
        let reader = Reader(observe: { url in
            guard let index = urls.firstIndex(of: url) else { throw TestError.unexpectedPhase }
            events.withLock { $0.append("observe:\(index)") }
            return Self.sample(UInt64(index + 1))
        }, lookup: { url in
            guard let index = urls.firstIndex(of: url) else { return nil }
            events.withLock { $0.append("lookup:\(index)") }
            if index == 5 { return nil }
            let elapsed: [TimeInterval] = [0, 2, 3, 4, 1]
            return .init(path: url.path, bundleID: index == 4 ? "example.other" : "example.editor",
                         lastOpened: start.addingTimeInterval(elapsed[index]))
        })
        let controller = Controller(reader: reader, reference: { [calendar] in
            events.withLock { trace in
                let completed = trace.last == "observe:5"
                trace.append("clock")
                return (completed ? finish : start, calendar)
            }
        })
        controller.choose(urls)
        let job = try XCTUnwrap(controller.confirm(batch(controller)))
        await job.value
        let reads = urls.indices.flatMap { ["observe:\($0)", "lookup:\($0)", "observe:\($0)"] }
        XCTAssertEqual(events.withLock { $0 }, reads + ["clock"])
        guard case .loaded(let comparison) = controller.phase else { return XCTFail("未完成") }
        XCTAssertEqual(comparison.known.map(\.path), urls.prefix(3).map(\.path))
        XCTAssertEqual(comparison.known.map(\.elapsedDays), [1, 0, 0])
        XCTAssertEqual(Set(comparison.unknownPaths), Set(urls.suffix(3).map(\.path)))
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

    func testPhysicalSpotlightPathRequiresTheSelectedObjectAndBothExactNames() throws {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("SG-path-\(UUID())", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let chosen = root.appendingPathComponent("Editor.app", isDirectory: true)
        let other = root.appendingPathComponent("Other.app", isDirectory: true)
        for url in [chosen, other] {
            let contents = url.appendingPathComponent("Contents", isDirectory: true)
            try fm.createDirectory(at: contents, withIntermediateDirectories: true)
            let plist = try PropertyListSerialization.data(fromPropertyList: [
                "CFBundleIdentifier": "example.editor", "CFBundleName": "Editor"
            ], format: .binary, options: 0)
            try plist.write(to: contents.appendingPathComponent("Info.plist"))
        }
        let fd = Darwin.open(chosen.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard fd >= 0 else { throw TestError.unexpectedPhase }
        defer { _ = Darwin.close(fd) }
        var bytes = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        let status = bytes.withUnsafeMutableBufferPointer { buffer -> Int32 in
            guard let base = buffer.baseAddress else { return -1 }
            return fcntl(fd, F_GETPATH_NOFIRMLINK, base)
        }
        guard status == 0 else { throw TestError.unexpectedPhase }
        let physical = try XCTUnwrap(bytes.withUnsafeBufferPointer { $0.baseAddress.flatMap { String(validatingCString: $0) } })
        guard !physical.utf8.elementsEqual(chosen.path.utf8) else {
            throw XCTSkip("该临时卷上的逻辑路径与物理路径相同，不适用双路径测试")
        }
        let record = Reader.Record(path: physical, bundleID: "example.editor", lastOpened: date, logicalPath: chosen.path)
        var reader = Reader(lookup: { _ in record })
        XCTAssertEqual(reader.read(chosen)?.date, date)
        XCTAssertNil(reader.read(other)?.date)
        for (indexed, logical, bundle) in [
            (physical + "x", chosen.path, "example.editor"),
            (physical, nil, "example.editor"),
            (physical, other.path, "example.editor"),
            (physical, chosen.path, "example.Editor"),
            (physical.lowercased(), chosen.path, "example.editor")
        ] {
            reader.lookup = { [date] _ in .init(path: indexed, bundleID: bundle, lastOpened: date, logicalPath: logical) }
            XCTAssertNil(reader.read(chosen)?.date)
        }
        let wrongCopy = try PosixScopedSignalRoot.observeSelectedLocalApp(at: other)
        let wrongIdentity = Reader(observe: { _ in wrongCopy }, lookup: { _ in record })
        XCTAssertNil(wrongIdentity.read(chosen)?.date)

        let link = root.appendingPathComponent("Alias.app", isDirectory: true)
        try fm.createSymbolicLink(at: link, withDestinationURL: chosen)
        XCTAssertNil(Reader(lookup: { _ in record }).read(link))
        let replaced = Reader(lookup: { _ in
            do {
                try FileManager.default.moveItem(at: chosen, to: root.appendingPathComponent("Old.app"))
                try FileManager.default.moveItem(at: other, to: chosen)
            } catch { XCTFail("替换合成应用失败：\(error)") }
            return record
        })
        XCTAssertNil(replaced.read(chosen))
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

    func testDifferentSelectedCopiesRetainVerifiedInfoEvenWithoutDateAndClearOnReselection() async throws {
        _ = NSApplication.shared
        let second = URL(fileURLWithPath: "/Synthetic/Second.app", isDirectory: true)
        let calls = OSAllocatedUnfairLock(initialState: [URL]())
        let reader = Reader(observe: { url in
            if url == second {
                return (.init(name: "Editor", bundleID: "example.editor", version: nil),
                        .init(volumeID: 2, fileID: 1, bundleID: "example.editor"))
            }
            return Self.sample()
        }, lookup: { [date] url in
            calls.withLock { $0.append(url) }
            if url == second { return nil }
            return .init(path: url.path, bundleID: "example.editor", lastOpened: date)
        })
        for english in [false, true] {
            let controller = Controller(reader: reader)
            let view = SelectedAppsUsageView(controller: controller, close: {})
                .environment(\.locale, Locale(identifier: english ? "en" : "zh-Hans"))
            let host = NSHostingView(rootView: view)
            host.frame = NSRect(x: 0, y: 0, width: 500, height: 700)
            controller.choose([app, second])
            let pending = try batch(controller)
            await controller.confirm(pending)?.value
            host.layoutSubtreeIfNeeded()
            XCTAssertNil(host.window)
            guard case .loaded(let result) = controller.phase else { return XCTFail("未完成") }
            XCTAssertEqual(result.known.map(\.path), [app.path])
            XCTAssertEqual(result.unknownPaths, [second.path])
            let firstInfo = try XCTUnwrap(result.details(at: app.path))
            let secondInfo = try XCTUnwrap(result.details(at: second.path))
            XCTAssertEqual(firstInfo.version, "1")
            XCTAssertEqual(secondInfo.versionText(isEnglish: english), english ? "Unknown" : "未知")
            XCTAssertEqual(secondInfo.installation.displayName, "Editor")
            XCTAssertEqual(secondInfo.installation.installation.bundleID, "example.editor")
            for item in [firstInfo, secondInfo] {
                XCTAssertTrue(item.hasAnotherCopy)
                let warning = try XCTUnwrap(item.notice(isEnglish: english))
                XCTAssertTrue(warning.contains(english ? "selected copy" : "本次所选"))
                XCTAssertTrue(warning.contains(english ? "unverified" : "归属未核实"))
            }
            controller.choose([second])
            XCTAssertNil(controller.confirm(pending))
            await controller.confirm(try batch(controller))?.value
            host.layoutSubtreeIfNeeded()
            guard case .loaded(let replacement) = controller.phase else { return XCTFail("未替换") }
            XCTAssertNil(replacement.details(at: app.path))
            let item = try XCTUnwrap(replacement.details(at: second.path))
            XCTAssertNil(item.notice(isEnglish: english))
            XCTAssertTrue(replacement.known.isEmpty)
        }
        XCTAssertEqual(calls.withLock { $0 }, [app, second, second, app, second, second])
    }

    func testAliasesConflictsAndByteDistinctIdentifiersDoNotCreateWarnings() throws {
        let second = URL(fileURLWithPath: "/Synthetic/Alias.app", isDirectory: true)
        func result(_ url: URL, _ file: UInt64, _ bundle: String) -> Reader.Result {
            .init(installation: .init(installation: .init(volumeID: 1, fileID: file, bundleID: bundle),
                                      displayName: "Editor", path: url.path), version: "3", date: date)
        }
        let first = result(app, 1, "example.é")
        for other in [result(second, 1, "example.é"), result(second, 2, "example.e\u{301}"),
                      result(second, 3, "other"), result(second, 0, "example.é"), nil] {
            let comparison = Controller.Comparison([(app, first), (second, other)], now: date, calendar: .current)
            let info = try XCTUnwrap(comparison.details(at: app.path))
            XCTAssertFalse(info.hasAnotherCopy)
            XCTAssertNil(comparison.details(at: second.path)?.notice(isEnglish: false))
            if other?.installation.installation.fileID == 1 {
                XCTAssertTrue(comparison.known.isEmpty)
                XCTAssertEqual(comparison.details(at: second.path)?.version, "3")
            }
        }
        let conflict = Controller.Comparison([(app, first), (app, result(app, 2, "example.é"))],
                                             now: date, calendar: .current)
        XCTAssertNil(conflict.details(at: app.path))
        XCTAssertTrue(conflict.known.isEmpty)
    }

    func testChangedVersionOrNameCannotSupplyBasicInfo() {
        for changeVersion in [true, false] {
            let observed = OSAllocatedUnfairLock(initialState: false)
            let reader = Reader(observe: { _ in
                let first = observed.withLock { state in defer { state = true }; return !state }
                let sample = Self.sample()
                if first { return sample }
                return (.init(name: changeVersion ? "Editor" : "Other", bundleID: "example.editor",
                              version: changeVersion ? "2" : "1"), sample.installation)
            }, lookup: { _ in nil })
            XCTAssertNil(reader.read(app))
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

    func testCaseOnlyBundleIDConflictShowsBilingualNoticeWithoutMergingOrRewriting() async throws {
        _ = NSApplication.shared
        let upperURL = URL(fileURLWithPath: "/Synthetic/Upper.app", isDirectory: true)
        let lowerURL = URL(fileURLWithPath: "/Synthetic/Lower.app", isDirectory: true)
        let duplicateUpperURL = URL(fileURLWithPath: "/Synthetic/UpperCopy.app", isDirectory: true)
        let calls = OSAllocatedUnfairLock(initialState: [URL]())
        let reader = Reader(observe: { url in
            if url == upperURL {
                return (.init(name: "Editor", bundleID: "com.example.Editor", version: "1.0"),
                        .init(volumeID: 1, fileID: 101, bundleID: "com.example.Editor"))
            }
            if url == lowerURL {
                return (.init(name: "Editor", bundleID: "com.example.editor", version: "2.0"),
                        .init(volumeID: 1, fileID: 102, bundleID: "com.example.editor"))
            }
            return (.init(name: "Editor", bundleID: "com.example.Editor", version: "1.5"),
                    .init(volumeID: 1, fileID: 103, bundleID: "com.example.Editor"))
        }, lookup: { [date] url in
            calls.withLock { $0.append(url) }
            if url == lowerURL { return nil }
            let id = url == upperURL ? "com.example.Editor" : "com.example.Editor"
            return .init(path: url.path, bundleID: id, lastOpened: date)
        })

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 540, height: 640),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }

        for english in [false, true] {
            let controller = Controller(reader: reader)
            let view = SelectedAppsUsageView(controller: controller, close: {})
                .environment(\.locale, Locale(identifier: english ? "en" : "zh-Hans"))
            let host = NSHostingView(rootView: AnyView(view))
            window.contentView = host

            // 1. 两个仅大小写不同的独立有效副本：分别保留原字段，互不合并或串日期
            controller.choose([upperURL, lowerURL])
            await controller.confirm(try batch(controller))?.value
            host.layoutSubtreeIfNeeded()
            XCTAssertFalse(window.isVisible || window.isKeyWindow)
            guard case .loaded(let pair) = controller.phase else { return XCTFail("未完成") }
            XCTAssertEqual(pair.known.map(\.path), [upperURL.path])
            XCTAssertEqual(pair.unknownPaths, [lowerURL.path])
            let upperDetails = try XCTUnwrap(pair.details(at: upperURL.path))
            let lowerDetails = try XCTUnwrap(pair.details(at: lowerURL.path))
            XCTAssertEqual(upperDetails.installation.installation.bundleID, "com.example.Editor")
            XCTAssertEqual(lowerDetails.installation.installation.bundleID, "com.example.editor")
            XCTAssertEqual(upperDetails.version, "1.0")
            XCTAssertEqual(lowerDetails.version, "2.0")
            for item in [upperDetails, lowerDetails] {
                XCTAssertFalse(item.hasAnotherCopy)
                XCTAssertNil(item.notice(isEnglish: english))
                XCTAssertTrue(item.hasCaseDifferentCopy)
                let warning = try XCTUnwrap(item.caseConflictNotice(isEnglish: english))
                XCTAssertTrue(warning.contains(english ? "letter case" : "大小写不同"))
                XCTAssertTrue(warning.contains(english ? "unverified" : "未核实"))
                XCTAssertFalse(warning.lowercased().contains("deletable"))
                XCTAssertFalse(warning.contains("可删"))
            }

            // 2. 混合 3 个 App（两个精确相同 + 一个仅大小写不同）：两种提醒独立共存不覆盖
            controller.choose([upperURL, duplicateUpperURL, lowerURL])
            await controller.confirm(try batch(controller))?.value
            host.layoutSubtreeIfNeeded()
            guard case .loaded(let mixed) = controller.phase else { return XCTFail("未完成") }
            let mixedUpper = try XCTUnwrap(mixed.details(at: upperURL.path))
            let mixedLower = try XCTUnwrap(mixed.details(at: lowerURL.path))
            XCTAssertTrue(mixedUpper.hasAnotherCopy)
            XCTAssertTrue(mixedUpper.hasCaseDifferentCopy)
            XCTAssertNotNil(mixedUpper.notice(isEnglish: english))
            XCTAssertNotNil(mixedUpper.caseConflictNotice(isEnglish: english))
            XCTAssertFalse(mixedLower.hasAnotherCopy)
            XCTAssertTrue(mixedLower.hasCaseDifferentCopy)

            // 3. 重选单 App 与离页清理后旧提醒彻底消失
            controller.choose([lowerURL])
            await controller.confirm(try batch(controller))?.value
            guard case .loaded(let single) = controller.phase else { return XCTFail("未完成") }
            let solo = try XCTUnwrap(single.details(at: lowerURL.path))
            XCTAssertFalse(solo.hasCaseDifferentCopy)
            XCTAssertNil(solo.caseConflictNotice(isEnglish: english))

            host.rootView = AnyView(EmptyView())
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(60))
            XCTAssertEqual(controller.phase, .idle)
        }
        XCTAssertEqual(calls.withLock { $0.count }, 12)
    }

    func testOffscreenFocusAcrossGroupsRestoresOrderAndRejectsOldActions() async throws {
        _ = NSApplication.shared
        let urls = ["Recent", "Other", "Oldest", "NoDate"].map {
            URL(fileURLWithPath: "/Synthetic/\($0).app", isDirectory: true)
        }
        let ids = ["com.Editor", "other.editor", "com.Editor", "com.editor"]
        let reads = OSAllocatedUnfairLock(initialState: 0)
        let reader = Reader(observe: { url in
            guard let i = urls.firstIndex(of: url) else { throw TestError.unexpectedPhase }
            reads.withLock { $0 += 1 }
            return (.init(name: "Editor", bundleID: ids[i], version: "v\(i)"),
                    .init(volumeID: 1, fileID: UInt64(i + 1), bundleID: ids[i]))
        }, lookup: { [date] url in
            reads.withLock { $0 += 1 }
            guard let i = urls.firstIndex(of: url), i != 3 else { return nil }
            return .init(path: url.path, bundleID: ids[i], lastOpened: date.addingTimeInterval(-Double(i)))
        })
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 540, height: 650),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        for language in ["zh-Hans", "en"] {
            let controller = Controller(reader: reader)
            let view = SelectedAppsUsageView(controller: controller, close: {})
                .environment(\.locale, Locale(identifier: language))
            let host = NSHostingView(rootView: AnyView(view))
            window.contentView = host
            controller.choose([urls[0]])
            window.layoutIfNeeded()
            controller.appendSelection(Array(urls.dropFirst()), to: try batch(controller))
            window.layoutIfNeeded()
            await controller.confirm(try batch(controller))?.value
            window.layoutIfNeeded()
            guard case .loaded(let original) = controller.phase else { return XCTFail("未加载") }
            let generation = original.generation
            XCTAssertEqual(original.known.map(\.path), [urls[2].path, urls[1].path, urls[0].path])
            let count = reads.withLock { $0 }
            XCTAssertNil(original.copies(at: urls[1].path))
            controller.showCopies(at: urls[1].path, generation: generation)
            XCTAssertNil(controller.focused)
            for i in [0, 2, 3] {
                controller.showCopies(at: urls[i].path, generation: generation)
                window.layoutIfNeeded()
                let group = try XCTUnwrap(controller.focused)
                XCTAssertEqual(group.known, original.known.filter { $0.path != urls[1].path })
                XCTAssertEqual(group.unknownPaths, [urls[3].path])
                XCTAssertNil(group.details(at: urls[1].path))
                for j in [0, 2, 3] {
                    let details = try XCTUnwrap(group.details(at: urls[j].path))
                    XCTAssertEqual(details.version, "v\(j)")
                    XCTAssertEqual(details.installation.installation.bundleID, ids[j])
                    XCTAssertEqual(details.installation.path, urls[j].path)
                }
                controller.showAll(generation: generation)
                XCTAssertNil(controller.focused)
                XCTAssertEqual(controller.phase, .loaded(original))
            }
            XCTAssertEqual(count, reads.withLock { $0 })
            controller.showCopies(at: urls[0].path, generation: generation)
            controller.choose(urls)
            XCTAssertNil(controller.focused)
            await controller.confirm(try batch(controller))?.value
            controller.showCopies(at: urls[0].path, generation: generation)
            XCTAssertNil(controller.focused)
            guard case .loaded(let next) = controller.phase else { return XCTFail("未替换") }
            controller.showCopies(at: urls[3].path, generation: next.generation)
            controller.showAll(generation: generation)
            XCTAssertNotNil(controller.focused)
            host.rootView = AnyView(EmptyView())
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(80))
            XCTAssertEqual(controller.phase, .idle)
            XCTAssertNil(controller.focused)
            XCTAssertFalse(window.isVisible)
        }
        XCTAssertEqual(reads.withLock { $0 }, 48)
    }

    func testFocusKeepsExactAliasWithoutBorrowingDateOrNormalizingPath() throws {
        let composed = URL(fileURLWithPath: "/Synthetic/é.app", isDirectory: true)
        let alias = URL(fileURLWithPath: "/Synthetic/Alias.app", isDirectory: true)
        let other = URL(fileURLWithPath: "/Synthetic/Other.app", isDirectory: true)
        func row(_ url: URL, _ file: UInt64, _ id: String = "com.Editor") -> (URL, Reader.Result?) {
            (url, .init(installation: .init(installation: .init(volumeID: 1, fileID: file, bundleID: id),
                                           displayName: "Editor", path: url.path), version: "1", date: date))
        }
        let aliases = [row(composed, 1), row(alias, 1)]
        func compare(_ rows: [(URL, Reader.Result?)]) -> Controller.Comparison {
            .init(rows, now: date, calendar: .current)
        }
        XCTAssertNil(compare(aliases).copies(at: composed.path))
        let original = compare(aliases + [row(other, 2)])
        for url in [composed, alias] {
            let group = try XCTUnwrap(original.copies(at: url.path))
            XCTAssertEqual(group.unknownPaths, [url.path])
            XCTAssertEqual(group.known.map(\.path), [other.path])
        }
        // URL 可能自行分解组合字符，以该设备实际返回的 UTF-8 选择另一种等价拼写。
        let raw = composed.path
        let nfc = raw.precomposedStringWithCanonicalMapping
        let alternate = raw.utf8.elementsEqual(nfc.utf8) ? raw.decomposedStringWithCanonicalMapping : nfc
        XCTAssertEqual(raw, alternate)
        XCTAssertFalse(raw.utf8.elementsEqual(alternate.utf8))
        XCTAssertNil(original.copies(at: alternate))
        XCTAssertNil(compare([row(app, 1, "bad_id"), row(other, 2, "bad_id")]).copies(at: app.path))
        XCTAssertNil(compare([row(app, 1), (other, row(alias, 2).1)]).copies(at: app.path))
    }

    func testCaseConflictIgnoresAliasesDuplicatesInvalidIDsAndNonASCII() throws {
        let firstURL = URL(fileURLWithPath: "/Synthetic/First.app", isDirectory: true)
        let secondURL = URL(fileURLWithPath: "/Synthetic/Second.app", isDirectory: true)
        func result(_ url: URL, volume: UInt64 = 1, file: UInt64, _ bundle: String) -> Reader.Result {
            .init(
                installation: .init(
                    installation: .init(volumeID: volume, fileID: file, bundleID: bundle),
                    displayName: "Editor",
                    path: url.path
                ),
                version: "1",
                date: date
            )
        }

        // 别名（同对象不同路径）、无效身份、nil、不同 ID 均不触发大小写冲突
        let validLower = result(firstURL, file: 1, "com.example.editor")
        let nonTriggerOthers: [Reader.Result?] = [
            result(secondURL, file: 1, "com.example.Editor"),
            result(secondURL, volume: 0, file: 2, "com.example.Editor"),
            result(secondURL, file: 0, "com.example.Editor"),
            nil,
            result(secondURL, file: 2, "com.example.Viewer")
        ]
        for other in nonTriggerOthers {
            let comparison = Controller.Comparison([(firstURL, validLower), (secondURL, other)], now: date, calendar: .current)
            if other?.installation.installation.fileID == 1 {
                // 同一物理对象标识冲突会被既有护栏整体排除，双方均无详情与提醒。
                XCTAssertNil(comparison.details(at: firstURL.path))
                XCTAssertNil(comparison.details(at: secondURL.path))
            } else {
                XCTAssertEqual(comparison.details(at: firstURL.path)?.hasCaseDifferentCopy, false)
                XCTAssertNil(comparison.details(at: secondURL.path)?.caseConflictNotice(isEnglish: false))
            }
        }

        // 重复选择同一路径同样不触发大小写冲突
        let dupPath = Controller.Comparison(
            [(firstURL, validLower), (firstURL, result(firstURL, file: 2, "com.example.Editor"))],
            now: date,
            calendar: .current
        )
        XCTAssertNil(dupPath.details(at: firstURL.path))

        // 非 ASCII 大小写与非法 ASCII 标识（_、首尾 .、连续 ..、/、空格）均不触发大小写冲突
        let invalidPairs: [(String, String)] = [
            ("com.example.é", "com.example.É"),
            ("com.example.my_app", "com.example.MY_APP"),
            (".com.example.app", ".com.example.APP"),
            ("com.example.app.", "com.example.APP."),
            ("com..example.app", "com..example.APP"),
            ("com/example.app", "com/example.APP"),
            ("com.example app", "com.example APP")
        ]
        for (a, b) in invalidPairs {
            let comparison = Controller.Comparison(
                [(firstURL, result(firstURL, file: 10, a)), (secondURL, result(secondURL, file: 11, b))],
                now: date,
                calendar: .current
            )
            XCTAssertEqual(comparison.details(at: firstURL.path)?.hasCaseDifferentCopy, false, "不应触发: \(a) vs \(b)")
            XCTAssertEqual(comparison.details(at: secondURL.path)?.hasCaseDifferentCopy, false, "不应触发: \(a) vs \(b)")
        }
    }
}
