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
        enableRemoteVerification: Bool = true,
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
    /// 规范化目录路径 → 进程名集合。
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

/// Git Worktree 发现与只读状态扫描引擎。
/// - 严格区分 linked worktree 与 Git submodule；
/// - 绝不把主仓库共享 `.git/objects` 计入任何关联 Worktree 独立占用体积；
/// - 使用 `--no-optional-locks` 与真实 `git` 探测，零锁冲突、零 CLT 安装弹窗。
public struct GitWorktreeScanner: Sendable {
    /// 远端 PR/MR 批量核验协议（由 `RemoteChangeRequestVerifier` 提供生产实现，单测可注入离线替身）。
    public protocol RemoteVerifying: Sendable {
        func verifyRepository(
            remote: GitRemoteDescriptor,
            branches: Set<String>
        ) async -> [String: RemoteVerificationStatus]
    }

    private static let prunedTraversalNames: Set<String> = [
        "node_modules", ".build", "target", "DerivedData", "Pods", ".venv", "venv",
        "dist", "build", ".next", ".nuxt", ".gradle", ".cargo", "__pycache__",
        "Library", ".Trash", ".Spotlight-V100", ".fseventsd", ".DocumentRevisions-V100",
        "Carthage", "vendor", ".mypy_cache", ".pytest_cache", ".tox"
    ]

