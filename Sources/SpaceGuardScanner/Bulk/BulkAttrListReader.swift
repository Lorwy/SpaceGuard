import Darwin
import Foundation
import SpaceGuardCore

/// 基于 Darwin `getattrlistbulk` 的高速只读目录元数据批量读取器。
///
/// 设计原则：
/// - 严格在 `DatalessPolicyGuard.withMaterializationDisabled` 同步区间内执行所有系统调用，遵循 Apple TN3150。
/// - 单次 `open(..., O_RDONLY | O_DIRECTORY | O_NOFOLLOW)` + `getattrlistbulk` 批量获取目录项全部核心属性与 APFS 扩展标志。
/// - 若目标卷不支持 `FSOPT_ATTR_CMN_EXTENDED`（返回 `ENOTSUP` / `EINVAL`），自动回退到基础属性集并将 `cloneStatus` 保守置为 `.unknown`。
/// - 生产代码零强解包，所有 `errno` 均转为结构化 `SpaceGuardError` 或条目级不可访问占位。
public enum BulkAttrListReader {
    /// 单次 `getattrlistbulk` 接收缓冲区大小（128 KiB，兼顾 L2 缓存局部性与系统调用批次数）。
    private static let bulkBufferSize = 128 * 1024

    /// 采集指定路径的只读元数据（复用 `LocalPosixFileSystemSampler` 以确保根路径采样口径一致）。
    public static func sampleRootMetadata(
        at path: String,
        observedAt: Date,
        policyObserver: DatalessPolicyGuard.PolicyObserver? = nil
    ) -> Result<PosixSampledMetadata, SpaceGuardError> {
        LocalPosixFileSystemSampler(policyObserver: policyObserver).sampleMetadata(at: path, observedAt: observedAt)
    }

    /// 规范化扫描根路径（仅解析父目录别名，不跟随目标自身符号链接）。
    public static func canonicalizeRootPath(
        _ path: String,
        policyObserver: DatalessPolicyGuard.PolicyObserver? = nil
    ) -> String {
        LocalPosixFileSystemSampler(policyObserver: policyObserver).canonicalizeRootPath(path)
    }

    /// 获取路径所在卷 UUID。
    public static func volumeUUID(
        for path: String,
        policyObserver: DatalessPolicyGuard.PolicyObserver? = nil
    ) -> UUID? {
        LocalPosixFileSystemSampler(policyObserver: policyObserver).volumeUUID(for: path)
    }

    /// 使用 Darwin `getattrlistbulk` 批量枚举并采集目录直接子项的只读元数据。
    public static func listDirectory(
        at directoryPath: String,
        observedAt: Date,
        policyObserver: DatalessPolicyGuard.PolicyObserver? = nil
    ) -> Result<[PosixSampledMetadata], SpaceGuardError> {
        do {
            let entries = try DatalessPolicyGuard.withMaterializationDisabled(observer: policyObserver) {
                try listDirectorySync(at: directoryPath, observedAt: observedAt)
            }
            return .success(entries)
        } catch let error as SpaceGuardError {
            return .failure(error)
        } catch {
            return .failure(.systemCallFailed(operation: "getattrlistbulk", path: directoryPath, errnoCode: EIO))
        }
    }

    // MARK: - 同步底层读取实现（仅限在 DatalessPolicyGuard 内调用）

