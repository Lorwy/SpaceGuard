import Foundation
import os

/// 按主机域名读取只读 PAT（生产环境由 macOS Keychain 提供，单测可注入内存替身）。
public protocol ChangeRequestTokenProviding: Sendable {
    func token(forHost host: String) -> String?
}

/// 轻量 HTTP 请求抽象（默认走原生 `URLSession`，零第三方依赖，方便离线单测注入）。
public protocol ChangeRequestHTTPFetching: Sendable {
    func fetch(request: URLRequest) async throws -> (data: Data, statusCode: Int)
}

/// 生产环境基于 Apple 原生 `URLSession` 的只读 API 请求器。
public struct SystemChangeRequestHTTPFetcher: ChangeRequestHTTPFetching {
    private let timeoutSeconds: TimeInterval

    public init(timeoutSeconds: TimeInterval = 8) {
        self.timeoutSeconds = max(1, timeoutSeconds)
    }

    public func fetch(request: URLRequest) async throws -> (data: Data, statusCode: Int) {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeoutSeconds
        config.timeoutIntervalForResource = timeoutSeconds + 2
        config.waitsForConnectivity = false
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: request)
        let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
        return (data, statusCode)
    }
}

/// 轻量 CLI 子进程抽象（默认复用 `BoundedSubprocessRunner`，单测可注入模拟 `gh` / `glab` 输出）。
public protocol ChangeRequestCLIRunning: Sendable {
    func resolveExecutable(named name: String) -> String?
    func run(
        executable: String,
        arguments: [String],
        environment: [String: String],
        timeout: TimeInterval
    ) throws -> BoundedSubprocessRunner.Result
}

/// 默认 CLI 运行器实现。
public struct SystemChangeRequestCLIRunner: ChangeRequestCLIRunning {
    public init() {}

    public func resolveExecutable(named name: String) -> String? {
        BoundedSubprocessRunner.resolveCLIExecutable(named: name)
    }

    public func run(
        executable: String,
        arguments: [String],
        environment: [String: String],
        timeout: TimeInterval
    ) throws -> BoundedSubprocessRunner.Result {
        try BoundedSubprocessRunner.run(
            executable: executable,
            arguments: arguments,
            environmentOverrides: environment,
            timeoutSeconds: timeout,
            maxOutputBytes: 1024 * 1024
        )
    }
}

/// GitHub + GitLab（含自建实例）双通道 PR/MR 联网核验器：
/// 1. 优先复用本地已登录的 `gh`（GitHub）或 `glab`（GitLab）CLI 按仓分页查询；
/// 2. 未安装或未登录 CLI 时，自动回退原生 `URLSession` + 按域名配置的 Keychain 只读 Token；
/// 3. 绑定来源仓库（排除跨 Fork 同名分支）与目标主分支，并显式识别分页截断（截断未命中返回 `.unavailable(.paginationTruncated)`，绝不假装核验通过）。
public final class RemoteChangeRequestVerifier: GitWorktreeScanner.RemoteVerifying, @unchecked Sendable {
    private struct CacheEntry {
        let fetchedAt: Date
        let outcome: RepoFetchOutcome
    }

    private enum RepoFetchOutcome {
        case fetched(requests: [ChangeRequestInfo], isTruncated: Bool)
        case failed(RemoteVerificationUnavailableReason)
    }

    private let tokenProvider: (any ChangeRequestTokenProviding)?
    private let httpFetcher: any ChangeRequestHTTPFetching
    private let cliRunner: any ChangeRequestCLIRunning
    private let cacheTTLSeconds: TimeInterval
    private let cliTimeoutSeconds: TimeInterval
    private let maxPages: Int
    private let pageSize: Int
    private let cacheLock = OSAllocatedUnfairLock<[String: CacheEntry]>(initialState: [:])

    public init(
        tokenProvider: (any ChangeRequestTokenProviding)? = nil,
        httpFetcher: any ChangeRequestHTTPFetching = SystemChangeRequestHTTPFetcher(),
        cliRunner: any ChangeRequestCLIRunning = SystemChangeRequestCLIRunner(),
        cacheTTLSeconds: TimeInterval = 15 * 60,
        cliTimeoutSeconds: TimeInterval = 8,
        maxPages: Int = 5,
        pageSize: Int = 100
    ) {
        self.tokenProvider = tokenProvider
        self.httpFetcher = httpFetcher
        self.cliRunner = cliRunner
        self.cacheTTLSeconds = max(0, cacheTTLSeconds)
        self.cliTimeoutSeconds = max(1, cliTimeoutSeconds)
        self.maxPages = max(1, min(maxPages, 10))
        self.pageSize = max(1, min(pageSize, 100))
    }

