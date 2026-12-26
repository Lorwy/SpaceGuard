import AppKit
import Darwin
import Foundation
import SpaceGuardCore
import SpaceGuardDeletion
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
        let detail = SelectedLocalAppPreviewController()
        let uninstall = SingleAppUninstallController()
        controller.selectedCatalogItem = byPath[fixture.recentApp.path]
        let selected = try XCTUnwrap(controller.selectedCatalogItem)
        let snapshot = SelectedLocalAppPreviewController.Snapshot(generation: UUID(), path: selected.entry.path,
                                                                  installation: selected.entry.installation)
        controller.cacheSelection.set(.init(path: "/Fixture/Cache", identity: .init(volumeID: 1, fileID: 1)),
                                      checked: true, in: .init(snapshot))
        controller.applyFilter(.lastRecordedOpen90DaysAgo, detail: detail, uninstall: uninstall)
        XCTAssertEqual(controller.filteredItems.map(\.entry.path), [fixture.oldApp.path])
        XCTAssertNil(controller.selectedCatalogItem)
        XCTAssertNil(controller.cacheGeneration)
        XCTAssertNil(uninstall.prompt)
        controller.applyFilter(.all, detail: detail, uninstall: uninstall)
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

    func testUninstallPageOmitsManualComparisonAndSupportsSelectCancelAndConfirmFlow() async throws {
        _ = NSApplication.shared
        let fixture = try makeSyntheticAppsFixture()
        let support = fixture.base.appendingPathComponent("Support", isDirectory: true)
        let cacheDir = fixture.base.appendingPathComponent("Caches/com.example.old", isDirectory: true)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        let cacheMarker = cacheDir.appendingPathComponent("keep-me.dat")
        try Data("cache".utf8).write(to: cacheMarker)
        defer { try? FileManager.default.removeItem(at: fixture.base) }

        let catalogController = InstalledAppsListController(
            catalog: LocalInstalledAppCatalog(roots: [fixture.systemRoot, fixture.userRoot]),
            spotlightReader: SelectedAppSpotlightReader(lookup: { _ in nil }),
            runningBundleIDsProvider: { ["com.example.running"] },
            currentBundleID: "com.lorwy.SpaceGuard",
            currentBundlePath: nil
        )
        let detailController = SelectedLocalAppPreviewController()
        let uninstallController = SingleAppUninstallController(applications: fixture.systemRoot, support: support)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 960, height: 640),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }

        let host = NSHostingView(
            rootView: InstalledAppsUninstallPage(
                catalogController: catalogController,
                detailController: detailController,
                uninstall: uninstallController
            )
            .environment(\.locale, Locale(identifier: "zh-Hans"))
            .environment(\.colorScheme, .light)
            .background(Color.white)
        )
        window.contentView = host
        await catalogController.loadIfNeeded()?.value
        XCTAssertEqual(catalogController.phase, .loaded)
        XCTAssertFalse(window.isVisible || window.isKeyWindow)

        let oldItem = try XCTUnwrap(catalogController.items.first { $0.entry.path == fixture.oldApp.path })
        let otherItem = try XCTUnwrap(catalogController.items.first { $0.entry.path == fixture.caseCopyApp.path })

        // 1. 选中合成测试 App，自动读取详情与缓存线索
        let previewReader: SelectedAppAutomaticPreview.Reader = { url in
            let observed = try PosixScopedSignalRoot.observeSelectedLocalApp(at: url)
            return SelectedAppAutomaticPreview(
                info: observed.info,
                usage: AppLastUseRow(
                    installation: observed.installation,
                    displayName: observed.info.name,
                    path: url.path,
                    state: .unknown(.noRecord),
                    elapsedDays: nil,
                    formattedDate: nil
                ),
                cache: .unverified(path: cacheDir.path)
            )
        }
        await detailController.selectFromCatalog(oldItem.asLastUseInstallation, preview: previewReader)?.value
        XCTAssertEqual(detailController.confirmedLocation, fixture.oldApp.path)
        XCTAssertEqual(detailController.snapshot?.installation, oldItem.entry.installation)

        // 2. 发起两步卸载请求进入确认态，随后取消回到详情态
        uninstallController.request(detailController)
        let firstPrompt = try XCTUnwrap(uninstallController.prompt)
        XCTAssertEqual(firstPrompt.path, fixture.oldApp.path)
        uninstallController.cancel(firstPrompt)
        XCTAssertNil(uninstallController.prompt)
        XCTAssertNil(uninstallController.outcome)
        XCTAssertEqual(detailController.confirmedLocation, fixture.oldApp.path)

        // 3. 再次进入确认态后切选另一应用，旧确认态必须被清理
        uninstallController.request(detailController)
        XCTAssertNotNil(uninstallController.prompt)
        uninstallController.invalidate()
        await detailController.selectFromCatalog(otherItem.asLastUseInstallation, preview: previewReader)?.value
        XCTAssertNil(uninstallController.prompt)
        XCTAssertEqual(detailController.confirmedLocation, fixture.caseCopyApp.path)

        // 4. 隔离模拟执行确认：只调用一次废纸篓动作，缓存目录保留且列表移除精确副本
        await detailController.selectFromCatalog(oldItem.asLastUseInstallation, preview: previewReader)?.value
        let snapshot = try XCTUnwrap(detailController.snapshot)
        let facts = try SingleAppTrashAdapter.inspect(fixture.oldApp)
        let manifest = OperationManifest(
            operationType: .uninstall,
            items: [
                OperationManifestItem(
                    identity: facts.identity,
                    canonicalPath: snapshot.path,
                    fileType: .directory,
                    logicalBytes: facts.bytes,
                    modifiedAt: facts.modifiedAt,
                    riskLevel: .r3
                )
            ]
        )
        let observation = SingleAppUninstallIntent.Observation(
            installation: snapshot.installation,
            originalParent: facts.parent,
            leaf: fixture.oldApp.lastPathComponent,
            target: .init(resolvedPath: snapshot.path, observedIdentity: facts.identity, observedFileType: .directory),
            eligibility: .eligible
        )
        let input = SingleAppUninstallIntent.Input(selected: snapshot, observation: observation, manifest: manifest)
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func increment() { lock.lock(); value += 1; lock.unlock() }
            var count: Int { lock.lock(); defer { lock.unlock() }; return value }
        }
        let submitCalls = Counter()
        let intent = SingleAppUninstallIntent(
            denylist: HardcodedDenylist(),
            observe: { input },
            submitToSystemTrash: { _ in
                submitCalls.increment()
                return .movedToSystemTrash
            }
        )
        let confirmation = try XCTUnwrap(intent.requestUninstall())
        await intent.confirmMoveToSystemTrash(confirmation)
        await intent.confirmMoveToSystemTrash(confirmation)
        XCTAssertEqual(submitCalls.count, 1)
        XCTAssertEqual(intent.phase, .finished(.movedToSystemTrash))
        XCTAssertTrue(FileManager.default.fileExists(atPath: cacheMarker.path))

        catalogController.removeItem(atPath: oldItem.entry.path)
        XCTAssertFalse(catalogController.items.contains { $0.entry.path == oldItem.entry.path })
        XCTAssertEqual(catalogController.items.count, 4)

        // 5. 确保残留页嵌入式能力（embedded: true）构造签名未受影响
        let embeddedHost = NSHostingView(rootView: SelectedLocalAppPreviewPage(embedded: true))
        window.contentView = embeddedHost
        embeddedHost.layoutSubtreeIfNeeded()
        XCTAssertFalse(window.isVisible || window.isKeyWindow)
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
