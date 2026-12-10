import Darwin
import Foundation
import SpaceGuardCore

/// 并发目录枚举时的受信目录身份锚点（防止入队到打开窗口期的目录替换/跨卷/云占位漂移）。
public struct BulkDirectoryAnchor: Sendable, Hashable {
    /// 目录标准化路径
    public let path: String

    /// 父级或根采样观测到的预期文件系统身份 `(volumeID, fileID)`
    public let expectedIdentity: FileIdentity

    /// 本次扫描起始根卷设备号
    public let expectedRootVolumeID: UInt64

    /// 是否允许跨越挂载点
    public let followMountPoints: Bool

    /// 创建目录身份锚点。
    public init(
        path: String,
        expectedIdentity: FileIdentity,
        expectedRootVolumeID: UInt64,
        followMountPoints: Bool
    ) {
        self.path = path
        self.expectedIdentity = expectedIdentity
        self.expectedRootVolumeID = expectedRootVolumeID
        self.followMountPoints = followMountPoints
    }
}

/// 单次目录 `getattrlistbulk` 枚举的完整结果（包含正常条目与条目级解析缺口）。
public struct BulkDirectoryListing: Sendable, Hashable {
    /// 成功解析或可定位的采样条目
    public let entries: [PosixSampledMetadata]

    /// 枚举/解码过程中发现的条目级缺口（如属性截断、名称解码失败、缺失属性补取失败）
    public let entryGaps: [ScanGapRecord]

    public init(entries: [PosixSampledMetadata], entryGaps: [ScanGapRecord]) {
        self.entries = entries
        self.entryGaps = entryGaps
    }
}

/// 基于 Darwin `getattrlistbulk` 的高速只读目录元数据批量读取器。
///
/// 设计原则：
/// - 严格在 `DatalessPolicyGuard.withMaterializationDisabled` 同步区间内执行所有系统调用，遵循 Apple TN3150。
/// - 打开目录后立即通过 `fstat(fd, ...)` 核对目录身份 `(volumeID, fileID)`、卷边界与 `SF_DATALESS` 驻留状态。
/// - `ATTR_CMN_NAME` 严格按 `attrreference_t` 的 `attr_dataoffset` + `attr_length` 有界解码，绝不使用无界 C 字符串。
/// - 缺失必要属性时使用 `fstatat(fd, ..., AT_SYMLINK_NOFOLLOW)` 同步补取；补取失败或记录损坏严格记入 `CoverageGap`，绝不默认补零。
public enum BulkAttrListReader {
    /// 单次 `getattrlistbulk` 接收缓冲区大小（128 KiB）。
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

    /// 结合目录锚点校验与 Darwin `getattrlistbulk` 批量枚举目录直接子项。
    public static func listDirectory(
        anchor: BulkDirectoryAnchor,
        observedAt: Date,
        policyObserver: DatalessPolicyGuard.PolicyObserver? = nil
    ) -> Result<BulkDirectoryListing, SpaceGuardError> {
        do {
            let listing = try DatalessPolicyGuard.withMaterializationDisabled(observer: policyObserver) {
                try listDirectorySync(anchor: anchor, observedAt: observedAt)
            }
            return .success(listing)
        } catch let error as SpaceGuardError {
            return .failure(error)
        } catch {
            return .failure(.systemCallFailed(operation: "getattrlistbulk", path: anchor.path, errnoCode: EIO))
        }
    }

    // MARK: - 同步底层读取与身份锚定校验（仅限在 DatalessPolicyGuard 内调用）

