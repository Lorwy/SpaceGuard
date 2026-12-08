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

/// 信号 4 读取结果：保留成功解析的收据与部分读取失败记录（绝不默默忽略失败）。
public struct PackageReceiptBatchResult: Sendable, Equatable {
    /// 成功解析的收据信号
    public let receipts: [PackageReceiptSignal]
    /// 解析过程中发生的部分读取失败记录
    public let readFailures: [SignalReadFailure]

    /// 创建收据批量读取结果。
    public init(receipts: [PackageReceiptSignal], readFailures: [SignalReadFailure]) {
        self.receipts = receipts
        self.readFailures = readFailures
    }
}

/// 单个应用副本多信号采集结果：保留已采集记录与部分信号读取失败/未验证根证据。
public struct AppRecordCollectionResult: Sendable, Equatable {
    /// 采集到的独立应用安装副本记录
    public let record: InstalledAppRecord
    /// 采集关联容器或收据期间发生的部分读取失败
    public let readFailures: [SignalReadFailure]
    /// 未能通过已验证根校验或发生跳过处理的路径列表
    public let unverifiedRoots: [String]

    /// 创建应用副本采集结果。
    public init(
        record: InstalledAppRecord,
        readFailures: [SignalReadFailure] = [],
        unverifiedRoots: [String] = []
    ) {
        self.record = record
        self.readFailures = readFailures
        self.unverifiedRoots = unverifiedRoots
    }
}

/// 信号 4 读取器协议：只读解析安装包收据 `.plist`。
public protocol PackageReceiptReading: Sendable {
    /// 读取单个收据 `.plist` 文件。
    func readReceipt(atURL receiptURL: URL) throws -> PackageReceiptSignal

    /// 读取指定收据目录下全部 `.plist` 收据文件，并显式返回所有部分读取失败记录。
    func readReceipts(fromDirectoryURL directoryURL: URL) throws -> PackageReceiptBatchResult
}

// MARK: - 只读底层 POSIX 安全读取工具（不跟随符号链接 + 有界读取）

/// 内部只读安全文件读取助手，统一执行 `lstat` 符号链接拦截、零身份拒绝与有界读取。
enum SafeReadonlyFileIO {
    /// 单份 plist 元数据允许读取的最大字节数（2 MiB）
    static let defaultMaxPlistBytes = 2 * 1024 * 1024

    /// 校验目标路径必须位于显式传入的已验证扫描根（`allowedRoots`）之内，防止越界读取未验证目录。
    static func ensurePathWithinAllowedRoots(_ path: String, allowedRoots: [String]) throws -> String {
        guard let normalizedPath = InstalledAppRecord.normalizeLexicalAbsolutePath(path) else {
            throw SpaceGuardError.invalidPath(path: path, reason: "路径必须为合法绝对路径")
        }
        guard !allowedRoots.isEmpty else {
            throw SpaceGuardError.invalidPath(
                path: normalizedPath,
                reason: "未提供已验证扫描根边界（allowedRootPaths 为空），拒绝读取本地路径"
            )
        }
        let normalizedRoots = allowedRoots.compactMap { InstalledAppRecord.normalizeLexicalAbsolutePath($0) }
        let isContained = normalizedRoots.contains { root in
            root == "/" || normalizedPath == root || normalizedPath.hasPrefix(root + "/")
        }
        guard isContained else {
            throw SpaceGuardError.invalidPath(
                path: normalizedPath,
                reason: "路径不在已验证扫描根范围内，拒绝越界读取"
            )
        }
        return normalizedPath
    }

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

/// 本地 `.app/Contents/Info.plist` 只读解析器（限定于已验证扫描根，不跟随符号链接、有界读取）。
public struct LocalBundleInfoReader: BundleInfoReading {
    /// 允许读取的最大字节数
    public let maxBytes: Int
    /// 已验证扫描根白名单；为空时拒绝本地读取
    public let allowedRootPaths: [String]

    /// 创建本地 `Info.plist` 读取器。
    public init(allowedRootPaths: [String] = [], maxBytes: Int = 2 * 1024 * 1024) {
        self.allowedRootPaths = allowedRootPaths
        self.maxBytes = maxBytes
    }

