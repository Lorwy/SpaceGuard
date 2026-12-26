import Darwin
import Foundation
import SpaceGuardCore

/// 单次遍历的栈内状态；每层只保留一个打开的目录，不把全树文件装进内存。
final class VolumeWalker {
    private let target: VolumeScanTarget
    private let depth: Int
    private let limit: Int
    private let progress: @Sendable (Int) -> Void
    private var parents = [0]
    private var linked: [UInt64: (owner: Int, bytes: Int64)] = [:]
    private var pathBytes = 0
    private var stopped = false
    private var exhausted = false
    /// 条目、路径或硬链接表用尽会截断整次遍历；单支触及递归上限只影响该支及祖先的完整性。
    var hasTruncatedDetails: Bool { exhausted || stopped }
    private var exclusions: Set<FileIdentity> = []
    private(set) var rows: [VolumeScanRow]
    private(set) var boundaries: [VolumeScanBoundary: Int] = [:]
    private(set) var visited = 0

    init(target: VolumeScanTarget, depth: Int, limit: Int, progress: @escaping @Sendable (Int) -> Void) {
        self.target = target
        self.depth = depth
        self.limit = limit
        self.progress = progress
        rows = [.init(relativePath: "", identity: target.rootIdentity, kind: .directory, allocatedBytes: 0)]
    }

    func run(_ fd: Int32) throws {
        if target.rootPath == VolumeScanTarget.startupData,
           let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            for name in ["SpaceGuard-GrowthHistory", "SpaceGuard-DiskDepthHistory"] {
                let directory = Darwin.open(support.appendingPathComponent(name, isDirectory: true).path,
                                            O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
                if directory >= 0 {
                    var info = stat()
                    if fstat(directory, &info) == 0 { exclusions.insert(VolumeScanTarget.identity(info)) }
                    _ = Darwin.close(directory)
                }
            }
        }
        try visit(fd, level: 0, owner: 0)
        for i in rows.indices.reversed() where i > 0 {
            let parent = parents[i]
            add(rows[i].observedBytes, to: parent)
            if rows[i].allocatedBytes == nil { rows[parent].allocatedBytes = nil }
        }
        progress(visited)
    }

    private func skip(_ reason: VolumeScanBoundary, _ owner: Int, incomplete: Bool = true) {
        boundaries[reason, default: 0] += 1
        if incomplete { rows[owner].allocatedBytes = nil }
    }

    private func failed(_ code: Int32, _ owner: Int) {
        skip(code == EPERM || code == EACCES ? .denied : .io, owner)
    }

    private func add(_ delta: Int64, to index: Int) {
        let (value, overflow) = rows[index].observedBytes.addingReportingOverflow(delta)
        guard !overflow, value >= 0 else { skip(.io, index); return }
        rows[index].observedBytes = value
        if rows[index].allocatedBytes != nil { rows[index].allocatedBytes = value }
    }

    /// 多个名字仅最小相对路径所属的展示节点计量一次，避免枚举顺序影响目录间分配。
    private func account(_ info: stat, owner: Int) {
        let (amount, overflow) = Int64(info.st_blocks).multipliedReportingOverflow(by: 512)
        guard !overflow, amount >= 0 else { skip(.io, owner); return }
        if info.st_nlink > 1 {
            let key = UInt64(info.st_ino)
            if let previous = linked[key] {
                guard previous.bytes == amount else {
                    skip(.changed, owner)
                    rows[previous.owner].allocatedBytes = nil
                    return
                }
                guard rows[owner].relativePath.utf8.lexicographicallyPrecedes(
                    rows[previous.owner].relativePath.utf8
                ) else { return }
                add(-amount, to: previous.owner)
            } else if linked.count >= 500_000 {
                stopped = true
                skip(.budget, owner)
                return
            }
            linked[key] = (owner, amount)
        }
        add(amount, to: owner)
    }

    private func visit(_ fd: Int32, level: Int, owner: Int) throws {
        // 为调试构建的工作线程保留系统调用栈；极深树显示覆盖缺口，不截成零。
        if level >= 48 { skip(.budget, owner); return }
        let copy = dup(fd)
        guard copy >= 0 else { failed(errno, owner); return }
        guard let stream = fdopendir(copy) else {
            let code = errno
            _ = Darwin.close(copy)
            failed(code, owner)
            return
        }
        defer { _ = closedir(stream) }
        var before = stat()
        guard fstat(fd, &before) == 0 else { failed(errno, owner); return }
        while !stopped {
            guard !Task.isCancelled else { throw SpaceGuardError.cancelled }
            errno = 0
            guard let entry = readdir(stream) else {
                if errno != 0 { failed(errno, owner) }
                break
            }
            let length = Int(entry.pointee.d_namlen)
            let name = withUnsafeBytes(of: &entry.pointee.d_name) {
                String(bytes: $0.prefix(length), encoding: .utf8)
            }
            guard let name, !name.isEmpty, !name.utf8.contains(0), !name.contains("/") else {
                skip(.io, owner)
                continue
            }
            if name == "." || name == ".." { continue }
            visited += 1
            if visited.isMultiple(of: 4096) { progress(visited) }
            try child(fd, name: name, level: level + 1, owner: owner)
        }
        var after = stat()
        if stopped || fstat(fd, &after) != 0 ||
            before.st_mtimespec.tv_sec != after.st_mtimespec.tv_sec ||
            before.st_mtimespec.tv_nsec != after.st_mtimespec.tv_nsec {
            skip(.changed, owner)
        }
    }

    private func child(_ fd: Int32, name: String, level: Int, owner: Int) throws {
        var info = stat()
        guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { failed(errno, owner); return }
        let identity = VolumeScanTarget.identity(info)
        guard identity.volumeID == target.rootIdentity.volumeID else { skip(.otherVolume, owner); return }
        guard info.st_flags & UInt32(SF_DATALESS) == 0 else { skip(.offline, owner); return }
        let kind: VolumeScanRow.Kind
        switch info.st_mode & S_IFMT {
        case S_IFREG: kind = .file
        case S_IFDIR: kind = .directory
        case S_IFLNK: skip(.link, owner, incomplete: false); return
        default: skip(.special, owner, incomplete: false); return
        }
        if exclusions.contains(identity) { skip(.history, owner, incomplete: false); return }
        var index = owner
        if level <= depth {
            let path = level == 1 ? name : rows[owner].relativePath + "/" + name
            if exhausted || rows.count >= limit || pathBytes + path.utf8.count > 16 * 1_024 * 1_024 {
                // 继续扫描并保留已观测下限，不让明细条数限制伪装成完整快照。
                exhausted = true
                skip(.budget, owner)
            } else {
                pathBytes += path.utf8.count
                index = rows.count
                rows.append(.init(relativePath: path, identity: identity, kind: kind, allocatedBytes: 0))
                parents.append(owner)
            }
        }
        if kind == .file { account(info, owner: index); return }
        let child = openat(fd, name, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard child >= 0 else { failed(errno, index); return }
        defer { _ = Darwin.close(child) }
        var opened = stat()
        guard fstat(child, &opened) == 0, VolumeScanTarget.identity(opened) == identity,
              opened.st_flags & UInt32(SF_DATALESS) == 0 else {
            skip(.changed, index)
            return
        }
        let start = rows.count
        try visit(child, level: level, owner: index)
        var current = stat()
        if fstatat(fd, name, &current, AT_SYMLINK_NOFOLLOW) != 0 ||
            VolumeScanTarget.identity(current) != identity {
            skip(.changed, index)
            for i in start..<rows.count { rows[i].allocatedBytes = nil }
        }
    }
}
