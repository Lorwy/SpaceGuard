import AppKit
import Darwin
import Foundation
import SpaceGuardCore
@testable import SpaceGuardApp
@testable import SpaceGuardUninstaller
import SwiftUI
import Vision
import XCTest

@MainActor
final class InstalledAppsUninstallPageTests: XCTestCase {
    func testRowIconUsesExactPathForEachInstallationAndSkipsStalePaths() throws {
        let fixture = try makeSyntheticAppsFixture()
        defer { try? FileManager.default.removeItem(at: fixture.base) }

        let firstURL = try makeApp(
            in: fixture.systemRoot, folder: "IconFirst.app", name: "Icon First",
            bundleID: "com.example.icon-test", version: "1"
        )
        let secondURL = try makeApp(
            in: fixture.userRoot, folder: "IconSecond.app", name: "Icon Second",
            bundleID: "com.example.icon-test", version: "1"
        )
        let entries = LocalInstalledAppCatalog(roots: [fixture.systemRoot, fixture.userRoot]).scan().apps
        let first = try XCTUnwrap(entries.first { $0.path == firstURL.path })
        let second = try XCTUnwrap(entries.first { $0.path == secondURL.path })
        XCTAssertNotEqual(first.installation, second.installation)

        let firstIcon = NSImage(size: NSSize(width: 12, height: 12))
        let secondIcon = NSImage(size: NSSize(width: 24, height: 24))
        var requestedPaths: [String] = []
        let iconLookup: (String) -> NSImage = { path in
            requestedPaths.append(path)
            return path == first.path ? firstIcon : secondIcon
        }

        XCTAssertTrue(InstalledAppRowIcon.loadIcon(for: first, workspaceIcon: iconLookup) === firstIcon)
        XCTAssertTrue(InstalledAppRowIcon.loadIcon(for: second, workspaceIcon: iconLookup) === secondIcon)

        try FileManager.default.removeItem(at: firstURL)
        XCTAssertNil(InstalledAppRowIcon.loadIcon(for: first, workspaceIcon: iconLookup))
        try FileManager.default.createSymbolicLink(at: firstURL, withDestinationURL: secondURL)
        XCTAssertNil(InstalledAppRowIcon.loadIcon(for: first, workspaceIcon: iconLookup))
        XCTAssertEqual(requestedPaths, [first.path, second.path])
    }

