import Darwin
import Foundation
import SpaceGuardCore

/// 仅保留卷根到所选目录的身份链。下钻的占用按本次子树去重，不等于历史增量。
public struct VolumeDrill: Sendable {
    public struct Page: Sendable {
        public let route: VolumeDrill
        /// 仅本层名称，不含祖先前缀。
        public let children: [VolumeScanRow]
        public let boundaries: [VolumeScanBoundary: Int]
        public let complete: Bool

        /// 只接受本次实际列出的子目录；重新枚举时仍会逐级核验。
        public func entering(_ child: VolumeScanRow) throws -> VolumeDrill {
            guard child.kind == .directory, children.contains(where: {
                $0.identity == child.identity && $0.kind == .directory &&
                    $0.relativePath.utf8.elementsEqual(child.relativePath.utf8)
            }) else { throw VolumeDrill.changed }
            var next = route
            next.chain.append(child)
            return next
        }
    }

    private static var changed: SpaceGuardError {
        .toctouMismatch(path: "", reason: "Directory lineage unavailable or changed")
    }

    private let target: VolumeScanTarget
    private var chain: [VolumeScanRow]
    public var names: [String] { chain.map(\.relativePath) }

    /// 从同一次报告提取祖先链，不能靠大小写不敏感查找或当前目录反推旧身份。
    public init(target: VolumeScanTarget, row: VolumeScanRow, rows: [VolumeScanRow]) throws {
        guard target.volumeUUID != nil, row.kind == .directory, !row.relativePath.isEmpty,
              row.relativePath.utf8.count <= 16_384 else { throw Self.changed }
        let components = row.relativePath.utf8.split(separator: 47, omittingEmptySubsequences: false)
        guard VolumeScan.depths.contains(components.count) else { throw Self.changed }
        var prefixes = [Data()]
        var names = [String]()
        for component in components {
            let name = String(decoding: component, as: UTF8.self)
            guard !component.isEmpty, !component.contains(0), name != ".", name != ".." else {
                throw Self.changed
            }
            names.append(name)
            prefixes.append(Data(names.joined(separator: "/").utf8))
        }
        let expected = Set(prefixes)
        var found = [Data: FileIdentity]()
        for candidate in rows {
            if Task.isCancelled { throw SpaceGuardError.cancelled }
            let key = Data(candidate.relativePath.utf8)
            guard expected.contains(key) else { continue }
            guard candidate.kind == .directory, candidate.identity.volumeID == target.rootIdentity.volumeID,
                  found.updateValue(candidate.identity, forKey: key) == nil else { throw Self.changed }
        }
        guard found[Data()] == target.rootIdentity, found[Data(row.relativePath.utf8)] == row.identity else {
            throw Self.changed
        }
        self.target = target
        chain = try names.enumerated().map { index, name in
            guard let id = found[prefixes[index + 1]] else { throw Self.changed }
            return VolumeScanRow(relativePath: name, identity: id, kind: .directory, allocatedBytes: nil)
        }
    }

    public func returning(to depth: Int) -> VolumeDrill? {
        guard depth > 0, depth <= chain.count else { return nil }
        var previous = self
        previous.chain = Array(chain.prefix(depth))
        return previous
    }

    /// 同步执行，必须离开主线程；结束前从挂载点重新打开整条链。
    public func read() throws -> Page {
        try measure(requireMount: true)
    }

