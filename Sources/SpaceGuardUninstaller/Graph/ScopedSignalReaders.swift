import Darwin
import Foundation
import Security
import SpaceGuardCore
import SpaceGuardStorage

// MARK: - 受可信扫描根锚定的只读文件系统工具

/// 已验证的只读信号扫描根：锚定规范目录路径与 `(volumeID, fileID)`，
/// 所有子路径均通过逐级 `openat(..., O_NOFOLLOW)` 与同卷校验访问，拒绝符号链接逃逸与根目录 `"/"`。
public struct VerifiedSignalRoot: Sendable, Equatable {
    /// 经 `realpath` 解析后的规范根目录路径（例如 `/private/var/folders/...`）
    public let canonicalPath: String
    /// 调用方传入的原始声明路径（已去除尾部多余斜杠）
    public let declaredPath: String
    /// 根目录自身的底层文件身份 `(volumeID, fileID)`
    public let identity: FileIdentity

    /// 使用给定根目录 URL 构建受锚定的只读扫描根。
    /// - Parameter rootURL: 必须为已存在的非 `"/"` 本地目录（遵循其根自身的系统挂载/符号链接规范化，如 `/var/folders` → `/private/var/folders`）。
    public init(rootURL: URL) throws {
        let rawPath = rootURL.path
        guard rawPath.hasPrefix("/"), !rawPath.utf8.contains(0) else {
            throw SpaceGuardError.invalidPath(path: rawPath, reason: "VerifiedSignalRoot requires a valid absolute path")
        }
        let normalizedDeclared = Self.trimTrailingSlash(rawPath)
        guard normalizedDeclared != "/" else {
            throw SpaceGuardError.invalidPath(path: rawPath, reason: "VerifiedSignalRoot rejects root '/'")
        }

        guard let resolvedPtr = Darwin.realpath(normalizedDeclared, nil) else {
            let code = errno
            throw Self.mapErrno(code, operation: "realpath", path: normalizedDeclared)
        }
        defer { free(resolvedPtr) }

        let resolvedPath = Self.trimTrailingSlash(String(cString: resolvedPtr))
        guard resolvedPath != "/" else {
            throw SpaceGuardError.invalidPath(path: resolvedPath, reason: "VerifiedSignalRoot rejects resolved root '/'")
        }

        let fd = Darwin.open(resolvedPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        if fd < 0 {
            throw Self.mapErrno(errno, operation: "open", path: resolvedPath)
        }
        defer { _ = Darwin.close(fd) }

        let rootIdentity = try Self.readStatIdentity(fd: fd, path: resolvedPath, expectDirectory: true)
        self.canonicalPath = resolvedPath
        self.declaredPath = normalizedDeclared
        self.identity = rootIdentity
    }

    /// 词法解析目标路径相对当前扫描根的组件列表，严禁对子路径调用 `realpath`（避免绕过中间符号链接检测）。
    public func resolveRelativeComponents(for targetURL: URL) throws -> (canonicalTargetPath: String, components: [String]) {
        let rawPath = targetURL.path
        guard rawPath.hasPrefix("/"), !rawPath.utf8.contains(0) else {
            throw SpaceGuardError.invalidPath(path: rawPath, reason: "Target path must be a valid absolute path")
        }
        let trimmed = Self.trimTrailingSlash(rawPath)
        let rawParts = trimmed.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        if rawParts.contains(".") || rawParts.contains("..") {
            throw SpaceGuardError.invalidPath(path: rawPath, reason: "Target path must not contain '.' or '..' segments")
        }

        let relativeSuffix: String?
        if trimmed == canonicalPath {
            relativeSuffix = ""
        } else if trimmed.hasPrefix(canonicalPath + "/") {
            relativeSuffix = String(trimmed.dropFirst(canonicalPath.count + 1))
        } else if trimmed == declaredPath {
            relativeSuffix = ""
        } else if trimmed.hasPrefix(declaredPath + "/") {
            relativeSuffix = String(trimmed.dropFirst(declaredPath.count + 1))
        } else {
            relativeSuffix = nil
        }

        guard let suffix = relativeSuffix else {
            throw SpaceGuardError.invalidPath(path: rawPath, reason: "Target path is outside VerifiedSignalRoot")
        }

        let components = suffix.isEmpty ? [] : suffix.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        let canonicalTarget = components.isEmpty ? canonicalPath : canonicalPath + "/" + components.joined(separator: "/")
        return (canonicalTarget, components)
    }

    /// 将任意落在 `declaredPath` 前缀下的绝对路径映射为 `canonicalPath` 前缀（用于收据路径与文件节点路径对齐）。
    public func canonicalizePathIfInside(_ rawPath: String) -> String {
        guard let normalized = InstalledAppRecord.normalizeLexicalAbsolutePath(rawPath) else {
            return rawPath
        }
        if normalized == declaredPath {
            return canonicalPath
        }
        if normalized.hasPrefix(declaredPath + "/") {
            return canonicalPath + String(normalized.dropFirst(declaredPath.count))
        }
        return normalized
    }

    /// 通过逐级 `openat(..., O_NOFOLLOW)` 与同卷校验检查目录身份，并返回其真实 `(volumeID, fileID)`。
    public func inspectDirectoryIdentity(at directoryURL: URL) throws -> FileIdentity {
        let opened = try openAnchoredDescriptor(for: directoryURL, expectDirectory: true)
        _ = Darwin.close(opened.fd)
        return opened.identity
    }

    // MARK: - 内部锚定文件描述符与有界读取原语

    /// 逐级 `openat(..., O_NOFOLLOW)` 打开受根锚定的文件或目录描述符；调用方负责关闭返回的 `fd`。
    internal func openAnchoredDescriptor(
        for targetURL: URL,
        expectDirectory: Bool
    ) throws -> (fd: Int32, identity: FileIdentity, canonicalPath: String) {
        let resolved = try resolveRelativeComponents(for: targetURL)
        var currentFD = Darwin.open(canonicalPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        if currentFD < 0 {
            throw Self.mapErrno(errno, operation: "open", path: canonicalPath)
        }

        do {
            let rootStat = try Self.readStatIdentity(fd: currentFD, path: canonicalPath, expectDirectory: true)
            guard rootStat == identity else {
                throw SpaceGuardError.invalidPath(
                    path: canonicalPath,
                    reason: "VerifiedSignalRoot identity drifted since initialization"
                )
            }

            if resolved.components.isEmpty {
                guard expectDirectory else {
                    throw SpaceGuardError.invalidPath(path: canonicalPath, reason: "Expected regular file but target is root directory")
                }
                return (currentFD, rootStat, resolved.canonicalTargetPath)
            }

            var currentPath = canonicalPath
            for (index, component) in resolved.components.enumerated() {
                let isLast = (index == resolved.components.count - 1)
                let componentExpectsDir = isLast ? expectDirectory : true
                let flags: Int32 = componentExpectsDir ? (O_RDONLY | O_DIRECTORY | O_NOFOLLOW) : (O_RDONLY | O_NOFOLLOW)

                currentPath += "/" + component
                let nextFD = Darwin.openat(currentFD, component, flags)
                if nextFD < 0 {
                    throw Self.mapErrno(errno, operation: "openat", path: currentPath)
                }

                _ = Darwin.close(currentFD)
                currentFD = nextFD

                let componentIdentity = try Self.readStatIdentity(
                    fd: currentFD,
                    path: currentPath,
                    expectDirectory: componentExpectsDir
                )
                guard componentIdentity.volumeID == identity.volumeID else {
                    throw SpaceGuardError.invalidPath(
                        path: currentPath,
                        reason: "Cross-volume traversal is forbidden inside VerifiedSignalRoot"
                    )
                }
                if isLast {
                    return (currentFD, componentIdentity, resolved.canonicalTargetPath)
                }
            }

            throw SpaceGuardError.invalidPath(path: resolved.canonicalTargetPath, reason: "Unexpected empty traversal state")
        } catch {
            _ = Darwin.close(currentFD)
            throw error
        }
    }

    /// 基于锚定 `fd` 执行有界读取，避免 `lstat` → `open` 之间的 TOCTOU 竞争与超大文件内存放大。
    internal func readBoundedData(
        at fileURL: URL,
        maxBytes: Int = 2 * 1024 * 1024
    ) throws -> (data: Data, identity: FileIdentity, canonicalPath: String) {
        let opened = try openAnchoredDescriptor(for: fileURL, expectDirectory: false)
        defer { _ = Darwin.close(opened.fd) }

        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        while true {
            let bytesRead = buffer.withUnsafeMutableBytes { rawBuffer -> ssize_t in
                guard let baseAddress = rawBuffer.baseAddress else { return 0 }
                return Darwin.read(opened.fd, baseAddress, rawBuffer.count)
            }
            if bytesRead == 0 {
                break
            }
            if bytesRead < 0 {
                if errno == EINTR { continue }
                throw Self.mapErrno(errno, operation: "read", path: opened.canonicalPath)
            }
            if data.count + bytesRead > maxBytes {
                throw SpaceGuardError.invalidPath(
                    path: opened.canonicalPath,
                    reason: "File exceeds bounded read limit of \(maxBytes) bytes"
                )
            }
            data.append(buffer, count: bytesRead)
        }
        return (data, opened.identity, opened.canonicalPath)
    }

    /// 读取并解析有界 plist 字典。
    internal func readPlistDictionary(
        at fileURL: URL,
        maxBytes: Int = 2 * 1024 * 1024
    ) throws -> (dictionary: [String: Any], identity: FileIdentity, canonicalPath: String) {
        let result = try readBoundedData(at: fileURL, maxBytes: maxBytes)
        let plistObject: Any
        do {
            plistObject = try PropertyListSerialization.propertyList(from: result.data, options: [], format: nil)
        } catch {
            throw SpaceGuardError.invalidPath(
                path: result.canonicalPath,
                reason: "Invalid property list: \(error.localizedDescription)"
            )
        }
        guard let dictionary = plistObject as? [String: Any] else {
            throw SpaceGuardError.invalidPath(
                path: result.canonicalPath,
                reason: "Property list root must be a dictionary"
            )
        }
        return (dictionary, result.identity, result.canonicalPath)
    }

    /// 通过锚定目录 `fd` 与 `fdopendir` 安全列举直接子项名称（跳过 `.` 与 `..`），排序返回。
    internal func listDirectoryEntryNames(at directoryURL: URL) throws -> (names: [String], canonicalPath: String) {
        let opened = try openAnchoredDescriptor(for: directoryURL, expectDirectory: true)
        guard let dirPointer = Darwin.fdopendir(opened.fd) else {
            let code = errno
            _ = Darwin.close(opened.fd)
            throw Self.mapErrno(code, operation: "fdopendir", path: opened.canonicalPath)
        }
        // `fdopendir` 成功后由 `closedir` 负责关闭底层文件描述符，禁止再调用 `close(opened.fd)`。
        defer { _ = Darwin.closedir(dirPointer) }

        var names: [String] = []
        while true {
            errno = 0
            guard let entryPtr = Darwin.readdir(dirPointer) else {
                let code = errno
                if code != 0 {
                    throw Self.mapErrno(code, operation: "readdir", path: opened.canonicalPath)
                }
                break
            }
            let entryName = withUnsafePointer(to: &entryPtr.pointee.d_name) { ptr -> String in
                ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { cStr in
                    String(cString: cStr)
                }
            }
            if entryName != "." && entryName != ".." {
                names.append(entryName)
            }
        }
        names.sort()
        return (names, opened.canonicalPath)
    }

    private static func readStatIdentity(fd: Int32, path: String, expectDirectory: Bool) throws -> FileIdentity {
        var statBuf = stat()
        if Darwin.fstat(fd, &statBuf) != 0 {
            throw mapErrno(errno, operation: "fstat", path: path)
        }
        let fileType = statBuf.st_mode & S_IFMT
        if fileType == S_IFLNK {
            throw SpaceGuardError.invalidPath(path: path, reason: "Symlink is forbidden inside VerifiedSignalRoot")
        }
        if expectDirectory && fileType != S_IFDIR {
            throw SpaceGuardError.invalidPath(path: path, reason: "Expected directory inside VerifiedSignalRoot")
        }
        if !expectDirectory && fileType != S_IFREG {
            throw SpaceGuardError.invalidPath(path: path, reason: "Expected regular file inside VerifiedSignalRoot")
        }
        let volumeID = UInt64(UInt32(bitPattern: statBuf.st_dev))
        let fileID = UInt64(statBuf.st_ino)
        guard volumeID != 0, fileID != 0 else {
            throw SpaceGuardError.invalidPath(
                path: path,
                reason: "Zero FileIdentity rejected: volumeID=\(volumeID), fileID=\(fileID)"
            )
        }
        return FileIdentity(volumeID: volumeID, fileID: fileID)
    }

    private static func trimTrailingSlash(_ path: String) -> String {
        var result = path
        while result.count > 1 && result.hasSuffix("/") {
            result.removeLast()
        }
        return result
    }

    private static func mapErrno(_ code: Int32, operation: String, path: String) -> SpaceGuardError {
        if code == EACCES || code == EPERM {
            return .permissionDenied(path: path, errnoCode: code)
        }
        if code == ELOOP {
            return .invalidPath(path: path, reason: "Symlink rejected by O_NOFOLLOW (\(operation))")
        }
        return .systemCallFailed(operation: operation, path: path, errnoCode: code)
    }
}

// MARK: - 受可信根约束的四类只读信号读取器实现

/// 信号 1 受控读取器：仅在 `VerifiedSignalRoot` 内通过锚定描述符只读解析 `.app/Contents/Info.plist`。
public struct ScopedBundleInfoReader: BundleInfoReading {
    /// 已验证扫描根
    public let root: VerifiedSignalRoot

    /// 使用已验证扫描根创建 `Info.plist` 只读读取器。
    public init(root: VerifiedSignalRoot) {
        self.root = root
    }

    /// 读取并解析 `.app/Contents/Info.plist`。
    public func readBundleInfo(atAppURL appURL: URL) throws -> AppBundleInfoSignal {
        _ = try root.inspectDirectoryIdentity(at: appURL)
        let infoPlistURL = appURL
            .appendingPathComponent("Contents", isDirectory: true)
            .appendingPathComponent("Info.plist", isDirectory: false)
        let parsed = try root.readPlistDictionary(at: infoPlistURL)
        let dict = parsed.dictionary

        guard let bundleID = dict["CFBundleIdentifier"] as? String, !bundleID.isEmpty else {
            throw SpaceGuardError.invalidPath(
                path: parsed.canonicalPath,
                reason: "Info.plist missing non-empty CFBundleIdentifier"
            )
        }

        let privilegedRaw = dict["SMPrivilegedExecutables"] as? [String: Any] ?? [:]
        var privilegedExecutables: [String: String] = [:]
        for (key, value) in privilegedRaw {
            if let requirement = value as? String {
                privilegedExecutables[key] = requirement
            }
        }

        return AppBundleInfoSignal(
            bundleID: bundleID,
            displayName: dict["CFBundleDisplayName"] as? String,
            bundleName: dict["CFBundleName"] as? String,
            shortVersion: dict["CFBundleShortVersionString"] as? String,
            bundleVersion: dict["CFBundleVersion"] as? String,
            executableName: dict["CFBundleExecutable"] as? String,
            privilegedExecutables: privilegedExecutables
        )
    }
}

/// 信号 2 受控读取器：先经 `VerifiedSignalRoot` 校验 `.app` 目录非符号链接且在根内，再只读查询静态代码签名。
public struct ScopedCodeSignatureReader: CodeSignatureReading {
    /// 已验证扫描根
    public let root: VerifiedSignalRoot

    /// 使用已验证扫描根创建静态代码签名只读读取器。
    public init(root: VerifiedSignalRoot) {
        self.root = root
    }

    /// 只读查询 `.app` 静态代码签名；路径未通过 `VerifiedSignalRoot` 校验时直接返回 `.unknown`，绝不将未验证路径传入 `Security`。
    public func readCodeSignature(atAppURL appURL: URL) -> AppCodeSignatureSignal {
        let canonicalAppPath: String
        do {
            _ = try root.inspectDirectoryIdentity(at: appURL)
            canonicalAppPath = try root.resolveRelativeComponents(for: appURL).canonicalTargetPath
        } catch {
            return AppCodeSignatureSignal(signatureState: .unknown)
        }

        let canonicalURL = URL(fileURLWithPath: canonicalAppPath, isDirectory: true)
        var staticCode: SecStaticCode?
        let createStatus = SecStaticCodeCreateWithPath(canonicalURL as CFURL, SecCSFlags(), &staticCode)
        guard createStatus == errSecSuccess, let code = staticCode else {
            if Self.isUnsignedSecurityStatus(createStatus) {
                return AppCodeSignatureSignal(signatureState: .unsigned)
            }
            return AppCodeSignatureSignal(signatureState: .unknown)
        }

        var infoCFDict: CFDictionary?
        let copyFlags = SecCSFlags(rawValue: kSecCSSigningInformation)
        let copyStatus = SecCodeCopySigningInformation(code, copyFlags, &infoCFDict)
        guard copyStatus == errSecSuccess, let info = infoCFDict as? [String: Any] else {
            if Self.isUnsignedSecurityStatus(copyStatus) {
                return AppCodeSignatureSignal(signatureState: .unsigned)
            }
            return AppCodeSignatureSignal(signatureState: .unknown)
        }

        let teamID = info[kSecCodeInfoTeamIdentifier as String] as? String
        let signingIdentifier = info[kSecCodeInfoIdentifier as String] as? String
        let entitlements = info[kSecCodeInfoEntitlementsDict as String] as? [String: Any]
        let appGroups = entitlements?["com.apple.security.application-groups"] as? [String] ?? []

        // 对包含空白或无签名信息的静态对象判定为 `.unsigned`
        if teamID == nil && signingIdentifier == nil && entitlements == nil {
            return AppCodeSignatureSignal(signatureState: .unsigned)
        }

        let validityStatus = SecStaticCodeCheckValidity(code, SecCSFlags(), nil)
        let signatureState: AppSignatureState
        if validityStatus == errSecSuccess {
            signatureState = .signed
        } else if Self.isUnsignedSecurityStatus(validityStatus) {
            signatureState = .unsigned
        } else {
            signatureState = .invalid
        }

        return AppCodeSignatureSignal(
            teamID: teamID,
            signatureState: signatureState,
            applicationGroups: appGroups,
            signingIdentifier: signingIdentifier
        )
    }

    private static func isUnsignedSecurityStatus(_ status: OSStatus) -> Bool {
        status == errSecCSUnsigned || status == errSecCSBadBundleFormat || status == errSecCSNoSuchCode
    }
}

/// 信号 3 受控读取器：仅在 `VerifiedSignalRoot` 内只读解析沙盒容器 `.com.apple.containermanagerd.metadata.plist`。
public struct ScopedSandboxContainerReader: SandboxContainerReading {
    /// 已验证扫描根
    public let root: VerifiedSignalRoot

    /// 使用已验证扫描根创建容器元数据只读读取器。
    public init(root: VerifiedSignalRoot) {
        self.root = root
    }

    /// 读取并解析指定容器目录下的 `.com.apple.containermanagerd.metadata.plist`。
    public func readContainerMetadata(atContainerURL containerURL: URL) throws -> SandboxContainerSignal {
        _ = try root.inspectDirectoryIdentity(at: containerURL)
        let canonicalContainerPath = try root.resolveRelativeComponents(for: containerURL).canonicalTargetPath
        let metadataURL = containerURL.appendingPathComponent(".com.apple.containermanagerd.metadata.plist", isDirectory: false)
        let parsed = try root.readPlistDictionary(at: metadataURL)
        let dict = parsed.dictionary

        guard let metadataID = dict["MCMMetadataIdentifier"] as? String, !metadataID.isEmpty else {
            throw SpaceGuardError.invalidPath(
                path: parsed.canonicalPath,
                reason: "Container metadata missing non-empty MCMMetadataIdentifier"
            )
        }

        let contentClass = (dict["MCMMetadataContentClass"] as? NSNumber)?.intValue
        let explicitGroupFlag = dict["MCMMetadataIsGroupContainer"] as? Bool ?? false
        let parentDirName = URL(fileURLWithPath: canonicalContainerPath).deletingLastPathComponent().lastPathComponent
        let isGroupContainer = explicitGroupFlag || contentClass == 7 || parentDirName == "Group Containers"

        return SandboxContainerSignal(
            metadataIdentifier: metadataID,
            containerPath: canonicalContainerPath,
            isGroupContainer: isGroupContainer
        )
    }
}

/// 信号 4 受控读取器：仅在 `VerifiedSignalRoot` 内只读解析安装包收据 `.plist`，保留部分读取失败记录。
public struct ScopedPackageReceiptReader: PackageReceiptReading {
    /// 已验证扫描根
    public let root: VerifiedSignalRoot

    /// 使用已验证扫描根创建安装包收据只读读取器。
    public init(root: VerifiedSignalRoot) {
        self.root = root
    }

    /// 读取单个收据 `.plist` 文件。
    public func readReceipt(atURL receiptURL: URL) throws -> PackageReceiptSignal {
        let parsed = try root.readPlistDictionary(at: receiptURL)
        let dict = parsed.dictionary

        let packageID = (dict["PackageIdentifier"] as? String) ?? (dict["Identifier"] as? String)
        guard let packageID, !packageID.isEmpty else {
            throw SpaceGuardError.invalidPath(
                path: parsed.canonicalPath,
                reason: "Package receipt missing non-empty PackageIdentifier or Identifier"
            )
        }

        let rawPrefix = (dict["InstallPrefixPath"] as? String) ?? "/"
        let canonicalPrefix = root.canonicalizePathIfInside(rawPrefix)
        let rawPaths = (dict["OwnedPaths"] as? [String])
            ?? (dict["PackageFilePaths"] as? [String])
            ?? (dict["Files"] as? [String])
            ?? []

        var resolvedOwnedPaths: [String] = []
        for entry in rawPaths where !entry.isEmpty && !entry.utf8.contains(0) {
            let combined: String
            if entry.hasPrefix("/") {
                combined = entry
            } else if canonicalPrefix == "/" {
                combined = "/" + entry
            } else {
                combined = canonicalPrefix + "/" + entry
            }
            let canonicalized = root.canonicalizePathIfInside(combined)
            if let normalized = InstalledAppRecord.normalizeLexicalAbsolutePath(canonicalized) {
                resolvedOwnedPaths.append(normalized)
            }
        }

        return PackageReceiptSignal(
            packageID: packageID,
            installPrefixPath: canonicalPrefix,
            ownedPaths: resolvedOwnedPaths,
            receiptPath: parsed.canonicalPath
        )
    }

    /// 枚举指定收据目录下的所有 `.plist` 文件，单条解析失败或符号链接逃逸均记录至 `readFailures` 而不中断批次。
    public func readReceipts(fromDirectoryURL directoryURL: URL) throws -> PackageReceiptBatchResult {
        let listing = try root.listDirectoryEntryNames(at: directoryURL)
        var receipts: [PackageReceiptSignal] = []
        var readFailures: [SignalReadFailure] = []

        for entryName in listing.names where entryName.hasSuffix(".plist") {
            let entryURL = URL(fileURLWithPath: listing.canonicalPath, isDirectory: true)
                .appendingPathComponent(entryName, isDirectory: false)
            do {
                let receipt = try readReceipt(atURL: entryURL)
                receipts.append(receipt)
            } catch {
                readFailures.append(
                    SignalReadFailure(
                        path: entryURL.path,
                        kind: .packageReceipt,
                        reason: error.localizedDescription
                    )
                )
            }
        }

        return PackageReceiptBatchResult(receipts: receipts, readFailures: readFailures)
    }
}