    func testListControllerLoadsClassifiesFiltersSortsAndRemovesItem() async throws {
        let fixture = try makeSyntheticAppsFixture()
        defer { try? FileManager.default.removeItem(at: fixture.base) }

        let now = Date(timeIntervalSince1970: 1_765_000_000)
        let oldestDate = now.addingTimeInterval(-86_400 * 90)
        let recentDate = now.addingTimeInterval(-86_400 * 89)
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        let calendar = utc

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
                if url == fixture.caseCopyApp {
                    return .init(path: url.path, bundleID: "com.example.editor", lastOpened: now.addingTimeInterval(86_400))
                }
                return nil
            }),
            runningBundleIDsProvider: { ["com.example.running"] },
            currentBundleID: "com.lorwy.SpaceGuard",
            currentBundlePath: nil,
            referenceDate: { (now, calendar) }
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

        // 到达 90 天应入选，而 89 天、运行中、未知与未来记录不能入选。
        controller.selectedCatalogItem = byPath[fixture.recentApp.path]
        controller.applyFilter(.lastRecordedOpen90DaysAgo)
        XCTAssertEqual(controller.filteredItems.map(\.entry.path), [fixture.oldApp.path])
        XCTAssertNil(controller.selectedCatalogItem)
        controller.applyFilter(.all)
        XCTAssertEqual(controller.filteredItems.count, 5)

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
                XCTAssertFalse(recognized.contains("手选比较"), "卸载主流程不应包含手选比较入口: \(recognized)")
                XCTAssertFalse(recognized.contains("返回应用列表"), "卸载主流程不应包含返回应用列表入口: \(recognized)")
            } else {
                XCTAssertTrue(recognized.contains("installedapps"), "OCR 未识别到英文标题: \(recognized)")
                XCTAssertTrue(recognized.contains("editorlower"), "OCR 未识别到自动加载的应用名: \(recognized)")
                XCTAssertTrue(recognized.contains("liveworker"), "OCR 未识别到运行中应用名: \(recognized)")
                XCTAssertFalse(recognized.contains("comparemanually"), "卸载主流程不应包含 Compare Manually 入口: \(recognized)")
                XCTAssertFalse(recognized.contains("backtoinstalledapps"), "卸载主流程不应包含 Back to Installed Apps 入口: \(recognized)")
            }
        }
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

    private func pumpMainRunLoop(seconds: TimeInterval) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    func testSeparatesApplicationsDirectoryFromExternalAppsAndListsRunningSelfAsProtected() async throws {
        let fixture = try makeSyntheticAppsFixture()
        defer { try? FileManager.default.removeItem(at: fixture.base) }

        // 模拟三类外部场景：
        // 1) 用户自定义目录 / Downloads 中的便携软件（归入 .externalLocation）
        // 2) 临时构建目录 DerivedData 里的多个构建产物 + 正在运行的自身（归入 .temporaryOrBuild）
        // 3) 嵌套在 .app/Contents/ 内的 Helper 噪声包（必须被过滤）
        let fakeHome = fixture.base.appendingPathComponent("FakeHome", isDirectory: true)
        let downloads = fakeHome.appendingPathComponent("Downloads", isDirectory: true)
        let customPortable = fakeHome.appendingPathComponent("MyCustomApps", isDirectory: true)
        let derivedBuild = fakeHome.appendingPathComponent("Library/Developer/Xcode/DerivedData/MyApp-abc/Build/Products/Release", isDirectory: true)
        let mockTempRoot = fixture.base.appendingPathComponent("MockTempRoot", isDirectory: true)
        let mockTempSub1 = mockTempRoot.appendingPathComponent("Build-1", isDirectory: true)
        let mockTempSub2 = mockTempRoot.appendingPathComponent("Build-2", isDirectory: true)
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: customPortable, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: derivedBuild, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: mockTempSub1, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: mockTempSub2, withIntermediateDirectories: true)

        let portableApp = try makeApp(
            in: downloads,
            folder: "PortableTool.app",
            name: "PortableTool",
            bundleID: "com.example.portable",
            version: "1.2"
        )
        let customIndexedApp = try makeApp(
            in: customPortable,
            folder: "CustomFolderApp.app",
            name: "CustomFolderApp",
            bundleID: "com.example.customfolder",
            version: "2.0"
        )
        let derivedApp = try makeApp(
            in: derivedBuild,
            folder: "CompiledDemo.app",
            name: "CompiledDemo",
            bundleID: "com.example.compiled",
            version: "0.1"
        )
        let oldTempApp = try makeApp(
            in: mockTempSub1,
            folder: "SpaceGuard.app",
            name: "SpaceGuard",
            bundleID: "com.lorwy.SpaceGuard",
            version: "0.9"
        )
        let selfApp = try makeApp(
            in: mockTempSub2,
            folder: "SpaceGuard.app",
            name: "SpaceGuard",
            bundleID: "com.lorwy.SpaceGuard",
            version: "1.0"
        )
        // 嵌套 Helper 子包应被自动过滤
        let nestedHelperParent = portableApp.appendingPathComponent("Contents/Library/LoginItems", isDirectory: true)
        try FileManager.default.createDirectory(at: nestedHelperParent, withIntermediateDirectories: true)
        let nestedHelper = try makeApp(
            in: nestedHelperParent,
            folder: "PortableHelper.app",
            name: "PortableHelper",
            bundleID: "com.example.portable.helper",
            version: "1.0"
        )

        // 验证通用路径分类器对临时/构建产物与噪声路径的判断
        XCTAssertTrue(LocalInstalledAppCatalog.isTemporaryOrBuildArtifactPath("/private/tmp/Run1/Foo.app"))
        XCTAssertTrue(LocalInstalledAppCatalog.isTemporaryOrBuildArtifactPath(derivedApp.path))
        XCTAssertTrue(LocalInstalledAppCatalog.isExcludedNoiseBundlePath(nestedHelper.path.lowercased()))
        XCTAssertTrue(LocalInstalledAppCatalog.isExcludedNoiseBundlePath("/users/a/.trash/Old.app"))
        XCTAssertTrue(LocalInstalledAppCatalog.isExcludedNoiseBundlePath("/users/a/proj/node_modules/pkg/Demo.app"))

        let controller = InstalledAppsListController(
            catalog: LocalInstalledAppCatalog(roots: [fixture.systemRoot, fixture.userRoot]),
            runningBundleIDsProvider: { ["com.example.running", "com.lorwy.SpaceGuard"] },
            externalAppsProvider: {
                InstalledAppsListController.defaultDiscoverExternalApps(
                    homeDirectory: fakeHome,
                    currentBundleURL: selfApp,
                    runningAppURLs: [selfApp, fixture.runningApp],
                    spotlightAppURLs: [customIndexedApp, derivedApp, nestedHelper],
                    temporaryRoots: [mockTempRoot]
                )
            },
            currentBundleID: "com.lorwy.SpaceGuard",
            currentBundlePath: selfApp.path
        )

        await controller.loadIfNeeded()?.value
        XCTAssertEqual(controller.phase, .loaded)
        XCTAssertEqual(controller.applicationsDirectoryCount, 5)
        // portableApp + customIndexedApp 位于非应用目录（注意 fixture.base 在 /private/var/folders 临时区下，因此测试直接验证分组总数与归属规则）
        XCTAssertEqual(controller.items.count, 10)

        let byPath = Dictionary(uniqueKeysWithValues: controller.items.map { ($0.entry.path, $0) })

        // 嵌套 Helper 绝不被收录
        XCTAssertNil(byPath[nestedHelper.path])

        // 同一临时根下的历史版本与正在运行的当前版本都应被通用扫出，且仅当前运行副本被标为自身保护
        let selfItem = try XCTUnwrap(byPath[selfApp.path])
        XCTAssertTrue(selfItem.isCurrentApp)
        XCTAssertTrue(selfItem.isRunning)
        XCTAssertFalse(selfItem.isUninstallEligible)

        let oldTempItem = try XCTUnwrap(byPath[oldTempApp.path])
        XCTAssertFalse(oldTempItem.isCurrentApp)
        XCTAssertFalse(oldTempItem.isRunning)
        XCTAssertTrue(oldTempItem.isUninstallEligible)
        XCTAssertEqual(oldTempItem.locationGroup, .temporaryOrBuild)

        // DerivedData 编译产物归入临时/构建产物且可放心卸载
        let derivedItem = try XCTUnwrap(byPath[derivedApp.path])
        XCTAssertEqual(derivedItem.locationGroup, .temporaryOrBuild)
        XCTAssertTrue(derivedItem.isUninstallEligible)

        // Spotlight 发现的自定义文件夹应用也已被通用收录
        XCTAssertNotNil(byPath[customIndexedApp.path])
        XCTAssertNotNil(byPath[portableApp.path])

        // 标准目录中的运行中应用不会重复归入外部目录
        let standardRunning = try XCTUnwrap(byPath[fixture.runningApp.path])
        XCTAssertEqual(standardRunning.locationGroup, .applicationsDirectory)

        // 三类位置筛选器切换验证
        controller.locationFilter = .applicationsDirectory
        XCTAssertEqual(controller.filteredItems.count, 5)
        controller.locationFilter = .temporaryOrBuild
        XCTAssertTrue(controller.filteredItems.contains(where: { $0.entry.path == derivedApp.path }))
        XCTAssertTrue(controller.filteredItems.contains(where: { $0.entry.path == oldTempApp.path }))
        controller.locationFilter = .all
        XCTAssertEqual(controller.filteredItems.count, 10)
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
