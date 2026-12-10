import Darwin
import Foundation
import SpaceGuardCore

/// 历史采集的本地卷与目录对象观测；原始路径只是用户选择时的标签。
package struct SelectedDirectoryVolumeIdentity: Sendable, Equatable {
    package let rootPath: String
    package let rootIdentity: FileIdentity
    package let volumeUUID: UUID

    package static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.rootIdentity == rhs.rootIdentity && lhs.volumeUUID == rhs.volumeUUID
            && lhs.rootPath.utf8.elementsEqual(rhs.rootPath.utf8)
    }
}

/// 仅供用户明确选择目录后的只读扫描。持有选中目录对象，不以可变绝对路径重新打开。
/// 选择、遍历与发布不是文件系统原子快照；未知边界一律报告缺口。
public final class SelectedDirectorySampler: FileSystemSampling, @unchecked Sendable {
    private static let directoryFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC

    private final class OpenDirectory: Sendable {
        let fd: Int32
        init(fd: Int32) { self.fd = fd }
        deinit { _ = Darwin.close(fd) }
    }

    private let root: OpenDirectory
    private let rootPath: String
    private let rootIdentity: FileIdentity
    private let denylist: HardcodedDenylist
    private let limit: Int
    private let lock = NSLock()
    // 变动只在 lock 内；只登记已从上一级目录句柄观察到的同卷目录。
    private var observedDirectories: [Data: FileIdentity] = [:]
    private var admittedEntryCount = 0
    private var admittedLogicalBytes: Int64 = 0
    private var admittedAllocatedBytes: Int64 = 0

    /// 开启一次选择的能力；不枚举目录、不读取普通文件、不创建持久化凭据。
    public convenience init(selectedDirectoryURL: URL) throws {
        try self.init(selectedDirectoryURL: selectedDirectoryURL, maximumEntries: 100_000)
    }

    init(selectedDirectoryURL: URL, maximumEntries: Int) throws {
        let path = selectedDirectoryURL.path
        let denylist = HardcodedDenylist()
        guard selectedDirectoryURL.isFileURL,
              selectedDirectoryURL.host.map({ $0.isEmpty || $0 == "localhost" }) ?? true,
              Self.isLiteralDirectoryPath(path), !denylist.isBlocked(path: path, isDirectory: true) else {
            throw SpaceGuardError.invalidPath(path: path, reason: "请选择普通本地子目录")
        }
        let acquired = try DatalessPolicyGuard.withMaterializationDisabled {
            try Self.acquireRoot(at: path)
        }
        self.rootPath = path
        self.rootIdentity = acquired.identity
        self.denylist = denylist
        self.limit = max(1, maximumEntries)
        self.root = acquired.directory
    }

    public func canonicalizeRootPath(_ path: String) -> String {
        // 必须沿用选择的精确字节路径；绝不使用 realpath/URL 重新解析根。
        path
    }

    public func volumeUUID(for path: String) -> UUID? {
        // 正式地图不创建扫描账本或全盘基线，也不查询根以外的挂载信息。
        nil
    }

    /// 仅为显式请求的历史采集核对已选根句柄。未知时不重新打开路径，不猜测身份，不触发扫描或持久化。
    package func historyVolumeIdentity() -> SelectedDirectoryVolumeIdentity? {
        let observation: Result<SelectedDirectoryVolumeIdentity?, SpaceGuardError> = withReadPolicy(path: rootPath) {
            try withExtendedLifetime(root) {
                _ = try Self.checkedVolume(at: root.fd, identity: rootIdentity, path: rootPath)
                var mount = statfs()
                guard fstatfs(root.fd, &mount) == 0, mount.f_flags & UInt32(MNT_LOCAL) != 0,
                      let uuid = Self.readHistoryVolumeUUID(at: root.fd) else { return nil }
                _ = try Self.checkedVolume(at: root.fd, identity: rootIdentity, path: rootPath)
                guard !Task.isCancelled else { return nil }
                return SelectedDirectoryVolumeIdentity(rootPath: rootPath, rootIdentity: rootIdentity, volumeUUID: uuid)
            }
        }
        return try? observation.get()
    }