    /// 清空内存缓存（例如用户修改 Token 或手动强制刷新时调用）。
    public func clearCache() {
        cacheLock.withLock { $0.removeAll() }
    }

    public func verifyRepository(
        remote: GitRemoteDescriptor,
        branches: Set<String>,
        defaultBaseBranch: String?
    ) async -> [String: RemoteVerificationStatus] {
        guard remote.kind != .unknown else {
            return Dictionary(uniqueKeysWithValues: branches.map { ($0, .unavailable(.unsupportedPlatform)) })
        }

        let outcome = await fetchRepositoryChangeRequests(remote: remote)
        switch outcome {
        case let .failed(reason):
            return Dictionary(uniqueKeysWithValues: branches.map { ($0, .unavailable(reason)) })
        case let .fetched(allRequests, isTruncated):
            var result: [String: RemoteVerificationStatus] = [:]
            result.reserveCapacity(branches.count)
            for branch in branches {
                let matched = Self.selectBestChangeRequest(
                    forBranch: branch,
                    expectedBaseBranch: defaultBaseBranch,
                    from: allRequests
                )
                if let matched {
                    result[branch] = .verified(matched)
                } else if isTruncated {
                    // 分页已截断且未在已取页中命中：绝不可误判为「无关联 PR/MR」，按未完整核验处理
                    result[branch] = .unavailable(.paginationTruncated)
                } else {
                    result[branch] = .verified(nil)
                }
            }
            return result
        }
    }

    // MARK: - 双通道分页查询（CLI 优先 + REST API/Keychain Token 兜底）

    private func fetchRepositoryChangeRequests(remote: GitRemoteDescriptor) async -> RepoFetchOutcome {
        let now = Date()
        if cacheTTLSeconds > 0,
           let cached = cacheLock.withLock({ $0[remote.cacheKey] }),
           now.timeIntervalSince(cached.fetchedAt) < cacheTTLSeconds {
            return cached.outcome
        }

        let outcome: RepoFetchOutcome
        switch remote.kind {
        case .github:
            outcome = await fetchGitHubPullRequests(remote: remote)
        case .gitlab:
            outcome = await fetchGitLabMergeRequests(remote: remote)
        case .unknown:
            outcome = .failed(.unsupportedPlatform)
        }

        if cacheTTLSeconds > 0 {
            cacheLock.withLock { cache in
                cache[remote.cacheKey] = CacheEntry(fetchedAt: now, outcome: outcome)
            }
        }
        return outcome
    }

    private func fetchGitHubPullRequests(remote: GitRemoteDescriptor) async -> RepoFetchOutcome {
        var cliFailureReason: RemoteVerificationUnavailableReason = .cliNotInstalled

        if let ghPath = cliRunner.resolveExecutable(named: "gh") {
            var accumulated: [ChangeRequestInfo] = []
            var page = 1
            var succeededAllPages = true
            var isTruncated = false

            while page <= maxPages {
                let apiEndpoint = "repos/\(remote.projectPath)/pulls?state=all&per_page=\(pageSize)&page=\(page)&sort=updated&direction=desc"
                var args = ["api"]
                if remote.host.lowercased() != "github.com" {
                    args.append(contentsOf: ["--hostname", remote.host])
                }
                args.append(apiEndpoint)

                do {
                    let result = try cliRunner.run(
                        executable: ghPath,
                        arguments: args,
                        environment: ["GH_PROMPT_DISABLED": "1"],
                        timeout: cliTimeoutSeconds
                    )
                    if result.exitCode == 0, !result.timedOut, !result.cancelled,
                       let data = result.stdout.data(using: .utf8),
                       let parsed = Self.parseGitHubPullRequestsJSON(data, expectedProjectPath: remote.projectPath) {
                        accumulated.append(contentsOf: parsed)
                        if parsed.count < pageSize {
                            break
                        }
                        if page == maxPages {
                            isTruncated = true
                        }
                        page += 1
                    } else {
                        cliFailureReason = (result.exitCode == 0)
                            ? .apiError("GitHub CLI 返回无法解析的 JSON")
                            : Self.classifyCLIError(result)
                        succeededAllPages = false
                        break
                    }
                } catch {
                    cliFailureReason = .apiError(error.localizedDescription)
                    succeededAllPages = false
                    break
                }
            }

            if succeededAllPages {
                return .fetched(requests: accumulated, isTruncated: isTruncated)
            }
        }

        if let token = tokenProvider?.token(forHost: remote.host), !token.isEmpty {
            return await fetchGitHubViaREST(remote: remote, token: token)
        }

        return .failed(cliFailureReason)
    }

