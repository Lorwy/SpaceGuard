import Darwin
import Foundation
import SpaceGuardCore

/// RAII 封装的 POSIX 文件描述符，离开作用域时自动关闭，避免句柄泄漏。
private final class ScopedFD: @unchecked Sendable {
    let fd: Int32

    init(_ fd: Int32) {
        self.fd = fd
    }

    deinit {
        if fd >= 0 {
            Darwin.close(fd)
        }
    }
}

/// 显式作用域物理根目录锚点。
///
/// 通过 `realpath` + `open(..., O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)` + `fstat` 锚定物理根目录并持有句柄，
/// 从根句柄出发逐段 `openat(..., O_NOFOLLOW)` 遍历父目录，绝不对子路径自身或其父目录提前调用 `realpath`，
/// 从而阻断路径段中的符号链接跳转、路径穿越及作用域内嵌套挂载点跨卷。
private struct ScopedDirectoryAnchor: Sendable {
    let rawRootPath: String
    let resolvedPath: String
    let rootIdentity: FileIdentity
    private let anchoredRootFD: ScopedFD

    init(
        rootURL: URL,
        denylist: HardcodedDenylist,
        roleDescription: String
    ) throws {
        let rawPath = rootURL.path
        let normalizedRaw = Self.normalizePathRejectingTraversal(rawPath, roleDescription: roleDescription)
        guard let resolved = Self.realPathSync(normalizedRaw) else {
            throw SpaceGuardError.systemCallFailed(
                operation: "realpath(\(roleDescription))",
                path: normalizedRaw,
                errnoCode: errno == 0 ? ENOENT : errno
            )
        }

        try denylist.validateDeletable(
            path: normalizedRaw,
            resolvedPath: resolved,
            isDirectory: true
        )

        let fd = try Self.openDirectoryHandle(at: resolved)
        var statBuf = stat()
        errno = 0
        guard Darwin.fstat(fd.fd, &statBuf) == 0 else {
            throw Self.mapPosixError(errno, operation: "fstat(\(roleDescription))", path: resolved)
        }
        guard (statBuf.st_mode & S_IFMT) == S_IFDIR else {
            throw SpaceGuardError.toctouMismatch(
                path: resolved,
                reason: "\(roleDescription) 作用域根不是目录"
            )
        }
        let identity = PosixReadOnlyTargetProbe.fileIdentity(from: statBuf)
        guard identity.isConfirmed else {
            throw SpaceGuardError.toctouMismatch(
                path: resolved,
                reason: "\(roleDescription) 作用域根身份无效"
            )
        }

        self.rawRootPath = normalizedRaw
        self.resolvedPath = resolved
        self.rootIdentity = identity
        self.anchoredRootFD = fd
    }

    static func areDisjoint(_ lhs: ScopedDirectoryAnchor, _ rhs: ScopedDirectoryAnchor) -> Bool {
        let left = normalizedRootString(lhs.resolvedPath)
        let right = normalizedRootString(rhs.resolvedPath)
        if left == right {
            return false
        }
        let leftPrefix = left == "/" ? "/" : left + "/"
        let rightPrefix = right == "/" ? "/" : right + "/"
        return !left.hasPrefix(rightPrefix) && !right.hasPrefix(leftPrefix)
    }

    func openVerifiedRootFD() throws -> ScopedFD {
        var anchoredStat = stat()
        errno = 0
        guard Darwin.fstat(anchoredRootFD.fd, &anchoredStat) == 0 else {
            throw Self.mapPosixError(errno, operation: "fstat(anchoredRoot)", path: resolvedPath)
        }
        guard (anchoredStat.st_mode & S_IFMT) == S_IFDIR,
              anchoredStat.st_nlink > 0,
              PosixReadOnlyTargetProbe.fileIdentity(from: anchoredStat) == rootIdentity else {
            throw SpaceGuardError.toctouMismatch(
                path: resolvedPath,
                reason: "初始锚定作用域根目录已失效或被替换"
            )
        }

        let fd = try Self.openDirectoryHandle(at: resolvedPath)
        var statBuf = stat()
        errno = 0
        guard Darwin.fstat(fd.fd, &statBuf) == 0 else {
            throw Self.mapPosixError(errno, operation: "fstat(reopenedRoot)", path: resolvedPath)
        }
        guard (statBuf.st_mode & S_IFMT) == S_IFDIR,
              PosixReadOnlyTargetProbe.fileIdentity(from: statBuf) == rootIdentity else {
            throw SpaceGuardError.toctouMismatch(
                path: resolvedPath,
                reason: "重开作用域根目录句柄或身份已发生变更，拒绝继续操作"
            )
        }
        return fd
    }

