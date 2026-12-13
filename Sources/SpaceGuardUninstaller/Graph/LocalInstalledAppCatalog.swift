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

    /// 一次只读扫描的完整结果快照。
    package struct Snapshot: Sendable, Equatable {
        package let apps: [Entry]
        package let skippedCount: Int
        package let rootIssues: [RootIssue]
        package let scannedRoots: [String]
        package let wasTruncated: Bool

        package init(
            apps: [Entry],
            skippedCount: Int,
            rootIssues: [RootIssue],
            scannedRoots: [String],
            wasTruncated: Bool
        ) {
            self.apps = apps
            self.skippedCount = skippedCount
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

    /// 执行一次受限、无跟随的本机应用列表只读扫描。
    package func scan() -> Snapshot {
        var entries: [Entry] = []
        var seenPaths = Set<Data>()
        var seenRootIdentities = Set<FileIdentity>()
        var skippedCount = 0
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
                    guard name.count > 4, name.lowercased().hasSuffix(".app") else {
                        continue
                    }
                    if visitedInRoot >= maxEntriesPerRoot {
                        wasTruncated = true
                        rootIssues.append(RootIssue(rootPath: normalizedRoot, reason: .truncated))
                        break
                    }
                    visitedInRoot += 1

                    guard let entryIdentity = Self.verifyDirectChildAppDirectory(parentFD: rootFD, name: name) else {
                        skippedCount += 1
                        continue
                    }

                    let appPath = normalizedRoot + "/" + name
                    let pathKey = Data(appPath.utf8)
                    guard !seenPaths.contains(pathKey) else {
                        continue
                    }

                    let appURL = URL(fileURLWithPath: appPath, isDirectory: true)
                    guard let observed = try? PosixScopedSignalRoot.observeSelectedLocalApp(at: appURL) else {
                        skippedCount += 1
                        continue
                    }
                    // 核对 fstatat 观察到的目录身份与句柄绑定读取结果完全一致，防替换竞态。
                    guard observed.installation.isValid,
                          observed.installation.volumeID == entryIdentity.volumeID,
                          observed.installation.fileID == entryIdentity.fileID else {
                        skippedCount += 1
                        continue
                    }

                    seenPaths.insert(pathKey)
                    entries.append(
                        Entry(
                            path: appPath,
                            rootPath: normalizedRoot,
                            info: observed.info,
                            installation: observed.installation
                        )
                    )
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

    private static func verifyDirectChildAppDirectory(parentFD: Int32, name: String) -> FileIdentity? {
        var info = stat()
        guard Darwin.fstatat(parentFD, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            return nil
        }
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
