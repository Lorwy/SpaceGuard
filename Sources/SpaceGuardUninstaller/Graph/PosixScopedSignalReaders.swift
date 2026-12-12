import Darwin
import Foundation
import SpaceGuardCore
import SpaceGuardStorage

/// 显式作用域物理锚定根目录：通过 `realpath` + `open(..., O_RDONLY | O_DIRECTORY | O_NOFOLLOW)` + `fstat`
/// 锁定唯一 `(canonicalPath, volumeID, fileID)`，并在 TN3150 防实体化区间内执行所有逐段无跟随读取。
public struct PosixScopedSignalRoot: Sendable, Equatable {
    /// 解析后的规范化绝对根路径
    public let canonicalPath: String

    /// 构造时传入的词法绝对根路径（用于兼容 macOS `/var` -> `/private/var` 前缀）
    public let declaredPath: String

    /// 锚定根目录底层文件系统身份 `(volumeID, fileID)`
    public let identity: FileIdentity

    /// 单个 plist 文件最大允许读取字节数（默认 1 MiB，防大文件 OOM）
    public let maxPlistBytes: Int

    /// 单个收据目录最大枚举条目数（默认 4096，超限截断并显式记入失败列表）
    public let maxDirectoryEntries: Int

    /// 创建并锚定只读信号扫描作用域根目录。
    public init(
        rootURL: URL,
        maxPlistBytes: Int = 1_048_576,
        maxDirectoryEntries: Int = 4096
    ) throws {
        guard (1024...16_777_216).contains(maxPlistBytes) else {
            throw SpaceGuardError.invalidPath(path: rootURL.path, reason: "maxPlistBytes 必须在 1024...16_777_216 范围内")
        }
        guard (1...65_536).contains(maxDirectoryEntries) else {
            throw SpaceGuardError.invalidPath(path: rootURL.path, reason: "maxDirectoryEntries 必须在 1...65_536 范围内")
        }

        let rawPath = Self.trimTrailingSlash(rootURL.path)
        guard rawPath.hasPrefix("/"), !rawPath.utf8.contains(0), rawPath != "/" else {
            throw SpaceGuardError.invalidPath(path: rawPath, reason: "扫描根路径非法或拒绝 '/'")
        }

        let anchored: (canonicalPath: String, identity: FileIdentity) = try Self.withMaterializationDisabled {
            guard let resolvedPtr = Darwin.realpath(rawPath, nil) else {
                throw SpaceGuardError.systemCallFailed(operation: "realpath", path: rawPath, errnoCode: errno)
            }
            defer { free(resolvedPtr) }
            let resolvedPath = Self.trimTrailingSlash(String(cString: resolvedPtr))
            guard !resolvedPath.isEmpty, resolvedPath != "/" else {
                throw SpaceGuardError.invalidPath(path: resolvedPath, reason: "扫描根禁止解析为 '/'")
            }

            let fd = Darwin.open(resolvedPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
            guard fd >= 0 else {
                throw Self.mapPosixError(errno, operation: "open(root)", path: resolvedPath)
            }
            defer { _ = Darwin.close(fd) }

            let rootIdentity = try Self.verifyFDStat(
                fd: fd,
                path: resolvedPath,
                expectDirectory: true,
                expectedVolumeID: nil
            )
            return (resolvedPath, rootIdentity)
        }

        self.canonicalPath = anchored.canonicalPath
        self.declaredPath = rawPath
        self.identity = anchored.identity
        self.maxPlistBytes = maxPlistBytes
        self.maxDirectoryEntries = maxDirectoryEntries
    }

    /// 词法校验目标路径必须位于本锚定根目录之内，禁止 `.`、`..`、NUL 或越界路径。
    public func resolveRelativeComponents(for targetURL: URL) throws -> (canonicalTargetPath: String, components: [String]) {
        let rawPath = Self.trimTrailingSlash(targetURL.path)
        let parts = rawPath.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard rawPath.hasPrefix("/"), !rawPath.utf8.contains(0), !parts.contains("."), !parts.contains("..") else {
            throw SpaceGuardError.invalidPath(path: rawPath, reason: "目标路径包含非法段或非绝对路径")
        }

        let suffix: String?
        if rawPath == canonicalPath || rawPath == declaredPath {
            suffix = ""
        } else if rawPath.hasPrefix(canonicalPath + "/") {
            suffix = String(rawPath.dropFirst(canonicalPath.count + 1))
        } else if rawPath.hasPrefix(declaredPath + "/") {
            suffix = String(rawPath.dropFirst(declaredPath.count + 1))
        } else {
            suffix = nil
        }

        guard let suffix else {
            throw SpaceGuardError.invalidPath(path: rawPath, reason: "目标路径超出已锚定扫描根范围")
        }
        let components = suffix.isEmpty ? [] : suffix.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        let canonical = components.isEmpty ? canonicalPath : canonicalPath + "/" + components.joined(separator: "/")
        return (canonical, components)
    }

    /// 若路径在作用域内则映射为规范化路径；用于规范化收据前缀与拥有路径。
    public func canonicalizePathIfInside(_ rawPath: String) -> String {
        guard let normalized = InstalledAppRecord.normalizeLexicalAbsolutePath(rawPath) else { return rawPath }
        if normalized == declaredPath { return canonicalPath }
        if normalized.hasPrefix(declaredPath + "/") {
            return canonicalPath + String(normalized.dropFirst(declaredPath.count))
        }
        return normalized
    }

    /// 在 TN3150 防实体化区间内打开作用域内目录句柄并交由闭包从同一 FD 相对读取，绝不关闭重开。
    func withVerifiedDirectoryFD<T>(
        at directoryURL: URL,
        expectedIdentity: FileIdentity? = nil,
        _ body: (_ dirFD: Int32, _ identity: FileIdentity, _ canonicalPath: String) throws -> T
    ) throws -> T {
        try Self.withMaterializationDisabled {
            let opened = try openAnchoredDescriptor(for: directoryURL, expectDirectory: true)
            defer { _ = Darwin.close(opened.fd) }
            if let expectedIdentity, opened.identity != expectedIdentity {
                throw SpaceGuardError.toctouMismatch(
                    path: opened.canonicalPath,
                    reason: "目录身份与上游观测不一致，拒绝复用"
                )
            }
            return try body(opened.fd, opened.identity, opened.canonicalPath)
        }
    }

    /// 逐段无跟随打开作用域内目录句柄并返回其规范化路径与 `(volumeID, fileID)`（全程在防实体化区间内）。
    func inspectDirectoryIdentity(at directoryURL: URL) throws -> (identity: FileIdentity, canonicalPath: String) {
        try withVerifiedDirectoryFD(at: directoryURL) { _, identity, canonicalPath in
            (identity, canonicalPath)
        }
    }

    /// 按作用域逐段无跟随打开 plist 文件句柄并在 `maxPlistBytes` 上限内流式读取解析为字典。
    func readPlistDictionary(at fileURL: URL) throws -> (dictionary: [String: Any], canonicalPath: String) {
        try Self.withMaterializationDisabled {
            let opened = try openAnchoredDescriptor(for: fileURL, expectDirectory: false)
            defer { _ = Darwin.close(opened.fd) }
            let dict = try Self.readBoundedPlistFromFD(fd: opened.fd, displayPath: opened.canonicalPath, maxPlistBytes: maxPlistBytes)
            return (dict, opened.canonicalPath)
        }
    }

    /// 从已锚定的父目录句柄出发，逐段 `openat(..., O_NOFOLLOW)` 读取目标 plist 字典（确保与父目录同一对象）。
    func readPlistDictionary(
        fromDirectoryFD baseFD: Int32,
        relativePathComponents: [String],
        displayPath: String
    ) throws -> [String: Any] {
        guard !relativePathComponents.isEmpty else {
            throw SpaceGuardError.invalidPath(path: displayPath, reason: "缺少相对 plist 路径组件")
        }
        return try Self.withMaterializationDisabled {
            var currentFD = Darwin.dup(baseFD)
            guard currentFD >= 0 else {
                throw Self.mapPosixError(errno, operation: "dup", path: displayPath)
            }
            defer { _ = Darwin.close(currentFD) }

            var runningPath = displayPath
            for (index, part) in relativePathComponents.enumerated() {
                guard !part.isEmpty, part != ".", part != ".." else {
                    throw SpaceGuardError.invalidPath(path: displayPath, reason: "相对路径包含非法段")
                }
                let isLast = (index == relativePathComponents.count - 1)
                let flags: Int32 = isLast ? (O_RDONLY | O_NOFOLLOW | O_NONBLOCK) : (O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
                runningPath += "/" + part

                let nextFD = Darwin.openat(currentFD, part, flags)
                guard nextFD >= 0 else {
                    throw Self.mapPosixError(errno, operation: "openat", path: runningPath)
                }
                _ = Darwin.close(currentFD)
                currentFD = nextFD

                _ = try Self.verifyFDStat(
                    fd: currentFD,
                    path: runningPath,
                    expectDirectory: !isLast,
                    expectedVolumeID: identity.volumeID
                )
            }

            return try Self.readBoundedPlistFromFD(fd: currentFD, displayPath: runningPath, maxPlistBytes: maxPlistBytes)
        }
    }

    /// 在 TN3150 防实体化区间内打开作用域内目录句柄并直接从该同一 FD 枚举子项名称（区分正常末尾与 `readdir` 错误）。
    func openAndListDirectory(
        at directoryURL: URL
    ) throws -> (dirFD: Int32, names: [String], canonicalPath: String, wasTruncated: Bool, enumerationError: Int32?) {
        try Self.withMaterializationDisabled {
            let opened = try openAnchoredDescriptor(for: directoryURL, expectDirectory: true)
            let dupFD = Darwin.dup(opened.fd)
            guard dupFD >= 0 else {
                let code = errno
                _ = Darwin.close(opened.fd)
                throw Self.mapPosixError(code, operation: "dup", path: opened.canonicalPath)
            }
            guard let dirPtr = Darwin.fdopendir(dupFD) else {
                let code = errno
                _ = Darwin.close(dupFD)
                _ = Darwin.close(opened.fd)
                throw Self.mapPosixError(code, operation: "fdopendir", path: opened.canonicalPath)
            }
            defer { _ = Darwin.closedir(dirPtr) }

            var names: [String] = []
            var wasTruncated = false
            var enumerationError: Int32?
            while true {
                errno = 0
                guard let entry = Darwin.readdir(dirPtr) else {
                    let readErr = errno
                    if readErr != 0 {
                        enumerationError = readErr
                    }
                    break
                }
                let name = withUnsafePointer(to: &entry.pointee.d_name) { ptr -> String in
                    ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(cString: $0) }
                }
                if name == "." || name == ".." { continue }
                if names.count >= maxDirectoryEntries {
                    wasTruncated = true
                    break
                }
                names.append(name)
            }
            return (opened.fd, names.sorted(), opened.canonicalPath, wasTruncated, enumerationError)
        }
    }

    private func openAnchoredDescriptor(
        for targetURL: URL,
        expectDirectory: Bool
    ) throws -> (fd: Int32, identity: FileIdentity, canonicalPath: String) {
        let resolved = try resolveRelativeComponents(for: targetURL)
        var currentFD = Darwin.open(canonicalPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard currentFD >= 0 else {
            throw Self.mapPosixError(errno, operation: "open(root)", path: canonicalPath)
        }

        do {
            let rootStat = try Self.verifyFDStat(
                fd: currentFD,
                path: canonicalPath,
                expectDirectory: true,
                expectedVolumeID: identity.volumeID
            )
            guard rootStat == identity else {
                throw SpaceGuardError.toctouMismatch(
                    path: canonicalPath,
                    reason: "锚定扫描根目录身份已发生变化，拒绝继续读取"
                )
            }

            if resolved.components.isEmpty {
                guard expectDirectory else {
                    throw SpaceGuardError.invalidPath(path: canonicalPath, reason: "期望普通文件但目标是根目录")
                }
                return (currentFD, rootStat, resolved.canonicalTargetPath)
            }

            var currentPath = canonicalPath
            for (index, part) in resolved.components.enumerated() {
                let isLast = (index == resolved.components.count - 1)
                let dirFlag = isLast ? expectDirectory : true
                let flags: Int32 = dirFlag ? (O_RDONLY | O_DIRECTORY | O_NOFOLLOW) : (O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
                currentPath += "/" + part

                let nextFD = Darwin.openat(currentFD, part, flags)
                guard nextFD >= 0 else {
                    throw Self.mapPosixError(errno, operation: "openat", path: currentPath)
                }
                _ = Darwin.close(currentFD)
                currentFD = nextFD

                let id = try Self.verifyFDStat(
                    fd: currentFD,
                    path: currentPath,
                    expectDirectory: dirFlag,
                    expectedVolumeID: identity.volumeID
                )
                if isLast {
                    return (currentFD, id, resolved.canonicalTargetPath)
                }
            }
            throw SpaceGuardError.invalidPath(path: resolved.canonicalTargetPath, reason: "空遍历状态")
        } catch {
            _ = Darwin.close(currentFD)
            throw error
        }
    }

    /// 仅在调用方确认选择之后使用：身份在持续持有的 App FD 上取得，不推断选中时已有可信身份。
    public static func readSelectedLocalAppInfo(at appURL: URL) throws -> SelectedLocalAppInfo {
        try observeSelectedLocalApp(at: appURL).info
    }

    /// 与显示信息来自同一次有界读取。安装键仅说明当次持有的 App 对象，不代表当前路径或归属。
    package static func observeSelectedLocalApp(
        at appURL: URL
    ) throws -> (info: SelectedLocalAppInfo, installation: AppInstallationKey) {
        let path = appURL.path
        let parts = path.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
        let host = appURL.host?.lowercased()
        guard appURL.isFileURL, host == nil || host == "" || host == "localhost",
              path.hasPrefix("/"), !path.utf8.contains(0),
              !parts.isEmpty, parts.count <= 128,
              parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
              let name = parts.last, name.count > 4, name.lowercased().hasSuffix(".app") else {
            throw SpaceGuardError.invalidPath(path: path, reason: "需要明确选择一个本地 App 包")
        }
        return try withMaterializationDisabled {
            let flags: Int32 = O_RDONLY | O_NOFOLLOW | O_DIRECTORY | O_CLOEXEC
            var directory = Darwin.open("/", flags)
            guard directory >= 0 else { throw mapPosixError(errno, operation: "open", path: path) }
            defer { _ = Darwin.close(directory) }
            for part in parts {
                try Task.checkCancellation()
                _ = try selectedBundleIdentity(directory, path: path, isDirectory: true)
                let next = Darwin.openat(directory, String(part), flags)
                guard next >= 0 else { throw mapPosixError(errno, operation: "openat", path: path) }
                _ = Darwin.close(directory)
                directory = next
            }

            try Task.checkCancellation()
            let appIdentity = try selectedBundleIdentity(directory, path: path, isDirectory: true)
            let contents = Darwin.openat(directory, "Contents", flags)
            guard contents >= 0 else { throw mapPosixError(errno, operation: "openat(Contents)", path: path) }
            defer { _ = Darwin.close(contents) }
            _ = try selectedBundleIdentity(contents, path: path, isDirectory: true, expectedVolume: appIdentity.volumeID)
            var observedInfo = stat()
            guard fstatat(contents, "Info.plist", &observedInfo, AT_SYMLINK_NOFOLLOW) == 0 else {
                throw mapPosixError(errno, operation: "fstatat(Info.plist)", path: path)
            }
            guard observedInfo.st_mode & S_IFMT == S_IFREG,
                  observedInfo.st_flags & UInt32(SF_DATALESS) == 0,
                  observedInfo.st_nlink == 1, observedInfo.st_dev != 0, observedInfo.st_ino != 0,
                  UInt64(UInt32(bitPattern: observedInfo.st_dev)) == appIdentity.volumeID else {
                throw SpaceGuardError.invalidPath(path: path, reason: "Info.plist 不是已核验的本地同卷普通文件")
            }
            let plist = Darwin.openat(contents, "Info.plist", O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
            guard plist >= 0 else { throw mapPosixError(errno, operation: "openat(Info.plist)", path: path) }
            defer { _ = Darwin.close(plist) }
            let infoIdentity = try selectedBundleIdentity(plist, path: path, isDirectory: false,
                                                          expectedVolume: appIdentity.volumeID)
            let initial = try selectedPlistObservation(observedInfo, path: path)
            var openedInfo = stat()
            guard Darwin.fstat(plist, &openedInfo) == 0 else {
                throw mapPosixError(errno, operation: "fstat(Info.plist)", path: path)
            }
            guard initial.identity == infoIdentity, try selectedPlistObservation(openedInfo, path: path) == initial else {
                throw SpaceGuardError.toctouMismatch(path: path, reason: "Info.plist 观测发生变化")
            }
            try Task.checkCancellation()
            let dictionary = try readBoundedPlistFromFD(fd: plist, displayPath: path, maxPlistBytes: 1_048_576,
                                                        expectedByteCount: initial.size)
            try Task.checkCancellation()
            let currentApp = try selectedBundleIdentity(directory, path: path, isDirectory: true)
            let currentInfo = try selectedBundleIdentity(plist, path: path, isDirectory: false,
                                                         expectedVolume: appIdentity.volumeID)
            var readerEnd = stat()
            var nameEnd = stat()
            guard Darwin.fstat(plist, &readerEnd) == 0,
                  fstatat(contents, "Info.plist", &nameEnd, AT_SYMLINK_NOFOLLOW) == 0 else {
                throw mapPosixError(errno, operation: "复核 Info.plist 观测", path: path)
            }
            guard currentApp == appIdentity, currentInfo == infoIdentity,
                  try selectedPlistObservation(readerEnd, path: path) == initial,
                  try selectedPlistObservation(nameEnd, path: path) == initial,
                  // 身份字段只能核验，不能像展示用的名称、版本那样裁剪后再绑定。
                  let bundleID = dictionary["CFBundleIdentifier"] as? String,
                  let checkedID = selectedDisplayField(bundleID),
                  bundleID.utf8.elementsEqual(checkedID.utf8) else {
                throw SpaceGuardError.invalidPath(path: path, reason: "无法核实该包的身份或 Bundle ID")
            }
            let info = SelectedLocalAppInfo(
                name: selectedDisplayField(dictionary["CFBundleDisplayName"])
                    ?? selectedDisplayField(dictionary["CFBundleName"]) ?? String(name.dropLast(4)),
                bundleID: bundleID,
                version: selectedDisplayField(dictionary["CFBundleShortVersionString"])
                    ?? selectedDisplayField(dictionary["CFBundleVersion"])
            )
            return (info, AppInstallationKey(installation: appIdentity, bundleID: bundleID))
        }
    }

    private static func selectedDisplayField(_ value: Any?) -> String? {
        guard let raw = value as? String, raw.utf8.count <= 512,
              !raw.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        let field = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return field.isEmpty ? nil : field
    }

    private static func selectedBundleIdentity(
        _ fd: Int32, path: String, isDirectory: Bool, expectedVolume: UInt64? = nil
    ) throws -> FileIdentity {
        var info = stat()
        var volume = statfs()
        guard Darwin.fstat(fd, &info) == 0, fstatfs(fd, &volume) == 0 else {
            throw mapPosixError(errno, operation: "检查本地包范围", path: path)
        }
        let volumeID = UInt64(UInt32(bitPattern: info.st_dev))
        guard volume.f_flags & UInt32(MNT_LOCAL) != 0,
              info.st_flags & UInt32(SF_DATALESS) == 0,
              info.st_dev != 0, info.st_ino != 0,
              expectedVolume == nil || volumeID == expectedVolume,
              info.st_mode & S_IFMT == (isDirectory ? S_IFDIR : S_IFREG),
              isDirectory || info.st_nlink == 1 else {
            throw SpaceGuardError.invalidPath(path: path, reason: "包范围不是已核验的本地同卷对象")
        }
        return FileIdentity(volumeID: volumeID, fileID: UInt64(info.st_ino))
    }

    /// 仅用于判断单包读前后是否观察到同一版本，不作为原子快照或签名证明。
    struct SelectedPlistObservation: Equatable {
        let identity: FileIdentity
        let size: Int64
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int
        let changedSeconds: Int
        let changedNanoseconds: Int
    }

    private static func selectedPlistObservation(_ info: stat, path: String) throws -> SelectedPlistObservation {
        let modified = info.st_mtimespec
        let changed = info.st_ctimespec
        guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1, info.st_dev != 0, info.st_ino != 0,
              info.st_flags & UInt32(SF_DATALESS) == 0, info.st_size >= 0,
              (0..<1_000_000_000).contains(modified.tv_nsec),
              (0..<1_000_000_000).contains(changed.tv_nsec) else {
            throw SpaceGuardError.invalidPath(path: path, reason: "无法验证 Info.plist 的稳定观测")
        }
        return .init(identity: .init(volumeID: UInt64(UInt32(bitPattern: info.st_dev)), fileID: UInt64(info.st_ino)),
                     size: info.st_size, modifiedSeconds: modified.tv_sec, modifiedNanoseconds: modified.tv_nsec,
                     changedSeconds: changed.tv_sec, changedNanoseconds: changed.tv_nsec)
    }

    private static func readBoundedPlistFromFD(
        fd: Int32, displayPath: String, maxPlistBytes: Int, expectedByteCount: Int64? = nil
    ) throws -> [String: Any] {
        var st = stat()
        guard Darwin.fstat(fd, &st) == 0 else {
            throw Self.mapPosixError(errno, operation: "fstat(plist)", path: displayPath)
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            throw SpaceGuardError.invalidPath(path: displayPath, reason: "目标 plist 不是普通文件")
        }
        guard st.st_size >= 0, st.st_size <= Int64(maxPlistBytes) else {
            throw SpaceGuardError.invalidPath(
                path: displayPath,
                reason: "plist 文件大小（\(st.st_size)）超过安全上限 \(maxPlistBytes) 字节"
            )
        }

        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 8192)
        while true {
            let remainingBudget = (maxPlistBytes + 1) - data.count
            let chunkLimit = min(buffer.count, remainingBudget)
            let count = buffer.withUnsafeMutableBytes { raw -> ssize_t in
                guard let base = raw.baseAddress else { return 0 }
                return Darwin.read(fd, base, chunkLimit)
            }
            if count == 0 { break }
            if count < 0 {
                if errno == EINTR { continue }
                throw Self.mapPosixError(errno, operation: "read", path: displayPath)
            }
            if data.count + count > maxPlistBytes {
                throw SpaceGuardError.invalidPath(
                    path: displayPath,
                    reason: "plist 流式读取字节超过安全上限 \(maxPlistBytes) 字节"
                )
            }
            data.append(buffer, count: count)
        }

        if let expectedByteCount, Int64(data.count) != expectedByteCount {
            throw SpaceGuardError.toctouMismatch(path: displayPath, reason: "Info.plist 的读取字节数与观测不一致")
        }
        let obj = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        guard let dict = obj as? [String: Any] else {
            throw SpaceGuardError.invalidPath(path: displayPath, reason: "plist 根节点必须为字典")
        }
        return dict
    }

    private static func verifyFDStat(
        fd: Int32,
        path: String,
        expectDirectory: Bool,
        expectedVolumeID: UInt64?
    ) throws -> FileIdentity {
        var st = stat()
        guard Darwin.fstat(fd, &st) == 0 else {
            throw mapPosixError(errno, operation: "fstat", path: path)
        }
        let kind = st.st_mode & S_IFMT
        if kind == S_IFLNK || (expectDirectory && kind != S_IFDIR) || (!expectDirectory && kind != S_IFREG) {
            throw SpaceGuardError.invalidPath(path: path, reason: "文件类型不符合预期或命中符号链接")
        }
        let volumeID = UInt64(UInt32(bitPattern: st.st_dev))
        if let expectedVolumeID, volumeID != expectedVolumeID {
            throw SpaceGuardError.toctouMismatch(path: path, reason: "检测到跨卷挂载点，拒绝越界读取")
        }
        return FileIdentity(volumeID: volumeID, fileID: UInt64(st.st_ino))
    }

    private static func mapPosixError(_ err: Int32, operation: String, path: String) -> SpaceGuardError {
        if err == EACCES || err == EPERM {
            return .permissionDenied(path: path, errnoCode: err)
        }
        if err == ELOOP {
            return .invalidPath(path: path, reason: "命中符号链接，拒绝跟随（ELOOP）")
        }
        return .systemCallFailed(operation: operation, path: path, errnoCode: err)
    }

    private static func trimTrailingSlash(_ path: String) -> String {
        var result = path
        while result.count > 1 && result.hasSuffix("/") { result.removeLast() }
        return result
    }

    private static func withMaterializationDisabled<T>(_ body: () throws -> T) throws -> T {
        errno = 0
        let previousPolicy = getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD)
        if previousPolicy == -1 {
            throw SpaceGuardError.systemCallFailed(operation: "getiopolicy_np", path: "", errnoCode: errno)
        }
        if previousPolicy != IOPOL_MATERIALIZE_DATALESS_FILES_OFF {
            errno = 0
            if setiopolicy_np(
                IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES,
                IOPOL_SCOPE_THREAD,
                IOPOL_MATERIALIZE_DATALESS_FILES_OFF
            ) == -1 {
                throw SpaceGuardError.systemCallFailed(operation: "setiopolicy_np", path: "", errnoCode: errno)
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

/// 句柄绑定只读 `.app/Contents/Info.plist` 信号读取器（全程保留同一 `.app` 目录句柄相对读取，绝不关闭重开）。
public struct PosixScopedBundleInfoReader: BundleInfoReading, Sendable {
    private let scope: PosixScopedSignalRoot

    /// 创建绑定指定扫描作用域的 Bundle Info 读取器。
    public init(scope: PosixScopedSignalRoot) {
        self.scope = scope
    }

    /// 离线/作用域内按路径只读入口；不校验上游 `FileIdentity`，不能建立可信归属。
    public func readBundleInfo(atAppURL appURL: URL) throws -> AppBundleInfoSignal {
        try readBundleInfoInternal(atAppURL: appURL, expectedIdentity: nil)
    }

    /// 绑定非零上游安装身份，在同一 `.app` 目录句柄内校验 `fstat` 一致性并相对读取 `Contents/Info.plist`。
    public func readBundleInfo(
        atAppURL appURL: URL,
        expectedIdentity: FileIdentity
    ) throws -> AppBundleInfoSignal {
        guard expectedIdentity.volumeID != 0, expectedIdentity.fileID != 0 else {
            throw SpaceGuardError.toctouMismatch(path: appURL.path, reason: "拒绝零值上游安装身份")
        }
        return try readBundleInfoInternal(atAppURL: appURL, expectedIdentity: expectedIdentity)
    }

    private func readBundleInfoInternal(
        atAppURL appURL: URL,
        expectedIdentity: FileIdentity?
    ) throws -> AppBundleInfoSignal {
        try scope.withVerifiedDirectoryFD(at: appURL, expectedIdentity: expectedIdentity) { appFD, _, canonicalAppPath in
            let dict = try scope.readPlistDictionary(
                fromDirectoryFD: appFD,
                relativePathComponents: ["Contents", "Info.plist"],
                displayPath: canonicalAppPath
            )
            let infoPath = canonicalAppPath + "/Contents/Info.plist"
            guard let bundleID = dict["CFBundleIdentifier"] as? String, !bundleID.isEmpty else {
                throw SpaceGuardError.invalidPath(path: infoPath, reason: "缺少 CFBundleIdentifier")
            }
            let privileged = (dict["SMPrivilegedExecutables"] as? [String: String]) ?? [:]
            return AppBundleInfoSignal(
                bundleID: bundleID,
                displayName: dict["CFBundleDisplayName"] as? String,
                bundleName: dict["CFBundleName"] as? String,
                shortVersion: dict["CFBundleShortVersionString"] as? String,
                bundleVersion: dict["CFBundleVersion"] as? String,
                executableName: dict["CFBundleExecutable"] as? String,
                privilegedExecutables: privileged
            )
        }
    }
}

extension PosixScopedBundleInfoReader: InstallationBoundBundleInfoReading {}

/// 句柄绑定只读沙盒容器 `.com.apple.containermanagerd.metadata.plist` 读取器（全程保留同一容器目录句柄相对读取）。
public struct PosixScopedSandboxContainerReader: SandboxContainerReading, Sendable {
    private let scope: PosixScopedSignalRoot

    /// 创建绑定指定扫描作用域的沙盒容器元数据读取器。
    public init(scope: PosixScopedSignalRoot) {
        self.scope = scope
    }

    public func readContainerMetadata(atContainerURL containerURL: URL) throws -> SandboxContainerSignal {
        try readContainerMetadata(atContainerURL: containerURL, expectedIdentity: nil)
    }

    /// 绑定可选上游身份，在同一容器目录句柄内相对读取 `.com.apple.containermanagerd.metadata.plist`。
    public func readContainerMetadata(
        atContainerURL containerURL: URL,
        expectedIdentity: FileIdentity?
    ) throws -> SandboxContainerSignal {
        try scope.withVerifiedDirectoryFD(
            at: containerURL,
            expectedIdentity: expectedIdentity
        ) { containerFD, _, canonicalContainer in
            let metaName = ".com.apple.containermanagerd.metadata.plist"
            let dict = try scope.readPlistDictionary(
                fromDirectoryFD: containerFD,
                relativePathComponents: [metaName],
                displayPath: canonicalContainer
            )
            let metaPath = canonicalContainer + "/" + metaName
            guard let metadataID = dict["MCMMetadataIdentifier"] as? String, !metadataID.isEmpty else {
                throw SpaceGuardError.invalidPath(path: metaPath, reason: "缺少 MCMMetadataIdentifier")
            }
            let contentClass = (dict["MCMMetadataContentClass"] as? NSNumber)?.intValue
            let isGroup = (contentClass == 7)
                || URL(fileURLWithPath: canonicalContainer).deletingLastPathComponent().lastPathComponent == "Group Containers"
            return SandboxContainerSignal(
                metadataIdentifier: metadataID,
                containerPath: canonicalContainer,
                isGroupContainer: isGroup
            )
        }
    }
}

/// 句柄绑定只读安装包收据 `.plist` 读取器（支持单文件读取与同一目录 FD 枚举防 TOCTOU，超限或损坏均记入 `readFailures`）。
public struct PosixScopedPackageReceiptReader: PackageReceiptReading, Sendable {
    private let scope: PosixScopedSignalRoot
    private static let missingPathsReason = "缺少有效收据路径清单，存在覆盖缺口"

    /// 创建绑定指定扫描作用域的安装包收据读取器。
    public init(scope: PosixScopedSignalRoot) {
        self.scope = scope
    }

    public func readReceipt(atURL receiptURL: URL) throws -> PackageReceiptSignal {
        let parsed = try scope.readPlistDictionary(at: receiptURL)
        let receipt = try buildReceiptSignal(from: parsed.dictionary, canonicalPath: parsed.canonicalPath)
        // 单文件入口不能携带覆盖诊断，不能将未知清单作为完整收据返回。
        guard !receipt.coverageGap else {
            throw SpaceGuardError.invalidPath(path: parsed.canonicalPath, reason: Self.missingPathsReason)
        }
        return receipt.signal
    }

    public func readReceipts(fromDirectoryURL directoryURL: URL) throws -> PackageReceiptBatchResult {
        let listing = try scope.openAndListDirectory(at: directoryURL)
        defer { _ = Darwin.close(listing.dirFD) }
        return processReceiptListing(
            dirFD: listing.dirFD,
            names: listing.names,
            canonicalPath: listing.canonicalPath,
            wasTruncated: listing.wasTruncated,
            enumerationError: listing.enumerationError
        )
    }

    internal func processReceiptListing(
        dirFD: Int32,
        names: [String],
        canonicalPath: String,
        wasTruncated: Bool,
        enumerationError: Int32?
    ) -> PackageReceiptBatchResult {
        var receipts: [PackageReceiptSignal] = []
        var failures: [SignalReadFailure] = []
        if let enumErr = enumerationError {
            failures.append(
                SignalReadFailure(
                    path: canonicalPath,
                    kind: .packageReceipt,
                    reason: "收据目录 readdir 枚举失败（errno=\(enumErr)），存在覆盖缺口"
                )
            )
        }
        if wasTruncated {
            failures.append(
                SignalReadFailure(
                    path: canonicalPath,
                    kind: .packageReceipt,
                    reason: "收据目录条目超过上限 \(scope.maxDirectoryEntries)，已截断剩余条目"
                )
            )
        }

        for name in names where name.hasSuffix(".plist") {
            let entryPath = canonicalPath + "/" + name
            do {
                let dict = try scope.readPlistDictionary(
                    fromDirectoryFD: dirFD,
                    relativePathComponents: [name],
                    displayPath: canonicalPath
                )
                let receipt = try buildReceiptSignal(from: dict, canonicalPath: entryPath)
                receipts.append(receipt.signal)
                // 明确的空清单与无法获知清单不同；保留能解析的收据，但不得把未知覆盖记作完整。
                if receipt.coverageGap {
                    failures.append(
                        SignalReadFailure(
                            path: entryPath, kind: .packageReceipt,
                            reason: Self.missingPathsReason
                        )
                    )
                }
            } catch {
                failures.append(
                    SignalReadFailure(
                        path: entryPath,
                        kind: .packageReceipt,
                        reason: error.localizedDescription
                    )
                )
            }
        }
        return PackageReceiptBatchResult(receipts: receipts, readFailures: failures)
    }

    private func buildReceiptSignal(
        from dictionary: [String: Any], canonicalPath: String
    ) throws -> (signal: PackageReceiptSignal, coverageGap: Bool) {
        guard let packageID = dictionary["PackageIdentifier"] as? String, !packageID.isEmpty else {
            throw SpaceGuardError.invalidPath(path: canonicalPath, reason: "缺少 PackageIdentifier")
        }
        let prefix = scope.canonicalizePathIfInside((dictionary["InstallPrefixPath"] as? String) ?? "/")
        let primaryPaths = dictionary["OwnedPaths"] as? [String]
        let rawPaths = primaryPaths ?? (dictionary["Paths"] as? [String])
        let coverageGap = rawPaths == nil || (dictionary["OwnedPaths"] != nil && primaryPaths == nil)
        let owned = (rawPaths ?? []).compactMap { entry -> String? in
            let full = entry.hasPrefix("/") ? entry : (prefix == "/" ? "/\(entry)" : "\(prefix)/\(entry)")
            return InstalledAppRecord.normalizeLexicalAbsolutePath(scope.canonicalizePathIfInside(full))
        }
        return (
            PackageReceiptSignal(packageID: packageID, installPrefixPath: prefix, ownedPaths: owned, receiptPath: canonicalPath),
            coverageGap
        )
    }
}

/// 保守未知代码签名读取器：不调用未绑定文件句柄的 `Security`/`SecStaticCode*` API，统一返回 `.unknown`。
public struct ConservativeUnknownCodeSignatureReader: CodeSignatureReading, Sendable {
    /// 创建保守未知签名读取器。
    public init() {}

    public func readCodeSignature(atAppURL appURL: URL) -> AppCodeSignatureSignal {
        AppCodeSignatureSignal(signatureState: .unknown)
    }
}

/// 只读单包入口对 App 层暴露的最少元数据，不代表签名、安装来源或文件归属。
public struct SelectedLocalAppInfo: Equatable, Sendable {
    public let name: String
    public let bundleID: String
    public let version: String?

    public init(name: String, bundleID: String, version: String?) {
        self.name = name
        self.bundleID = bundleID
        self.version = version
    }
}