    private func fetchGitHubViaREST(remote: GitRemoteDescriptor, token: String) async -> RepoFetchOutcome {
        var accumulated: [ChangeRequestInfo] = []
        var isTruncated = false

        for page in 1...maxPages {
            let baseURL: String
            if remote.host.lowercased() == "github.com" {
                baseURL = "https://api.github.com/repos/\(remote.projectPath)/pulls?state=all&per_page=\(pageSize)&page=\(page)&sort=updated&direction=desc"
            } else {
                baseURL = "https://\(remote.host)/api/v3/repos/\(remote.projectPath)/pulls?state=all&per_page=\(pageSize)&page=\(page)&sort=updated&direction=desc"
            }
            guard let url = URL(string: baseURL) else {
                return .failed(.apiError("无效的 GitHub API URL"))
            }

            var request = URLRequest(url: url)
            request.httpMethod = "GET"
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            request.setValue("SpaceGuard", forHTTPHeaderField: "User-Agent")

            do {
                let (data, statusCode) = try await httpFetcher.fetch(request: request)
                guard statusCode == 200 else {
                    return .failed(Self.classifyHTTPStatus(statusCode))
                }
                guard let parsed = Self.parseGitHubPullRequestsJSON(data, expectedProjectPath: remote.projectPath) else {
                    return .failed(.apiError("GitHub REST API JSON 解析失败"))
                }
                accumulated.append(contentsOf: parsed)
                if parsed.count < pageSize {
                    return .fetched(requests: accumulated, isTruncated: false)
                }
                if page == maxPages {
                    isTruncated = true
                }
            } catch {
                return .failed(Self.classifyNetworkError(error))
            }
        }
        return .fetched(requests: accumulated, isTruncated: isTruncated)
    }

    private func fetchGitLabMergeRequests(remote: GitRemoteDescriptor) async -> RepoFetchOutcome {
        var cliFailureReason: RemoteVerificationUnavailableReason = .cliNotInstalled
        let encodedProject = Self.encodeGitLabProjectPath(remote.projectPath)

        if let glabPath = cliRunner.resolveExecutable(named: "glab") {
            var accumulated: [ChangeRequestInfo] = []
            var page = 1
            var succeededAllPages = true
            var isTruncated = false

            while page <= maxPages {
                let endpoint = "projects/\(encodedProject)/merge_requests?state=all&per_page=\(pageSize)&page=\(page)&order_by=updated_at&sort=desc"
                do {
                    let result = try cliRunner.run(
                        executable: glabPath,
                        arguments: ["api", endpoint],
                        environment: [
                            "GITLAB_HOST": remote.host,
                            "NO_PROMPT": "1"
                        ],
                        timeout: cliTimeoutSeconds
                    )
                    if result.exitCode == 0, !result.timedOut, !result.cancelled,
                       let data = result.stdout.data(using: .utf8),
                       let parsed = Self.parseGitLabMergeRequestsJSON(data) {
                        accumulated.append(contentsOf: parsed)
                        if parsed.count < pageSize {
                            break
                        }
                        if page == maxPages {
                            isTruncated = true
                        }
                        page += 1
                    } else {
                        cliFailureReason = (result.exitCode == 0)
                            ? .apiError("GitLab CLI 返回无法解析的 JSON")
                            : Self.classifyCLIError(result)
                        succeededAllPages = false
                        break
                    }
                } catch {
                    cliFailureReason = .apiError(error.localizedDescription)
                    succeededAllPages = false
                    break
                }
            }

            if succeededAllPages {
                return .fetched(requests: accumulated, isTruncated: isTruncated)
            }
        }

        if let token = tokenProvider?.token(forHost: remote.host), !token.isEmpty {
            return await fetchGitLabViaREST(remote: remote, encodedProject: encodedProject, token: token)
        }

        return .failed(cliFailureReason)
    }