    /// 读取并解析 `.app/Contents/Info.plist`。
    public func readBundleInfo(atAppURL appURL: URL) throws -> AppBundleInfoSignal {
        let normalizedAppPath = try SafeReadonlyFileIO.ensurePathWithinAllowedRoots(
            appURL.path,
            allowedRoots: allowedRootPaths
        )
        try SafeReadonlyFileIO.ensureNoSymlinkComponents(
            fromBasePath: normalizedAppPath,
            relativeComponents: ["Contents", "Info.plist"]
        )
        let infoPlistPath = URL(fileURLWithPath: normalizedAppPath, isDirectory: true)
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

/// 本地沙盒容器 `.com.apple.containermanagerd.metadata.plist` 只读解析器（限定于已验证扫描根）。
public struct LocalSandboxContainerReader: SandboxContainerReading {
    /// 允许读取的最大字节数
    public let maxBytes: Int
    /// 已验证扫描根白名单；为空时拒绝本地读取
    public let allowedRootPaths: [String]

    /// 创建本地沙盒容器元数据读取器。
    public init(allowedRootPaths: [String] = [], maxBytes: Int = 2 * 1024 * 1024) {
        self.allowedRootPaths = allowedRootPaths
        self.maxBytes = maxBytes
    }

    /// 读取容器目录下的 `.com.apple.containermanagerd.metadata.plist`。
    public func readContainerMetadata(atContainerURL containerURL: URL) throws -> SandboxContainerSignal {
        let normalizedContainerPath = try SafeReadonlyFileIO.ensurePathWithinAllowedRoots(
            containerURL.path,
            allowedRoots: allowedRootPaths
        )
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

/// 本地安装包收据（限定于已验证扫描根）只读解析器。
public struct LocalPackageReceiptReader: PackageReceiptReading {
    /// 允许读取的最大字节数
    public let maxBytes: Int
    /// 已验证扫描根白名单；为空时拒绝本地读取
    public let allowedRootPaths: [String]

    /// 创建本地安装包收据读取器。
    public init(allowedRootPaths: [String] = [], maxBytes: Int = 2 * 1024 * 1024) {
        self.allowedRootPaths = allowedRootPaths
        self.maxBytes = maxBytes
    }

    /// 读取单个收据 `.plist` 文件，提取包 ID、安装前缀与归属路径。
    public func readReceipt(atURL receiptURL: URL) throws -> PackageReceiptSignal {
        let normalizedReceiptPath = try SafeReadonlyFileIO.ensurePathWithinAllowedRoots(
            receiptURL.path,
            allowedRoots: allowedRootPaths
        )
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

    /// 只读遍历显式传入目录中的 `.plist` 收据文件（不跟随符号链接），并保留所有失败记录。
    public func readReceipts(fromDirectoryURL directoryURL: URL) throws -> PackageReceiptBatchResult {
        let normalizedDir = try SafeReadonlyFileIO.ensurePathWithinAllowedRoots(
            directoryURL.path,
            allowedRoots: allowedRootPaths
        )
        _ = try SafeReadonlyFileIO.inspectNonSymlinkIdentity(atPath: normalizedDir, expectedDirectory: true)

        let entries: [String]
        do {
            entries = try FileManager.default.contentsOfDirectory(atPath: normalizedDir).sorted()
        } catch {
            throw SpaceGuardError.systemCallFailed(operation: "contentsOfDirectory", path: normalizedDir, errnoCode: errno)
        }

        var signals: [PackageReceiptSignal] = []
        var readFailures: [SignalReadFailure] = []
        for name in entries where name.hasSuffix(".plist") {
            let fileURL = URL(fileURLWithPath: normalizedDir, isDirectory: true)
                .appendingPathComponent(name, isDirectory: false)
            do {
                let signal = try readReceipt(atURL: fileURL)
                signals.append(signal)
            } catch {
                readFailures.append(
                    SignalReadFailure(
                        path: fileURL.path,
                        kind: .packageReceipt,
                        reason: error.localizedDescription
                    )
                )
            }
        }
        return PackageReceiptBatchResult(receipts: signals, readFailures: readFailures)
    }
}

// MARK: - 显式目录应用副本采集器

/// 仅针对已验证扫描根内显式传入 `.app` URL 集合的多信号应用身份采集器（绝不扫描 `/Applications` 或用户目录）。
public struct AppIdentitySignalCollector: Sendable {
    private let bundleInfoReader: any BundleInfoReading
    private let codeSignatureReader: any CodeSignatureReading
    private let containerReader: any SandboxContainerReading
    private let receiptReader: any PackageReceiptReading
    private let allowedRootPaths: [String]

    /// 使用默认只读读取器与已验证扫描根创建采集器。
    public init(allowedRootPaths: [String]) {
        self.allowedRootPaths = allowedRootPaths
        self.bundleInfoReader = LocalBundleInfoReader(allowedRootPaths: allowedRootPaths)
        self.codeSignatureReader = LocalCodeSignatureReader()
        self.containerReader = LocalSandboxContainerReader(allowedRootPaths: allowedRootPaths)
        self.receiptReader = LocalPackageReceiptReader(allowedRootPaths: allowedRootPaths)
    }

    /// 创建多信号应用身份采集器，支持注入自定义测试探针。
    public init(
        allowedRootPaths: [String] = [],
        bundleInfoReader: any BundleInfoReading,
        codeSignatureReader: any CodeSignatureReading,
        containerReader: any SandboxContainerReading,
        receiptReader: any PackageReceiptReading
    ) {
        self.allowedRootPaths = allowedRootPaths
        self.bundleInfoReader = bundleInfoReader
        self.codeSignatureReader = codeSignatureReader
        self.containerReader = containerReader
        self.receiptReader = receiptReader
    }

    /// 读取单个显式传入 `.app` 的完整身份记录，保留部分容器读取失败与未验证根信息。
    public func collectAppRecord(
        atAppURL appURL: URL,
        candidateContainerURLs: [URL] = [],
        receipts: [PackageReceiptSignal] = [],
        observedAt: Date = Date()
    ) throws -> AppRecordCollectionResult {
        let normalizedAppPath = try SafeReadonlyFileIO.ensurePathWithinAllowedRoots(
            appURL.path,
            allowedRoots: allowedRootPaths
        )
        let fileIdentity = try SafeReadonlyFileIO.inspectNonSymlinkIdentity(atPath: normalizedAppPath, expectedDirectory: true)
        let bundleInfo = try bundleInfoReader.readBundleInfo(atAppURL: appURL)
        let codeSignature = codeSignatureReader.readCodeSignature(atAppURL: appURL)

        var matchedContainers: [SandboxContainerSignal] = []
        var readFailures: [SignalReadFailure] = []
        var unverifiedRoots: [String] = []

        for containerURL in candidateContainerURLs {
            do {
                let container = try containerReader.readContainerMetadata(atContainerURL: containerURL)
                if container.metadataIdentifier == bundleInfo.bundleID
                    || codeSignature.applicationGroups.contains(container.metadataIdentifier) {
                    matchedContainers.append(container)
                }
            } catch {
                readFailures.append(
                    SignalReadFailure(
                        path: containerURL.path,
                        kind: .sandboxContainer,
                        reason: error.localizedDescription
                    )
                )
                unverifiedRoots.append(containerURL.path)
            }
        }

        let matchedReceipts = receipts.filter { receipt in
            receipt.packageID == bundleInfo.bundleID
                || receipt.ownedPaths.contains(where: { $0 == normalizedAppPath || $0.hasPrefix(normalizedAppPath + "/") })
        }

        let record = try InstalledAppRecord(
            installation: fileIdentity,
            bundlePath: normalizedAppPath,
            bundleInfo: bundleInfo,
            codeSignature: codeSignature,
            containers: matchedContainers,
            packageReceipts: matchedReceipts,
            observedAt: observedAt
        )
        return AppRecordCollectionResult(
            record: record,
            readFailures: readFailures,
            unverifiedRoots: unverifiedRoots
        )
    }

    /// 从显式传入的收据目录加载收据列表及部分读取失败记录（只读）。
    public func loadReceipts(fromDirectoryURL directoryURL: URL) throws -> PackageReceiptBatchResult {
        try receiptReader.readReceipts(fromDirectoryURL: directoryURL)
    }
}
