import Darwin
import Foundation
import SpaceGuardCore

/// 选定本地卷的锚点；启动盘仅访问可写数据卷，避免两套 firmlink 重复计量。
public struct VolumeScanTarget: Sendable, Equatable {
    public static let startupData = "/System/Volumes/Data"
    public let rootPath: String
    public let rootIdentity: FileIdentity
    public let volumeUUID: UUID?

    /// 选择时只核验卷根，不枚举文件。实际扫描时重新绑定相同的卷。
    public static func select(_ url: URL) throws -> Self {
        guard url.isFileURL, url.host == nil || url.host == "" || url.host == "localhost" else {
            throw SpaceGuardError.invalidPath(path: "", reason: "Not a local file URL")
        }
        let path = url.path == "/" ? startupData : url.path
        return try DatalessPolicyGuard.withMaterializationDisabled {
            try withRoot(path, requireMount: true) { _, target in target }
        }
    }

    static func withRoot<T>(
        _ path: String, requireMount: Bool, body: (Int32, Self) throws -> T
    ) throws -> T {
        guard path.hasPrefix("/"), !path.utf8.contains(0) else {
            throw SpaceGuardError.invalidPath(path: "", reason: "Invalid volume root")
        }
        let fd = Darwin.open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else { throw failure("open", path, errno) }
        defer { _ = Darwin.close(fd) }
        var info = stat()
        var mount = statfs()
        guard fstat(fd, &info) == 0, fstatfs(fd, &mount) == 0 else { throw failure("fstatfs", path, errno) }
        let exact = withUnsafeBytes(of: &mount.f_mntonname) { $0.prefix { $0 != 0 }.elementsEqual(path.utf8) }
        guard mount.f_flags & UInt32(MNT_LOCAL) != 0, info.st_flags & UInt32(SF_DATALESS) == 0,
              !requireMount || exact else {
            throw SpaceGuardError.invalidPath(path: path, reason: "Expected a local mount root")
        }
        let uuid = LocalPosixFileSystemSampler().volumeUUID(for: path)
        let target = Self(rootPath: path, rootIdentity: identity(info), volumeUUID: uuid)
        return try body(fd, target)
    }

    static func identity(_ info: stat) -> FileIdentity {
        FileIdentity(volumeID: UInt64(UInt32(bitPattern: info.st_dev)), fileID: UInt64(info.st_ino))
    }

    static func failure(_ operation: String, _ path: String, _ code: Int32) -> SpaceGuardError {
        if code == EACCES || code == EPERM { return .permissionDenied(path: path, errnoCode: code) }
        return .systemCallFailed(operation: operation, path: path, errnoCode: code)
    }
}

/// 展示深度内的一行。目录金额仅表示其普通文件的已分配块，不是可释放量。
public struct VolumeScanRow: Sendable {
    public enum Kind: Sendable { case directory, file }
    public let relativePath: String
    public let identity: FileIdentity
    public let kind: Kind
    public internal(set) var allocatedBytes: Int64?
    public internal(set) var observedBytes: Int64 = 0
}

/// 未覆盖、主动排除和中断分别计数；不存越过展示层的路径。
public enum VolumeScanBoundary: Sendable, Hashable, CaseIterable {
    case denied, offline, otherVolume, link, special, history, changed, io, budget
}

/// 卷扫描实测结果。行始终包含根；覆盖有缺口时只有已观测小计，不能称完整总量。
public struct VolumeScanReport: Sendable {
    public let volumeUUID: UUID?
    public let rootIdentity: FileIdentity
    public let rootPath: String
    public let depth: Int
    public let exclusionRevision = 1
    public let startedAt: Date
    public let finishedAt: Date
    public let rows: [VolumeScanRow]
    public let visited: Int
    public let boundaries: [VolumeScanBoundary: Int]
    /// 区分影响整批明细的预算耗尽与单支未知；展示仍按原有边界计数。
    package let hasTruncatedDetails: Bool
}

/// 同步段内固定防实体化策略，由调用者放到后台任务运行。取消绝不返回半成品。
public enum VolumeScan {
    public static let depths = 1...8

    public static func capture(
        _ target: VolumeScanTarget, depth: Int,
        progress: @escaping @Sendable (Int) -> Void = { _ in }
    ) throws -> VolumeScanReport {
        try measure(target, depth: depth, requireMount: true, progress: progress)
    }

    static func measure(
        _ target: VolumeScanTarget, depth: Int, requireMount: Bool, limit: Int = 200_000,
        progress: @escaping @Sendable (Int) -> Void = { _ in }
    ) throws -> VolumeScanReport {
        guard depths.contains(depth) else {
            throw SpaceGuardError.invalidPath(path: "", reason: "Unsupported display depth")
        }
        return try DatalessPolicyGuard.withMaterializationDisabled {
            let start = Date()
            let changed = SpaceGuardError.toctouMismatch(path: target.rootPath, reason: "Volume changed")
            let walk = VolumeWalker(target: target, depth: depth, limit: limit, progress: progress)
            try VolumeScanTarget.withRoot(target.rootPath, requireMount: requireMount) { fd, current in
                guard current == target else { throw changed }
                try walk.run(fd)
            }
            try VolumeScanTarget.withRoot(target.rootPath, requireMount: requireMount) { _, current in
                guard current == target else { throw changed }
            }
            guard !Task.isCancelled else { throw SpaceGuardError.cancelled }
            return VolumeScanReport(
                volumeUUID: target.volumeUUID, rootIdentity: target.rootIdentity, rootPath: target.rootPath,
                depth: depth, startedAt: start, finishedAt: Date(), rows: walk.rows,
                visited: walk.visited, boundaries: walk.boundaries,
                hasTruncatedDetails: walk.hasTruncatedDetails
            )
        }
    }
}
