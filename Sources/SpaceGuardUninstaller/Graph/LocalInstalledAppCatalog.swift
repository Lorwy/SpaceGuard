import CoreServices
import Darwin
import Foundation
import SpaceGuardCore

/// 逐段无跟随扫描本机标准应用目录直属 `.app` 的只读发现器。
/// 仅在 TN3150 防实体化区间内读取本地普通目录与有界 `Info.plist`，不递归子目录、不跟随符号链接、不触碰缓存或用户数据。
package struct LocalInstalledAppCatalog: Sendable {
    /// 单个已核实物理身份的本地应用副本条目。
    package struct Entry: Sendable, Equatable, Identifiable {
        package let path: String
        package let rootPath: String
        package let info: SelectedLocalAppInfo
        package let installation: AppInstallationKey

        package var id: String { path }

        package init(
            path: String,
            rootPath: String,
            info: SelectedLocalAppInfo,
            installation: AppInstallationKey
        ) {
            self.path = path
            self.rootPath = rootPath
            self.info = info
            self.installation = installation
        }
    }

    /// 扫描单个根目录时出现的非致命问题记录。
    package struct RootIssue: Sendable, Equatable {
        package enum Reason: Sendable, Equatable {
            case permissionDenied
            case symlinkRejected
            case nonLocalOrDataless
            case truncated
            case unreadable
        }

        package let rootPath: String
        package let reason: Reason

        package init(rootPath: String, reason: Reason) {
            self.rootPath = rootPath
            self.reason = reason
        }
    }

    /// 只证明这个入口自身不是直属物理安装目录；不解析替身或授权访问目标。
    /// 预览和每次执行复核都比较位置、身份和变更戳，替换成另一条已知引用也须重新选择。
    package struct SkippedReference: Sendable, Hashable {
        private let parent: FileIdentity
        private let name: Data
        private let inode: UInt64
        private let size: Int64
        private let mode: mode_t
        private let flags: UInt32
        private let changed: Int
        private let nanos: Int

        fileprivate init(parent: FileIdentity, name: String, info: stat) {
            self.parent = parent
            self.name = Data(name.utf8)
            inode = info.st_ino
            size = info.st_size
            mode = info.st_mode
            flags = info.st_flags
            changed = info.st_ctimespec.tv_sec
            nanos = info.st_ctimespec.tv_nsec
        }
    }

    /// 一次只读扫描的完整结果快照。
    package struct Snapshot: Sendable, Equatable {
        package let apps: [Entry]
        package let skippedCount: Int
        package let skippedReferences: Set<SkippedReference>
        /// 无法验证身份的跳过项数（扣除已核实的系统入口/Finder 替身引用）。
        package var unverifiedSkippedCount: Int { max(0, skippedCount - skippedReferences.count) }
        package var hasUnverifiedSkips: Bool { unverifiedSkippedCount > 0 }
        /// 无法核验身份的具体 `.app` 物理身份与状态证据集合（不含已核实的 `skippedReferences`，用于执行前核对新增或同路径变更）。
        package let unverifiedSkippedEvidence: Set<UnverifiedAppEvidence>
        /// 无法核验身份的具体 `.app` 路径集合（由 `unverifiedSkippedEvidence` 派生）。
        package var unverifiedSkippedPaths: Set<String> { Set(unverifiedSkippedEvidence.map(\.path)) }
        /// 非目录 `.app` 替身文件的应用名（不含 `.app` 后缀），供残留扫描器与清理复核器保守保护同名应用数据。
        package let skippedAliasNames: Set<String>
        package let rootIssues: [RootIssue]
        package let scannedRoots: [String]
        package let wasTruncated: Bool

        package init(
            apps: [Entry],
            skippedCount: Int,
            skippedReferences: Set<SkippedReference> = [],
            unverifiedSkippedEvidence: Set<UnverifiedAppEvidence> = [],
            skippedAliasNames: Set<String> = [],
            rootIssues: [RootIssue],
            scannedRoots: [String],
            wasTruncated: Bool
        ) {
            self.apps = apps
            self.skippedCount = skippedCount
            self.skippedReferences = skippedReferences
            self.unverifiedSkippedEvidence = unverifiedSkippedEvidence
            self.skippedAliasNames = skippedAliasNames
            self.rootIssues = rootIssues
            self.scannedRoots = scannedRoots
            self.wasTruncated = wasTruncated
        }
    }

    package let roots: [URL]
    package let maxEntriesPerRoot: Int

    package init(
        roots: [URL] = LocalInstalledAppCatalog.defaultApplicationRoots(),
        maxEntriesPerRoot: Int = 2048
    ) {
        self.roots = roots
        self.maxEntriesPerRoot = min(max(maxEntriesPerRoot, 1), 65_536)
    }

    /// 标准本机应用安装根目录（`/Applications` 与 `~/Applications`）。
    package static func defaultApplicationRoots(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> [URL] {
        [
            URL(fileURLWithPath: "/Applications", isDirectory: true),
            homeDirectory.appendingPathComponent("Applications", isDirectory: true)
        ]
    }

    /// 常见存放非应用程序目录便携/绿色版 `.app` 的用户目录（浅层只读无跟随扫描）。
    package static func defaultExternalApplicationRoots(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> [URL] {
        let resolvedHome: URL
        if let ptr = Darwin.realpath(homeDirectory.path, nil) {
            defer { free(ptr) }
            resolvedHome = URL(fileURLWithPath: String(cString: ptr), isDirectory: true)
        } else {
            resolvedHome = homeDirectory.standardizedFileURL
        }
        return ["Downloads", "Desktop", "Documents", "Apps", "Tools"].map {
            resolvedHome.appendingPathComponent($0, isDirectory: true)
        }
    }

    /// 只读核实单个独立 `.app` 包（例如从 `/private/tmp`、Spotlight 发现的自定义目录或运行中应用）。
    /// 自动过滤系统区、废纸篓、内嵌 Helper/PlugIns、`node_modules`、`CoreSimulator` 以及符号链接/云占位。
    package static func inspectStandaloneApp(at appURL: URL, allowSystemBundle: Bool = false) -> Entry? {
        guard appURL.isFileURL else { return nil }
        let rawPath: String
        if let ptr = Darwin.realpath(appURL.path, nil) {
            defer { free(ptr) }
            rawPath = String(cString: ptr)
        } else {
            rawPath = appURL.standardizedFileURL.path
        }

        let lowered = rawPath.lowercased()
        guard lowered.hasSuffix(".app") else { return nil }
        guard !isExcludedNoiseBundlePath(lowered, allowSystemBundle: allowSystemBundle) else {
            return nil
        }

        let canonicalURL = URL(fileURLWithPath: rawPath, isDirectory: true)
        var initial = stat()
        guard Darwin.lstat(rawPath, &initial) == 0,
              let identity = Self.directDirectoryIdentity(initial) else {
            return nil
        }
        guard let observed = try? PosixScopedSignalRoot.observeSelectedLocalApp(at: canonicalURL),
              observed.installation.isValid,
              observed.installation.volumeID == identity.volumeID,
              observed.installation.fileID == identity.fileID else {
            return nil
        }
        let parentPath = canonicalURL.deletingLastPathComponent().path
        return Entry(
            path: rawPath,
            rootPath: parentPath,
            info: observed.info,
            installation: observed.installation
        )
    }

    /// 通用判断是否为系统噪声/内嵌子包/废纸篓等绝不该出现在应用卸载列表的路径。
    package static func isExcludedNoiseBundlePath(_ loweredPath: String, allowSystemBundle: Bool = false) -> Bool {
        // 排除嵌套在其他 .app 内部的 Helper / XPC / Framework / PlugIns / SharedSupport
        if loweredPath.contains(".app/contents/")
            || loweredPath.contains(".app/frameworks/")
            || loweredPath.contains(".app/plugins/")
            || loweredPath.contains(".app/library/") {
            return true
        }
        // 排除废纸篓、模拟器和依赖仓库噪声
        if loweredPath.contains("/.trash/")
            || loweredPath.contains("/node_modules/")
            || loweredPath.contains("/.git/")
            || loweredPath.contains("/coresimulator/")
            || loweredPath.contains("/xcodetoolchain/")
            || loweredPath.contains("/commandlinetools/") {
            return true
        }
        if !allowSystemBundle {
            if loweredPath.hasPrefix("/system/")
                || loweredPath.hasPrefix("/library/apple/")
                || loweredPath.hasPrefix("/library/coreservices/")
                || loweredPath.hasPrefix("/library/printers/")
                || loweredPath.hasPrefix("/library/application support/apple/")
                || loweredPath.hasPrefix("/library/developer/coresimulator/") {
                return true
            }
        }
        return false
    }

    /// 通用判断是否为临时目录或开发编译构建产物（不针对任何特定软件名，方便单独归类放心清理）。
    package static func isTemporaryOrBuildArtifactPath(_ path: String) -> Bool {
        let lowered = path.lowercased()
        if lowered.hasPrefix("/private/tmp/")
            || lowered.hasPrefix("/tmp/")
            || lowered.hasPrefix("/private/var/folders/")
            || lowered.hasPrefix("/var/folders/") {
            return true
        }
        let buildMarkers = [
            "/library/developer/xcode/deriveddata/",
            "/deriveddata/",
            "/.build/",
            "/build/debug/",
            "/build/release/",
            "/build/products/",
            "/target/debug/",
            "/target/release/",
            "/caskroom/",
            "/.cache/",
            "/library/caches/"
        ]
        return buildMarkers.contains { lowered.contains($0) }
    }

    /// 通过 macOS 原生 Spotlight `MDQuery` 毫秒级全局检索所有已索引的 `.app` 路径（零扫盘、零子进程）。
    package static func discoverSpotlightAppURLs(limit: Int = 1500) -> [URL] {
        autoreleasepool {
            let queryString = "kMDItemContentType == 'com.apple.application-bundle'" as CFString
            guard let query = MDQueryCreate(kCFAllocatorDefault, queryString, nil, nil) else {
                return []
            }
            MDQuerySetMaxCount(query, CFIndex(max(1, limit)))
            guard MDQueryExecute(query, CFOptionFlags(kMDQuerySynchronous.rawValue)) else {
                return []
            }
            let count = MDQueryGetResultCount(query)
            var urls: [URL] = []
            urls.reserveCapacity(min(count, limit))
            for index in 0..<count {
                if Task.isCancelled { break }
                autoreleasepool {
                    guard let raw = MDQueryGetResultAtIndex(query, index) else { return }
                    let item = Unmanaged<MDItem>.fromOpaque(raw).takeUnretainedValue()
                    guard let path = MDItemCopyAttribute(item, kMDItemPath) as? String else { return }
                    let lowered = path.lowercased()
                    guard lowered.hasSuffix(".app"), !isExcludedNoiseBundlePath(lowered) else { return }
                    urls.append(URL(fileURLWithPath: path, isDirectory: true))
                }
            }
            return urls
        }
    }

    /// 对 Spotlight 默认不索引的临时目录（默认 `/private/tmp`）做浅层无跟随补漏扫（最多 3 层，遇到 `.app` 即止不进内部）。
    package static func discoverTemporaryApps(
        roots: [URL] = [URL(fileURLWithPath: "/private/tmp", isDirectory: true)],
        maxDepth: Int = 3,
        maxVisitedDirectories: Int = 1024
    ) -> [Entry] {
        var found: [Entry] = []
        var seenIDs = Set<AppInstallationKey>()
        var visitedDirs = 0

        func walk(dirURL: URL, currentDepth: Int) {
            guard !Task.isCancelled, currentDepth <= maxDepth, visitedDirs < maxVisitedDirectories else { return }
            visitedDirs += 1
            let dirPath = dirURL.path
            let fd = Darwin.open(dirPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { return }
            defer { _ = Darwin.close(fd) }
            let dupFD = Darwin.dup(fd)
            guard dupFD >= 0 else { return }
            guard let stream = Darwin.fdopendir(dupFD) else {
                _ = Darwin.close(dupFD)
                return
            }
            defer { _ = Darwin.closedir(stream) }

            var childDirs: [URL] = []
            while !Task.isCancelled {
                errno = 0
                guard let entry = Darwin.readdir(stream) else { break }
                let name = withUnsafePointer(to: &entry.pointee.d_name) { ptr -> String in
                    ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) {
                        String(cString: $0)
                    }
                }
                if name == "." || name == ".." || name.hasPrefix(".") { continue }
                let childURL = dirURL.appendingPathComponent(name, isDirectory: true)
                if name.count > 4, name.lowercased().hasSuffix(".app") {
                    // 遇到 .app 立即核实并收录，绝不继续钻入 .app 内部
                    autoreleasepool {
                        if let inspected = inspectStandaloneApp(at: childURL),
                           seenIDs.insert(inspected.installation).inserted {
                            found.append(inspected)
                        }
                    }
                } else if currentDepth < maxDepth {
                    var st = stat()
                    if Darwin.fstatat(fd, name, &st, AT_SYMLINK_NOFOLLOW) == 0,
                       (st.st_mode & S_IFMT) == S_IFDIR,
                       (st.st_flags & UInt32(SF_DATALESS)) == 0 {
                        childDirs.append(childURL)
                    }
                }
            }

            for sub in childDirs {
                if Task.isCancelled || visitedDirs >= maxVisitedDirectories { break }
                walk(dirURL: sub, currentDepth: currentDepth + 1)
            }
        }

        _ = try? PosixScopedSignalRoot.withMaterializationDisabled {
            for root in roots {
                let canonical: URL
                if let ptr = Darwin.realpath(root.path, nil) {
                    defer { free(ptr) }
                    canonical = URL(fileURLWithPath: String(cString: ptr), isDirectory: true)
                } else {
                    canonical = root.standardizedFileURL
                }
                walk(dirURL: canonical, currentDepth: 1)
            }
        }
        return found
    }

    /// 执行一次受限、无跟随的本机应用列表只读扫描。
    package func scan() -> Snapshot {
        var entries: [Entry] = []
        var seenPaths = Set<Data>()
        var seenRootIdentities = Set<FileIdentity>()
        var skippedCount = 0
        var skippedReferences = Set<SkippedReference>()
        var unverifiedSkippedEvidence = Set<UnverifiedAppEvidence>()
        var skippedAliasNames = Set<String>()
        var rootIssues: [RootIssue] = []
        var scannedRoots: [String] = []
        var wasTruncated = false

        let result: Snapshot? = try? PosixScopedSignalRoot.withMaterializationDisabled {
            for rootURL in roots {
                if Task.isCancelled { break }
                guard let normalizedRoot = Self.validatedRootPath(for: rootURL) else {
                    rootIssues.append(RootIssue(rootPath: rootURL.path, reason: .unreadable))
                    continue
                }

                let openOutcome = Self.openRootDirectoryNoFollow(at: normalizedRoot)
                let rootFD: Int32
                let rootIdentity: FileIdentity
                switch openOutcome {
                case .missing:
                    // 例如从未创建的 ~/Applications 属于正常情况，静默跳过。
                    continue
                case let .failed(reason):
                    rootIssues.append(RootIssue(rootPath: normalizedRoot, reason: reason))
                    continue
                case let .opened(fd, identity):
                    rootFD = fd
                    rootIdentity = identity
                }
                defer { _ = Darwin.close(rootFD) }

                guard seenRootIdentities.insert(rootIdentity).inserted else {
                    continue
                }
                scannedRoots.append(normalizedRoot)

                let dupFD = Darwin.dup(rootFD)
                guard dupFD >= 0 else {
                    rootIssues.append(RootIssue(rootPath: normalizedRoot, reason: .unreadable))
                    continue
                }
                guard let dirStream = Darwin.fdopendir(dupFD) else {
                    _ = Darwin.close(dupFD)
                    rootIssues.append(RootIssue(rootPath: normalizedRoot, reason: .unreadable))
                    continue
                }
                defer { _ = Darwin.closedir(dirStream) }

                var visitedInRoot = 0
                var rootReadError = false
                while true {
                    if Task.isCancelled { break }
                    errno = 0
                    guard let direntPtr = Darwin.readdir(dirStream) else {
                        if errno != 0 {
                            rootReadError = true
                        }
                        break
                    }
                    let name = withUnsafePointer(to: &direntPtr.pointee.d_name) { ptr -> String in
                        ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) {
                            String(cString: $0)
                        }
                    }
                    if name == "." || name == ".." || name.hasPrefix(".") {
                        continue
                    }
                    if name.count > 4, name.lowercased().hasSuffix(".app") {
                        if visitedInRoot >= maxEntriesPerRoot {
                            wasTruncated = true
                            rootIssues.append(RootIssue(rootPath: normalizedRoot, reason: .truncated))
                            break
                        }
                        visitedInRoot += 1
                        autoreleasepool {
                            Self.inspectAppCandidate(
                                name: name,
                                parentFD: rootFD,
                                parentIdentity: rootIdentity,
                                parentPath: normalizedRoot,
                                rootPath: normalizedRoot,
                                seenPaths: &seenPaths,
                                entries: &entries,
                                skippedCount: &skippedCount,
                                skippedReferences: &skippedReferences,
                                unverifiedSkippedEvidence: &unverifiedSkippedEvidence,
                                skippedAliasNames: &skippedAliasNames
                            )
                        }
                        continue
                    }

                    // 支持扫描应用根目录下一级普通子目录（例如 /Applications/Setapp 或厂商文件夹），
                    // 严格不跟随符号链接、不进入 .app 内部，也不继续更深递归。
                    var subStat = stat()
                    guard fstatat(rootFD, name, &subStat, AT_SYMLINK_NOFOLLOW) == 0,
                          let subIdentity = Self.directDirectoryIdentity(subStat),
                          subIdentity.volumeID == rootIdentity.volumeID else {
                        continue
                    }
                    let subPath = normalizedRoot + "/" + name
                    let subFD = Darwin.openat(rootFD, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                    guard subFD >= 0 else { continue }
                    defer { _ = Darwin.close(subFD) }
                    var subVerified = stat()
                    guard Darwin.fstat(subFD, &subVerified) == 0,
                          Self.directDirectoryIdentity(subVerified) == subIdentity else {
                        continue
                    }
                    let subDupFD = Darwin.dup(subFD)
                    guard subDupFD >= 0 else { continue }
                    guard let subStream = Darwin.fdopendir(subDupFD) else {
                        _ = Darwin.close(subDupFD)
                        continue
                    }
                    defer { _ = Darwin.closedir(subStream) }

                    while true {
                        if Task.isCancelled { break }
                        errno = 0
                        guard let subDirentPtr = Darwin.readdir(subStream) else { break }
                        let subName = withUnsafePointer(to: &subDirentPtr.pointee.d_name) { ptr -> String in
                            ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) {
                                String(cString: $0)
                            }
                        }
                        if subName == "." || subName == ".." || subName.hasPrefix(".") { continue }
                        guard subName.count > 4, subName.lowercased().hasSuffix(".app") else { continue }
                        if visitedInRoot >= maxEntriesPerRoot {
                            wasTruncated = true
                            rootIssues.append(RootIssue(rootPath: normalizedRoot, reason: .truncated))
                            break
                        }
                        visitedInRoot += 1
                        autoreleasepool {
                            Self.inspectAppCandidate(
                                name: subName,
                                parentFD: subFD,
                                parentIdentity: subIdentity,
                                parentPath: subPath,
                                rootPath: normalizedRoot,
                                seenPaths: &seenPaths,
                                entries: &entries,
                                skippedCount: &skippedCount,
                                skippedReferences: &skippedReferences,
                                unverifiedSkippedEvidence: &unverifiedSkippedEvidence,
                                skippedAliasNames: &skippedAliasNames
                            )
                        }
                    }
                }

                if rootReadError {
                    rootIssues.append(RootIssue(rootPath: normalizedRoot, reason: .unreadable))
                }
            }

            entries.sort { lhs, rhs in
                let comparison = lhs.info.name.localizedStandardCompare(rhs.info.name)
                if comparison != .orderedSame {
                    return comparison == .orderedAscending
                }
                return lhs.path.utf8.lexicographicallyPrecedes(rhs.path.utf8)
            }

            return Snapshot(
                apps: entries,
                skippedCount: skippedCount,
                skippedReferences: skippedReferences,
                unverifiedSkippedEvidence: unverifiedSkippedEvidence,
                skippedAliasNames: skippedAliasNames,
                rootIssues: rootIssues,
                scannedRoots: scannedRoots,
                wasTruncated: wasTruncated
            )
        }

        if let result {
            return result
        }
        return Snapshot(
            apps: [],
            skippedCount: skippedCount,
            rootIssues: [RootIssue(rootPath: "/", reason: .unreadable)],
            scannedRoots: scannedRoots,
            wasTruncated: false
        )
    }

    private enum OpenRootOutcome {
        case opened(fd: Int32, identity: FileIdentity)
        case missing
        case failed(RootIssue.Reason)
    }

    private static func validatedRootPath(for url: URL) -> String? {
        let host = url.host?.lowercased() ?? ""
        guard url.isFileURL, host.isEmpty || host == "localhost" else { return nil }
        var rawPath = url.path
        while rawPath.count > 1 && rawPath.hasSuffix("/") {
            rawPath.removeLast()
        }
        guard rawPath.hasPrefix("/"),
              rawPath != "/",
              !rawPath.utf8.contains(0),
              !rawPath.unicodeScalars.contains(where: {
                  $0.properties.isBidiControl || CharacterSet.controlCharacters.contains($0)
              }) else {
            return nil
        }
        let components = rawPath.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
        guard !components.isEmpty,
              components.count <= 128,
              components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            return nil
        }
        return rawPath
    }

    private static func openRootDirectoryNoFollow(at normalizedPath: String) -> OpenRootOutcome {
        let components = normalizedPath.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
        let flags: Int32 = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        var currentFD = Darwin.open("/", flags)
        guard currentFD >= 0 else {
            return .failed(mapOpenError(errno))
        }

        for part in components {
            let nextFD = Darwin.openat(currentFD, String(part), flags)
            if nextFD < 0 {
                let code = errno
                _ = Darwin.close(currentFD)
                if code == ENOENT {
                    return .missing
                }
                return .failed(mapOpenError(code))
            }
            _ = Darwin.close(currentFD)
            currentFD = nextFD
        }

        var info = stat()
        var volume = statfs()
        guard Darwin.fstat(currentFD, &info) == 0,
              Darwin.fstatfs(currentFD, &volume) == 0 else {
            _ = Darwin.close(currentFD)
            return .failed(.unreadable)
        }
        guard (info.st_mode & S_IFMT) == S_IFDIR,
              (volume.f_flags & UInt32(MNT_LOCAL)) != 0,
              (info.st_flags & UInt32(SF_DATALESS)) == 0,
              info.st_dev != 0,
              info.st_ino != 0 else {
            _ = Darwin.close(currentFD)
            return .failed(.nonLocalOrDataless)
        }
        let identity = FileIdentity(
            volumeID: UInt64(UInt32(bitPattern: info.st_dev)),
            fileID: UInt64(info.st_ino)
        )
        return .opened(fd: currentFD, identity: identity)
    }

    private static func inspectAppCandidate(
        name: String,
        parentFD: Int32,
        parentIdentity: FileIdentity,
        parentPath: String,
        rootPath: String,
        seenPaths: inout Set<Data>,
        entries: inout [Entry],
        skippedCount: inout Int,
        skippedReferences: inout Set<SkippedReference>,
        unverifiedSkippedEvidence: inout Set<UnverifiedAppEvidence>,
        skippedAliasNames: inout Set<String>
    ) {
        let appPath = parentPath + "/" + name
        var initial = stat()
        guard fstatat(parentFD, name, &initial, AT_SYMLINK_NOFOLLOW) == 0 else {
            let err = errno
            skippedCount += 1
            unverifiedSkippedEvidence.insert(
                UnverifiedAppEvidence(path: appPath, reason: .statFailed(errnoCode: err))
            )
            return
        }
        guard let entryIdentity = Self.directDirectoryIdentity(initial) else {
            let stem = String(name.dropLast(4)).trimmingCharacters(in: .whitespacesAndNewlines)
            if !stem.isEmpty {
                skippedAliasNames.insert(stem)
            }
            skippedCount += 1
            if parentPath == rootPath,
               let reference = Self.verifiedReference(parentFD: parentFD, parent: parentIdentity,
                                                      root: rootPath, name: name, initial: initial) {
                skippedReferences.insert(reference)
            } else {
                unverifiedSkippedEvidence.insert(
                    Self.captureUnverifiedEvidence(
                        parentFD: parentFD,
                        name: name,
                        appPath: appPath,
                        initial: initial,
                        reason: .nonDirectoryOrDataless
                    )
                )
            }
            return
        }

        let pathKey = Data(appPath.utf8)
        guard !seenPaths.contains(pathKey) else {
            return
        }

        let appURL = URL(fileURLWithPath: appPath, isDirectory: true)
        let observed: SelectedLocalAppObservation
        do {
            observed = try PosixScopedSignalRoot.observeSelectedLocalApp(at: appURL)
        } catch let error as SpaceGuardError {
            // /System/Library/CoreServices 下由 SIP（SF_RESTRICTED）保护、root 拥有且本身不含 Contents/Info.plist
            // 的系统辅助进程目录（例如 macOS 15+ 的 liquiddetectiond.app）不是第三方应用，不计为未核验跳过。
            if Self.isIgnorableSystemHelperBundle(rootPath: rootPath, initial: initial, error: error) {
                return
            }
            skippedCount += 1
            unverifiedSkippedEvidence.insert(
                Self.captureUnverifiedEvidence(
                    parentFD: parentFD,
                    name: name,
                    appPath: appPath,
                    initial: initial,
                    reason: Self.unverifiedReason(for: error)
                )
            )
            return
        } catch {
            skippedCount += 1
            unverifiedSkippedEvidence.insert(
                Self.captureUnverifiedEvidence(
                    parentFD: parentFD,
                    name: name,
                    appPath: appPath,
                    initial: initial,
                    reason: .bundleUnknownError
                )
            )
            return
        }
        // 核对 fstatat 观察到的目录身份与句柄绑定读取结果完全一致，防替换竞态。
        guard observed.installation.isValid,
              observed.installation.volumeID == entryIdentity.volumeID,
              observed.installation.fileID == entryIdentity.fileID else {
            skippedCount += 1
            unverifiedSkippedEvidence.insert(
                UnverifiedAppEvidence(path: appPath, reason: .identityMismatch)
            )
            return
        }

        seenPaths.insert(pathKey)
        entries.append(
            Entry(
                path: appPath,
                rootPath: rootPath,
                info: observed.info,
                installation: observed.installation
            )
        )
    }

    private static func statStamp(from info: stat) -> UnverifiedAppEvidence.StatStamp? {
        guard info.st_dev != 0, info.st_ino != 0 else { return nil }
        return UnverifiedAppEvidence.StatStamp(
            identity: FileIdentity(
                volumeID: UInt64(UInt32(bitPattern: info.st_dev)),
                fileID: UInt64(info.st_ino)
            ),
            mode: UInt16(info.st_mode),
            flags: info.st_flags,
            size: info.st_size,
            ctimeSeconds: info.st_ctimespec.tv_sec,
            ctimeNanoseconds: info.st_ctimespec.tv_nsec,
            mtimeSeconds: info.st_mtimespec.tv_sec,
            mtimeNanoseconds: info.st_mtimespec.tv_nsec
        )
    }

    private static func unverifiedReason(for error: SpaceGuardError) -> UnverifiedAppEvidence.Reason {
        switch error {
        case .permissionDenied:
            return .bundlePermissionDenied
        case .invalidPath:
            return .bundleInvalidStructure
        case let .systemCallFailed(operation, _, errnoCode):
            return .bundleSystemError(operation: operation, errnoCode: errnoCode)
        default:
            return .bundleUnknownError
        }
    }

    /// 采集未核验 `.app` 的有界物理身份与子入口变更戳（严格 `O_NOFOLLOW`/`AT_SYMLINK_NOFOLLOW`，不实体化云文件、不递归）：
    /// - 覆盖标准 `Contents/Info.plist` 与 iOS/iPadOS `Wrapper/<Unique>.app/Info.plist` 两类身份元数据节点；
    /// - 复用 `PosixScopedSignalRoot.inspectWrapperDirectory` 的有界唯一内包枚举；
    /// - 若关键目录不可读、`Wrapper` 出现多内包歧义或截断等导致关键节点无法完整取证，则标记 `hasIncompleteEvidence = true`。
    private static func captureUnverifiedEvidence(
        parentFD: Int32,
        name: String,
        appPath: String,
        initial: stat,
        reason: UnverifiedAppEvidence.Reason
    ) -> UnverifiedAppEvidence {
        guard let entryStamp = Self.statStamp(from: initial) else {
            return UnverifiedAppEvidence(path: appPath, reason: .identityMismatch, hasIncompleteEvidence: true)
        }
        var contentsStamp: UnverifiedAppEvidence.StatStamp?
        var infoPlistStamp: UnverifiedAppEvidence.StatStamp?
        var wrapperStamp: UnverifiedAppEvidence.StatStamp?
        var wrapperInnerAppName: String?
        var wrapperInnerAppStamp: UnverifiedAppEvidence.StatStamp?
        var wrapperInfoPlistStamp: UnverifiedAppEvidence.StatStamp?
        var hasIncompleteEvidence = false

        if let dirIdentity = Self.directDirectoryIdentity(initial) {
            let appFD = Darwin.openat(parentFD, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            if appFD >= 0 {
                defer { _ = Darwin.close(appFD) }
                var openedStat = stat()
                guard Darwin.fstat(appFD, &openedStat) == 0,
                      Self.directDirectoryIdentity(openedStat) == dirIdentity,
                      Self.statStamp(from: openedStat) == entryStamp else {
                    return UnverifiedAppEvidence(path: appPath, reason: .identityMismatch, hasIncompleteEvidence: true)
                }

                // 1. 标准 macOS 包：`Contents` 与 `Contents/Info.plist`
                var childStat = stat()
                if fstatat(appFD, "Contents", &childStat, AT_SYMLINK_NOFOLLOW) == 0 {
                    contentsStamp = Self.statStamp(from: childStat)
                    if contentsStamp == nil {
                        hasIncompleteEvidence = true
                    }
                    if let contentsIdentity = Self.directDirectoryIdentity(childStat) {
                        let contentsFD = Darwin.openat(appFD, "Contents", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                        if contentsFD >= 0 {
                            defer { _ = Darwin.close(contentsFD) }
                            var verifiedContents = stat()
                            guard Darwin.fstat(contentsFD, &verifiedContents) == 0,
                                  Self.directDirectoryIdentity(verifiedContents) == contentsIdentity else {
                                return UnverifiedAppEvidence(path: appPath, reason: .identityMismatch, hasIncompleteEvidence: true)
                            }
                            var plistStat = stat()
                            if fstatat(contentsFD, "Info.plist", &plistStat, AT_SYMLINK_NOFOLLOW) == 0 {
                                infoPlistStamp = Self.statStamp(from: plistStat)
                                if infoPlistStamp == nil { hasIncompleteEvidence = true }
                            } else if errno != ENOENT {
                                hasIncompleteEvidence = true
                            }
                            var postContents = stat()
                            guard fstatat(appFD, "Contents", &postContents, AT_SYMLINK_NOFOLLOW) == 0,
                                  Self.statStamp(from: postContents) == contentsStamp else {
                                return UnverifiedAppEvidence(path: appPath, reason: .identityMismatch, hasIncompleteEvidence: true)
                            }
                        } else if errno == EACCES || errno == EPERM {
                            hasIncompleteEvidence = true
                        } else {
                            return UnverifiedAppEvidence(path: appPath, reason: .identityMismatch, hasIncompleteEvidence: true)
                        }
                    }
                } else if errno != ENOENT {
                    hasIncompleteEvidence = true
                }

                // 2. iOS/iPadOS Wrapper 包：`Wrapper`、`Wrapper/<Unique>.app` 与其 `Info.plist`
                var rawWrapperStat = stat()
                if fstatat(appFD, "Wrapper", &rawWrapperStat, AT_SYMLINK_NOFOLLOW) == 0 {
                    wrapperStamp = Self.statStamp(from: rawWrapperStat)
                    if wrapperStamp == nil {
                        hasIncompleteEvidence = true
                    }
                    if let wrapperIdentity = Self.directDirectoryIdentity(rawWrapperStat) {
                        let wrapperFD = Darwin.openat(appFD, "Wrapper", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                        if wrapperFD >= 0 {
                            defer { _ = Darwin.close(wrapperFD) }
                            var verifiedWrapper = stat()
                            guard Darwin.fstat(wrapperFD, &verifiedWrapper) == 0,
                                  Self.directDirectoryIdentity(verifiedWrapper) == wrapperIdentity else {
                                return UnverifiedAppEvidence(path: appPath, reason: .identityMismatch, hasIncompleteEvidence: true)
                            }
                            switch PosixScopedSignalRoot.inspectWrapperDirectory(fd: wrapperFD) {
                            case .empty:
                                break
                            case let .unique(innerName):
                                wrapperInnerAppName = innerName
                                var innerStat = stat()
                                if fstatat(wrapperFD, innerName, &innerStat, AT_SYMLINK_NOFOLLOW) == 0 {
                                    wrapperInnerAppStamp = Self.statStamp(from: innerStat)
                                    if wrapperInnerAppStamp == nil { hasIncompleteEvidence = true }
                                    if let innerIdentity = Self.directDirectoryIdentity(innerStat) {
                                        let innerFD = Darwin.openat(wrapperFD, innerName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                                        if innerFD >= 0 {
                                            defer { _ = Darwin.close(innerFD) }
                                            var verifiedInner = stat()
                                            guard Darwin.fstat(innerFD, &verifiedInner) == 0,
                                                  Self.directDirectoryIdentity(verifiedInner) == innerIdentity else {
                                                return UnverifiedAppEvidence(path: appPath, reason: .identityMismatch, hasIncompleteEvidence: true)
                                            }
                                            var wrapperPlistStat = stat()
                                            if fstatat(innerFD, "Info.plist", &wrapperPlistStat, AT_SYMLINK_NOFOLLOW) == 0 {
                                                wrapperInfoPlistStamp = Self.statStamp(from: wrapperPlistStat)
                                                if wrapperInfoPlistStamp == nil { hasIncompleteEvidence = true }
                                            } else if errno != ENOENT {
                                                hasIncompleteEvidence = true
                                            }
                                            var postInner = stat()
                                            guard fstatat(wrapperFD, innerName, &postInner, AT_SYMLINK_NOFOLLOW) == 0,
                                                  Self.statStamp(from: postInner) == wrapperInnerAppStamp else {
                                                return UnverifiedAppEvidence(path: appPath, reason: .identityMismatch, hasIncompleteEvidence: true)
                                            }
                                        } else if errno == EACCES || errno == EPERM {
                                            hasIncompleteEvidence = true
                                        } else {
                                            return UnverifiedAppEvidence(path: appPath, reason: .identityMismatch, hasIncompleteEvidence: true)
                                        }
                                    }
                                } else if errno == EACCES || errno == EPERM {
                                    hasIncompleteEvidence = true
                                } else {
                                    return UnverifiedAppEvidence(path: appPath, reason: .identityMismatch, hasIncompleteEvidence: true)
                                }
                            case .ambiguous, .truncated, .systemError:
                                // 多内包歧义、超限截断或读取失败导致无法采集全部内包元数据节点，不得宣称证据完整
                                hasIncompleteEvidence = true
                            }
                            var postWrapper = stat()
                            guard fstatat(appFD, "Wrapper", &postWrapper, AT_SYMLINK_NOFOLLOW) == 0,
                                  Self.statStamp(from: postWrapper) == wrapperStamp else {
                                return UnverifiedAppEvidence(path: appPath, reason: .identityMismatch, hasIncompleteEvidence: true)
                            }
                        } else if errno == EACCES || errno == EPERM {
                            hasIncompleteEvidence = true
                        } else {
                            return UnverifiedAppEvidence(path: appPath, reason: .identityMismatch, hasIncompleteEvidence: true)
                        }
                    }
                } else if errno != ENOENT {
                    hasIncompleteEvidence = true
                }
            } else if errno == EACCES || errno == EPERM {
                // 应用包根目录本身不可读，内部 Contents/Wrapper 身份节点无法取证
                hasIncompleteEvidence = true
            } else {
                return UnverifiedAppEvidence(path: appPath, reason: .identityMismatch, hasIncompleteEvidence: true)
            }
        }

        // 复核入口在采集期间未被并发替换或改写。
        var finalStat = stat()
        guard fstatat(parentFD, name, &finalStat, AT_SYMLINK_NOFOLLOW) == 0,
              Self.statStamp(from: finalStat) == entryStamp else {
            return UnverifiedAppEvidence(path: appPath, reason: .identityMismatch, hasIncompleteEvidence: true)
        }

        return UnverifiedAppEvidence(
            path: appPath,
            reason: reason,
            entryStamp: entryStamp,
            contentsStamp: contentsStamp,
            infoPlistStamp: infoPlistStamp,
            wrapperStamp: wrapperStamp,
            wrapperInnerAppName: wrapperInnerAppName,
            wrapperInnerAppStamp: wrapperInnerAppStamp,
            wrapperInfoPlistStamp: wrapperInfoPlistStamp,
            hasIncompleteEvidence: hasIncompleteEvidence
        )
    }

    /// 判断是否为 `/System/Library/CoreServices` 下受 SIP 保护且不含 `Contents/Info.plist` 的系统内置辅助目录（如 `liquiddetectiond.app`）。
    private static func isIgnorableSystemHelperBundle(
        rootPath: String,
        initial: stat,
        error: SpaceGuardError
    ) -> Bool {
        guard rootPath == "/System/Library/CoreServices",
              initial.st_uid == 0,
              (initial.st_flags & UInt32(SF_RESTRICTED)) != 0 else {
            return false
        }
        if case let .systemCallFailed(operation, _, errnoCode) = error,
           errnoCode == ENOENT,
           (operation == "openat(Contents)" || operation == "openat(Info.plist)") {
            return true
        }
        return false
    }

    private static func directDirectoryIdentity(_ info: stat) -> FileIdentity? {
        guard (info.st_mode & S_IFMT) == S_IFDIR,
              (info.st_flags & UInt32(SF_DATALESS)) == 0,
              info.st_dev != 0,
              info.st_ino != 0 else {
            return nil
        }
        return FileIdentity(
            volumeID: UInt64(UInt32(bitPattern: info.st_dev)),
            fileID: UInt64(info.st_ino)
        )
    }

    /// 仅接受系统限制标志保护的固定浏览器入口，不沿链接读取目标。
    static func isSystemReference(root: String, name: String, info: stat, target: [UInt8]) -> Bool {
        root == "/Applications" && name == "Safari.app" && info.st_uid == 0 &&
            info.st_mode & S_IFMT == S_IFLNK && info.st_flags & UInt32(SF_RESTRICTED) != 0 &&
            target.elementsEqual("../System/Cryptexes/App/System/Applications/Safari.app".utf8)
    }

    private static func verifiedReference(parentFD: Int32, parent: FileIdentity, root: String,
                                          name: String, initial: stat) -> SkippedReference? {
        guard initial.st_dev != 0, UInt64(UInt32(bitPattern: initial.st_dev)) == parent.volumeID,
              initial.st_ino != 0, initial.st_nlink == 1, initial.st_size > 0,
              initial.st_flags & UInt32(SF_DATALESS) == 0 else { return nil }
        let stamp = SkippedReference(parent: parent, name: name, info: initial)
        func unchanged(_ info: stat) -> Bool {
            info.st_dev == initial.st_dev && info.st_uid == initial.st_uid &&
                info.st_nlink == 1 && stamp == SkippedReference(parent: parent, name: name, info: info)
        }
        switch initial.st_mode & S_IFMT {
        case S_IFLNK:
            guard root == "/Applications", name == "Safari.app", initial.st_uid == 0,
                  initial.st_flags & UInt32(SF_RESTRICTED) != 0 else { return nil }
            var bytes = [CChar](repeating: 0, count: 128)
            let count = readlinkat(parentFD, name, &bytes, bytes.count)
            guard count > 0, count < bytes.count,
                  isSystemReference(root: root, name: name, info: initial,
                                    target: bytes.prefix(count).map { UInt8(bitPattern: $0) }) else { return nil }
        case S_IFREG:
            // 仅根据固定 32 字节 FinderInfo 与稳定的非可执行普通文件身份识别 Finder 应用替身。
            // 不读数据分支、不解析书签；标记不是归属证据，更不能作为可移除对象。
            guard initial.st_uid == geteuid(), initial.st_mode & 0o133 == 0 else { return nil }
            let fd = openat(parentFD, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { return nil }
            defer { _ = close(fd) }
            var current = stat()
            guard fstat(fd, &current) == 0, unchanged(current) else { return nil }
            var metadata = [UInt8](repeating: 0, count: 32)
            let length = metadata.withUnsafeMutableBytes {
                fgetxattr(fd, "com.apple.FinderInfo", $0.baseAddress, $0.count, 0, 0)
            }
            // Finder.h: kAppPackageAliasType、Finder 创建者与大端 kIsAlias 必须同时存在。
            guard length == metadata.count, metadata.prefix(8).elementsEqual("fapaMACS".utf8),
                  metadata[8] & 0x80 != 0, fstat(fd, &current) == 0, unchanged(current) else { return nil }
        default:
            return nil
        }
        var final = stat()
        guard fstatat(parentFD, name, &final, AT_SYMLINK_NOFOLLOW) == 0, unchanged(final) else { return nil }
        return stamp
    }

    private static func mapOpenError(_ code: Int32) -> RootIssue.Reason {
        if code == EACCES || code == EPERM {
            return .permissionDenied
        }
        if code == ELOOP || code == ENOTDIR {
            return .symlinkRejected
        }
        return .unreadable
    }
}
