import Darwin
import Foundation
import SpaceGuardCore

/// 单次 POSIX `lstat` 与云占位元数据采样结果。
public struct PosixSampledMetadata: Sendable, Hashable {
    /// 标准化路径（绝对路径）
    public let path: String

    /// 文件或目录名称
    public let name: String

    /// 文件系统底层唯一身份 `(volumeID, fileID)`
    public let identity: FileIdentity

    /// 条目类型（不跟随符号链接）
    public let fileType: FileEntryType

    /// 逻辑字节长度（`st_size`）
    public let logicalBytes: Int64

    /// 实际物理块占用字节数（`Int64(st_blocks) * 512`）
    public let allocatedBytes: Int64

    /// 硬链接计数（`st_nlink`）
    public let linkCount: UInt64

    /// 四时间维度（`birthtime`、`mtime`、`atime` 与 `firstSeenAt` 严格分离）
    public let timestamps: TimestampSet

    /// 原始 `st_flags` 标志位
    public let flags: UInt64

    /// 云占位状态（TN3150）
    public let datalessState: DatalessState

    /// 是否检测到 APFS Clone / 共享块提示（`EF_MAY_SHARE_BLOCKS`）
    public let isCloneOrSharedHint: Bool

    /// 权限状态
    public let permissionState: PermissionState

    /// 创建采样元数据记录。
    public init(
        path: String,
        name: String,
        identity: FileIdentity,
        fileType: FileEntryType,
        logicalBytes: Int64,
        allocatedBytes: Int64,
        linkCount: UInt64,
        timestamps: TimestampSet,
        flags: UInt64,
        datalessState: DatalessState,
        isCloneOrSharedHint: Bool,
        permissionState: PermissionState
    ) {
        self.path = path
        self.name = name
        self.identity = identity
        self.fileType = fileType
        self.logicalBytes = logicalBytes
        self.allocatedBytes = allocatedBytes
        self.linkCount = linkCount
        self.timestamps = timestamps
        self.flags = flags
        self.datalessState = datalessState
        self.isCloneOrSharedHint = isCloneOrSharedHint
        self.permissionState = permissionState
    }
}

/// 只读文件系统采样器抽象（支持本地 POSIX 实现与测试替身注入）。
public protocol FileSystemSampling: Sendable {
    /// 采集指定路径的只读元数据（绝不跟随符号链接，绝不打开文件内容）。
    func sampleMetadata(at path: String, observedAt: Date) -> Result<PosixSampledMetadata, SpaceGuardError>

    /// 枚举指定目录的直接子项并采集各自的只读元数据。
    func listDirectory(at path: String, observedAt: Date) -> Result<[PosixSampledMetadata], SpaceGuardError>

    /// 获取指定路径所在卷的 UUID（若不可用则返回 `nil`）。
    func volumeUUID(for path: String) -> UUID?
}

/// 基于 Darwin `lstat`、`getattrlist(FSOPT_NOFOLLOW)` 与 `FileManager.contentsOfDirectory` 的只读本地采样器。
///
/// 所有同步 I/O 均在 `DatalessPolicyGuard.withMaterializationDisabled` 区间内执行，
/// 遵循 Apple TN3150，绝不触发云占位文件隐式下载。
public struct LocalPosixFileSystemSampler: FileSystemSampling, Sendable {
    private let policyObserver: DatalessPolicyGuard.PolicyObserver?

    /// 创建本地 POSIX 采样器。
    /// - Parameter policyObserver: 可选 TN3150 策略观测回调，主要用于单元测试验证。
    public init(policyObserver: DatalessPolicyGuard.PolicyObserver? = nil) {
        self.policyObserver = policyObserver
    }

    public func sampleMetadata(at path: String, observedAt: Date) -> Result<PosixSampledMetadata, SpaceGuardError> {
        do {
            let metadata = try DatalessPolicyGuard.withMaterializationDisabled(observer: policyObserver) {
                try Self.readMetadataSync(at: path, preloadedValues: nil, observedAt: observedAt)
            }
            return .success(metadata)
        } catch let error as SpaceGuardError {
            return .failure(error)
        } catch {
            return .failure(Self.mapFoundationError(error, operation: "lstat", path: path))
        }
    }

    public func listDirectory(at path: String, observedAt: Date) -> Result<[PosixSampledMetadata], SpaceGuardError> {
        do {
            let children = try DatalessPolicyGuard.withMaterializationDisabled(observer: policyObserver) {
                try Self.listDirectorySync(at: path, observedAt: observedAt)
            }
            return .success(children)
        } catch let error as SpaceGuardError {
            return .failure(error)
        } catch {
            return .failure(Self.mapFoundationError(error, operation: "contentsOfDirectory", path: path))
        }
    }

