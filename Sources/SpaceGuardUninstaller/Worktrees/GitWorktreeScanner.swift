import Darwin
import Foundation
import SpaceGuardCore
import SpaceGuardScanner

/// Git Worktree 扫描配置。
public struct GitWorktreeScanConfiguration: Sendable, Equatable {
    public let roots: [GitWorktreeScanRoot]
    public let idleThresholdDays: Int
    public let recentlyActiveWindowSeconds: TimeInterval
    public let enableRemoteVerification: Bool
    public let hostMappings: [GitHostPlatformMapping]
    public let maxTraversalDepth: Int
    public let maxTraversalEntries: Int
    public let throttleDiskIO: Bool

    public init(
        roots: [GitWorktreeScanRoot] = GitWorktreeScanRoot.defaultRoots(),
        idleThresholdDays: Int = 7,
        recentlyActiveWindowSeconds: TimeInterval = 15 * 60,
        enableRemoteVerification: Bool = false,
        hostMappings: [GitHostPlatformMapping] = [],
        maxTraversalDepth: Int = 8,
        maxTraversalEntries: Int = 120_000,
        throttleDiskIO: Bool = false
    ) {
        self.roots = roots
        self.idleThresholdDays = max(1, idleThresholdDays)
        self.recentlyActiveWindowSeconds = max(0, recentlyActiveWindowSeconds)
        self.enableRemoteVerification = enableRemoteVerification
        self.hostMappings = hostMappings
        self.maxTraversalDepth = max(2, maxTraversalDepth)
        self.maxTraversalEntries = max(1_000, maxTraversalEntries)
        self.throttleDiskIO = throttleDiskIO
    }
}

/// 活跃进程工作目录探测快照（零子进程，直接读取 Darwin `proc_pidinfo`）。
public struct ActiveProcessDirectorySnapshot: Sendable {
    /// 规范化目录路径 → 进程名。
    public let directoryToProcessName: [String: String]

    public init(directoryToProcessName: [String: String] = [:]) {
        self.directoryToProcessName = directoryToProcessName
    }

    /// 检查给定工作区目录（或其任意子目录）是否正被活跃进程当作当前工作目录使用。
    public func activeProcess(inWorktreePath path: String) -> String? {
        let normalized = Self.normalize(path)
        let prefix = normalized == "/" ? "/" : normalized + "/"
        for (dir, name) in directoryToProcessName {
            if dir == normalized || dir.hasPrefix(prefix) {
                return name
            }
        }
        return nil
    }

    /// 采集当前用户所有进程的 CWD（跳过 SpaceGuard 自身进程）。
    public static func captureCurrentUserProcesses() -> ActiveProcessDirectorySnapshot {
        let selfPID = getpid()
        let estimatedCount = proc_listallpids(nil, 0)
        guard estimatedCount > 0 else { return ActiveProcessDirectorySnapshot() }

        var pids = [pid_t](repeating: 0, count: Int(estimatedCount) + 64)
        let byteSize = Int32(pids.count * MemoryLayout<pid_t>.stride)
        let actualCount = pids.withUnsafeMutableBufferPointer { buffer -> Int32 in
            guard let base = buffer.baseAddress else { return 0 }
            return proc_listallpids(base, byteSize)
        }
        guard actualCount > 0 else { return ActiveProcessDirectorySnapshot() }

        var map: [String: String] = [:]
        let vnodeSize = Int32(MemoryLayout<proc_vnodepathinfo>.stride)
        let maxIndex = min(Int(actualCount), pids.count)

        for idx in 0..<maxIndex {
            let pid = pids[idx]
            guard pid > 0, pid != selfPID else { continue }
            var info = proc_vnodepathinfo()
            let returned = proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, vnodeSize)
            guard returned == vnodeSize else { continue }

            let cwd = withUnsafePointer(to: &info.pvi_cdir.vip_path) { ptr -> String in
                ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { cStr in
                    String(cString: cStr)
                }
            }
            guard cwd.hasPrefix("/") else { continue }
            let normalizedCWD = Self.normalize(cwd)
            if map[normalizedCWD] != nil { continue }

            var nameBuf = [CChar](repeating: 0, count: 256)
            let nameLen = proc_name(pid, &nameBuf, UInt32(nameBuf.count))
            let processName: String
            if nameLen > 0 {
                processName = nameBuf.withUnsafeBufferPointer { ptr in
                    guard let base = ptr.baseAddress else { return "pid \(pid)" }
                    return String(cString: base)
                }
            } else {
                processName = "pid \(pid)"
            }
            map[normalizedCWD] = processName
        }

        return ActiveProcessDirectorySnapshot(directoryToProcessName: map)
    }

    private static func normalize(_ path: String) -> String {
        let standardized = (path as NSString).standardizingPath
        if standardized.hasPrefix("/private/tmp/") || standardized == "/private/tmp" {
            return standardized
        }
        if standardized.hasPrefix("/tmp/") || standardized == "/tmp" {
            return "/private" + standardized
        }
        if standardized.hasPrefix("/var/") || standardized == "/var" {
            return "/private" + standardized
        }
        return standardized
    }
}

/// Git Worktree 发现与只读状态扫描引擎：
/// - 严格闭合授权目录范围、双向 `.git`/commondir 注册归属与嵌套仓库排除；
/// - 严格区分 `exists` / `confirmedMissing` / `unverifiable`（离线外置卷或无权限）；
/// - 识别被 `.gitignore` 忽略的非缓存本地文件（如 `.env`、验收包）与可重建构建缓存；
/// - 绝不把主仓库共享 `.git/objects` 计入任何关联 Worktree 独立占用体积。
public struct GitWorktreeScanner: Sendable {
    /// 远端 PR/MR 批量核验协议（由 `RemoteChangeRequestVerifier` 提供生产实现，单测可注入离线替身）。
    public protocol RemoteVerifying: Sendable {
        func verifyRepository(
            remote: GitRemoteDescriptor,
            branches: Set<String>,
            defaultBaseBranch: String?
        ) async -> [String: RemoteVerificationStatus]
    }

    private static let prunedTraversalNames: Set<String> = [
        "node_modules", ".build", "target", "DerivedData", "Pods", ".venv", "venv",
        "dist", "build", ".next", ".nuxt", ".gradle", ".cargo", "__pycache__",
        "Library", ".Trash", ".Spotlight-V100", ".fseventsd", ".DocumentRevisions-V100",
        "Carthage", "vendor", ".mypy_cache", ".pytest_cache", ".tox"
    ]

    /// 已知可重建的构建与包依赖缓存目录名（用于区分可安全单独清理的缓存与不可重建的本地忽略文件）。
    public static let rebuildableBuildArtifactNames: Set<String> = [
        ".build", "node_modules", "target", "DerivedData", "Pods", ".venv", "venv",
        "dist", "build", ".next", ".nuxt", ".gradle", ".turbo", ".parcel-cache",
        "__pycache__", ".swiftpm"
    ]

    public let denylist: HardcodedDenylist
    public let homeDirectory: String
    public let gitExecutableOverride: String?
    public let remoteVerifier: (any RemoteVerifying)?
    public let activeProcessProvider: @Sendable () -> ActiveProcessDirectorySnapshot

    public init(
        denylist: HardcodedDenylist = HardcodedDenylist(),
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path,
        gitExecutableOverride: String? = nil,
        remoteVerifier: (any RemoteVerifying)? = nil,
        activeProcessProvider: @escaping @Sendable () -> ActiveProcessDirectorySnapshot = {
            ActiveProcessDirectorySnapshot.captureCurrentUserProcesses()
        }
    ) {
        self.denylist = denylist
        self.homeDirectory = homeDirectory
        self.gitExecutableOverride = gitExecutableOverride
        self.remoteVerifier = remoteVerifier
        self.activeProcessProvider = activeProcessProvider
    }

