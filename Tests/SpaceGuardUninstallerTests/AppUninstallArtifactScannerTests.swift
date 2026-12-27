import Darwin
import Foundation
import SpaceGuardCore
@testable import SpaceGuardUninstaller
import XCTest

final class AppUninstallArtifactScannerTests: XCTestCase {
    private func makeTempDir() throws -> URL {
        let dir = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("SG10-ArtifactTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeSyntheticApp(
        in parent: URL,
        folderName: String,
        name: String,
        bundleID: String,
        payloadSize: Int = 8192
    ) throws -> (url: URL, identity: FileIdentity) {
        let appURL = parent.appendingPathComponent(folderName, isDirectory: true)
        let contentsURL = appURL.appendingPathComponent("Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: contentsURL, withIntermediateDirectories: true)
        let plist: [String: Any] = [
            "CFBundleIdentifier": bundleID,
            "CFBundleName": name,
            "CFBundleShortVersionString": "1.0.0"
        ]
        let plistData = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try plistData.write(to: contentsURL.appendingPathComponent("Info.plist"))
        try Data(repeating: 0x5A, count: payloadSize)
            .write(to: contentsURL.appendingPathComponent("Payload.bin"))

        var info = stat()
        XCTAssertEqual(Darwin.lstat(appURL.path, &info), 0)
        let identity = FileIdentity(
            volumeID: UInt64(UInt32(bitPattern: info.st_dev)),
            fileID: UInt64(info.st_ino)
        )
        return (appURL, identity)
    }

    private func writeFile(at url: URL, bytes: Int = 4096) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 0x41, count: bytes).write(to: url)
    }

    func testCatalogDiscoversDirectAndOneLevelSubfolderAppsWithoutRecursingIntoBundles() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let appsRoot = root.appendingPathComponent("Applications", isDirectory: true)
        let vendorSubdir = appsRoot.appendingPathComponent("Setapp", isDirectory: true)
        try FileManager.default.createDirectory(at: vendorSubdir, withIntermediateDirectories: true)

        let (directApp, _) = try makeSyntheticApp(
            in: appsRoot, folderName: "Direct.app", name: "Direct", bundleID: "com.acme.direct"
        )
        let (subApp, _) = try makeSyntheticApp(
            in: vendorSubdir, folderName: "VendorTool.app", name: "VendorTool", bundleID: "com.acme.vendortool"
        )
        // 嵌套在 .app 内部的 Helper.app 不应被当成独立顶层应用列出
        let helperParent = directApp.appendingPathComponent("Contents/Helpers", isDirectory: true)
        try FileManager.default.createDirectory(at: helperParent, withIntermediateDirectories: true)
        _ = try makeSyntheticApp(
            in: helperParent, folderName: "InnerHelper.app", name: "InnerHelper", bundleID: "com.acme.innerhelper"
        )

