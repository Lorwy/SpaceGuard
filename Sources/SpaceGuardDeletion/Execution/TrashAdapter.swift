import Darwin
import Foundation
import SpaceGuardCore

/// 非提权废纸篓适配器协议。
///
/// 实现者必须仅将已核验的目标移入废纸篓或安全隔离区，**严禁**执行永久删除（`removeItem`/`unlink`）、
/// 自动清空废纸篓、申请提权或绕过 TCC 权限门禁。
public protocol TrashAdapting: Sendable {
    /// 将已通过执行前核验的目标移入废纸篓，并返回落盘后的废纸篓目标路径。
    /// - Parameter verifiedPath: 经过执行前复核与 Denylist 校验的绝对路径。
    /// - Returns: 移入废纸篓后的目标绝对路径。
    func moveToTrash(at verifiedPath: String) throws -> String
}

/// 基于系统 `FileManager.default.trashItem(at:resultingItemURL:)` 的非提权废纸篓适配器。
public struct SystemFileManagerTrashAdapter: TrashAdapting, Sendable {
    /// 创建系统废纸篓适配器。
    public init() {}

    public func moveToTrash(at verifiedPath: String) throws -> String {
        let sourceURL = URL(fileURLWithPath: verifiedPath)
        var resultingURL: NSURL?
        do {
            try FileManager.default.trashItem(at: sourceURL, resultingItemURL: &resultingURL)
        } catch let error as SpaceGuardError {
            throw error
        } catch {
            throw mapFileManagerError(error, operation: "trashItem", path: verifiedPath)
        }

        guard let trashedPath = resultingURL?.path, !trashedPath.isEmpty else {
            throw SpaceGuardError.systemCallFailed(
                operation: "trashItem",
                path: verifiedPath,
                errnoCode: EIO
            )
        }
        return trashedPath
    }
}

/// 仅用于合成目录单元测试的模拟废纸篓适配器。
///
/// 将目标移动至指定的临时测试废纸篓目录，绝不触发真实系统废纸篓或永久删除文件。
public struct SimulatedDirectoryTrashAdapter: TrashAdapting, Sendable {
    /// 模拟废纸篓根目录
    public let trashDirectoryURL: URL

    /// 创建模拟废纸篓适配器。
    /// - Parameter trashDirectoryURL: 临时测试废纸篓目录 URL。
    public init(trashDirectoryURL: URL) {
        self.trashDirectoryURL = trashDirectoryURL
    }

    public func moveToTrash(at verifiedPath: String) throws -> String {
        let fileManager = FileManager.default
        do {
            try fileManager.createDirectory(at: trashDirectoryURL, withIntermediateDirectories: true)
        } catch {
            throw mapFileManagerError(error, operation: "createDirectory", path: trashDirectoryURL.path)
        }

        let sourceURL = URL(fileURLWithPath: verifiedPath)
        let uniqueName = "\(UUID().uuidString)-\(sourceURL.lastPathComponent)"
        let destinationURL = trashDirectoryURL.appendingPathComponent(uniqueName)

        do {
            try fileManager.moveItem(at: sourceURL, to: destinationURL)
        } catch {
            throw mapFileManagerError(error, operation: "moveItem", path: verifiedPath)
        }
        return destinationURL.path
    }
}

/// 卷可用容量只读测量协议。
///
/// 用于在删除前后实测卷可用空间变化；若任意一侧不可测或系统查询失败，必须返回 `nil`，
/// 严禁使用估算值或逻辑字节大小伪造实测释放量。
public protocol VolumeCapacityMeasuring: Sendable {
    /// 查询指定路径所在卷的当前可用字节数。
    /// - Parameter path: 目标文件或所在目录路径。
    /// - Returns: 当前卷可用字节数；不可测时返回 `nil`。
    func availableCapacityBytes(forPath path: String) -> Int64?
}

/// 基于 `URLResourceValues`（`volumeAvailableCapacityForImportantUsageKey` / `volumeAvailableCapacityKey`）的真实卷容量测量器。
public struct SystemVolumeCapacityMeasurer: VolumeCapacityMeasuring, Sendable {
    /// 创建系统卷容量测量器。
    public init() {}

    public func availableCapacityBytes(forPath path: String) -> Int64? {
        let candidateURL = existingAnchorURL(forPath: path)
        guard let values = try? candidateURL.resourceValues(forKeys: [
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeAvailableCapacityKey
        ]) else {
            return nil
        }

        if let importantCapacity = values.volumeAvailableCapacityForImportantUsage, importantCapacity >= 0 {
            return importantCapacity
        }
        if let standardCapacity = values.volumeAvailableCapacity, standardCapacity >= 0 {
            return Int64(standardCapacity)
        }
        return nil
    }

    private func existingAnchorURL(forPath path: String) -> URL {
        var current = URL(fileURLWithPath: path)
        var statBuf = stat()
        while current.path != "/" {
            if lstat(current.path, &statBuf) == 0 {
                return current
            }
            current.deleteLastPathComponent()
        }
        return current
    }
}

/// 基于 POSIX `lstat`（不跟随符号链接）与 TN3150 防实体化策略的只读实时目标探针。
///
/// 全程在禁用线程级 `IOPOL_MATERIALIZE_DATALESS_FILES` 策略区间内执行只读元数据采样，
/// 绝不触发 iCloud 云占位文件下载，绝不打开或修改文件内容。
public struct PosixReadOnlyTargetProbe: ReadOnlyTargetProbing, Sendable {
    /// 创建 POSIX 只读目标探针。
    public init() {}