    /// 完整执行一次异步扫描（两阶段支持：`includeSizes: false` 可毫秒先返回列表，随后后台并发补算体积）。
    public func scan(
        configuration: GitWorktreeScanConfiguration = GitWorktreeScanConfiguration(),
        includeSizes: Bool = true,
        now: Date = Date()
    ) async -> GitWorktreeScanResult {
        let enabledRoots = configuration.roots
            .filter(\.isEnabled)
            .map { Self.canonicalPath($0.path) }
            .filter { FileManager.default.fileExists(atPath: $0) }
        let uniqueRoots = Self.deduplicateOrdered(enabledRoots)
        let gitPath = gitExecutableOverride ?? BoundedSubprocessRunner.resolveRealGitExecutable()
        let activeProcesses = activeProcessProvider()

        let discovery = DiskIOPolicyGuard.withThrottledDiskIO(enabled: configuration.throttleDiskIO) {
            (try? DatalessPolicyGuard.withMaterializationDisabled {
                Self.discoverWorktreeRecords(
                    roots: uniqueRoots,
                    maxDepth: configuration.maxTraversalDepth,
                    maxEntries: configuration.maxTraversalEntries
                )
            }) ?? DiscoveryOutput(recordsByRepo: [:], skippedDirectories: 0, wasTruncated: true)
        }

        let effectiveMappings = Self.mergedHostMappings(
            userMappings: configuration.hostMappings,
            homeDirectory: homeDirectory
        )

        var groups: [GitWorktreeRepoGroup] = []
        groups.reserveCapacity(discovery.recordsByRepo.count)

        let sortedRepoPaths = discovery.recordsByRepo.keys.sorted()
        var anyRemoteVerified = false

        for mainRepoPath in sortedRepoPaths {
            if Task.isCancelled { break }
            guard let discoveredRecords = discovery.recordsByRepo[mainRepoPath], !discoveredRecords.isEmpty else {
                continue
            }

            let repoMeta = inspectRepositoryMetadata(
                mainRepoPath: mainRepoPath,
                gitDirPath: discoveredRecords[0].mainGitDirPath,
                gitExecutable: gitPath,
                hostMappings: effectiveMappings
            )

            // 二次结合 `git worktree list --porcelain` 与授权根闭包校验每条记录
            let verifiedRecords = discoveredRecords.map { raw -> DiscoveredWorktreeRecord in
                Self.finalizeRecordOwnership(
                    raw,
                    authorizedRoots: uniqueRoots,
                    gitRegisteredPaths: repoMeta.registeredWorktreePaths
                )
            }

            let localInspections = verifiedRecords.map { record in
                inspectWorktreeLocally(
                    record: record,
                    repoMeta: repoMeta,
                    gitExecutable: gitPath,
                    activeProcesses: activeProcesses,
                    recentlyActiveWindowSeconds: configuration.recentlyActiveWindowSeconds,
                    now: now
                )
            }

            let branchesToVerify = Set(localInspections.compactMap { inspection -> String? in
                guard inspection.record.pathExistenceState == .exists, !inspection.isDetachedHead else { return nil }
                return inspection.branchName
            })

            let remoteResults: [String: RemoteVerificationStatus]
            if let remote = repoMeta.remoteDescriptor {
                if configuration.enableRemoteVerification, let verifier = remoteVerifier {
                    anyRemoteVerified = true
                    remoteResults = await verifier.verifyRepository(
                        remote: remote,
                        branches: branchesToVerify,
                        defaultBaseBranch: repoMeta.defaultBranchName
                    )
                } else if !configuration.enableRemoteVerification {
                    remoteResults = Dictionary(uniqueKeysWithValues: branchesToVerify.map { ($0, .unavailable(.disabled)) })
                } else {
                    remoteResults = Dictionary(uniqueKeysWithValues: branchesToVerify.map { ($0, .unavailable(.unsupportedPlatform)) })
                }
            } else {
                remoteResults = [:]
            }

            let allWorktreePaths = Set(localInspections.map(\.record.worktreePath))

            var items: [GitWorktreeItem] = []
            items.reserveCapacity(localInspections.count)

            for local in localInspections {
                if Task.isCancelled { break }
                let verification: RemoteVerificationStatus
                if repoMeta.remoteDescriptor == nil {
                    verification = .notApplicable
                } else if local.record.pathExistenceState != .exists {
                    verification = .notApplicable
                } else if let branch = local.branchName, !local.isDetachedHead {
                    verification = remoteResults[branch] ?? .unavailable(.unsupportedPlatform)
                } else {
                    if !configuration.enableRemoteVerification {
                        verification = .unavailable(.disabled)
                    } else if let firstStatus = remoteResults.values.first,
                              case .unavailable = firstStatus {
                        verification = firstStatus
                    } else {
                        verification = .verified(nil)
                    }
                }

                let footprint: (allocated: Int64?, buildBytes: Int64?, topArtifacts: [String], isComplete: Bool, hasNestedGit: Bool)
                if includeSizes && local.record.pathExistenceState == .exists {
                    let excludedNested = allWorktreePaths.subtracting([local.record.worktreePath])
                    footprint = Self.measureWorktreeFootprint(
                        atPath: local.record.worktreePath,
                        excludingSubpaths: excludedNested,
                        throttleDiskIO: configuration.throttleDiskIO
                    )
                } else {
                    let isMissing = (local.record.pathExistenceState == .confirmedMissing)
                    footprint = (isMissing ? 0 : nil, isMissing ? 0 : nil, [], isMissing, local.record.containsNestedGitRepos)
                }

                var finalRecord = local.record
                if footprint.hasNestedGit {
                    finalRecord.containsNestedGitRepos = true
                }

                let evaluated = WorktreeRecommendationEngine.evaluate(
                    record: finalRecord,
                    repoMeta: repoMeta,
                    local: local,
                    remoteVerification: verification,
                    denylist: denylist,
                    idleThresholdDays: configuration.idleThresholdDays,
                    now: now,
                    allocatedBytes: footprint.allocated,
                    buildArtifactBytes: footprint.buildBytes,
                    topBuildArtifactNames: footprint.topArtifacts,
                    isFootprintComplete: footprint.isComplete
                )
                items.append(evaluated)
            }

            items.sort { lhs, rhs in
                if lhs.isDefaultSelected != rhs.isDefaultSelected {
                    return lhs.isDefaultSelected
                }
                let lhsSize = lhs.allocatedBytes ?? 0
                let rhsSize = rhs.allocatedBytes ?? 0
                if lhsSize != rhsSize {
                    return lhsSize > rhsSize
                }
                return lhs.path < rhs.path
            }

            groups.append(
                GitWorktreeRepoGroup(
                    repoName: repoMeta.repoName,
                    mainRepoPath: mainRepoPath,
                    defaultBranchName: repoMeta.defaultBranchName,
                    remoteDescriptor: repoMeta.remoteDescriptor,
                    worktrees: items
                )
            )
        }

        groups.sort { lhs, rhs in
            if lhs.recommendedCount != rhs.recommendedCount {
                return lhs.recommendedCount > rhs.recommendedCount
            }
            if lhs.totalIndependentBytes != rhs.totalIndependentBytes {
                return lhs.totalIndependentBytes > rhs.totalIndependentBytes
            }
            return lhs.repoName.localizedCaseInsensitiveCompare(rhs.repoName) == .orderedAscending
        }

        return GitWorktreeScanResult(
            groups: groups,
            scannedRoots: uniqueRoots,
            skippedDirectoryCount: discovery.skippedDirectories,
            wasDiscoveryTruncated: discovery.wasTruncated,
            scannedAt: now,
            gitExecutableAvailable: gitPath != nil,
            remoteVerificationPerformed: anyRemoteVerified
        )
    }