    private static func listDirectorySync(
        at directoryPath: String,
        observedAt: Date
    ) throws -> [PosixSampledMetadata] {
        errno = 0
        let fd = open(directoryPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        if fd < 0 {
            let err = errno
            throw mapErrno(err, operation: "open", path: directoryPath)
        }
        defer { _ = close(fd) }

        do {
            return try readBulkEntries(fd: fd, directoryPath: directoryPath, observedAt: observedAt, requestExtended: true)
        } catch let SpaceGuardError.systemCallFailed(_, _, errnoCode)
            where errnoCode == ENOTSUP || errnoCode == EINVAL {
            // 若文件系统不支持 FSOPT_ATTR_CMN_EXTENDED，重置目录偏移并回退至基础属性集（cloneStatus 保守为 .unknown）
            _ = lseek(fd, 0, SEEK_SET)
            return try readBulkEntries(fd: fd, directoryPath: directoryPath, observedAt: observedAt, requestExtended: false)
        }
    }

    private static func readBulkEntries(
        fd: Int32,
        directoryPath: String,
        observedAt: Date,
        requestExtended: Bool
    ) throws -> [PosixSampledMetadata] {
        var attrList = attrlist()
        attrList.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        var common: attrgroup_t = attrgroup_t(ATTR_CMN_RETURNED_ATTRS)
        common |= attrgroup_t(ATTR_CMN_NAME)
        common |= attrgroup_t(ATTR_CMN_DEVID)
        common |= attrgroup_t(ATTR_CMN_OBJTYPE)
        common |= attrgroup_t(ATTR_CMN_CRTIME)
        common |= attrgroup_t(ATTR_CMN_MODTIME)
        common |= attrgroup_t(ATTR_CMN_ACCTIME)
        common |= attrgroup_t(ATTR_CMN_FLAGS)
        common |= attrgroup_t(ATTR_CMN_ERROR)
        common |= attrgroup_t(ATTR_CMN_FILEID)
        attrList.commonattr = common

        var file: attrgroup_t = attrgroup_t(ATTR_FILE_LINKCOUNT)
        file |= attrgroup_t(ATTR_FILE_DATALENGTH)
        file |= attrgroup_t(ATTR_FILE_ALLOCSIZE)
        attrList.fileattr = file
        attrList.forkattr = requestExtended ? attrgroup_t(ATTR_CMNEXT_EXT_FLAGS) : 0

        let options: UInt64 = requestExtended ? UInt64(FSOPT_ATTR_CMN_EXTENDED) : 0
        let rawBuffer = UnsafeMutableRawBufferPointer.allocate(byteCount: bulkBufferSize, alignment: MemoryLayout<UInt64>.alignment)
        defer { rawBuffer.deallocate() }
        var results: [PosixSampledMetadata] = []

        while true {
            errno = 0
            guard let base = rawBuffer.baseAddress else { break }
            let count = getattrlistbulk(fd, &attrList, base, rawBuffer.count, options)

            if count < 0 {
                let err = errno
                throw mapErrno(err, operation: "getattrlistbulk", path: directoryPath)
            }
            if count == 0 {
                break
            }

            let constBuffer = UnsafeRawBufferPointer(rawBuffer)
            var offset = 0
            for _ in 0..<Int(count) {
                guard offset + MemoryLayout<UInt32>.size <= constBuffer.count else { break }
                let entryLength = Int(constBuffer.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
                guard entryLength >= MemoryLayout<UInt32>.size,
                      offset + entryLength <= constBuffer.count else {
                    break
                }

                let entryPtr = base.advanced(by: offset)
                if let parsed = parseEntry(
                    entryPtr: UnsafeRawPointer(entryPtr),
                    entryLength: entryLength,
                    directoryPath: directoryPath,
                    observedAt: observedAt,
                    extendedRequested: requestExtended
                ) {
                    results.append(parsed)
                }

                offset += entryLength
            }
        }

        return results
    }

    private static func parseEntry(
        entryPtr: UnsafeRawPointer,
        entryLength: Int,
        directoryPath: String,
        observedAt: Date,
        extendedRequested: Bool
    ) -> PosixSampledMetadata? {
        var cursor = MemoryLayout<UInt32>.size

        func readValue<T>(_ type: T.Type) -> T? {
            let size = MemoryLayout<T>.size
            guard cursor + size <= entryLength else { return nil }
            let val = entryPtr.loadUnaligned(fromByteOffset: cursor, as: T.self)
            cursor += size
            return val
        }

        guard let returned = readValue(attribute_set_t.self) else {
            return nil
        }

        // 1. 解析文件名（attrreference_t 的 dataoffset 相对于该字段自身起始地址）
        var entryName = ""
        if (returned.commonattr & attrgroup_t(ATTR_CMN_NAME)) != 0 {
            let fieldOffset = cursor
            guard let nameRef = readValue(attrreference_t.self) else { return nil }
            let strStart = fieldOffset + Int(nameRef.attr_dataoffset)
            let strLen = Int(nameRef.attr_length)
            if strStart >= 0, strLen > 0, strStart + strLen <= entryLength {
                let cStrPtr = entryPtr.advanced(by: strStart).assumingMemoryBound(to: CChar.self)
                entryName = String(cString: cStrPtr)
            }
        }

        if entryName.isEmpty || entryName == "." || entryName == ".." {
            return nil
        }

        let childPath = directoryPath == "/" ? "/\(entryName)" : "\(directoryPath)/\(entryName)"

        // 2. 按 sys/attr.h 标准顺序读取 commonattr 其余字段
        let devID: dev_t = (returned.commonattr & attrgroup_t(ATTR_CMN_DEVID)) != 0
            ? (readValue(dev_t.self) ?? 0)
            : 0

        let objTypeRaw: UInt32 = (returned.commonattr & attrgroup_t(ATTR_CMN_OBJTYPE)) != 0
            ? (readValue(UInt32.self) ?? 0)
            : 0

        let birthSpec: timespec? = (returned.commonattr & attrgroup_t(ATTR_CMN_CRTIME)) != 0
            ? readValue(timespec.self)
            : nil

        let modSpec: timespec? = (returned.commonattr & attrgroup_t(ATTR_CMN_MODTIME)) != 0
            ? readValue(timespec.self)
            : nil

        let accessSpec: timespec? = (returned.commonattr & attrgroup_t(ATTR_CMN_ACCTIME)) != 0
            ? readValue(timespec.self)
            : nil

        let flagsRaw: UInt32 = (returned.commonattr & attrgroup_t(ATTR_CMN_FLAGS)) != 0
            ? (readValue(UInt32.self) ?? 0)
            : 0

        let fileID: UInt64 = (returned.commonattr & attrgroup_t(ATTR_CMN_FILEID)) != 0
            ? (readValue(UInt64.self) ?? 0)
            : 0

        let entryErrno: UInt32 = (returned.commonattr & attrgroup_t(ATTR_CMN_ERROR)) != 0
            ? (readValue(UInt32.self) ?? 0)
            : 0

        // 若单条目报错（如权限不足或瞬间消失），与 P0 口径一致处理
        if entryErrno != 0 {
            let err = Int32(bitPattern: entryErrno)
            if err == ENOENT {
                return nil
            }
            let permState: PermissionState
            if err == EACCES || err == EPERM {
                permState = LocalPosixFileSystemSampler.isSIPProtectedPath(childPath, statFlags: flagsRaw)
                    ? .sipProtected
                    : .denied
            } else {
                permState = .unknown
            }
            return PosixSampledMetadata(
                path: childPath,
                name: entryName,
                identity: FileIdentity(volumeID: 0, fileID: 0),
                fileType: .unknown,
                logicalBytes: 0,
                allocatedBytes: 0,
                linkCount: 0,
                timestamps: TimestampSet(firstSeenAt: observedAt),
                flags: 0,
                datalessState: .unknown,
                cloneStatus: .unknown,
                permissionState: permState
            )
        }

        // 3. 解析 fileattr（仅普通文件会返回；严格按位掩码低位到高位顺序：LINKCOUNT(0x1) → ALLOCSIZE(0x4) → DATALENGTH(0x200)）
        let linkCount: UInt64 = (returned.fileattr & attrgroup_t(ATTR_FILE_LINKCOUNT)) != 0
            ? UInt64(readValue(UInt32.self) ?? 1)
            : 1

        let allocatedBytes: Int64 = (returned.fileattr & attrgroup_t(ATTR_FILE_ALLOCSIZE)) != 0
            ? Int64(readValue(off_t.self) ?? 0)
            : 0

        let logicalBytes: Int64 = (returned.fileattr & attrgroup_t(ATTR_FILE_DATALENGTH)) != 0
            ? Int64(readValue(off_t.self) ?? 0)
            : 0

        // 4. 解析 forkattr 扩展标志（APFS Clone / 共享块探测）
        var extendedFlags: UInt64?
        if extendedRequested && (returned.forkattr & attrgroup_t(ATTR_CMNEXT_EXT_FLAGS)) != 0 {
            extendedFlags = readValue(UInt64.self)
        }

        let fileType = mapObjType(objTypeRaw)
        let datalessState: DatalessState = (flagsRaw & UInt32(SF_DATALESS)) != 0 ? .dataless : .local

        let cloneStatus: CloneShareStatus
        if fileType == .regularFile && datalessState == .local {
            if let ext = extendedFlags {
                let shareMask = UInt64(EF_MAY_SHARE_BLOCKS | EF_SHARES_ALL_BLOCKS)
                cloneStatus = (ext & shareMask) != 0 ? .sharedClone : .exclusive
            } else {
                cloneStatus = .unknown
            }
        } else if fileType == .regularFile {
            cloneStatus = .unknown
        } else {
            cloneStatus = .exclusive
        }

        let timestamps = TimestampSet(
            createdAt: birthSpec.flatMap(dateFromTimespec),
            modifiedAt: modSpec.flatMap(dateFromTimespec),
            accessedAt: accessSpec.flatMap(dateFromTimespec),
            firstSeenAt: observedAt
        )

        return PosixSampledMetadata(
            path: childPath,
            name: entryName,
            identity: FileIdentity(volumeID: UInt64(UInt32(bitPattern: devID)), fileID: fileID),
            fileType: fileType,
            logicalBytes: logicalBytes,
            allocatedBytes: allocatedBytes,
            linkCount: linkCount,
            timestamps: timestamps,
            flags: UInt64(flagsRaw),
            datalessState: datalessState,
            cloneStatus: cloneStatus,
            permissionState: .accessible
        )
    }

    private static func mapObjType(_ raw: UInt32) -> FileEntryType {
        switch raw {
        case VREG.rawValue:
            return .regularFile
        case VDIR.rawValue:
            return .directory
        case VLNK.rawValue:
            return .symbolicLink
        case VFIFO.rawValue:
            return .fifo
        case VSOCK.rawValue:
            return .socket
        case VBLK.rawValue:
            return .blockDevice
        case VCHR.rawValue:
            return .characterDevice
        default:
            return .unknown
        }
    }

    private static func dateFromTimespec(_ spec: timespec) -> Date? {
        guard spec.tv_sec > 0 || (spec.tv_sec == 0 && spec.tv_nsec > 0) else {
            return nil
        }
        return Date(timeIntervalSince1970: TimeInterval(spec.tv_sec) + TimeInterval(spec.tv_nsec) / 1_000_000_000.0)
    }

    private static func mapErrno(_ err: Int32, operation: String, path: String) -> SpaceGuardError {
        if err == EACCES || err == EPERM {
            return .permissionDenied(path: path, errnoCode: err)
        }
        return .systemCallFailed(operation: operation, path: path, errnoCode: err)
    }
}
