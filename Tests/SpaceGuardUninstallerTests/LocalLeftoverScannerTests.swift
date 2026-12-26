import Foundation
import SpaceGuardCore
import SpaceGuardUninstaller
import XCTest

final class LocalLeftoverScannerTests: XCTestCase {
    private var rootURL: URL!
    private var homeURL: URL!
    private var appsURL: URL!

    override func setUpWithError() throws {
        rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("spaceguard-leftover-tests-\(UUID().uuidString)", isDirectory: true)
        homeURL = rootURL.appendingPathComponent("Home", isDirectory: true)
        appsURL = rootURL.appendingPathComponent("Applications", isDirectory: true)
        try FileManager.default.createDirectory(at: homeURL, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: appsURL, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let rootURL {
            try? FileManager.default.removeItem(at: rootURL)
        }
    }

    func testDetectsTrashedAppLeftoversAndExcludesInstalledRunningSystemAndCLI() throws {
        // 1. 已安装应用：AliveApp（及其 ShipIt 辅助目录绝不能被误判为残留）
        try makeFakeApp(in: appsURL, name: "AliveApp", bundleID: "com.acme.alive")

        // 2. 用户刚从 /Applications 直接拖进 ~/.Trash 的应用：TrashedApp
        let trashURL = homeURL.appendingPathComponent(".Trash", isDirectory: true)
        try FileManager.default.createDirectory(at: trashURL, withIntermediateDirectories: true)
        try makeFakeApp(in: trashURL, name: "TrashedApp", bundleID: "com.acme.trashed")

        // 3. 构造 ~/Library 各类目录
        let lib = homeURL.appendingPathComponent("Library", isDirectory: true)
        // 已安装应用的缓存与 ShipIt
        try writeFile(at: lib.appendingPathComponent("Caches/com.acme.alive/cache.bin"), size: 4096)
        try writeFile(at: lib.appendingPathComponent("Caches/com.acme.alive.ShipIt/update.bin"), size: 4096)
        // 运行中进程的缓存（即便没在扫描应用目录中，也不应被判为残留）
        try writeFile(at: lib.appendingPathComponent("Caches/com.acme.running/state.bin"), size: 4096)
        // 已拖入废纸篓应用的残留（应命中高置信 + foundMatchingAppInTrash == true）
        try writeFile(at: lib.appendingPathComponent("Caches/com.acme.trashed/blob.dat"), size: 8192)
        try writeFile(at: lib.appendingPathComponent("Preferences/com.acme.trashed.plist"), size: 512)
        // 很久以前卸载、废纸篓已清空的孤儿应用（反向域名 + helper 自动归到同一组）
        try writeFile(at: lib.appendingPathComponent("Caches/com.oldvendor.ghost/data.bin"), size: 4096)
        try writeFile(at: lib.appendingPathComponent("Caches/com.oldvendor.ghost.helper/h.bin"), size: 4096)
        try writeFile(at: lib.appendingPathComponent("Saved Application State/com.oldvendor.ghost.savedState/window.data"), size: 1024)
        // 仅按名称出现的未知目录（应标记为 reviewNeeded，默认不勾选）
        try writeFile(at: lib.appendingPathComponent("Application Support/MysteryOldTool/config.json"), size: 1024)
        // 系统与 CLI 白名单（绝不误判）
        try writeFile(at: lib.appendingPathComponent("Caches/com.apple.Safari/index.db"), size: 4096)
        try writeFile(at: lib.appendingPathComponent("Caches/Homebrew/downloads.tar"), size: 4096)
        try writeFile(at: lib.appendingPathComponent("Caches/pip/wheel.whl"), size: 4096)
        try writeFile(at: lib.appendingPathComponent("Application Support/ffmpeg/presets.txt"), size: 1024)
        // 指向外部的符号链接（安全护栏：绝不纳入残留清理）
        let externalDir = rootURL.appendingPathComponent("ExternalTarget", isDirectory: true)
        try FileManager.default.createDirectory(at: externalDir, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: lib.appendingPathComponent("Caches/com.evil.symlink"),
            withDestinationURL: externalDir
        )

        let scanner = LocalLeftoverScanner(
            homeDirectory: homeURL,
            applicationRoots: [appsURL],
            denylist: HardcodedDenylist(homeDirectory: homeURL.path)
        )
        let result = scanner.scan(
            runningBundleIDs: ["com.acme.running"],
            ignoredKeys: [],
            includeSizes: true
        )

        // 验证废纸篓命中的残留排在第一位且高置信
        let firstGroup = try XCTUnwrap(result.groups.first)
        XCTAssertEqual(firstGroup.id, "com.acme.trashed")
        XCTAssertTrue(firstGroup.foundMatchingAppInTrash)
        XCTAssertEqual(firstGroup.confidence, .high)
        XCTAssertEqual(firstGroup.items.count, 2)

        // 验证 com.oldvendor.ghost 与 .helper 和 .savedState 合并在同一高置信组
        let ghostGroup = try XCTUnwrap(result.groups.first(where: { $0.id == "com.oldvendor.ghost" }))
        XCTAssertEqual(ghostGroup.confidence, .high)
        XCTAssertEqual(ghostGroup.items.count, 3)

        // 验证未知非反向域名目录被标记为 reviewNeeded 且默认不勾选
        let mysteryGroup = try XCTUnwrap(result.groups.first(where: { $0.id == "mysteryoldtool" }))
        XCTAssertEqual(mysteryGroup.confidence, .reviewNeeded)
        XCTAssertFalse(mysteryGroup.items.first?.defaultSelected ?? true)

        // 验证已安装应用、运行中进程、系统/CLI 白名单、符号链接全部被排除
        let allKeys = Set(result.groups.map(\.id))
        XCTAssertFalse(allKeys.contains("com.acme.alive"))
        XCTAssertFalse(allKeys.contains("com.acme.running"))
        XCTAssertFalse(allKeys.contains("com.apple.safari"))
        XCTAssertFalse(allKeys.contains("homebrew"))
        XCTAssertFalse(allKeys.contains("pip"))
        XCTAssertFalse(allKeys.contains("ffmpeg"))
        XCTAssertFalse(allKeys.contains("com.evil.symlink"))

        // 验证忽略名单生效
        let afterIgnore = scanner.scan(
            runningBundleIDs: ["com.acme.running"],
            ignoredKeys: ["com.oldvendor.ghost"],
            includeSizes: false
        )
        XCTAssertFalse(afterIgnore.groups.contains(where: { $0.id == "com.oldvendor.ghost" }))
    }

    private func makeFakeApp(in dir: URL, name: String, bundleID: String) throws {
        let contents = dir.appendingPathComponent("\(name).app/Contents", isDirectory: true)
        let macOSDir = contents.appendingPathComponent("MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: macOSDir, withIntermediateDirectories: true)
        let exeURL = macOSDir.appendingPathComponent(name)
        try Data("#!/bin/sh\n".utf8).write(to: exeURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: exeURL.path)
        let plist: [String: Any] = [
            "CFBundleIdentifier": bundleID,
            "CFBundleName": name,
            "CFBundleDisplayName": name,
            "CFBundleExecutable": name,
            "CFBundlePackageType": "APPL",
            "CFBundleShortVersionString": "1.0"
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try data.write(to: contents.appendingPathComponent("Info.plist"))
    }

    private func writeFile(at url: URL, size: Int) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 0x41, count: size).write(to: url)
    }
}