    /// 逐段通过 `openat(..., O_NOFOLLOW)` 打开目标的直接父目录句柄，绝不对子路径提前调用 `realpath`。
    func openRelativeParent(
        forChildPath childPath: String
    ) throws -> (parentFD: ScopedFD, leafName: String) {
        let components = try relativeComponents(for: childPath)
        guard let leafName = components.last, !leafName.isEmpty else {
            throw SpaceGuardError.toctouMismatch(
                path: childPath,
                reason: "无法解析目标末端文件名"
            )
        }

        var currentFD = try openVerifiedRootFD()
        var currentPath = resolvedPath
        let dirFlags: Int32 = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC

        for segment in components.dropLast() {
            currentPath = (currentPath as NSString).appendingPathComponent(segment)
            errno = 0
            let nextRawFD = Darwin.openat(currentFD.fd, segment, dirFlags)
            guard nextRawFD >= 0 else {
                let err = errno
                if err == ELOOP || err == ENOTDIR {
                    throw SpaceGuardError.toctouMismatch(
                        path: currentPath,
                        reason: "父路径段包含符号链接或非目录对象，已阻断作用域逃逸"
                    )
                }
                throw Self.mapPosixError(err, operation: "openat", path: currentPath)
            }
            let nextFD = ScopedFD(nextRawFD)

            var segStat = stat()
            errno = 0
            guard Darwin.fstat(nextFD.fd, &segStat) == 0 else {
                throw Self.mapPosixError(errno, operation: "fstat(segment)", path: currentPath)
            }
            guard (segStat.st_mode & S_IFMT) == S_IFDIR,
                  UInt64(UInt32(bitPattern: segStat.st_dev)) == rootIdentity.volumeID else {
                throw SpaceGuardError.toctouMismatch(
                    path: currentPath,
                    reason: "作用域内检测到跨卷挂载点或非目录段，拒绝操作"
                )
            }
            currentFD = nextFD
        }

        return (currentFD, leafName)
    }

    func childPath(leafName: String) -> String {
        (resolvedPath as NSString).appendingPathComponent(leafName)
    }

    func relativeComponents(for targetPath: String) throws -> [String] {
        guard !targetPath.isEmpty,
              !targetPath.utf8.contains(0) else {
            throw SpaceGuardError.toctouMismatch(
                path: targetPath,
                reason: "目标路径为空或包含非法 NUL 字节"
            )
        }

        let targetParts = targetPath.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard targetPath.hasPrefix("/"),
              !targetParts.contains(where: { $0 == "." || $0 == ".." }) else {
            throw SpaceGuardError.toctouMismatch(
                path: targetPath,
                reason: "目标路径包含非法相对段或非绝对路径"
            )
        }

        let normalizedTarget = Self.normalizedRootString(targetPath)
        let normalizedResolvedRoot = Self.normalizedRootString(resolvedPath)
        let normalizedRawRoot = Self.normalizedRootString(rawRootPath)

        let suffix: String
        if let extracted = Self.extractRelativeSuffix(target: normalizedTarget, root: normalizedResolvedRoot) {
            suffix = extracted
        } else if normalizedRawRoot != normalizedResolvedRoot,
                  Self.realPathSync(normalizedRawRoot) == resolvedPath,
                  let extracted = Self.extractRelativeSuffix(target: normalizedTarget, root: normalizedRawRoot) {
            suffix = extracted
        } else {
            throw SpaceGuardError.toctouMismatch(
                path: targetPath,
                reason: "目标路径超出允许的作用域根目录（\(normalizedResolvedRoot)）"
            )
        }

        let parts = suffix.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !parts.isEmpty,
              !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else {
            throw SpaceGuardError.toctouMismatch(
                path: targetPath,
                reason: "目标相对路径包含非法路径段"
            )
        }
        return parts
    }

    private static func extractRelativeSuffix(target: String, root: String) -> String? {
        guard target != root else {
            return nil
        }
        let rootPrefix = root == "/" ? "/" : root + "/"
        guard target.hasPrefix(rootPrefix) else {
            return nil
        }
        return String(target.dropFirst(rootPrefix.count))
    }

