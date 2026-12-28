import Foundation
import SpaceGuardCore
import SpaceGuardUninstaller
import XCTest

final class GitWorktreeScannerTests: XCTestCase {
    private var tempRoot: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("spaceguard-wt-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        tempRoot = base
    }

    override func tearDownWithError() throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
        try super.tearDownWithError()
    }

    // MARK: - 1. 远端 URL 解析与自建 GitLab 多级子组识别

    func testParseRemoteURLSupportsGitHubAndMultiLevelGitLabSubgroups() throws {
        let gh = try XCTUnwrap(
            GitWorktreeScanner.parseRemoteURL("git@github.com:Lorwy/SpaceGuard.git")
        )
        XCTAssertEqual(gh.kind, .github)
        XCTAssertEqual(gh.host, "github.com")
        XCTAssertEqual(gh.projectPath, "Lorwy/SpaceGuard")

        let glSubgroup = try XCTUnwrap(
            GitWorktreeScanner.parseRemoteURL("git@gitlab.com:acme/platform/core/billing-service.git")
        )
        XCTAssertEqual(glSubgroup.kind, .gitlab)
        XCTAssertEqual(glSubgroup.host, "gitlab.com")
        XCTAssertEqual(glSubgroup.projectPath, "acme/platform/core/billing-service")

        let customSelfHosted = try XCTUnwrap(
            GitWorktreeScanner.parseRemoteURL(
                "ssh://git@git.company.internal:2222/team/sub/app.git",
                hostMappings: [GitHostPlatformMapping(host: "git.company.internal", kind: .gitlab)]
            )
        )
        XCTAssertEqual(customSelfHosted.kind, .gitlab)
        XCTAssertEqual(customSelfHosted.host, "git.company.internal")
        XCTAssertEqual(customSelfHosted.projectPath, "team/sub/app")

        // 自动读取 ~/.config/glab-cli/config.yml 发现自建 GitLab 主机
        let fakeHome = tempRoot.appendingPathComponent("home", isDirectory: true)
        let glabDir = fakeHome.appendingPathComponent(".config/glab-cli", isDirectory: true)
        try FileManager.default.createDirectory(at: glabDir, withIntermediateDirectories: true)
        let glabConfig = """
        git_protocol: ssh
        hosts:
          code.corp.example:
            token: redacted
        """
        try glabConfig.write(to: glabDir.appendingPathComponent("config.yml"), atomically: true, encoding: .utf8)

        let merged = GitWorktreeScanner.mergedHostMappings(userMappings: [], homeDirectory: fakeHome.path)
        XCTAssertEqual(
            GitWorktreeScanner.classifyHost("code.corp.example", mappings: merged),
            .gitlab
        )
    }

    // MARK: - 2. 真实临时 Git 仓库：Worktree 发现、排除 Submodule、不重复统计主仓共享 `.git`、脏状态/锁定/活跃进程

    func testScanDiscoversRealWorktreesExcludesSubmodulesAndSharedGitObjects() async throws {
        guard let git = BoundedSubprocessRunner.resolveRealGitExecutable() else {
            throw XCTSkip("No real local git executable available")
        }

        let repoURL = tempRoot.appendingPathComponent("demo-project", isDirectory: true)
        try FileManager.default.createDirectory(at: repoURL, withIntermediateDirectories: true)
        runGit(git, in: repoURL, ["init", "-b", "main"])
        runGit(git, in: repoURL, ["config", "user.name", "Test Bot"])
        runGit(git, in: repoURL, ["config", "user.email", "test@example.com"])

        try "hello\n".write(to: repoURL.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        runGit(git, in: repoURL, ["add", "."])
        runGit(git, in: repoURL, ["commit", "-m", "init"])

        // 在主仓库 .git/objects 下写入 1 MiB 模拟共享大对象，验证绝不会计入 linked worktree 独立体积
        let sharedPackDir = repoURL.appendingPathComponent(".git/objects/pack", isDirectory: true)
        try FileManager.default.createDirectory(at: sharedPackDir, withIntermediateDirectories: true)
        try Data(repeating: 0xAB, count: 1_048_576).write(to: sharedPackDir.appendingPathComponent("mock-shared.pack"))

        // 1) 已合入且干净的 worktree（含 .build 构建缓存）
        let mergedWT = repoURL.appendingPathComponent(".worktrees/wt-merged", isDirectory: true)
        runGit(git, in: repoURL, ["worktree", "add", "-b", "feat/merged", mergedWT.path, "main"])
        let buildDir = mergedWT.appendingPathComponent(".build", isDirectory: true)
        try FileManager.default.createDirectory(at: buildDir, withIntermediateDirectories: true)
        try ".build/\n".write(to: mergedWT.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
        runGit(git, in: mergedWT, ["add", ".gitignore"])
        runGit(git, in: mergedWT, ["commit", "-m", "add gitignore"])
        runGit(git, in: repoURL, ["merge", "--ff-only", "feat/merged"])
        try Data(repeating: 0x01, count: 65_536).write(to: buildDir.appendingPathComponent("cache.bin"))

        // 2) 有未提交改动的 worktree
        let dirtyWT = repoURL.appendingPathComponent(".worktrees/wt-dirty", isDirectory: true)
        runGit(git, in: repoURL, ["worktree", "add", "-b", "feat/dirty", dirtyWT.path, "main"])
        try "draft\n".write(to: dirtyWT.appendingPathComponent("untracked.txt"), atomically: true, encoding: .utf8)

        // 3) 锁定的 worktree
        let lockedWT = repoURL.appendingPathComponent(".worktrees/wt-locked", isDirectory: true)
        runGit(git, in: repoURL, ["worktree", "add", "-b", "feat/locked", lockedWT.path, "main"])
        runGit(git, in: repoURL, ["worktree", "lock", "--reason", "release freeze", lockedWT.path])

        // 4) 目录已删除的失效元数据（prunable）worktree
        let prunableWT = repoURL.appendingPathComponent(".worktrees/wt-prunable", isDirectory: true)
        runGit(git, in: repoURL, ["worktree", "add", "-b", "feat/prunable", prunableWT.path, "main"])
        try FileManager.default.removeItem(at: prunableWT)

        // 5) 模拟 Git Submodule 的 `.git` 指针文件（指向 .git/modules/sublib）——必须被严格排除
        let submodDir = tempRoot.appendingPathComponent("fake-submodule", isDirectory: true)
        try FileManager.default.createDirectory(at: submodDir, withIntermediateDirectories: true)
        try "gitdir: \(repoURL.path)/.git/modules/sublib\n".write(
            to: submodDir.appendingPathComponent(".git"),
            atomically: true,
            encoding: .utf8
        )

        let scanner = GitWorktreeScanner(
            denylist: HardcodedDenylist(homeDirectory: tempRoot.path),
            homeDirectory: tempRoot.path,
            gitExecutableOverride: git,
            remoteVerifier: nil,
            activeProcessProvider: { ActiveProcessDirectorySnapshot() }
        )

        let config = GitWorktreeScanConfiguration(
            roots: [GitWorktreeScanRoot(path: tempRoot.path, kind: .custom, isDefault: false, isEnabled: true)],
            idleThresholdDays: 7,
            recentlyActiveWindowSeconds: 0,
            enableRemoteVerification: false
        )

        let result = await scanner.scan(configuration: config, includeSizes: true)
        XCTAssertTrue(result.gitExecutableAvailable)
        XCTAssertEqual(result.groups.count, 1)

        let group = try XCTUnwrap(result.groups.first)
        XCTAssertEqual(group.repoName, "demo-project")
        XCTAssertEqual(group.worktrees.count, 4, "应只发现 4 个真实 worktree，绝不把 submodule 误判进来")

        let mergedItem = try XCTUnwrap(group.worktrees.first { $0.branchName == "feat/merged" })
        XCTAssertEqual(mergedItem.recommendation, .recommendedClean)
        XCTAssertTrue(mergedItem.isDefaultSelected)
        XCTAssertTrue(mergedItem.workingTree.isClean)
        XCTAssertEqual(mergedItem.commitStatus.uniqueAheadCount, 0)
        // 验证独立占用远小于主仓库 .git/objects 里的 1 MiB 共享包，且正确拆分 .build 占用
        let mergedSize = try XCTUnwrap(mergedItem.allocatedBytes)
        XCTAssertGreaterThanOrEqual(mergedSize, 65_536)
        XCTAssertLessThan(mergedSize, 512_000, "不得把主仓库共享 .git/objects 计入 worktree 独立占用")
        XCTAssertGreaterThanOrEqual(mergedItem.buildArtifactBytes ?? 0, 65_536)
        XCTAssertTrue(mergedItem.topBuildArtifactNames.contains(".build"))

        let dirtyItem = try XCTUnwrap(group.worktrees.first { $0.branchName == "feat/dirty" })
        XCTAssertEqual(dirtyItem.recommendation, .highRiskDirty)
        XCTAssertFalse(dirtyItem.isDefaultSelected)
        XCTAssertEqual(dirtyItem.workingTree.untrackedCount, 1)

        let lockedItem = try XCTUnwrap(group.worktrees.first { $0.branchName == "feat/locked" })
        XCTAssertEqual(lockedItem.recommendation, .protectedActive)
        XCTAssertFalse(lockedItem.isSelectableForCleanup)
        XCTAssertEqual(lockedItem.lockReason, "release freeze")

        let prunableItem = try XCTUnwrap(group.worktrees.first { $0.branchName == "feat/prunable" })
        XCTAssertTrue(prunableItem.isPrunable)
        XCTAssertEqual(prunableItem.recommendation, .recommendedClean)
        XCTAssertTrue(prunableItem.isDefaultSelected)
    }

    // MARK: - 3. GitHub & GitLab 双通道核验（CLI 优先 + REST API/Token 兜底 + 离线降级）

    func testRemoteVerifierSupportsGitLabCLIFallbackToRESTAndGitHubCLI() async throws {
        struct MockCLIRunner: ChangeRequestCLIRunning {
            let installed: Set<String>
            let outputs: [String: BoundedSubprocessRunner.Result]

            func resolveExecutable(named name: String) -> String? {
                installed.contains(name) ? "/mock/bin/\(name)" : nil
            }

            func run(
                executable: String,
                arguments: [String],
                environment: [String: String],
                timeout: TimeInterval
            ) throws -> BoundedSubprocessRunner.Result {
                let name = (executable as NSString).lastPathComponent
                return outputs[name] ?? BoundedSubprocessRunner.Result(
                    exitCode: 1, timedOut: false, cancelled: false, stdout: "", stderr: "not logged in"
                )
            }
        }

        struct MockTokenProvider: ChangeRequestTokenProviding {
            let tokens: [String: String]
            func token(forHost host: String) -> String? { tokens[host.lowercased()] }
        }

        struct MockHTTPFetcher: ChangeRequestHTTPFetching {
            let handler: @Sendable (URLRequest) async throws -> (Data, Int)
            func fetch(request: URLRequest) async throws -> (data: Data, statusCode: Int) {
                try await handler(request)
            }
        }

        // 场景 A：自建 GitLab 未装 glab，但 Keychain 配置了只读 Token → 自动走 REST API v4 + 多级子组 %2F 编码
        let gitlabJSON = """
        [
          {
            "iid": 42,
            "title": "feat: add worktree cleanup",
            "state": "merged",
            "source_branch": "feat/wt",
            "sha": "abc1234567890",
            "squash": true,
            "web_url": "https://git.corp.example/org/sub/repo/-/merge_requests/42",
            "merged_at": "2026-12-20T08:00:00Z"
          }
        ]
        """
        let verifier = RemoteChangeRequestVerifier(
            tokenProvider: MockTokenProvider(tokens: ["git.corp.example": "glpat-readonly"]),
            httpFetcher: MockHTTPFetcher { req in
                XCTAssertEqual(req.value(forHTTPHeaderField: "PRIVATE-TOKEN"), "glpat-readonly")
                XCTAssertTrue(req.url?.absoluteString.contains("org%2Fsub%2Frepo") == true)
                return (Data(gitlabJSON.utf8), 200)
            },
            cliRunner: MockCLIRunner(installed: [], outputs: [:]),
            cacheTTLSeconds: 0
        )

        let gitlabRemote = GitRemoteDescriptor(
            kind: .gitlab,
            host: "git.corp.example",
            projectPath: "org/sub/repo",
            remoteName: "origin",
            rawURL: "git@git.corp.example:org/sub/repo.git"
        )
        let glResults = await verifier.verifyRepository(remote: gitlabRemote, branches: ["feat/wt"])
        let status = try XCTUnwrap(glResults["feat/wt"])
        guard case let .verified(cr?) = status else {
            return XCTFail("Expected verified GitLab MR")
        }
        XCTAssertEqual(cr.displayBadge, "MR !42")
        XCTAssertEqual(cr.state, .merged)
        XCTAssertEqual(cr.headSHA, "abc1234567890")
        XCTAssertTrue(cr.isSquashMerged)

        // 场景 B：GitHub 走 `gh` CLI 通道
        let ghJSON = """
        [
          {
            "number": 99,
            "title": "Fix race",
            "state": "closed",
            "merged_at": null,
            "html_url": "https://github.com/Lorwy/SpaceGuard/pull/99",
            "head": { "ref": "fix/closed-unmerged", "sha": "deadbeef" }
          }
        ]
        """
        let ghVerifier = RemoteChangeRequestVerifier(
            tokenProvider: nil,
            httpFetcher: MockHTTPFetcher { _ in (Data(), 500) },
            cliRunner: MockCLIRunner(
                installed: ["gh"],
                outputs: [
                    "gh": BoundedSubprocessRunner.Result(
                        exitCode: 0, timedOut: false, cancelled: false, stdout: ghJSON, stderr: ""
                    )
                ]
            ),
            cacheTTLSeconds: 0
        )
        let ghRemote = GitRemoteDescriptor(
            kind: .github,
            host: "github.com",
            projectPath: "Lorwy/SpaceGuard",
            remoteName: "origin",
            rawURL: "git@github.com:Lorwy/SpaceGuard.git"
        )
        let ghResults = await ghVerifier.verifyRepository(remote: ghRemote, branches: ["fix/closed-unmerged"])
        guard case let .verified(ghCR?) = ghResults["fix/closed-unmerged"] else {
            return XCTFail("Expected verified GitHub PR")
        }
        XCTAssertEqual(ghCR.displayBadge, "PR #99")
        XCTAssertEqual(ghCR.state, .closed)
    }

    // MARK: - 4. 智能推荐真值表（SHA 一致性防分支复用 + 无法联网核验严控不默认勾选）

    func testMergeStatusTruthTableEnforcesSHACheckAndStrictOfflinePolicy() {
        // 1) 绑定远端但无法联网核验：即便本地 isAncestorOfBase == true，也必须归为 unverifiedRemote
        let offlineStatus = WorktreeRecommendationEngine.resolveMergeStatus(
            hasRemote: true,
            headSHA: "1111111",
            commitStatus: GitCommitStatus(uniqueAheadCount: 0, unpushedCount: 0, isAncestorOfBase: true),
            remoteVerification: .unavailable(.offline)
        )
        XCTAssertEqual(offlineStatus, .unverifiedRemote(.offline))

        // 2) Squash 合入的 GitLab MR：headSHA 与本地一致 → 确认为 mergedByChangeRequest(isSquash: true)
        let mergedCR = ChangeRequestInfo(
            platform: .gitlab,
            number: 18,
            title: "Squashed feature",
            state: .merged,
            headBranch: "feat/squash",
            headSHA: "aaaa11112222",
            isSquashMerged: true
        )
        let squashOK = WorktreeRecommendationEngine.resolveMergeStatus(
            hasRemote: true,
            headSHA: "aaaa11112222",
            commitStatus: GitCommitStatus(uniqueAheadCount: 2, unpushedCount: 0, isAncestorOfBase: false),
            remoteVerification: .verified(mergedCR)
        )
        XCTAssertEqual(squashOK, .mergedByChangeRequest(isSquash: true))

        // 3) 分支复用 / 合入后追加新提交：PR 已合入，但本地 HEAD 与 PR headSHA 不一致 → 阻断并标记 mergedWithNewCommits
        let diverged = WorktreeRecommendationEngine.resolveMergeStatus(
            hasRemote: true,
            headSHA: "bbbb99998888",
            commitStatus: GitCommitStatus(uniqueAheadCount: 1, unpushedCount: 1, isAncestorOfBase: false),
            remoteVerification: .verified(mergedCR)
        )
        XCTAssertEqual(diverged, .mergedWithNewCommits)

        // 4) 关闭未合入 PR → closedUnmerged
        let closedCR = ChangeRequestInfo(
            platform: .github,
            number: 77,
            title: "Abandoned",
            state: .closed,
            headBranch: "feat/abandoned",
            headSHA: "cccc3333"
        )
        XCTAssertEqual(
            WorktreeRecommendationEngine.resolveMergeStatus(
                hasRemote: true,
                headSHA: "cccc3333",
                commitStatus: GitCommitStatus(uniqueAheadCount: 1, unpushedCount: 0, isAncestorOfBase: false),
                remoteVerification: .verified(closedCR)
            ),
            .closedUnmerged
        )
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
