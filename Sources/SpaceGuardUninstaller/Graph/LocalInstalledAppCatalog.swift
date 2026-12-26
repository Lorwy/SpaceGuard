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
        package var hasUnverifiedSkips: Bool { skippedCount != skippedReferences.count }
        package let rootIssues: [RootIssue]
        package let scannedRoots: [String]
        package let wasTruncated: Bool

        package init(
            apps: [Entry],
            skippedCount: Int,
            skippedReferences: Set<SkippedReference> = [],
            rootIssues: [RootIssue],
            scannedRoots: [String],
            wasTruncated: Bool
        ) {
            self.apps = apps
            self.skippedCount = skippedCount
            self.skippedReferences = skippedReferences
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

    /// 只读核实单个独立 `.app` 包（例如从 `/private/tmp` 或自定义目录运行的当前应用或便携软件）。
    /// 跳过系统路径、嵌套在其他 `.app/Contents/` 内的 Helper，以及符号链接/云占位。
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
        // 排除嵌套在其他 .app/Contents/ 内的 Helper / XPC / Framework 应用
        if lowered.contains(".app/contents/") || lowered.contains(".app/frameworks/") {
            return nil
        }
        if !allowSystemBundle && (lowered.hasPrefix("/system/") || lowered.hasPrefix("/library/")) {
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

    /// 执行一次受限、无跟随的本机应用列表只读扫描。
    package func scan() -> Snapshot {
        var entries: [Entry] = []
        var seenPaths = Set<Data>()
        var seenRootIdentities = Set<FileIdentity>()
        var skippedCount = 0
        var skippedReferences = Set<SkippedReference>()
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
                        Self.inspectAppCandidate(
                            name: name,
                            parentFD: rootFD,
                            parentIdentity: rootIdentity,
                            parentPath: normalizedRoot,
                            rootPath: normalizedRoot,
                            seenPaths: &seenPaths,
                            entries: &entries,
                            skippedCount: &skippedCount,
                            skippedReferences: &skippedReferences
                        )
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
                        Self.inspectAppCandidate(
                            name: subName,
                            parentFD: subFD,
                            parentIdentity: subIdentity,
                            parentPath: subPath,
                            rootPath: normalizedRoot,
                            seenPaths: &seenPaths,
                            entries: &entries,
                            skippedCount: &skippedCount,
                            skippedReferences: &skippedReferences
                        )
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
        skippedReferences: inout Set<SkippedReference>
    ) {
        var initial = stat()
        guard fstatat(parentFD, name, &initial, AT_SYMLINK_NOFOLLOW) == 0 else {
            skippedCount += 1
            return
        }
        guard let entryIdentity = Self.directDirectoryIdentity(initial) else {
            skippedCount += 1
            if parentPath == rootPath,
               let reference = Self.verifiedReference(parentFD: parentFD, parent: parentIdentity,
                                                      root: rootPath, name: name, initial: initial) {
                skippedReferences.insert(reference)
            }
            return
        }

        let appPath = parentPath + "/" + name
        let pathKey = Data(appPath.utf8)
        guard !seenPaths.contains(pathKey) else {
            return
        }

        let appURL = URL(fileURLWithPath: appPath, isDirectory: true)
        guard let observed = try? PosixScopedSignalRoot.observeSelectedLocalApp(at: appURL) else {
            skippedCount += 1
            return
        }
        // 核对 fstatat 观察到的目录身份与句柄绑定读取结果完全一致，防替换竞态。
        guard observed.installation.isValid,
              observed.installation.volumeID == entryIdentity.volumeID,
              observed.installation.fileID == entryIdentity.fileID else {
            skippedCount += 1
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
