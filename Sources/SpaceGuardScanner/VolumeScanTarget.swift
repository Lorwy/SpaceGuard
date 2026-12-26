import Darwin
import Foundation
import SpaceGuardCore

/// 选定本地卷的物理锚点；启动盘固定指向可写数据卷，避免 firmlink 重复计量。
public struct VolumeScanTarget: Sendable, Equatable {
    public static let startupData = "/System/Volumes/Data"
    public let rootPath: String
    public let rootIdentity: FileIdentity
    public let volumeUUID: UUID?

    public init(rootPath: String, rootIdentity: FileIdentity, volumeUUID: UUID?) {
        self.rootPath = rootPath
        self.rootIdentity = rootIdentity
        self.volumeUUID = volumeUUID
    }

    /// 校验并返回本地卷根锚点（不枚举文件，遵循 TN3150 防云占位实体化）。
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
        _ path: String,
        requireMount: Bool,
        body: (Int32, Self) throws -> T
    ) throws -> T {
        guard path.hasPrefix("/"), !path.utf8.contains(0) else {
            throw SpaceGuardError.invalidPath(path: "", reason: "Invalid volume root")
        }
        let fd = Darwin.open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else { throw failure("open", path, errno) }
        defer { _ = Darwin.close(fd) }
        var info = stat()
        var mount = statfs()
        guard fstat(fd, &info) == 0, fstatfs(fd, &mount) == 0 else {
            throw failure("fstatfs", path, errno)
        }
        let exact = withUnsafeBytes(of: &mount.f_mntonname) {
            $0.prefix { $0 != 0 }.elementsEqual(path.utf8)
        }
        guard mount.f_flags & UInt32(MNT_LOCAL) != 0,
              info.st_flags & UInt32(SF_DATALESS) == 0,
              !requireMount || exact else {
            throw SpaceGuardError.invalidPath(path: path, reason: "Expected a local mount root")
        }
        let uuid = readVolumeUUID(atPath: path)
        let target = Self(rootPath: path, rootIdentity: identity(info), volumeUUID: uuid)
        return try body(fd, target)
    }

    static func identity(_ info: stat) -> FileIdentity {
        FileIdentity(volumeID: UInt64(UInt32(bitPattern: info.st_dev)), fileID: UInt64(info.st_ino))
    }

    static func failure(_ operation: String, _ path: String, _ code: Int32) -> SpaceGuardError {
        if code == EACCES || code == EPERM {
            return .permissionDenied(path: path, errnoCode: code)
        }
        return .systemCallFailed(operation: operation, path: path, errnoCode: code)
    }

    private static func readVolumeUUID(atPath path: String) -> UUID? {
        let url = URL(fileURLWithPath: path, isDirectory: true)
        guard let raw = try? url.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString else {
            return nil
        }
        return UUID(uuidString: raw)
    }
}

/// 卷扫描支持的目录深度范围（1–8 层）。
public enum VolumeScan {
    public static let depths = 1...8
}