    private static let volumeUUIDOffset = MemoryLayout<UInt32>.size + MemoryLayout<attribute_set_t>.size
    private static let volumeReplyByteCount = volumeUUIDOffset + MemoryLayout<uuid_t>.size

    private static func readHistoryVolumeUUID(at fd: Int32) -> UUID? {
        var attributes = attrlist()
        attributes.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        attributes.commonattr = UInt32(ATTR_CMN_RETURNED_ATTRS)
        attributes.volattr = UInt32(ATTR_VOL_INFO) | UInt32(ATTR_VOL_UUID)
        var reply = [UInt8](repeating: 0, count: volumeReplyByteCount)
        let status = reply.withUnsafeMutableBytes { buffer in
            fgetattrlist(fd, &attributes, buffer.baseAddress, buffer.count, 0)
        }
        guard status == 0 else { return nil }
        return reply.withUnsafeBytes { decodeHistoryVolumeUUID($0) }
    }

    static func decodeHistoryVolumeUUID(_ bytes: UnsafeRawBufferPointer) -> UUID? {
        // Darwin 的定长属性按四字节打包：返回长度、实际属性位图、卷 UUID。
        guard bytes.count == volumeReplyByteCount,
              bytes.loadUnaligned(as: UInt32.self) == UInt32(volumeReplyByteCount) else { return nil }
        let returned = bytes.loadUnaligned(fromByteOffset: MemoryLayout<UInt32>.size, as: attribute_set_t.self)
        guard returned.commonattr & UInt32(ATTR_CMN_RETURNED_ATTRS) != 0,
              returned.volattr & UInt32(ATTR_VOL_UUID) != 0,
              bytes[volumeUUIDOffset...].contains(where: { $0 != 0 }) else { return nil }
        return UUID(uuid: bytes.loadUnaligned(fromByteOffset: volumeUUIDOffset, as: uuid_t.self))
    }

    public func sampleMetadata(at path: String, observedAt: Date) -> Result<PosixSampledMetadata, SpaceGuardError> {
        withReadPolicy(path: path) {
            guard path.utf8.elementsEqual(rootPath.utf8) else {
                throw Self.invalidScope(path)
            }
            let info = try Self.checkedVolume(at: root.fd, identity: rootIdentity, path: path)
            return BulkAttrListReader.selectedRootMetadata(from: info, path: path, observedAt: observedAt)
        }
    }

    public func listDirectory(at path: String, observedAt: Date) -> Result<[PosixSampledMetadata], SpaceGuardError> {
        withReadPolicy(path: path) {
            let remaining = lock.withLock { limit - admittedEntryCount }
            guard remaining > 0 else { throw Self.limitReached(path) }
            let (directory, identity) = try openObservedDirectory(at: path)
            defer { withExtendedLifetime(directory) {} }
            let anchor = BulkDirectoryAnchor(
                path: path, expectedIdentity: identity, expectedRootVolumeID: rootIdentity.volumeID,
                followMountPoints: false
            )
            // 目录级失败保守舍弃该批次，不以无法通过现有采样协议传递的精细缺口冒充完整。
            let listing = try BulkAttrListReader.listSelectedDirectory(
                descriptor: directory.fd, anchor: anchor, observedAt: observedAt,
                maximumEntries: min(20_000, remaining)
            )
            if let gap = listing.entryGaps.first {
                if gap.kind == .permissionDenied || gap.kind == .sipProtected {
                    throw SpaceGuardError.permissionDenied(path: path, errnoCode: gap.errnoCode ?? EACCES)
                }
                throw SpaceGuardError.systemCallFailed(operation: "selectedDirectory.metadata", path: path, errnoCode: EIO)
            }

            // 下游以 String 建树；若文件系统的两个名字会被 Swift 合并，不猜测其归属。
            var names = Set<String>()
            var directories: [Data: FileIdentity] = [:]
            var logicalBytes: Int64 = 0
            var allocatedBytes: Int64 = 0
            for child in listing.entries {
                guard Self.isComponent(child.name), names.insert(child.name).inserted,
                      child.path.utf8.elementsEqual((path + "/" + child.name).utf8) else {
                    throw Self.invalidScope(path)
                }
                if denylist.isBlocked(path: child.path, isDirectory: child.fileType == .directory) {
                    throw SpaceGuardError.permissionDenied(path: path, errnoCode: EACCES)
                }
                logicalBytes = try Self.checkedSum(logicalBytes, child.logicalBytes, path: path)
                allocatedBytes = try Self.checkedSum(allocatedBytes, child.allocatedBytes, path: path)
                if child.fileType == .directory && child.permissionState == .accessible
                    && child.datalessState == .local && child.identity.volumeID == rootIdentity.volumeID {
                    directories[Data(child.path.utf8)] = child.identity
                }
            }
            if Task.isCancelled { throw Self.cancelled(path) }
            try lock.withLock {
                guard listing.entries.count <= limit - admittedEntryCount else { throw Self.limitReached(path) }
                let mergedLogical = try Self.checkedSum(admittedLogicalBytes, logicalBytes, path: path)
                let mergedAllocated = try Self.checkedSum(admittedAllocatedBytes, allocatedBytes, path: path)
                for (key, identity) in directories {
                    if let previous = observedDirectories[key], previous != identity {
                        throw Self.invalidScope(path)
                    }
                }
                for (key, identity) in directories { observedDirectories[key] = identity }
                admittedEntryCount += listing.entries.count
                admittedLogicalBytes = mergedLogical
                admittedAllocatedBytes = mergedAllocated
            }
            return listing.entries
        }
    }

