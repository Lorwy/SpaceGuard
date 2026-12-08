import Darwin
import Foundation
import Security
import SpaceGuardCore
import SpaceGuardStorage

// MARK: - 信号读取器协议（支持测试夹具与探针注入）

/// 信号 1 读取器协议：只读解析 `.app/Contents/Info.plist`。
public protocol BundleInfoReading: Sendable {
    /// 读取指定 `.app` 目录下的 `Contents/Info.plist` 元数据。
    func readBundleInfo(atAppURL appURL: URL) throws -> AppBundleInfoSignal
}

/// 信号 2 读取器协议：只读查询 `.app` 静态代码签名与 Entitlements。
public protocol CodeSignatureReading: Sendable {
    /// 只读查询指定 `.app` 的静态代码签名信息（绝不执行应用）。
    func readCodeSignature(atAppURL appURL: URL) -> AppCodeSignatureSignal
}

/// 信号 3 读取器协议：只读解析沙盒容器 `.com.apple.containermanagerd.metadata.plist`。
public protocol SandboxContainerReading: Sendable {
    /// 读取指定容器目录下的 `.com.apple.containermanagerd.metadata.plist`。
    func readContainerMetadata(atContainerURL containerURL: URL) throws -> SandboxContainerSignal
}

/// 信号 4 读取器协议：只读解析安装包收据 `.plist`。
public protocol PackageReceiptReading: Sendable {
    /// 读取单个收据 `.plist` 文件。
    func readReceipt(atURL receiptURL: URL) throws -> PackageReceiptSignal

    /// 读取指定收据目录下全部 `.plist` 收据文件（例如 `/var/db/receipts` 或测试夹具目录）。
    func readReceipts(fromDirectoryURL directoryURL: URL) throws -> [PackageReceiptSignal]
}

// MARK: - 只读底层 POSIX 安全读取工具（不跟随符号链接 + 有界读取）

/// 内部只读安全文件读取助手，统一执行 `lstat` 符号链接拦截、零身份拒绝与有界读取。
enum SafeReadonlyFileIO {
    /// 单份 plist 元数据允许读取的最大字节数（2 MiB）
    static let defaultMaxPlistBytes = 2 * 1024 * 1024

    /// 检查路径是否非空、为绝对路径、非符号链接且具备非零 `(volumeID, fileID)`。
    /// - Parameters:
    ///   - path: 待检路径。
    ///   - expectedDirectory: 是否期望目标为目录；传 `nil` 表示同时允许目录或普通文件。
    /// - Returns: 底层 `FileIdentity`。
    static func inspectNonSymlinkIdentity(atPath path: String, expectedDirectory: Bool? = nil) throws -> FileIdentity {
        guard let normalized = InstalledAppRecord.normalizeLexicalAbsolutePath(path) else {
            throw SpaceGuardError.invalidPath(path: path, reason: "路径必须为合法绝对路径")
        }

        var st = stat()
        if lstat(normalized, &st) != 0 {
            let code = errno
            if code == EACCES || code == EPERM {
                throw SpaceGuardError.permissionDenied(path: normalized, errnoCode: code)
            }
            throw SpaceGuardError.systemCallFailed(operation: "lstat", path: normalized, errnoCode: code)
        }

        let fileType = st.st_mode & S_IFMT
        if fileType == S_IFLNK {
            throw SpaceGuardError.invalidPath(path: normalized, reason: "拒绝跟随符号链接")
        }
        if let expectedDirectory {
            if expectedDirectory && fileType != S_IFDIR {
                throw SpaceGuardError.invalidPath(path: normalized, reason: "期望目录但目标不是目录")
            }
            if !expectedDirectory && fileType != S_IFREG {
                throw SpaceGuardError.invalidPath(path: normalized, reason: "期望普通文件但目标不是普通文件")
            }
        }

        let volumeID = UInt64(bitPattern: Int64(st.st_dev))
        let fileID = UInt64(st.st_ino)
        guard volumeID != 0, fileID != 0 else {
            throw SpaceGuardError.invalidPath(
                path: normalized,
                reason: "拒绝零身份文件系统对象：volumeID=\(volumeID), fileID=\(fileID)"
            )
        }

        return FileIdentity(volumeID: volumeID, fileID: fileID)
    }

