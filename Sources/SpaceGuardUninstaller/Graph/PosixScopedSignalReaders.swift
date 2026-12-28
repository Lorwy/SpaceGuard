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

            let (plistFD, plistDisplayPath) = try openInfoPlistNoFollow(appFD: appFD, appPath: path)
            defer { _ = Darwin.close(plistFD) }

            var plistStat = stat()
            guard Darwin.fstat(plistFD, &plistStat) == 0,
                  (plistStat.st_mode & S_IFMT) == S_IFREG,
                  (plistStat.st_flags & UInt32(SF_DATALESS)) == 0,
                  plistStat.st_size > 0,
                  plistStat.st_size <= maxInfoPlistBytes else {
                throw SpaceGuardError.invalidPath(path: plistDisplayPath, reason: "Info.plist 不可用或体积超限")
            }

            let data = try readAllBounded(fd: plistFD, expectedSize: Int(plistStat.st_size), path: plistDisplayPath)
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

    /// 对 `Wrapper` 目录执行有界（最多 16 项）枚举的结果，供元数据读取与未核验身份取证共享。
    package enum WrapperAppScanOutcome: Sendable, Equatable {
        case unique(String)
        case empty
        case ambiguous
        case truncated
        case systemError(operation: String, errnoCode: Int32)
    }

    /// 对已打开并核实身份的 `Wrapper` 目录句柄执行有界（最多 16 项）无跟随枚举，识别唯一 `.app` 内包名称。
    package static func inspectWrapperDirectory(fd wrapperFD: Int32) -> WrapperAppScanOutcome {
        let dupFD = Darwin.dup(wrapperFD)
        guard dupFD >= 0 else {
            return .systemError(operation: "dup(Wrapper)", errnoCode: errno)
        }
        guard let stream = Darwin.fdopendir(dupFD) else {
            let code = errno
            _ = Darwin.close(dupFD)
            return .systemError(operation: "fdopendir(Wrapper)", errnoCode: code)
        }
        defer { _ = Darwin.closedir(stream) }

        let maxWrapperEntries = 16
        var scanned = 0
        var matchedAppNames: [String] = []
        while true {
            errno = 0
            guard let entry = Darwin.readdir(stream) else {
                if errno != 0 {
                    return .systemError(operation: "readdir(Wrapper)", errnoCode: errno)
                }
                break
            }
            let name = withUnsafePointer(to: &entry.pointee.d_name) { ptr -> String in
                ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) {
                    String(cString: $0)
                }
            }
            if name == "." || name == ".." {
                continue
            }
            scanned += 1
            if scanned > maxWrapperEntries {
                return .truncated
            }
            if name.count > 4, name.lowercased().hasSuffix(".app") {
                matchedAppNames.append(name)
            }
        }
        if matchedAppNames.isEmpty {
            return .empty
        }
        if matchedAppNames.count > 1 {
            return .ambiguous
        }
        return .unique(matchedAppNames[0])
    }

    /// 优先按标准 `Contents/Info.plist` 打开；仅当 `Contents` 明确不存在（`ENOENT`）时，才检查
    /// Apple Silicon Mac App Store 的 iOS/iPadOS 包装结构 `Wrapper/<Unique>.app/Info.plist`：
    /// - 全程 `O_NOFOLLOW` 无跟随、检查非云占位（`SF_DATALESS`）；
    /// - 完整枚举 `Wrapper`（最多 16 项），拒绝读取失败、条目超限截断、缺失内包或存在多个 `.app` 歧义；
    /// - 准确传播 `Wrapper` 阶段的真实错误（权限拒绝、符号链接、歧义等），绝不折叠为原 `Contents` 的 `ENOENT`。
    private static func openInfoPlistNoFollow(appFD: Int32, appPath: String) throws -> (fd: Int32, displayPath: String) {
        let contentsPath = appPath + "/Contents"
        let contentsFD = Darwin.openat(appFD, "Contents", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if contentsFD >= 0 {
            defer { _ = Darwin.close(contentsFD) }
            let plistPath = contentsPath + "/Info.plist"
            let plistFD = Darwin.openat(contentsFD, "Info.plist", O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            guard plistFD >= 0 else {
                throw mapError(errno, operation: "openat(Info.plist)", path: plistPath)
            }
            return (plistFD, plistPath)
        }
        let contentsErr = errno
        guard contentsErr == ENOENT else {
            throw mapError(contentsErr, operation: "openat(Contents)", path: contentsPath)
        }

        // 兼容 iOS/iPadOS App 包装目录：`<App>.app/Wrapper/<Unique>.app/Info.plist`
        let wrapperPath = appPath + "/Wrapper"
        let wrapperFD = Darwin.openat(appFD, "Wrapper", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard wrapperFD >= 0 else {
            let wrapperErr = errno
            if wrapperErr == ENOENT {
                // Contents 与 Wrapper 均真实不存在：按标准缺失返回 Contents ENOENT
                throw mapError(contentsErr, operation: "openat(Contents)", path: contentsPath)
            }
            throw mapError(wrapperErr, operation: "openat(Wrapper)", path: wrapperPath)
        }
        defer { _ = Darwin.close(wrapperFD) }

        var wrapperStat = stat()
        guard Darwin.fstat(wrapperFD, &wrapperStat) == 0 else {
            throw mapError(errno, operation: "fstat(Wrapper)", path: wrapperPath)
        }
        guard (wrapperStat.st_mode & S_IFMT) == S_IFDIR,
              (wrapperStat.st_flags & UInt32(SF_DATALESS)) == 0 else {
            throw SpaceGuardError.invalidPath(path: wrapperPath, reason: "Wrapper 非本地实体目录或为云端占位")
        }

        let innerName: String
        switch Self.inspectWrapperDirectory(fd: wrapperFD) {
        case let .unique(name):
            innerName = name
        case .empty:
            throw SpaceGuardError.invalidPath(path: wrapperPath, reason: "Wrapper 目录未包含有效的 .app 内包")
        case .ambiguous:
            throw SpaceGuardError.invalidPath(path: wrapperPath, reason: "Wrapper 目录包含多个 .app 候选，存在归属歧义")
        case .truncated:
            throw SpaceGuardError.invalidPath(path: wrapperPath, reason: "Wrapper 目录条目超过安全枚举上限，无法核验唯一内包")
        case let .systemError(operation, errnoCode):
            throw mapError(errnoCode, operation: operation, path: wrapperPath)
        }

        let innerPath = wrapperPath + "/" + innerName
        let innerFD = Darwin.openat(wrapperFD, innerName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard innerFD >= 0 else {
            throw mapError(errno, operation: "openat(WrapperApp)", path: innerPath)
        }
        defer { _ = Darwin.close(innerFD) }

        var innerStat = stat()
        guard Darwin.fstat(innerFD, &innerStat) == 0 else {
            throw mapError(errno, operation: "fstat(WrapperApp)", path: innerPath)
        }
        guard (innerStat.st_mode & S_IFMT) == S_IFDIR,
              (innerStat.st_flags & UInt32(SF_DATALESS)) == 0 else {
            throw SpaceGuardError.invalidPath(path: innerPath, reason: "Wrapper 内包非本地实体目录或为云端占位")
        }

        let plistPath = innerPath + "/Info.plist"
        let plistFD = Darwin.openat(innerFD, "Info.plist", O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard plistFD >= 0 else {
            throw mapError(errno, operation: "openat(WrapperInfoPlist)", path: plistPath)
        }
        return (plistFD, plistPath)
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