    private func fetchGitLabViaREST(
        remote: GitRemoteDescriptor,
        encodedProject: String,
        token: String
    ) async -> RepoFetchOutcome {
        var accumulated: [ChangeRequestInfo] = []
        var isTruncated = false

        for page in 1...maxPages {
            let urlString = "https://\(remote.host)/api/v4/projects/\(encodedProject)/merge_requests?state=all&per_page=\(pageSize)&page=\(page)&order_by=updated_at&sort=desc"
            guard let url = URL(string: urlString) else {
                return .failed(.apiError("无效的 GitLab API URL"))
            }

            var request = URLRequest(url: url)
            request.httpMethod = "GET"
            request.setValue(token, forHTTPHeaderField: "PRIVATE-TOKEN")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.setValue("SpaceGuard", forHTTPHeaderField: "User-Agent")

            do {
                let (data, statusCode) = try await httpFetcher.fetch(request: request)
                guard statusCode == 200 else {
                    return .failed(Self.classifyHTTPStatus(statusCode))
                }
                guard let parsed = Self.parseGitLabMergeRequestsJSON(data) else {
                    return .failed(.apiError("GitLab API v4 JSON 解析失败"))
                }
                accumulated.append(contentsOf: parsed)
                if parsed.count < pageSize {
                    return .fetched(requests: accumulated, isTruncated: false)
                }
                if page == maxPages {
                    isTruncated = true
                }
            } catch {
                return .failed(Self.classifyNetworkError(error))
            }
        }
        return .fetched(requests: accumulated, isTruncated: isTruncated)
    }

    // MARK: - JSON 解析与同仓/目标分支严格匹配

