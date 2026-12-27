import Darwin
import Foundation
@testable import SpaceGuardApp
import SpaceGuardCore
import SpaceGuardUninstaller
import XCTest

final class LeftoverAndDevCleanupTests: XCTestCase {
    private var rootURL: URL!
    private var trashURL: URL!

    override func setUpWithError() throws {
        rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("spaceguard-cleanup-exec-\(UUID().uuidString)", isDirectory: true)
        trashURL = rootURL.appendingPathComponent("MockTrash", isDirectory: true)
        try FileManager.default.createDirectory(at: trashURL, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let rootURL {
            try? FileManager.default.removeItem(at: rootURL)
        }
    }

    func testLeftoverCleanerMovesValidItemAndRejectsTOCTOUSymlinkSwap() throws {
        let validDir = rootURL.appendingPathComponent("com.old.valid", isDirectory: true)
        try FileManager.default.createDirectory(at: validDir, withIntermediateDirectories: true)
        let validID = try readIdentity(of: validDir.path)

        let swapTarget = rootURL.appendingPathComponent("com.old.swapped", isDirectory: true)
        try FileManager.default.createDirectory(at: swapTarget, withIntermediateDirectories: true)
        let originalSwapID = try readIdentity(of: swapTarget.path)
        // 扫描后、清理前将目标偷偷替换为符号链接（模拟 TOCTOU 攻击）
        try FileManager.default.removeItem(at: swapTarget)
        try FileManager.default.createSymbolicLink(at: swapTarget, withDestinationURL: rootURL)

        let validItem = LocalLeftoverItem(
            path: validDir.path,
            displayName: "com.old.valid",
            locationLabel: "Caches",
            groupKey: "com.old.valid",
            groupDisplayName: "com.old.valid",
            isDirectory: true,
            identity: validID,
            allocatedBytes: 4096,
            modifiedAt: Date(),
            confidence: .high,
            reason: "测试残留",
            foundMatchingAppInTrash: true
        )
        let swappedItem = LocalLeftoverItem(
            path: swapTarget.path,
            displayName: "com.old.swapped",
            locationLabel: "Caches",
            groupKey: "com.old.swapped",
            groupDisplayName: "com.old.swapped",
            isDirectory: true,
            identity: originalSwapID,
            allocatedBytes: 4096,
            modifiedAt: Date(),
            confidence: .high,
            reason: "测试 TOCTOU",
            foundMatchingAppInTrash: false
        )

        let mover = LocalMockTrashMover(trashDirectory: trashURL)
        let cleaner = LocalLeftoverCleaner(
            denylist: HardcodedDenylist(homeDirectory: rootURL.path),
            trashMover: mover
        )
        let report = cleaner.remove(items: [validItem, swappedItem])

        XCTAssertEqual(report.movedCount, 1)
        XCTAssertEqual(report.failedCount, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: validDir.path))
        XCTAssertEqual(report.results[1].message.key, "cleaner.error.symlink_blocked")
        let zhMsg = LocalizedCatalog.shared.resolve(report.results[1].message, localeIdentifier: "zh-Hans")
        let enMsg = LocalizedCatalog.shared.resolve(report.results[1].message, localeIdentifier: "en")
        XCTAssertTrue(zhMsg.contains("符号链接"))
        XCTAssertTrue(enMsg.lowercased().contains("symlink"))
    }

