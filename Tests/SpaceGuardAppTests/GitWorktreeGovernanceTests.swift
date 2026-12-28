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

    // MARK: - 1. 安全清理闭环（废纸篓 + prune + 删已合入分支 + TOCTOU 脏改动拦截 + 保护默认远端分支）

    func testCleanerMovesToTrashPrunesDeletesMergedBranchAndBlocksTOCTOUDirtyChange() async throws {
        guard let git = BoundedSubprocessRunner.resolveRealGitExecutable() else {
            throw XCTSkip("No real local git executable available")
        }

        let repoURL = tempRoot.appendingPathComponent("app-repo", isDirectory: true)
        try FileManager.default.createDirectory(at: repoURL, withIntermediateDirectories: true)
        runGit(git, in: repoURL, ["init", "-b", "main"])
        runGit(git, in: repoURL, ["config", "user.name", "Test Bot"])
        runGit(git, in: repoURL, ["config", "user.email", "test@example.com"])
        try "v1\n".write(to: repoURL.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        runGit(git, in: repoURL, ["add", "."])
        runGit(git, in: repoURL, ["commit", "-m", "init"])

        // Worktree A：干净已合入，预期安全移入废纸篓 + prune + 删除本地分支
        let wtClean = repoURL.appendingPathComponent(".worktrees/clean-merged", isDirectory: true)
        runGit(git, in: repoURL, ["worktree", "add", "-b", "feat/clean-done", wtClean.path, "main"])

        // Worktree B：扫描时干净，但清理前被写入新改动，预期触发 Git TOCTOU 复核拦截
        let wtRace = repoURL.appendingPathComponent(".worktrees/race-dirty", isDirectory: true)
        runGit(git, in: repoURL, ["worktree", "add", "-b", "feat/race-dirty", wtRace.path, "main"])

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
        let itemRace = try XCTUnwrap(scan.allWorktrees.first { $0.branchName == "feat/race-dirty" })
        XCTAssertTrue(itemClean.isDefaultSelected)
        XCTAssertTrue(itemRace.isDefaultSelected)

        // 模拟扫描结束后、清理前用户刚在 wtRace 里新写了代码
        try "unsaved work\n".write(to: wtRace.appendingPathComponent("new-file.swift"), atomically: true, encoding: .utf8)

        let cleaner = GitWorktreeCleaner(
            denylist: HardcodedDenylist(homeDirectory: tempRoot.path),
            trashMover: LocalTestTrashMover(trashDirectory: trashDir),
            gitExecutableOverride: git,
            activeProcessProvider: { ActiveProcessDirectorySnapshot() }
        )

        let batch = cleaner.cleanBatch(
            items: [itemClean, itemRace],
            options: GitWorktreeCleaner.CleanupOptions(deleteMergedLocalBranches: true, allowSquashForceDelete: true)
        )

        XCTAssertEqual(batch.succeededCount, 1)
        XCTAssertEqual(batch.failedCount, 1)
        XCTAssertEqual(batch.deletedLocalBranchCount, 1)

        // 验证 Worktree A 已移入废纸篓、主仓元数据已 prune、本地已合入分支已删
        XCTAssertFalse(FileManager.default.fileExists(atPath: wtClean.path))
        let trashedContents = try FileManager.default.contentsOfDirectory(atPath: trashDir.path)
        XCTAssertEqual(trashedContents.count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: "\(repoURL.path)/.git/worktrees/\(itemClean.worktreeAdminName)"))

        let branchList = try BoundedSubprocessRunner.run(
            executable: git,
            arguments: ["-C", repoURL.path, "branch", "--list", "feat/clean-done"],
            environmentOverrides: BoundedSubprocessRunner.nonInteractiveGitEnvironment
        )
        XCTAssertTrue(branchList.stdout.isEmpty, "已合入本地分支应被安全删除")

        // 验证 Worktree B 因 TOCTOU 脏改动被拦截保留
        XCTAssertTrue(FileManager.default.fileExists(atPath: wtRace.path))
        let raceOutcome = try XCTUnwrap(batch.outcomes.first { $0.itemID == itemRace.id })
        XCTAssertFalse(raceOutcome.succeeded)
        XCTAssertEqual(raceOutcome.message.key, "worktree.clean.error.toctou_dirty")

        // 验证独立删除远端分支拒绝删除受保护默认分支 main
        let mainMockItem = GitWorktreeItem(
            id: "mock",
            worktreeAdminName: "mock",
            mainRepoPath: repoURL.path,
            mainRepoName: "app-repo",
            path: wtRace.path,
            branchName: "main",
            headSHA: nil,
            isDetachedHead: false,
            isPrunable: false,
            isLocked: false,
            lockReason: nil,
            activeProcessName: nil,
            lastActivityAt: nil,
            isRecentlyActive: false,
            workingTree: GitWorkingTreeStatus(),
            commitStatus: GitCommitStatus(),
            remoteDescriptor: GitRemoteDescriptor(
                kind: .github, host: "github.com", projectPath: "Lorwy/Demo", remoteName: "origin", rawURL: "git@github.com:Lorwy/Demo.git"
            ),
            remoteVerification: .verified(nil),
            mergeStatus: .unmerged,
            recommendation: .reviewRequired,
            nonDefaultReasons: [],
            identity: nil,
            allocatedBytes: 0
        )
        let protectedRemoteRes = cleaner.deleteRemoteBranch(for: mainMockItem, defaultBranchName: "main")
        XCTAssertFalse(protectedRemoteRes.succeeded)
        XCTAssertEqual(protectedRemoteRes.message.key, "worktree.clean.error.protected_default_branch")
    }

    // MARK: - 2. 偏好配置、Keychain 内存替身、定期守护负载退避与三端路由联动

    @MainActor
    func testPreferencesGuardianDeferralAndNavigation() async {
        struct HighLoadSampler: SystemLoadSampling {
            func sample() -> SystemLoadSnapshot {
                SystemLoadSnapshot(cpuUsageRatio: 0.72, thermalState: .nominal, isLowPowerMode: false)
            }
        }

        let prefStore = InMemoryWorktreePreferencesStore()
        let tokenStore = InMemoryChangeRequestTokenStore()
        let prefs = WorktreePreferences(store: prefStore, tokenStore: tokenStore, homeDirectory: tempRoot.path)

        XCTAssertEqual(prefs.idleThresholdDays, 7)
        prefs.idleThresholdDays = 14
        XCTAssertEqual(prefStore.loadSnapshot()?.idleThresholdDays, 14)

        // 保存自建 GitLab Token 时自动同步域名映射
        XCTAssertTrue(prefs.saveHostToken(host: "git.internal.corp", token: "glpat-secret", platform: .gitlab))
        XCTAssertEqual(tokenStore.token(forHost: "git.internal.corp"), "glpat-secret")
        XCTAssertTrue(prefs.hostMappings.contains(GitHostPlatformMapping(host: "git.internal.corp", kind: .gitlab)))

        // 定期守护遇高负载自动推迟（纯只读且礼让系统）
        let stateStore = InMemoryWorktreeMonitorStateStore()
        let controller = WorktreeMonitorController(
            preferences: prefs,
            stateStore: stateStore,
            loadMonitor: HighLoadSampler()
        )
        await controller.runSingleBackgroundPatrol()
        XCTAssertTrue(controller.deferredDueToHighLoad)

        // 暂缓 7 天提醒控制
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
        stateStore.saveSynchronously(
            PersistedWorktreeMonitorState(schemaVersion: 1, summary: summary)
        )
        let restoredController = WorktreeMonitorController(
            preferences: prefs,
            stateStore: stateStore
        )
        restoredController.restorePersistedSummaryAndStartPatrolIfNeeded()
        XCTAssertTrue(restoredController.shouldShowGuardianReminder())
        XCTAssertTrue(restoredController.isPathInsideKnownWorktree("/Users/dev/Code/app/.worktrees/wt-1/.build"))
        XCTAssertFalse(restoredController.isPathInsideKnownWorktree("/Users/dev/Code/other"))

        restoredController.snoozeReminders(days: 7)
        XCTAssertFalse(restoredController.shouldShowGuardianReminder())
        restoredController.prepareForApplicationTermination()

        // 验证 AppShellState 一键直达「开发环境 → Git Worktree」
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

    // MARK: - 3. 中英文词表完整性验证

    func testWorktreeLocalizationKeysExistInBothChineseAndEnglish() {
        let catalog = LocalizedCatalog.load()
        let worktreeKeys = catalog.allKeys.filter {
            $0.hasPrefix("worktree.") || $0.hasPrefix("settings.worktree.") || $0.hasPrefix("dev.section.")
        }
        XCTAssertGreaterThan(worktreeKeys.count, 80)
        for key in worktreeKeys {
            let zh = catalog.string(forKey: key, localeIdentifier: "zh-Hans")
            let en = catalog.string(forKey: key, localeIdentifier: "en")
            XCTAssertNotEqual(zh, key, "缺少中文词条：\(key)")
            XCTAssertNotEqual(en, key, "缺少英文词条：\(key)")
            XCTAssertFalse(zh.contains("%@"), "中文词条不得使用 %@，应使用 {0} 占位符：\(key)")
            XCTAssertFalse(en.contains("%@"), "英文词条不得使用 %@，应使用 {0} 占位符：\(key)")
        }

        // 验证多参数占位符正确替换且顺序准确
        let zhSummary = catalog.format(
            key: "worktree.group.summary",
            arguments: ["4", "2"],
            localeIdentifier: "zh-Hans"
        )
        XCTAssertEqual(zhSummary, "4 个工作区 · 2 个推荐清理")

        let zhRemoteAlert = catalog.format(
            key: "worktree.remote_delete.alert_message",
            arguments: ["origin/feat-demo", "SpaceGuard"],
            localeIdentifier: "zh-Hans"
        )
        XCTAssertTrue(zhRemoteAlert.contains("远端仓库 SpaceGuard"))
        XCTAssertTrue(zhRemoteAlert.contains("分支 origin/feat-demo"))
        XCTAssertFalse(zhRemoteAlert.contains("{0}"))
        XCTAssertFalse(zhRemoteAlert.contains("{1}"))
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
