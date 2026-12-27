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
            trashMover: mover,
            liveAppPresenceProvider: { LiveAppPresenceSnapshot(activeBundleIDs: []) }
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

    /// P0-4 回归测试：清理残留前逐目标核验应用目录覆盖完整性与复活/运行状态；覆盖受限或批处理途中应用启动均必须明确阻断。
    func testLeftoverCleanerReverifiesNewlyActiveOrReinstalledAppBeforeMoving() throws {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("SG-LeftoverActiveCheck-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: rootURL) }

        let trashURL = rootURL.appendingPathComponent("MockTrash", isDirectory: true)
        let cacheDir = rootURL.appendingPathComponent("Library/Caches/com.example.revived", isDirectory: true)
        let secondDir = rootURL.appendingPathComponent("Library/Caches/com.example.late", isDirectory: true)
        let firstSafeDir = rootURL.appendingPathComponent("Library/Caches/com.example.safe", isDirectory: true)
        try FileManager.default.createDirectory(at: trashURL, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: secondDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: firstSafeDir, withIntermediateDirectories: true)

        func makeItem(_ dir: URL, group: String) throws -> LocalLeftoverItem {
            LocalLeftoverItem(
                path: dir.path,
                displayName: group,
                locationLabel: "Caches",
                groupKey: group,
                groupDisplayName: group,
                isDirectory: true,
                identity: try readIdentity(of: dir.path),
                allocatedBytes: 4096,
                modifiedAt: Date(),
                confidence: .high,
                reason: "test",
                foundMatchingAppInTrash: false
            )
        }

        let revivedItem = try makeItem(cacheDir, group: "com.example.revived")
        let safeItem = try makeItem(firstSafeDir, group: "com.example.safe")
        let lateLaunchedItem = try makeItem(secondDir, group: "com.example.late")

        // 场景 1：检测到应用已重新安装或运行 -> 阻断
        let activeCleaner = LocalLeftoverCleaner(
            denylist: HardcodedDenylist(homeDirectory: rootURL.path),
            trashMover: LocalMockTrashMover(trashDirectory: trashURL),
            liveAppPresenceProvider: { LiveAppPresenceSnapshot(activeBundleIDs: ["com.example.revived"]) }
        )
        let activeReport = activeCleaner.remove(items: [revivedItem])
        XCTAssertEqual(activeReport.movedCount, 0)
        XCTAssertEqual(activeReport.failedCount, 1)
        XCTAssertEqual(activeReport.results.first?.message.key, "leftovers.error.app_now_active")
        XCTAssertTrue(FileManager.default.fileExists(atPath: cacheDir.path))

        // 场景 2：应用目录覆盖不完整（未知状态） -> 明确拒绝清理，绝不把未知当未安装
        let incompleteCleaner = LocalLeftoverCleaner(
            denylist: HardcodedDenylist(homeDirectory: rootURL.path),
            trashMover: LocalMockTrashMover(trashDirectory: trashURL),
            liveAppPresenceProvider: {
                LiveAppPresenceSnapshot(
                    activeBundleIDs: [],
                    hasIncompleteCoverage: true,
                    coverageIssues: ["/Applications: permission denied"]
                )
            }
        )
        let incompleteReport = incompleteCleaner.remove(items: [revivedItem])
        XCTAssertEqual(incompleteReport.movedCount, 0)
        XCTAssertEqual(incompleteReport.failedCount, 1)
        XCTAssertEqual(incompleteReport.results.first?.message.key, "leftovers.error.coverage_incomplete")
        XCTAssertTrue(FileManager.default.fileExists(atPath: cacheDir.path))

        // 场景 3：批处理途中第 2 个目标对应的应用突然启动 -> 第 1 个正常清理，第 2 个被逐目标复核拦截
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var calls = 0
            func next() -> Int {
                lock.lock()
                defer { lock.unlock() }
                calls += 1
                return calls
            }
        }
        let callCounter = Counter()
        let midBatchCleaner = LocalLeftoverCleaner(
            denylist: HardcodedDenylist(homeDirectory: rootURL.path),
            trashMover: LocalMockTrashMover(trashDirectory: trashURL),
            liveAppPresenceProvider: {
                let n = callCounter.next()
                return n == 1
                    ? LiveAppPresenceSnapshot(activeBundleIDs: [])
                    : LiveAppPresenceSnapshot(activeBundleIDs: ["com.example.late"])
            }
        )
        let midBatchReport = midBatchCleaner.remove(items: [safeItem, lateLaunchedItem])
        XCTAssertEqual(midBatchReport.movedCount, 1)
        XCTAssertEqual(midBatchReport.failedCount, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: firstSafeDir.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: secondDir.path))
        XCTAssertEqual(midBatchReport.results[1].message.key, "leftovers.error.app_now_active")

        // 场景 4：默认实时核验器在应用目录可读、仅含个别非标准/替身 .app 时不硬锁死手动清理；根目录本身不可读时才硬阻断
        let canonicalRootPath: String = {
            if let ptr = Darwin.realpath(rootURL.path, nil) {
                defer { free(ptr) }
                return String(cString: ptr)
            }
            return rootURL.path
        }()
        let appsRoot = URL(fileURLWithPath: canonicalRootPath, isDirectory: true).appendingPathComponent("Apps", isDirectory: true)
        try FileManager.default.createDirectory(at: appsRoot, withIntermediateDirectories: true)
        try Data("alias".utf8).write(to: appsRoot.appendingPathComponent("AliasOnly.app"))
        let readablePresence = LocalLeftoverCleaner.defaultLiveAppPresence(roots: [appsRoot])
        XCTAssertFalse(readablePresence.hasIncompleteCoverage, "个别非标准/替身 .app 不应把用户手动确认后的残留清理彻底锁死")

        let invalidRoot = URL(fileURLWithPath: canonicalRootPath, isDirectory: true).appendingPathComponent("BrokenRoot")
        try Data([1]).write(to: invalidRoot)
        let brokenPresence = LocalLeftoverCleaner.defaultLiveAppPresence(roots: [invalidRoot])
        XCTAssertTrue(brokenPresence.hasIncompleteCoverage, "应用安装根目录本身不可读时必须硬阻断残留清理")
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
