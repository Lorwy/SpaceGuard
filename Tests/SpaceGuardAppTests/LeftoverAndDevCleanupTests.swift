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

    /// 回归测试（合成执行器，不触碰真实用户目录）：
    /// 1. 扫描期已告知的旧未核验应用包不锁死无关孤儿的手动清理，但仍按名称保护同名目录；
    /// 2. 扫描后新增的未核验 `.app` 必须以 `leftovers.error.new_unverified_app` 拦截清理；
    /// 3. 扫描后新增的标准 Finder `.app` 替身（`fapaMACS` + `kIsAlias`，属于已核实引用而非未核验包）不锁死无关孤儿，
    ///    但必须通过 `activeAppNames` 拦截同名残留清理。
    func testLeftoverCleanerDistinguishesAcknowledgedSkipsNewUnverifiedAppsAndSameNameAliases() throws {
        let rawRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("SG-LeftoverRuntimeGuard-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: rawRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: rawRoot) }

        let canonicalRootPath: String = {
            if let ptr = Darwin.realpath(rawRoot.path, nil) {
                defer { free(ptr) }
                return String(cString: ptr)
            }
            return rawRoot.path
        }()
        let root = URL(fileURLWithPath: canonicalRootPath, isDirectory: true)
        let homeURL = root.appendingPathComponent("Home", isDirectory: true)
        let appsRoot = root.appendingPathComponent("Applications", isDirectory: true)
        let mockTrash = root.appendingPathComponent("MockTrash", isDirectory: true)
        try FileManager.default.createDirectory(at: homeURL, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: appsRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: mockTrash, withIntermediateDirectories: true)

        // 扫描期已存在一个无法读取的旧 `.app` 目录（模拟用户已在扫描提示中知晓的未核验项）
        let knownBrokenApp = appsRoot.appendingPathComponent("KnownBroken.app", isDirectory: true)
        try FileManager.default.createDirectory(at: knownBrokenApp, withIntermediateDirectories: true)

        // 构造待测试的合成残留目录
        func makeCacheItem(name: String, group: String) throws -> (URL, LocalLeftoverItem) {
            let dir = homeURL.appendingPathComponent("Library/Caches/\(name)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let item = LocalLeftoverItem(
                path: dir.path,
                displayName: name,
                locationLabel: "Caches",
                groupKey: group,
                groupDisplayName: group,
                isDirectory: true,
                identity: try readIdentity(of: dir.path),
                allocatedBytes: 4096,
                modifiedAt: Date(),
                confidence: .reviewNeeded,
                reason: "synthetic",
                foundMatchingAppInTrash: false
            )
            return (dir, item)
        }

        let (unrelatedDir1, unrelatedItem1) = try makeCacheItem(name: "com.orphan.one", group: "com.orphan.one")
        let (unrelatedDir2, unrelatedItem2) = try makeCacheItem(name: "com.orphan.two", group: "com.orphan.two")
        let (unrelatedDir3, unrelatedItem3) = try makeCacheItem(name: "com.orphan.three", group: "com.orphan.three")
        let (sameNameBrokenDir, sameNameBrokenItem) = try makeCacheItem(name: "KnownBroken", group: "knownbroken")
        let (aliasProtectedDir, aliasProtectedItem) = try makeCacheItem(name: "RebornTool", group: "reborntool")

        // 先执行一次扫描，获取扫描期已确认的未核验物理身份与状态证据集合
        let scanner = LocalLeftoverScanner(
            homeDirectory: homeURL,
            applicationRoots: [appsRoot],
            denylist: HardcodedDenylist(homeDirectory: homeURL.path)
        )
        let scanResult = scanner.scan(includeSizes: false)
        XCTAssertEqual(scanResult.unverifiedAppPaths, [knownBrokenApp.path])
        XCTAssertEqual(scanResult.unverifiedAppEvidence.count, 1)
        XCTAssertTrue(scanResult.unverifiedAppEvidence.allSatisfy(\.hasVerifiableIdentity))

        let cleaner = LocalLeftoverCleaner(
            denylist: HardcodedDenylist(homeDirectory: homeURL.path),
            trashMover: LocalMockTrashMover(trashDirectory: mockTrash),
            liveAppPresenceProvider: {
                LocalLeftoverCleaner.defaultLiveAppPresence(roots: [appsRoot])
            }
        )

        // 1a. 身份与状态完全未变的旧未核验应用包不锁死无关孤儿清理
        let okReport = cleaner.remove(
            items: [unrelatedItem1],
            acknowledgedUnverifiedEvidence: scanResult.unverifiedAppEvidence
        )
        XCTAssertEqual(okReport.movedCount, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: unrelatedDir1.path))

        // 1b. 但即使证据已确认，同名残留仍须被保护拦截
        let sameNameReport = cleaner.remove(
            items: [sameNameBrokenItem],
            acknowledgedUnverifiedEvidence: scanResult.unverifiedAppEvidence
        )
        XCTAssertEqual(sameNameReport.movedCount, 0)
        XCTAssertEqual(sameNameReport.results.first?.message.key, "leftovers.error.app_now_active")
        XCTAssertTrue(FileManager.default.fileExists(atPath: sameNameBrokenDir.path))

        // 2. 扫描后新出现未知未核验 `.app` -> 立即暂停清理并提示重新扫描
        let postScanBrokenApp = appsRoot.appendingPathComponent("PostScanUnknown.app", isDirectory: true)
        try FileManager.default.createDirectory(at: postScanBrokenApp, withIntermediateDirectories: true)
        let blockedNewUnverifiedReport = cleaner.remove(
            items: [unrelatedItem2],
            acknowledgedUnverifiedEvidence: scanResult.unverifiedAppEvidence
        )
        XCTAssertEqual(blockedNewUnverifiedReport.movedCount, 0)
        XCTAssertEqual(blockedNewUnverifiedReport.results.first?.message.key, "leftovers.error.new_unverified_app")
        XCTAssertTrue(FileManager.default.fileExists(atPath: unrelatedDir2.path))
        try FileManager.default.removeItem(at: postScanBrokenApp)

        // 3. 扫描后出现一个合法 Finder 应用替身（fapaMACS + kIsAlias，进入 verified SkippedReference 而非 unverifiedSkippedEvidence）：
        //    - 不锁死无关孤儿（unrelatedItem3 仍可清理）
        //    - 精准拦下同名残留（aliasProtectedItem 必须被 app_now_active 拦截）
        let finderAliasURL = appsRoot.appendingPathComponent("RebornTool.app")
        try Data("bookmark-placeholder".utf8).write(to: finderAliasURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: finderAliasURL.path)
        var finderInfo = [UInt8](repeating: 0, count: 32)
        for (idx, byte) in "fapaMACS".utf8.enumerated() {
            finderInfo[idx] = byte
        }
        finderInfo[8] = 0x80 // kIsAlias 大端高位标志
        let xattrResult = finderInfo.withUnsafeBytes { bytes in
            Darwin.setxattr(finderAliasURL.path, "com.apple.FinderInfo", bytes.baseAddress, bytes.count, 0, 0)
        }
        XCTAssertEqual(xattrResult, 0, "写入合成 com.apple.FinderInfo 扩展属性失败，errno=\(errno)")

        let aliasReport = cleaner.remove(
            items: [aliasProtectedItem, unrelatedItem3],
            acknowledgedUnverifiedEvidence: scanResult.unverifiedAppEvidence
        )
        XCTAssertEqual(aliasReport.movedCount, 1)
        XCTAssertEqual(aliasReport.failedCount, 1)
        XCTAssertEqual(aliasReport.results[0].message.key, "leftovers.error.app_now_active")
        XCTAssertTrue(FileManager.default.fileExists(atPath: aliasProtectedDir.path))
        XCTAssertTrue(aliasReport.results[1].succeeded)
        XCTAssertFalse(FileManager.default.fileExists(atPath: unrelatedDir3.path))

        // 4. 覆盖安装导致同路径旧未核验 `.app` 更换 inode（即便失败原因仍相同）-> 绝不能沿用原确认
        try FileManager.default.removeItem(at: knownBrokenApp)
        try FileManager.default.createDirectory(at: knownBrokenApp, withIntermediateDirectories: true)
        let overwriteReport = cleaner.remove(
            items: [unrelatedItem2],
            acknowledgedUnverifiedEvidence: scanResult.unverifiedAppEvidence
        )
        XCTAssertEqual(overwriteReport.movedCount, 0)
        XCTAssertEqual(overwriteReport.results.first?.message.key, "leftovers.error.new_unverified_app")
        XCTAssertTrue(FileManager.default.fileExists(atPath: unrelatedDir2.path))

        // 5. 重新扫描确认新身份后，若在同目录原地写入损坏 Contents/Info.plist（外层 inode 不变但状态与失败原因变化）-> 必须拦截
        let rescanAfterOverwrite = scanner.scan(includeSizes: false)
        XCTAssertEqual(rescanAfterOverwrite.unverifiedAppEvidence.count, 1)
        let contentsDir = knownBrokenApp.appendingPathComponent("Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: contentsDir, withIntermediateDirectories: true)
        let plistURL = contentsDir.appendingPathComponent("Info.plist")
        try Data("not-a-valid-plist".utf8).write(to: plistURL)

        let inPlaceAddReport = cleaner.remove(
            items: [unrelatedItem2],
            acknowledgedUnverifiedEvidence: rescanAfterOverwrite.unverifiedAppEvidence
        )
        XCTAssertEqual(inPlaceAddReport.movedCount, 0)
        XCTAssertEqual(inPlaceAddReport.results.first?.message.key, "leftovers.error.new_unverified_app")
        XCTAssertTrue(FileManager.default.fileExists(atPath: unrelatedDir2.path))

        // 6. 再次重扫确认后，原地改写 Contents/Info.plist（外层 .app 与 Contents inode 均不变，仅 Info.plist 体积/时间戳变更）-> 仍须拦截
        let rescanAfterPlist = scanner.scan(includeSizes: false)
        XCTAssertEqual(rescanAfterPlist.unverifiedAppEvidence.count, 1)
        XCTAssertNotNil(rescanAfterPlist.unverifiedAppEvidence.first?.infoPlistStamp)
        let handle = try FileHandle(forWritingTo: plistURL)
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: Data("updated-corrupted-plist-payload-longer".utf8))
        try handle.close()

        let inPlacePlistUpdateReport = cleaner.remove(
            items: [unrelatedItem2],
            acknowledgedUnverifiedEvidence: rescanAfterPlist.unverifiedAppEvidence
        )
        XCTAssertEqual(inPlacePlistUpdateReport.movedCount, 0)
        XCTAssertEqual(inPlacePlistUpdateReport.results.first?.message.key, "leftovers.error.new_unverified_app")
        XCTAssertTrue(FileManager.default.fileExists(atPath: unrelatedDir2.path))

        // 7. 证据不可取得（statFailed 或 identityMismatch）时，即便传入相同记录也绝不允许沿用确认
        let unverifiable = UnverifiedAppEvidence(
            path: knownBrokenApp.path,
            reason: .statFailed(errnoCode: EACCES)
        )
        XCTAssertFalse(unverifiable.hasVerifiableIdentity)
        let unverifiableCleaner = LocalLeftoverCleaner(
            denylist: HardcodedDenylist(homeDirectory: homeURL.path),
            trashMover: LocalMockTrashMover(trashDirectory: mockTrash),
            liveAppPresenceProvider: {
                LiveAppPresenceSnapshot(
                    activeBundleIDs: [],
                    unverifiedSkippedEvidence: [unverifiable]
                )
            }
        )
        let unverifiableReport = unverifiableCleaner.remove(
            items: [unrelatedItem2],
            acknowledgedUnverifiedEvidence: [unverifiable]
        )
        XCTAssertEqual(unverifiableReport.movedCount, 0)
        XCTAssertEqual(unverifiableReport.results.first?.message.key, "leftovers.error.new_unverified_app")
        XCTAssertTrue(FileManager.default.fileExists(atPath: unrelatedDir2.path))
    }

    /// 回归测试（合成执行器）：覆盖 iOS/iPadOS `Wrapper/<Inner>.app/Info.plist` 同路径原地更新、内包替换以及关键节点不可取证场景：
    /// 1. 稳定且完整取证的旧异常 `Wrapper` 包不锁死无关孤儿手动清理；
    /// 2. 仅原地改写 `Wrapper/<Inner>.app/Info.plist`（外层 `.app`/`Wrapper`/`Inner.app` inode 均不变且失败原因相同）必须使旧确认失效；
    /// 3. `Wrapper` 存在多内包歧义或内包不可读导致关键节点无法完整取证时，`hasVerifiableIdentity` 为 `false`，绝不沿用确认放行。
    func testLeftoverCleanerGuardsWrapperBundleInPlaceUpdatesAndIncompleteEvidence() throws {
        let rawRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("SG-WrapperEvidenceGuard-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: rawRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: rawRoot) }

        let canonicalRootPath: String = {
            if let ptr = Darwin.realpath(rawRoot.path, nil) {
                defer { free(ptr) }
                return String(cString: ptr)
            }
            return rawRoot.path
        }()
        let root = URL(fileURLWithPath: canonicalRootPath, isDirectory: true)
        let homeURL = root.appendingPathComponent("Home", isDirectory: true)
        let appsRoot = root.appendingPathComponent("Applications", isDirectory: true)
        let mockTrash = root.appendingPathComponent("MockTrash", isDirectory: true)
        try FileManager.default.createDirectory(at: homeURL, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: appsRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: mockTrash, withIntermediateDirectories: true)

        func makeCacheItem(name: String) throws -> (URL, LocalLeftoverItem) {
            let dir = homeURL.appendingPathComponent("Library/Caches/\(name)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let item = LocalLeftoverItem(
                path: dir.path,
                displayName: name,
                locationLabel: "Caches",
                groupKey: name,
                groupDisplayName: name,
                isDirectory: true,
                identity: try readIdentity(of: dir.path),
                allocatedBytes: 4096,
                modifiedAt: Date(),
                confidence: .reviewNeeded,
                reason: "synthetic",
                foundMatchingAppInTrash: false
            )
            return (dir, item)
        }

        let (orphanDir1, orphanItem1) = try makeCacheItem(name: "com.orphan.wrapper.one")
        let (orphanDir2, orphanItem2) = try makeCacheItem(name: "com.orphan.wrapper.two")

        // 构造一个稳定但 Info.plist 损坏的 Wrapper 包
        let wrapperBundle = appsRoot.appendingPathComponent("KnownWrapper.app", isDirectory: true)
        let wrapperDir = wrapperBundle.appendingPathComponent("Wrapper", isDirectory: true)
        let innerAppDir = wrapperDir.appendingPathComponent("InnerMobile.app", isDirectory: true)
        let innerPlistURL = innerAppDir.appendingPathComponent("Info.plist")
        try FileManager.default.createDirectory(at: innerAppDir, withIntermediateDirectories: true)
        try Data("corrupted-wrapper-plist-v1".utf8).write(to: innerPlistURL)

        let scanner = LocalLeftoverScanner(
            homeDirectory: homeURL,
            applicationRoots: [appsRoot],
            denylist: HardcodedDenylist(homeDirectory: homeURL.path)
        )
        let cleaner = LocalLeftoverCleaner(
            denylist: HardcodedDenylist(homeDirectory: homeURL.path),
            trashMover: LocalMockTrashMover(trashDirectory: mockTrash),
            liveAppPresenceProvider: {
                LocalLeftoverCleaner.defaultLiveAppPresence(roots: [appsRoot])
            }
        )

        // 1. 首次扫描完整采集 Wrapper 内包与 Info.plist 节点变更戳，稳定未变时允许手动清理无关孤儿
        let initialScan = scanner.scan(includeSizes: false)
        let initialEvidence = try XCTUnwrap(initialScan.unverifiedAppEvidence.first)
        XCTAssertEqual(initialScan.unverifiedAppEvidence.count, 1)
        XCTAssertEqual(initialEvidence.wrapperInnerAppName, "InnerMobile.app")
        XCTAssertNotNil(initialEvidence.wrapperStamp)
        XCTAssertNotNil(initialEvidence.wrapperInnerAppStamp)
        XCTAssertNotNil(initialEvidence.wrapperInfoPlistStamp)
        XCTAssertFalse(initialEvidence.hasIncompleteEvidence)
        XCTAssertTrue(initialEvidence.hasVerifiableIdentity)

        let stableReport = cleaner.remove(
            items: [orphanItem1],
            acknowledgedUnverifiedEvidence: initialScan.unverifiedAppEvidence
        )
        XCTAssertEqual(stableReport.movedCount, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphanDir1.path))

        // 2. 原地改写 Wrapper/InnerMobile.app/Info.plist（上层目录与失败原因均不变，仅内层 Info.plist 内容变化）-> 必须拦截
        let handle = try FileHandle(forWritingTo: innerPlistURL)
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: Data("corrupted-wrapper-plist-v2-updated-in-place".utf8))
        try handle.close()

        let inPlaceUpdateReport = cleaner.remove(
            items: [orphanItem2],
            acknowledgedUnverifiedEvidence: initialScan.unverifiedAppEvidence
        )
        XCTAssertEqual(inPlaceUpdateReport.movedCount, 0)
        XCTAssertEqual(inPlaceUpdateReport.results.first?.message.key, "leftovers.error.new_unverified_app")
        XCTAssertTrue(FileManager.default.fileExists(atPath: orphanDir2.path))

        // 3. Wrapper 增加第二个 .app 形成归属歧义 -> 证据不完整，即便拿新扫描证据也绝不允许沿用放行
        let secondInnerApp = wrapperDir.appendingPathComponent("SecondMobile.app", isDirectory: true)
        try FileManager.default.createDirectory(at: secondInnerApp, withIntermediateDirectories: true)
        let ambiguousScan = scanner.scan(includeSizes: false)
        let ambiguousEvidence = try XCTUnwrap(ambiguousScan.unverifiedAppEvidence.first)
        XCTAssertTrue(ambiguousEvidence.hasIncompleteEvidence)
        XCTAssertFalse(ambiguousEvidence.hasVerifiableIdentity)

        let ambiguousReport = cleaner.remove(
            items: [orphanItem2],
            acknowledgedUnverifiedEvidence: ambiguousScan.unverifiedAppEvidence
        )
        XCTAssertEqual(ambiguousReport.movedCount, 0)
        XCTAssertEqual(ambiguousReport.results.first?.message.key, "leftovers.error.new_unverified_app")
        XCTAssertTrue(FileManager.default.fileExists(atPath: orphanDir2.path))
        try FileManager.default.removeItem(at: secondInnerApp)

        // 4. 非 root 下内包目录 chmod 000（无法取证 Wrapper/<Inner>.app/Info.plist）-> 证据不完整，绝不放行
        if geteuid() != 0 {
            try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: innerAppDir.path)
            defer {
                try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: innerAppDir.path)
            }
            let lockedScan = scanner.scan(includeSizes: false)
            let lockedEvidence = try XCTUnwrap(lockedScan.unverifiedAppEvidence.first)
            XCTAssertTrue(lockedEvidence.hasIncompleteEvidence)
            XCTAssertFalse(lockedEvidence.hasVerifiableIdentity)

            let lockedReport = cleaner.remove(
                items: [orphanItem2],
                acknowledgedUnverifiedEvidence: lockedScan.unverifiedAppEvidence
            )
            XCTAssertEqual(lockedReport.movedCount, 0)
            XCTAssertEqual(lockedReport.results.first?.message.key, "leftovers.error.new_unverified_app")
            XCTAssertTrue(FileManager.default.fileExists(atPath: orphanDir2.path))
        }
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
