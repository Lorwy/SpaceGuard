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
            maxOutputBytes: 512 * 1024
        )
    }
}

/// GitHub + GitLab（含自建实例）双通道 PR/MR 联网核验器：
/// 1. 优先复用本地已登录的 `gh`（GitHub）或 `glab`（GitLab）CLI 按仓单次批量查询；
/// 2. 未安装或未登录 CLI 时，自动回退到原生 `URLSession` + 按域名配置的 Keychain 只读 Token；
/// 3. 内置仓库级短 TTL 缓存防止触发 API 限流；任何离线/鉴权失败均返回 `.unavailable`，绝不误判已合入。
public final class RemoteChangeRequestVerifier: GitWorktreeScanner.RemoteVerifying, @unchecked Sendable {
    private struct CacheEntry {
        let fetchedAt: Date
        let outcome: RepoFetchOutcome
    }

    private enum RepoFetchOutcome {
        case fetched([ChangeRequestInfo])
        case failed(RemoteVerificationUnavailableReason)
    }

    private let tokenProvider: (any ChangeRequestTokenProviding)?
    private let httpFetcher: any ChangeRequestHTTPFetching
    private let cliRunner: any ChangeRequestCLIRunning
    private let cacheTTLSeconds: TimeInterval
    private let cliTimeoutSeconds: TimeInterval
    private let cacheLock = OSAllocatedUnfairLock<[String: CacheEntry]>(initialState: [:])

    public init(
        tokenProvider: (any ChangeRequestTokenProviding)? = nil,
        httpFetcher: any ChangeRequestHTTPFetching = SystemChangeRequestHTTPFetcher(),
        cliRunner: any ChangeRequestCLIRunning = SystemChangeRequestCLIRunner(),
        cacheTTLSeconds: TimeInterval = 15 * 60,
        cliTimeoutSeconds: TimeInterval = 8
    ) {
        self.tokenProvider = tokenProvider
        self.httpFetcher = httpFetcher
        self.cliRunner = cliRunner
        self.cacheTTLSeconds = max(0, cacheTTLSeconds)
        self.cliTimeoutSeconds = max(1, cliTimeoutSeconds)
    }

    /// 清空内存缓存（例如用户修改 Token 或手动强制刷新时调用）。
    public func clearCache() {
        cacheLock.withLock { $0.removeAll() }
    }

    public func verifyRepository(
        remote: GitRemoteDescriptor,
        branches: Set<String>
    ) async -> [String: RemoteVerificationStatus] {
        guard remote.kind != .unknown else {
            return Dictionary(uniqueKeysWithValues: branches.map { ($0, .unavailable(.unsupportedPlatform)) })
        }

        let outcome = await fetchRepositoryChangeRequests(remote: remote)
        switch outcome {
        case let .failed(reason):
            return Dictionary(uniqueKeysWithValues: branches.map { ($0, .unavailable(reason)) })
        case let .fetched(allRequests):
            var result: [String: RemoteVerificationStatus] = [:]
            result.reserveCapacity(branches.count)
            for branch in branches {
                let matched = Self.selectBestChangeRequest(forBranch: branch, from: allRequests)
                result[branch] = .verified(matched)
            }
            return result
        }
    }

    // MARK: - 双通道查询（CLI 优先 + REST API/Keychain Token 兜底）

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

