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

    /// 逐段无跟随打开作用域内目录句柄并返回其规范化路径与 `(volumeID, fileID)`。
    func inspectDirectoryIdentity(at directoryURL: URL) throws -> (identity: FileIdentity, canonicalPath: String) {
        let opened = try openAnchoredDescriptor(for: directoryURL, expectDirectory: true)
        _ = Darwin.close(opened.fd)
        return (opened.identity, opened.canonicalPath)
    }

    /// 按作用域逐段无跟随打开 plist 文件句柄并在 `maxPlistBytes` 上限内流式读取解析为字典。
    func readPlistDictionary(at fileURL: URL) throws -> (dictionary: [String: Any], canonicalPath: String) {
        try Self.withMaterializationDisabled {
            let opened = try openAnchoredDescriptor(for: fileURL, expectDirectory: false)
            defer { _ = Darwin.close(opened.fd) }
            let dict = try readBoundedPlistFromFD(fd: opened.fd, displayPath: opened.canonicalPath)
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

            return try readBoundedPlistFromFD(fd: currentFD, displayPath: runningPath)
        }
    }

    /// 打开作用域内目录句柄并直接从该同一 FD 枚举子项名称（返回排序后的名称、规范化路径与是否触及上限截断）。
    func openAndListDirectory(
        at directoryURL: URL
    ) throws -> (dirFD: Int32, names: [String], canonicalPath: String, wasTruncated: Bool) {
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
        while let entry = Darwin.readdir(dirPtr) {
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
        return (opened.fd, names.sorted(), opened.canonicalPath, wasTruncated)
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

    private func readBoundedPlistFromFD(fd: Int32, displayPath: String) throws -> [String: Any] {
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

/// 句柄绑定只读 `.app/Contents/Info.plist` 信号读取器（全程在锚定作用域内通过 `openat(..., O_NOFOLLOW)` 与 FD 有界读取）。
public struct PosixScopedBundleInfoReader: BundleInfoReading, Sendable {
    private let scope: PosixScopedSignalRoot

    /// 创建绑定指定扫描作用域的 Bundle Info 读取器。
    public init(scope: PosixScopedSignalRoot) {
        self.scope = scope
    }

    public func readBundleInfo(atAppURL appURL: URL) throws -> AppBundleInfoSignal {
        let openedApp = try scope.inspectDirectoryIdentity(at: appURL)
        _ = openedApp
        let infoURL = appURL.appendingPathComponent("Contents/Info.plist", isDirectory: false)
        let parsed = try scope.readPlistDictionary(at: infoURL)
        guard let bundleID = parsed.dictionary["CFBundleIdentifier"] as? String, !bundleID.isEmpty else {
            throw SpaceGuardError.invalidPath(path: parsed.canonicalPath, reason: "缺少 CFBundleIdentifier")
        }
        let privileged = (parsed.dictionary["SMPrivilegedExecutables"] as? [String: String]) ?? [:]
        return AppBundleInfoSignal(
            bundleID: bundleID,
            displayName: parsed.dictionary["CFBundleDisplayName"] as? String,
            bundleName: parsed.dictionary["CFBundleName"] as? String,
            shortVersion: parsed.dictionary["CFBundleShortVersionString"] as? String,
            bundleVersion: parsed.dictionary["CFBundleVersion"] as? String,
            executableName: parsed.dictionary["CFBundleExecutable"] as? String,
            privilegedExecutables: privileged
        )
    }
}

/// 句柄绑定只读沙盒容器 `.com.apple.containermanagerd.metadata.plist` 读取器。
public struct PosixScopedSandboxContainerReader: SandboxContainerReading, Sendable {
    private let scope: PosixScopedSignalRoot

    /// 创建绑定指定扫描作用域的沙盒容器元数据读取器。
    public init(scope: PosixScopedSignalRoot) {
        self.scope = scope
    }

    public func readContainerMetadata(atContainerURL containerURL: URL) throws -> SandboxContainerSignal {
        let inspected = try scope.inspectDirectoryIdentity(at: containerURL)
        let metaURL = containerURL.appendingPathComponent(".com.apple.containermanagerd.metadata.plist", isDirectory: false)
        let parsed = try scope.readPlistDictionary(at: metaURL)
        guard let metadataID = parsed.dictionary["MCMMetadataIdentifier"] as? String, !metadataID.isEmpty else {
            throw SpaceGuardError.invalidPath(path: parsed.canonicalPath, reason: "缺少 MCMMetadataIdentifier")
        }
        let contentClass = (parsed.dictionary["MCMMetadataContentClass"] as? NSNumber)?.intValue
        let isGroup = (contentClass == 7)
            || URL(fileURLWithPath: inspected.canonicalPath).deletingLastPathComponent().lastPathComponent == "Group Containers"
        return SandboxContainerSignal(
            metadataIdentifier: metadataID,
            containerPath: inspected.canonicalPath,
            isGroupContainer: isGroup
        )
    }
}

/// 句柄绑定只读安装包收据 `.plist` 读取器（支持单文件读取与同一目录 FD 枚举防 TOCTOU，超限或损坏均记入 `readFailures`）。
public struct PosixScopedPackageReceiptReader: PackageReceiptReading, Sendable {
    private let scope: PosixScopedSignalRoot

    /// 创建绑定指定扫描作用域的安装包收据读取器。
    public init(scope: PosixScopedSignalRoot) {
        self.scope = scope
    }

    public func readReceipt(atURL receiptURL: URL) throws -> PackageReceiptSignal {
        let parsed = try scope.readPlistDictionary(at: receiptURL)
        return try buildReceiptSignal(from: parsed.dictionary, canonicalPath: parsed.canonicalPath)
    }

    public func readReceipts(fromDirectoryURL directoryURL: URL) throws -> PackageReceiptBatchResult {
        let listing = try scope.openAndListDirectory(at: directoryURL)
        defer { _ = Darwin.close(listing.dirFD) }

        var receipts: [PackageReceiptSignal] = []
        var failures: [SignalReadFailure] = []
        if listing.wasTruncated {
            failures.append(
                SignalReadFailure(
                    path: listing.canonicalPath,
                    kind: .packageReceipt,
                    reason: "收据目录条目超过上限 \(scope.maxDirectoryEntries)，已截断剩余条目"
                )
            )
        }

        for name in listing.names where name.hasSuffix(".plist") {
            let entryPath = listing.canonicalPath + "/" + name
            do {
                let dict = try scope.readPlistDictionary(
                    fromDirectoryFD: listing.dirFD,
                    relativePathComponents: [name],
                    displayPath: listing.canonicalPath
                )
                receipts.append(try buildReceiptSignal(from: dict, canonicalPath: entryPath))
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

    private func buildReceiptSignal(from dictionary: [String: Any], canonicalPath: String) throws -> PackageReceiptSignal {
        guard let packageID = dictionary["PackageIdentifier"] as? String, !packageID.isEmpty else {
            throw SpaceGuardError.invalidPath(path: canonicalPath, reason: "缺少 PackageIdentifier")
        }
        let prefix = scope.canonicalizePathIfInside((dictionary["InstallPrefixPath"] as? String) ?? "/")
        let rawPaths = (dictionary["OwnedPaths"] as? [String]) ?? (dictionary["Paths"] as? [String]) ?? []
        let owned = rawPaths.compactMap { entry -> String? in
            let full = entry.hasPrefix("/") ? entry : (prefix == "/" ? "/\(entry)" : "\(prefix)/\(entry)")
            return InstalledAppRecord.normalizeLexicalAbsolutePath(scope.canonicalizePathIfInside(full))
        }
        return PackageReceiptSignal(
            packageID: packageID,
            installPrefixPath: prefix,
            ownedPaths: owned,
            receiptPath: canonicalPath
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