        let snapshot = LocalInstalledAppCatalog(roots: [appsRoot]).scan()
        let paths = Set(snapshot.apps.map(\.path))
        XCTAssertTrue(paths.contains(directApp.path))
        XCTAssertTrue(paths.contains(subApp.path))
        XCTAssertEqual(snapshot.apps.count, 2)
    }

    func testScannerFindsAllArtifactCategoriesAndDefaultsSelectableToTrue() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let home = root.appendingPathComponent("Home", isDirectory: true)
        let apps = root.appendingPathComponent("Applications", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: apps, withIntermediateDirectories: true)

        let bundleID = "com.acme.alpha"
        let (appURL, appID) = try makeSyntheticApp(
            in: apps, folderName: "AlphaEditor.app", name: "AlphaEditor", bundleID: bundleID
        )

        let lib = home.appendingPathComponent("Library", isDirectory: true)
        try writeFile(at: lib.appendingPathComponent("Caches/\(bundleID)/Cache_Data/data.bin"))
        try writeFile(at: lib.appendingPathComponent("Caches/AlphaEditor/thumb.jpg"))
        try writeFile(at: lib.appendingPathComponent("HTTPStorages/\(bundleID)/httpstorages.sqlite"))
        try writeFile(at: lib.appendingPathComponent("WebKit/\(bundleID)/WebsiteData/index.db"))
        try writeFile(at: lib.appendingPathComponent("Saved Application State/\(bundleID).savedState/windows.plist"))
        try writeFile(at: lib.appendingPathComponent("Cookies/\(bundleID).binarycookies"))
        try writeFile(at: lib.appendingPathComponent("Logs/AlphaEditor/app.log"))
        try writeFile(at: lib.appendingPathComponent("Logs/DiagnosticReports/AlphaEditor-2026-12-25.ips"))
        try writeFile(at: lib.appendingPathComponent("Preferences/\(bundleID).plist"))
        try writeFile(at: lib.appendingPathComponent("Preferences/ByHost/\(bundleID).1234.plist"))
        try writeFile(at: lib.appendingPathComponent("Application Support/AlphaEditor/workspace.json"))
        try writeFile(at: lib.appendingPathComponent("Containers/\(bundleID)/Data/Library/Caches/c.bin"))
        try writeFile(at: lib.appendingPathComponent("Application Scripts/\(bundleID)/script.sh"))
        try writeFile(at: lib.appendingPathComponent("LaunchAgents/\(bundleID).agent.plist"))
        try writeFile(at: lib.appendingPathComponent("Group Containers/TEAM123.\(bundleID)/shared.db"))

        // 符号链接应被忽略
        let externalFile = root.appendingPathComponent("outside.txt")
        try writeFile(at: externalFile)
        try FileManager.default.createSymbolicLink(
            at: lib.appendingPathComponent("Caches/\(bundleID).symlink"),
            withDestinationURL: externalFile
        )

        let scanner = AppUninstallArtifactScanner(
            homeDirectory: home,
            denylist: HardcodedDenylist(homeDirectory: home.path),
            groupIDsReader: { path in
                path == appURL.path ? ["TEAM123.\(bundleID)"] : []
            }
        )

        let result = scanner.scan(
            appPath: appURL.path,
            appIdentity: appID,
            bundleID: bundleID,
            appName: "AlphaEditor"
        )

        XCTAssertFalse(result.hasDuplicateAppCopy)
        XCTAssertGreaterThan(result.appAllocatedBytes ?? 0, 0)
        XCTAssertFalse(result.artifacts.contains { $0.path.hasSuffix(".symlink") })

        let foundCategories = Set(result.artifacts.map(\.category))
        XCTAssertEqual(foundCategories, Set(AppUninstallArtifactCategory.allCases))
        XCTAssertTrue(result.artifacts.allSatisfy(\.isSelectable))
        // P0-1：仅精确 Bundle ID 命中的可再生缓存与日志默认勾选；名称匹配、弱前缀匹配及偏好/应用支持/容器/组容器/启动项均默认不选
        for artifact in result.artifacts {
            let isExactBundleCacheOrLog = (artifact.category == .caches || artifact.category == .logs)
                && (artifact.displayName.lowercased() == bundleID.lowercased()
                    || artifact.displayName.lowercased() == "\(bundleID.lowercased()).savedstate"
                    || artifact.displayName.lowercased() == "\(bundleID.lowercased()).binarycookies")
            if isExactBundleCacheOrLog {
                XCTAssertTrue(artifact.defaultSelected, "精确 Bundle ID 匹配缓存/日志应默认勾选：\(artifact.path)")
            } else {
                XCTAssertFalse(artifact.defaultSelected, "名称匹配或用户数据/配置/容器不应默认勾选：\(artifact.path)")
            }
        }
        XCTAssertGreaterThan(result.totalSelectedBytes(selectedArtifactIDs: result.defaultSelectedArtifactIDs), 0)
    }

    /// P0-1 回归测试：卸载主应用时绝不误把兄弟应用（如 com.example.editor.pro）的数据归给前者，且名称/弱前缀匹配不默认勾选。
    func testScannerExcludesSiblingInstalledAppDataAndDefaultsOnlyExactCaches() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let home = root.appendingPathComponent("Home", isDirectory: true)
        let apps = root.appendingPathComponent("Applications", isDirectory: true)
        try FileManager.default.createDirectory(at: apps, withIntermediateDirectories: true)

        let (editorApp, editorID) = try makeSyntheticApp(
            in: apps, folderName: "Example.app", name: "Example", bundleID: "com.example.editor"
        )
        let (proApp, proID) = try makeSyntheticApp(
            in: apps, folderName: "Pro.app", name: "ExamplePro", bundleID: "com.example.editor.pro"
        )

        let editorExactCache = home.appendingPathComponent("Library/Caches/com.example.editor/cache.bin")
        let editorPrefixHelperCache = home.appendingPathComponent("Library/Caches/com.example.editor.helper/h.bin")
        let editorSupport = home.appendingPathComponent("Library/Application Support/com.example.editor/state.db")
        let proSupport = home.appendingPathComponent("Library/Application Support/com.example.editor.pro/pro.db")
        let proCache = home.appendingPathComponent("Library/Caches/com.example.editor.pro/pro.cache")
        for f in [editorExactCache, editorPrefixHelperCache, editorSupport, proSupport, proCache] {
            try writeFile(at: f)
        }

        let scanner = AppUninstallArtifactScanner(
            homeDirectory: home,
            denylist: HardcodedDenylist(homeDirectory: home.path),
            groupIDsReader: { _ in [] }
        )
        let scan = scanner.scan(
            appPath: editorApp.path,
            appIdentity: editorID,
            bundleID: "com.example.editor",
            appName: "Example",
            otherInstalledApps: [(proApp.path, "com.example.editor.pro", proID)]
        )

        let proSupportDir = home.appendingPathComponent("Library/Application Support/com.example.editor.pro").path
        let proCacheDir = home.appendingPathComponent("Library/Caches/com.example.editor.pro").path
        let editorCacheDir = home.appendingPathComponent("Library/Caches/com.example.editor").path
        let editorHelperDir = home.appendingPathComponent("Library/Caches/com.example.editor.helper").path
        let editorSupportDir = home.appendingPathComponent("Library/Application Support/com.example.editor").path

        XCTAssertFalse(scan.artifacts.contains { $0.path == proSupportDir }, "兄弟应用 Pro 的 Application Support 绝不能归给主应用")
        XCTAssertFalse(scan.artifacts.contains { $0.path == proCacheDir }, "兄弟应用 Pro 的 Caches 绝不能归给主应用")
        XCTAssertTrue(scan.defaultSelectedArtifactIDs.contains(editorCacheDir), "主应用精确匹配的缓存应默认勾选")
        XCTAssertFalse(scan.defaultSelectedArtifactIDs.contains(editorHelperDir), "仅凭前缀匹配的辅助缓存不应默认勾选")
        XCTAssertFalse(scan.defaultSelectedArtifactIDs.contains(editorSupportDir), "Application Support 不应默认勾选")
    }

    func testScannerProtectsWeChatContainerButAllowsSafeCacheSubdirectory() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let home = root.appendingPathComponent("Home", isDirectory: true)
        let apps = root.appendingPathComponent("Applications", isDirectory: true)
        try FileManager.default.createDirectory(at: apps, withIntermediateDirectories: true)

        let bundleID = "com.tencent.xinWeChat"
        let (appURL, appID) = try makeSyntheticApp(
            in: apps, folderName: "WeChat.app", name: "WeChat", bundleID: bundleID
        )

        let container = home.appendingPathComponent("Library/Containers/\(bundleID)", isDirectory: true)
        try writeFile(at: container.appendingPathComponent("Data/Library/Application Support/Message/msg.db"))
        try writeFile(at: container.appendingPathComponent("Data/Library/Caches/img_cache.bin"))

        let scanner = AppUninstallArtifactScanner(
            homeDirectory: home,
            denylist: HardcodedDenylist(homeDirectory: home.path),
            groupIDsReader: { _ in [] }
        )
        let result = scanner.scan(
            appPath: appURL.path,
            appIdentity: appID,
            bundleID: bundleID,
            appName: "WeChat"
        )

        let containerItem = try XCTUnwrap(result.artifacts.first { $0.path == container.path })
        XCTAssertFalse(containerItem.isSelectable)
        if case .denylistProtected = containerItem.protection {
            // 符合预期
        } else {
            XCTFail("微信容器必须命中 Denylist 保护")
        }

        let safeCachePath = container.appendingPathComponent("Data/Library/Caches").path
        let safeCacheItem = try XCTUnwrap(result.artifacts.first { $0.path == safeCachePath })
        XCTAssertTrue(safeCacheItem.isSelectable)
        XCTAssertEqual(safeCacheItem.category, .caches)
    }

    func testScannerBlocksSharedGroupContainersAndDuplicateAppCopies() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let home = root.appendingPathComponent("Home", isDirectory: true)
        let apps = root.appendingPathComponent("Applications", isDirectory: true)
        try FileManager.default.createDirectory(at: apps, withIntermediateDirectories: true)

        let (app1, id1) = try makeSyntheticApp(
            in: apps, folderName: "SuiteA.app", name: "SuiteA", bundleID: "com.acme.suitea"
        )
        let (app2, id2) = try makeSyntheticApp(
            in: apps, folderName: "SuiteB.app", name: "SuiteB", bundleID: "com.acme.suiteb"
        )
        let groupID = "TEAM999.com.acme.shared"
        try writeFile(at: home.appendingPathComponent("Library/Group Containers/\(groupID)/shared.plist"))
        try writeFile(at: home.appendingPathComponent("Library/Caches/com.acme.suitea/cache.bin"))

        let scanner = AppUninstallArtifactScanner(
            homeDirectory: home,
            denylist: HardcodedDenylist(homeDirectory: home.path),
            groupIDsReader: { path in
                (path == app1.path || path == app2.path) ? [groupID] : []
            }
        )

        let sharedResult = scanner.scan(
            appPath: app1.path,
            appIdentity: id1,
            bundleID: "com.acme.suitea",
            appName: "SuiteA",
            otherInstalledApps: [(path: app2.path, bundleID: "com.acme.suiteb", identity: id2)]
        )

        let groupItem = try XCTUnwrap(sharedResult.artifacts.first { $0.category == .groupContainers })
        XCTAssertFalse(groupItem.isSelectable)
        if case .sharedConflict = groupItem.protection {
            // 符合预期
        } else {
            XCTFail("被其他已安装应用共享的 Group Container 必须锁定")
        }

        let cacheItem = try XCTUnwrap(sharedResult.artifacts.first { $0.category == .caches })
        XCTAssertTrue(cacheItem.isSelectable)

        // 若存在同 Bundle ID 第二副本，则连独占缓存也锁定
        let dupResult = scanner.scan(
            appPath: app1.path,
            appIdentity: id1,
            bundleID: "com.acme.suitea",
            appName: "SuiteA",
            otherInstalledApps: [(path: app2.path, bundleID: "com.acme.suitea", identity: id2)]
        )
        XCTAssertTrue(dupResult.hasDuplicateAppCopy)
        XCTAssertTrue(dupResult.artifacts.allSatisfy { !$0.isSelectable })
    }
}
