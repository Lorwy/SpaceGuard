import Foundation
import SpaceGuardCore
import SpaceGuardUninstaller
import XCTest

final class DevEnvironmentScannerTests: XCTestCase {
    private var rootURL: URL!
    private var homeURL: URL!

    override func setUpWithError() throws {
        rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("spaceguard-devenv-tests-\(UUID().uuidString)", isDirectory: true)
        homeURL = rootURL.appendingPathComponent("Home", isDirectory: true)
        try FileManager.default.createDirectory(at: homeURL, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let rootURL {
            try? FileManager.default.removeItem(at: rootURL)
        }
    }

    func testScansHomebrewStandaloneFFmpegAppLinkedCLIAndRuntimesWithoutDuplication() throws {
        // 1. 构造模拟 Homebrew 根目录（Cellar + Caskroom + bin）
        let brewRoot = rootURL.appendingPathComponent("homebrew", isDirectory: true)
        let brewBin = brewRoot.appendingPathComponent("bin", isDirectory: true)
        let ripgrepCellar = brewRoot.appendingPathComponent("Cellar/ripgrep/14.1.0/bin", isDirectory: true)
        let ghosttyCask = brewRoot.appendingPathComponent("Caskroom/ghostty/1.1.0", isDirectory: true)
        try FileManager.default.createDirectory(at: brewBin, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: ripgrepCellar, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: ghosttyCask, withIntermediateDirectories: true)

        let rgBinary = ripgrepCellar.appendingPathComponent("rg")
        try makeExecutable(at: rgBinary)
        // 指向 Cellar 的符号链接应归入 Homebrew，不应在独立 CLI 中重复出现
        try FileManager.default.createSymbolicLink(
            at: brewBin.appendingPathComponent("rg"),
            withDestinationURL: rgBinary
        )

        // 2. 构造非 Brew 独立安装的 ffmpeg 二进制（用户手动放入 ~/.local/bin）
        let localBin = homeURL.appendingPathComponent(".local/bin", isDirectory: true)
        try FileManager.default.createDirectory(at: localBin, withIntermediateDirectories: true)
        let standaloneFFmpeg = localBin.appendingPathComponent("ffmpeg")
        try makeExecutable(at: standaloneFFmpeg)
        // 普通非可执行文本文件不应被列为 CLI 工具
        try Data("notes".utf8).write(to: localBin.appendingPathComponent("README.txt"))

        // 3. 构造指向某 .app 内部的 CLI 链接（如 VSCode 的 code 命令）
        let appExe = rootURL.appendingPathComponent("FakeIDE.app/Contents/Resources/app/bin/code")
        try FileManager.default.createDirectory(at: appExe.deletingLastPathComponent(), withIntermediateDirectories: true)
        try makeExecutable(at: appExe)
        try FileManager.default.createSymbolicLink(
            at: localBin.appendingPathComponent("code"),
            withDestinationURL: appExe
        )

        // 4. 构造模拟开发运行时目录（如 .rustup 与 .ollama/models）
        let rustupDir = homeURL.appendingPathComponent(".rustup", isDirectory: true)
        try FileManager.default.createDirectory(at: rustupDir, withIntermediateDirectories: true)
        try Data(repeating: 0x55, count: 4096).write(to: rustupDir.appendingPathComponent("toolchain.bin"))

        let scanner = DevEnvironmentScanner(
            homeDirectory: homeURL,
            homebrewRoots: [brewRoot],
            standaloneBinDirectories: [brewBin, localBin],
            extraRuntimeLocations: [
                ("Rust Toolchains (rustup)", rustupDir.path, "Rustup", "测试 Rust 工具链", nil)
            ],
            denylist: HardcodedDenylist(homeDirectory: homeURL.path)
        )

        let result = scanner.scan(includeSizes: true)

        // 验证 Homebrew Formula 与 Cask
        let rgFormula = try XCTUnwrap(result.items.first(where: { $0.name == "ripgrep" && $0.category == .homebrew }))
        XCTAssertEqual(rgFormula.version, "14.1.0")
        if case let .homebrewCommand(_, args, cmd) = rgFormula.removalKind {
            XCTAssertEqual(args, ["uninstall", "ripgrep"])
            XCTAssertEqual(cmd, "brew uninstall ripgrep")
        } else {
            XCTFail("Expected homebrewCommand for formula")
        }

        let ghostty = try XCTUnwrap(result.items.first(where: { $0.name == "ghostty" && $0.category == .homebrew }))
        if case let .homebrewCommand(_, args, _) = ghostty.removalKind {
            XCTAssertEqual(args, ["uninstall", "--cask", "ghostty"])
        } else {
            XCTFail("Expected homebrewCommand for cask")
        }

        // 验证指向 Cellar 的 rg 符号链接没有重复出现在 standaloneCLI
        XCTAssertFalse(result.items.contains(where: { $0.name == "rg" && $0.category == .standaloneCLI }))

        // 验证独立安装的 ffmpeg 被识别为非 Brew 独立 CLI 且支持移入废纸篓
        let ffmpeg = try XCTUnwrap(result.items.first(where: { $0.name == "ffmpeg" && $0.category == .standaloneCLI }))
        XCTAssertEqual(ffmpeg.sourceBadge, "独立安装 (非 Brew)")
        XCTAssertEqual(ffmpeg.removalKind, .moveToTrash)

        // 验证非可执行 README.txt 未被收入
        XCTAssertFalse(result.items.contains(where: { $0.name == "README.txt" }))

        // 验证 .app 内部 CLI 链接被识别为 managedByApp
        let codeCLI = try XCTUnwrap(result.items.first(where: { $0.name == "code" && $0.category == .standaloneCLI }))
        if case let .managedByApp(appPath) = codeCLI.removalKind {
            XCTAssertTrue(appPath.hasSuffix("FakeIDE.app"))
        } else {
            XCTFail("Expected managedByApp for app-bundled CLI")
        }

        // 验证运行时环境
        let rustup = try XCTUnwrap(result.items.first(where: { $0.sourceBadge == "Rustup" && $0.category == .runtimeEnvironment }))
        XCTAssertEqual(rustup.removalKind, .moveToTrash)
    }

    /// P1-6 回归测试：Gradle 与 Maven 清理目标必须限定在缓存/仓库子目录，绝不把包含用户配置的 ~/.gradle 或 ~/.m2 整体列入移除目标。
    func testGradleAndMavenTargetsScopeToCacheSubdirectoriesAndPreserveConfigFiles() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("SG-DevConfigScope-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let gradleCaches = root.appendingPathComponent(".gradle/caches", isDirectory: true)
        let mavenRepo = root.appendingPathComponent(".m2/repository", isDirectory: true)
        try FileManager.default.createDirectory(at: gradleCaches, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: mavenRepo, withIntermediateDirectories: true)
        try Data("org.gradle.daemon=true".utf8).write(to: root.appendingPathComponent(".gradle/gradle.properties"))
        try Data("<settings/>".utf8).write(to: root.appendingPathComponent(".m2/settings.xml"))

        let scanner = DevEnvironmentScanner(
            homeDirectory: root,
            homebrewRoots: [],
            standaloneBinDirectories: []
        )
        let result = scanner.scan(includeSizes: false)
        let runtimePaths = Set(result.items.filter { $0.category == .runtimeEnvironment }.map(\.path))

        XCTAssertTrue(runtimePaths.contains { $0.hasSuffix("/.gradle/caches") }, "Gradle 应精准指向 ~/.gradle/caches")
        XCTAssertFalse(runtimePaths.contains { $0.hasSuffix("/.gradle") }, "绝不能将包含 gradle.properties 的 ~/.gradle 整体列为清理项")
        XCTAssertTrue(runtimePaths.contains { $0.hasSuffix("/.m2/repository") }, "Maven 应精准指向 ~/.m2/repository")
        XCTAssertFalse(runtimePaths.contains { $0.hasSuffix("/.m2") }, "绝不能将包含 settings.xml 的 ~/.m2 整体列为清理项")
    }

    private func makeExecutable(at url: URL) throws {
        try Data("#!/bin/sh\necho ok\n".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }
}