    func testDevEnvironmentRemoverMovesStandaloneBinaryAndBlocksManagedOrProtectedItems() throws {
        let binURL = rootURL.appendingPathComponent("ffmpeg")
        try Data("#!/bin/sh\n".utf8).write(to: binURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binURL.path)
        let binIdentity = try readIdentity(of: binURL.path)

        let standalone = DevEnvironmentItem(
            id: "cli:\(binURL.path)",
            name: "ffmpeg",
            version: nil,
            category: .standaloneCLI,
            sourceBadge: "独立安装 (非 Brew)",
            path: binURL.path,
            resolvedPath: nil,
            identity: binIdentity,
            isDirectory: false,
            allocatedBytes: 4096,
            description: "测试独立二进制",
            removalKind: .moveToTrash
        )
        let managed = DevEnvironmentItem(
            id: "cli:managed",
            name: "code",
            version: nil,
            category: .standaloneCLI,
            sourceBadge: "App 命令行",
            path: "/tmp/code",
            resolvedPath: "/Applications/VSCode.app/Contents/Resources/app/bin/code",
            isDirectory: false,
            allocatedBytes: nil,
            description: "App 内置命令",
            removalKind: .managedByApp(appPath: "/Applications/VSCode.app")
        )

        // 模拟扫描后文件被替换为不同 inode（TOCTOU）以及缺少 identity 快照的情况
        let swappedURL = rootURL.appendingPathComponent("swapped-cli")
        try Data("#!/bin/sh\n".utf8).write(to: swappedURL)
        let oldSwappedID = try readIdentity(of: swappedURL.path)
        try FileManager.default.removeItem(at: swappedURL)
        try Data("#!/bin/sh\necho replaced\n".utf8).write(to: swappedURL)
        let swappedItem = DevEnvironmentItem(
            id: "cli:\(swappedURL.path)",
            name: "swapped-cli",
            version: nil,
            category: .standaloneCLI,
            sourceBadge: "独立安装",
            path: swappedURL.path,
            resolvedPath: nil,
            identity: oldSwappedID,
            isDirectory: false,
            allocatedBytes: 4096,
            description: "测试替换拦截",
            removalKind: .moveToTrash
        )
        let missingIDItem = DevEnvironmentItem(
            id: "cli:missing-id",
            name: "swapped-cli",
            version: nil,
            category: .standaloneCLI,
            sourceBadge: "独立安装",
            path: swappedURL.path,
            resolvedPath: nil,
            identity: nil,
            isDirectory: false,
            allocatedBytes: 4096,
            description: "测试缺身份拦截",
            removalKind: .moveToTrash
        )

        let remover = DevEnvironmentRemover(
            denylist: HardcodedDenylist(homeDirectory: rootURL.path),
            trashMover: LocalMockTrashMover(trashDirectory: trashURL)
        )

        let okOutcome = remover.remove(standalone)
        XCTAssertTrue(okOutcome.succeeded)
        XCTAssertFalse(FileManager.default.fileExists(atPath: binURL.path))

        let blockedOutcome = remover.remove(managed)
        XCTAssertFalse(blockedOutcome.succeeded)

        let swappedOutcome = remover.remove(swappedItem)
        XCTAssertFalse(swappedOutcome.succeeded)
        XCTAssertEqual(swappedOutcome.message.key, "cleaner.error.toctou")
        XCTAssertTrue(FileManager.default.fileExists(atPath: swappedURL.path))

        let missingIDOutcome = remover.remove(missingIDItem)
        XCTAssertFalse(missingIDOutcome.succeeded)
        XCTAssertEqual(missingIDOutcome.message.key, "cleaner.error.missing_identity")
        XCTAssertTrue(FileManager.default.fileExists(atPath: swappedURL.path))
    }

