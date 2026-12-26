import Darwin
import Foundation
import SpaceGuardCore
import SpaceGuardScanner

/// 严格无跟随、防云占位实体化（TN3150）的本地 `.app` 只读观测工具。
public enum PosixScopedSignalRoot {
    /// 单个 `Info.plist` 最大读取上限（1 MiB），防止异常文件导致内存暴涨。
    private static let maxInfoPlistBytes = 1_048_576

    /// 在当前线程关闭 iCloud / FileProvider 云占位自动实体化后执行同步闭包。
    @discardableResult
    public static func withMaterializationDisabled<T>(_ body: () throws -> T) throws -> T {
        try DatalessPolicyGuard.withMaterializationDisabled(body)
    }

    /// 对单个 `.app` 目录执行逐段无跟随校验并读取 `Contents/Info.plist`，返回绑定物理身份的观测结果。
    public static func observeSelectedLocalApp(at appURL: URL) throws -> SelectedLocalAppObservation {
        guard appURL.isFileURL else {
            throw SpaceGuardError.invalidPath(path: appURL.path, reason: "仅支持本地文件 URL")
        }
        let path = trimTrailingSlash(appURL.path)
        guard path.hasPrefix("/"), path.lowercased().hasSuffix(".app"), !path.utf8.contains(0) else {
            throw SpaceGuardError.invalidPath(path: path, reason: "无效的 .app 路径")
        }

        return try withMaterializationDisabled {
            let appFD = Darwin.open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard appFD >= 0 else {
                throw mapError(errno, operation: "open(app)", path: path)
            }
            defer { _ = Darwin.close(appFD) }

            var appStat = stat()
            var volStat = statfs()
            guard Darwin.fstat(appFD, &appStat) == 0, Darwin.fstatfs(appFD, &volStat) == 0 else {
                throw mapError(errno, operation: "fstat(app)", path: path)
            }
            guard (appStat.st_mode & S_IFMT) == S_IFDIR,
                  (volStat.f_flags & UInt32(MNT_LOCAL)) != 0,
                  (appStat.st_flags & UInt32(SF_DATALESS)) == 0,
                  appStat.st_dev != 0,
                  appStat.st_ino != 0 else {
                throw SpaceGuardError.invalidPath(path: path, reason: "非本地实体应用目录")
            }

            let contentsFD = Darwin.openat(appFD, "Contents", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard contentsFD >= 0 else {
                throw mapError(errno, operation: "openat(Contents)", path: path + "/Contents")
            }
            defer { _ = Darwin.close(contentsFD) }

            let plistFD = Darwin.openat(contentsFD, "Info.plist", O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            guard plistFD >= 0 else {
                throw mapError(errno, operation: "openat(Info.plist)", path: path + "/Contents/Info.plist")
            }
            defer { _ = Darwin.close(plistFD) }

            var plistStat = stat()
            guard Darwin.fstat(plistFD, &plistStat) == 0,
                  (plistStat.st_mode & S_IFMT) == S_IFREG,
                  (plistStat.st_flags & UInt32(SF_DATALESS)) == 0,
                  plistStat.st_size > 0,
                  plistStat.st_size <= maxInfoPlistBytes else {
                throw SpaceGuardError.invalidPath(path: path + "/Contents/Info.plist", reason: "Info.plist 不可用或体积超限")
            }

            let data = try readAllBounded(fd: plistFD, expectedSize: Int(plistStat.st_size), path: path + "/Contents/Info.plist")
            guard let dict = try PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
                  let rawBundleID = dict["CFBundleIdentifier"] as? String else {
                throw SpaceGuardError.invalidPath(path: path, reason: "Info.plist 缺少 CFBundleIdentifier")
            }
            let bundleID = rawBundleID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !bundleID.isEmpty else {
                throw SpaceGuardError.invalidPath(path: path, reason: "CFBundleIdentifier 为空")
            }

            let displayName = (dict["CFBundleDisplayName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let bundleName = (dict["CFBundleName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let fallbackName = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
            let name = [displayName, bundleName, fallbackName, bundleID]
                .compactMap { $0 }
                .first { !$0.isEmpty } ?? bundleID

            let shortVersion = (dict["CFBundleShortVersionString"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let buildVersion = (dict["CFBundleVersion"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let version = [shortVersion, buildVersion].compactMap { $0 }.first { !$0.isEmpty }

            let installation = AppInstallationKey(
                volumeID: UInt64(UInt32(bitPattern: appStat.st_dev)),
                fileID: UInt64(appStat.st_ino),
                bundleID: bundleID
            )
            return SelectedLocalAppObservation(
                path: path,
                installation: installation,
                info: SelectedLocalAppInfo(name: name, bundleID: bundleID, version: version)
            )
        }
    }

    private static func readAllBounded(fd: Int32, expectedSize: Int, path: String) throws -> Data {
        var data = Data()
        data.reserveCapacity(min(expectedSize, maxInfoPlistBytes))
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while true {
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count < 0 {
                if errno == EINTR { continue }
                throw mapError(errno, operation: "read(Info.plist)", path: path)
            }
            if count == 0 { break }
            if data.count + count > maxInfoPlistBytes {
                throw SpaceGuardError.invalidPath(path: path, reason: "Info.plist 超出读取上限")
            }
            data.append(contentsOf: buffer.prefix(count))
        }
        return data
    }

    private static func trimTrailingSlash(_ raw: String) -> String {
        var result = raw
        while result.count > 1 && result.hasSuffix("/") {
            result.removeLast()
        }
        return result
    }

    private static func mapError(_ code: Int32, operation: String, path: String) -> SpaceGuardError {
        if code == EACCES || code == EPERM {
            return .permissionDenied(path: path, errnoCode: code)
        }
        return .systemCallFailed(operation: operation, path: path, errnoCode: code)
    }
}
