import AppKit
import Darwin
import Foundation
@testable import SpaceGuardApp
@testable import SpaceGuardUninstaller
import SwiftUI
import Vision
import XCTest

@MainActor
final class InstalledAppsUninstallPageTests: XCTestCase {
    func testListControllerLoadsClassifiesFiltersSortsAndRemovesItem() async throws {
        let fixture = try makeSyntheticAppsFixture()
        defer { try? FileManager.default.removeItem(at: fixture.base) }

        let now = Date(timeIntervalSince1970: 1_765_000_000)
        let oldestDate = now.addingTimeInterval(-86_400 * 10)
        let recentDate = now.addingTimeInterval(-86_400 * 2)

        let controller = InstalledAppsListController(
            catalog: LocalInstalledAppCatalog(roots: [fixture.systemRoot, fixture.userRoot]),
            spotlightReader: SelectedAppSpotlightReader(lookup: { url in
                if url == fixture.oldApp {
                    return .init(path: url.path, bundleID: "com.example.old", lastOpened: oldestDate)
                }
                if url == fixture.recentApp {
                    return .init(path: url.path, bundleID: "com.example.Editor", lastOpened: recentDate)
                }
                if url == fixture.runningApp {
                    return .init(path: url.path, bundleID: "com.example.running", lastOpened: oldestDate.addingTimeInterval(-86_400))
                }
                return nil
            }),
            runningBundleIDsProvider: { ["com.example.running"] },
            currentBundleID: "com.lorwy.SpaceGuard",
            currentBundlePath: nil,
            referenceDate: { (now, Calendar(identifier: .gregorian)) }
        )

        XCTAssertEqual(controller.phase, .idle)
        await controller.loadIfNeeded()?.value
        XCTAssertEqual(controller.phase, .loaded)
        XCTAssertEqual(controller.items.count, 5)

        // 验证保护态与运行态分类
        let byPath = Dictionary(uniqueKeysWithValues: controller.items.map { ($0.entry.path, $0) })
        XCTAssertTrue(try XCTUnwrap(byPath[fixture.appleApp.path]).isSystemProtected)
        XCTAssertFalse(try XCTUnwrap(byPath[fixture.appleApp.path]).isUninstallEligible)
        XCTAssertTrue(try XCTUnwrap(byPath[fixture.runningApp.path]).isRunning)
        XCTAssertFalse(try XCTUnwrap(byPath[fixture.runningApp.path]).isUninstallEligible)
        XCTAssertTrue(try XCTUnwrap(byPath[fixture.oldApp.path]).isUninstallEligible)

        // 验证仅大小写不同的 Bundle ID 多副本提示
        XCTAssertTrue(try XCTUnwrap(byPath[fixture.recentApp.path]).hasCaseOnlyDuplicateBundleID)
        XCTAssertTrue(try XCTUnwrap(byPath[fixture.caseCopyApp.path]).hasCaseOnlyDuplicateBundleID)

        // 最久未打开排序：已知日期升序在最前，其后运行中，未知在最后
        controller.sortMode = .leastRecentlyOpened
        let orderedPaths = controller.filteredItems.map(\.entry.path)
        XCTAssertEqual(Array(orderedPaths.prefix(3)), [
            fixture.oldApp.path,
            fixture.recentApp.path,
            fixture.runningApp.path
        ])

        // 筛选：仅可卸载与仅运行中
        controller.filterMode = .running
        XCTAssertEqual(controller.filteredItems.map(\.entry.path), [fixture.runningApp.path])
        controller.filterMode = .removable
        XCTAssertEqual(controller.filteredItems.count, 3)

        // 搜索
        controller.filterMode = .all
        controller.searchText = "com.example.old"
        XCTAssertEqual(controller.filteredItems.map(\.entry.path), [fixture.oldApp.path])
        controller.searchText = ""

        // 移除其中一个大小写冲突副本后，另一副本冲突提示自动清除
        controller.duplicateFocusBundleID = "com.example.Editor"
        controller.removeItem(atPath: fixture.caseCopyApp.path)
        XCTAssertNil(controller.duplicateFocusBundleID)
        let remainingEditor = try XCTUnwrap(controller.items.first { $0.entry.path == fixture.recentApp.path })
        XCTAssertFalse(remainingEditor.hasCaseOnlyDuplicateBundleID)
        XCTAssertEqual(controller.items.count, 4)
    }