    private static func acquireRoot(at path: String) throws -> (directory: OpenDirectory, identity: FileIdentity) {
        if Task.isCancelled { throw cancelled(path) }
        // 只打开选定路径的祖先以获得锚点，从不枚举祖先；逐组件拒绝跟随链接。
        let volumeRoot = Darwin.open("/", directoryFlags)
        guard volumeRoot >= 0 else { throw openFailure(path, errno) }
        var directory = OpenDirectory(fd: volumeRoot)
        for component in pathComponents(of: path.utf8.dropFirst()) {
            if Task.isCancelled { throw cancelled(path) }
            let fd = withExtendedLifetime(directory) { openat(directory.fd, component, directoryFlags) }
            guard fd >= 0 else { throw openFailure(path, errno) }
            directory = OpenDirectory(fd: fd)
            _ = try directoryIdentity(directoryStat(directory.fd, path: path), path: path)
        }
        let info = try directoryStat(directory.fd, path: path)
        let rootIdentity = try directoryIdentity(info, path: path)
        var volume = statfs()
        guard fstatfs(directory.fd, &volume) == 0 else { throw openFailure(path, errno) }
        guard volume.f_flags & UInt32(MNT_LOCAL) != 0 else { throw invalidScope(path) }
        return (directory, rootIdentity)
    }

    private func openObservedDirectory(at path: String) throws -> (OpenDirectory, FileIdentity) {
        let rootBytes = rootPath.utf8
        let pathBytes = path.utf8
        if pathBytes.elementsEqual(rootBytes) {
            let rootOpener = openat(root.fd, ".", Self.directoryFlags)
            guard rootOpener >= 0 else { throw Self.openFailure(path, errno) }
            let directory = OpenDirectory(fd: rootOpener)
            _ = try Self.checkedVolume(at: directory.fd, identity: rootIdentity, path: path)
            return (directory, rootIdentity)
        }
        guard pathBytes.starts(with: rootBytes),
              pathBytes.dropFirst(rootBytes.count).first == 47 else { throw Self.invalidScope(path) }
        let components = Self.pathComponents(of: pathBytes.dropFirst(rootBytes.count + 1))
        guard components.count <= 64, components.allSatisfy(Self.isComponent) else {
            throw Self.invalidScope(path)
        }
        // 每一层的期望身份必须来自上级真实枚举，不允许调用方提交任意路径。
        var previousDirectory: OpenDirectory?
        var prefix = rootPath
        var currentIdentity = rootIdentity
        for name in components {
            if Task.isCancelled { throw Self.cancelled(path) }
            prefix += "/" + name
            let key = Data(prefix.utf8)
            guard let expectedIdentity = lock.withLock({ observedDirectories[key] }) else {
                throw Self.invalidScope(path)
            }
            let parent = previousDirectory ?? root
            let fd = try withExtendedLifetime(parent) {
                var child = stat()
                guard fstatat(parent.fd, name, &child, AT_SYMLINK_NOFOLLOW) == 0 else {
                    throw Self.openFailure(path, errno)
                }
                guard try Self.directoryIdentity(child, path: path) == expectedIdentity else {
                    throw Self.invalidScope(path)
                }
                let fd = openat(parent.fd, name, Self.directoryFlags)
                guard fd >= 0 else { throw Self.openFailure(path, errno) }
                return fd
            }
            let directory = OpenDirectory(fd: fd)
            _ = try Self.checkedVolume(at: directory.fd, identity: expectedIdentity, path: path)
            previousDirectory = directory
            currentIdentity = expectedIdentity
        }
        guard let previousDirectory else { throw Self.invalidScope(path) }
        return (previousDirectory, currentIdentity)
    }