    private static func listDirectorySync(
        anchor: BulkDirectoryAnchor,
        observedAt: Date
    ) throws -> BulkDirectoryListing {
        errno = 0
        let fd = open(anchor.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        if fd < 0 {
            let err = errno
            throw mapErrno(err, operation: "open", path: anchor.path)
        }
        defer { _ = close(fd) }

        // 打开后立即通过 fstat(fd) 核对目录身份、卷边界与云占位状态（防止 TOCTOU 目录替换）
        try verifyDirectoryAnchor(fd: fd, anchor: anchor)

        return try fromOpenedDirectory(fd: fd, path: anchor.path, observedAt: observedAt, entryLimit: nil)
    }

    /// 仅供已验证目录句柄的选定目录采样器复用；调用者保持 TN3150 同步区间和句柄所有权。
    static func listSelectedDirectory(
        descriptor: Int32,
        anchor: BulkDirectoryAnchor,
        observedAt: Date,
        maximumEntries: Int
    ) throws -> BulkDirectoryListing {
        try verifyDirectoryAnchor(fd: descriptor, anchor: anchor)
        return try fromOpenedDirectory(fd: descriptor, path: anchor.path, observedAt: observedAt, entryLimit: maximumEntries)
    }

    static func selectedRootMetadata(from st: stat, path: String, observedAt: Date) -> PosixSampledMetadata {
        makeMetadataFromSingleStat(st, path: path, name: URL(fileURLWithPath: path).lastPathComponent, observedAt: observedAt)
    }

    private static func fromOpenedDirectory(
        fd: Int32, path: String, observedAt: Date, entryLimit: Int?
    ) throws -> BulkDirectoryListing {
        do {
            return try readBulkEntries(
                fd: fd, directoryPath: path, observedAt: observedAt, requestExtended: true, entryLimit: entryLimit
            )
        } catch let SpaceGuardError.systemCallFailed(_, _, errnoCode)
            where errnoCode == ENOTSUP || errnoCode == EINVAL {
            // 若文件系统不支持扩展属性，重置目录偏移并回退，cloneStatus 保守为未知。
            let offset = lseek(fd, 0, SEEK_SET)
            if entryLimit != nil, offset != 0 {
                throw mapErrno(offset < 0 ? errno : EIO, operation: "selectedDirectory.rewind", path: path)
            }
            return try readBulkEntries(
                fd: fd, directoryPath: path, observedAt: observedAt, requestExtended: false, entryLimit: entryLimit
            )
        }
    }

    private static func verifyDirectoryAnchor(fd: Int32, anchor: BulkDirectoryAnchor) throws {
        var dirStat = stat()
        errno = 0
        guard fstat(fd, &dirStat) == 0 else {
            let err = errno
            throw mapErrno(err, operation: "fstat", path: anchor.path)
        }

        guard (dirStat.st_mode & S_IFMT) == S_IFDIR else {
            throw SpaceGuardError.systemCallFailed(
                operation: "fstat.notDirectory",
                path: anchor.path,
                errnoCode: ENOTDIR
            )
        }

        let actualVolumeID = UInt64(UInt32(bitPattern: dirStat.st_dev))
        let actualFileID = UInt64(dirStat.st_ino)

        if actualVolumeID != anchor.expectedIdentity.volumeID || actualFileID != anchor.expectedIdentity.fileID {
            throw SpaceGuardError.systemCallFailed(
                operation: "fstat.anchorMismatch",
                path: anchor.path,
                errnoCode: EBADF
            )
        }

        if !anchor.followMountPoints && actualVolumeID != anchor.expectedRootVolumeID {
            throw SpaceGuardError.systemCallFailed(
                operation: "fstat.volumeBoundaryMismatch",
                path: anchor.path,
                errnoCode: EXDEV
            )
        }

        if (UInt32(dirStat.st_flags) & UInt32(SF_DATALESS)) != 0 {
            throw SpaceGuardError.systemCallFailed(
                operation: "fstat.datalessDirectory",
                path: anchor.path,
                errnoCode: EAGAIN
            )
        }
    }

    private static func readBulkEntries(
        fd: Int32,
        directoryPath: String,
        observedAt: Date,
        requestExtended: Bool,
        entryLimit: Int?
    ) throws -> BulkDirectoryListing {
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
        common |= attrgroup_t(ATTR_CMN_FILEID)
        common |= attrgroup_t(ATTR_CMN_ERROR)
        attrList.commonattr = common

        var file: attrgroup_t = attrgroup_t(ATTR_FILE_LINKCOUNT)
        file |= attrgroup_t(ATTR_FILE_ALLOCSIZE)
        file |= attrgroup_t(ATTR_FILE_DATALENGTH)
        attrList.fileattr = file
        attrList.forkattr = requestExtended ? attrgroup_t(ATTR_CMNEXT_EXT_FLAGS) : 0

        let options: UInt64 = requestExtended ? UInt64(FSOPT_ATTR_CMN_EXTENDED) : 0
        let rawBuffer = UnsafeMutableRawBufferPointer.allocate(
            byteCount: bulkBufferSize,
            alignment: MemoryLayout<UInt64>.alignment
        )
        defer { rawBuffer.deallocate() }

        var entries: [PosixSampledMetadata] = []
        var entryGaps: [ScanGapRecord] = []
        var consumedRecords = 0

        while true {
            if entryLimit != nil, Task.isCancelled {
                throw SpaceGuardError.systemCallFailed(
                    operation: "selectedDirectory.cancelled", path: directoryPath, errnoCode: ECANCELED
                )
            }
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

            if let entryLimit {
                guard Int(count) <= entryLimit - consumedRecords else {
                    throw SpaceGuardError.systemCallFailed(
                        operation: "selectedDirectory.entryLimit", path: directoryPath, errnoCode: EOVERFLOW
                    )
                }
                consumedRecords += Int(count)
            }

            let parsedBatch = parseBulkBuffer(
                buffer: UnsafeRawBufferPointer(rawBuffer),
                entryCount: Int(count),
                directoryPath: directoryPath,
                observedAt: observedAt,
                extendedRequested: requestExtended,
                reportsVanishedEntries: entryLimit != nil,
                fallbackStatProvider: { entryName in
                    if entryLimit != nil, !SelectedDirectorySampler.isComponent(entryName) {
                        return .failure(EINVAL)
                    }
                    return readFallbackStatAt(dirFD: fd, entryName: entryName)
                }
            )
            entries.append(contentsOf: parsedBatch.entries)
            entryGaps.append(contentsOf: parsedBatch.entryGaps)
        }

        return BulkDirectoryListing(entries: entries, entryGaps: entryGaps)
    }

    // MARK: - 缓冲区解析（internal 供单元测试构造损坏帧与缺失属性场景）

    enum FallbackStatOutcome {
        case success(stat)
        case failure(Int32)
    }

    typealias FallbackStatProvider = (_ entryName: String) -> FallbackStatOutcome

    static func parseBulkBuffer(
        buffer: UnsafeRawBufferPointer,
        entryCount: Int,
        directoryPath: String,
        observedAt: Date,
        extendedRequested: Bool,
        reportsVanishedEntries: Bool = false,
        fallbackStatProvider: FallbackStatProvider
    ) -> BulkDirectoryListing {
        var entries: [PosixSampledMetadata] = []
        var entryGaps: [ScanGapRecord] = []

        guard let basePtr = buffer.baseAddress, entryCount >= 0 else {
            entryGaps.append(
                ScanGapRecord(
                    path: directoryPath,
                    kind: .ioError,
                    permissionState: .unknown,
                    errnoCode: EBADMSG,
                    message: "getattrlistbulk 返回缓冲区无效：\(directoryPath)"
                )
            )
            return BulkDirectoryListing(entries: entries, entryGaps: entryGaps)
        }

        var offset = 0
        for index in 0..<entryCount {
            guard offset + MemoryLayout<UInt32>.size <= buffer.count else {
                entryGaps.append(
                    ScanGapRecord(
                        path: directoryPath,
                        kind: .ioError,
                        permissionState: .unknown,
                        errnoCode: EBADMSG,
                        message: "getattrlistbulk 缓冲区头部截断 (index=\(index))：\(directoryPath)"
                    )
                )
                break
            }

            let entryLength = Int(buffer.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
            guard entryLength >= MemoryLayout<UInt32>.size,
                  offset + entryLength <= buffer.count else {
                entryGaps.append(
                    ScanGapRecord(
                        path: directoryPath,
                        kind: .ioError,
                        permissionState: .unknown,
                        errnoCode: EBADMSG,
                        message: "getattrlistbulk 条目长度越界 (index=\(index), length=\(entryLength))：\(directoryPath)"
                    )
                )
                break
            }

            let entryPtr = basePtr.advanced(by: offset)
            let parsed = parseSingleEntry(
                entryPtr: entryPtr,
                entryLength: entryLength,
                directoryPath: directoryPath,
                observedAt: observedAt,
                extendedRequested: extendedRequested,
                reportsVanishedEntries: reportsVanishedEntries,
                fallbackStatProvider: fallbackStatProvider
            )

            switch parsed {
            case .skip:
                break
            case let .entry(metadata):
                entries.append(metadata)
            case let .gap(gapRecord, placeholder):
                if let placeholder {
                    entries.append(placeholder)
                }
                entryGaps.append(gapRecord)
            }

            offset += entryLength
        }

        return BulkDirectoryListing(entries: entries, entryGaps: entryGaps)
    }

    private enum ParsedEntryOutcome {
        case skip
        case entry(PosixSampledMetadata)
        case gap(ScanGapRecord, placeholder: PosixSampledMetadata?)
    }

    private static func parseSingleEntry(
        entryPtr: UnsafeRawPointer,
        entryLength: Int,
        directoryPath: String,
        observedAt: Date,
        extendedRequested: Bool,
        reportsVanishedEntries: Bool,
        fallbackStatProvider: FallbackStatProvider
    ) -> ParsedEntryOutcome {
        var cursor = MemoryLayout<UInt32>.size

        func readValue<T>(_ type: T.Type) -> T? {
            let size = MemoryLayout<T>.size
            guard cursor + size <= entryLength else { return nil }
            let val = entryPtr.loadUnaligned(fromByteOffset: cursor, as: T.self)
            cursor += size
            return val
        }

        guard let returned = readValue(attribute_set_t.self) else {
            return .gap(
                ScanGapRecord(
                    path: directoryPath,
                    kind: .ioError,
                    permissionState: .unknown,
                    errnoCode: EBADMSG,
                    message: "getattrlistbulk 条目缺少 returned_attrs：\(directoryPath)"
                ),
                placeholder: nil
            )
        }

        // 1. 解析文件名：严格限制在 attrreference_t 声明的 [dataoffset, dataoffset + attr_length) 范围，绝不使用无界 C 字符串
        guard (returned.commonattr & attrgroup_t(ATTR_CMN_NAME)) != 0 else {
            return .gap(
                ScanGapRecord(
                    path: directoryPath,
                    kind: .ioError,
                    permissionState: .unknown,
                    errnoCode: EBADMSG,
                    message: "getattrlistbulk 条目缺少 ATTR_CMN_NAME：\(directoryPath)"
                ),
                placeholder: nil
            )
        }

        let nameFieldOffset = cursor
        guard let nameRef = readValue(attrreference_t.self) else {
            return .gap(
                ScanGapRecord(
                    path: directoryPath,
                    kind: .ioError,
                    permissionState: .unknown,
                    errnoCode: EBADMSG,
                    message: "getattrlistbulk 条目名称引用截断：\(directoryPath)"
                ),
                placeholder: nil
            )
        }

        let strStart = nameFieldOffset + Int(nameRef.attr_dataoffset)
        let strLen = Int(nameRef.attr_length)
        guard strStart >= MemoryLayout<UInt32>.size,
              strLen > 0,
              strStart + strLen <= entryLength else {
            return .gap(
                ScanGapRecord(
                    path: directoryPath,
                    kind: .ioError,
                    permissionState: .unknown,
                    errnoCode: EBADMSG,
                    message: "getattrlistbulk 条目名称边界越界：\(directoryPath)"
                ),
                placeholder: nil
            )
        }

        let boundedNameSlice = UnsafeRawBufferPointer(start: entryPtr.advanced(by: strStart), count: strLen)
        let trimmedBytes: ArraySlice<UInt8>
        if let nulIndex = boundedNameSlice.firstIndex(of: 0) {
            trimmedBytes = Array(boundedNameSlice)[..<nulIndex]
        } else {
            trimmedBytes = Array(boundedNameSlice)[...]
        }

        guard let entryName = String(bytes: trimmedBytes, encoding: .utf8), !entryName.isEmpty else {
            return .gap(
                ScanGapRecord(
                    path: directoryPath,
                    kind: .ioError,
                    permissionState: .unknown,
                    errnoCode: EILSEQ,
                    message: "getattrlistbulk 条目名称 UTF-8 解码失败或为空：\(directoryPath)"
                ),
                placeholder: nil
            )
        }

        if entryName == "." || entryName == ".." {
            return .skip
        }

        let childPath = directoryPath == "/" ? "/\(entryName)" : "\(directoryPath)/\(entryName)"

        // 2. 严格按 sys/attr.h 位掩码低位到高位读取 commonattr 其余字段，区分“未返回(nil)”与“真实值 0”
        let devID: dev_t? = (returned.commonattr & attrgroup_t(ATTR_CMN_DEVID)) != 0 ? readValue(dev_t.self) : nil
        let objTypeRaw: UInt32? = (returned.commonattr & attrgroup_t(ATTR_CMN_OBJTYPE)) != 0 ? readValue(UInt32.self) : nil
        let birthSpec: timespec? = (returned.commonattr & attrgroup_t(ATTR_CMN_CRTIME)) != 0 ? readValue(timespec.self) : nil
        let modSpec: timespec? = (returned.commonattr & attrgroup_t(ATTR_CMN_MODTIME)) != 0 ? readValue(timespec.self) : nil
        let accessSpec: timespec? = (returned.commonattr & attrgroup_t(ATTR_CMN_ACCTIME)) != 0 ? readValue(timespec.self) : nil
        let flagsRaw: UInt32? = (returned.commonattr & attrgroup_t(ATTR_CMN_FLAGS)) != 0 ? readValue(UInt32.self) : nil
        let fileID: UInt64? = (returned.commonattr & attrgroup_t(ATTR_CMN_FILEID)) != 0 ? readValue(UInt64.self) : nil
        let entryErrno: UInt32? = (returned.commonattr & attrgroup_t(ATTR_CMN_ERROR)) != 0 ? readValue(UInt32.self) : nil

        if let entryErrno, entryErrno != 0 {
            let err = Int32(bitPattern: entryErrno)
            if err == ENOENT, !reportsVanishedEntries {
                return .skip
            }
            let placeholder = makeErrorPlaceholder(
                path: childPath,
                name: entryName,
                errnoCode: err,
                flags: flagsRaw ?? 0,
                observedAt: observedAt
            )
            return .entry(placeholder)
        }

        // 3. 解析 fileattr（LINKCOUNT 0x1 -> ALLOCSIZE 0x4 -> DATALENGTH 0x200）
        let bulkLinkCount: UInt32? = (returned.fileattr & attrgroup_t(ATTR_FILE_LINKCOUNT)) != 0 ? readValue(UInt32.self) : nil
        let bulkAllocatedBytes: off_t? = (returned.fileattr & attrgroup_t(ATTR_FILE_ALLOCSIZE)) != 0 ? readValue(off_t.self) : nil
        let bulkLogicalBytes: off_t? = (returned.fileattr & attrgroup_t(ATTR_FILE_DATALENGTH)) != 0 ? readValue(off_t.self) : nil

        // 4. 解析 forkattr 扩展标志
        var extendedFlags: UInt64?
        if extendedRequested && (returned.forkattr & attrgroup_t(ATTR_CMNEXT_EXT_FLAGS)) != 0 {
            extendedFlags = readValue(UInt64.self)
        }

        // 5. 校验必要属性是否完整；若缺失则通过 fstatat(AT_SYMLINK_NOFOLLOW) 同步补取，绝不默认填 0/1
        let parsedObjType = objTypeRaw.map(mapObjType)
        let missingCommon = devID == nil || parsedObjType == nil || flagsRaw == nil || fileID == nil
        let isRegularFromBulk = parsedObjType == .regularFile
        let missingFileAttr = isRegularFromBulk && (bulkLinkCount == nil || bulkAllocatedBytes == nil || bulkLogicalBytes == nil)

        var resolvedStat: stat?
        if missingCommon || missingFileAttr {
            switch fallbackStatProvider(entryName) {
            case let .success(st):
                // 1. 核对所有已知的重叠身份/类型证据，确保两次采样对应同一对象
                let devConflict = devID.map { UInt32(bitPattern: $0) != UInt32(bitPattern: st.st_dev) } ?? false
                let fileIDConflict = fileID.map { $0 != UInt64(st.st_ino) } ?? false
                let typeConflict = parsedObjType.map { $0 != mapPosixMode(st.st_mode) } ?? false

                if devConflict || fileIDConflict || typeConflict {
                    return .gap(
                        ScanGapRecord(
                            path: childPath,
                            kind: .ioError,
                            permissionState: .unknown,
                            errnoCode: EBADF,
                            message: "fstatat 补采结果与批量属性身份或类型不一致：\(childPath)"
                        ),
                        placeholder: nil
                    )
                }
                resolvedStat = st
            case let .failure(err):
                if err == ENOENT {
                    return .skip
                }
                let placeholder = makeErrorPlaceholder(
                    path: childPath,
                    name: entryName,
                    errnoCode: err,
                    flags: flagsRaw ?? 0,
                    observedAt: observedAt
                )
                return .entry(placeholder)
            }
        }

        // 2. 若批量结果缺乏完整身份/类型（无法证明两次采样为同一对象），则完全采用 fstatat 同一次采样的完整属性，绝不混拼批量字段
        if let st = resolvedStat, (devID == nil || fileID == nil || parsedObjType == nil) {
            return .entry(
                makeMetadataFromSingleStat(
                    st,
                    path: childPath,
                    name: entryName,
                    observedAt: observedAt
                )
            )
        }

        // 3. 批量结果已具备完整身份与类型（且与 fstatat 一致），可安全合并缺失属性
        guard let finalDevID = devID,
              let finalFileID = fileID,
              let finalFileType = parsedObjType,
              let finalFlags = flagsRaw ?? resolvedStat.map({ UInt32($0.st_flags) })
        else {
            let placeholder = makeErrorPlaceholder(
                path: childPath,
                name: entryName,
                errnoCode: EIO,
                flags: 0,
                observedAt: observedAt
            )
            return .entry(placeholder)
        }

        let finalLinkCount: UInt64
        let finalAllocatedBytes: Int64
        let finalLogicalBytes: Int64
        if finalFileType == .regularFile {
            guard let lc = bulkLinkCount.map({ UInt64($0) }) ?? resolvedStat.map({ UInt64($0.st_nlink) }),
                  let alloc = bulkAllocatedBytes.map({ Int64($0) }) ?? resolvedStat.map({ Int64($0.st_blocks) * 512 }),
                  let logical = bulkLogicalBytes.map({ Int64($0) }) ?? resolvedStat.map({ Int64($0.st_size) })
            else {
                let placeholder = makeErrorPlaceholder(
                    path: childPath,
                    name: entryName,
                    errnoCode: EIO,
                    flags: finalFlags,
                    observedAt: observedAt
                )
                return .entry(placeholder)
            }
            finalLinkCount = lc
            finalAllocatedBytes = alloc
            finalLogicalBytes = logical
        } else {
            finalLinkCount = bulkLinkCount.map { UInt64($0) } ?? resolvedStat.map { UInt64($0.st_nlink) } ?? 1
            finalAllocatedBytes = bulkAllocatedBytes.map { Int64($0) } ?? resolvedStat.map { Int64($0.st_blocks) * 512 } ?? 0
            finalLogicalBytes = bulkLogicalBytes.map { Int64($0) } ?? resolvedStat.map { Int64($0.st_size) } ?? 0
        }

        let datalessState: DatalessState = (finalFlags & UInt32(SF_DATALESS)) != 0 ? .dataless : .local

        let cloneStatus: CloneShareStatus
        if finalFileType == .regularFile && datalessState == .local {
            if let ext = extendedFlags {
                let shareMask = UInt64(EF_MAY_SHARE_BLOCKS | EF_SHARES_ALL_BLOCKS)
                cloneStatus = (ext & shareMask) != 0 ? .sharedClone : .exclusive
            } else {
                // 未返回扩展标志时保守置为 .unknown（不可当成独占可释放）
                cloneStatus = .unknown
            }
        } else if finalFileType == .regularFile {
            cloneStatus = .unknown
        } else {
            cloneStatus = .exclusive
        }

        let timestamps = TimestampSet(
            createdAt: (birthSpec ?? resolvedStat?.st_birthtimespec).flatMap(dateFromTimespec),
            modifiedAt: (modSpec ?? resolvedStat?.st_mtimespec).flatMap(dateFromTimespec),
            accessedAt: (accessSpec ?? resolvedStat?.st_atimespec).flatMap(dateFromTimespec),
            firstSeenAt: observedAt
        )

        return .entry(
            PosixSampledMetadata(
                path: childPath,
                name: entryName,
                identity: FileIdentity(volumeID: UInt64(UInt32(bitPattern: finalDevID)), fileID: finalFileID),
                fileType: finalFileType,
                logicalBytes: finalLogicalBytes,
                allocatedBytes: finalAllocatedBytes,
                linkCount: finalLinkCount,
                timestamps: timestamps,
                flags: UInt64(finalFlags),
                datalessState: datalessState,
                cloneStatus: cloneStatus,
                permissionState: .accessible
            )
        )
    }

    private static func makeMetadataFromSingleStat(
        _ st: stat,
        path: String,
        name: String,
        observedAt: Date
    ) -> PosixSampledMetadata {
        let fileType = mapPosixMode(st.st_mode)
        let statFlags = UInt32(st.st_flags)
        let datalessState: DatalessState = (statFlags & UInt32(SF_DATALESS)) != 0 ? .dataless : .local
        // fstatat 无法证明 APFS 共享块标志，普通文件保守置为 .unknown
        let cloneStatus: CloneShareStatus = fileType == .regularFile ? .unknown : .exclusive
        let timestamps = TimestampSet(
            createdAt: dateFromTimespec(st.st_birthtimespec),
            modifiedAt: dateFromTimespec(st.st_mtimespec),
            accessedAt: dateFromTimespec(st.st_atimespec),
            firstSeenAt: observedAt
        )
        return PosixSampledMetadata(
            path: path,
            name: name,
            identity: FileIdentity(volumeID: UInt64(UInt32(bitPattern: st.st_dev)), fileID: UInt64(st.st_ino)),
            fileType: fileType,
            logicalBytes: Int64(st.st_size),
            allocatedBytes: Int64(st.st_blocks) * 512,
            linkCount: UInt64(st.st_nlink),
            timestamps: timestamps,
            flags: UInt64(statFlags),
            datalessState: datalessState,
            cloneStatus: cloneStatus,
            permissionState: .accessible
        )
    }

    private static func readFallbackStatAt(dirFD: Int32, entryName: String) -> FallbackStatOutcome {
        var st = stat()
        errno = 0
        let rc = fstatat(dirFD, entryName, &st, AT_SYMLINK_NOFOLLOW)
        if rc == 0 {
            return .success(st)
        }
        return .failure(errno)
    }

    private static func makeErrorPlaceholder(
        path: String,
        name: String,
        errnoCode: Int32,
        flags: UInt32,
        observedAt: Date
    ) -> PosixSampledMetadata {
        let permState: PermissionState
        if errnoCode == EACCES || errnoCode == EPERM {
            permState = LocalPosixFileSystemSampler.isSIPProtectedPath(path, statFlags: flags)
                ? .sipProtected
                : .denied
        } else {
            permState = .unknown
        }
        return PosixSampledMetadata(
            path: path,
            name: name,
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

    private static func mapPosixMode(_ mode: mode_t) -> FileEntryType {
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