    /// 校验从已知安全根路径到子路径的每一层均非符号链接，防止目录遍历或符号链接逃逸。
    static func ensureNoSymlinkComponents(fromBasePath basePath: String, relativeComponents: [String]) throws {
        var current = basePath
        _ = try inspectNonSymlinkIdentity(atPath: current, expectedDirectory: true)
        for (index, component) in relativeComponents.enumerated() {
            current = (current as NSString).appendingPathComponent(component)
            let isLast = index == relativeComponents.count - 1
            _ = try inspectNonSymlinkIdentity(atPath: current, expectedDirectory: isLast ? nil : true)
        }
    }

    /// 使用 `O_RDONLY | O_NOFOLLOW` 有界读取普通文件字节，并验证 `fstat` 身份一致。
    static func readBoundedRegularFile(atPath path: String, maxBytes: Int = defaultMaxPlistBytes) throws -> Data {
        let lstatIdentity = try inspectNonSymlinkIdentity(atPath: path, expectedDirectory: false)
        let fd = open(path, O_RDONLY | O_NOFOLLOW)
        if fd < 0 {
            let code = errno
            if code == ELOOP {
                throw SpaceGuardError.invalidPath(path: path, reason: "open(O_NOFOLLOW) 检测到符号链接")
            }
            if code == EACCES || code == EPERM {
                throw SpaceGuardError.permissionDenied(path: path, errnoCode: code)
            }
            throw SpaceGuardError.systemCallFailed(operation: "open", path: path, errnoCode: code)
        }
        defer { close(fd) }

        var fst = stat()
        if fstat(fd, &fst) != 0 {
            throw SpaceGuardError.systemCallFailed(operation: "fstat", path: path, errnoCode: errno)
        }
        guard (fst.st_mode & S_IFMT) == S_IFREG else {
            throw SpaceGuardError.invalidPath(path: path, reason: "打开的文件不是普通文件")
        }
        let openVolumeID = UInt64(bitPattern: Int64(fst.st_dev))
        let openFileID = UInt64(fst.st_ino)
        guard openVolumeID == lstatIdentity.volumeID, openFileID == lstatIdentity.fileID else {
            throw SpaceGuardError.toctouMismatch(path: path, reason: "只读打开期间文件 inode 发生变化")
        }
        if fst.st_size > Int64(maxBytes) {
            throw SpaceGuardError.invalidPath(path: path, reason: "文件大小超过只读有界上限 \(maxBytes) 字节")
        }

        var result = Data()
        let chunkSize = 16_384
        var buffer = [UInt8](repeating: 0, count: chunkSize)

        while true {
            let bytesRead = buffer.withUnsafeMutableBytes { rawBuffer -> Int in
                guard let baseAddress = rawBuffer.baseAddress else { return -1 }
                return read(fd, baseAddress, chunkSize)
            }
            if bytesRead < 0 {
                let code = errno
                if code == EINTR {
                    continue
                }
                throw SpaceGuardError.systemCallFailed(operation: "read", path: path, errnoCode: code)
            }
            if bytesRead == 0 {
                break
            }
            if result.count + bytesRead > maxBytes {
                throw SpaceGuardError.invalidPath(path: path, reason: "读取字节数超过有界上限 \(maxBytes) 字节")
            }
            result.append(buffer, count: bytesRead)
        }

        return result
    }

    /// 有界读取并反序列化为属性列表字典。
    static func readPropertyListDictionary(atPath path: String, maxBytes: Int = defaultMaxPlistBytes) throws -> [String: Any] {
        let data = try readBoundedRegularFile(atPath: path, maxBytes: maxBytes)
        let plistObject: Any
        do {
            plistObject = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        } catch {
            throw SpaceGuardError.invalidPath(path: path, reason: "PropertyList 解析失败：\(error.localizedDescription)")
        }
        guard let dictionary = plistObject as? [String: Any] else {
            throw SpaceGuardError.invalidPath(path: path, reason: "PropertyList 根节点不是字典")
        }
        return dictionary
    }
}

// MARK: - 1. Info.plist 只读读取器