    public func probe(item: OperationManifestItem) throws -> LiveTargetObservation? {
        try withMaterializationDisabled {
            var statBuf = stat()
            errno = 0
            guard lstat(item.canonicalPath, &statBuf) == 0 else {
                let err = errno
                if err == ENOENT || err == ENOTDIR {
                    return nil
                }
                if err == EACCES || err == EPERM {
                    throw SpaceGuardError.permissionDenied(path: item.canonicalPath, errnoCode: err)
                }
                throw SpaceGuardError.systemCallFailed(operation: "lstat", path: item.canonicalPath, errnoCode: err)
            }

            let fileType = mapPosixFileType(statBuf.st_mode)
            let volumeID = UInt64(UInt32(bitPattern: statBuf.st_dev))
            let fileID = UInt64(statBuf.st_ino)
            let logicalBytes = Int64(statBuf.st_size)
            let modifiedAt = dateFromTimespec(statBuf.st_mtimespec)
            let resolvedPath = resolvePathForVerification(
                canonicalPath: item.canonicalPath,
                fileType: fileType
            )

            return LiveTargetObservation(
                resolvedPath: resolvedPath,
                observedIdentity: FileIdentity(volumeID: volumeID, fileID: fileID),
                observedFileType: fileType,
                observedLogicalBytes: logicalBytes,
                observedModifiedAt: modifiedAt
            )
        }
    }

    /// 解析用于 Denylist 复核的路径：
    /// - 符号链接：尝试 `realpath` 解析其最终目标以防止通过软链逃逸受保护目录；若为悬空软链，则解析父目录 `realpath` + 自身名称；
    /// - 非符号链接：解析 `realpath`（失败时回退为父目录解析或原路径）。
    private func resolvePathForVerification(canonicalPath: String, fileType: FileEntryType) -> String {
        if let resolved = realPathSync(canonicalPath) {
            return resolved
        }
        let url = URL(fileURLWithPath: canonicalPath)
        let parentPath = url.deletingLastPathComponent().path
        if fileType == .symbolicLink || !parentPath.isEmpty,
           let resolvedParent = realPathSync(parentPath) {
            return URL(fileURLWithPath: resolvedParent)
                .appendingPathComponent(url.lastPathComponent)
                .path
        }
        return canonicalPath
    }

    private func realPathSync(_ path: String) -> String? {
        guard let cResolved = realpath(path, nil) else {
            return nil
        }
        defer { free(cResolved) }
        return String(cString: cResolved)
    }

    private func mapPosixFileType(_ mode: mode_t) -> FileEntryType {
        switch mode & S_IFMT {
        case S_IFREG:
            return .regularFile
        case S_IFDIR:
            return .directory
        case S_IFLNK:
            return .symbolicLink
        case S_IFIFO:
            return .fifo
        case S_IFSOCK:
            return .socket
        case S_IFBLK:
            return .blockDevice
        case S_IFCHR:
            return .characterDevice
        default:
            return .unknown
        }
    }

    private func dateFromTimespec(_ ts: timespec) -> Date {
        let interval = TimeInterval(ts.tv_sec) + TimeInterval(ts.tv_nsec) / 1_000_000_000.0
        return Date(timeIntervalSince1970: interval)
    }

    private func withMaterializationDisabled<T>(_ body: () throws -> T) throws -> T {
        errno = 0
        let previousPolicy = getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD)
        if previousPolicy == -1 {
            let err = errno
            throw SpaceGuardError.systemCallFailed(
                operation: "getiopolicy_np",
                path: "",
                errnoCode: err
            )
        }

        if previousPolicy != IOPOL_MATERIALIZE_DATALESS_FILES_OFF {
            errno = 0
            if setiopolicy_np(
                IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES,
                IOPOL_SCOPE_THREAD,
                IOPOL_MATERIALIZE_DATALESS_FILES_OFF
            ) == -1 {
                let err = errno
                throw SpaceGuardError.systemCallFailed(
                    operation: "setiopolicy_np",
                    path: "",
                    errnoCode: err
                )
            }
        }

        defer {
            if previousPolicy != IOPOL_MATERIALIZE_DATALESS_FILES_OFF {
                _ = setiopolicy_np(
                    IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES,
                    IOPOL_SCOPE_THREAD,
                    previousPolicy
                )
            }
        }

        return try body()
    }
}

/// 将 Foundation 文件系统错误映射为结构化 `SpaceGuardError`。
func mapFileManagerError(_ error: Error, operation: String, path: String) -> SpaceGuardError {
    let nsError = error as NSError
    if nsError.domain == NSPOSIXErrorDomain {
        let code = Int32(nsError.code)
        if code == EACCES || code == EPERM {
            return .permissionDenied(path: path, errnoCode: code)
        }
        return .systemCallFailed(operation: operation, path: path, errnoCode: code)
    }
    if nsError.domain == NSCocoaErrorDomain {
        if nsError.code == NSFileReadNoPermissionError || nsError.code == NSFileWriteNoPermissionError {
            return .permissionDenied(path: path, errnoCode: EACCES)
        }
        if nsError.code == NSFileNoSuchFileError || nsError.code == NSFileReadNoSuchFileError {
            return .systemCallFailed(operation: operation, path: path, errnoCode: ENOENT)
        }
    }
    return .systemCallFailed(operation: operation, path: path, errnoCode: Int32(nsError.code))
}