    /// 后台单独计量单个 Worktree 的独立磁盘占用（不计入主仓共享 `.git` 对象库，排除嵌套子 Worktree，并汇报截断与嵌套仓库标志）。
    public static func measureWorktreeFootprint(
        atPath path: String,
        excludingSubpaths: Set<String> = [],
        throttleDiskIO: Bool = false
    ) -> (allocated: Int64?, buildBytes: Int64?, topArtifacts: [String], isComplete: Bool, hasNestedGit: Bool) {
        let normalizedRoot = canonicalPath(path)
        let normalizedExclusions = Set(excludingSubpaths.map(canonicalPath))

        return DiskIOPolicyGuard.withThrottledDiskIO(enabled: throttleDiskIO) {
            (try? DatalessPolicyGuard.withMaterializationDisabled {
                var visitedInodes = Set<FileIdentity>()
                var totalBytes: Int64 = 0
                var buildBytesTotal: Int64 = 0
                var buildCategoryBytes: [String: Int64] = [:]
                var visitedEntries = 0
                var isComplete = true
                var hasNestedGit = false
                let maxEntries = 200_000
                let maxDepth = 24

                var stack: [(path: String, depth: Int, activeBuildArtifact: String?)] = [(normalizedRoot, 0, nil)]

                while let current = stack.popLast() {
                    if Task.isCancelled {
                        isComplete = false
                        break
                    }
                    if visitedEntries >= maxEntries {
                        isComplete = false
                        break
                    }
                    guard let entries = listDirectoryEntries(atPath: current.path) else {
                        isComplete = false
                        continue
                    }

                    for entry in entries {
                        if Task.isCancelled || visitedEntries >= maxEntries {
                            isComplete = false
                            break
                        }
                        visitedEntries += 1

                        let childPath = current.path == "/" ? "/\(entry.name)" : "\(current.path)/\(entry.name)"
                        if normalizedExclusions.contains(childPath) {
                            // 工作区目录内部包含另一个已注册的嵌套 Worktree：标记为含嵌套仓库
                            hasNestedGit = true
                            continue
                        }
                        if entry.isDataless { continue }

                        if entry.name == ".git" {
                            // 顶层 depth == 0 的 `.git` 为当前 worktree 指针文件；更深层出现 `.git` 代表包含嵌套仓库或子工作区
                            if current.depth > 0 {
                                hasNestedGit = true
                            }
                            continue
                        }

                        if entry.isDirectory {
                            if current.depth < maxDepth {
                                let artifactBucket: String?
                                if let existing = current.activeBuildArtifact {
                                    artifactBucket = existing
                                } else if rebuildableBuildArtifactNames.contains(entry.name) {
                                    artifactBucket = entry.name
                                } else {
                                    artifactBucket = nil
                                }
                                stack.append((childPath, current.depth + 1, artifactBucket))
                            } else {
                                isComplete = false
                            }
                        } else if entry.isRegularFile {
                            if let identity = entry.identity {
                                if !visitedInodes.insert(identity).inserted {
                                    continue
                                }
                            }
                            let bytes = max(0, entry.allocatedBytes)
                            totalBytes += bytes
                            if let bucket = current.activeBuildArtifact {
                                buildBytesTotal += bytes
                                buildCategoryBytes[bucket, default: 0] += bytes
                            }
                        }
                    }
                }

                let topArtifacts = buildCategoryBytes
                    .filter { $0.value > 0 }
                    .sorted { $0.value > $1.value }
                    .prefix(2)
                    .map(\.key)

                return (totalBytes, buildBytesTotal, Array(topArtifacts), isComplete, hasNestedGit)
            }) ?? (nil, nil, [], false, false)
        }
    }

    // MARK: - 内部发现模型

    struct DiscoveredWorktreeRecord: Sendable, Hashable {
        let adminName: String
        let adminDirPath: String
        let adminDirIdentity: FileIdentity?
        let mainGitDirPath: String
        let mainGitDirIdentity: FileIdentity?
        let mainRepoPath: String
        let worktreePath: String
        var authorizedRootPath: String?
        var isWithinAuthorizedRoots: Bool
        var dotGitPointerIdentity: FileIdentity?
        var isBidirectionalLinkVerified: Bool
        var containsNestedGitRepos: Bool
        let pathExistenceState: WorktreePathExistenceState
        let isLocked: Bool
        let lockReason: String?
    }

    struct RepoMetadata: Sendable {
        let repoName: String
        let mainRepoPath: String
        let mainGitDirPath: String
        let defaultBranchName: String?
        let defaultBranchRef: String?
        let remoteDescriptor: GitRemoteDescriptor?
        /// 分支名 → `(upstreamGone, aheadOfUpstream)`
        let branchUpstreamMap: [String: (gone: Bool, unpushed: Int)]
        /// `git worktree list --porcelain` 返回的真实已注册规范路径集合（为 `nil` 表示命令不可用/失败）
        let registeredWorktreePaths: Set<String>?
    }

    struct LocalWorktreeInspection: Sendable {
        let record: DiscoveredWorktreeRecord
        let branchName: String?
        let headSHA: String?
        let isDetachedHead: Bool
        let activeProcessName: String?
        let lastActivityAt: Date?
        let isRecentlyActive: Bool
        let workingTree: GitWorkingTreeStatus
        let commitStatus: GitCommitStatus
        let identity: FileIdentity?
    }

    private struct DiscoveryOutput {
        var recordsByRepo: [String: [DiscoveredWorktreeRecord]]
        var skippedDirectories: Int
        var wasTruncated: Bool
    }

    // MARK: - POSIX 快速发现（支持主仓 `.git/worktrees`、bare repo、AI Agent 目录并排除 Submodule）

    private static func discoverWorktreeRecords(
        roots: [String],
        maxDepth: Int,
        maxEntries: Int
    ) -> DiscoveryOutput {
        var recordsByKey: [String: DiscoveredWorktreeRecord] = [:]
        var visitedDirs = Set<FileIdentity>()
        var skippedDirectories = 0
        var scannedEntries = 0
        var wasTruncated = false

        var stack: [(path: String, depth: Int)] = roots.reversed().map { ($0, 0) }

        while let current = stack.popLast() {
            if Task.isCancelled {
                wasTruncated = true
                break
            }
            if scannedEntries >= maxEntries {
                wasTruncated = true
                break
            }

            var dirStat = stat()
            guard Darwin.lstat(current.path, &dirStat) == 0,
                  (dirStat.st_mode & S_IFMT) == S_IFDIR else {
                continue
            }
            let dirID = FileIdentity(volumeID: UInt64(UInt32(bitPattern: dirStat.st_dev)), fileID: UInt64(dirStat.st_ino))
            guard visitedDirs.insert(dirID).inserted else { continue }

            guard let entries = listDirectoryEntries(atPath: current.path) else {
                skippedDirectories += 1
                continue
            }

            let entryNames = Set(entries.map(\.name))

            if let gitEntry = entries.first(where: { $0.name == ".git" }) {
                let dotGitPath = "\(current.path)/.git"
                if gitEntry.isDirectory {
                    collectFromWorktreesAdminDir(
                        worktreesDir: "\(dotGitPath)/worktrees",
                        mainGitDirPath: dotGitPath,
                        mainRepoPath: current.path,
                        into: &recordsByKey
                    )
                } else if gitEntry.isRegularFile {
                    if let record = parseLinkedWorktreePointerFile(
                        dotGitFilePath: dotGitPath,
                        worktreePath: current.path
                    ) {
                        let key = "\(record.mainRepoPath)::\(record.adminName)"
                        recordsByKey[key] = record
                    }
                    continue
                }
            } else if entryNames.contains("HEAD"), entryNames.contains("objects"), entryNames.contains("worktrees") {
                collectFromWorktreesAdminDir(
                    worktreesDir: "\(current.path)/worktrees",
                    mainGitDirPath: current.path,
                    mainRepoPath: current.path,
                    into: &recordsByKey
                )
                continue
            }

            guard current.depth < maxDepth else {
                if entries.contains(where: { $0.isDirectory && $0.name != ".git" && !prunedTraversalNames.contains($0.name) }) {
                    wasTruncated = true
                }
                continue
            }

            for entry in entries {
                if Task.isCancelled || scannedEntries >= maxEntries {
                    wasTruncated = true
                    break
                }
                scannedEntries += 1
                guard entry.isDirectory, !entry.isDataless else { continue }
                if entry.name == ".git" || prunedTraversalNames.contains(entry.name) {
                    continue
                }
                let childPath = current.path == "/" ? "/\(entry.name)" : "\(current.path)/\(entry.name)"
                stack.append((childPath, current.depth + 1))
            }
        }

        var grouped: [String: [DiscoveredWorktreeRecord]] = [:]
        for record in recordsByKey.values {
            grouped[record.mainRepoPath, default: []].append(record)
        }
        return DiscoveryOutput(recordsByRepo: grouped, skippedDirectories: skippedDirectories, wasTruncated: wasTruncated)
    }

