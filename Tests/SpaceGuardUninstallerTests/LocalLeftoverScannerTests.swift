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

    func testDetectsHiddenDotDirectoriesAndXDGWhileProtectingCredentialsDotfilesAndInstalledApps() throws {
        // 1. 已安装应用（含带空格名称 Clash Verge -> 不应误判 ~/.clash-verge）
        try makeFakeApp(in: appsURL, name: "Clash Verge", bundleID: "io.github.clashverge")

        // 2. 废纸篓中刚删除的应用：Old Note.app -> 家目录 ~/.old-note 应被识别为高置信残留
        let trashURL = homeURL.appendingPathComponent(".Trash", isDirectory: true)
        try FileManager.default.createDirectory(at: trashURL, withIntermediateDirectories: true)
        try makeFakeApp(in: trashURL, name: "Old Note", bundleID: "com.acme.oldnote")

        // 3. 构造各类隐藏目录与保护对象
        // 应该被扫出来的隐藏目录：
        try writeFile(at: homeURL.appendingPathComponent(".old-note/db.sqlite"), size: 4096)
        try writeFile(at: homeURL.appendingPathComponent(".legacyapp/state.dat"), size: 2048)
        try writeFile(at: homeURL.appendingPathComponent(".config/forgotten-gui/settings.toml"), size: 1024)
        try writeFile(at: homeURL.appendingPathComponent(".cache/forgotten-cache/blob.bin"), size: 2048)
        try writeFile(at: homeURL.appendingPathComponent("Library/Application Support/.hidden-plugin/data.bin"), size: 1024)
        try writeFile(at: homeURL.appendingPathComponent("Library/Group Containers/ABCD1234EF.com.deadapp.suite/store.db"), size: 2048)

        // 绝对不能被误判为残留的隐藏项：
        try writeFile(at: homeURL.appendingPathComponent(".clash-verge/config.yaml"), size: 1024) // 已安装应用
        try writeFile(at: homeURL.appendingPathComponent(".ssh/id_ed25519"), size: 512)          // 凭据密钥
        try writeFile(at: homeURL.appendingPathComponent(".gnupg/trustdb.gpg"), size: 512)       // 凭据密钥
        try writeFile(at: homeURL.appendingPathComponent(".gradle/caches/a.jar"), size: 4096)    // 开发工具链（归属开发环境页）
        try writeFile(at: homeURL.appendingPathComponent(".npm/_cacache/index"), size: 1024)     // 开发工具链
        try writeFile(at: homeURL.appendingPathComponent(".zshrc"), size: 256)                   // 单文件 dotfile
        try writeFile(at: homeURL.appendingPathComponent(".gitconfig"), size: 256)               // 单文件 dotfile

        let scanner = LocalLeftoverScanner(
            homeDirectory: homeURL,
            applicationRoots: [appsURL],
            denylist: HardcodedDenylist(homeDirectory: homeURL.path)
        )
        let result = scanner.scan(includeSizes: true)

        // 验证匹配废纸篓的 ~/.old-note 命中高置信
        let oldNoteGroup = try XCTUnwrap(result.groups.first(where: { $0.id == "old-note" }))
        XCTAssertTrue(oldNoteGroup.foundMatchingAppInTrash)
        XCTAssertEqual(oldNoteGroup.confidence, .high)
        XCTAssertEqual(oldNoteGroup.items.first?.locationLabel, "~ 隐藏目录")

        // 验证普通家目录 ~/.legacyapp 被扫出，且标记为 reviewNeeded（默认不勾选）
        let legacyGroup = try XCTUnwrap(result.groups.first(where: { $0.id == "legacyapp" }))
        XCTAssertEqual(legacyGroup.confidence, .reviewNeeded)
        XCTAssertFalse(legacyGroup.items.first?.defaultSelected ?? true)
        XCTAssertEqual(legacyGroup.items.first?.locationLabel, "~ 隐藏目录")

        // 验证 ~/.config、~/.cache、Library 内隐藏目录、Group Containers 均被扫出
        XCTAssertTrue(result.groups.contains(where: { $0.id == "forgotten-gui" && $0.items.first?.locationLabel == "~/.config" }))
        XCTAssertTrue(result.groups.contains(where: { $0.id == "forgotten-cache" && $0.items.first?.locationLabel == "~/.cache" }))
        XCTAssertTrue(result.groups.contains(where: { $0.id == "hidden-plugin" && $0.items.first?.locationLabel == "Application Support" }))
        let groupContainer = try XCTUnwrap(result.groups.first(where: { $0.id == "com.deadapp.suite" }))
        XCTAssertEqual(groupContainer.confidence, .reviewNeeded, "非废纸篓命中的 Group Containers 用户数据不应仅凭反向域名直接预选")
        XCTAssertFalse(groupContainer.items.first?.defaultSelected ?? true)
        XCTAssertEqual(groupContainer.items.first?.locationLabel, "Group Containers")

        // 验证保护项全部排除
        let allKeys = Set(result.groups.map(\.id))
        XCTAssertFalse(allKeys.contains("clash-verge"))
        XCTAssertFalse(allKeys.contains("ssh"))
        XCTAssertFalse(allKeys.contains("gnupg"))
        XCTAssertFalse(allKeys.contains("gradle"))
        XCTAssertFalse(allKeys.contains("npm"))
        XCTAssertFalse(allKeys.contains("zshrc"))
        XCTAssertFalse(allKeys.contains("gitconfig"))
        XCTAssertFalse(allKeys.contains("trash"))
    }

    /// P0-4 回归测试：安装根目录扫描失败（覆盖不完整）时，必须降级为待核实且严禁预选任何高置信残留。
    func testIncompleteApplicationRootCoverageDowngradesAllCandidatesAndPreselectsNothing() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("SG-LeftoverIncomplete-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let homeURL = root.appendingPathComponent("Home", isDirectory: true)
        let invalidRoot = root.appendingPathComponent("InvalidRoot")
        try FileManager.default.createDirectory(at: homeURL, withIntermediateDirectories: true)
        try Data([1]).write(to: invalidRoot) // 用普通文件模拟无效安装目录根

        try writeFile(at: homeURL.appendingPathComponent("Library/Application Support/com.example.editor.pro/pro.db"), size: 4096)
        try writeFile(at: homeURL.appendingPathComponent("Library/Caches/com.example.editor.pro/c.bin"), size: 4096)

        let scanner = LocalLeftoverScanner(
            homeDirectory: homeURL,
            applicationRoots: [invalidRoot],
            denylist: HardcodedDenylist(homeDirectory: homeURL.path)
        )
        let result = scanner.scan(includeSizes: false)

        XCTAssertTrue(result.hasIncompleteAppCoverage, "无效安装根必须标记为应用覆盖不完整")
        XCTAssertFalse(result.coverageIssues.isEmpty)
        XCTAssertFalse(result.coverageIssueMessages.isEmpty, "应提供结构化多语言覆盖提示，而非仅暴露内部英文错误码")
        XCTAssertTrue(result.coverageIssueMessages.contains { $0.key == "leftovers.coverage.root_issue" })
        XCTAssertTrue(result.defaultSelectedIDs.isEmpty, "覆盖不完整时绝不能默认勾选任何残留项")
        XCTAssertTrue(result.allItems.allSatisfy { $0.confidence == .reviewNeeded && !$0.defaultSelected })
    }

    /// 回归测试：兼容 Apple Silicon Mac App Store 的 iOS/iPadOS `Wrapper/<Inner>.app/Info.plist` 应用结构，
    /// 并验证非目录 `.app` 替身不会误伤同名应用数据，同时未核验应用包会生成本地化提示消息而非裸调试码。
    func testWrapperAppIsRecognizedAndAliasAppNameIsProtectedWithLocalizedCoverageNotice() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("SG-LeftoverWrapperAlias-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let homeURL = root.appendingPathComponent("Home", isDirectory: true)
        let appsRoot = root.appendingPathComponent("Applications", isDirectory: true)
        try FileManager.default.createDirectory(at: homeURL, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: appsRoot, withIntermediateDirectories: true)

        // 1. 构造 iOS/iPadOS Wrapper 结构应用：FooMobile.app/Wrapper/FooMobile.app/Info.plist
        let innerApp = appsRoot.appendingPathComponent("FooMobile.app/Wrapper/FooMobile.app", isDirectory: true)
        try FileManager.default.createDirectory(at: innerApp, withIntermediateDirectories: true)
        let plist: [String: Any] = [
            "CFBundleIdentifier": "com.example.foomobile",
            "CFBundleDisplayName": "FooMobile",
            "CFBundleShortVersionString": "2.0"
        ]
        let plistData = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try plistData.write(to: innerApp.appendingPathComponent("Info.plist"))

        // 2. 构造普通文件形式的 `.app` 替身（模拟非标准 Finder 替身文件）
        let aliasApp = appsRoot.appendingPathComponent("MyAliasBrowser.app")
        try Data("alias-placeholder".utf8).write(to: aliasApp)

        // 分别创建 Wrapper 应用的数据、替身同名应用的数据以及真实孤儿数据
        try writeFile(at: homeURL.appendingPathComponent("Library/Caches/com.example.foomobile/cache.bin"), size: 4096)
        try writeFile(at: homeURL.appendingPathComponent("Library/Caches/MyAliasBrowser/cache.bin"), size: 4096)
        try writeFile(at: homeURL.appendingPathComponent("Library/Caches/com.orphan.demo/old.bin"), size: 4096)

        let scanner = LocalLeftoverScanner(
            homeDirectory: homeURL,
            applicationRoots: [appsRoot],
            denylist: HardcodedDenylist(homeDirectory: homeURL.path)
        )
        let result = scanner.scan(includeSizes: false)

        // Wrapper 应用必须被正确识别，不能误判为残留
        XCTAssertEqual(result.installedAppCount, 1)
        let groupKeys = Set(result.groups.map(\.id))
        XCTAssertFalse(groupKeys.contains("com.example.foomobile"), "Wrapper 结构的 iOS/iPadOS 应用数据绝不能判为残留")
        XCTAssertFalse(groupKeys.contains("myaliasbrowser"), "普通文件形式的 .app 替身同名数据应被保守保护")
        XCTAssertTrue(groupKeys.contains("com.orphan.demo"))

        // 非标准替身触发 1 项未核验跳过：应提供本地化消息 key 且取消自动勾选
        XCTAssertTrue(result.hasIncompleteAppCoverage)
        XCTAssertEqual(result.coverageIssueMessages.map(\.key), ["leftovers.coverage.unverified_apps"])
        XCTAssertEqual(result.coverageIssueMessages.first?.arguments, ["1"])
        XCTAssertTrue(result.defaultSelectedIDs.isEmpty)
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