    func measure(requireMount: Bool, afterWalk: () throws -> Void = {}) throws -> Page {
        try DatalessPolicyGuard.withMaterializationDisabled {
            // 保留原卷锚点，让现有遍历器按卷内身份排除私有历史库。
            // 内部根行只用于汇总覆盖，绝不作为所选目录的身份返回。
            let walker = VolumeWalker(target: target, depth: 1, limit: 200_000, progress: { _ in })
            try withDirectory(requireMount: requireMount) { try walker.run($0) }
            try afterWalk()
            let children = walker.rows.dropFirst().sorted { lhs, rhs in
                let a = lhs.allocatedBytes ?? lhs.observedBytes
                let b = rhs.allocatedBytes ?? rhs.observedBytes
                if a != b { return a > b }
                return lhs.relativePath.utf8.lexicographicallyPrecedes(rhs.relativePath.utf8)
            }
            guard !Task.isCancelled else { throw SpaceGuardError.cancelled }
            try withDirectory(requireMount: requireMount) { _ in }
            return Page(route: self, children: children, boundaries: walker.boundaries,
                        complete: walker.rows.first?.allocatedBytes != nil)
        }
    }

    private func withDirectory(requireMount: Bool, _ body: (Int32) throws -> Void) throws {
        try VolumeScanTarget.withRoot(target.rootPath, requireMount: requireMount) { root, current in
            guard current == target else { throw Self.changed }
            let exclusions = try historyIDs(requireMount: requireMount)
            var fd = root
            defer { if fd != root { _ = Darwin.close(fd) } }
            for part in chain {
                guard !Task.isCancelled else { throw SpaceGuardError.cancelled }
                let name = part.relativePath
                var info = stat()
                guard !exclusions.contains(part.identity),
                      fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                      matches(info, part), try exactName(name, in: fd) else { throw Self.changed }
                let next = openat(fd, name, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
                guard next >= 0 else { throw VolumeScanTarget.failure("openat", name, errno) }
                if fd != root { _ = Darwin.close(fd) }
                fd = next
                guard fstat(fd, &info) == 0, matches(info, part) else { throw Self.changed }
            }
            try body(fd)
        }
    }

    private func matches(_ info: stat, _ part: VolumeScanRow) -> Bool {
        info.st_mode & S_IFMT == S_IFDIR && info.st_flags & UInt32(SF_DATALESS) == 0 &&
            VolumeScanTarget.identity(info) == part.identity && part.identity.volumeID == target.rootIdentity.volumeID
    }

    /// APFS 可能接受仅大小写或规范化不同的名称；只认父目录实际返回的字节。
    private func exactName(_ name: String, in parent: Int32) throws -> Bool {
        let copy = dup(parent)
        guard copy >= 0 else { throw VolumeScanTarget.failure("dup", name, errno) }
        guard let stream = fdopendir(copy) else {
            let code = errno
            _ = Darwin.close(copy)
            throw VolumeScanTarget.failure("fdopendir", name, code)
        }
        defer { _ = closedir(stream) }
        while let entry = readdir(stream) {
            guard !Task.isCancelled else { throw SpaceGuardError.cancelled }
            let count = Int(entry.pointee.d_namlen)
            if withUnsafeBytes(of: &entry.pointee.d_name, { $0.prefix(count).elementsEqual(name.utf8) }) {
                return true
            }
        }
        return false
    }

    /// 直接打开历史路径的后代也须拒绝，不只在枚举子树时跳过。
    private func historyIDs(requireMount: Bool) throws -> Set<FileIdentity> {
        guard let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            throw Self.changed
        }
        var ids = Set<FileIdentity>()
        for name in ["SpaceGuard-GrowthHistory", "SpaceGuard-DiskDepthHistory"] {
            let path = support.appendingPathComponent(name).path
            let fd = Darwin.open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
            if fd < 0 {
                if errno == ENOENT { continue }
                throw Self.changed
            }
            defer { _ = Darwin.close(fd) }
            var info = stat()
            guard fstat(fd, &info) == 0 else { throw Self.changed }
            let identity = VolumeScanTarget.identity(info)
            // 既有遍历器仅在启动数据卷排除这两处；迁移主目录后拒绝在该外置卷误扫私库。
            if requireMount, identity.volumeID == target.rootIdentity.volumeID,
               target.rootPath != VolumeScanTarget.startupData {
                throw Self.changed
            }
            ids.insert(identity)
        }
        return ids
    }
}