    /// 将 GitLab 多级子组路径（如 `org/team/sub/repo`）编码为 API v4 所需的 `%2F` 形式。
    public static func encodeGitLabProjectPath(_ projectPath: String) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/")
        return projectPath.addingPercentEncoding(withAllowedCharacters: allowed)
            ?? projectPath.replacingOccurrences(of: "/", with: "%2F")
    }

    /// 解析 GitHub `/pulls` REST JSON 响应，同时提取目标分支 `base.ref` 并校验来源仓库归属。
    public static func parseGitHubPullRequestsJSON(
        _ data: Data,
        expectedProjectPath: String? = nil
    ) -> [ChangeRequestInfo]? {
        guard let array = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            return nil
        }
        let isoParser = ISO8601DateFormatter()
        isoParser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let isoFallback = ISO8601DateFormatter()

        return array.compactMap { obj -> ChangeRequestInfo? in
            guard let number = obj["number"] as? Int,
                  let head = obj["head"] as? [String: Any],
                  let headBranch = head["ref"] as? String else {
                return nil
            }
            let base = obj["base"] as? [String: Any]
            let baseBranch = base?["ref"] as? String
            let headRepo = head["repo"] as? [String: Any]
            let headRepoFullName = (headRepo?["full_name"] as? String)?.lowercased()
            let baseRepo = base?["repo"] as? [String: Any]
            let baseRepoFullName = (baseRepo?["full_name"] as? String)?.lowercased() ?? expectedProjectPath?.lowercased()

            let isSameRepo: Bool
            if let headRepoFullName, let baseRepoFullName {
                isSameRepo = (headRepoFullName == baseRepoFullName)
            } else {
                // 若 head.repo 已被删或未返回，保守仅在未显式指向其他仓库时允许进一步比对 SHA
                isSameRepo = (headRepoFullName == nil)
            }

            let title = (obj["title"] as? String) ?? ""
            let rawState = ((obj["state"] as? String) ?? "").lowercased()
            let mergedAtStr = obj["merged_at"] as? String
            let mergedAt = mergedAtStr.flatMap { isoParser.date(from: $0) ?? isoFallback.date(from: $0) }
            let state: ChangeRequestState
            if mergedAt != nil {
                state = .merged
            } else if rawState == "open" {
                state = .open
            } else {
                state = .closed
            }
            let headSHA = head["sha"] as? String
            let mergeCommitSHA = obj["merge_commit_sha"] as? String
            let webURL = obj["html_url"] as? String

            return ChangeRequestInfo(
                platform: .github,
                number: number,
                title: title,
                state: state,
                headBranch: headBranch,
                baseBranch: baseBranch,
                isSameRepositoryHead: isSameRepo,
                headSHA: headSHA,
                mergeCommitSHA: mergeCommitSHA,
                squashCommitSHA: nil,
                webURL: webURL,
                mergedAt: mergedAt,
                isSquashMerged: false
            )
        }
    }

    /// 解析 GitLab `/merge_requests` API v4 JSON 响应，同时提取 `target_branch` 与来源项目匹配状态。
    public static func parseGitLabMergeRequestsJSON(_ data: Data) -> [ChangeRequestInfo]? {
        guard let array = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            return nil
        }
        let isoParser = ISO8601DateFormatter()
        isoParser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let isoFallback = ISO8601DateFormatter()

        return array.compactMap { obj -> ChangeRequestInfo? in
            guard let iid = obj["iid"] as? Int,
                  let sourceBranch = obj["source_branch"] as? String else {
                return nil
            }
            let targetBranch = obj["target_branch"] as? String
            let sourceProjectID = obj["source_project_id"] as? Int
            let targetProjectID = obj["target_project_id"] as? Int
            let isSameRepo: Bool
            if let sourceProjectID, let targetProjectID {
                isSameRepo = (sourceProjectID == targetProjectID)
            } else {
                isSameRepo = true
            }

            let title = (obj["title"] as? String) ?? ""
            let rawState = ((obj["state"] as? String) ?? "").lowercased()
            let state: ChangeRequestState
            switch rawState {
            case "merged":
                state = .merged
            case "opened", "locked":
                state = .open
            default:
                state = .closed
            }
            let diffRefs = obj["diff_refs"] as? [String: Any]
            let headSHA = (obj["sha"] as? String) ?? (diffRefs?["head_sha"] as? String)
            let mergeCommitSHA = obj["merge_commit_sha"] as? String
            let squashCommitSHA = obj["squash_commit_sha"] as? String
            let isSquash = (obj["squash"] as? Bool) ?? (squashCommitSHA != nil)
            let webURL = obj["web_url"] as? String
            let mergedAtStr = obj["merged_at"] as? String
            let mergedAt = mergedAtStr.flatMap { isoParser.date(from: $0) ?? isoFallback.date(from: $0) }

            return ChangeRequestInfo(
                platform: .gitlab,
                number: iid,
                title: title,
                state: state,
                headBranch: sourceBranch,
                baseBranch: targetBranch,
                isSameRepositoryHead: isSameRepo,
                headSHA: headSHA,
                mergeCommitSHA: mergeCommitSHA,
                squashCommitSHA: squashCommitSHA,
                webURL: webURL,
                mergedAt: mergedAt,
                isSquashMerged: isSquash
            )
        }
    }

    /// 严格按同源仓库 + 分支名 + 目标分支筛选最佳匹配 PR/MR（排除跨 Fork 或指向非默认目标分支的误匹配）。
    public static func selectBestChangeRequest(
        forBranch branch: String,
        expectedBaseBranch: String? = nil,
        from requests: [ChangeRequestInfo]
    ) -> ChangeRequestInfo? {
        let sameRepoMatching = requests.filter { req in
            guard req.headBranch == branch, req.isSameRepositoryHead else { return false }
            if let expected = expectedBaseBranch, let base = req.baseBranch, !expected.isEmpty, !base.isEmpty {
                return base == expected
            }
            return true
        }
        guard !sameRepoMatching.isEmpty else { return nil }
        if let openOne = sameRepoMatching.first(where: { $0.state == .open }) {
            return openOne
        }
        if let mergedOne = sameRepoMatching.first(where: { $0.state == .merged }) {
            return mergedOne
        }
        return sameRepoMatching.first
    }

    // MARK: - 错误归类

    private static func classifyCLIError(_ result: BoundedSubprocessRunner.Result) -> RemoteVerificationUnavailableReason {
        if result.timedOut { return .offline }
        let msg = result.combinedOutput.lowercased()
        if msg.contains("401") || msg.contains("403") || msg.contains("auth") || msg.contains("login") || msg.contains("token") {
            return .notAuthenticated
        }
        if msg.contains("429") || msg.contains("rate limit") {
            return .rateLimited
        }
        if msg.contains("could not resolve") || msg.contains("no such host") || msg.contains("network") || msg.contains("dial tcp") || msg.contains("timed out") {
            return .offline
        }
        let snippet = result.combinedOutput.split(separator: "\n").last.map(String.init) ?? "exit \(result.exitCode)"
        return .apiError(snippet)
    }

    private static func classifyHTTPStatus(_ code: Int) -> RemoteVerificationUnavailableReason {
        switch code {
        case 401, 403:
            return .notAuthenticated
        case 429:
            return .rateLimited
        default:
            return .apiError("HTTP \(code)")
        }
    }

    private static func classifyNetworkError(_ error: Error) -> RemoteVerificationUnavailableReason {
        if let urlError = error as? URLError {
            switch urlError.code {
            case .notConnectedToInternet, .timedOut, .cannotFindHost, .cannotConnectToHost, .networkConnectionLost, .dnsLookupFailed:
                return .offline
            default:
                break
            }
        }
        return .apiError(error.localizedDescription)
    }
}