        // 通道 1：本地 `gh` CLI
        if let ghPath = cliRunner.resolveExecutable(named: "gh") {
            let apiEndpoint = "repos/\(remote.projectPath)/pulls?state=all&per_page=100&sort=updated&direction=desc"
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
                if result.exitCode == 0, !result.timedOut, !result.cancelled {
                    if let data = result.stdout.data(using: .utf8),
                       let parsed = Self.parseGitHubPullRequestsJSON(data) {
                        return .fetched(parsed)
                    }
                    cliFailureReason = .apiError("GitHub CLI 返回无法解析的 JSON")
                } else {
                    cliFailureReason = Self.classifyCLIError(result)
                }
            } catch {
                cliFailureReason = .apiError(error.localizedDescription)
            }
        }

        // 通道 2：原生 URLSession + Keychain 只读 Token
        if let token = tokenProvider?.token(forHost: remote.host), !token.isEmpty {
            return await fetchGitHubViaREST(remote: remote, token: token)
        }

        return .failed(cliFailureReason)
    }

    private func fetchGitHubViaREST(remote: GitRemoteDescriptor, token: String) async -> RepoFetchOutcome {
        let baseURL: String
        if remote.host.lowercased() == "github.com" {
            baseURL = "https://api.github.com/repos/\(remote.projectPath)/pulls?state=all&per_page=100&sort=updated&direction=desc"
        } else {
            baseURL = "https://\(remote.host)/api/v3/repos/\(remote.projectPath)/pulls?state=all&per_page=100&sort=updated&direction=desc"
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
            if statusCode == 200 {
                if let parsed = Self.parseGitHubPullRequestsJSON(data) {
                    return .fetched(parsed)
                }
                return .failed(.apiError("GitHub REST API JSON 解析失败"))
            }
            return .failed(Self.classifyHTTPStatus(statusCode))
        } catch {
            return .failed(Self.classifyNetworkError(error))
        }
    }

    private func fetchGitLabMergeRequests(remote: GitRemoteDescriptor) async -> RepoFetchOutcome {
        var cliFailureReason: RemoteVerificationUnavailableReason = .cliNotInstalled
        let encodedProject = Self.encodeGitLabProjectPath(remote.projectPath)

        // 通道 1：本地 `glab` CLI（支持 gitlab.com 与自建 GitLab 实例）
        if let glabPath = cliRunner.resolveExecutable(named: "glab") {
            let endpoint = "projects/\(encodedProject)/merge_requests?state=all&per_page=100&order_by=updated_at&sort=desc"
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
                if result.exitCode == 0, !result.timedOut, !result.cancelled {
                    if let data = result.stdout.data(using: .utf8),
                       let parsed = Self.parseGitLabMergeRequestsJSON(data) {
                        return .fetched(parsed)
                    }
                    cliFailureReason = .apiError("GitLab CLI 返回无法解析的 JSON")
                } else {
                    cliFailureReason = Self.classifyCLIError(result)
                }
            } catch {
                cliFailureReason = .apiError(error.localizedDescription)
            }
        }

        // 通道 2：原生 URLSession 直连 GitLab REST API v4 + Keychain `read_api` Token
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
        let urlString = "https://\(remote.host)/api/v4/projects/\(encodedProject)/merge_requests?state=all&per_page=100&order_by=updated_at&sort=desc"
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
            if statusCode == 200 {
                if let parsed = Self.parseGitLabMergeRequestsJSON(data) {
                    return .fetched(parsed)
                }
                return .failed(.apiError("GitLab API v4 JSON 解析失败"))
            }
            return .failed(Self.classifyHTTPStatus(statusCode))
        } catch {
            return .failed(Self.classifyNetworkError(error))
        }
    }

    // MARK: - JSON 解析与最佳匹配选择

    /// 将 GitLab 多级子组路径（如 `org/team/sub/repo`）编码为 API v4 所需的 `%2F` 形式。
    public static func encodeGitLabProjectPath(_ projectPath: String) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/")
        return projectPath.addingPercentEncoding(withAllowedCharacters: allowed)
            ?? projectPath.replacingOccurrences(of: "/", with: "%2F")
    }

    /// 解析 GitHub `/pulls` REST JSON 响应。
    public static func parseGitHubPullRequestsJSON(_ data: Data) -> [ChangeRequestInfo]? {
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
                headSHA: headSHA,
                mergeCommitSHA: mergeCommitSHA,
                squashCommitSHA: nil,
                webURL: webURL,
                mergedAt: mergedAt,
                isSquashMerged: false
            )
        }
    }

    /// 解析 GitLab `/merge_requests` API v4 JSON 响应。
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
                headSHA: headSHA,
                mergeCommitSHA: mergeCommitSHA,
                squashCommitSHA: squashCommitSHA,
                webURL: webURL,
                mergedAt: mergedAt,
                isSquashMerged: isSquash
            )
        }
    }

    /// 同分支名存在多条历史 PR/MR 时，优先选仍打开的，其次选最新已合入的，最后选最新已关闭的。
    public static func selectBestChangeRequest(
        forBranch branch: String,
        from requests: [ChangeRequestInfo]
    ) -> ChangeRequestInfo? {
        let matching = requests.filter { $0.headBranch == branch }
        guard !matching.isEmpty else { return nil }
        if let openOne = matching.first(where: { $0.state == .open }) {
            return openOne
        }
        if let mergedOne = matching.first(where: { $0.state == .merged }) {
            return mergedOne
        }
        return matching.first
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