    private static let buildArtifactDirectoryNames: Set<String> = [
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
            }) ?? DiscoveryOutput(recordsByRepo: [:], skippedDirectories: 0)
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

            // 收集本次该仓库内所有分支名，用于按仓单次批量远端 PR/MR 核验
            let localInspections = discoveredRecords.map { record in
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
                guard !inspection.record.isPrunable, !inspection.isDetachedHead else { return nil }
                return inspection.branchName
            })

            let remoteResults: [String: RemoteVerificationStatus]
            if let remote = repoMeta.remoteDescriptor {
                if configuration.enableRemoteVerification, let verifier = remoteVerifier {
                    anyRemoteVerified = true
                    remoteResults = await verifier.verifyRepository(remote: remote, branches: branchesToVerify)
                } else if !configuration.enableRemoteVerification {
                    remoteResults = Dictionary(uniqueKeysWithValues: branchesToVerify.map { ($0, .unavailable(.disabled)) })
                } else {
                    remoteResults = Dictionary(uniqueKeysWithValues: branchesToVerify.map { ($0, .unavailable(.unsupportedPlatform)) })
                }
            } else {
                remoteResults = [:]
            }

            // 所有已知 linked worktree 路径集合，用于计算独立体积时跳过嵌套的子 worktree
            let allWorktreePaths = Set(localInspections.map(\.record.worktreePath))

            var items: [GitWorktreeItem] = []
            items.reserveCapacity(localInspections.count)

            for local in localInspections {
                if Task.isCancelled { break }
                let verification: RemoteVerificationStatus
                if repoMeta.remoteDescriptor == nil {
                    verification = .notApplicable
                } else if local.record.isPrunable {
                    verification = .notApplicable
                } else if let branch = local.branchName, !local.isDetachedHead {
                    verification = remoteResults[branch] ?? .unavailable(.unsupportedPlatform)
                } else {
                    // Detached HEAD 且绑定远端：若未联网或无对应分支 PR，按严控口径走远端状态或离线降级
                    if !configuration.enableRemoteVerification {
                        verification = .unavailable(.disabled)
                    } else if let firstStatus = remoteResults.values.first,
                              case .unavailable = firstStatus {
                        verification = firstStatus
                    } else {
                        verification = .verified(nil)
                    }
                }

                let footprint: (allocated: Int64?, buildBytes: Int64?, topArtifacts: [String])
                if includeSizes && !local.record.isPrunable {
                    let excludedNested = allWorktreePaths.subtracting([local.record.worktreePath])
                    footprint = Self.measureWorktreeFootprint(
                        atPath: local.record.worktreePath,
                        excludingSubpaths: excludedNested,
                        throttleDiskIO: configuration.throttleDiskIO
                    )
                } else {
                    footprint = (local.record.isPrunable ? 0 : nil, local.record.isPrunable ? 0 : nil, [])
                }

                let evaluated = WorktreeRecommendationEngine.evaluate(
                    record: local.record,
                    repoMeta: repoMeta,
                    local: local,
                    remoteVerification: verification,
                    denylist: denylist,
                    idleThresholdDays: configuration.idleThresholdDays,
                    now: now,
                    allocatedBytes: footprint.allocated,
                    buildArtifactBytes: footprint.buildBytes,
                    topBuildArtifactNames: footprint.topArtifacts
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
            scannedAt: now,
            gitExecutableAvailable: gitPath != nil,
            remoteVerificationPerformed: anyRemoteVerified
        )
    }

    /// 后台单独计量单个 Worktree 的独立磁盘占用（不计入主仓共享 `.git` 对象库，并排除嵌套子 Worktree）。
    public static func measureWorktreeFootprint(
        atPath path: String,
        excludingSubpaths: Set<String> = [],
        throttleDiskIO: Bool = false
    ) -> (allocated: Int64?, buildBytes: Int64?, topArtifacts: [String]) {
        let normalizedRoot = canonicalPath(path)
        let normalizedExclusions = Set(excludingSubpaths.map(canonicalPath))

        return DiskIOPolicyGuard.withThrottledDiskIO(enabled: throttleDiskIO) {
            (try? DatalessPolicyGuard.withMaterializationDisabled {
                var visitedInodes = Set<FileIdentity>()
                var totalBytes: Int64 = 0
                var buildBytesTotal: Int64 = 0
                var buildCategoryBytes: [String: Int64] = [:]
                var visitedEntries = 0
                let maxEntries = 200_000

                var stack: [(path: String, depth: Int, activeBuildArtifact: String?)] = [(normalizedRoot, 0, nil)]

                while let current = stack.popLast() {
                    if Task.isCancelled || visitedEntries >= maxEntries { break }
                    guard let entries = listDirectoryEntries(atPath: current.path) else { continue }

                    for entry in entries {
                        if Task.isCancelled || visitedEntries >= maxEntries { break }
                        visitedEntries += 1

                        let childPath = current.path == "/" ? "/\(entry.name)" : "\(current.path)/\(entry.name)"
                        if normalizedExclusions.contains(childPath) { continue }
                        if entry.isDataless { continue }

                        if entry.isDirectory {
                            // 绝不把任意外部或共享 `.git/objects` 重复计入
                            if entry.name == ".git" { continue }
                            if current.depth < 24 {
                                let artifactBucket: String?
                                if let existing = current.activeBuildArtifact {
                                    artifactBucket = existing
                                } else if buildArtifactDirectoryNames.contains(entry.name) {
                                    artifactBucket = entry.name
                                } else {
                                    artifactBucket = nil
                                }
                                stack.append((childPath, current.depth + 1, artifactBucket))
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

                return (totalBytes, buildBytesTotal, Array(topArtifacts))
            }) ?? (nil, nil, [])
        }
    }

    // MARK: - 内部发现模型

    struct DiscoveredWorktreeRecord: Sendable, Hashable {
        let adminName: String
        let adminDirPath: String
        let mainGitDirPath: String
        let mainRepoPath: String
        let worktreePath: String
        let isPrunable: Bool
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

        var stack: [(path: String, depth: Int)] = roots.reversed().map { ($0, 0) }

        while let current = stack.popLast() {
            if Task.isCancelled || scannedEntries >= maxEntries { break }

            var dirStat = stat()
            guard Darwin.lstat(current.path, &dirStat) == 0,
                  (dirStat.st_mode & S_IFMT) == S_IFDIR else {
                continue
            }
            let dirID = FileIdentity(volumeID: UInt64(dirStat.st_dev), fileID: UInt64(dirStat.st_ino))
            guard visitedDirs.insert(dirID).inserted else { continue }

            guard let entries = listDirectoryEntries(atPath: current.path) else {
                skippedDirectories += 1
                continue
            }

            let entryNames = Set(entries.map(\.name))

            // 1. 检测普通 Git 主仓库（`.git` 目录）
            if let gitEntry = entries.first(where: { $0.name == ".git" }) {
                let dotGitPath = "\(current.path)/.git"
                if gitEntry.isDirectory {
                    collectFromWorktreesAdminDir(
                        worktreesDir: "\(dotGitPath)/worktrees",
                        mainGitDirPath: dotGitPath,
                        mainRepoPath: current.path,
                        into: &recordsByKey
                    )
                    // 继续允许进入 `.worktrees` / `worktrees` / `.claude` 以外的嵌套子仓，但跳过 `.git` 本体
                } else if gitEntry.isRegularFile {
                    // 2. 检测 linked worktree 的 `.git` 指针文件（严格排除 submodule）
                    if let record = parseLinkedWorktreePointerFile(
                        dotGitFilePath: dotGitPath,
                        worktreePath: current.path
                    ) {
                        let key = "\(record.mainRepoPath)::\(record.adminName)"
                        recordsByKey[key] = record
                    }
                    // 已进入某 linked worktree 根目录，不再向下遍历其内部代码树
                    continue
                }
            } else if entryNames.contains("HEAD"), entryNames.contains("objects"), entryNames.contains("worktrees") {
                // 3. 检测 bare repo（含 HEAD + objects/ + worktrees/）
                collectFromWorktreesAdminDir(
                    worktreesDir: "\(current.path)/worktrees",
                    mainGitDirPath: current.path,
                    mainRepoPath: current.path,
                    into: &recordsByKey
                )
                continue
            }

            guard current.depth < maxDepth else { continue }

            for entry in entries {
                if Task.isCancelled || scannedEntries >= maxEntries { break }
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
        return DiscoveryOutput(recordsByRepo: grouped, skippedDirectories: skippedDirectories)
    }

    private static func collectFromWorktreesAdminDir(
        worktreesDir: String,
        mainGitDirPath: String,
        mainRepoPath: String,
        into recordsByKey: inout [String: DiscoveredWorktreeRecord]
    ) {
        guard let adminEntries = listDirectoryEntries(atPath: worktreesDir) else { return }
        for admin in adminEntries where admin.isDirectory {
            let adminDirPath = "\(worktreesDir)/\(admin.name)"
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
                worktreePath = (dotGitFilePath as NSString).deletingLastPathComponent
            } else {
                worktreePath = dotGitFilePath
            }
            guard !worktreePath.isEmpty, worktreePath != mainRepoPath else { continue }

            let isPrunable = !FileManager.default.fileExists(atPath: worktreePath)
            let lockPath = "\(adminDirPath)/locked"
            let isLocked = FileManager.default.fileExists(atPath: lockPath)
            let lockReason = isLocked ? readSmallTextFile(atPath: lockPath)?.trimmingCharacters(in: .whitespacesAndNewlines) : nil

            let record = DiscoveredWorktreeRecord(
                adminName: admin.name,
                adminDirPath: adminDirPath,
                mainGitDirPath: canonicalPath(mainGitDirPath),
                mainRepoPath: canonicalPath(mainRepoPath),
                worktreePath: canonicalPath(worktreePath),
                isPrunable: isPrunable,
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

        // 核验存在 commondir 或 gitdir，防止误伤伪造文件
        let commondirFile = "\(resolvedAdminDir)/commondir"
        let mainGitDirPath: String
        if let rawCommon = readSmallTextFile(atPath: commondirFile)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawCommon.isEmpty {
            if rawCommon.hasPrefix("/") {
                mainGitDirPath = canonicalPath(rawCommon)
            } else {
                mainGitDirPath = canonicalPath((resolvedAdminDir as NSString).appendingPathComponent(rawCommon))
            }
        } else {
            mainGitDirPath = canonicalPath((resolvedAdminDir as NSString).deletingLastPathComponent.deletingLastPathComponentIfWorktrees())
        }

        let mainRepoPath: String
        if (mainGitDirPath as NSString).lastPathComponent == ".git" {
            mainRepoPath = canonicalPath((mainGitDirPath as NSString).deletingLastPathComponent)
        } else {
            mainRepoPath = mainGitDirPath
        }
        guard !mainRepoPath.isEmpty, canonicalPath(worktreePath) != mainRepoPath else {
            return nil
        }

        let lockPath = "\(resolvedAdminDir)/locked"
        let isLocked = FileManager.default.fileExists(atPath: lockPath)
        let lockReason = isLocked ? readSmallTextFile(atPath: lockPath)?.trimmingCharacters(in: .whitespacesAndNewlines) : nil

        return DiscoveredWorktreeRecord(
            adminName: adminName,
            adminDirPath: resolvedAdminDir,
            mainGitDirPath: mainGitDirPath,
            mainRepoPath: mainRepoPath,
            worktreePath: canonicalPath(worktreePath),
            isPrunable: false,
            isLocked: isLocked,
            lockReason: lockReason?.isEmpty == true ? nil : lockReason
        )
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
                branchUpstreamMap: [:]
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

        return RepoMetadata(
            repoName: repoName,
            mainRepoPath: mainRepoPath,
            mainGitDirPath: gitDirPath,
            defaultBranchName: defaultName,
            defaultBranchRef: defaultRef,
            remoteDescriptor: remote,
            branchUpstreamMap: upstreamMap
        )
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

        if record.isPrunable {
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
                commitStatus: GitCommitStatus(baseBranchName: repoMeta.defaultBranchName),
                identity: nil
            )
        }

        let identity = Self.readFileIdentity(atPath: record.worktreePath)
        let activeProcessName = activeProcesses.activeProcess(inWorktreePath: record.worktreePath)

        var workingTree = GitWorkingTreeStatus(statusCheckFailed: gitExecutable == nil)
        var commitDate: Date?
        var isAncestorOfBase = false
        var uniqueAheadCount = 0

        if let git = gitExecutable {
            // 1. 解析真实 HEAD SHA
            if let shaResult = try? BoundedSubprocessRunner.run(
                executable: git,
                arguments: ["-C", record.worktreePath, "--no-optional-locks", "rev-parse", "HEAD"],
                environmentOverrides: BoundedSubprocessRunner.nonInteractiveGitEnvironment,
                timeoutSeconds: 6
            ), shaResult.exitCode == 0, !shaResult.stdout.isEmpty {
                headSHA = shaResult.stdout
            }

            // 2. 只读工作区脏状态
            if let statusResult = try? BoundedSubprocessRunner.run(
                executable: git,
                arguments: ["-C", record.worktreePath, "--no-optional-locks", "status", "--porcelain=v1", "--untracked-files=normal"],
                environmentOverrides: BoundedSubprocessRunner.nonInteractiveGitEnvironment,
                timeoutSeconds: 10
            ), statusResult.exitCode == 0, !statusResult.timedOut {
                workingTree = Self.parsePorcelainStatus(statusResult.stdout)
            } else {
                workingTree = GitWorkingTreeStatus(statusCheckFailed: true)
            }

            // 3. 最近一次提交时间
            if let logResult = try? BoundedSubprocessRunner.run(
                executable: git,
                arguments: ["-C", record.worktreePath, "--no-optional-locks", "log", "-1", "--format=%ct"],
                environmentOverrides: BoundedSubprocessRunner.nonInteractiveGitEnvironment,
                timeoutSeconds: 6
            ), logResult.exitCode == 0, let ts = TimeInterval(logResult.stdout) {
                commitDate = Date(timeIntervalSince1970: ts)
            }

            // 4. 相对默认主分支的合入与独有提交数
            if let sha = headSHA, let baseRef = repoMeta.defaultBranchRef {
                if let ancResult = try? BoundedSubprocessRunner.run(
                    executable: git,
                    arguments: ["-C", record.mainRepoPath, "--no-optional-locks", "merge-base", "--is-ancestor", sha, baseRef],
                    environmentOverrides: BoundedSubprocessRunner.nonInteractiveGitEnvironment,
                    timeoutSeconds: 6
                ), !ancResult.timedOut {
                    isAncestorOfBase = (ancResult.exitCode == 0)
                }

                if !isAncestorOfBase {
                    if let countResult = try? BoundedSubprocessRunner.run(
                        executable: git,
                        arguments: ["-C", record.mainRepoPath, "--no-optional-locks", "rev-list", "--count", "\(baseRef)..\(sha)"],
                        environmentOverrides: BoundedSubprocessRunner.nonInteractiveGitEnvironment,
                        timeoutSeconds: 6
                    ), countResult.exitCode == 0, let count = Int(countResult.stdout) {
                        uniqueAheadCount = max(0, count)
                    }
                }
            }
        }

        let upstreamInfo = branchName.flatMap { repoMeta.branchUpstreamMap[$0] }
        let unpushedCount: Int
        if let upstreamInfo {
            unpushedCount = upstreamInfo.unpushed
        } else if let git = gitExecutable, let sha = headSHA, repoMeta.remoteDescriptor != nil {
            // 无上游跟踪分支时，统计尚未被任何远端引用覆盖的本地独有提交
            if let unpushedResult = try? BoundedSubprocessRunner.run(
                executable: git,
                arguments: ["-C", record.mainRepoPath, "--no-optional-locks", "rev-list", "--count", sha, "--not", "--remotes"],
                environmentOverrides: BoundedSubprocessRunner.nonInteractiveGitEnvironment,
                timeoutSeconds: 6
            ), unpushedResult.exitCode == 0, let count = Int(unpushedResult.stdout) {
                unpushedCount = max(0, count)
            } else {
                unpushedCount = uniqueAheadCount
            }
        } else {
            unpushedCount = 0
        }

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
            commitStatus: GitCommitStatus(
                uniqueAheadCount: uniqueAheadCount,
                unpushedCount: unpushedCount,
                isAncestorOfBase: isAncestorOfBase,
                upstreamGone: upstreamInfo?.gone ?? false,
                baseBranchName: repoMeta.defaultBranchName
            ),
            identity: identity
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
            // SCP 风格：git@host:group/sub/repo.git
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

        // 规范化仓库路径：去前后斜杠与 `.git` 后缀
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

    /// 按优先级判定主机平台：精确匹配内置域名 → 用户/CLI 自动发现映射 → 域名关键字兜底。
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

    /// 合并用户自定义域名映射与本机 `gh` / `glab` 配置文件中的自建实例域名（零手工配置）。
    public static func mergedHostMappings(
        userMappings: [GitHostPlatformMapping],
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path
    ) -> [GitHostPlatformMapping] {
        var result: [String: GitHostPlatformMapping] = [:]

        // 1. 读取 ~/.config/gh/hosts.yml 中的自建 GitHub Enterprise 主机
        let ghHostsPath = (homeDirectory as NSString).appendingPathComponent(".config/gh/hosts.yml")
        for host in parseTopLevelYAMLHosts(atPath: ghHostsPath) {
            result[host] = GitHostPlatformMapping(host: host, kind: .github)
        }

        // 2. 读取 ~/.config/glab-cli/config.yml 中的自建 GitLab 主机
        let glabConfigPath = (homeDirectory as NSString).appendingPathComponent(".config/glab-cli/config.yml")
        for host in parseGlabHosts(atPath: glabConfigPath) {
            result[host] = GitHostPlatformMapping(host: host, kind: .gitlab)
        }

        // 3. 用户显式配置拥有最高优先级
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
        // 1. 优先读取 origin/HEAD 符号引用
        if let res = try? BoundedSubprocessRunner.run(
            executable: gitExecutable,
            arguments: ["-C", mainRepoPath, "--no-optional-locks", "symbolic-ref", "--quiet", "refs/remotes/origin/HEAD"],
            environmentOverrides: BoundedSubprocessRunner.nonInteractiveGitEnvironment,
            timeoutSeconds: 4
        ), res.exitCode == 0, res.stdout.hasPrefix("refs/remotes/origin/") {
            let short = String(res.stdout.dropFirst("refs/remotes/origin/".count))
            return (short, "refs/remotes/origin/\(short)")
        }

        // 2. 尝试常见默认分支（优先远端跟踪分支，其次本地分支）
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

        // 3. 回退到主工作区当前分支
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

    static func parsePorcelainStatus(_ output: String) -> GitWorkingTreeStatus {
        guard !output.isEmpty else { return GitWorkingTreeStatus() }
        var staged = 0
        var modified = 0
        var untracked = 0
        for line in output.split(separator: "\n") {
            guard line.count >= 2 else { continue }
            let chars = Array(line.prefix(2))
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

    private static func readFileIdentity(atPath path: String) -> FileIdentity? {
        var st = stat()
        guard Darwin.lstat(path, &st) == 0 else { return nil }
        return FileIdentity(
            volumeID: UInt64(UInt32(bitPattern: st.st_dev)),
            fileID: UInt64(st.st_ino)
        )
    }

    static func canonicalPath(_ rawPath: String) -> String {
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

private extension String {
    func deletingLastPathComponentIfWorktrees() -> String {
        if (self as NSString).lastPathComponent == "worktrees" {
            return (self as NSString).deletingLastPathComponent
        }
        return self
    }
}