    private func withReadPolicy<Value>(
        path: String, run: () throws -> Value
    ) -> Result<Value, SpaceGuardError> {
        do {
            if Task.isCancelled { throw Self.cancelled(path) }
            return .success(try DatalessPolicyGuard.withMaterializationDisabled(run))
        } catch let error as SpaceGuardError {
            return .failure(error)
        } catch {
            return .failure(.systemCallFailed(operation: "selectedDirectory.metadata", path: path, errnoCode: EIO))
        }
    }

    private static func isLiteralDirectoryPath(_ path: String) -> Bool {
        path.utf8.first == 47 && pathComponents(of: path.utf8.dropFirst()).allSatisfy(isComponent)
    }

    private static func pathComponents<Bytes: Collection>(of bytes: Bytes) -> [String] where Bytes.Element == UInt8 {
        // POSIX 按 ASCII 斜杠字节分隔路径，而不是按 Swift Character。
        bytes.split(separator: 47, omittingEmptySubsequences: false).map { String(decoding: $0, as: UTF8.self) }
    }

    static func isComponent(_ name: String) -> Bool {
        let bytes = name.utf8
        return !bytes.isEmpty && !bytes.contains(47) && !bytes.contains(0)
            && !bytes.elementsEqual([46]) && !bytes.elementsEqual([46, 46])
    }

    private static func directoryStat(_ fd: Int32, path: String) throws -> stat {
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw openFailure(path, errno) }
        return info
    }

    private static func directoryIdentity(_ info: stat, path: String) throws -> FileIdentity {
        guard (info.st_mode & S_IFMT) == S_IFDIR,
              info.st_dev != 0, info.st_ino != 0,
              UInt32(info.st_flags) & UInt32(SF_DATALESS) == 0 else {
            throw invalidScope(path)
        }
        return FileIdentity(volumeID: UInt64(UInt32(bitPattern: info.st_dev)), fileID: UInt64(info.st_ino))
    }

    private static func checkedVolume(at fd: Int32, identity: FileIdentity, path: String) throws -> stat {
        let info = try directoryStat(fd, path: path)
        guard try directoryIdentity(info, path: path) == identity else { throw invalidScope(path) }
        return info
    }

    // 在输入累加器前拒绝大小合计溢出的目录观察。
    private static func checkedSum(_ a: Int64, _ b: Int64, path: String) throws -> Int64 {
        let (result, overflow) = a.addingReportingOverflow(b)
        guard b >= 0, !overflow else { throw limitReached(path) }
        return result
    }

    private static func invalidScope(_ path: String) -> SpaceGuardError {
        .invalidPath(path: path, reason: "未能确认所选目录范围")
    }

    private static func limitReached(_ path: String) -> SpaceGuardError {
        .systemCallFailed(operation: "selectedDirectory.entryLimit", path: path, errnoCode: EOVERFLOW)
    }

    private static func cancelled(_ path: String) -> SpaceGuardError {
        .systemCallFailed(operation: "selectedDirectory.cancelled", path: path, errnoCode: ECANCELED)
    }

    private static func openFailure(_ path: String, _ code: Int32) -> SpaceGuardError {
        if code == EACCES || code == EPERM { return .permissionDenied(path: path, errnoCode: code) }
        return .systemCallFailed(operation: "selectedDirectory.open", path: path, errnoCode: code)
    }
}
