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
        XCTAssertEqual(GitWorktreeScanner.classifyHost("code.corp.example", mappings: merged), .gitlab)
    }

    // MARK: - 2. 真实 Git 仓库：授权根外保护、Submodule 排除、共享 .git 不计费、忽略本地配置、嵌套仓、缺失独有 detached 提交

    func testScanEnforcesAuthorizedRootScopeIgnoredConfigProtectionNestedRepoAndMissingDetachedCommit() async throws {
        guard let git = BoundedSubprocessRunner.resolveRealGitExecutable() else {
            throw XCTSkip("No real local git executable available")
        }

        let authorizedDir = tempRoot.appendingPathComponent("authorized-code", isDirectory: true)
        let outsideDir = tempRoot.appendingPathComponent("outside-unauthorized", isDirectory: true)
        try FileManager.default.createDirectory(at: authorizedDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)

        let repoURL = authorizedDir.appendingPathComponent("demo-project", isDirectory: true)
        try FileManager.default.createDirectory(at: repoURL, withIntermediateDirectories: true)
        runGit(git, in: repoURL, ["init", "-b", "main"])
        runGit(git, in: repoURL, ["config", "user.name", "Test Bot"])
        runGit(git, in: repoURL, ["config", "user.email", "test@example.com"])

        try ".build/\n.env\n*.zip\n".write(to: repoURL.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
        try "hello\n".write(to: repoURL.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        runGit(git, in: repoURL, ["add", "."])
        runGit(git, in: repoURL, ["commit", "-m", "init"])

        // 写入 1 MiB 共享大包在主仓 .git/objects，验证绝不计入关联 Worktree
        let sharedPackDir = repoURL.appendingPathComponent(".git/objects/pack", isDirectory: true)
        try FileManager.default.createDirectory(at: sharedPackDir, withIntermediateDirectories: true)
        try Data(repeating: 0xAB, count: 1_048_576).write(to: sharedPackDir.appendingPathComponent("mock-shared.pack"))

        // 1) 干净已合入且无任何被忽略本地目录 → 默认勾选（同时写入已跟踪测试数据验证独立体积不计入主仓 1 MiB 共享包）
        let mergedWT = repoURL.appendingPathComponent(".worktrees/wt-merged", isDirectory: true)
        runGit(git, in: repoURL, ["worktree", "add", "-b", "feat/merged", mergedWT.path, "main"])
        try Data(repeating: 0x01, count: 65_536).write(to: mergedWT.appendingPathComponent("tracked-data.bin"))
        runGit(git, in: mergedWT, ["add", "tracked-data.bin"])
        runGit(git, in: mergedWT, ["commit", "-m", "add tracked fixture"])
        runGit(git, in: repoURL, ["merge", "--ff-only", "feat/merged"])

        // 2) Git 干净但含被忽略的 .env 与验收包 .zip → 不得默认勾选！
        let envWT = repoURL.appendingPathComponent(".worktrees/wt-ignored-env", isDirectory: true)
        runGit(git, in: repoURL, ["worktree", "add", "-b", "feat/has-env", envWT.path, "main"])
        try "SECRET=1\n".write(to: envWT.appendingPathComponent(".env"), atomically: true, encoding: .utf8)
        try Data(repeating: 0x50, count: 4096).write(to: envWT.appendingPathComponent("acceptance.zip"))

        // 3) 位于授权扫描根目录之外的关联 Worktree → 只读 protectedActive，不可选删
        let outsideWT = outsideDir.appendingPathComponent("wt-outside", isDirectory: true)
        runGit(git, in: repoURL, ["worktree", "add", "-b", "feat/outside", outsideWT.path, "main"])

        // 4) 包含超过 4 层的深层嵌套 Git 仓库（6 层深，且藏在 target/ 构建目录内）→ foundNestedGit + protectedActive
        let nestedWT = repoURL.appendingPathComponent(".worktrees/wt-nested", isDirectory: true)
        runGit(git, in: repoURL, ["worktree", "add", "-b", "feat/nested", nestedWT.path, "main"])
        let innerRepo = nestedWT.appendingPathComponent("target/a/b/c/d/deep-sub-repo", isDirectory: true)
        try FileManager.default.createDirectory(at: innerRepo, withIntermediateDirectories: true)
        runGit(git, in: innerRepo, ["init", "-b", "main"])

        // 4b) 含不可读子目录（chmod 000）→ nestedGitState == .unverifiable + protectedActive
        let unreadableWT = repoURL.appendingPathComponent(".worktrees/wt-unreadable", isDirectory: true)
        runGit(git, in: repoURL, ["worktree", "add", "-b", "feat/unreadable", unreadableWT.path, "main"])
        let lockedSubdir = unreadableWT.appendingPathComponent("secret-dir", isDirectory: true)
        try FileManager.default.createDirectory(at: lockedSubdir, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: lockedSubdir.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: lockedSubdir.path) }

        // 4c) 忽略目录 target/ 内含无扩展名二进制（不再依赖扩展名黑名单，任意忽略目录一律不默认勾选整树）
        let cacheWithBinaryWT = repoURL.appendingPathComponent(".worktrees/wt-target-bin", isDirectory: true)
        runGit(git, in: repoURL, ["worktree", "add", "-b", "feat/target-bin", cacheWithBinaryWT.path, "main"])
        try "target/\nbuild/\n".write(to: cacheWithBinaryWT.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
        runGit(git, in: cacheWithBinaryWT, ["add", ".gitignore"])
        runGit(git, in: cacheWithBinaryWT, ["commit", "-m", "ignore target and build"])
        runGit(git, in: repoURL, ["merge", "--ff-only", "feat/target-bin"])
        let targetDir = cacheWithBinaryWT.appendingPathComponent("target/release/deep", isDirectory: true)
        try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
        try Data(repeating: 0x50, count: 4096).write(to: targetDir.appendingPathComponent("custom_binary"))

        // 4d) 关联主仓库位于授权根外，仅 worktree 位于授权目录内 → 只读 mainRepoOutsideAuthorizedRoots
        let unauthMainRepo = outsideDir.appendingPathComponent("unauth-main-repo", isDirectory: true)
        try FileManager.default.createDirectory(at: unauthMainRepo, withIntermediateDirectories: true)
        runGit(git, in: unauthMainRepo, ["init", "-b", "main"])
        runGit(git, in: unauthMainRepo, ["config", "user.name", "Test Bot"])
        runGit(git, in: unauthMainRepo, ["config", "user.email", "test@example.com"])
        try "ext\n".write(to: unauthMainRepo.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        runGit(git, in: unauthMainRepo, ["add", "."])
        runGit(git, in: unauthMainRepo, ["commit", "-m", "init ext"])
        let extLinkedWT = authorizedDir.appendingPathComponent("agent-wt-external-main", isDirectory: true)
        runGit(git, in: unauthMainRepo, ["worktree", "add", "-b", "feat/ext-main", extLinkedWT.path, "main"])

        // 5) 缺失目录但 detached HEAD 带有未合入独有提交 → 保护元数据，不得默认勾选！
        let missingUniqueWT = repoURL.appendingPathComponent(".worktrees/wt-missing-unique", isDirectory: true)
        runGit(git, in: repoURL, ["worktree", "add", "--detach", missingUniqueWT.path, "main"])
        try "unique detached work\n".write(to: missingUniqueWT.appendingPathComponent("detached.txt"), atomically: true, encoding: .utf8)
        runGit(git, in: missingUniqueWT, ["add", "detached.txt"])
        runGit(git, in: missingUniqueWT, ["commit", "-m", "unique detached commit"])
        try FileManager.default.removeItem(at: missingUniqueWT)

        // 6) 缺失目录且已合入 main（无独有提交）→ 允许默认勾选清理单条元数据
        let missingCleanWT = repoURL.appendingPathComponent(".worktrees/wt-missing-clean", isDirectory: true)
        runGit(git, in: repoURL, ["worktree", "add", "-b", "feat/missing-clean", missingCleanWT.path, "main"])
        try FileManager.default.removeItem(at: missingCleanWT)

        // 7) 伪造 Git Submodule（指向 .git/modules/sublib）→ 必须严格排除
        let submodDir = authorizedDir.appendingPathComponent("fake-submodule", isDirectory: true)
        try FileManager.default.createDirectory(at: submodDir, withIntermediateDirectories: true)
        try "gitdir: \(repoURL.path)/.git/modules/sublib\n".write(
            to: submodDir.appendingPathComponent(".git"), atomically: true, encoding: .utf8
        )

        let scanner = GitWorktreeScanner(
            denylist: HardcodedDenylist(homeDirectory: tempRoot.path),
            homeDirectory: tempRoot.path,
            gitExecutableOverride: git,
            remoteVerifier: nil,
            activeProcessProvider: { ActiveProcessDirectorySnapshot() }
        )

        let config = GitWorktreeScanConfiguration(
            roots: [GitWorktreeScanRoot(path: authorizedDir.path, kind: .custom, isDefault: false, isEnabled: true)],
            idleThresholdDays: 7,
            recentlyActiveWindowSeconds: 0,
            enableRemoteVerification: false
        )

        let result = await scanner.scan(configuration: config, includeSizes: true)
        let group = try XCTUnwrap(result.groups.first { $0.repoName == "demo-project" })
        XCTAssertEqual(group.worktrees.count, 8, "应发现 demo-project 下 8 个真实 worktree，排除 submodule")

        // 验证 1：已合入 + 仅含纯 .build 缓存
        let mergedItem = try XCTUnwrap(group.worktrees.first { $0.branchName == "feat/merged" })
        XCTAssertEqual(mergedItem.recommendation, .recommendedClean)
        XCTAssertTrue(mergedItem.isDefaultSelected)
        XCTAssertTrue(mergedItem.isWithinAuthorizedRoots)
        XCTAssertTrue(mergedItem.isMainRepoWithinAuthorizedRoots)
        XCTAssertTrue(mergedItem.isBidirectionalLinkVerified)
        XCTAssertEqual(mergedItem.nestedGitState, .verifiedNone)
        XCTAssertNotNil(mergedItem.workingTree.statusEvidenceDigest)
        XCTAssertEqual(mergedItem.workingTree.ignoredNonCacheCount, 0)
        let mergedSize = try XCTUnwrap(mergedItem.allocatedBytes)
        XCTAssertGreaterThanOrEqual(mergedSize, 65_536)
        XCTAssertLessThan(mergedSize, 512_000)

        // 验证 2：含被忽略的 .env 与 acceptance.zip → 不默认勾选
        let envItem = try XCTUnwrap(group.worktrees.first { $0.branchName == "feat/has-env" })
        XCTAssertFalse(envItem.isDefaultSelected)
        XCTAssertEqual(envItem.workingTree.ignoredNonCacheCount, 2)

        // 验证 2b：target/ 忽略目录内含无扩展名二进制 → 不靠扩展名猜测，一律不默认勾选整树，同时只读展示构建产物占比
        let targetBinItem = try XCTUnwrap(group.worktrees.first { $0.branchName == "feat/target-bin" })
        XCTAssertFalse(targetBinItem.isDefaultSelected, "包含任意被忽略目录（含无扩展名二进制）时不得默认勾选整树清理")
        XCTAssertGreaterThanOrEqual(targetBinItem.workingTree.ignoredNonCacheCount, 1)
        XCTAssertGreaterThanOrEqual(targetBinItem.buildArtifactBytes ?? 0, 4096)

        // 验证 3：授权根外关联 Worktree → protectedActive 只读
        let outsideItem = try XCTUnwrap(group.worktrees.first { $0.branchName == "feat/outside" })
        XCTAssertFalse(outsideItem.isWithinAuthorizedRoots)
        XCTAssertEqual(outsideItem.recommendation, .protectedActive)
        XCTAssertFalse(outsideItem.isSelectableForCleanup)

        // 验证 4：超过 4 层的深层嵌套仓库（且位于 target/ 内）→ foundNestedGit + protectedActive
        let nestedItem = try XCTUnwrap(group.worktrees.first { $0.branchName == "feat/nested" })
        XCTAssertEqual(nestedItem.nestedGitState, .foundNestedGit)
        XCTAssertEqual(nestedItem.recommendation, .protectedActive)
        XCTAssertFalse(nestedItem.isSelectableForCleanup)

        // 验证 4b：含不可读子目录（chmod 000）→ nestedGitState == .unverifiable + protectedActive
        let unreadableItem = try XCTUnwrap(group.worktrees.first { $0.branchName == "feat/unreadable" })
        XCTAssertEqual(unreadableItem.nestedGitState, .unverifiable)
        XCTAssertEqual(unreadableItem.recommendation, .protectedActive)
        XCTAssertFalse(unreadableItem.isSelectableForCleanup)

        // 验证 4c：关联主仓位于授权根外 → 展示但 isMainRepoWithinAuthorizedRoots == false + protectedActive
        let extGroup = try XCTUnwrap(result.groups.first { $0.repoName == "unauth-main-repo" })
        let extItem = try XCTUnwrap(extGroup.worktrees.first)
        XCTAssertTrue(extItem.isWithinAuthorizedRoots)
        XCTAssertFalse(extItem.isMainRepoWithinAuthorizedRoots)
        XCTAssertEqual(extItem.recommendation, .protectedActive)
        XCTAssertFalse(extItem.isSelectableForCleanup)
        XCTAssertTrue(extItem.nonDefaultReasons.contains(.mainRepoOutsideAuthorizedRoots))

        // 验证 BoundedSubprocessRunner 显式报告输出截断
        let truncatedRun = try BoundedSubprocessRunner.run(
            executable: "/usr/bin/python3",
            arguments: ["-c", "print('A' * 4096)"],
            timeoutSeconds: 5,
            maxOutputBytes: 1024
        )
        XCTAssertEqual(truncatedRun.exitCode, 0)
        XCTAssertTrue(truncatedRun.stdoutTruncated)
        XCTAssertFalse(truncatedRun.isCompleteOutput)

        // 验证 5：缺失但有独有 detached 提交 → 保护元数据，不得默认勾选
        let missingUniqueItem = try XCTUnwrap(group.worktrees.first { $0.path.hasSuffix("wt-missing-unique") })
        XCTAssertTrue(missingUniqueItem.isPrunable)
        XCTAssertFalse(missingUniqueItem.isDefaultSelected, "缺失目录带有未合入 detached 独有提交时不得默认清理元数据")
        XCTAssertTrue(missingUniqueItem.nonDefaultReasons.contains(.missingWithUnmergedHead))

        // 验证 6：缺失且已合入无独有提交 → 允许默认勾选
        let missingCleanItem = try XCTUnwrap(group.worktrees.first { $0.branchName == "feat/missing-clean" })
        XCTAssertTrue(missingCleanItem.isPrunable)
        XCTAssertTrue(missingCleanItem.isDefaultSelected)

        // 验证外置未挂载卷路径绝不误判为 confirmedMissing
        let offlineVolState = GitWorktreeScanner.evaluatePathExistence(
            atPath: "/Volumes/SpaceGuardOfflineTestVol-\(UUID().uuidString)/worktree-a"
        )
        if case .unverifiable = offlineVolState {
            // 符合预期
        } else {
            XCTFail("未挂载的外置卷路径应归为 unverifiable，实际：\(offlineVolState)")
        }
    }

    // MARK: - 3. GitHub & GitLab 双通道核验：来源仓库/目标分支绑定 + 分页截断防误判

    func testRemoteVerifierBindsRepoAndBaseBranchAndDetectsPaginationTruncation() async throws {
        struct MockCLIRunner: ChangeRequestCLIRunning {
            let installed: Set<String>
            let handler: @Sendable (String, [String]) -> BoundedSubprocessRunner.Result

            func resolveExecutable(named name: String) -> String? {
                installed.contains(name) ? "/mock/bin/\(name)" : nil
            }

            func run(
                executable: String,
                arguments: [String],
                environment: [String: String],
                timeout: TimeInterval
            ) throws -> BoundedSubprocessRunner.Result {
                handler((executable as NSString).lastPathComponent, arguments)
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

        // 场景 A：GitHub 返回跨 Fork 同名分支（head.repo != base.repo）与指向非默认分支的 PR，均不得误匹配；同仓且目标 main 才匹配
        let ghJSON = """
        [
          {
            "number": 10,
            "title": "Fork PR with same branch name",
            "state": "closed",
            "merged_at": "2026-12-10T00:00:00Z",
            "head": { "ref": "feat/shared", "sha": "forksha", "repo": { "full_name": "stranger/SpaceGuard" } },
            "base": { "ref": "main", "repo": { "full_name": "Lorwy/SpaceGuard" } }
          },
          {
            "number": 11,
            "title": "Merged to release branch only",
            "state": "closed",
            "merged_at": "2026-12-11T00:00:00Z",
            "head": { "ref": "feat/wrong-base", "sha": "relsha", "repo": { "full_name": "Lorwy/SpaceGuard" } },
            "base": { "ref": "release-1.0", "repo": { "full_name": "Lorwy/SpaceGuard" } }
          },
          {
            "number": 12,
            "title": "Real merged PR",
            "state": "closed",
            "merged_at": "2026-12-12T00:00:00Z",
            "head": { "ref": "feat/real", "sha": "realsha123", "repo": { "full_name": "Lorwy/SpaceGuard" } },
            "base": { "ref": "main", "repo": { "full_name": "Lorwy/SpaceGuard" } }
          }
        ]
        """
        let ghVerifier = RemoteChangeRequestVerifier(
            tokenProvider: nil,
            httpFetcher: MockHTTPFetcher { _ in (Data(), 500) },
            cliRunner: MockCLIRunner(installed: ["gh"]) { _, _ in
                BoundedSubprocessRunner.Result(exitCode: 0, timedOut: false, cancelled: false, stdout: ghJSON, stderr: "")
            },
            cacheTTLSeconds: 0,
            maxPages: 2,
            pageSize: 10
        )
        let ghRemote = GitRemoteDescriptor(
            kind: .github, host: "github.com", projectPath: "Lorwy/SpaceGuard", remoteName: "origin", rawURL: "git@github.com:Lorwy/SpaceGuard.git"
        )
        let ghResults = await ghVerifier.verifyRepository(
            remote: ghRemote,
            branches: ["feat/shared", "feat/wrong-base", "feat/real"],
            defaultBaseBranch: "main"
        )
        XCTAssertEqual(ghResults["feat/shared"], .verified(nil), "跨 Fork 同名分支不得误匹配")
        XCTAssertEqual(ghResults["feat/wrong-base"], .verified(nil), "目标分支不匹配 main 的 PR 不得误匹配")
        if case let .verified(realPR?) = ghResults["feat/real"] {
            XCTAssertEqual(realPR.displayBadge, "PR #12")
            XCTAssertEqual(realPR.state, .merged)
        } else {
            XCTFail("应匹配到同仓目标 main 的 PR #12")
        }

        // 场景 B：GitLab REST API 分页截断（每页满额且超过 maxPages），未命中的分支必须返回 `.unavailable(.paginationTruncated)`
        let fullPageGitLab = """
        [
          { "iid": 1, "title": "other", "state": "merged", "source_branch": "feat/other", "target_branch": "main", "source_project_id": 7, "target_project_id": 7, "sha": "aaa" }
        ]
        """
        let truncatedVerifier = RemoteChangeRequestVerifier(
            tokenProvider: MockTokenProvider(tokens: ["git.corp.example": "glpat-read"]),
            httpFetcher: MockHTTPFetcher { req in
                XCTAssertEqual(req.value(forHTTPHeaderField: "PRIVATE-TOKEN"), "glpat-read")
                XCTAssertTrue(req.url?.absoluteString.contains("org%2Fsub%2Frepo") == true)
                return (Data(fullPageGitLab.utf8), 200)
            },
            cliRunner: MockCLIRunner(installed: []) { _, _ in
                BoundedSubprocessRunner.Result(exitCode: 1, timedOut: false, cancelled: false, stdout: "", stderr: "")
            },
            cacheTTLSeconds: 0,
            maxPages: 1,
            pageSize: 1
        )
        let glRemote = GitRemoteDescriptor(
            kind: .gitlab, host: "git.corp.example", projectPath: "org/sub/repo", remoteName: "origin", rawURL: "git@git.corp.example:org/sub/repo.git"
        )
        let glResults = await truncatedVerifier.verifyRepository(
            remote: glRemote,
            branches: ["feat/missing-in-page-1"],
            defaultBaseBranch: "main"
        )
        XCTAssertEqual(glResults["feat/missing-in-page-1"], .unavailable(.paginationTruncated))
    }

    // MARK: - 4. 智能推荐真值表（未知提交计数 + SHA 分叉 + 离线严格降级）

    func testMergeStatusTruthTableEnforcesUnknownCommitCheckSHACheckAndStrictOfflinePolicy() {
        // 1) 提交状态未知（rev-list 失败）→ 必须返回 unknownCommitStatus，绝不放行
        let unknownStatus = WorktreeRecommendationEngine.resolveMergeStatus(
            hasRemote: false,
            headSHA: "1111111",
            commitStatus: GitCommitStatus(uniqueAheadCount: nil, unpushedCount: nil, isAncestorOfBase: false, commitStatusVerified: false),
            remoteVerification: .notApplicable
        )
        XCTAssertEqual(unknownStatus, .unknownCommitStatus)

        // 2) 绑定远端但无法联网核验（含分页截断）：即便本地 isAncestorOfBase == true，也归为 unverifiedRemote
        let offlineStatus = WorktreeRecommendationEngine.resolveMergeStatus(
            hasRemote: true,
            headSHA: "1111111",
            commitStatus: GitCommitStatus(uniqueAheadCount: 0, unpushedCount: 0, isAncestorOfBase: true, commitStatusVerified: true),
            remoteVerification: .unavailable(.offline)
        )
        XCTAssertEqual(offlineStatus, .unverifiedRemote(.offline))

        // 3) Squash 合入 GitLab MR 且 SHA 一致 → mergedByChangeRequest(isSquash: true)
        let mergedCR = ChangeRequestInfo(
            platform: .gitlab, number: 18, title: "Squashed feature", state: .merged,
            headBranch: "feat/squash", baseBranch: "main", isSameRepositoryHead: true,
            headSHA: "aaaa11112222", isSquashMerged: true
        )
        let squashOK = WorktreeRecommendationEngine.resolveMergeStatus(
            hasRemote: true,
            headSHA: "aaaa11112222",
            commitStatus: GitCommitStatus(uniqueAheadCount: 2, unpushedCount: 0, isAncestorOfBase: false, commitStatusVerified: true),
            remoteVerification: .verified(mergedCR)
        )
        XCTAssertEqual(squashOK, .mergedByChangeRequest(isSquash: true))

        // 4) 合入后本地有新提交（SHA 不一致）→ mergedWithNewCommits
        let diverged = WorktreeRecommendationEngine.resolveMergeStatus(
            hasRemote: true,
            headSHA: "bbbb99998888",
            commitStatus: GitCommitStatus(uniqueAheadCount: 1, unpushedCount: 1, isAncestorOfBase: false, commitStatusVerified: true),
            remoteVerification: .verified(mergedCR)
        )
        XCTAssertEqual(diverged, .mergedWithNewCommits)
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