    private static func normalizePathRejectingTraversal(_ rawPath: String, roleDescription: String) -> String {
        let parts = rawPath.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        if rawPath.isEmpty || !rawPath.hasPrefix("/") || parts.contains(".") || parts.contains("..") {
            return rawPath
        }
        _ = roleDescription
        return normalizedRootString(rawPath)
    }

    private static func normalizedRootString(_ path: String) -> String {
        var result = path
        while result.count > 1 && result.hasSuffix("/") {
            result.removeLast()
        }
        return result
    }

    static func verifyTargetIdentity(
        in parentFD: Int32,
        leafName: String,
        expectedItem: OperationManifestItem,
        errorPath: String
    ) throws {
        var leafStat = stat()
        errno = 0
        guard Darwin.fstatat(parentFD, leafName, &leafStat, AT_SYMLINK_NOFOLLOW) == 0 else {
            let err = errno
            if err == ENOENT || err == ENOTDIR {
                throw SpaceGuardError.toctouMismatch(
                    path: errorPath,
                    reason: "目标在搬移/还原窗口期已不存在"
                )
            }
            throw mapPosixError(err, operation: "fstatat", path: errorPath)
        }

        let observedType = PosixReadOnlyTargetProbe.mapPosixFileType(leafStat.st_mode)
        let observedIdentity = PosixReadOnlyTargetProbe.fileIdentity(from: leafStat)
        let observedSize = Int64(leafStat.st_size)
        let observedMtime = PosixReadOnlyTargetProbe.dateFromTimespec(leafStat.st_mtimespec)

        guard observedIdentity.isConfirmed,
              observedIdentity == expectedItem.identity,
              observedType == expectedItem.fileType else {
            throw SpaceGuardError.toctouMismatch(
                path: errorPath,
                reason: "句柄级 fstatat 复核发现对象身份或类型与清单不匹配"
            )
        }

        if expectedItem.fileType == .regularFile {
            guard observedSize == expectedItem.logicalBytes else {
                throw SpaceGuardError.toctouMismatch(
                    path: errorPath,
                    reason: "常规文件大小与清单记录不一致（预期 \(expectedItem.logicalBytes)，实测 \(observedSize)）"
                )
            }
            if let expectedMtime = expectedItem.modifiedAt,
               abs(observedMtime.timeIntervalSince(expectedMtime)) > 0.001 {
                throw SpaceGuardError.toctouMismatch(
                    path: errorPath,
                    reason: "常规文件修改时间与清单记录发生漂移"
                )
            }

            // 常规文件额外通过 openat(O_NOFOLLOW) 绑定实体 FD，二次核对 FD 身份一致性
            errno = 0
            let rawFileFD = Darwin.openat(parentFD, leafName, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard rawFileFD >= 0 else {
                let err = errno
                if err == ELOOP {
                    throw SpaceGuardError.toctouMismatch(
                        path: errorPath,
                        reason: "openat 检测到目标被替换为符号链接"
                    )
                }
                throw mapPosixError(err, operation: "openat", path: errorPath)
            }
            let fileFD = ScopedFD(rawFileFD)
            var fdStat = stat()
            errno = 0
            guard Darwin.fstat(fileFD.fd, &fdStat) == 0 else {
                throw mapPosixError(errno, operation: "fstat", path: errorPath)
            }
            let fdMtime = PosixReadOnlyTargetProbe.dateFromTimespec(fdStat.st_mtimespec)
            guard PosixReadOnlyTargetProbe.fileIdentity(from: fdStat) == expectedItem.identity,
                  PosixReadOnlyTargetProbe.mapPosixFileType(fdStat.st_mode) == .regularFile,
                  Int64(fdStat.st_size) == expectedItem.logicalBytes,
                  expectedItem.modifiedAt.map({ abs(fdMtime.timeIntervalSince($0)) <= 0.001 }) ?? true else {
                throw SpaceGuardError.toctouMismatch(
                    path: errorPath,
                    reason: "常规文件打开后 fstat 身份或元数据与预期清单不一致"
                )
            }
        }
    }

    static func verifyIdentityAfterRename(
        in destinationFD: Int32,
        leafName: String,
        expectedIdentity: FileIdentity,
        errorPath: String
    ) throws {
        var movedStat = stat()
        errno = 0
        guard Darwin.fstatat(destinationFD, leafName, &movedStat, AT_SYMLINK_NOFOLLOW) == 0 else {
            throw mapPosixError(errno, operation: "fstatat(post-rename)", path: errorPath)
        }
        guard PosixReadOnlyTargetProbe.fileIdentity(from: movedStat) == expectedIdentity else {
            throw SpaceGuardError.toctouMismatch(
                path: errorPath,
                reason: "renameatx_np 落盘后目标 FileIdentity 与预期源身份不一致"
            )
        }
    }

    static func realPathSync(_ path: String) -> String? {
        guard let cResolved = Darwin.realpath(path, nil) else {
            return nil
        }
        defer { Darwin.free(cResolved) }
        return String(cString: cResolved)
    }

    static func openDirectoryHandle(at resolvedPath: String) throws -> ScopedFD {
        errno = 0
        let rawFD = Darwin.open(resolvedPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard rawFD >= 0 else {
            let err = errno
            if err == ELOOP {
                throw SpaceGuardError.toctouMismatch(
                    path: resolvedPath,
                    reason: "作用域根目录不能为符号链接"
                )
            }
            throw mapPosixError(err, operation: "open", path: resolvedPath)
        }
        return ScopedFD(rawFD)
    }

    static func mapPosixError(_ err: Int32, operation: String, path: String) -> SpaceGuardError {
        if err == EACCES || err == EPERM {
            return .permissionDenied(path: path, errnoCode: err)
        }
        return .systemCallFailed(operation: operation, path: path, errnoCode: err)
    }
}

/// 显式作用域的 POSIX 句柄绑定受控废纸篓搬移适配器。
///
/// 仅在构造时显式注入且互不嵌套的 `allowedSourceRoot` 与 `trashRoot` 之间执行排他重命名：
/// 1. 两个作用域根目录均须通过 `HardcodedDenylist` 与 `realpath` + `open(..., O_DIRECTORY | O_NOFOLLOW)` 锚定且处于同一卷；
/// 2. 强制拒绝未携带 `OperationManifestItem` 源身份的旧入口 `moveToTrash(at:)`（fail-closed）；
/// 3. 从作用域根句柄逐段 `openat(..., O_NOFOLLOW)` 打开无软链父目录（不提前 `realpath`），核对实时 `FileIdentity` 与常规文件打开态 `fstat`；
/// 4. 基于已锚定父目录句柄与末端名称调用 `renameatx_np(..., RENAME_EXCL)` 执行内核级排他不覆盖重命名，并在落盘后通过 `fstatat` 复核身份降低窗口风险；
/// 5. 绝不执行 `unlink` / `removeItem` 永久删除，绝不默认触碰系统 `~/.Trash`。
public struct PosixScopedTrashAdapter: TrashAdapting, Sendable {
    private let sourceAnchor: ScopedDirectoryAnchor
    private let trashAnchor: ScopedDirectoryAnchor
    private let denylist: HardcodedDenylist
    private let uniqueNameGenerator: @Sendable (String) -> String

    /// 创建受控作用域 POSIX 废纸篓搬移适配器。
    public init(
        allowedSourceRoot: URL,
        trashRoot: URL,
        denylist: HardcodedDenylist = HardcodedDenylist(),
        uniqueNameGenerator: @escaping @Sendable (String) -> String = { leafName in
            let safeLeaf = leafName.replacingOccurrences(of: "/", with: "_")
            return "\(UUID().uuidString)-\(safeLeaf)"
        }
    ) throws {
        let sourceAnchor = try ScopedDirectoryAnchor(
            rootURL: allowedSourceRoot,
            denylist: denylist,
            roleDescription: "sourceRoot"
        )
        let trashAnchor = try ScopedDirectoryAnchor(
            rootURL: trashRoot,
            denylist: denylist,
            roleDescription: "trashRoot"
        )

        guard ScopedDirectoryAnchor.areDisjoint(sourceAnchor, trashAnchor) else {
            throw SpaceGuardError.toctouMismatch(
                path: trashAnchor.resolvedPath,
                reason: "allowedSourceRoot 与 trashRoot 不能相等或互相嵌套"
            )
        }
        guard sourceAnchor.rootIdentity.volumeID == trashAnchor.rootIdentity.volumeID else {
            throw SpaceGuardError.systemCallFailed(
                operation: "validateSameVolume(trashAdapter)",
                path: trashAnchor.resolvedPath,
                errnoCode: EXDEV
            )
        }

        self.sourceAnchor = sourceAnchor
        self.trashAnchor = trashAnchor
        self.denylist = denylist
        self.uniqueNameGenerator = uniqueNameGenerator
    }

    /// 显式停用无清单源身份核验的单路径搬移入口（fail-closed）。
    public func moveToTrash(at verifiedPath: String) throws -> String {
        throw SpaceGuardError.systemCallFailed(
            operation: "moveToTrash(requiresVerifiedItem)",
            path: verifiedPath,
            errnoCode: ENOTSUP
        )
    }

    public func moveToTrash(verifiedItem: OperationManifestItem, resolvedPath: String) throws -> String {
        try PosixReadOnlyTargetProbe.withMaterializationDisabled {
            guard verifiedItem.identity.isConfirmed else {
                throw SpaceGuardError.toctouMismatch(
                    path: verifiedItem.canonicalPath,
                    reason: "清单条目缺少有效 FileIdentity，拒绝搬移"
                )
            }

            let isDirectory = (verifiedItem.fileType == .directory)
            try denylist.validateDeletable(
                path: verifiedItem.canonicalPath,
                resolvedPath: resolvedPath,
                isDirectory: isDirectory
            )

            let canonicalComponents = try sourceAnchor.relativeComponents(for: verifiedItem.canonicalPath)
            let resolvedComponents = try sourceAnchor.relativeComponents(for: resolvedPath)
            guard canonicalComponents == resolvedComponents else {
                throw SpaceGuardError.toctouMismatch(
                    path: verifiedItem.canonicalPath,
                    reason: "规范路径与已解析路径在作用域内的相对路径段不一致，拒绝搬移"
                )
            }

            let (parentFD, leafName) = try sourceAnchor.openRelativeParent(
                forChildPath: verifiedItem.canonicalPath
            )
            try ScopedDirectoryAnchor.verifyTargetIdentity(
                in: parentFD.fd,
                leafName: leafName,
                expectedItem: verifiedItem,
                errorPath: verifiedItem.canonicalPath
            )

            let trashFD = try trashAnchor.openVerifiedRootFD()
            var attempt = 0
            while attempt < 3 {
                attempt += 1
                let candidateName = uniqueNameGenerator(leafName)
                guard !candidateName.isEmpty,
                      !candidateName.contains("/"),
                      !candidateName.utf8.contains(0),
                      candidateName != ".",
                      candidateName != ".." else {
                    throw SpaceGuardError.toctouMismatch(
                        path: trashAnchor.resolvedPath,
                        reason: "生成的废纸篓文件名不合法"
                    )
                }

                errno = 0
                if Darwin.renameatx_np(
                    parentFD.fd,
                    leafName,
                    trashFD.fd,
                    candidateName,
                    UInt32(RENAME_EXCL)
                ) == 0 {
                    let destinationPath = trashAnchor.childPath(leafName: candidateName)
                    try ScopedDirectoryAnchor.verifyIdentityAfterRename(
                        in: trashFD.fd,
                        leafName: candidateName,
                        expectedIdentity: verifiedItem.identity,
                        errorPath: destinationPath
                    )
                    return destinationPath
                }

                let err = errno
                if err == EEXIST {
                    continue
                }
                throw ScopedDirectoryAnchor.mapPosixError(
                    err,
                    operation: "renameatx_np(RENAME_EXCL)",
                    path: verifiedItem.canonicalPath
                )
            }

            throw SpaceGuardError.systemCallFailed(
                operation: "renameatx_np(RENAME_EXCL)",
                path: trashAnchor.resolvedPath,
                errnoCode: EEXIST
            )
        }
    }
}

/// 基于 `renameatx_np(..., RENAME_EXCL)` 的显式作用域内核级不覆盖撤销适配器。
///
/// 在还原前强制锚定互不嵌套的 `trashRoot` 与 `allowedRestoreRoot`，逐段 `openat(..., O_NOFOLLOW)` 校验无软链跳出（不提前 `realpath`），
/// 核对废纸篓源对象 `FileIdentity` / 类型 / 字节数后基于已锚定父目录句柄调用 `renameatx_np(..., RENAME_EXCL)` 执行内核级排他不覆盖还原；
/// 任何命名冲突（包括并发窗口竞态）均由内核返回 `EEXIST` 并映射为 `SpaceGuardError.restoreConflict`，绝不覆盖目标，并在还原后通过 `fstatat` 复核身份。
public struct PosixNoOverwriteUndoRestoreAdapter: UndoRestoreAdapting, Sendable {
    private let trashAnchor: ScopedDirectoryAnchor
    private let restoreAnchor: ScopedDirectoryAnchor
    private let denylist: HardcodedDenylist

    /// 创建内核级不覆盖撤销适配器。
    public init(
        trashRoot: URL,
        allowedRestoreRoot: URL,
        denylist: HardcodedDenylist = HardcodedDenylist()
    ) throws {
        let trashAnchor = try ScopedDirectoryAnchor(
            rootURL: trashRoot,
            denylist: denylist,
            roleDescription: "trashRoot"
        )
        let restoreAnchor = try ScopedDirectoryAnchor(
            rootURL: allowedRestoreRoot,
            denylist: denylist,
            roleDescription: "restoreRoot"
        )

        guard ScopedDirectoryAnchor.areDisjoint(trashAnchor, restoreAnchor) else {
            throw SpaceGuardError.toctouMismatch(
                path: restoreAnchor.resolvedPath,
                reason: "trashRoot 与 allowedRestoreRoot 不能相等或互相嵌套"
            )
        }
        guard trashAnchor.rootIdentity.volumeID == restoreAnchor.rootIdentity.volumeID else {
            throw SpaceGuardError.systemCallFailed(
                operation: "validateSameVolume(undoAdapter)",
                path: restoreAnchor.resolvedPath,
                errnoCode: EXDEV
            )
        }

        self.trashAnchor = trashAnchor
        self.restoreAnchor = restoreAnchor
        self.denylist = denylist
    }

    /// 显式停用无清单源身份核验的单路径还原入口（fail-closed）。
    public func restoreItem(from trashPath: String, to originalPath: String) throws {
        throw SpaceGuardError.systemCallFailed(
            operation: "restoreItem(requiresVerifiedItem)",
            path: originalPath,
            errnoCode: ENOTSUP
        )
    }

    public func restoreItem(
        verifiedItem: OperationManifestItem,
        from trashPath: String,
        to originalPath: String
    ) throws {
        try PosixReadOnlyTargetProbe.withMaterializationDisabled {
            guard verifiedItem.identity.isConfirmed else {
                throw SpaceGuardError.toctouMismatch(
                    path: trashPath,
                    reason: "原清单条目缺少有效 FileIdentity，拒绝还原"
                )
            }

            let isDirectory = (verifiedItem.fileType == .directory)
            try denylist.validateDeletable(path: originalPath, isDirectory: isDirectory)
            try denylist.validateDeletable(path: trashPath, isDirectory: isDirectory)

            let originalComponents = try restoreAnchor.relativeComponents(for: originalPath)
            let itemComponents = try restoreAnchor.relativeComponents(for: verifiedItem.canonicalPath)
            guard originalComponents == itemComponents else {
                throw SpaceGuardError.toctouMismatch(
                    path: originalPath,
                    reason: "还原目标路径与原清单条目路径不一致，拒绝还原"
                )
            }

            let (trashParentFD, trashLeafName) = try trashAnchor.openRelativeParent(
                forChildPath: trashPath
            )
            try ScopedDirectoryAnchor.verifyTargetIdentity(
                in: trashParentFD.fd,
                leafName: trashLeafName,
                expectedItem: verifiedItem,
                errorPath: trashPath
            )

            let (restoreParentFD, restoreLeafName) = try restoreAnchor.openRelativeParent(
                forChildPath: originalPath
            )

            // 预检目的地严格 ENOENT（包括悬空软链也必须被 fstatat 拦截为冲突）
            var destStat = stat()
            errno = 0
            if Darwin.fstatat(restoreParentFD.fd, restoreLeafName, &destStat, AT_SYMLINK_NOFOLLOW) == 0 {
                throw SpaceGuardError.restoreConflict(originalPath: originalPath, trashPath: trashPath)
            }
            guard errno == ENOENT else {
                throw SpaceGuardError.restoreConflict(originalPath: originalPath, trashPath: trashPath)
            }

            errno = 0
            guard Darwin.renameatx_np(
                trashParentFD.fd,
                trashLeafName,
                restoreParentFD.fd,
                restoreLeafName,
                UInt32(RENAME_EXCL)
            ) == 0 else {
                let err = errno
                if err == EEXIST {
                    throw SpaceGuardError.restoreConflict(originalPath: originalPath, trashPath: trashPath)
                }
                throw ScopedDirectoryAnchor.mapPosixError(
                    err,
                    operation: "renameatx_np(RENAME_EXCL, undo)",
                    path: originalPath
                )
            }

            try ScopedDirectoryAnchor.verifyIdentityAfterRename(
                in: restoreParentFD.fd,
                leafName: restoreLeafName,
                expectedIdentity: verifiedItem.identity,
                errorPath: originalPath
            )
        }
    }
}