    private static func collectFromWorktreesAdminDir(
        worktreesDir: String,
        mainGitDirPath: String,
        mainRepoPath: String,
        into recordsByKey: inout [String: DiscoveredWorktreeRecord]
    ) {
        guard let adminEntries = listDirectoryEntries(atPath: worktreesDir) else { return }
        let canonMainGit = canonicalPath(mainGitDirPath)
        let canonMainRepo = canonicalPath(mainRepoPath)
        let mainGitID = readFileIdentity(atPath: canonMainGit)

        for admin in adminEntries where admin.isDirectory {
            let adminDirPath = canonicalPath("\(worktreesDir)/\(admin.name)")
            let gitdirFile = "\(adminDirPath)/gitdir"
            guard let rawGitdir = readSmallTextFile(atPath: gitdirFile) else { continue }

            let trimmed = rawGitdir.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }

            let dotGitFilePath: String
            if trimmed.hasPrefix("/") {
                dotGitFilePath = canonicalPath(trimmed)
            } else {
                dotGitFilePath = canonicalPath((adminDirPath as NSString).appendingPathComponent(trimmed))
            }

            let worktreePath: String
            if (dotGitFilePath as NSString).lastPathComponent == ".git" {
                worktreePath = canonicalPath((dotGitFilePath as NSString).deletingLastPathComponent)
            } else {
                worktreePath = canonicalPath(dotGitFilePath)
            }
            guard !worktreePath.isEmpty, worktreePath != canonMainRepo else { continue }

            let existence = evaluatePathExistence(atPath: worktreePath)
            let lockPath = "\(adminDirPath)/locked"
            let isLocked = FileManager.default.fileExists(atPath: lockPath)
            let lockReason = isLocked ? readSmallTextFile(atPath: lockPath)?.trimmingCharacters(in: .whitespacesAndNewlines) : nil

            let record = DiscoveredWorktreeRecord(
                adminName: admin.name,
                adminDirPath: adminDirPath,
                adminDirIdentity: readFileIdentity(atPath: adminDirPath),
                mainGitDirPath: canonMainGit,
                mainGitDirIdentity: mainGitID,
                mainRepoPath: canonMainRepo,
                worktreePath: worktreePath,
                authorizedRootPath: nil,
                isWithinAuthorizedRoots: false,
                dotGitPointerIdentity: nil,
                isBidirectionalLinkVerified: false,
                containsNestedGitRepos: false,
                pathExistenceState: existence,
                isLocked: isLocked,
                lockReason: lockReason?.isEmpty == true ? nil : lockReason
            )
            let key = "\(record.mainRepoPath)::\(record.adminName)"
            recordsByKey[key] = record
        }
    }

    /// 解析工作区根目录 `.git` 指针文件；仅当其指向 `.../worktrees/<name>` 且非 `.../modules/...` 时返回合法记录。
    static func parseLinkedWorktreePointerFile(
        dotGitFilePath: String,
        worktreePath: String
    ) -> DiscoveredWorktreeRecord? {
        guard let content = readSmallTextFile(atPath: dotGitFilePath) else { return nil }
        guard let firstLine = content.split(separator: "\n").first else { return nil }
        let trimmed = firstLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("gitdir:") else { return nil }

        let targetRaw = trimmed.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !targetRaw.isEmpty else { return nil }

        let resolvedAdminDir: String
        if targetRaw.hasPrefix("/") {
            resolvedAdminDir = canonicalPath(targetRaw)
        } else {
            resolvedAdminDir = canonicalPath((worktreePath as NSString).appendingPathComponent(targetRaw))
        }

        // 严格排除 Git Submodule（指向 .git/modules/...）
        let components = resolvedAdminDir.split(separator: "/").map(String.init)
        if components.contains("modules") {
            return nil
        }
        guard let worktreesIdx = components.lastIndex(of: "worktrees"),
              worktreesIdx + 1 < components.count else {
            return nil
        }
        let adminName = components[worktreesIdx + 1]

        let commondirFile = "\(resolvedAdminDir)/commondir"
        guard let rawCommon = readSmallTextFile(atPath: commondirFile)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawCommon.isEmpty else {
            return nil
        }
        let mainGitDirPath: String
        if rawCommon.hasPrefix("/") {
            mainGitDirPath = canonicalPath(rawCommon)
        } else {
            mainGitDirPath = canonicalPath((resolvedAdminDir as NSString).appendingPathComponent(rawCommon))
        }

        let mainRepoPath: String
        if (mainGitDirPath as NSString).lastPathComponent == ".git" {
            mainRepoPath = canonicalPath((mainGitDirPath as NSString).deletingLastPathComponent)
        } else {
            mainRepoPath = mainGitDirPath
        }
        let canonWorktree = canonicalPath(worktreePath)
        guard !mainRepoPath.isEmpty, canonWorktree != mainRepoPath else {
            return nil
        }

        let lockPath = "\(resolvedAdminDir)/locked"
        let isLocked = FileManager.default.fileExists(atPath: lockPath)
        let lockReason = isLocked ? readSmallTextFile(atPath: lockPath)?.trimmingCharacters(in: .whitespacesAndNewlines) : nil

        return DiscoveredWorktreeRecord(
            adminName: adminName,
            adminDirPath: resolvedAdminDir,
            adminDirIdentity: readFileIdentity(atPath: resolvedAdminDir),
            mainGitDirPath: mainGitDirPath,
            mainGitDirIdentity: readFileIdentity(atPath: mainGitDirPath),
            mainRepoPath: mainRepoPath,
            worktreePath: canonWorktree,
            authorizedRootPath: nil,
            isWithinAuthorizedRoots: false,
            dotGitPointerIdentity: readFileIdentity(atPath: dotGitFilePath),
            isBidirectionalLinkVerified: false,
            containsNestedGitRepos: false,
            pathExistenceState: evaluatePathExistence(atPath: canonWorktree),
            isLocked: isLocked,
            lockReason: lockReason?.isEmpty == true ? nil : lockReason
        )
    }

    // MARK: - 授权目录闭包、双向指针核验、离线卷识别与嵌套仓库检查

    /// 判断给定路径是否严格位于任意已启用授权扫描根目录之内。
    public static func matchingAuthorizedRoot(
        forPath path: String,
        authorizedRoots: [String]
    ) -> String? {
        let canon = canonicalPath(path)
        for root in authorizedRoots {
            let canonRoot = canonicalPath(root)
            guard !canonRoot.isEmpty, canonRoot != "/" else { continue }
            if canon == canonRoot || canon.hasPrefix(canonRoot + "/") {
                return canonRoot
            }
        }
        return nil
    }

    /// 精确区分目录存在、已确认真实缺失（卷已挂载且父目录可读）与不可确认（离线外置卷 / `EACCES` / 非目录）。
    public static func evaluatePathExistence(atPath rawPath: String) -> WorktreePathExistenceState {
        let path = (rawPath as NSString).standardizingPath
        var st = stat()
        if Darwin.lstat(path, &st) == 0 {
            if (st.st_mode & S_IFMT) == S_IFDIR {
                return .exists
            }
            return .unverifiable("目标路径并非普通目录")
        }

        let err = errno
        if err == EACCES || err == EPERM {
            return .unverifiable("无权限访问目标目录（errno \(err)）")
        }
        guard err == ENOENT else {
            return .unverifiable("无法读取目录状态（errno \(err)）")
        }

        // 外置卷检查：若位于 `/Volumes/<Name>/...`，确认该外置卷确实已挂载而非离线
        let components = path.split(separator: "/").map(String.init)
        if components.count >= 2 && components[0] == "Volumes" {
            let volumeMountPath = "/Volumes/\(components[1])"
            var volRootStat = stat()
            var volumesDirStat = stat()
            guard Darwin.lstat("/Volumes", &volumesDirStat) == 0,
                  Darwin.lstat(volumeMountPath, &volRootStat) == 0,
                  (volRootStat.st_mode & S_IFMT) == S_IFDIR,
                  volRootStat.st_dev != volumesDirStat.st_dev else {
                return .unverifiable("所在外置卷 \(volumeMountPath) 当前未挂载")
            }
        }

        // 向上查找最近存在的祖先目录（最多 6 级），确认父路径可读且非权限受阻
        var ancestor = (path as NSString).deletingLastPathComponent
        var steps = 0
        while !ancestor.isEmpty && ancestor != "/" && ancestor != "/Volumes" && steps < 6 {
            var parentStat = stat()
            if Darwin.lstat(ancestor, &parentStat) == 0 {
                guard (parentStat.st_mode & S_IFMT) == S_IFDIR else {
                    return .unverifiable("上层路径并非目录")
                }
                if Darwin.access(ancestor, R_OK | X_OK) == 0 {
                    return .confirmedMissing
                }
                return .unverifiable("上层目录缺少读取/遍历权限")
            }
            let pErr = errno
            if pErr == EACCES || pErr == EPERM {
                return .unverifiable("上层目录无访问权限（errno \(pErr)）")
            }
            if pErr != ENOENT {
                return .unverifiable("上层目录状态异常（errno \(pErr)）")
            }
            ancestor = (ancestor as NSString).deletingLastPathComponent
            steps += 1
        }
        return .unverifiable("无法确认缺失目录所属父目录状态")
    }

    /// 闭合核验 Worktree 的授权范围、双向 `.git` / `commondir` 归属、Git 注册表与浅层嵌套仓库。
    private static func finalizeRecordOwnership(
        _ raw: DiscoveredWorktreeRecord,
        authorizedRoots: [String],
        gitRegisteredPaths: Set<String>?
    ) -> DiscoveredWorktreeRecord {
        var record = raw

        // 1. 授权目录范围判定：工作区路径必须落在用户已启用的授权根之内
        if let matchedRoot = matchingAuthorizedRoot(forPath: record.worktreePath, authorizedRoots: authorizedRoots) {
            record.authorizedRootPath = matchedRoot
            record.isWithinAuthorizedRoots = true
        } else {
            record.authorizedRootPath = nil
            record.isWithinAuthorizedRoots = false
        }

        // 2. 双向注册核验
        let commondirValid = verifyAdminCommondir(adminDirPath: record.adminDirPath, expectedMainGitDir: record.mainGitDirPath)
        let adminIsDirectChildOfMain = canonicalPath((record.adminDirPath as NSString).deletingLastPathComponent)
            == canonicalPath("\(record.mainGitDirPath)/worktrees")
        let gitListConfirms = gitRegisteredPaths?.contains(record.worktreePath) ?? false

        if record.pathExistenceState == .exists {
            let dotGitPath = "\(record.worktreePath)/.git"
            let dotGitID = readFileIdentity(atPath: dotGitPath)
            record.dotGitPointerIdentity = dotGitID
            let reversePointsToAdmin = verifyWorktreeReversePointer(
                dotGitFilePath: dotGitPath,
                worktreePath: record.worktreePath,
                expectedAdminDir: record.adminDirPath
            )
            record.isBidirectionalLinkVerified = commondirValid
                && adminIsDirectChildOfMain
                && reversePointsToAdmin
                && gitListConfirms
                && (dotGitID != nil)
                && (record.adminDirIdentity != nil)
                && (record.mainGitDirIdentity != nil)

            // 浅层快速检查嵌套仓库（最多 4 层，避免 `includeSizes: false` 阶段漏报嵌套仓库）
            record.containsNestedGitRepos = hasShallowNestedGitRepository(atPath: record.worktreePath, maxDepth: 4)
        } else {
            record.isBidirectionalLinkVerified = commondirValid
                && adminIsDirectChildOfMain
                && gitListConfirms
                && (record.adminDirIdentity != nil)
                && (record.mainGitDirIdentity != nil)
        }

        return record
    }

    /// 供扫描器与清理器共同复用的双向指针校验：验证 `<wt>/.git`（无符号链接跟随）指回确切 `adminDirPath`。
    public static func verifyWorktreeReversePointer(
        dotGitFilePath: String,
        worktreePath: String,
        expectedAdminDir: String
    ) -> Bool {
        var st = stat()
        guard Darwin.lstat(dotGitFilePath, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG else {
            return false
        }
        guard let content = readSmallTextFile(atPath: dotGitFilePath),
              let firstLine = content.split(separator: "\n").first else {
            return false
        }
        let trimmed = firstLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("gitdir:") else { return false }
        let targetRaw = trimmed.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !targetRaw.isEmpty else { return false }
        let resolved: String
        if targetRaw.hasPrefix("/") {
            resolved = canonicalPath(targetRaw)
        } else {
            resolved = canonicalPath((worktreePath as NSString).appendingPathComponent(targetRaw))
        }
        return resolved == canonicalPath(expectedAdminDir)
    }

    /// 供扫描器与清理器共同复用的 `commondir` 核验：验证管理目录指回确切主仓 `.git`。
    public static func verifyAdminCommondir(
        adminDirPath: String,
        expectedMainGitDir: String
    ) -> Bool {
        guard let rawCommon = readSmallTextFile(atPath: "\(adminDirPath)/commondir")?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !rawCommon.isEmpty else {
            return false
        }
        let resolved: String
        if rawCommon.hasPrefix("/") {
            resolved = canonicalPath(rawCommon)
        } else {
            resolved = canonicalPath((adminDirPath as NSString).appendingPathComponent(rawCommon))
        }
        return resolved == canonicalPath(expectedMainGitDir)
    }

    /// 快速检测工作区内部是否包含嵌套 `.git`（子仓库或嵌套 Worktree），防止整树移动误带其他仓库。
    public static func hasShallowNestedGitRepository(atPath rootPath: String, maxDepth: Int = 4) -> Bool {
        var stack: [(path: String, depth: Int)] = [(canonicalPath(rootPath), 0)]
        var visited = 0
        while let current = stack.popLast() {
            guard visited < 10_000 else { return false }
            guard let entries = listDirectoryEntries(atPath: current.path) else { continue }
            for entry in entries {
                visited += 1
                if entry.name == ".git" {
                    if current.depth > 0 { return true }
                    continue
                }
                guard entry.isDirectory, !entry.isDataless, current.depth < maxDepth else { continue }
                if prunedTraversalNames.contains(entry.name) { continue }
                stack.append(("\(current.path)/\(entry.name)", current.depth + 1))
            }
        }
        return false
    }

    // MARK: - 仓库与单条 Worktree 的只读 Git 探测

    private func inspectRepositoryMetadata(
        mainRepoPath: String,
        gitDirPath: String,
        gitExecutable: String?,
        hostMappings: [GitHostPlatformMapping]
    ) -> RepoMetadata {
        let rawName = (mainRepoPath as NSString).lastPathComponent
        let repoName = rawName.hasSuffix(".git") ? String(rawName.dropLast(4)) : rawName

        guard let git = gitExecutable else {
            return RepoMetadata(
                repoName: repoName,
                mainRepoPath: mainRepoPath,
                mainGitDirPath: gitDirPath,
                defaultBranchName: nil,
                defaultBranchRef: nil,
                remoteDescriptor: nil,
                branchUpstreamMap: [:],
                registeredWorktreePaths: nil
            )
        }

        let remote = detectRemoteDescriptor(
            mainRepoPath: mainRepoPath,
            gitExecutable: git,
            hostMappings: hostMappings
        )
        let (defaultName, defaultRef) = detectDefaultBranch(
            mainRepoPath: mainRepoPath,
            gitExecutable: git
        )
        let upstreamMap = collectBranchUpstreamStatus(
            mainRepoPath: mainRepoPath,
            gitExecutable: git
        )
        let registeredPaths = Self.listGitRegisteredWorktreePaths(
            mainRepoPath: mainRepoPath,
            gitExecutable: git
        )

        return RepoMetadata(
            repoName: repoName,
            mainRepoPath: mainRepoPath,
            mainGitDirPath: gitDirPath,
            defaultBranchName: defaultName,
            defaultBranchRef: defaultRef,
            remoteDescriptor: remote,
            branchUpstreamMap: upstreamMap,
            registeredWorktreePaths: registeredPaths
        )
    }

    /// 解析 `git worktree list --porcelain`，获取主仓库真实已注册的所有规范工作区路径集合。
    public static func listGitRegisteredWorktreePaths(
        mainRepoPath: String,
        gitExecutable: String
    ) -> Set<String>? {
        guard let res = try? BoundedSubprocessRunner.run(
            executable: gitExecutable,
            arguments: ["-C", mainRepoPath, "--no-optional-locks", "worktree", "list", "--porcelain"],
            environmentOverrides: BoundedSubprocessRunner.nonInteractiveGitEnvironment,
            timeoutSeconds: 6
        ), res.exitCode == 0, !res.timedOut else {
            return nil
        }

        var paths = Set<String>()
        for line in res.stdout.split(separator: "\n") {
            if line.hasPrefix("worktree ") {
                let raw = String(line.dropFirst("worktree ".count)).trimmingCharacters(in: .whitespacesAndNewlines)
                if !raw.isEmpty {
                    paths.insert(canonicalPath(raw))
                }
            }
        }
        return paths
    }

    private func inspectWorktreeLocally(
        record: DiscoveredWorktreeRecord,
        repoMeta: RepoMetadata,
        gitExecutable: String?,
        activeProcesses: ActiveProcessDirectorySnapshot,
        recentlyActiveWindowSeconds: TimeInterval,
        now: Date
    ) -> LocalWorktreeInspection {
        let headContent = Self.readSmallTextFile(atPath: "\(record.adminDirPath)/HEAD")?
            .trimmingCharacters(in: .whitespacesAndNewlines)

        var branchName: String?
        var headSHA: String?
        var isDetachedHead = false

        if let headContent {
            if headContent.hasPrefix("ref: refs/heads/") {
                branchName = String(headContent.dropFirst("ref: refs/heads/".count))
            } else if headContent.hasPrefix("ref: ") {
                branchName = String(headContent.dropFirst("ref: ".count))
                isDetachedHead = true
            } else if headContent.count >= 7 {
                headSHA = headContent
                isDetachedHead = true
            }
        }

        // 目录缺失或不可确认时，依然必须校验管理目录中 HEAD 的提交合入情况（保护独有 detached 提交！）
        if record.pathExistenceState != .exists {
            if let git = gitExecutable {
                if headSHA == nil, let branch = branchName, !isDetachedHead {
                    if let shaRes = try? BoundedSubprocessRunner.run(
                        executable: git,
                        arguments: ["-C", record.mainRepoPath, "--no-optional-locks", "rev-parse", "--verify", "refs/heads/\(branch)"],
                        environmentOverrides: BoundedSubprocessRunner.nonInteractiveGitEnvironment,
                        timeoutSeconds: 5
                    ), shaRes.exitCode == 0, !shaRes.stdout.isEmpty {
                        headSHA = shaRes.stdout
                    }
                }
            }

            let commitStatus = inspectCommitStatusAgainstBase(
                headSHA: headSHA,
                branchName: branchName,
                repoMeta: repoMeta,
                gitExecutable: gitExecutable
            )
            let adminMtime = Self.fileModificationDate(atPath: "\(record.adminDirPath)/HEAD")
                ?? Self.fileModificationDate(atPath: record.adminDirPath)
            return LocalWorktreeInspection(
                record: record,
                branchName: branchName,
                headSHA: headSHA,
                isDetachedHead: isDetachedHead,
                activeProcessName: nil,
                lastActivityAt: adminMtime,
                isRecentlyActive: false,
                workingTree: GitWorkingTreeStatus(),
                commitStatus: commitStatus,
                identity: nil
            )
        }

        let identity = Self.readFileIdentity(atPath: record.worktreePath)
        let activeProcessName = activeProcesses.activeProcess(inWorktreePath: record.worktreePath)

        var workingTree = GitWorkingTreeStatus(statusCheckFailed: gitExecutable == nil)
        var commitDate: Date?

        if let git = gitExecutable {
            if let shaResult = try? BoundedSubprocessRunner.run(
                executable: git,
                arguments: ["-C", record.worktreePath, "--no-optional-locks", "rev-parse", "HEAD"],
                environmentOverrides: BoundedSubprocessRunner.nonInteractiveGitEnvironment,
                timeoutSeconds: 6
            ), shaResult.exitCode == 0, !shaResult.stdout.isEmpty {
                headSHA = shaResult.stdout
            }

            // 带 `--ignored=matching`，同时识别被忽略的非缓存本地文件（如 `.env`、验收包）与可重建构建缓存
            if let statusResult = try? BoundedSubprocessRunner.run(
                executable: git,
                arguments: [
                    "-C", record.worktreePath, "--no-optional-locks",
                    "status", "--porcelain=v1", "--untracked-files=normal", "--ignored=matching"
                ],
                environmentOverrides: BoundedSubprocessRunner.nonInteractiveGitEnvironment,
                timeoutSeconds: 10,
                maxOutputBytes: 256 * 1024
            ), statusResult.exitCode == 0, !statusResult.timedOut {
                workingTree = Self.parsePorcelainStatus(statusResult.stdout)
            } else {
                workingTree = GitWorkingTreeStatus(statusCheckFailed: true)
            }

            if let logResult = try? BoundedSubprocessRunner.run(
                executable: git,
                arguments: ["-C", record.worktreePath, "--no-optional-locks", "log", "-1", "--format=%ct"],
                environmentOverrides: BoundedSubprocessRunner.nonInteractiveGitEnvironment,
                timeoutSeconds: 6
            ), logResult.exitCode == 0, let ts = TimeInterval(logResult.stdout) {
                commitDate = Date(timeIntervalSince1970: ts)
            }
        }

        let commitStatus = inspectCommitStatusAgainstBase(
            headSHA: headSHA,
            branchName: branchName,
            repoMeta: repoMeta,
            gitExecutable: gitExecutable
        )

        let mtimeCandidates = [
            Self.fileModificationDate(atPath: "\(record.adminDirPath)/index"),
            Self.fileModificationDate(atPath: "\(record.adminDirPath)/HEAD"),
            Self.fileModificationDate(atPath: record.worktreePath),
            commitDate
        ].compactMap { $0 }
        let lastActivityAt = mtimeCandidates.max()

        let isRecentlyActive: Bool
        if let lastActivityAt, recentlyActiveWindowSeconds > 0 {
            isRecentlyActive = now.timeIntervalSince(lastActivityAt) < recentlyActiveWindowSeconds
        } else {
            isRecentlyActive = false
        }

        return LocalWorktreeInspection(
            record: record,
            branchName: branchName,
            headSHA: headSHA,
            isDetachedHead: isDetachedHead,
            activeProcessName: activeProcessName,
            lastActivityAt: lastActivityAt,
            isRecentlyActive: isRecentlyActive,
            workingTree: workingTree,
            commitStatus: commitStatus,
            identity: identity
        )
    }

    private func inspectCommitStatusAgainstBase(
        headSHA: String?,
        branchName: String?,
        repoMeta: RepoMetadata,
        gitExecutable: String?
    ) -> GitCommitStatus {
        let upstreamInfo = branchName.flatMap { repoMeta.branchUpstreamMap[$0] }

        guard let git = gitExecutable,
              let sha = headSHA, !sha.isEmpty,
              let baseRef = repoMeta.defaultBranchRef else {
            return GitCommitStatus(
                uniqueAheadCount: nil,
                unpushedCount: upstreamInfo?.unpushed,
                isAncestorOfBase: false,
                commitStatusVerified: false,
                upstreamGone: upstreamInfo?.gone ?? false,
                baseBranchName: repoMeta.defaultBranchName,
                baseBranchRef: repoMeta.defaultBranchRef
            )
        }

        guard let ancResult = try? BoundedSubprocessRunner.run(
            executable: git,
            arguments: ["-C", repoMeta.mainRepoPath, "--no-optional-locks", "merge-base", "--is-ancestor", sha, baseRef],
            environmentOverrides: BoundedSubprocessRunner.nonInteractiveGitEnvironment,
            timeoutSeconds: 6
        ), !ancResult.timedOut, (ancResult.exitCode == 0 || ancResult.exitCode == 1) else {
            return GitCommitStatus(
                uniqueAheadCount: nil,
                unpushedCount: upstreamInfo?.unpushed,
                isAncestorOfBase: false,
                commitStatusVerified: false,
                upstreamGone: upstreamInfo?.gone ?? false,
                baseBranchName: repoMeta.defaultBranchName,
                baseBranchRef: baseRef
            )
        }

        let isAncestor = (ancResult.exitCode == 0)
        var uniqueAhead: Int?
        var verified = true

        if isAncestor {
            uniqueAhead = 0
        } else {
            if let countResult = try? BoundedSubprocessRunner.run(
                executable: git,
                arguments: ["-C", repoMeta.mainRepoPath, "--no-optional-locks", "rev-list", "--count", "\(baseRef)..\(sha)"],
                environmentOverrides: BoundedSubprocessRunner.nonInteractiveGitEnvironment,
                timeoutSeconds: 6
            ), countResult.exitCode == 0, !countResult.timedOut, let count = Int(countResult.stdout) {
                uniqueAhead = max(0, count)
            } else {
                uniqueAhead = nil
                verified = false
            }
        }

        let unpushedCount: Int?
        if let upstreamInfo {
            unpushedCount = upstreamInfo.unpushed
        } else if repoMeta.remoteDescriptor != nil {
            if let unpushedResult = try? BoundedSubprocessRunner.run(
                executable: git,
                arguments: ["-C", repoMeta.mainRepoPath, "--no-optional-locks", "rev-list", "--count", sha, "--not", "--remotes"],
                environmentOverrides: BoundedSubprocessRunner.nonInteractiveGitEnvironment,
                timeoutSeconds: 6
            ), unpushedResult.exitCode == 0, !unpushedResult.timedOut, let count = Int(unpushedResult.stdout) {
                unpushedCount = max(0, count)
            } else {
                unpushedCount = nil
            }
        } else {
            unpushedCount = 0
        }

        return GitCommitStatus(
            uniqueAheadCount: uniqueAhead,
            unpushedCount: unpushedCount,
            isAncestorOfBase: isAncestor,
            commitStatusVerified: verified,
            upstreamGone: upstreamInfo?.gone ?? false,
            baseBranchName: repoMeta.defaultBranchName,
            baseBranchRef: baseRef
        )
    }

    // MARK: - 远端 URL 解析与主机平台识别

    private func detectRemoteDescriptor(
        mainRepoPath: String,
        gitExecutable: String,
        hostMappings: [GitHostPlatformMapping]
    ) -> GitRemoteDescriptor? {
        for remoteName in ["origin", "upstream"] {
            if let res = try? BoundedSubprocessRunner.run(
                executable: gitExecutable,
                arguments: ["-C", mainRepoPath, "--no-optional-locks", "remote", "get-url", remoteName],
                environmentOverrides: BoundedSubprocessRunner.nonInteractiveGitEnvironment,
                timeoutSeconds: 4
            ), res.exitCode == 0, !res.stdout.isEmpty {
                if let parsed = Self.parseRemoteURL(res.stdout, remoteName: remoteName, hostMappings: hostMappings) {
                    return parsed
                }
            }
        }
        return nil
    }

    /// 解析 SSH / HTTPS / `ssh://` 远端 URL，支持 GitHub `owner/repo` 及 GitLab 多级子组 `group/sub/.../repo`。
    public static func parseRemoteURL(
        _ rawURL: String,
        remoteName: String = "origin",
        hostMappings: [GitHostPlatformMapping] = []
    ) -> GitRemoteDescriptor? {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        var host = ""
        var rawPath = ""

        if trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://") || trimmed.hasPrefix("ssh://") || trimmed.hasPrefix("git://") {
            guard let components = URLComponents(string: trimmed),
                  let parsedHost = components.host, !parsedHost.isEmpty else {
                return nil
            }
            host = parsedHost.lowercased()
            rawPath = components.path
        } else if let colonIndex = trimmed.firstIndex(of: ":"), !trimmed.hasPrefix("/") {
            let left = String(trimmed[..<colonIndex])
            rawPath = String(trimmed[trimmed.index(after: colonIndex)...])
            if let atIndex = left.lastIndex(of: "@") {
                host = String(left[left.index(after: atIndex)...]).lowercased()
            } else {
                host = left.lowercased()
            }
        } else {
            return nil
        }

        var projectPath = rawPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if projectPath.hasSuffix(".git") {
            projectPath = String(projectPath.dropLast(4))
        }
        guard !host.isEmpty, projectPath.contains("/") else { return nil }

        let kind = classifyHost(host, mappings: hostMappings)
        return GitRemoteDescriptor(
            kind: kind,
            host: host,
            projectPath: projectPath,
            remoteName: remoteName,
            rawURL: trimmed
        )
    }

    public static func classifyHost(
        _ host: String,
        mappings: [GitHostPlatformMapping]
    ) -> GitHostingKind {
        let lowered = host.lowercased()
        if let mapped = mappings.first(where: { $0.host.lowercased() == lowered }) {
            return mapped.kind
        }
        if lowered == "github.com" || lowered.hasSuffix(".github.com") {
            return .github
        }
        if lowered == "gitlab.com" || lowered.hasSuffix(".gitlab.com") || lowered.contains("gitlab") {
            return .gitlab
        }
        return .unknown
    }

    public static func mergedHostMappings(
        userMappings: [GitHostPlatformMapping],
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path
    ) -> [GitHostPlatformMapping] {
        var result: [String: GitHostPlatformMapping] = [:]

        let ghHostsPath = (homeDirectory as NSString).appendingPathComponent(".config/gh/hosts.yml")
        for host in parseTopLevelYAMLHosts(atPath: ghHostsPath) {
            result[host] = GitHostPlatformMapping(host: host, kind: .github)
        }

        let glabConfigPath = (homeDirectory as NSString).appendingPathComponent(".config/glab-cli/config.yml")
        for host in parseGlabHosts(atPath: glabConfigPath) {
            result[host] = GitHostPlatformMapping(host: host, kind: .gitlab)
        }

        for mapping in userMappings where !mapping.host.isEmpty {
            result[mapping.host.lowercased()] = mapping
        }

        return Array(result.values)
    }

    private static func parseTopLevelYAMLHosts(atPath path: String) -> [String] {
        guard let content = readSmallTextFile(atPath: path) else { return [] }
        var hosts: [String] = []
        for rawLine in content.split(separator: "\n") {
            guard !rawLine.hasPrefix(" "), !rawLine.hasPrefix("\t"), !rawLine.hasPrefix("#") else {
                continue
            }
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard line.hasSuffix(":") else { continue }
            let candidate = String(line.dropLast()).trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))
            if candidate.contains(".") && !candidate.contains(" ") {
                hosts.append(candidate.lowercased())
            }
        }
        return hosts
    }

    private static func parseGlabHosts(atPath path: String) -> [String] {
        guard let content = readSmallTextFile(atPath: path) else { return [] }
        var hosts: [String] = []
        var insideHostsSection = false
        for rawLine in content.split(separator: "\n") {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
            if !rawLine.hasPrefix(" ") && !rawLine.hasPrefix("\t") {
                insideHostsSection = (trimmed == "hosts:")
                continue
            }
            guard insideHostsSection else { continue }
            let leadingSpaces = rawLine.prefix { $0 == " " }.count
            if leadingSpaces == 2 && trimmed.hasSuffix(":") {
                let candidate = String(trimmed.dropLast()).trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))
                if candidate.contains(".") && !candidate.contains(" ") {
                    hosts.append(candidate.lowercased())
                }
            }
        }
        return hosts
    }

    private func detectDefaultBranch(
        mainRepoPath: String,
        gitExecutable: String
    ) -> (name: String?, ref: String?) {
        if let res = try? BoundedSubprocessRunner.run(
            executable: gitExecutable,
            arguments: ["-C", mainRepoPath, "--no-optional-locks", "symbolic-ref", "--quiet", "refs/remotes/origin/HEAD"],
            environmentOverrides: BoundedSubprocessRunner.nonInteractiveGitEnvironment,
            timeoutSeconds: 4
        ), res.exitCode == 0, res.stdout.hasPrefix("refs/remotes/origin/") {
            let short = String(res.stdout.dropFirst("refs/remotes/origin/".count))
            return (short, "refs/remotes/origin/\(short)")
        }

        let candidates: [(name: String, ref: String)] = [
            ("main", "refs/remotes/origin/main"),
            ("master", "refs/remotes/origin/master"),
            ("main", "refs/heads/main"),
            ("master", "refs/heads/master"),
            ("trunk", "refs/heads/trunk"),
            ("develop", "refs/heads/develop")
        ]
        for candidate in candidates {
            if let res = try? BoundedSubprocessRunner.run(
                executable: gitExecutable,
                arguments: ["-C", mainRepoPath, "--no-optional-locks", "show-ref", "--verify", "--quiet", candidate.ref],
                environmentOverrides: BoundedSubprocessRunner.nonInteractiveGitEnvironment,
                timeoutSeconds: 4
            ), res.exitCode == 0 {
                return (candidate.name, candidate.ref)
            }
        }

        if let res = try? BoundedSubprocessRunner.run(
            executable: gitExecutable,
            arguments: ["-C", mainRepoPath, "--no-optional-locks", "symbolic-ref", "--short", "--quiet", "HEAD"],
            environmentOverrides: BoundedSubprocessRunner.nonInteractiveGitEnvironment,
            timeoutSeconds: 4
        ), res.exitCode == 0, !res.stdout.isEmpty {
            return (res.stdout, "refs/heads/\(res.stdout)")
        }
        return (nil, nil)
    }

    private func collectBranchUpstreamStatus(
        mainRepoPath: String,
        gitExecutable: String
    ) -> [String: (gone: Bool, unpushed: Int)] {
        guard let res = try? BoundedSubprocessRunner.run(
            executable: gitExecutable,
            arguments: [
                "-C", mainRepoPath, "--no-optional-locks",
                "for-each-ref",
                "--format=%(refname:short)\t%(upstream:track)",
                "refs/heads"
            ],
            environmentOverrides: BoundedSubprocessRunner.nonInteractiveGitEnvironment,
            timeoutSeconds: 5
        ), res.exitCode == 0, !res.stdout.isEmpty else {
            return [:]
        }

        var map: [String: (gone: Bool, unpushed: Int)] = [:]
        for line in res.stdout.split(separator: "\n") {
            let parts = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard let branch = parts.first.map(String.init), !branch.isEmpty else { continue }
            let track = parts.count > 1 ? String(parts[1]) : ""
            let isGone = track.contains("gone")
            var ahead = 0
            if let aheadRange = track.range(of: "ahead ") {
                let digits = track[aheadRange.upperBound...].prefix { $0.isNumber }
                ahead = Int(digits) ?? 0
            }
            map[branch] = (isGone, ahead)
        }
        return map
    }

    /// 解析 `git status --porcelain=v1 --ignored=matching`，同时区分脏文件、可重建构建缓存与非缓存本地忽略文件。
    public static func parsePorcelainStatus(_ output: String) -> GitWorkingTreeStatus {
        guard !output.isEmpty else { return GitWorkingTreeStatus() }
        var staged = 0
        var modified = 0
        var untracked = 0
        var ignoredNonCacheCount = 0
        var ignoredSamples: [String] = []
        var rebuildableCaches: [String] = []
        var seenCaches = Set<String>()

        for line in output.split(separator: "\n") {
            guard line.count >= 3 else { continue }
            let chars = Array(line.prefix(2))
            if chars[0] == "!" && chars[1] == "!" {
                let rawRel = String(line.dropFirst(3))
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
                let trimmedRel = rawRel.hasSuffix("/") ? String(rawRel.dropLast()) : rawRel
                guard !trimmedRel.isEmpty else { continue }

                let segments = trimmedRel.split(separator: "/").map(String.init)
                if let first = segments.first, rebuildableBuildArtifactNames.contains(first) {
                    if seenCaches.insert(first).inserted {
                        rebuildableCaches.append(first)
                    }
                } else if segments.count >= 2, let last = segments.last, rebuildableBuildArtifactNames.contains(last) {
                    if seenCaches.insert(trimmedRel).inserted {
                        rebuildableCaches.append(trimmedRel)
                    }
                } else {
                    ignoredNonCacheCount += 1
                    if ignoredSamples.count < 3 {
                        ignoredSamples.append(trimmedRel)
                    }
                }
                continue
            }
            if chars[0] == "?" && chars[1] == "?" {
                untracked += 1
                continue
            }
            if chars[0] != " " && chars[0] != "!" {
                staged += 1
            }
            if chars[1] != " " && chars[1] != "!" {
                modified += 1
            }
        }
        return GitWorkingTreeStatus(
            stagedCount: staged,
            modifiedCount: modified,
            untrackedCount: untracked,
            ignoredNonCacheCount: ignoredNonCacheCount,
            ignoredNonCacheSamples: ignoredSamples,
            rebuildableCacheRelativePaths: rebuildableCaches,
            statusCheckFailed: false
        )
    }

    // MARK: - 底层 POSIX 目录列举与文件辅助

    private struct DirectoryEntry {
        let name: String
        let isDirectory: Bool
        let isRegularFile: Bool
        let isDataless: Bool
        let allocatedBytes: Int64
        let identity: FileIdentity?
    }

    private static func listDirectoryEntries(atPath path: String) -> [DirectoryEntry]? {
        let fd = Darwin.open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { _ = Darwin.close(fd) }

        var attrList = attrlist()
        attrList.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        attrList.commonattr = attrgroup_t(ATTR_CMN_RETURNED_ATTRS)
            | attrgroup_t(ATTR_CMN_NAME)
            | attrgroup_t(ATTR_CMN_DEVID)
            | attrgroup_t(ATTR_CMN_OBJTYPE)
            | attrgroup_t(ATTR_CMN_FLAGS)
            | attrgroup_t(ATTR_CMN_FILEID)
        attrList.fileattr = attrgroup_t(ATTR_FILE_ALLOCSIZE)

        let bufferSize = 64 * 1024
        let rawBuffer = UnsafeMutableRawPointer.allocate(byteCount: bufferSize, alignment: 8)
        defer { rawBuffer.deallocate() }

        var entries: [DirectoryEntry] = []

        while true {
            let count = getattrlistbulk(fd, &attrList, rawBuffer, bufferSize, 0)
            if count < 0 {
                return entries.isEmpty ? nil : entries
            }
            if count == 0 { break }

            var offset = 0
            for _ in 0..<count {
                let entryStart = rawBuffer.advanced(by: offset)
                let length = Int(entryStart.loadUnaligned(as: UInt32.self))
                guard length > 0, offset + length <= bufferSize else { break }
                offset += length

                var cursor = entryStart.advanced(by: MemoryLayout<UInt32>.size)
                let returned = cursor.loadUnaligned(as: attribute_set_t.self)
                cursor = cursor.advanced(by: MemoryLayout<attribute_set_t>.size)

                var name = ""
                if (returned.commonattr & attrgroup_t(ATTR_CMN_NAME)) != 0 {
                    let nameRef = cursor.loadUnaligned(as: attrreference_t.self)
                    let namePtr = cursor.advanced(by: Int(nameRef.attr_dataoffset))
                    name = String(cString: namePtr.assumingMemoryBound(to: CChar.self))
                    cursor = cursor.advanced(by: MemoryLayout<attrreference_t>.size)
                }

                // Darwin getattrlistbulk 返回顺序严格固定：DEVID 先于 OBJTYPE
                var devID: dev_t = 0
                if (returned.commonattr & attrgroup_t(ATTR_CMN_DEVID)) != 0 {
                    devID = cursor.loadUnaligned(as: dev_t.self)
                    cursor = cursor.advanced(by: MemoryLayout<dev_t>.size)
                }

                var objType: fsobj_type_t = 0
                if (returned.commonattr & attrgroup_t(ATTR_CMN_OBJTYPE)) != 0 {
                    objType = cursor.loadUnaligned(as: fsobj_type_t.self)
                    cursor = cursor.advanced(by: MemoryLayout<fsobj_type_t>.size)
                }

                var flags: UInt32 = 0
                if (returned.commonattr & attrgroup_t(ATTR_CMN_FLAGS)) != 0 {
                    flags = cursor.loadUnaligned(as: UInt32.self)
                    cursor = cursor.advanced(by: MemoryLayout<UInt32>.size)
                }

                var fileID: UInt64 = 0
                if (returned.commonattr & attrgroup_t(ATTR_CMN_FILEID)) != 0 {
                    fileID = cursor.loadUnaligned(as: UInt64.self)
                    cursor = cursor.advanced(by: MemoryLayout<UInt64>.size)
                }

                var allocSize: Int64 = 0
                if (returned.fileattr & attrgroup_t(ATTR_FILE_ALLOCSIZE)) != 0 {
                    allocSize = Int64(cursor.loadUnaligned(as: off_t.self))
                }

                guard !name.isEmpty, name != ".", name != ".." else { continue }
                let isDir = (objType == UInt32(VDIR.rawValue))
                let isReg = (objType == UInt32(VREG.rawValue))
                let isDataless = (flags & UInt32(SF_DATALESS)) != 0
                let identity = fileID > 0 ? FileIdentity(volumeID: UInt64(UInt32(bitPattern: devID)), fileID: fileID) : nil

                entries.append(
                    DirectoryEntry(
                        name: name,
                        isDirectory: isDir,
                        isRegularFile: isReg,
                        isDataless: isDataless,
                        allocatedBytes: allocSize,
                        identity: identity
                    )
                )
            }
        }
        return entries
    }

    private static func readSmallTextFile(atPath path: String, maxBytes: Int = 16 * 1024) -> String? {
        var st = stat()
        guard Darwin.lstat(path, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_size >= 0,
              st.st_size <= maxBytes else {
            return nil
        }
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path), options: [.mappedIfSafe]) else {
            return nil
        }
        return String(decoding: data, as: UTF8.self)
    }

    private static func fileModificationDate(atPath path: String) -> Date? {
        var st = stat()
        guard Darwin.lstat(path, &st) == 0 else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec))
    }

    public static func readFileIdentity(atPath path: String) -> FileIdentity? {
        var st = stat()
        guard Darwin.lstat(path, &st) == 0 else { return nil }
        return FileIdentity(
            volumeID: UInt64(UInt32(bitPattern: st.st_dev)),
            fileID: UInt64(st.st_ino)
        )
    }

    public static func canonicalPath(_ rawPath: String) -> String {
        let standardized = (rawPath as NSString).standardizingPath
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        if Darwin.realpath(standardized, &buffer) != nil {
            return buffer.withUnsafeBufferPointer { ptr in
                guard let base = ptr.baseAddress else { return standardized }
                return String(cString: base)
            }
        }
        return standardized
    }

    private static func deduplicateOrdered(_ items: [String]) -> [String] {
        var seen = Set<String>()
        var output: [String] = []
        for item in items where seen.insert(item).inserted {
            output.append(item)
        }
        return output
    }
}
