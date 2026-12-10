import Darwin
import Foundation
import SpaceGuardCore

/// 已通过 `realpath` + `open(O_DIRECTORY | O_NOFOLLOW)` + `fstat` 锚定的作用域根目录身份。
private struct PosixScopedRootAnchor: Sendable {
    let canonicalPath: String
    let rawLexicalPath: String
    let identity: FileIdentity
}

/// 工作根与隔离回收根的双重物理锚定及无跟随（`O_NOFOLLOW`）目录遍历辅助。
private struct PosixScopedRoots: Sendable {
    let working: PosixScopedRootAnchor
    let trash: PosixScopedRootAnchor
    let denylist: HardcodedDenylist

    init(
        workingRootURL: URL,
        trashRootURL: URL,
        denylist: HardcodedDenylist
    ) throws {
        self.denylist = denylist
        let workingAnchor = try Self.anchorDirectory(url: workingRootURL, role: "工作根", denylist: denylist)
        let trashAnchor = try Self.anchorDirectory(url: trashRootURL, role: "隔离回收根", denylist: denylist)

        guard workingAnchor.identity.volumeID == trashAnchor.identity.volumeID else {
            throw SpaceGuardError.toctouMismatch(
                path: trashAnchor.canonicalPath,
                reason: "工作根与隔离回收根必须位于同一物理卷"
            )
        }
        guard workingAnchor.canonicalPath != trashAnchor.canonicalPath,
              workingAnchor.identity != trashAnchor.identity else {
            throw SpaceGuardError.toctouMismatch(
                path: trashAnchor.canonicalPath,
                reason: "工作根与隔离回收根不能指向同一目录"
            )
        }
        guard !Self.isSameOrDescendant(trashAnchor.canonicalPath, of: workingAnchor.canonicalPath),
              !Self.isSameOrDescendant(workingAnchor.canonicalPath, of: trashAnchor.canonicalPath) else {
            throw SpaceGuardError.toctouMismatch(
                path: trashAnchor.canonicalPath,
                reason: "工作根与隔离回收根禁止互相包含或嵌套"
            )
        }

        self.working = workingAnchor
        self.trash = trashAnchor
    }

    func openWorkingRootFD() throws -> Int32 {
        try openAnchoredRootFD(working)
    }

    func openTrashRootFD() throws -> Int32 {
        try openAnchoredRootFD(trash)
    }