    func testOffscreenBilingualPageAutoLoadsAndRendersExpectedTextViaVisionOCR() async throws {
        _ = NSApplication.shared
        let fixture = try makeSyntheticAppsFixture()
        defer { try? FileManager.default.removeItem(at: fixture.base) }

        for language in ["zh-Hans", "en"] {
            let controller = InstalledAppsListController(
                catalog: LocalInstalledAppCatalog(roots: [fixture.systemRoot, fixture.userRoot]),
                spotlightReader: SelectedAppSpotlightReader(lookup: { _ in nil }),
                runningBundleIDsProvider: { ["com.example.running"] },
                currentBundleID: "com.lorwy.SpaceGuard",
                currentBundlePath: nil
            )
            let page = InstalledAppsUninstallPage(catalogController: controller)
                .environment(\.locale, Locale(identifier: language))
                .environment(\.colorScheme, .light)
                .background(Color.white)

            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 960, height: 640),
                styleMask: [.titled],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            defer { window.close() }
            let host = NSHostingView(rootView: page)
            window.contentView = host

            // 等待视图触发 .task 自动加载
            await controller.loadIfNeeded()?.value
            await Task.yield()
            pumpMainRunLoop(seconds: 0.15)
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            XCTAssertFalse(window.isVisible || window.isKeyWindow)

            let recognized = try recognizeNormalizedText(in: host)
            if language == "zh-Hans" {
                XCTAssertTrue(recognized.contains("已安装应用"), "OCR 未识别到中文标题: \(recognized)")
                XCTAssertTrue(recognized.contains("editorlower"), "OCR 未识别到自动加载的应用名: \(recognized)")
                XCTAssertTrue(recognized.contains("liveworker"), "OCR 未识别到运行中应用名: \(recognized)")
            } else {
                XCTAssertTrue(recognized.contains("installedapps"), "OCR 未识别到英文标题: \(recognized)")
                XCTAssertTrue(recognized.contains("editorlower"), "OCR 未识别到自动加载的应用名: \(recognized)")
                XCTAssertTrue(recognized.contains("liveworker"), "OCR 未识别到运行中应用名: \(recognized)")
            }
        }
    }

    func testCatalogSelectionRejectsReplacedCopyAtSamePathAndBlocksUninstall() async throws {
        let fixture = try makeSyntheticAppsFixture()
        defer { try? FileManager.default.removeItem(at: fixture.base) }

        let controller = InstalledAppsListController(
            catalog: LocalInstalledAppCatalog(roots: [fixture.systemRoot]),
            spotlightReader: SelectedAppSpotlightReader(lookup: { _ in nil }),
            runningBundleIDsProvider: { [] },
            currentBundleID: "com.lorwy.SpaceGuard",
            currentBundlePath: nil
        )
        await controller.loadIfNeeded()?.value
        let originalItem = try XCTUnwrap(controller.items.first { $0.entry.path == fixture.oldApp.path })

        final class ProbeCounter: @unchecked Sendable {
            private let lock = NSLock()
            private(set) var lookupCalls = 0
            private(set) var probeCalls = 0
            func recordLookup() { lock.lock(); lookupCalls += 1; lock.unlock() }
            func recordProbe() { lock.lock(); probeCalls += 1; lock.unlock() }
        }

        // 将同路径替换为不同物理对象的新副本（分别验证同 Bundle ID 与不同 Bundle ID）
        for replacementBundleID in ["com.example.old", "com.example.replaced"] {
            let backup = fixture.base.appendingPathComponent("backup-\(UUID().uuidString).app", isDirectory: true)
            try FileManager.default.moveItem(at: fixture.oldApp, to: backup)
            _ = try makeApp(
                in: fixture.systemRoot,
                folder: fixture.oldApp.lastPathComponent,
                name: "OldTool",
                bundleID: replacementBundleID,
                version: "1.0"
            )

            let counter = ProbeCounter()
            let detail = SelectedLocalAppPreviewController()
            let task = try XCTUnwrap(detail.selectFromCatalog(originalItem.asLastUseInstallation) { url in
                try SelectedAppAutomaticPreview.inspect(
                    url,
                    spotlight: SelectedAppSpotlightReader(lookup: { _ in
                        counter.recordLookup()
                        return nil
                    }),
                    expected: originalItem.entry.installation,
                    probe: { _ in
                        counter.recordProbe()
                        return .missing
                    }
                )
            })
            await task.value

            XCTAssertEqual(counter.lookupCalls, 0, "身份错配时不应调用 Spotlight lookup")
            XCTAssertEqual(counter.probeCalls, 0, "身份错配时不应调用缓存目录探测器")
            XCTAssertEqual(detail.phase, .unavailable)
            XCTAssertNil(detail.snapshot)
            XCTAssertNil(detail.confirmedLocation)
            XCTAssertNil(detail.automatic)

            let uninstall = SingleAppUninstallController(applications: fixture.systemRoot, support: fixture.base)
            uninstall.request(detail)
            XCTAssertNil(uninstall.prompt)
            XCTAssertEqual(uninstall.outcome, .notExecuted)
        }

        // 对照验证：未替换的匹配副本仍可正常完成探测与加载
        let matchingItem = try XCTUnwrap(controller.items.first { $0.entry.path == fixture.recentApp.path })
        let matchCounter = ProbeCounter()
        let matchDetail = SelectedLocalAppPreviewController()
        let matchTask = try XCTUnwrap(matchDetail.selectFromCatalog(matchingItem.asLastUseInstallation) { url in
            try SelectedAppAutomaticPreview.inspect(
                url,
                spotlight: SelectedAppSpotlightReader(lookup: { _ in
                    matchCounter.recordLookup()
                    return nil
                }),
                expected: matchingItem.entry.installation,
                probe: { _ in
                    matchCounter.recordProbe()
                    return .missing
                }
            )
        })
        await matchTask.value
        XCTAssertEqual(matchCounter.lookupCalls, 1)
        XCTAssertEqual(matchCounter.probeCalls, 1)
        XCTAssertEqual(matchDetail.confirmedLocation, matchingItem.entry.path)
    }

    func testListControllerDowngradesLastOpenedToUnknownWhenSpotlightIdentityMismatchesCatalog() async throws {
        let fixture = try makeSyntheticAppsFixture()
        defer { try? FileManager.default.removeItem(at: fixture.base) }

        let now = Date(timeIntervalSince1970: 1_765_000_000)
        let ancientDate = now.addingTimeInterval(-86_400 * 100)
        let validOldDate = now.addingTimeInterval(-86_400 * 5)

        final class CallCounter: @unchecked Sendable {
            private let lock = NSLock()
            private var counts: [String: Int] = [:]
            func next(for path: String) -> Int {
                lock.lock()
                defer { lock.unlock() }
                let value = (counts[path] ?? 0) + 1
                counts[path] = value
                return value
            }
        }
        let counter = CallCounter()
        let realObserve = SelectedAppSpotlightReader().observe

        let reader = SelectedAppSpotlightReader(
            observe: { url in
                let real = try realObserve(url)
                if url == fixture.oldApp {
                    // 用例 A：Spotlight 查询前后两次 observe 返回不同 fileID
                    let call = counter.next(for: url.path)
                    let modifiedKey = AppInstallationKey(
                        volumeID: real.installation.volumeID,
                        fileID: real.installation.fileID &+ UInt64(call),
                        bundleID: real.installation.bundleID
                    )
                    return (real.info, modifiedKey)
                }
                if url == fixture.recentApp {
                    // 用例 B：Spotlight 双次 observe 自身一致，但与 catalog 扫描的 fileID 不一致
                    let replacedKey = AppInstallationKey(
                        volumeID: real.installation.volumeID,
                        fileID: real.installation.fileID &+ 9999,
                        bundleID: real.installation.bundleID
                    )
                    return (real.info, replacedKey)
                }
                return real
            },
            lookup: { url in
                if url == fixture.oldApp {
                    return .init(path: url.path, bundleID: "com.example.old", lastOpened: ancientDate)
                }
                if url == fixture.recentApp {
                    return .init(path: url.path, bundleID: "com.example.Editor", lastOpened: ancientDate)
                }
                if url == fixture.caseCopyApp {
                    return .init(path: url.path, bundleID: "com.example.editor", lastOpened: validOldDate)
                }
                return nil
            }
        )

        let controller = InstalledAppsListController(
            catalog: LocalInstalledAppCatalog(roots: [fixture.systemRoot, fixture.userRoot]),
            spotlightReader: reader,
            runningBundleIDsProvider: { [] },
            currentBundleID: "com.lorwy.SpaceGuard",
            currentBundlePath: nil,
            referenceDate: { (now, Calendar(identifier: .gregorian)) }
        )
        await controller.loadIfNeeded()?.value
        let byPath = Dictionary(uniqueKeysWithValues: controller.items.map { ($0.entry.path, $0) })
        XCTAssertEqual(try XCTUnwrap(byPath[fixture.oldApp.path]).lastUseRow.state, .unknown(.noRecord))
        XCTAssertEqual(try XCTUnwrap(byPath[fixture.recentApp.path]).lastUseRow.state, .unknown(.noRecord))
        XCTAssertEqual(try XCTUnwrap(byPath[fixture.caseCopyApp.path]).lastUseRow.state, .recordedLastOpened(validOldDate))

        controller.sortMode = .leastRecentlyOpened
        XCTAssertEqual(controller.filteredItems.first?.entry.path, fixture.caseCopyApp.path)
    }

    func testManualComparisonEntryIsReachableWithoutBreakingAutoListDefault() async throws {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 920, height: 620),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }

        let manualHost = NSHostingView(rootView: SelectedLocalAppPreviewPage(initialComparison: SelectedAppsUsageController()))
        window.contentView = manualHost
        manualHost.layoutSubtreeIfNeeded()
        XCTAssertFalse(window.isVisible || window.isKeyWindow)

        let autoController = InstalledAppsListController(
            catalog: LocalInstalledAppCatalog(roots: []),
            spotlightReader: SelectedAppSpotlightReader(lookup: { _ in nil }),
            runningBundleIDsProvider: { [] }
        )
        let autoHost = NSHostingView(rootView: InstalledAppsUninstallPage(catalogController: autoController))
        window.contentView = autoHost
        await autoController.loadIfNeeded()?.value
        autoHost.layoutSubtreeIfNeeded()
        XCTAssertFalse(window.isVisible || window.isKeyWindow)
        XCTAssertEqual(autoController.phase, .loaded)
    }

    private func pumpMainRunLoop(seconds: TimeInterval) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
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

    private struct Fixture {
        let base: URL
        let systemRoot: URL
        let userRoot: URL
        let oldApp: URL
        let recentApp: URL
        let caseCopyApp: URL
        let runningApp: URL
        let appleApp: URL
    }

    private func makeSyntheticAppsFixture() throws -> Fixture {
        let resolved = try XCTUnwrap(Darwin.realpath(FileManager.default.temporaryDirectory.path, nil))
        defer { free(resolved) }
        let base = URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
            .appendingPathComponent("SpaceGuard-uninstall-list-\(UUID().uuidString)", isDirectory: true)
        let systemRoot = base.appendingPathComponent("SystemApps", isDirectory: true)
        let userRoot = base.appendingPathComponent("UserApps", isDirectory: true)
        try FileManager.default.createDirectory(at: systemRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: userRoot, withIntermediateDirectories: true)

        let oldApp = try makeApp(in: systemRoot, folder: "OldTool.app", name: "OldTool", bundleID: "com.example.old", version: "1.0")
        let recentApp = try makeApp(in: systemRoot, folder: "EditorUpper.app", name: "EditorUpper", bundleID: "com.example.Editor", version: "2.0")
        let caseCopyApp = try makeApp(in: userRoot, folder: "EditorLower.app", name: "EditorLower", bundleID: "com.example.editor", version: "2.1")
        let runningApp = try makeApp(in: systemRoot, folder: "LiveWorker.app", name: "LiveWorker", bundleID: "com.example.running", version: "3.0")
        let appleApp = try makeApp(in: systemRoot, folder: "SystemHelper.app", name: "SystemHelper", bundleID: "com.apple.SystemHelper", version: "15.0")

        return Fixture(
            base: base,
            systemRoot: systemRoot,
            userRoot: userRoot,
            oldApp: oldApp,
            recentApp: recentApp,
            caseCopyApp: caseCopyApp,
            runningApp: runningApp,
            appleApp: appleApp
        )
    }

    private func makeApp(in parent: URL, folder: String, name: String, bundleID: String, version: String) throws -> URL {
        let appURL = parent.appendingPathComponent(folder, isDirectory: true)
        let contents = appURL.appendingPathComponent("Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        let plist: [String: String] = [
            "CFBundleDisplayName": name,
            "CFBundleIdentifier": bundleID,
            "CFBundleShortVersionString": version
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try data.write(to: contents.appendingPathComponent("Info.plist"))
        return appURL
    }
}