    public func volumeUUID(for path: String) -> UUID? {
        do {
            return try DatalessPolicyGuard.withMaterializationDisabled(observer: policyObserver) {
                let url = URL(fileURLWithPath: path)
                let values = try? url.resourceValues(forKeys: [.volumeUUIDStringKey])
                guard let uuidString = values?.volumeUUIDString else {
                    return nil
                }
                return UUID(uuidString: uuidString)
            }
        } catch {
            return nil
        }
    }

    // MARK: - 同步 POSIX 实现（仅限在 DatalessPolicyGuard 内调用）

    private static let prefetchedKeys: [URLResourceKey] = [
        .isUbiquitousItemKey,
        .ubiquitousItemDownloadingStatusKey
    ]

    private static func listDirectorySync(at path: String, observedAt: Date) throws -> [PosixSampledMetadata] {
        let dirURL = URL(fileURLWithPath: path, isDirectory: true)
        let urls: [URL]
        do {
            // 传入空 options 确保保留隐藏文件（如 .git / .Trash / ~/.cache），完整核算空间占用
            urls = try FileManager.default.contentsOfDirectory(
                at: dirURL,
                includingPropertiesForKeys: prefetchedKeys,
                options: []
            )
        } catch {
            throw mapFoundationError(error, operation: "contentsOfDirectory", path: path)
        }

        var results: [PosixSampledMetadata] = []
        results.reserveCapacity(urls.count)

        for childURL in urls {
            let childPath = childURL.path
            let resourceValues = try? childURL.resourceValues(forKeys: Set(prefetchedKeys))
            do {
                let item = try readMetadataSync(
                    at: childPath,
                    preloadedValues: resourceValues,
                    observedAt: observedAt
                )
                results.append(item)
            } catch let error as SpaceGuardError {
                // 若子项在枚举后瞬间消失（ENOENT），跳过而不中断整个目录；其他权限缺口则保留占位缺口记录
                switch error {
                case let .systemCallFailed(_, _, errnoCode) where errnoCode == ENOENT:
                    continue
                case .permissionDenied:
                    results.append(
                        makeInaccessiblePlaceholder(
                            path: childPath,
                            observedAt: observedAt,
                            permissionState: isSIPProtectedPath(childPath) ? .sipProtected : .denied
                        )
                    )
                default:
                    results.append(
                        makeInaccessiblePlaceholder(
                            path: childPath,
                            observedAt: observedAt,
                            permissionState: .unknown
                        )
                    )
                }
            }
        }

        return results
    }

    private static func readMetadataSync(
        at path: String,
        preloadedValues: URLResourceValues?,
        observedAt: Date
    ) throws -> PosixSampledMetadata {
        var statBuf = stat()
        errno = 0
        guard lstat(path, &statBuf) == 0 else {
            let err = errno
            throw mapErrno(err, operation: "lstat", path: path)
        }

        let fileType = mapFileType(statBuf.st_mode)
        let statFlags = UInt32(statBuf.st_flags)
        let volumeID = UInt64(UInt32(bitPattern: statBuf.st_dev))
        let fileID = UInt64(statBuf.st_ino)
        let logicalBytes = Int64(statBuf.st_size)
        let allocatedBytes = Int64(statBuf.st_blocks) * 512
        let linkCount = UInt64(statBuf.st_nlink)

        let timestamps = TimestampSet(
            createdAt: dateFromTimespec(statBuf.st_birthtimespec),
            modifiedAt: dateFromTimespec(statBuf.st_mtimespec),
            accessedAt: dateFromTimespec(statBuf.st_atimespec),
            firstSeenAt: observedAt
        )

        // 仅对普通文件与目录尝试读取轻量的云占位属性，符号链接绝不跟随
        let datalessState: DatalessState
        if (statFlags & UInt32(SF_DATALESS)) != 0 {
            datalessState = .dataless
        } else if fileType == .regularFile || fileType == .directory {
            let values: URLResourceValues?
            var metadataUnavailable = false
            if let preloadedValues {
                values = preloadedValues
            } else {
                do {
                    values = try URL(fileURLWithPath: path).resourceValues(forKeys: Set(prefetchedKeys))
                } catch {
                    values = nil
                    metadataUnavailable = true
                }
            }
            datalessState = DatalessPolicyGuard.classifyDatalessState(
                statFlags: statFlags,
                isUbiquitousItem: values?.isUbiquitousItem,
                downloadingStatus: values?.ubiquitousItemDownloadingStatus,
                metadataUnavailable: metadataUnavailable
            )
        } else {
            datalessState = .local
        }

        // 对非云占位的普通文件只读探测 APFS 共享块 / Clone 标记（FSOPT_NOFOLLOW）
        let isCloneOrShared = (fileType == .regularFile && datalessState == .local)
            ? detectSharedBlocksNoFollow(at: path)
            : false

        let entryName = extractEntryName(from: path)

        return PosixSampledMetadata(
            path: path,
            name: entryName,
            identity: FileIdentity(volumeID: volumeID, fileID: fileID),
            fileType: fileType,
            logicalBytes: logicalBytes,
            allocatedBytes: allocatedBytes,
            linkCount: linkCount,
            timestamps: timestamps,
            flags: UInt64(statFlags),
            datalessState: datalessState,
            isCloneOrSharedHint: isCloneOrShared,
            permissionState: .accessible
        )
    }