    /// 按锚定根目录重新打开目录句柄并校验 `(volumeID, fileID)` 未被替换。
    func openAnchoredRootFD(_ anchor: PosixScopedRootAnchor) throws -> Int32 {
        errno = 0
        let fd = open(anchor.canonicalPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard fd >= 0 else {
            throw Self.mapPosixError(errno, operation: "open(root)", path: anchor.canonicalPath)
        }

        var st = stat()
        errno = 0
        guard fstat(fd, &st) == 0 else {
            let err = errno
            close(fd)
            throw Self.mapPosixError(err, operation: "fstat(root)", path: anchor.canonicalPath)
        }

        let currentIdentity = PosixReadOnlyTargetProbe.fileIdentity(from: st)
        guard currentIdentity == anchor.identity else {
            close(fd)
            throw SpaceGuardError.toctouMismatch(
                path: anchor.canonicalPath,
                reason: "锚定根目录身份已发生变化，拒绝继续操作"
            )
        }
        return fd
    }

    /// 从锚定根目录出发逐段 `openat(..., O_DIRECTORY | O_NOFOLLOW)` 打开目标的直接父目录句柄并返回末端文件名。
    /// 全程禁止符号链接跟随、禁止 `..` 逃逸、禁止跨挂载点。
    func openParentDirectoryNoFollow(
        under anchor: PosixScopedRootAnchor,
        targetPath: String,
        conflictAsRestoreConflict: Bool,
        conflictTrashPath: String = ""
    ) throws -> (parentFD: Int32, leafName: String) {
        let segments = try relativeSegments(under: anchor, targetPath: targetPath)
        guard let leafName = segments.last else {
            throw SpaceGuardError.toctouMismatch(
                path: targetPath,
                reason: "目标路径缺少末端文件名，拒绝操作根目录本身"
            )
        }

        var currentFD = try openAnchoredRootFD(anchor)
        for segment in segments.dropLast() {
            errno = 0
            let nextFD = openat(currentFD, segment, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
            let openErr = errno
            close(currentFD)
            guard nextFD >= 0 else {
                if conflictAsRestoreConflict && (openErr == ENOENT || openErr == ENOTDIR || openErr == ELOOP) {
                    throw SpaceGuardError.restoreConflict(originalPath: targetPath, trashPath: conflictTrashPath)
                }
                if openErr == ELOOP || openErr == ENOTDIR || openErr == ENOENT {
                    throw SpaceGuardError.toctouMismatch(
                        path: targetPath,
                        reason: "中间目录不存在、非目录或为符号链接（errno=\(openErr)），拒绝跟随"
                    )
                }
                throw Self.mapPosixError(openErr, operation: "openat", path: targetPath)
            }

            var dirStat = stat()
            errno = 0
            guard fstat(nextFD, &dirStat) == 0 else {
                let statErr = errno
                close(nextFD)
                throw Self.mapPosixError(statErr, operation: "fstat(dir)", path: targetPath)
            }
            let dirVolume = UInt64(UInt32(bitPattern: dirStat.st_dev))
            guard dirVolume == anchor.identity.volumeID else {
                close(nextFD)
                throw SpaceGuardError.toctouMismatch(
                    path: targetPath,
                    reason: "检测到跨卷挂载点，拒绝越界遍历"
                )
            }
            currentFD = nextFD
        }

        return (currentFD, leafName)
    }

    func relativeSegments(under anchor: PosixScopedRootAnchor, targetPath: String) throws -> [String] {
        guard !targetPath.isEmpty,
              targetPath.hasPrefix("/"),
              !targetPath.utf8.contains(0) else {
            throw SpaceGuardError.toctouMismatch(path: targetPath, reason: "目标路径必须是合法绝对路径")
        }

        let normalizedTarget = Self.trimTrailingSlashes(targetPath)
        guard normalizedTarget != "/" else {
            throw SpaceGuardError.toctouMismatch(path: targetPath, reason: "禁止直接操作根目录")
        }

        let relative: String
        if normalizedTarget.hasPrefix(anchor.canonicalPath + "/") {
            relative = String(normalizedTarget.dropFirst(anchor.canonicalPath.count + 1))
        } else if normalizedTarget.hasPrefix(anchor.rawLexicalPath + "/") {
            relative = String(normalizedTarget.dropFirst(anchor.rawLexicalPath.count + 1))
        } else {
            throw SpaceGuardError.toctouMismatch(
                path: targetPath,
                reason: "目标路径超出已锚定根目录范围（\(anchor.canonicalPath)）"
            )
        }

        let parts = relative.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !parts.isEmpty else {
            throw SpaceGuardError.toctouMismatch(path: targetPath, reason: "目标路径缺少相对子路径")
        }
        for part in parts {
            guard !part.isEmpty, part != ".", part != ".." else {
                throw SpaceGuardError.toctouMismatch(
                    path: targetPath,
                    reason: "目标路径包含非法路径段（空段、. 或 ..）"
                )
            }
        }
        return parts
    }

    static func mapPosixError(_ err: Int32, operation: String, path: String) -> SpaceGuardError {
        if err == EACCES || err == EPERM {
            return .permissionDenied(path: path, errnoCode: err)
        }
        return .systemCallFailed(operation: operation, path: path, errnoCode: err)
    }

    private static func anchorDirectory(
        url: URL,
        role: String,
        denylist: HardcodedDenylist
    ) throws -> PosixScopedRootAnchor {
        let rawPath = trimTrailingSlashes(url.path)
        guard !rawPath.isEmpty, rawPath.hasPrefix("/"), rawPath != "/" else {
            throw SpaceGuardError.toctouMismatch(path: url.path, reason: "\(role)路径无效或为根目录")
        }

        guard let cResolved = realpath(rawPath, nil) else {
            throw SpaceGuardError.toctouMismatch(path: rawPath, reason: "无法解析\(role)真实路径")
        }
        defer { free(cResolved) }
        let canonicalPath = trimTrailingSlashes(String(cString: cResolved))
        guard !canonicalPath.isEmpty, canonicalPath != "/" else {
            throw SpaceGuardError.toctouMismatch(path: rawPath, reason: "\(role)禁止解析为根目录")
        }

        try denylist.validateDeletable(path: rawPath, resolvedPath: canonicalPath, isDirectory: true)

        errno = 0
        let fd = open(canonicalPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard fd >= 0 else {
            throw mapPosixError(errno, operation: "open(\(role))", path: canonicalPath)
        }
        defer { close(fd) }

        var st = stat()
        errno = 0
        guard fstat(fd, &st) == 0 else {
            throw mapPosixError(errno, operation: "fstat(\(role))", path: canonicalPath)
        }
        guard (st.st_mode & S_IFMT) == S_IFDIR else {
            throw SpaceGuardError.toctouMismatch(path: canonicalPath, reason: "\(role)不是目录")
        }

        return PosixScopedRootAnchor(
            canonicalPath: canonicalPath,
            rawLexicalPath: rawPath,
            identity: PosixReadOnlyTargetProbe.fileIdentity(from: st)
        )
    }

    private static func trimTrailingSlashes(_ path: String) -> String {
        guard path.count > 1 else { return path }
        var result = path
        while result.count > 1 && result.hasSuffix("/") {
            result.removeLast()
        }
        return result
    }

    private static func isSameOrDescendant(_ path: String, of root: String) -> Bool {
        path == root || path.hasPrefix(root + "/")
    }
}

/// 基于 POSIX 句柄绑定（`openat` / `fstatat` / `renameatx_np(..., RENAME_EXCL)`）的受控作用域搬移适配器。
///
/// 安全约束：
/// 1. 仅允许在显式锚定的 `workingRootURL` 与同卷 `trashRootURL` 之间原子重命名搬移；
/// 2. 拒绝 `moveToTrash(at:)` 无身份裸路径调用（Fail-closed）；
/// 3. 通过 `openat(..., O_NOFOLLOW)` 逐段锁定父目录后，使用 `fstatat(AT_SYMLINK_NOFOLLOW)` 复核对象身份、类型、字节与修改时间；
/// 4. 使用 `renameatx_np(..., RENAME_EXCL)` 原子排他搬移，绝不覆盖目标且绝不执行永久删除。
public struct PosixScopedTrashAdapter: TrashAdapting, Sendable {
    private let roots: PosixScopedRoots

    /// 创建绑定指定工作根与同卷隔离回收根的受控搬移适配器。
    public init(
        workingRootURL: URL,
        trashRootURL: URL,
        denylist: HardcodedDenylist = HardcodedDenylist()
    ) throws {
        self.roots = try PosixScopedRoots(
            workingRootURL: workingRootURL,
            trashRootURL: trashRootURL,
            denylist: denylist
        )
    }

    /// 显式拒绝未携带 `OperationManifestItem` 身份的裸路径搬移调用。
    public func moveToTrash(at verifiedPath: String) throws -> String {
        throw SpaceGuardError.toctouMismatch(
            path: verifiedPath,
            reason: "PosixScopedTrashAdapter 禁止无身份裸路径搬移，必须传入已核验的 OperationManifestItem"
        )
    }

    /// 在作用域句柄绑定与 `fstatat` 身份二次核验通过后，原子排他搬移目标至隔离回收根。
    public func moveToTrash(verifiedItem: OperationManifestItem, resolvedPath: String) throws -> String {
        guard verifiedItem.identity.isConfirmed,
              let recordedModifiedAt = verifiedItem.modifiedAt else {
            throw SpaceGuardError.toctouMismatch(
                path: verifiedItem.canonicalPath,
                reason: "清单条目缺少有效 FileIdentity 或修改时间，拒绝搬移"
            )
        }

        let isDirectory = (verifiedItem.fileType == .directory)
        try roots.denylist.validateDeletable(
            path: verifiedItem.canonicalPath,
            resolvedPath: resolvedPath,
            isDirectory: isDirectory
        )

        let targetPath = (verifiedItem.fileType == .symbolicLink) ? verifiedItem.canonicalPath : resolvedPath

        return try PosixReadOnlyTargetProbe.withMaterializationDisabled {
            let trashRootFD = try roots.openTrashRootFD()
            defer { close(trashRootFD) }

            let (srcParentFD, leafName) = try roots.openParentDirectoryNoFollow(
                under: roots.working,
                targetPath: targetPath,
                conflictAsRestoreConflict: false
            )
            defer { close(srcParentFD) }

            var trashRootStat = stat()
            errno = 0
            guard fstat(trashRootFD, &trashRootStat) == 0 else {
                throw PosixScopedRoots.mapPosixError(errno, operation: "fstat(trashRoot)", path: roots.trash.canonicalPath)
            }

            var srcStat = stat()
            errno = 0
            guard fstatat(srcParentFD, leafName, &srcStat, AT_SYMLINK_NOFOLLOW) == 0 else {
                let err = errno
                if err == ENOENT || err == ENOTDIR {
                    throw SpaceGuardError.toctouMismatch(path: targetPath, reason: "待搬移目标已不存在")
                }
                throw PosixScopedRoots.mapPosixError(err, operation: "fstatat", path: targetPath)
            }

            let observedIdentity = PosixReadOnlyTargetProbe.fileIdentity(from: srcStat)
            let observedType = PosixReadOnlyTargetProbe.mapPosixFileType(srcStat.st_mode)
            let observedBytes = Int64(srcStat.st_size)
            let observedModifiedAt = PosixReadOnlyTargetProbe.dateFromTimespec(srcStat.st_mtimespec)

            guard observedIdentity == verifiedItem.identity,
                  observedType == verifiedItem.fileType,
                  observedBytes == verifiedItem.logicalBytes,
                  abs(observedModifiedAt.timeIntervalSince(recordedModifiedAt)) <= 0.001 else {
                throw SpaceGuardError.toctouMismatch(
                    path: targetPath,
                    reason: "句柄绑定 fstatat 复核失败：对象身份、类型、大小或修改时间已漂移"
                )
            }

            guard srcStat.st_dev == trashRootStat.st_dev else {
                throw SpaceGuardError.toctouMismatch(
                    path: targetPath,
                    reason: "源对象与隔离回收根不在同一物理卷，拒绝跨卷搬移"
                )
            }

            for _ in 0..<8 {
                let candidateName = Self.buildSafeUniqueTrashName(itemID: verifiedItem.id, leafName: leafName)
                errno = 0
                if renameatx_np(srcParentFD, leafName, trashRootFD, candidateName, UInt32(RENAME_EXCL)) == 0 {
                    return "\(roots.trash.canonicalPath)/\(candidateName)"
                }
                let err = errno
                if err == EEXIST {
                    continue
                }
                if err == ENOENT || err == ENOTDIR {
                    throw SpaceGuardError.toctouMismatch(path: targetPath, reason: "搬移瞬间源对象状态已变化")
                }
                throw PosixScopedRoots.mapPosixError(err, operation: "renameatx_np", path: targetPath)
            }

            throw SpaceGuardError.systemCallFailed(
                operation: "renameatx_np(EEXIST)",
                path: roots.trash.canonicalPath,
                errnoCode: EEXIST
            )
        }
    }

    private static func buildSafeUniqueTrashName(itemID: UUID, leafName: String) -> String {
        let prefix = "\(itemID.uuidString)-\(UUID().uuidString.prefix(8))-"
        let sanitizedScalars = leafName.unicodeScalars.map { scalar -> UnicodeScalar in
            if scalar == "/" || scalar.value < 0x20 || scalar.value == 0x7F {
                return "_"
            }
            return scalar
        }
        var cleanLeaf = String(String.UnicodeScalarView(sanitizedScalars))
        if cleanLeaf.isEmpty || cleanLeaf == "." || cleanLeaf == ".." {
            cleanLeaf = "item"
        }

        let maxLeafUTF8 = max(1, 255 - prefix.utf8.count)
        var clipped = ""
        clipped.reserveCapacity(min(cleanLeaf.count, maxLeafUTF8))
        var usedUTF8 = 0
        for scalar in cleanLeaf.unicodeScalars {
            let scalarUTF8Count = scalar.utf8.count
            if usedUTF8 + scalarUTF8Count > maxLeafUTF8 {
                break
            }
            clipped.unicodeScalars.append(scalar)
            usedUTF8 += scalarUTF8Count
        }
        if clipped.isEmpty {
            clipped = "item"
        }
        return prefix + clipped
    }
}

/// 基于 POSIX 句柄绑定与内核 `renameatx_np(..., RENAME_EXCL)` 的原子不覆盖撤销还原适配器。
///
/// 安全约束：
/// 1. 仅允许将 `trashRootURL` 内的对象还原至 `workingRootURL` 内；
/// 2. 拒绝 `restoreItem(from:to:)` 无身份裸路径调用（Fail-closed）；
/// 3. 还原前通过 `fstatat(AT_SYMLINK_NOFOLLOW)` 核对回收对象身份、类型、字节数与原清单一致；
/// 4. 依赖内核级 `RENAME_EXCL` 排他重命名，即使检查后发生竞态创建，目标存在时也会原子返回 `restoreConflict`，绝不覆盖。
public struct PosixNoOverwriteUndoRestoreAdapter: UndoRestoreAdapting, Sendable {
    private let roots: PosixScopedRoots

    /// 创建绑定指定工作根与同卷隔离回收根的内核级不覆盖撤销还原适配器。
    public init(
        workingRootURL: URL,
        trashRootURL: URL,
        denylist: HardcodedDenylist = HardcodedDenylist()
    ) throws {
        self.roots = try PosixScopedRoots(
            workingRootURL: workingRootURL,
            trashRootURL: trashRootURL,
            denylist: denylist
        )
    }

    /// 显式拒绝未携带 `OperationManifestItem` 身份的裸路径还原调用。
    public func restoreItem(from trashPath: String, to originalPath: String) throws {
        throw SpaceGuardError.toctouMismatch(
            path: originalPath,
            reason: "PosixNoOverwriteUndoRestoreAdapter 禁止无身份裸路径还原，必须传入已核验的 OperationManifestItem"
        )
    }

    /// 在句柄绑定核验回收对象身份后，使用内核级 `RENAME_EXCL` 将条目原子不覆盖地还原回原路径。
    public func restoreItem(
        verifiedItem: OperationManifestItem,
        from trashPath: String,
        to originalPath: String
    ) throws {
        guard verifiedItem.identity.isConfirmed else {
            throw SpaceGuardError.toctouMismatch(
                path: trashPath,
                reason: "原清单条目缺少有效 FileIdentity，拒绝还原"
            )
        }

        let isDirectory = (verifiedItem.fileType == .directory)
        let parentPath = URL(fileURLWithPath: originalPath).deletingLastPathComponent().path
        try roots.denylist.validateDeletable(path: originalPath, isDirectory: isDirectory)
        try roots.denylist.validateDeletable(path: parentPath, isDirectory: true)
        try roots.denylist.validateDeletable(path: trashPath, isDirectory: isDirectory)

        try PosixReadOnlyTargetProbe.withMaterializationDisabled {
            let (trashParentFD, trashLeaf) = try roots.openParentDirectoryNoFollow(
                under: roots.trash,
                targetPath: trashPath,
                conflictAsRestoreConflict: false
            )
            defer { close(trashParentFD) }

            let (restoreParentFD, originalLeaf) = try roots.openParentDirectoryNoFollow(
                under: roots.working,
                targetPath: originalPath,
                conflictAsRestoreConflict: true,
                conflictTrashPath: trashPath
            )
            defer { close(restoreParentFD) }

            var trashStat = stat()
            errno = 0
            guard fstatat(trashParentFD, trashLeaf, &trashStat, AT_SYMLINK_NOFOLLOW) == 0 else {
                let err = errno
                if err == ENOENT || err == ENOTDIR {
                    throw SpaceGuardError.toctouMismatch(path: trashPath, reason: "待还原对象在回收区已不存在")
                }
                throw PosixScopedRoots.mapPosixError(err, operation: "fstatat(trash)", path: trashPath)
            }

            let observedIdentity = PosixReadOnlyTargetProbe.fileIdentity(from: trashStat)
            let observedType = PosixReadOnlyTargetProbe.mapPosixFileType(trashStat.st_mode)
            let observedBytes = Int64(trashStat.st_size)

            guard observedIdentity == verifiedItem.identity,
                  observedType == verifiedItem.fileType,
                  observedBytes == verifiedItem.logicalBytes else {
                throw SpaceGuardError.toctouMismatch(
                    path: trashPath,
                    reason: "回收区对象句柄身份、类型或字节大小与原记录不一致，拒绝还原"
                )
            }

            var restoreParentStat = stat()
            errno = 0
            guard fstat(restoreParentFD, &restoreParentStat) == 0 else {
                throw PosixScopedRoots.mapPosixError(errno, operation: "fstat(restoreParent)", path: parentPath)
            }
            guard trashStat.st_dev == restoreParentStat.st_dev else {
                throw SpaceGuardError.toctouMismatch(
                    path: originalPath,
                    reason: "回收对象与还原目的目录不在同一物理卷，拒绝跨卷还原"
                )
            }

            errno = 0
            if renameatx_np(trashParentFD, trashLeaf, restoreParentFD, originalLeaf, UInt32(RENAME_EXCL)) == 0 {
                return
            }

            let err = errno
            if err == EEXIST {
                throw SpaceGuardError.restoreConflict(originalPath: originalPath, trashPath: trashPath)
            }
            if err == EACCES || err == EPERM {
                throw SpaceGuardError.permissionDenied(path: originalPath, errnoCode: err)
            }
            throw SpaceGuardError.systemCallFailed(operation: "renameatx_np", path: originalPath, errnoCode: err)
        }
    }
}
