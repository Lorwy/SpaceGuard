import Darwin
import Foundation
import SpaceGuardCore

/// 只枚举 Xcode 标准目录。候选包含本次扫描的完整元数据，不包含文件内容或执行权限。
package struct XcodeCacheInventory: Sendable {
    package struct Row: Identifiable, Sendable {
        package let id = UUID()
        package let path: String
        package let evidence: Evidence?
    }

    package struct Evidence: Sendable, Equatable {
        package let item: OperationManifestItem
        package let parent: FileIdentity
        package let allocated: Int64
        fileprivate let root: FileIdentity
        fileprivate let tree: [Data: Stamp]
    }

    fileprivate struct Stamp: Sendable, Equatable {
        let inode: UInt64
        let mode: mode_t
        let size, blocks: Int64
        let mtime, mnano, ctime, cnano: Int

        init(_ s: stat) {
            inode = s.st_ino
            mode = s.st_mode
            size = s.st_size
            blocks = s.st_blocks
            mtime = s.st_mtimespec.tv_sec
            mnano = s.st_mtimespec.tv_nsec
            ctime = s.st_ctimespec.tv_sec
            cnano = s.st_ctimespec.tv_nsec
        }
    }

    package let home: String
    private let age: TimeInterval
    private var root: String { home + "/Library/Developer/Xcode/DerivedData" }
    private static let flags = O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC | O_RDONLY

    package init() {
        home = FileManager.default.homeDirectoryForCurrentUser.path
        age = 900
    }

    #if DEBUG
    package init?(fixture: URL, age: TimeInterval = 900) {
        let prefix = "/private/tmp/SG471-"
        guard fixture.path.hasPrefix(prefix), UUID(uuidString: String(fixture.path.dropFirst(prefix.count))) != nil,
              age >= 0 else { return nil }
        home = fixture.path
        self.age = age
    }
    #endif

    /// 根读取不全、超预算时不交付任何可执行清单。无关工程目录的内容从不遍历。
    package func scan() throws -> [Row] {
        try DatalessPolicyGuard.withMaterializationDisabled {
            var rows: [Row] = []
            var remaining = 120_000
            let fd = Darwin.open(root, Self.flags)
            guard fd >= 0 else { throw SpaceGuardError.permissionDenied(path: root, errnoCode: errno) }
            defer { _ = Darwin.close(fd) }
            guard let original = Self.directory(fd, path: root) else { throw SpaceGuardError.cancelled }
            var count = 0
            let ok = Self.enumerate(fd) { name, _ in
                count += 1
                guard count <= 2048 else { return false }
                let target: String
                if name == "ModuleCache.noindex" {
                    target = root + "/" + name
                } else if Self.project(name) {
                    var info = stat()
                    guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { return false }
                    target = root + "/" + name + "/Index.noindex"
                    if info.st_mode & S_IFMT == S_IFDIR {
                        guard info.st_dev == original.st_dev, Self.safe(info) else {
                            rows.append(Row(path: target, evidence: nil))
                            return rows.count <= 128
                        }
                        let project = openat(fd, name, Self.flags)
                        if project >= 0 {
                            defer { _ = Darwin.close(project) }
                            if fstatat(project, "Index.noindex", &info, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT {
                                return true
                            }
                        }
                    }
                } else { return true }
                guard rows.count < 128 else { return false }
                let proof = capture(target, rootID: Self.identity(original), itemID: UUID(), remaining: &remaining)
                rows.append(Row(path: target, evidence: proof))
                return remaining > 0
            }
            guard ok, let final = Self.directory(fd, path: root), Stamp(final) == Stamp(original) else {
                throw SpaceGuardError.cancelled
            }
            return rows.sorted { ($0.evidence?.allocated ?? -1) > ($1.evidence?.allocated ?? -1) }
        }
    }

    package func unchanged(_ evidence: Evidence) -> Bool {
        (try? DatalessPolicyGuard.withMaterializationDisabled {
            var remaining = 120_000
            return capture(evidence.item.canonicalPath, rootID: evidence.root,
                           itemID: evidence.item.id, remaining: &remaining) == evidence
        }) == true
    }

    private static func project(_ name: String) -> Bool {
        let pieces = name.split(separator: "-", omittingEmptySubsequences: false)
        guard pieces.count >= 2, let hash = pieces.last, hash.utf8.count == 28,
              hash.utf8.allSatisfy({ (97...122).contains($0) }), !name.hasPrefix("."), !name.hasPrefix("-")
        else { return false }
        return name.utf8.allSatisfy { alphaNumeric($0) || [32, 45, 46, 95].contains($0) }
    }

    private static func identity(_ s: stat) -> FileIdentity {
        FileIdentity(volumeID: UInt64(UInt32(bitPattern: s.st_dev)), fileID: s.st_ino)
    }

    private static func safe(_ s: stat) -> Bool {
        s.st_uid == geteuid() && (s.st_mode & S_IFMT != S_IFREG || s.st_mode & 0o111 == 0) && s.st_size >= 0 && s.st_ino != 0 && s.st_mode & 0o022 == 0 &&
            s.st_flags & UInt32(SF_DATALESS | SF_IMMUTABLE | SF_APPEND | SF_RESTRICTED | UF_IMMUTABLE | UF_APPEND) == 0
    }

    private static func directory(_ fd: Int32, path: String) -> stat? {
        var info = stat()
        var bytes = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fd >= 0, fstat(fd, &info) == 0, safe(info), info.st_mode & S_IFMT == S_IFDIR,
              bytes.withUnsafeMutableBufferPointer({ buffer -> Int32 in
                  guard let base = buffer.baseAddress else { return -1 }
                  return fcntl(fd, F_GETPATH, base)
              }) == 0,
              bytes.prefix(while: { $0 != 0 }).map({ UInt8(bitPattern: $0) }).elementsEqual(path.utf8) else { return nil }
        return info
    }

    private func capture(_ path: String, rootID: FileIdentity, itemID: UUID, remaining: inout Int) -> Evidence? {
        let parentPath = (path as NSString).deletingLastPathComponent
        let rootFD = Darwin.open(root, Self.flags)
        guard rootFD >= 0 else { return nil }
        defer { _ = Darwin.close(rootFD) }
        let parent = Darwin.open(parentPath, Self.flags)
        guard parent >= 0 else { return nil }
        defer { _ = Darwin.close(parent) }
        let fd = Darwin.open(path, Self.flags)
        guard fd >= 0 else { return nil }
        defer { _ = Darwin.close(fd) }
        var fs = statfs()
        guard let base = Self.directory(rootFD, path: root), Self.identity(base) == rootID,
              let folder = Self.directory(parent, path: parentPath), folder.st_dev == base.st_dev,
              faccessat(parent, ".", W_OK | X_OK, 0) == 0,
              let info = Self.directory(fd, path: path), info.st_dev == base.st_dev,
              fstatfs(fd, &fs) == 0, fs.f_flags & UInt32(MNT_LOCAL | MNT_RDONLY) == UInt32(MNT_LOCAL)
        else { return nil }
        var tree = Tree(module: parentPath == root, cutoff: Date().timeIntervalSince1970 - age)
        guard tree.visit(fd, info, path, [], &remaining), tree.files > 0,
              let end = Self.directory(fd, path: path), Stamp(end) == Stamp(info),
              Self.directory(parent, path: parentPath).map(Self.identity) == Self.identity(folder),
              Self.directory(rootFD, path: root).map(Self.identity) == rootID else { return nil }
        let item = OperationManifestItem(id: itemID, identity: Self.identity(info), canonicalPath: path,
            fileType: .directory, logicalBytes: info.st_size,
            modifiedAt: Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9),
            riskLevel: .r3)
        return Evidence(item: item, parent: Self.identity(folder), allocated: tree.bytes, root: rootID, tree: tree.facts)
    }

    private static func enumerate(_ fd: Int32, _ visit: (String, UInt64) -> Bool) -> Bool {
        let copy = dup(fd)
        guard copy >= 0 else { return false }
        guard let stream = fdopendir(copy) else { _ = Darwin.close(copy); return false }
        defer { _ = closedir(stream) }
        while !Task.isCancelled {
            errno = 0
            guard let entry = readdir(stream) else { return errno == 0 }
            let raw = entry.pointee
            guard let name = withUnsafeBytes(of: raw.d_name, {
                String(bytes: $0.prefix(Int(raw.d_namlen)), encoding: .utf8)
            }) else { return false }
            if name != ".", name != "..", !visit(name, raw.d_ino) { return false }
        }
        return false
    }

    private static func alphaNumeric(_ byte: UInt8) -> Bool {
        (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
    }

    /// 只接受已知模块产物和 v5 索引记录的目录形状。未知后代使整个候选不可选。
    private struct Tree {
        let module: Bool
        let cutoff: Double
        let deny = HardcodedDenylist()
        var facts: [Data: Stamp] = [:]
        var bytes: Int64 = 0
        var files = 0

        func allowed(_ segments: [String], directory: Bool) -> Bool {
            guard let name = segments.last, !name.hasPrefix("."),
                  name.utf8.allSatisfy({ alphaNumeric($0) || [45, 46, 95].contains($0) }),
                  !["SourcePackages", "checkouts", "Archives", "Settings", "Pods"].contains(name)
            else { return false }
            func hash(_ word: String) -> Bool {
                word.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) }
            }
            if module {
                if directory { return segments.count == 1 && (6...32).contains(name.count) && hash(name) }
                if segments.count == 1 && name == "Session.modulevalidation" { return true }
                guard name.hasSuffix(".pcm") || name.hasSuffix(".swiftmodule"),
                      let dot = name.lastIndex(of: "."), let dash = name[..<dot].lastIndex(of: "-"),
                      dash != name.startIndex else { return false }
                let suffix = name[name.index(after: dash)..<dot]
                return (6...32).contains(suffix.count) && hash(String(suffix))
            }
            switch segments.count {
            case 1: return directory && name == "DataStore"
            case 2: return directory && name == "v5"
            case 3: return directory && ["records", "units"].contains(name)
            case 4 where segments[2] == "records": return directory && name.count == 2 && hash(name)
            case 4, 5:
                guard !directory, let dash = name.lastIndex(of: "-"), dash != name.startIndex else { return false }
                let suffix = name[name.index(after: dash)...]
                guard (6...32).contains(suffix.count), hash(String(suffix)) else { return false }
                return segments.count == 4 || name.hasSuffix(segments[3])
            default: return false
            }
        }

        mutating func record(_ s: stat, _ path: String, _ remaining: inout Int) -> Bool {
            guard remaining > 0, safe(s), s.st_blocks >= 0, s.st_blocks <= (Int64.max - bytes) / 512,
                  Double(s.st_mtimespec.tv_sec) + Double(s.st_mtimespec.tv_nsec) / 1e9 <= cutoff,
                  Double(s.st_ctimespec.tv_sec) + Double(s.st_ctimespec.tv_nsec) / 1e9 <= cutoff,
                  !deny.isBlocked(path: path, isDirectory: s.st_mode & S_IFMT == S_IFDIR) else { return false }
            remaining -= 1
            facts[Data(path.utf8)] = Stamp(s)
            bytes += s.st_blocks * 512
            return true
        }

        mutating func visit(_ fd: Int32, _ initial: stat, _ path: String, _ segments: [String],
                            _ remaining: inout Int) -> Bool {
            guard record(initial, path, &remaining) else { return false }
            var live = stat()
            return enumerate(fd) { name, inode in
                let key = path + "/" + name
                let parts = segments + [name]
                var s = stat()
                guard key.utf8.count < Int(MAXPATHLEN), fstatat(fd, name, &s, AT_SYMLINK_NOFOLLOW) == 0,
                      s.st_dev == initial.st_dev, s.st_ino == inode, safe(s) else { return false }
                if s.st_mode & S_IFMT == S_IFREG {
                    guard s.st_nlink == 1, allowed(parts, directory: false), record(s, key, &remaining) else { return false }
                    files += 1
                    return true
                }
                guard s.st_mode & S_IFMT == S_IFDIR, allowed(parts, directory: true) else { return false }
                let child = openat(fd, name, flags)
                guard child >= 0 else { return false }
                defer { _ = Darwin.close(child) }
                guard fstat(child, &live) == 0, live.st_dev == s.st_dev, Stamp(live) == Stamp(s) else { return false }
                return visit(child, s, key, parts, &remaining)
            } && fstat(fd, &live) == 0 && Stamp(live) == Stamp(initial)
        }
    }
}
