import Foundation
import SpaceGuardCore
import SpaceGuardScanner
import SpaceGuardUninstaller
import XCTest
@testable import SpaceGuardApp

final class GitWorktreeGovernanceTests: XCTestCase {
    private var tempRoot: URL!
    private var trashDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("spaceguard-wt-app-tests-\(UUID().uuidString)", isDirectory: true)
        trashDir = base.appendingPathComponent("MockTrash", isDirectory: true)
        try FileManager.default.createDirectory(at: trashDir, withIntermediateDirectories: true)
        tempRoot = base
    }

    override func tearDownWithError() throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
        try super.tearDownWithError()
    }

    private struct LocalTestTrashMover: AppTrashMoving {
        let trashDirectory: URL
        func moveToTrash(at url: URL) throws -> URL {
            let dest = trashDirectory.appendingPathComponent("\(UUID().uuidString)-\(url.lastPathComponent)")
            try FileManager.default.moveItem(at: url, to: dest)
            return dest
        }
    }

    // MARK: - 1. 全面负向回归：单条目元数据移废纸篓、同数量不同路径 TOCTOU、缺失管理 HEAD 变化、他处检出同分支保护与外部主仓拒绝

    func testCleanerEnforcesSameCountStatusTOCTOUMissingHeadChangeCheckedOutBranchAndExternalMainRepo() async throws {
        guard let git = BoundedSubprocessRunner.resolveRealGitExecutable() else {
            throw XCTSkip("No real local git executable available")
        }

        let authRoot = tempRoot.appendingPathComponent("auth-root", isDirectory: true)
        let unauthRoot = tempRoot.appendingPathComponent("unauth-root", isDirectory: true)
        try FileManager.default.createDirectory(at: authRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: unauthRoot, withIntermediateDirectories: true)

        let repoURL = authRoot.appendingPathComponent("app-repo", isDirectory: true)
        try FileManager.default.createDirectory(at: repoURL, withIntermediateDirectories: true)
        runGit(git, in: repoURL, ["init", "-b", "main"])
        runGit(git, in: repoURL, ["config", "user.name", "Test Bot"])
        runGit(git, in: repoURL, ["config", "user.email", "test@example.com"])
        try ".build/\n.env\n".write(to: repoURL.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
        try "v1\n".write(to: repoURL.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        runGit(git, in: repoURL, ["add", "."])
        runGit(git, in: repoURL, ["commit", "-m", "init"])

        // A：干净已合入，预期工作区与单条 .git/worktrees/<admin> 均移入废纸篓，并安全 `branch -d`
        let wtClean = repoURL.appendingPathComponent(".worktrees/clean-merged", isDirectory: true)
        runGit(git, in: repoURL, ["worktree", "add", "-b", "feat/clean-done", wtClean.path, "main"])

        // B：未选中的缺失 worktree —— 清理 A 时绝不被误清
        let wtUnselectedMissing = repoURL.appendingPathComponent(".worktrees/unselected-missing", isDirectory: true)
        runGit(git, in: repoURL, ["worktree", "add", "-b", "feat/unselected-missing", wtUnselectedMissing.path, "main"])
        try FileManager.default.removeItem(at: wtUnselectedMissing)

        // C：确认前同数量但不同路径的状态变化（扫描时 1 个未跟踪 fileA.txt，清理前删掉 fileA.txt 改建 fileB.txt，总数仍为 1！）
        let wtSameCountSwap = repoURL.appendingPathComponent(".worktrees/same-count-swap", isDirectory: true)
        runGit(git, in: repoURL, ["worktree", "add", "-b", "feat/same-count", wtSameCountSwap.path, "main"])
        try "A\n".write(to: wtSameCountSwap.appendingPathComponent("fileA.txt"), atomically: true, encoding: .utf8)

        // D：确认前 HEAD 提交变化 → 拦截 toctou_head_changed
        let wtRaceHead = repoURL.appendingPathComponent(".worktrees/race-head", isDirectory: true)
        runGit(git, in: repoURL, ["worktree", "add", "-b", "feat/race-head", wtRaceHead.path, "main"])

        // E：缺失目录但确认后其管理目录 HEAD 被修改 → 拦截 toctou_head_changed
        let wtMissingMutated = repoURL.appendingPathComponent(".worktrees/missing-mutated", isDirectory: true)
        runGit(git, in: repoURL, ["worktree", "add", "-b", "feat/missing-mutated", wtMissingMutated.path, "main"])
        try FileManager.default.removeItem(at: wtMissingMutated)

        // F：缺失目录绑定分支 feat/shared-checkout，随后主工作区切到 feat/shared-checkout → 清理该缺失注册时绝不得删除已被主工作区检出的本地分支！
        let wtSharedBranch = repoURL.appendingPathComponent(".worktrees/shared-checkout", isDirectory: true)
        runGit(git, in: repoURL, ["worktree", "add", "-b", "feat/shared-checkout", wtSharedBranch.path, "main"])
        try FileManager.default.removeItem(at: wtSharedBranch)

        // G：工作区在授权目录，但关联主仓在未授权目录 → 清理器拒绝修改未授权主仓元数据
        let externalMain = unauthRoot.appendingPathComponent("ext-main", isDirectory: true)
        try FileManager.default.createDirectory(at: externalMain, withIntermediateDirectories: true)
        runGit(git, in: externalMain, ["init", "-b", "main"])
        runGit(git, in: externalMain, ["config", "user.name", "Test Bot"])
        runGit(git, in: externalMain, ["config", "user.email", "test@example.com"])
        try "ext\n".write(to: externalMain.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        runGit(git, in: externalMain, ["add", "."])
        runGit(git, in: externalMain, ["commit", "-m", "init ext"])
        let wtExtMain = authRoot.appendingPathComponent("wt-ext-main", isDirectory: true)
        runGit(git, in: externalMain, ["worktree", "add", "-b", "feat/ext-main", wtExtMain.path, "main"])

        let scanner = GitWorktreeScanner(
            denylist: HardcodedDenylist(homeDirectory: tempRoot.path),
            homeDirectory: tempRoot.path,
            gitExecutableOverride: git,
            remoteVerifier: nil,
            activeProcessProvider: { ActiveProcessDirectorySnapshot() }
        )
        let scan = await scanner.scan(
            configuration: GitWorktreeScanConfiguration(
                roots: [GitWorktreeScanRoot(path: authRoot.path, kind: .custom, isDefault: false, isEnabled: true)],
                idleThresholdDays: 7,
                recentlyActiveWindowSeconds: 0,
                enableRemoteVerification: false
            ),
            includeSizes: true
        )

        let itemClean = try XCTUnwrap(scan.allWorktrees.first { $0.branchName == "feat/clean-done" })
        let itemUnselected = try XCTUnwrap(scan.allWorktrees.first { $0.branchName == "feat/unselected-missing" })
        let itemSameCount = try XCTUnwrap(scan.allWorktrees.first { $0.branchName == "feat/same-count" })
        let itemRaceHead = try XCTUnwrap(scan.allWorktrees.first { $0.branchName == "feat/race-head" })
        let itemMissingMutated = try XCTUnwrap(scan.allWorktrees.first { $0.branchName == "feat/missing-mutated" })
        let itemSharedBranch = try XCTUnwrap(scan.allWorktrees.first { $0.branchName == "feat/shared-checkout" })
        let itemExtMain = try XCTUnwrap(scan.allWorktrees.first { $0.branchName == "feat/ext-main" })

        // 制造 4 种精确竞态
        // 1) 同数量（1→1）但不同路径的未跟踪文件替换
        try FileManager.default.removeItem(at: wtSameCountSwap.appendingPathComponent("fileA.txt"))
        try "B\n".write(to: wtSameCountSwap.appendingPathComponent("fileB.txt"), atomically: true, encoding: .utf8)

        // 2) HEAD 前进新提交
        try "new commit\n".write(to: wtRaceHead.appendingPathComponent("added.txt"), atomically: true, encoding: .utf8)
        runGit(git, in: wtRaceHead, ["add", "added.txt"])
        runGit(git, in: wtRaceHead, ["commit", "-m", "post-scan commit"])

        // 3) 缺失注册管理目录的 HEAD 内容被改写
        try "ref: refs/heads/main\n".write(
            to: URL(fileURLWithPath: "\(itemMissingMutated.adminDirPath)/HEAD"),
            atomically: true,
            encoding: .utf8
        )

        // 4) 另一个已存在的 worktree 检出与 itemSharedBranch 同名的本地分支（模拟并发 checkout）
        let wtOtherHolder = repoURL.appendingPathComponent(".worktrees/other-holder", isDirectory: true)
        runGit(git, in: repoURL, ["worktree", "add", "--force", wtOtherHolder.path, "feat/shared-checkout"])

        let cleaner = GitWorktreeCleaner(
            denylist: HardcodedDenylist(homeDirectory: tempRoot.path),
            trashMover: LocalTestTrashMover(trashDirectory: trashDir),
            gitExecutableOverride: git,
            activeProcessProvider: { ActiveProcessDirectorySnapshot() }
        )

        let batch = cleaner.cleanBatch(
            items: [itemClean, itemSameCount, itemRaceHead, itemMissingMutated, itemSharedBranch, itemExtMain],
            options: GitWorktreeCleaner.CleanupOptions(deleteMergedLocalBranches: true)
        )

        // 1) A 成功移入废纸篓（目录 + 单条元数据），且本地分支安全删除
        XCTAssertEqual(batch.outcomes.first { $0.itemID == itemClean.id }?.succeeded, true)
        XCTAssertEqual(batch.outcomes.first { $0.itemID == itemClean.id }?.localBranchDeleted, true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: wtClean.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: itemClean.adminDirPath))

        // 2) 未选中的缺失注册 B 完好无损
        XCTAssertTrue(FileManager.default.fileExists(atPath: itemUnselected.adminDirPath))

        // 3) C 同数量不同路径状态变化被 SHA-256 证据比对精准拦截！
        let sameCountOutcome = try XCTUnwrap(batch.outcomes.first { $0.itemID == itemSameCount.id })
        XCTAssertFalse(sameCountOutcome.succeeded)
        XCTAssertEqual(sameCountOutcome.message.key, "worktree.clean.error.toctou_dirty")
        XCTAssertTrue(FileManager.default.fileExists(atPath: wtSameCountSwap.path))

        // 4) D HEAD 变更被拦截
        XCTAssertEqual(batch.outcomes.first { $0.itemID == itemRaceHead.id }?.message.key, "worktree.clean.error.toctou_head_changed")

        // 5) E 缺失管理目录 HEAD 变化被拦截，元数据未移走
        let missingMutatedOutcome = try XCTUnwrap(batch.outcomes.first { $0.itemID == itemMissingMutated.id })
        XCTAssertFalse(missingMutatedOutcome.succeeded)
        XCTAssertEqual(missingMutatedOutcome.message.key, "worktree.clean.error.toctou_head_changed")
        XCTAssertTrue(FileManager.default.fileExists(atPath: itemMissingMutated.adminDirPath))

        // 6) F 缺失注册被移除，但因另一个 Worktree 正在检出 feat/shared-checkout，本地分支绝不被删除！
        let sharedOutcome = try XCTUnwrap(batch.outcomes.first { $0.itemID == itemSharedBranch.id })
        XCTAssertTrue(sharedOutcome.succeeded)
        XCTAssertFalse(sharedOutcome.localBranchDeleted, "另一 Worktree 正检出该分支时绝不得删除该本地分支")
        let sharedBranchStillExists = try BoundedSubprocessRunner.run(
            executable: git,
            arguments: ["-C", repoURL.path, "branch", "--list", "feat/shared-checkout"],
            environmentOverrides: BoundedSubprocessRunner.nonInteractiveGitEnvironment
        )
        XCTAssertFalse(sharedBranchStillExists.stdout.isEmpty)

        // 7) G 关联主仓在授权根外被拦截拒绝，工作区与主仓元数据均不动
        let extOutcome = try XCTUnwrap(batch.outcomes.first { $0.itemID == itemExtMain.id })
        XCTAssertFalse(extOutcome.succeeded)
        XCTAssertTrue(FileManager.default.fileExists(atPath: wtExtMain.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: itemExtMain.adminDirPath))
    }

    // MARK: - 1b. 最小负向回归：忽略目录内嵌套无扩展名文件原地变更 TOCTOU + 批清理中途新起进程实时拦截

    func testCleanerDetectsIgnoredNestedInPlaceEditAndMidBatchActiveProcess() async throws {
        guard let git = BoundedSubprocessRunner.resolveRealGitExecutable() else {
            throw XCTSkip("No real local git executable available")
        }

        let authRoot = tempRoot.appendingPathComponent("auth-batch", isDirectory: true)
        let repoURL = authRoot.appendingPathComponent("batch-repo", isDirectory: true)
        try FileManager.default.createDirectory(at: repoURL, withIntermediateDirectories: true)
        runGit(git, in: repoURL, ["init", "-b", "main"])
        runGit(git, in: repoURL, ["config", "user.name", "Test Bot"])
        runGit(git, in: repoURL, ["config", "user.email", "test@example.com"])
        try "target/\n".write(to: repoURL.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
        try "init\n".write(to: repoURL.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        runGit(git, in: repoURL, ["add", "."])
        runGit(git, in: repoURL, ["commit", "-m", "init"])

        // 1) 忽略目录 target/sub/tool_bin（无扩展名），确认后原地篡改该嵌套文件 → 必须触发 statusEvidenceDigest 拦截
        let wtIgnoredNested = repoURL.appendingPathComponent(".worktrees/wt-ignored-nested", isDirectory: true)
        runGit(git, in: repoURL, ["worktree", "add", "-b", "feat/ignored-nested", wtIgnoredNested.path, "main"])
        let nestedDir = wtIgnoredNested.appendingPathComponent("target/sub/deep", isDirectory: true)
        try FileManager.default.createDirectory(at: nestedDir, withIntermediateDirectories: true)
        let extlessBin = nestedDir.appendingPathComponent("tool_bin")
        try Data(repeating: 0x11, count: 128).write(to: extlessBin)

        // 2) 批清理顺序：[wtBatchFirst, wtBatchSecond]，清理 wtBatchFirst 期间 wtBatchSecond 才新启动构建进程
        let wtBatchFirst = repoURL.appendingPathComponent(".worktrees/wt-batch-1", isDirectory: true)
        let wtBatchSecond = repoURL.appendingPathComponent(".worktrees/wt-batch-2", isDirectory: true)
        runGit(git, in: repoURL, ["worktree", "add", "-b", "feat/batch-1", wtBatchFirst.path, "main"])
        runGit(git, in: repoURL, ["worktree", "add", "-b", "feat/batch-2", wtBatchSecond.path, "main"])

        let scanner = GitWorktreeScanner(
            denylist: HardcodedDenylist(homeDirectory: tempRoot.path),
            homeDirectory: tempRoot.path,
            gitExecutableOverride: git,
            remoteVerifier: nil,
            activeProcessProvider: { ActiveProcessDirectorySnapshot() }
        )
        let scan = await scanner.scan(
            configuration: GitWorktreeScanConfiguration(
                roots: [GitWorktreeScanRoot(path: authRoot.path, kind: .custom, isDefault: false, isEnabled: true)],
                idleThresholdDays: 7,
                recentlyActiveWindowSeconds: 0,
                enableRemoteVerification: false
            ),
            includeSizes: true
        )

        let itemIgnored = try XCTUnwrap(scan.allWorktrees.first { $0.branchName == "feat/ignored-nested" })
        let itemFirst = try XCTUnwrap(scan.allWorktrees.first { $0.branchName == "feat/batch-1" })
        let itemSecond = try XCTUnwrap(scan.allWorktrees.first { $0.branchName == "feat/batch-2" })

        XCTAssertFalse(itemIgnored.isDefaultSelected, "含被忽略目录项绝不得默认勾选")
        XCTAssertNotNil(itemIgnored.workingTree.statusEvidenceDigest)

        // 确认后原地改写忽略目录内的无扩展名嵌套文件
        try Data(repeating: 0x22, count: 256).write(to: extlessBin)

        final class DynamicActiveProcessBox: @unchecked Sendable {
            private let lock = NSLock()
            private var callCount = 0
            let secondPath: String
            init(secondPath: String) { self.secondPath = secondPath }
            func sample() -> ActiveProcessDirectorySnapshot {
                lock.withLock {
                    callCount += 1
                    // 前 2 次采样（第 1 条清理前后）均空闲；进入后续条目时模拟新启动的 swift-build 占用第 2 条
                    if callCount >= 3 {
                        return ActiveProcessDirectorySnapshot(directoryToProcessName: [secondPath: "swift-build"])
                    }
                    return ActiveProcessDirectorySnapshot()
                }
            }
        }

        let dynamicBox = DynamicActiveProcessBox(secondPath: GitWorktreeScanner.canonicalPath(wtBatchSecond.path))
        let cleaner = GitWorktreeCleaner(
            denylist: HardcodedDenylist(homeDirectory: tempRoot.path),
            trashMover: LocalTestTrashMover(trashDirectory: trashDir),
            gitExecutableOverride: git,
            activeProcessProvider: { dynamicBox.sample() }
        )

        let batch = cleaner.cleanBatch(items: [itemFirst, itemSecond, itemIgnored])

        // 第 1 条成功移入废纸篓
        XCTAssertEqual(batch.outcomes.first { $0.itemID == itemFirst.id }?.succeeded, true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: wtBatchFirst.path))

        // 第 2 条因批清理中途新启动的构建进程被逐条实时采样精准拦截！
        let secondOutcome = try XCTUnwrap(batch.outcomes.first { $0.itemID == itemSecond.id })
        XCTAssertFalse(secondOutcome.succeeded)
        XCTAssertEqual(secondOutcome.message.key, "worktree.clean.error.active_process")
        XCTAssertTrue(FileManager.default.fileExists(atPath: wtBatchSecond.path))

        // 第 3 条因忽略目录内嵌套无扩展名文件原地变更，触发递归证据摘要不匹配拦截！
        let ignoredOutcome = try XCTUnwrap(batch.outcomes.first { $0.itemID == itemIgnored.id })
        XCTAssertFalse(ignoredOutcome.succeeded)
        XCTAssertEqual(ignoredOutcome.message.key, "worktree.clean.error.toctou_dirty")
        XCTAssertTrue(FileManager.default.fileExists(atPath: wtIgnoredNested.path))
    }

    // MARK: - 2. 偏好默认关闭联网核验、守护高负载退避与三端路由联动

    @MainActor
    func testPreferencesDefaultOfflineGuardianDeferralAndNavigation() async {
        struct HighLoadSampler: SystemLoadSampling {
            func sample() -> SystemLoadSnapshot {
                SystemLoadSnapshot(cpuUsageRatio: 0.72, thermalState: .nominal, isLowPowerMode: false)
            }
        }

        let prefStore = InMemoryWorktreePreferencesStore()
        let tokenStore = InMemoryChangeRequestTokenStore()
        let prefs = WorktreePreferences(store: prefStore, tokenStore: tokenStore, homeDirectory: tempRoot.path)

        XCTAssertEqual(prefs.idleThresholdDays, 7)
        XCTAssertFalse(prefs.enableRemoteVerification, "联网 PR/MR 核验默认应关闭，等待用户显式开启")
        prefs.idleThresholdDays = 14
        XCTAssertEqual(prefStore.loadSnapshot()?.idleThresholdDays, 14)

        XCTAssertTrue(prefs.saveHostToken(host: "git.internal.corp", token: "glpat-secret", platform: .gitlab))
        XCTAssertEqual(tokenStore.token(forHost: "git.internal.corp"), "glpat-secret")
        XCTAssertTrue(prefs.hostMappings.contains(GitHostPlatformMapping(host: "git.internal.corp", kind: .gitlab)))

        let stateStore = InMemoryWorktreeMonitorStateStore()
        let controller = WorktreeMonitorController(
            preferences: prefs,
            stateStore: stateStore,
            loadMonitor: HighLoadSampler()
        )
        await controller.runSingleBackgroundPatrol()
        XCTAssertTrue(controller.deferredDueToHighLoad)

        let summary = WorktreeGuardianSummary(
            scannedAt: Date(),
            totalWorktreeCount: 2,
            recommendedCount: 1,
            recommendedBytes: 500_000_000,
            newlyDiscoveredCount: 1,
            idleReviewCount: 0,
            prunableCount: 0,
            knownRecommendedFingerprints: ["fp-1"],
            knownWorktreePaths: ["/Users/dev/Code/app/.worktrees/wt-1"]
        )
        stateStore.saveSynchronously(PersistedWorktreeMonitorState(schemaVersion: 1, summary: summary))

        let restoredController = WorktreeMonitorController(preferences: prefs, stateStore: stateStore)
        restoredController.restorePersistedSummaryAndStartPatrolIfNeeded()
        XCTAssertTrue(restoredController.shouldShowGuardianReminder())
        XCTAssertTrue(restoredController.isPathInsideKnownWorktree("/Users/dev/Code/app/.worktrees/wt-1/.build"))
        XCTAssertFalse(restoredController.isPathInsideKnownWorktree("/Users/dev/Code/other"))

        restoredController.snoozeReminders(days: 7)
        XCTAssertFalse(restoredController.shouldShowGuardianReminder())
        restoredController.prepareForApplicationTermination()

        let shell = AppShellState(
            worktreePreferences: prefs,
            worktreeMonitor: restoredController
        )
        XCTAssertEqual(shell.selectedDestination, .overview)
        XCTAssertEqual(shell.devEnvironmentSection, .tools)
        shell.navigateToWorktrees()
        XCTAssertEqual(shell.selectedDestination, .clean)
        XCTAssertEqual(shell.devEnvironmentSection, .worktrees)
    }

    // MARK: - 3. 中英文词表完整性与 {0}/{1} 占位符零 %@ 验证

    func testWorktreeLocalizationKeysExistInBothChineseAndEnglish() {
        let catalog = LocalizedCatalog.load()
        let worktreeKeys = catalog.allKeys.filter {
            $0.hasPrefix("worktree.") || $0.hasPrefix("settings.worktree.") || $0.hasPrefix("dev.section.")
        }
        XCTAssertGreaterThan(worktreeKeys.count, 100)
        for key in worktreeKeys {
            let zh = catalog.string(forKey: key, localeIdentifier: "zh-Hans")
            let en = catalog.string(forKey: key, localeIdentifier: "en")
            XCTAssertNotEqual(zh, key, "缺少中文词条：\(key)")
            XCTAssertNotEqual(en, key, "缺少英文词条：\(key)")
            XCTAssertFalse(zh.contains("%@"), "中文词条不得使用 %@，应使用 {0} 占位符：\(key)")
            XCTAssertFalse(en.contains("%@"), "英文词条不得使用 %@，应使用 {0} 占位符：\(key)")
        }

        let zhSummary = catalog.format(
            key: "worktree.group.summary",
            arguments: ["4", "2"],
            localeIdentifier: "zh-Hans"
        )
        XCTAssertEqual(zhSummary, "4 个工作区 · 2 个推荐清理")
    }

    // MARK: - Helper

    private func runGit(_ git: String, in directory: URL, _ args: [String]) {
        let res = try? BoundedSubprocessRunner.run(
            executable: git,
            arguments: args,
            currentDirectoryPath: directory.path,
            environmentOverrides: BoundedSubprocessRunner.nonInteractiveGitEnvironment,
            timeoutSeconds: 10
        )
        XCTAssertEqual(res?.exitCode, 0, "git \(args.joined(separator: " ")) failed: \(res?.combinedOutput ?? "nil")")
    }
}
