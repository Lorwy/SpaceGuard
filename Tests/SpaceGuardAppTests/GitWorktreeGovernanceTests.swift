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

    // MARK: - 1. Fail-Closed 安全清理、单条目元数据移废纸篓（不波及未选缺失项）、TOCTOU HEAD/脏拦截与仅清可重建缓存

    func testCleanerSingleEntryMetadataTrashPreservesUnselectedMissingAndEnforcesTOCTOUAndCacheOnlyClean() async throws {
        guard let git = BoundedSubprocessRunner.resolveRealGitExecutable() else {
            throw XCTSkip("No real local git executable available")
        }

        let repoURL = tempRoot.appendingPathComponent("app-repo", isDirectory: true)
        try FileManager.default.createDirectory(at: repoURL, withIntermediateDirectories: true)
        runGit(git, in: repoURL, ["init", "-b", "main"])
        runGit(git, in: repoURL, ["config", "user.name", "Test Bot"])
        runGit(git, in: repoURL, ["config", "user.email", "test@example.com"])
        try ".build/\n.env\n".write(to: repoURL.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
        try "v1\n".write(to: repoURL.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        runGit(git, in: repoURL, ["add", "."])
        runGit(git, in: repoURL, ["commit", "-m", "init"])

        // A：干净已合入，预期工作区与单条 .git/worktrees/<admin> 均移入废纸篓，并原子清理分支
        let wtClean = repoURL.appendingPathComponent(".worktrees/clean-merged", isDirectory: true)
        runGit(git, in: repoURL, ["worktree", "add", "-b", "feat/clean-done", wtClean.path, "main"])

        // B：未选中的已缺失 worktree —— 清理 A 时绝不能被全仓 prune 误清！
        let wtUnselectedMissing = repoURL.appendingPathComponent(".worktrees/unselected-missing", isDirectory: true)
        runGit(git, in: repoURL, ["worktree", "add", "-b", "feat/unselected-missing", wtUnselectedMissing.path, "main"])
        try FileManager.default.removeItem(at: wtUnselectedMissing)

        // C：扫描时干净，清理前新写未跟踪文件 → 触发 TOCTOU 脏拦截
        let wtRaceDirty = repoURL.appendingPathComponent(".worktrees/race-dirty", isDirectory: true)
        runGit(git, in: repoURL, ["worktree", "add", "-b", "feat/race-dirty", wtRaceDirty.path, "main"])

        // D：扫描时干净，清理前新做一次提交（HEAD 变化） → 触发 TOCTOU HEAD 拦截
        let wtRaceHead = repoURL.appendingPathComponent(".worktrees/race-head", isDirectory: true)
        runGit(git, in: repoURL, ["worktree", "add", "-b", "feat/race-head", wtRaceHead.path, "main"])

        // E：含 .env + .build 缓存 → 验证「仅清理可重建构建缓存」保留 .env 与工作区
        let wtCacheAndEnv = repoURL.appendingPathComponent(".worktrees/cache-and-env", isDirectory: true)
        runGit(git, in: repoURL, ["worktree", "add", "-b", "feat/cache-env", wtCacheAndEnv.path, "main"])
        try "LOCAL_TOKEN=keep\n".write(to: wtCacheAndEnv.appendingPathComponent(".env"), atomically: true, encoding: .utf8)
        let cacheDir = wtCacheAndEnv.appendingPathComponent(".build", isDirectory: true)
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        try Data(repeating: 0x02, count: 16_384).write(to: cacheDir.appendingPathComponent("artifact.o"))

        let scanner = GitWorktreeScanner(
            denylist: HardcodedDenylist(homeDirectory: tempRoot.path),
            homeDirectory: tempRoot.path,
            gitExecutableOverride: git,
            remoteVerifier: nil,
            activeProcessProvider: { ActiveProcessDirectorySnapshot() }
        )
        let scan = await scanner.scan(
            configuration: GitWorktreeScanConfiguration(
                roots: [GitWorktreeScanRoot(path: tempRoot.path, kind: .custom, isDefault: false, isEnabled: true)],
                idleThresholdDays: 7,
                recentlyActiveWindowSeconds: 0,
                enableRemoteVerification: false
            ),
            includeSizes: true
        )

        let itemClean = try XCTUnwrap(scan.allWorktrees.first { $0.branchName == "feat/clean-done" })
        let itemUnselected = try XCTUnwrap(scan.allWorktrees.first { $0.branchName == "feat/unselected-missing" })
        let itemRaceDirty = try XCTUnwrap(scan.allWorktrees.first { $0.branchName == "feat/race-dirty" })
        let itemRaceHead = try XCTUnwrap(scan.allWorktrees.first { $0.branchName == "feat/race-head" })
        let itemCacheEnv = try XCTUnwrap(scan.allWorktrees.first { $0.branchName == "feat/cache-env" })

        // 扫描后、清理前制造 TOCTOU 竞态
        try "unsaved\n".write(to: wtRaceDirty.appendingPathComponent("draft.swift"), atomically: true, encoding: .utf8)
        try "new commit\n".write(to: wtRaceHead.appendingPathComponent("added.txt"), atomically: true, encoding: .utf8)
        runGit(git, in: wtRaceHead, ["add", "added.txt"])
        runGit(git, in: wtRaceHead, ["commit", "-m", "post-scan commit"])

        let cleaner = GitWorktreeCleaner(
            denylist: HardcodedDenylist(homeDirectory: tempRoot.path),
            trashMover: LocalTestTrashMover(trashDirectory: trashDir),
            gitExecutableOverride: git,
            activeProcessProvider: { ActiveProcessDirectorySnapshot() }
        )

        let batch = cleaner.cleanBatch(
            items: [itemClean, itemRaceDirty, itemRaceHead],
            options: GitWorktreeCleaner.CleanupOptions(deleteMergedLocalBranches: true, allowSquashForceDelete: true)
        )

        XCTAssertEqual(batch.succeededCount, 1)
        XCTAssertEqual(batch.failedCount, 2)
        XCTAssertEqual(batch.deletedLocalBranchCount, 1)

        // 1) A 工作区与单条管理目录均移入废纸篓（共 2 项），且本地分支已原子清理
        XCTAssertFalse(FileManager.default.fileExists(atPath: wtClean.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: itemClean.adminDirPath))
        let trashedContents = try FileManager.default.contentsOfDirectory(atPath: trashDir.path)
        XCTAssertEqual(trashedContents.count, 2, "工作区目录与对应单条 .git/worktrees 元数据目录均应移入废纸篓")

        let branchCheck = try BoundedSubprocessRunner.run(
            executable: git,
            arguments: ["-C", repoURL.path, "branch", "--list", "feat/clean-done"],
            environmentOverrides: BoundedSubprocessRunner.nonInteractiveGitEnvironment
        )
        XCTAssertTrue(branchCheck.stdout.isEmpty)

        // 2) 未选中的缺失 Worktree B 的 .git/worktrees/<B> 元数据必须完好无损（绝不被误 prune！）
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: itemUnselected.adminDirPath),
            "清理选中项绝不得误删同一仓库下未选中的其他缺失 Worktree 注册元数据"
        )

        // 3) C 与 D 分别被 TOCTOU 脏改动和 HEAD 变更拦截保留
        XCTAssertTrue(FileManager.default.fileExists(atPath: wtRaceDirty.path))
        XCTAssertEqual(batch.outcomes.first { $0.itemID == itemRaceDirty.id }?.message.key, "worktree.clean.error.toctou_dirty")

        XCTAssertTrue(FileManager.default.fileExists(atPath: wtRaceHead.path))
        XCTAssertEqual(batch.outcomes.first { $0.itemID == itemRaceHead.id }?.message.key, "worktree.clean.error.toctou_head_changed")

        // 4) E 仅清理可重建构建缓存：移走 .build，保留工作区、.env 与 Git 元数据
        XCTAssertFalse(itemCacheEnv.isDefaultSelected)
        XCTAssertTrue(itemCacheEnv.canCleanBuildCachesOnly)
        let cacheOutcome = cleaner.cleanBuildCachesOnly(for: itemCacheEnv)
        XCTAssertTrue(cacheOutcome.succeeded)
        XCTAssertFalse(FileManager.default.fileExists(atPath: cacheDir.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: wtCacheAndEnv.appendingPathComponent(".env").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: itemCacheEnv.adminDirPath))

        // 5) 活跃进程拦截验证
        let busyCleaner = GitWorktreeCleaner(
            denylist: HardcodedDenylist(homeDirectory: tempRoot.path),
            trashMover: LocalTestTrashMover(trashDirectory: trashDir),
            gitExecutableOverride: git,
            activeProcessProvider: {
                ActiveProcessDirectorySnapshot(directoryToProcessName: [GitWorktreeScanner.canonicalPath(wtCacheAndEnv.path): "zsh"])
            }
        )
        let busyOutcome = busyCleaner.cleanBatch(items: [itemCacheEnv])
        XCTAssertEqual(busyOutcome.failedCount, 1)
        XCTAssertEqual(busyOutcome.outcomes.first?.message.key, "worktree.clean.error.active_process")
    }

    // MARK: - 2. 偏好默认关闭联网核验、冻结确认计划、守护高负载退避与三端路由联动

    @MainActor
    func testPreferencesDefaultOfflineFreezePlanGuardianDeferralAndNavigation() async {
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
