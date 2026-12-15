import Darwin
import Foundation
import SpaceGuardCore

/// 只记录这次选中的精确目录及其元数据。不是归属判定，也不是删除授权。
package struct ManualCacheEvidence: Sendable, Equatable {
    package let installation: AppInstallationKey
    package let parent: FileIdentity
    package let identity: FileIdentity
    package let path: String
    package let bytes: Int64
    package let modifiedAt: Date
    package let allocatedBytes: Int64?
    private let tree: [Data: Stamp]

    private struct Stamp: Sendable, Equatable {
        let inode: UInt64
        let mode: mode_t
        let bytes: Int64
        let seconds: Int
        let nanos: Int
        let changeSeconds: Int
        let changeNanos: Int

        init(_ info: stat) {
            inode = info.st_ino
            mode = info.st_mode
            bytes = info.st_size
            seconds = info.st_mtimespec.tv_sec
            nanos = info.st_mtimespec.tv_nsec
            changeSeconds = info.st_ctimespec.tv_sec
            changeNanos = info.st_ctimespec.tv_nsec
        }
    }

    /// 占用只用于展示；事务复核继续使用原有身份和目录树证据。
    package static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.installation == rhs.installation && lhs.parent == rhs.parent && lhs.identity == rhs.identity
            && lhs.path == rhs.path && lhs.bytes == rhs.bytes && lhs.modifiedAt == rhs.modifiedAt && lhs.tree == rhs.tree
    }

    /// 仅在探针已固定父、子目录句柄并验证名称后调用。禁止读文件内容。
    init?(installation: AppInstallationKey, parent: FileIdentity, identity: FileIdentity,
          path: String, parentFD: Int32, childFD: Int32, denylist: HardcodedDenylist) {
        var root = stat()
        var container = stat()
        var volume = statfs()
        let id = installation.bundleID.lowercased()
        guard !id.hasPrefix("com.apple."), !id.hasPrefix("group."), !id.hasSuffix(".app"),
              !id.contains(".shared."), !id.hasSuffix(".shared"),
              fstat(parentFD, &container) == 0, container.st_uid == geteuid(), container.st_mode & 0o022 == 0,
              faccessat(parentFD, ".", W_OK | X_OK, 0) == 0,
              fstat(childFD, &root) == 0, root.st_ino == identity.fileID,
              fstatfs(childFD, &volume) == 0, volume.f_flags & UInt32(MNT_RDONLY) == 0 else { return nil }
        var entries = [Data: Stamp]()
        var diskUsage: Int64? = 0
        guard Self.collect(fd: childFD, initial: root, path: path, depth: 0, denylist: denylist,
                           entries: &entries, diskUsage: &diskUsage)
        else { return nil }
        self.installation = installation
        self.parent = parent
        self.identity = identity
        self.path = path
        bytes = root.st_size
        modifiedAt = Date(timeIntervalSince1970: Double(root.st_mtimespec.tv_sec) + Double(root.st_mtimespec.tv_nsec) / 1e9)
        tree = entries
        allocatedBytes = diskUsage
    }

    private static func allowed(_ item: stat) -> Bool {
        let unsafeFlags = UInt32(SF_DATALESS | SF_RESTRICTED | SF_IMMUTABLE | SF_APPEND | UF_IMMUTABLE | UF_APPEND)
        return item.st_uid == geteuid() && item.st_mode & 0o022 == 0 && item.st_flags & unsafeFlags == 0 &&
            item.st_ino != 0 && item.st_size >= 0
    }

    /// 未识别的文件、数据库、用户文档、隐藏目录、链接和越界均整项拒绝，不挑子路径继续移动。
    private static func cacheName(_ name: String, directory: Bool) -> Bool {
        guard !name.hasPrefix("."), name.utf8.allSatisfy({
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45, 46, 95].contains($0)
        }) else { return false }
        let key = name.lowercased()
        guard !["message", "account", "password", "keychain", "credential", "token", "shared", "cookie", "history", "chat"].contains(where: { key.contains($0) }) else { return false }
        let hex = key.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
        if directory {
            return ["cache", "caches", "tmp", "tmp_cache", "thumb_cache", "thumbnails", "fs_cached_data"].contains(key)
                || (hex && key.utf8.count <= 64)
        }
        return (hex && [32, 40, 64].contains(key.utf8.count)) ||
            (key.split(separator: ".", omittingEmptySubsequences: false).count == 2 && (key.hasSuffix(".cache") || key.hasSuffix(".tmp")))
    }

    private static func addDiskUsage(_ blocks: Int64, to bytes: inout Int64?) {
        guard let current = bytes, blocks >= 0, blocks <= (Int64.max - current) / 512 else {
            bytes = nil
            return
        }
        bytes = current + blocks * 512
    }

    private static func collect(fd: Int32, initial: stat, path: String, depth: Int, denylist: HardcodedDenylist,
                                entries: inout [Data: Stamp], diskUsage: inout Int64?) -> Bool {
        guard !Task.isCancelled, depth <= 12, entries.count < 4096, allowed(initial),
              !denylist.isBlocked(path: path) else { return false }
        var current = stat()
        guard fstat(fd, &current) == 0, current.st_dev == initial.st_dev, Stamp(current) == Stamp(initial)
        else { return false }
        entries[Data(path.utf8)] = Stamp(initial)
        addDiskUsage(initial.st_blocks, to: &diskUsage)
        let duplicate = dup(fd)
        guard duplicate >= 0 else { return false }
        guard let stream = fdopendir(duplicate) else { _ = Darwin.close(duplicate); return false }
        defer { _ = closedir(stream) }
        while !Task.isCancelled {
            errno = 0
            guard let entry = readdir(stream) else {
                return errno == 0 && fstat(fd, &current) == 0 && Stamp(current) == Stamp(initial)
            }
            let name = withUnsafeBytes(of: entry.pointee.d_name) {
                String(decoding: $0.prefix(Int(entry.pointee.d_namlen)), as: UTF8.self)
            }
            if name == "." || name == ".." { continue }
            let childPath = path + "/" + name
            var item = stat()
            guard entries.count < 4096, childPath.utf8.count < Int(MAXPATHLEN),
                  fstatat(fd, name, &item, AT_SYMLINK_NOFOLLOW) == 0,
                  item.st_dev == initial.st_dev, item.st_ino == entry.pointee.d_ino,
                  allowed(item), !denylist.isBlocked(path: childPath) else { return false }
            let directory = item.st_mode & S_IFMT == S_IFDIR
            guard cacheName(name, directory: directory) else { return false }
            if directory {
                let child = openat(fd, name, O_NOFOLLOW | O_DIRECTORY | O_RDONLY | O_CLOEXEC)
                guard child >= 0 else { return false }
                defer { _ = Darwin.close(child) }
                guard collect(fd: child, initial: item, path: childPath, depth: depth + 1,
                              denylist: denylist, entries: &entries, diskUsage: &diskUsage) else { return false }
            } else {
                guard item.st_mode & S_IFMT == S_IFREG, item.st_nlink == 1, item.st_mode & 0o111 == 0 else { return false }
                entries[Data(childPath.utf8)] = Stamp(item)
                addDiskUsage(item.st_blocks, to: &diskUsage)
            }
        }
        return false
    }
}
