import Darwin
import Foundation
@testable import SpaceGuardApp
import SpaceGuardCore
@testable import SpaceGuardUninstaller
import XCTest

private struct TempDirectoryTrashMover: AppTrashMoving, Sendable {
    let trashRoot: URL
    let failingPaths: Set<String>

    func moveToTrash(at url: URL) throws -> URL {
        if failingPaths.contains(url.path) {
            throw NSError(domain: NSCocoaErrorDomain, code: NSFileWriteNoPermissionError, userInfo: nil)
        }
        try FileManager.default.createDirectory(at: trashRoot, withIntermediateDirectories: true)
        let dest = trashRoot.appendingPathComponent("\(UUID().uuidString)-\(url.lastPathComponent)")
        try FileManager.default.moveItem(at: url, to: dest)
        return dest
    }
}

final class AppCompleteUninstallExecutorTests: XCTestCase {
    private func makeTempDir() throws -> URL {
        let dir = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("SG10-ExecTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func fileIdentity(at path: String) throws -> FileIdentity {
        var info = stat()
        XCTAssertEqual(Darwin.lstat(path, &info), 0)
        return FileIdentity(
            volumeID: UInt64(UInt32(bitPattern: info.st_dev)),
            fileID: UInt64(info.st_ino)
        )
    }

    func testExecutorMovesAppAndAllSelectedCachesWhileKeepingUnselectedAndProtectedItems() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let home = root.appendingPathComponent("Home", isDirectory: true)
        let apps = root.appendingPathComponent("Applications", isDirectory: true)
        let trash = root.appendingPathComponent("MockTrash", isDirectory: true)

        let appURL = apps.appendingPathComponent("Sample.app", isDirectory: true)
        try FileManager.default.createDirectory(at: appURL, withIntermediateDirectories: true)
        try Data(repeating: 1, count: 4096).write(to: appURL.appendingPathComponent("bin"))

        let cacheURL = home.appendingPathComponent("Library/Caches/com.acme.sample", isDirectory: true)
        try FileManager.default.createDirectory(at: cacheURL, withIntermediateDirectories: true)
        try Data(repeating: 2, count: 8192).write(to: cacheURL.appendingPathComponent("data.cache"))

        let prefURL = home.appendingPathComponent("Library/Preferences/com.acme.sample.plist")
        try FileManager.default.createDirectory(at: prefURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 3, count: 1024).write(to: prefURL)

        let keepURL = home.appendingPathComponent("Library/Application Support/Sample", isDirectory: true)
        try FileManager.default.createDirectory(at: keepURL, withIntermediateDirectories: true)

        let scanResult = AppUninstallScanResult(
            appPath: appURL.path,
            appIdentity: try fileIdentity(at: appURL.path),
            appBundleID: "com.acme.sample",
            appName: "Sample",
            appAllocatedBytes: 4096,
            artifacts: [
                AppUninstallArtifact(
                    path: cacheURL.path,
                    displayName: "com.acme.sample",
                    category: .caches,
                    isDirectory: true,
                    identity: try fileIdentity(at: cacheURL.path),
                    allocatedBytes: 8192,
                    reason: "缓存目录",
                    protection: .none
                ),
                AppUninstallArtifact(
                    path: prefURL.path,
                    displayName: "com.acme.sample.plist",
                    category: .preferences,
                    isDirectory: false,
                    identity: try fileIdentity(at: prefURL.path),
                    allocatedBytes: 4096,
                    reason: "偏好设置",
                    protection: .none
                ),
                AppUninstallArtifact(
                    path: keepURL.path,
                    displayName: "Sample",
                    category: .applicationSupport,
                    isDirectory: true,
                    identity: try fileIdentity(at: keepURL.path),
                    allocatedBytes: 4096,
                    reason: "支持目录",
                    protection: .none
                )
            ],
            hasDuplicateAppCopy: false
        )

        let executor = AppCompleteUninstallExecutor(
            denylist: HardcodedDenylist(homeDirectory: home.path),
            trashMover: TempDirectoryTrashMover(trashRoot: trash, failingPaths: []),
            currentBundleID: "com.lorwy.SpaceGuard",
            currentBundlePath: nil
        )

        // 只勾选 cache 与 pref，不勾选 keepURL
        let report = executor.execute(
            scanResult: scanResult,
            selectedArtifactIDs: [cacheURL.path, prefURL.path]
        )

        XCTAssertTrue(report.appBundleMoved)
        XCTAssertEqual(report.movedCount, 3)
        XCTAssertTrue(report.failedOrSkippedResults.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: appURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: cacheURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: prefURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: keepURL.path))
    }

    func testExecutorIsolatesFailuresAndBlocksSymlinkTOCTOU() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let home = root.appendingPathComponent("Home", isDirectory: true)
        let apps = root.appendingPathComponent("Applications", isDirectory: true)
        let trash = root.appendingPathComponent("MockTrash", isDirectory: true)

        let appURL = apps.appendingPathComponent("RaceApp.app", isDirectory: true)
        try FileManager.default.createDirectory(at: appURL, withIntermediateDirectories: true)

        let failingCache = home.appendingPathComponent("Library/Caches/com.acme.race.fail", isDirectory: true)
        try FileManager.default.createDirectory(at: failingCache, withIntermediateDirectories: true)

        let swappedCache = home.appendingPathComponent("Library/Caches/com.acme.race.swap", isDirectory: true)
        try FileManager.default.createDirectory(at: swappedCache, withIntermediateDirectories: true)
        let swappedIdentity = try fileIdentity(at: swappedCache.path)

        let okCache = home.appendingPathComponent("Library/Caches/com.acme.race.ok", isDirectory: true)
        try FileManager.default.createDirectory(at: okCache, withIntermediateDirectories: true)

        let scanResult = AppUninstallScanResult(
            appPath: appURL.path,
            appIdentity: try fileIdentity(at: appURL.path),
            appBundleID: "com.acme.race",
            appName: "RaceApp",
            appAllocatedBytes: 4096,
            artifacts: [
                AppUninstallArtifact(
                    path: failingCache.path,
                    displayName: "fail",
                    category: .caches,
                    isDirectory: true,
                    identity: try fileIdentity(at: failingCache.path),
                    allocatedBytes: 4096,
                    reason: "缓存",
                    protection: .none
                ),
                AppUninstallArtifact(
                    path: swappedCache.path,
                    displayName: "swap",
                    category: .caches,
                    isDirectory: true,
                    identity: swappedIdentity,
                    allocatedBytes: 4096,
                    reason: "缓存",
                    protection: .none
                ),
                AppUninstallArtifact(
                    path: okCache.path,
                    displayName: "ok",
                    category: .caches,
                    isDirectory: true,
                    identity: try fileIdentity(at: okCache.path),
                    allocatedBytes: 4096,
                    reason: "缓存",
                    protection: .none
                )
            ],
            hasDuplicateAppCopy: false
        )

        // 模拟扫描后、执行前目标被替换为符号链接
        let externalVictim = root.appendingPathComponent("victim", isDirectory: true)
        try FileManager.default.createDirectory(at: externalVictim, withIntermediateDirectories: true)
        try FileManager.default.removeItem(at: swappedCache)
        try FileManager.default.createSymbolicLink(at: swappedCache, withDestinationURL: externalVictim)

        let executor = AppCompleteUninstallExecutor(
            denylist: HardcodedDenylist(homeDirectory: home.path),
            trashMover: TempDirectoryTrashMover(trashRoot: trash, failingPaths: [failingCache.path]),
            currentBundleID: "com.lorwy.SpaceGuard",
            currentBundlePath: nil
        )

        let report = executor.execute(
            scanResult: scanResult,
            selectedArtifactIDs: scanResult.defaultSelectedArtifactIDs
        )

        XCTAssertTrue(report.appBundleMoved)
        XCTAssertEqual(report.movedCount, 2) // app + okCache
        XCTAssertEqual(report.failedOrSkippedResults.count, 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: okCache.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: externalVictim.path))
    }

    func testExecutorBlocksParentDirectorySymlinkEscape() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let home = root.appendingPathComponent("Home", isDirectory: true)
        let apps = root.appendingPathComponent("Applications", isDirectory: true)
        let trash = root.appendingPathComponent("MockTrash", isDirectory: true)

        let appURL = apps.appendingPathComponent("EscapeApp.app", isDirectory: true)
        try FileManager.default.createDirectory(at: appURL, withIntermediateDirectories: true)

        // 构造中间父目录指向 ~/.ssh 的符号链接逃逸场景
        let sshDir = home.appendingPathComponent(".ssh", isDirectory: true)
        try FileManager.default.createDirectory(at: sshDir, withIntermediateDirectories: true)
        let sshKey = sshDir.appendingPathComponent("id_rsa")
        try Data("secret-key".utf8).write(to: sshKey)
        let sshKeyID = try fileIdentity(at: sshKey.path)

        let cachesDir = home.appendingPathComponent("Library/Caches", isDirectory: true)
        try FileManager.default.createDirectory(at: cachesDir, withIntermediateDirectories: true)
        let symlinkParent = cachesDir.appendingPathComponent("com.acme.escape")
        try FileManager.default.createSymbolicLink(at: symlinkParent, withDestinationURL: sshDir)

        let escapedTargetPath = symlinkParent.appendingPathComponent("id_rsa").path
        let scanResult = AppUninstallScanResult(
            appPath: appURL.path,
            appIdentity: try fileIdentity(at: appURL.path),
            appBundleID: "com.acme.escape",
            appName: "EscapeApp",
            appAllocatedBytes: 4096,
            artifacts: [
                AppUninstallArtifact(
                    path: escapedTargetPath,
                    displayName: "id_rsa",
                    category: .caches,
                    isDirectory: false,
                    identity: sshKeyID,
                    allocatedBytes: 4096,
                    reason: "测试父目录符号链接逃逸",
                    protection: .none
                )
            ],
            hasDuplicateAppCopy: false
        )

        let executor = AppCompleteUninstallExecutor(
            denylist: HardcodedDenylist(homeDirectory: home.path),
            trashMover: TempDirectoryTrashMover(trashRoot: trash, failingPaths: []),
            currentBundleID: "com.lorwy.SpaceGuard",
            currentBundlePath: nil
        )

        let report = executor.execute(
            scanResult: scanResult,
            selectedArtifactIDs: [escapedTargetPath]
        )

        XCTAssertTrue(report.appBundleMoved)
        XCTAssertEqual(report.movedCount, 1)
        XCTAssertEqual(report.failedOrSkippedResults.count, 1)
        if case let .skipped(msg) = report.failedOrSkippedResults[0].outcome {
            XCTAssertEqual(msg.key, "cleaner.error.parent_symlink_blocked")
        } else {
            XCTFail("期望通过父目录符号链接拦截跳过")
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: sshKey.path), "受保护密钥文件绝不能被移走")
    }

    /// P0-2 回归测试：应用本体移除失败时必须立即熔断中止，模拟移动器仅收到本体 1 次调用，所有关联数据完好保留。
    func testExecutorAbortsImmediatelyWhenAppBundleMoveFails() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let home = root.appendingPathComponent("Home", isDirectory: true)
        let apps = root.appendingPathComponent("Applications", isDirectory: true)
        let trash = root.appendingPathComponent("MockTrash", isDirectory: true)
        try FileManager.default.createDirectory(at: apps, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)

        let appURL = apps.appendingPathComponent("StillUsed.app", isDirectory: true)
        try FileManager.default.createDirectory(at: appURL, withIntermediateDirectories: true)
        let cacheDir = home.appendingPathComponent("Library/Caches/com.acme.stillused", isDirectory: true)
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        let supportDir = home.appendingPathComponent("Library/Application Support/com.acme.stillused", isDirectory: true)
        try FileManager.default.createDirectory(at: supportDir, withIntermediateDirectories: true)

        let appID = try fileIdentity(at: appURL.path)
        let cacheID = try fileIdentity(at: cacheDir.path)
        let supportID = try fileIdentity(at: supportDir.path)

        let scanResult = AppUninstallScanResult(
            appPath: appURL.path,
            appIdentity: appID,
            appBundleID: "com.acme.stillused",
            appName: "StillUsed",
            appAllocatedBytes: 4096,
            artifacts: [
                AppUninstallArtifact(
                    path: cacheDir.path,
                    displayName: "com.acme.stillused",
                    category: .caches,
                    isDirectory: true,
                    identity: cacheID,
                    allocatedBytes: 4096,
                    reason: "cache",
                    protection: .none,
                    defaultSelected: true
                ),
                AppUninstallArtifact(
                    path: supportDir.path,
                    displayName: "com.acme.stillused",
                    category: .applicationSupport,
                    isDirectory: true,
                    identity: supportID,
                    allocatedBytes: 4096,
                    reason: "support",
                    protection: .none,
                    defaultSelected: false
                )
            ],
            hasDuplicateAppCopy: false
        )

        final class CountingFailingMover: AppTrashMoving, @unchecked Sendable {
            let failingPath: String
            var attemptedPaths: [String] = []
            init(failingPath: String) { self.failingPath = failingPath }
            func moveToTrash(at url: URL) throws -> URL {
                attemptedPaths.append(url.path)
                if url.path == failingPath {
                    throw NSError(domain: NSCocoaErrorDomain, code: NSFileWriteNoPermissionError)
                }
                return url
            }
        }

        let canonicalAppPath = HardcodedDenylist(homeDirectory: home.path).normalizePath(appURL.path) ?? appURL.path
        let mover = CountingFailingMover(failingPath: canonicalAppPath)
        let executor = AppCompleteUninstallExecutor(
            denylist: HardcodedDenylist(homeDirectory: home.path),
            trashMover: mover,
            currentBundleID: "org.example.other",
            currentBundlePath: nil
        )

        let report = executor.execute(
            scanResult: scanResult,
            selectedArtifactIDs: [cacheDir.path, supportDir.path]
        )

        XCTAssertFalse(report.appBundleMoved)
        XCTAssertEqual(mover.attemptedPaths.count, 1, "本体失败后绝不应再对任何关联文件调用移动器")
        XCTAssertTrue(FileManager.default.fileExists(atPath: cacheDir.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: supportDir.path))
        let abortedArtifacts = report.itemResults.filter { !$0.isAppBundle }
        XCTAssertEqual(abortedArtifacts.count, 2)
        for item in abortedArtifacts {
            if case let .skipped(msg) = item.outcome {
                XCTAssertEqual(msg.key, "uninstall.error.aborted_app_not_moved")
            } else {
                XCTFail("期望关联项被标记为中止跳过")
            }
        }
    }
}