    /// 通过 `getattrlist(..., FSOPT_NOFOLLOW)` 只读查询 `ATTR_CMNEXT_EXT_FLAGS` 是否包含 `EF_MAY_SHARE_BLOCKS` 或 `EF_SHARES_ALL_BLOCKS`。
    private static func detectSharedBlocksNoFollow(at path: String) -> Bool {
        struct ExtendedFlagsBuffer {
            var length: UInt32 = 0
            var extendedFlags: UInt64 = 0
        }

        var attrList = attrlist()
        attrList.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        attrList.forkattr = attrgroup_t(ATTR_CMNEXT_EXT_FLAGS)

        var buffer = ExtendedFlagsBuffer()
        let result = getattrlist(
            path,
            &attrList,
            &buffer,
            MemoryLayout<ExtendedFlagsBuffer>.size,
            UInt32(FSOPT_NOFOLLOW)
        )
        guard result == 0 else {
            return false
        }
        let shareMask = UInt64(EF_MAY_SHARE_BLOCKS | EF_SHARES_ALL_BLOCKS)
        return (buffer.extendedFlags & shareMask) != 0
    }

    private static func mapFileType(_ mode: mode_t) -> FileEntryType {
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

    private static func dateFromTimespec(_ spec: timespec) -> Date? {
        // 过滤未初始化或非法时间（如 tv_sec == 0 && tv_nsec == 0）
        guard spec.tv_sec > 0 || (spec.tv_sec == 0 && spec.tv_nsec > 0) else {
            return nil
        }
        let seconds = TimeInterval(spec.tv_sec) + TimeInterval(spec.tv_nsec) / 1_000_000_000.0
        return Date(timeIntervalSince1970: seconds)
    }

    private static func extractEntryName(from path: String) -> String {
        if path == "/" {
            return "/"
        }
        let component = URL(fileURLWithPath: path).lastPathComponent
        return component.isEmpty ? path : component
    }

    private static func makeInaccessiblePlaceholder(
        path: String,
        observedAt: Date,
        permissionState: PermissionState
    ) -> PosixSampledMetadata {
        PosixSampledMetadata(
            path: path,
            name: extractEntryName(from: path),
            identity: FileIdentity(volumeID: 0, fileID: 0),
            fileType: .unknown,
            logicalBytes: 0,
            allocatedBytes: 0,
            linkCount: 0,
            timestamps: TimestampSet(firstSeenAt: observedAt),
            flags: 0,
            datalessState: .unknown,
            isCloneOrSharedHint: false,
            permissionState: permissionState
        )
    }

    /// 判断路径是否处于 SIP 保护区或系统只读区。
    public static func isSIPProtectedPath(_ path: String, statFlags: UInt32 = 0) -> Bool {
        if (statFlags & UInt32(SF_RESTRICTED)) != 0 {
            return true
        }
        let sipPrefixes = ["/System", "/bin", "/sbin"]
        for prefix in sipPrefixes {
            if path == prefix || path.hasPrefix(prefix + "/") {
                return true
            }
        }
        if (path == "/usr" || path.hasPrefix("/usr/")) && !(path == "/usr/local" || path.hasPrefix("/usr/local/")) {
            return true
        }
        return false
    }

    private static func mapErrno(_ err: Int32, operation: String, path: String) -> SpaceGuardError {
        if err == EACCES || err == EPERM {
            return .permissionDenied(path: path, errnoCode: err)
        }
        return .systemCallFailed(operation: operation, path: path, errnoCode: err)
    }

    private static func mapFoundationError(_ error: Error, operation: String, path: String) -> SpaceGuardError {
        let nsError = error as NSError
        if nsError.domain == NSPOSIXErrorDomain {
            return mapErrno(Int32(nsError.code), operation: operation, path: path)
        }
        if nsError.domain == NSCocoaErrorDomain {
            if nsError.code == NSFileReadNoPermissionError || nsError.code == NSFileWriteNoPermissionError {
                return .permissionDenied(path: path, errnoCode: EACCES)
            }
            if nsError.code == NSFileReadNoSuchFileError || nsError.code == NSFileNoSuchFileError {
                return .systemCallFailed(operation: operation, path: path, errnoCode: ENOENT)
            }
        }
        return .systemCallFailed(operation: operation, path: path, errnoCode: EIO)
    }
}