/// 本地 `.app/Contents/Info.plist` 只读解析器（不跟随符号链接、有界读取）。
public struct LocalBundleInfoReader: BundleInfoReading {
    /// 允许读取的最大字节数
    public let maxBytes: Int

    /// 创建本地 `Info.plist` 读取器。
    public init(maxBytes: Int = 2 * 1024 * 1024) {
        self.maxBytes = maxBytes
    }

    /// 读取并解析 `.app/Contents/Info.plist`。
    public func readBundleInfo(atAppURL appURL: URL) throws -> AppBundleInfoSignal {
        try SafeReadonlyFileIO.ensureNoSymlinkComponents(
            fromBasePath: appURL.path,
            relativeComponents: ["Contents", "Info.plist"]
        )
        let infoPlistPath = appURL
            .appendingPathComponent("Contents", isDirectory: true)
            .appendingPathComponent("Info.plist", isDirectory: false)
            .path

        let dict = try SafeReadonlyFileIO.readPropertyListDictionary(atPath: infoPlistPath, maxBytes: maxBytes)
        guard let bundleID = dict["CFBundleIdentifier"] as? String, !bundleID.isEmpty else {
            throw SpaceGuardError.invalidPath(path: infoPlistPath, reason: "Info.plist 缺少有效的 CFBundleIdentifier")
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

// MARK: - 2. Security 代码签名只读读取器

/// 基于 Security 框架静态 API 的只读代码签名读取器（绝不执行应用）。
public struct LocalCodeSignatureReader: CodeSignatureReading {
    /// 创建本地静态代码签名读取器。
    public init() {}

    /// 只读查询 `.app` 静态代码签名、`Team ID` 与 `com.apple.security.application-groups`。
    public func readCodeSignature(atAppURL appURL: URL) -> AppCodeSignatureSignal {
        // 先检查符号链接；若为符号链接则保守返回 unknown
        guard (try? SafeReadonlyFileIO.inspectNonSymlinkIdentity(atPath: appURL.path, expectedDirectory: true)) != nil else {
            return AppCodeSignatureSignal(signatureState: .unknown)
        }

        var staticCode: SecStaticCode?
        let createStatus = SecStaticCodeCreateWithPath(appURL as CFURL, SecCSFlags(), &staticCode)
        guard createStatus == errSecSuccess, let code = staticCode else {
            if createStatus == errSecCSUnsigned {
                return AppCodeSignatureSignal(signatureState: .unsigned)
            }
            return AppCodeSignatureSignal(signatureState: .unknown)
        }

        let validityStatus = SecStaticCodeCheckValidity(code, SecCSFlags(), nil)
        let signatureState: AppSignatureState
        switch validityStatus {
        case errSecSuccess:
            signatureState = .signed
        case errSecCSUnsigned:
            return AppCodeSignatureSignal(signatureState: .unsigned)
        case errSecCSSignatureFailed, errSecCSSignatureInvalid, errSecCSSignatureNotVerifiable, errSecCSBadResource:
            signatureState = .invalid
        default:
            signatureState = .invalid
        }

        var infoRef: CFDictionary?
        let infoFlags = SecCSFlags(rawValue: kSecCSSigningInformation)
        let infoStatus = SecCodeCopySigningInformation(code, infoFlags, &infoRef)
        guard infoStatus == errSecSuccess, let info = infoRef as? [String: Any] else {
            return AppCodeSignatureSignal(signatureState: signatureState)
        }

        let teamID = info[kSecCodeInfoTeamIdentifier as String] as? String
        let signingIdentifier = info[kSecCodeInfoIdentifier as String] as? String
        let entitlements = info[kSecCodeInfoEntitlementsDict as String] as? [String: Any]
        let appGroups = entitlements?["com.apple.security.application-groups"] as? [String] ?? []

        return AppCodeSignatureSignal(
            teamID: teamID,
            signatureState: signatureState,
            applicationGroups: appGroups,
            signingIdentifier: signingIdentifier
        )
    }
}

// MARK: - 3. 沙盒容器元数据只读读取器

/// 本地沙盒容器 `.com.apple.containermanagerd.metadata.plist` 只读解析器。
public struct LocalSandboxContainerReader: SandboxContainerReading {
    /// 允许读取的最大字节数
    public let maxBytes: Int

    /// 创建本地沙盒容器元数据读取器。
    public init(maxBytes: Int = 2 * 1024 * 1024) {
        self.maxBytes = maxBytes
    }

    /// 读取容器目录下的 `.com.apple.containermanagerd.metadata.plist`。
    public func readContainerMetadata(atContainerURL containerURL: URL) throws -> SandboxContainerSignal {
        let normalizedContainerPath = InstalledAppRecord.normalizeLexicalAbsolutePath(containerURL.path) ?? containerURL.path
        try SafeReadonlyFileIO.ensureNoSymlinkComponents(
            fromBasePath: normalizedContainerPath,
            relativeComponents: [".com.apple.containermanagerd.metadata.plist"]
        )
        let metadataPath = URL(fileURLWithPath: normalizedContainerPath, isDirectory: true)
            .appendingPathComponent(".com.apple.containermanagerd.metadata.plist", isDirectory: false)
            .path

        let dict = try SafeReadonlyFileIO.readPropertyListDictionary(atPath: metadataPath, maxBytes: maxBytes)
        guard let metadataID = dict["MCMMetadataIdentifier"] as? String, !metadataID.isEmpty else {
            throw SpaceGuardError.invalidPath(path: metadataPath, reason: "容器元数据缺少有效的 MCMMetadataIdentifier")
        }

        let isGroup = normalizedContainerPath.contains("/Group Containers/") || metadataID.hasPrefix("group.")
        return SandboxContainerSignal(
            metadataIdentifier: metadataID,
            containerPath: normalizedContainerPath,
            isGroupContainer: isGroup
        )
    }
}

// MARK: - 4. 安装包收据只读读取器

/// 本地安装包收据（如 `/var/db/receipts/*.plist` 或测试夹具目录）只读解析器。
public struct LocalPackageReceiptReader: PackageReceiptReading {
    /// 允许读取的最大字节数
    public let maxBytes: Int

    /// 创建本地安装包收据读取器。
    public init(maxBytes: Int = 2 * 1024 * 1024) {
        self.maxBytes = maxBytes
    }

    /// 读取单个收据 `.plist` 文件，提取包 ID、安装前缀与归属路径。
    public func readReceipt(atURL receiptURL: URL) throws -> PackageReceiptSignal {
        let normalizedReceiptPath = InstalledAppRecord.normalizeLexicalAbsolutePath(receiptURL.path) ?? receiptURL.path
        let dict = try SafeReadonlyFileIO.readPropertyListDictionary(atPath: normalizedReceiptPath, maxBytes: maxBytes)

        let packageID = (dict["PackageIdentifier"] as? String)
            ?? (dict["Identifier"] as? String)
            ?? ""
        guard !packageID.isEmpty else {
            throw SpaceGuardError.invalidPath(path: normalizedReceiptPath, reason: "收据缺少 PackageIdentifier")
        }

        let rawPrefix = (dict["InstallPrefixPath"] as? String) ?? "/"
        let normalizedPrefix = InstalledAppRecord.normalizeLexicalAbsolutePath(
            rawPrefix.hasPrefix("/") ? rawPrefix : "/" + rawPrefix
        ) ?? "/"

        let rawPaths = (dict["Paths"] as? [String])
            ?? (dict["OwnedPaths"] as? [String])
            ?? (dict["Files"] as? [String])
            ?? []

        var resolvedPaths: [String] = []
        resolvedPaths.reserveCapacity(rawPaths.count)
        for rawEntry in rawPaths {
            let candidate: String
            if rawEntry.hasPrefix("/") {
                candidate = rawEntry
            } else if normalizedPrefix == "/" {
                candidate = "/" + rawEntry
            } else {
                candidate = normalizedPrefix + "/" + rawEntry
            }
            if let normalized = InstalledAppRecord.normalizeLexicalAbsolutePath(candidate) {
                resolvedPaths.append(normalized)
            }
        }

        return PackageReceiptSignal(
            packageID: packageID,
            installPrefixPath: normalizedPrefix,
            ownedPaths: resolvedPaths,
            receiptPath: normalizedReceiptPath
        )
    }

    /// 只读遍历显式传入目录中的 `.plist` 收据文件（不跟随符号链接）。
    public func readReceipts(fromDirectoryURL directoryURL: URL) throws -> [PackageReceiptSignal] {
        let normalizedDir = InstalledAppRecord.normalizeLexicalAbsolutePath(directoryURL.path) ?? directoryURL.path
        _ = try SafeReadonlyFileIO.inspectNonSymlinkIdentity(atPath: normalizedDir, expectedDirectory: true)

        let entries: [String]
        do {
            entries = try FileManager.default.contentsOfDirectory(atPath: normalizedDir).sorted()
        } catch {
            throw SpaceGuardError.systemCallFailed(operation: "contentsOfDirectory", path: normalizedDir, errnoCode: errno)
        }

        var signals: [PackageReceiptSignal] = []
        for name in entries where name.hasSuffix(".plist") {
            let fileURL = URL(fileURLWithPath: normalizedDir, isDirectory: true)
                .appendingPathComponent(name, isDirectory: false)
            if let signal = try? readReceipt(atURL: fileURL) {
                signals.append(signal)
            }
        }
        return signals
    }
}

// MARK: - 显式目录应用副本采集器

/// 仅针对显式传入 `.app` URL 集合的多信号应用身份采集器（绝不扫描 `/Applications` 或用户目录）。
public struct AppIdentitySignalCollector: Sendable {
    private let bundleInfoReader: any BundleInfoReading
    private let codeSignatureReader: any CodeSignatureReading
    private let containerReader: any SandboxContainerReading
    private let receiptReader: any PackageReceiptReading

    /// 创建多信号应用身份采集器，支持注入自定义测试探针。
    public init(
        bundleInfoReader: any BundleInfoReading = LocalBundleInfoReader(),
        codeSignatureReader: any CodeSignatureReading = LocalCodeSignatureReader(),
        containerReader: any SandboxContainerReading = LocalSandboxContainerReader(),
        receiptReader: any PackageReceiptReading = LocalPackageReceiptReader()
    ) {
        self.bundleInfoReader = bundleInfoReader
        self.codeSignatureReader = codeSignatureReader
        self.containerReader = containerReader
        self.receiptReader = receiptReader
    }

    /// 读取单个显式传入 `.app` 的完整身份记录，并关联匹配的容器与收据信号。
    public func collectAppRecord(
        atAppURL appURL: URL,
        candidateContainerURLs: [URL] = [],
        receipts: [PackageReceiptSignal] = [],
        observedAt: Date = Date()
    ) throws -> InstalledAppRecord {
        let fileIdentity = try SafeReadonlyFileIO.inspectNonSymlinkIdentity(atPath: appURL.path, expectedDirectory: true)
        let bundleInfo = try bundleInfoReader.readBundleInfo(atAppURL: appURL)
        let codeSignature = codeSignatureReader.readCodeSignature(atAppURL: appURL)

        var matchedContainers: [SandboxContainerSignal] = []
        for containerURL in candidateContainerURLs {
            guard let container = try? containerReader.readContainerMetadata(atContainerURL: containerURL) else {
                continue
            }
            if container.metadataIdentifier == bundleInfo.bundleID
                || codeSignature.applicationGroups.contains(container.metadataIdentifier) {
                matchedContainers.append(container)
            }
        }

        let normalizedAppPath = InstalledAppRecord.normalizeLexicalAbsolutePath(appURL.path) ?? appURL.path
        let matchedReceipts = receipts.filter { receipt in
            receipt.packageID == bundleInfo.bundleID
                || receipt.ownedPaths.contains(where: { $0 == normalizedAppPath || $0.hasPrefix(normalizedAppPath + "/") })
        }

        return try InstalledAppRecord(
            installation: fileIdentity,
            bundlePath: normalizedAppPath,
            bundleInfo: bundleInfo,
            codeSignature: codeSignature,
            containers: matchedContainers,
            packageReceipts: matchedReceipts,
            observedAt: observedAt
        )
    }

    /// 从显式传入的收据目录加载收据列表（只读）。
    public func loadReceipts(fromDirectoryURL directoryURL: URL) throws -> [PackageReceiptSignal] {
        try receiptReader.readReceipts(fromDirectoryURL: directoryURL)
    }
}
