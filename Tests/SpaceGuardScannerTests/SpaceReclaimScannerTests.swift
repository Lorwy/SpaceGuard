import Darwin
import Foundation
import SpaceGuardCore
@testable import SpaceGuardScanner
import XCTest

final class SpaceReclaimScannerTests: XCTestCase {
    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func writeBytes(_ count: Int, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 0x5A, count: count).write(to: url)
    }

    func testScanCategorizedReclaimablesClassifiesBuildTempLogsAndInstallersAndRespectsDenylist() throws {
        let sandbox = try makeTempDir("SG-ReclaimCat")
        defer { try? FileManager.default.removeItem(at: sandbox) }

        let fakeHome = sandbox.appendingPathComponent("Home", isDirectory: true)
        let fakeTmp = sandbox.appendingPathComponent("Tmp", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: fakeTmp, withIntermediateDirectories: true)

        // 1. Xcode 构建产物（推荐）与归档（需核对）
        let derivedProject = fakeHome.appendingPathComponent("Library/Developer/Xcode/DerivedData/DemoApp-xyz", isDirectory: true)
        try writeBytes(65_536, to: derivedProject.appendingPathComponent("Build.o"))

        let archiveEntry = fakeHome.appendingPathComponent("Library/Developer/Xcode/Archives/2026-12-26", isDirectory: true)
        try writeBytes(65_536, to: archiveEntry.appendingPathComponent("Demo.xcarchive"))

        // 2. 第三方应用缓存（收录）与系统缓存（跳过）
        let thirdPartyCache = fakeHome.appendingPathComponent("Library/Caches/com.example.HeavyApp", isDirectory: true)
        try writeBytes(49_152, to: thirdPartyCache.appendingPathComponent("blob.cache"))
        let appleCache = fakeHome.appendingPathComponent("Library/Caches/com.apple.SystemStuff", isDirectory: true)
        try writeBytes(65_536, to: appleCache.appendingPathComponent("sys.cache"))

        // 3. 临时目录（当前用户拥有，收录）
        let tmpScratch = fakeTmp.appendingPathComponent("scratch-build", isDirectory: true)
        try writeBytes(32_768, to: tmpScratch.appendingPathComponent("temp.bin"))

        // 4. 日志目录与崩溃报告分别归类
        let logDir = fakeHome.appendingPathComponent("Library/Logs/MyDaemon", isDirectory: true)
        try writeBytes(32_768, to: logDir.appendingPathComponent("daemon.log"))
        let diagDir = fakeHome.appendingPathComponent("Library/Logs/DiagnosticReports", isDirectory: true)
        try writeBytes(32_768, to: diagDir.appendingPathComponent("App-2026.ips"))

        // 5. 下载安装包（需核对）
        let dmgFile = fakeHome.appendingPathComponent("Downloads/Installer-1.0.dmg")
        try writeBytes(98_304, to: dmgFile)

        let scanner = SpaceReclaimScanner(
            homeDirectory: fakeHome,
            temporaryDirectory: fakeTmp,
            throttled: false
        )
        let items = scanner.scanCategorizedReclaimables(minItemBytes: 8_192)
        let byPath = Dictionary(uniqueKeysWithValues: items.map { ($0.path, $0) })

        XCTAssertEqual(byPath[derivedProject.path]?.category, .buildAndDevCache)
        XCTAssertEqual(byPath[derivedProject.path]?.safety, .safeRecommended)

        XCTAssertEqual(byPath[archiveEntry.path]?.category, .buildAndDevCache)
        XCTAssertEqual(byPath[archiveEntry.path]?.safety, .reviewRequired)

        XCTAssertEqual(byPath[thirdPartyCache.path]?.category, .appCaches)
        XCTAssertNil(byPath[appleCache.path], "com.apple.* 系统缓存不应列入清理候选")

        XCTAssertEqual(byPath[tmpScratch.path]?.category, .systemTemp)
        XCTAssertEqual(byPath[logDir.path]?.category, .appLogs)
        XCTAssertEqual(byPath[diagDir.path]?.category, .crashReports)

        XCTAssertEqual(byPath[dmgFile.path]?.category, .downloadsInstallers)
        XCTAssertEqual(byPath[dmgFile.path]?.safety, .reviewRequired)

        // 校验默认仅勾选 .safeRecommended
        let result = SpaceReclaimScanResult(
            reclaimItems: items,
            largeFiles: [],
            heavyDirectories: [],
            scannedRootPath: fakeHome.path,
            thresholdBytes: 65_536,
            visitedEntries: 10,
            scannedAt: Date()
        )
        XCTAssertTrue(result.defaultSelectedReclaimIDs.contains(derivedProject.path))
        XCTAssertTrue(result.defaultSelectedReclaimIDs.contains(thirdPartyCache.path))
        XCTAssertFalse(result.defaultSelectedReclaimIDs.contains(archiveEntry.path))
        XCTAssertFalse(result.defaultSelectedReclaimIDs.contains(dmgFile.path))
    }

    func testScanLargeFilesAndHeavyDirectoriesDistinguishesDirectFileClustersFromShellParentDirs() throws {
        let sandbox = try makeTempDir("SG-ReclaimLarge")
        defer { try? FileManager.default.removeItem(at: sandbox) }

        let fakeHome = sandbox.appendingPathComponent("Home", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)

        // 1. 纯叶密集目录：3 个 40 KiB 文件合计 120 KiB（单文件 < 100 KiB，但直属合计 >= 100 KiB）
        let clipsDir = fakeHome.appendingPathComponent("Videos/Clips", isDirectory: true)
        for idx in 1...3 {
            try writeBytes(40_960, to: clipsDir.appendingPathComponent("clip-\(idx).mov"))
        }

        // 2. 壳父目录：Projects 仅 1 个 4 KiB README，但子目录有 1 个 160 KiB 大文件
        let projectsDir = fakeHome.appendingPathComponent("Projects", isDirectory: true)
        try writeBytes(4_096, to: projectsDir.appendingPathComponent("README.md"))
        let bigAsset = projectsDir.appendingPathComponent("AppA/movie.mp4")
        try writeBytes(163_840, to: bigAsset)

        // 3. 混合密集目录：直属 3 个 40 KiB 文件 + 1 个含 32 KiB 文件的子目录（直属占比 ~79% >= 40%）
        let mixedDir = fakeHome.appendingPathComponent("MixedFolder", isDirectory: true)
        for idx in 1...3 {
            try writeBytes(40_960, to: mixedDir.appendingPathComponent("dump-\(idx).log"))
        }
        try writeBytes(32_768, to: mixedDir.appendingPathComponent("SubKeep/important.dat"))

        // 4. 受 Denylist 保护的 ~/.ssh 大文件（绝不能出现）
        try writeBytes(163_840, to: fakeHome.appendingPathComponent(".ssh/giant.key"))

        // 5. 嵌套在 .app 内部的大文件（绝不能拆包列出）
        try writeBytes(163_840, to: fakeHome.appendingPathComponent("Apps/Demo.app/Contents/MacOS/Demo"))

        let scanner = SpaceReclaimScanner(homeDirectory: fakeHome, throttled: false)
        let (largeFiles, heavyDirs, visited) = scanner.scanLargeFilesAndHeavyDirectories(
            rootURL: fakeHome,
            thresholdBytes: 100_000
        )

        XCTAssertGreaterThan(visited, 0)

        // 大文件：仅命中 Projects/AppA/movie.mp4，跳过 .ssh 与 .app 内部
        let largePaths = Set(largeFiles.map(\.path))
        XCTAssertTrue(largePaths.contains(bigAsset.path))
        XCTAssertFalse(largePaths.contains(where: { $0.contains("/.ssh/") }))
        XCTAssertFalse(largePaths.contains(where: { $0.contains(".app/") }))

        // 直属文件密集大目录：命中 Videos/Clips 与 MixedFolder，不命中壳父目录 Projects / Videos
        let heavyByPath = Dictionary(uniqueKeysWithValues: heavyDirs.map { ($0.path, $0) })
        let clipsItem = try XCTUnwrap(heavyByPath[clipsDir.path])
        XCTAssertTrue(clipsItem.isLeafDirectory)
        XCTAssertEqual(clipsItem.directFileCount, 3)
        XCTAssertEqual(clipsItem.directFileRatio, 1.0, accuracy: 0.01)
        XCTAssertEqual(clipsItem.directFiles.count, 3)
        XCTAssertFalse(clipsItem.directFilesTruncated)
        XCTAssertEqual(Set(clipsItem.directFiles.map(\.name)), ["clip-1.mov", "clip-2.mov", "clip-3.mov"])

        let mixedItem = try XCTUnwrap(heavyByPath[mixedDir.path])
        XCTAssertFalse(mixedItem.isLeafDirectory)
        XCTAssertEqual(mixedItem.subdirectoryCount, 1)
        XCTAssertEqual(mixedItem.directFileCount, 3)
        XCTAssertEqual(mixedItem.directFiles.count, 3)
        XCTAssertGreaterThanOrEqual(mixedItem.directFileRatio, 0.70)

        XCTAssertNil(heavyByPath[projectsDir.path], "仅含子目录的壳父目录不应入选密集大目录")
        XCTAssertNil(heavyByPath[fakeHome.appendingPathComponent("Videos").path])
    }

    func testScanReportsRestrictedSkippedDirectoriesInCoverageNotice() throws {
        let sandbox = try makeTempDir("SG-ReclaimPerm")
        let lockedDir = sandbox.appendingPathComponent("Home/NoReadDir", isDirectory: true)
        defer {
            _ = Darwin.chmod(lockedDir.path, 0o755)
            try? FileManager.default.removeItem(at: sandbox)
        }

        let fakeHome = sandbox.appendingPathComponent("Home", isDirectory: true)
        try writeBytes(16_384, to: lockedDir.appendingPathComponent("secret.bin"))
        XCTAssertEqual(Darwin.chmod(lockedDir.path, 0o000), 0)

        let scanner = SpaceReclaimScanner(homeDirectory: fakeHome, throttled: false)
        let result = scanner.scanAll(largeScanRoot: fakeHome, thresholdBytes: 8_192, minCategoryItemBytes: 8_192)
        if geteuid() != 0 {
            XCTAssertGreaterThanOrEqual(result.skippedDirectoryCount, 1)
            XCTAssertTrue(result.hasCoverageNotice)
        }
    }
}