    /// P0-4 回归测试：清理残留前若检测到对应应用已重新安装或正在运行，必须立即阻断跳过。
    func testLeftoverCleanerReverifiesNewlyActiveOrReinstalledAppBeforeMoving() throws {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("SG-LeftoverActiveCheck-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: rootURL) }

        let trashURL = rootURL.appendingPathComponent("MockTrash", isDirectory: true)
        let cacheDir = rootURL.appendingPathComponent("Library/Caches/com.example.revived", isDirectory: true)
        try FileManager.default.createDirectory(at: trashURL, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)

        let item = LocalLeftoverItem(
            path: cacheDir.path,
            displayName: "com.example.revived",
            locationLabel: "Caches",
            groupKey: "com.example.revived",
            groupDisplayName: "Revived",
            isDirectory: true,
            identity: try readIdentity(of: cacheDir.path),
            allocatedBytes: 4096,
            modifiedAt: Date(),
            confidence: .high,
            reason: "test",
            foundMatchingAppInTrash: false
        )

        let cleaner = LocalLeftoverCleaner(
            denylist: HardcodedDenylist(homeDirectory: rootURL.path),
            trashMover: LocalMockTrashMover(trashDirectory: trashURL),
            liveActiveBundleIDsProvider: { ["com.example.revived"] }
        )
        let report = cleaner.remove(items: [item])
        XCTAssertEqual(report.movedCount, 0)
        XCTAssertEqual(report.failedCount, 1)
        XCTAssertEqual(report.results.first?.message.key, "leftovers.error.app_now_active")
        XCTAssertTrue(FileManager.default.fileExists(atPath: cacheDir.path))
    }

    /// P1-7 回归测试：子进程持续输出超过 256 KiB（远超管道 64 KB 缓冲区）时并发排空不死锁；超长阻塞按超时终止。
    func testDevEnvironmentRemoverHandlesLargeSubprocessOutputWithoutDeadlockAndEnforcesTimeout() throws {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("SG-BrewPipeTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: rootURL) }

        let noisyScript = rootURL.appendingPathComponent("noisy-brew.sh")
        // 写出超过 256 KiB 的混合 stdout/stderr 输出，若父进程先 waitUntilExit 再读将必然死锁
        try """
        #!/bin/sh
        /usr/bin/head -c 300000 /dev/zero | /usr/bin/tr '\\0' 'x'
        echo "done-ok" >&2
        """.write(to: noisyScript, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: noisyScript.path)

        let hangingScript = rootURL.appendingPathComponent("hang-brew.sh")
        try """
        #!/bin/sh
        /bin/sleep 10
        """.write(to: hangingScript, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hangingScript.path)

        let noisyRemover = DevEnvironmentRemover(
            denylist: HardcodedDenylist(homeDirectory: rootURL.path),
            trashMover: LocalMockTrashMover(trashDirectory: rootURL.appendingPathComponent("Trash")),
            subprocessTimeoutSeconds: 5.0
        )
        let hangRemover = DevEnvironmentRemover(
            denylist: HardcodedDenylist(homeDirectory: rootURL.path),
            trashMover: LocalMockTrashMover(trashDirectory: rootURL.appendingPathComponent("Trash")),
            subprocessTimeoutSeconds: 0.5
        )

        let noisyItem = DevEnvironmentItem(
            id: "brew:noisy",
            name: "noisy",
            version: "1.0",
            category: .homebrew,
            sourceBadge: "Homebrew",
            path: noisyScript.path,
            resolvedPath: nil,
            identity: nil,
            isDirectory: false,
            allocatedBytes: 0,
            description: "large output probe",
            removalKind: .homebrewCommand(brewExecutable: noisyScript.path, arguments: [], displayCommand: "noisy")
        )
        let noisyOutcome = noisyRemover.remove(noisyItem)
        XCTAssertTrue(noisyOutcome.succeeded, "超过管道缓冲区的大输出子进程必须并发读取正常退出而不死锁")

        let hangItem = DevEnvironmentItem(
            id: "brew:hang",
            name: "hang",
            version: "1.0",
            category: .homebrew,
            sourceBadge: "Homebrew",
            path: hangingScript.path,
            resolvedPath: nil,
            identity: nil,
            isDirectory: false,
            allocatedBytes: 0,
            description: "timeout probe",
            removalKind: .homebrewCommand(brewExecutable: hangingScript.path, arguments: [], displayCommand: "hang")
        )
        let hangOutcome = hangRemover.remove(hangItem)
        XCTAssertFalse(hangOutcome.succeeded)
        XCTAssertEqual(hangOutcome.message.key, "dev.error.brew_timeout")
    }

    private func readIdentity(of path: String) throws -> FileIdentity {
        var st = stat()
        guard Darwin.lstat(path, &st) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        return FileIdentity(
            volumeID: UInt64(UInt32(bitPattern: st.st_dev)),
            fileID: UInt64(st.st_ino)
        )
    }
}

private struct LocalMockTrashMover: AppTrashMoving {
    let trashDirectory: URL

    func moveToTrash(at url: URL) throws -> URL {
        let destination = trashDirectory.appendingPathComponent("\(UUID().uuidString)-\(url.lastPathComponent)")
        try FileManager.default.moveItem(at: url, to: destination)
        return destination
    }
}
