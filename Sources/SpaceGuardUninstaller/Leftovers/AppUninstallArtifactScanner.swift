import Darwin
import Foundation
import Security
import SpaceGuardCore
import SpaceGuardScanner

/// 应用关联文件分类（按清理用途与风险分层展示）。
public enum AppUninstallArtifactCategory: String, CaseIterable, Identifiable, Sendable, Hashable {
    case caches
    case logs
    case preferences
    case applicationSupport
    case containers
    case groupContainers
    case launchAgents

    public var id: String { rawValue }

    /// 中文/英文分组标题。
    public func title(isEnglish: Bool) -> String {
        switch self {
        case .caches:
            return isEnglish ? "Caches & Temporary Files" : "缓存与临时文件"
        case .logs:
            return isEnglish ? "Logs & Crash Reports" : "日志与诊断报告"
        case .preferences:
            return isEnglish ? "Preferences" : "偏好设置"
        case .applicationSupport:
            return isEnglish ? "Application Support" : "应用支持数据"
        case .containers:
            return isEnglish ? "Containers & Scripts" : "沙盒容器与应用脚本"
        case .groupContainers:
            return isEnglish ? "Group Containers" : "共享组容器"
        case .launchAgents:
            return isEnglish ? "Launch Agents" : "后台启动项"
        }
    }
}

/// 单条关联文件的安全保护状态。
public enum AppUninstallArtifactProtection: Sendable, Equatable, Hashable {
    case none
    case denylistProtected(reason: String)
    case sharedConflict(reason: String)
    case permissionDenied
}

/// 单个已核实物理身份的应用关联文件或目录。
public struct AppUninstallArtifact: Identifiable, Sendable, Equatable, Hashable {
    public let id: String
    public let path: String
    public let displayName: String
    public let category: AppUninstallArtifactCategory
    public let isDirectory: Bool
    public let identity: FileIdentity
    public let allocatedBytes: Int64?
    public let reason: String
    public let protection: AppUninstallArtifactProtection

    public var isSelectable: Bool {
        protection == .none
    }

    public var defaultSelected: Bool {
        isSelectable
    }

    public init(
        path: String,
        displayName: String,
        category: AppUninstallArtifactCategory,
        isDirectory: Bool,
        identity: FileIdentity,
        allocatedBytes: Int64?,
        reason: String,
        protection: AppUninstallArtifactProtection
    ) {
        self.id = path
        self.path = path
        self.displayName = displayName
        self.category = category
        self.isDirectory = isDirectory
        self.identity = identity
        self.allocatedBytes = allocatedBytes
        self.reason = reason
        self.protection = protection
    }
}

/// 单个已安装应用的完整关联文件扫描结果。
public struct AppUninstallScanResult: Sendable, Equatable {
    public let appPath: String
    public let appIdentity: FileIdentity
    public let appBundleID: String
    public let appName: String
    public let appAllocatedBytes: Int64?
    public let artifacts: [AppUninstallArtifact]
    public let hasDuplicateAppCopy: Bool

    public init(
        appPath: String,
        appIdentity: FileIdentity,
        appBundleID: String,
        appName: String,
        appAllocatedBytes: Int64?,
        artifacts: [AppUninstallArtifact],
        hasDuplicateAppCopy: Bool
    ) {
        self.appPath = appPath
        self.appIdentity = appIdentity
        self.appBundleID = appBundleID
        self.appName = appName
        self.appAllocatedBytes = appAllocatedBytes
        self.artifacts = artifacts
        self.hasDuplicateAppCopy = hasDuplicateAppCopy
    }

    /// 所有允许勾选且默认选中的关联文件集合。
    public var defaultSelectedArtifactIDs: Set<String> {
        Set(artifacts.filter(\.defaultSelected).map(\.id))
    }

    /// 合计选中的物理字节数（含应用本体）。
    public func totalSelectedBytes(selectedArtifactIDs: Set<String>) -> Int64 {
        var total = max(0, appAllocatedBytes ?? 0)
        for item in artifacts where item.isSelectable && selectedArtifactIDs.contains(item.id) {
            if let bytes = item.allocatedBytes, bytes > 0 {
                let (next, overflow) = total.addingReportingOverflow(bytes)
                total = overflow ? Int64.max : next
            }
        }
        return total
    }
}

/// 只读计算单个本地路径的物理占用（`st_blocks * 512`，硬链接按 inode 去重，不跟随符号链接，防云占位实体化）。
public enum LocalPhysicalSizeCalculator {
    /// 计算本地普通文件或目录的物理占用字节数；若路径不存在、为符号链接或为云占位文件则返回 `nil`。
    public static func allocatedBytes(
        atPath path: String,
        maxDepth: Int = 24,
        maxEntries: Int = 40_000
    ) -> Int64? {
        try? DatalessPolicyGuard.withMaterializationDisabled {
            var rootStat = stat()
            guard Darwin.lstat(path, &rootStat) == 0 else { return nil }
            guard (rootStat.st_flags & UInt32(SF_DATALESS)) == 0 else { return nil }
            let kind = rootStat.st_mode & S_IFMT
            if kind == S_IFREG {
                let (bytes, overflow) = Int64(rootStat.st_blocks).multipliedReportingOverflow(by: 512)
                return overflow || bytes < 0 ? nil : bytes
            }
            guard kind == S_IFDIR else { return nil }

            let rootFD = Darwin.open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard rootFD >= 0 else { return nil }
            defer { _ = Darwin.close(rootFD) }

            var seenInodes = Set<UInt64>()
            var visited = 0
            var total: Int64 = 0
            var overflowed = false

            func addBlocks(_ info: stat) {
                if info.st_nlink > 1 {
                    guard seenInodes.insert(UInt64(info.st_ino)).inserted else { return }
                }
                let (bytes, mulOverflow) = Int64(info.st_blocks).multipliedReportingOverflow(by: 512)
                guard !mulOverflow, bytes >= 0 else {
                    overflowed = true
                    return
                }
                let (next, addOverflow) = total.addingReportingOverflow(bytes)
                if addOverflow {
                    overflowed = true
                } else {
                    total = next
                }
            }

            func walk(fd: Int32, device: dev_t, depth: Int) {
                guard !Task.isCancelled, !overflowed, depth <= maxDepth, visited < maxEntries else { return }
                let dupFD = Darwin.dup(fd)
                guard dupFD >= 0 else { return }
                guard let stream = Darwin.fdopendir(dupFD) else {
                    _ = Darwin.close(dupFD)
                    return
                }
                defer { _ = Darwin.closedir(stream) }

                while !Task.isCancelled && !overflowed && visited < maxEntries {
                    errno = 0
                    guard let entry = Darwin.readdir(stream) else { break }
                    let name = withUnsafeBytes(of: entry.pointee.d_name) {
                        String(decoding: $0.prefix(Int(entry.pointee.d_namlen)), as: UTF8.self)
                    }
                    if name == "." || name == ".." { continue }
                    visited += 1
                    var childStat = stat()
                    guard Darwin.fstatat(fd, name, &childStat, AT_SYMLINK_NOFOLLOW) == 0 else { continue }
                    guard childStat.st_dev == device, (childStat.st_flags & UInt32(SF_DATALESS)) == 0 else { continue }
                    let childType = childStat.st_mode & S_IFMT
                    if childType == S_IFREG {
                        addBlocks(childStat)
                    } else if childType == S_IFDIR {
                        let childFD = Darwin.openat(fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                        guard childFD >= 0 else { continue }
                        defer { _ = Darwin.close(childFD) }
                        walk(fd: childFD, device: device, depth: depth + 1)
                    }
                }
            }

            walk(fd: rootFD, device: rootStat.st_dev, depth: 0)
            return overflowed ? nil : total
        }
    }
}

/// SpaceGuard 1.0 应用全关联缓存与支持文件深度扫描器。
/// - 全程只读、不跟随符号链接、启用 TN3150 防云占位实体化；
/// - 自动拦截 `HardcodedDenylist` 红线路径、同 Bundle ID 多副本共享冲突以及跨应用共享 Group Container。
public struct AppUninstallArtifactScanner: Sendable {
    public let homeDirectory: URL
    public let denylist: HardcodedDenylist

    /// 用于测试注入自定义应用签名 Group ID 读取逻辑；默认使用 macOS 离线 `Security` API。
    private let groupIDsReader: @Sendable (String) -> Set<String>

    private static let genericNameBlocklist: Set<String> = [
        "app", "application", "applications", "apple", "cache", "caches", "com", "core",
        "data", "desktop", "documents", "downloads", "helper", "library", "local", "log",
        "logs", "mac", "macos", "mail", "messages", "mobile", "music", "net", "notes",
        "org", "photos", "preferences", "private", "public", "safari", "settings", "shared",
        "support", "system", "temp", "tmp", "user", "users", "utilities", "var", "web"
    ]

    public init(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        denylist: HardcodedDenylist? = nil,
        groupIDsReader: (@Sendable (String) -> Set<String>)? = nil
    ) {
        self.homeDirectory = homeDirectory
        self.denylist = denylist ?? HardcodedDenylist(homeDirectory: homeDirectory.path)
        self.groupIDsReader = groupIDsReader ?? Self.readOfflineApplicationGroups(atAppPath:)
    }

    /// 扫描指定已安装应用本体的全部关联缓存、日志、偏好设置、支持数据、容器与启动项。
    public func scan(
        appPath: String,
        appIdentity: FileIdentity,
        bundleID: String,
        appName: String,
        executableName: String? = nil,
        otherInstalledApps: [(path: String, bundleID: String, identity: FileIdentity)] = []
    ) -> AppUninstallScanResult {
        let appBytes = LocalPhysicalSizeCalculator.allocatedBytes(atPath: appPath)
        let normalizedBundleID = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedBundleID.isEmpty,
              !normalizedBundleID.lowercased().hasPrefix("com.apple.") else {
            return AppUninstallScanResult(
                appPath: appPath,
                appIdentity: appIdentity,
                appBundleID: normalizedBundleID,
                appName: appName,
                appAllocatedBytes: appBytes,
                artifacts: [],
                hasDuplicateAppCopy: false
            )
        }

        let loweredBundleID = normalizedBundleID.lowercased()
        let duplicateExists = otherInstalledApps.contains { other in
            other.identity != appIdentity && other.bundleID.lowercased() == loweredBundleID
        }

        let targetGroups = groupIDsReader(appPath)
        var otherGroupOwners: [String: [String]] = [:]
        if !targetGroups.isEmpty {
            for other in otherInstalledApps where other.identity != appIdentity {
                if Task.isCancelled { break }
                let otherGroups = groupIDsReader(other.path)
                for group in otherGroups where targetGroups.contains(group) {
                    otherGroupOwners[group, default: []].append(other.bundleID)
                }
            }
        }

        let nameTokens = Self.safeNameTokens(appName: appName, executableName: executableName, appPath: appPath)
        let libraryURL = homeDirectory.appendingPathComponent("Library", isDirectory: true)

        var collected: [AppUninstallArtifact] = []
        var seenIdentities = Set<FileIdentity>()
        var seenPaths = Set<String>()

        func appendCandidate(
            path: String,
            category: AppUninstallArtifactCategory,
            reason: String,
            sharedReason: String? = nil,
            allowProtectedContainerCacheFallback: Bool = false
        ) {
            guard !Task.isCancelled else { return }
            guard let normalizedPath = denylist.normalizePath(path),
                  !seenPaths.contains(normalizedPath) else {
                return
            }

            var info = stat()
            guard Darwin.lstat(normalizedPath, &info) == 0 else { return }
            guard (info.st_flags & UInt32(SF_DATALESS)) == 0 else { return }
            let kind = info.st_mode & S_IFMT
            guard kind == S_IFDIR || kind == S_IFREG else { return }
            let isDir = (kind == S_IFDIR)
            let identity = FileIdentity(
                volumeID: UInt64(UInt32(bitPattern: info.st_dev)),
                fileID: UInt64(info.st_ino)
            )
            guard seenIdentities.insert(identity).inserted else { return }
            seenPaths.insert(normalizedPath)

            let displayName = URL(fileURLWithPath: normalizedPath).lastPathComponent
            let size = LocalPhysicalSizeCalculator.allocatedBytes(atPath: normalizedPath)

            let protection: AppUninstallArtifactProtection
            if let denied = denylist.match(path: normalizedPath, isDirectory: isDir) {
                protection = .denylistProtected(reason: denied.reason)
                if allowProtectedContainerCacheFallback, isDir {
                    // 若整容器命中硬编码保护（如微信聊天库），额外检查其独立安全缓存分支，确保仍能安全清理缓存。
                    let containerCaches = normalizedPath + "/Data/Library/Caches"
                    appendCandidate(
                        path: containerCaches,
                        category: .caches,
                        reason: "受保护容器内的独立可重建缓存目录",
                        sharedReason: sharedReason,
                        allowProtectedContainerCacheFallback: false
                    )
                    let containerTmp = normalizedPath + "/Data/tmp"
                    appendCandidate(
                        path: containerTmp,
                        category: .caches,
                        reason: "受保护容器内的独立临时目录",
                        sharedReason: sharedReason,
                        allowProtectedContainerCacheFallback: false
                    )
                }
            } else if duplicateExists {
                protection = .sharedConflict(reason: "检测到同 Bundle ID 的其他已安装副本，自动保留共享数据")
            } else if let sharedReason {
                protection = .sharedConflict(reason: sharedReason)
            } else {
                protection = .none
            }

            collected.append(
                AppUninstallArtifact(
                    path: normalizedPath,
                    displayName: displayName,
                    category: category,
                    isDirectory: isDir,
                    identity: identity,
                    allocatedBytes: size,
                    reason: reason,
                    protection: protection
                )
            )
        }

        // 1. ~/Library/Caches（精确 Bundle ID、Bundle ID 前缀、安全应用名）
        scanDirectory(at: libraryURL.appendingPathComponent("Caches", isDirectory: true)) { name, fullPath in
            if Self.matchesBundleID(name, bundleID: loweredBundleID, allowPlistSuffix: false) {
                appendCandidate(path: fullPath, category: .caches, reason: "匹配 Bundle ID 的缓存目录")
            } else if Self.matchesSafeName(name, tokens: nameTokens) {
                appendCandidate(path: fullPath, category: .caches, reason: "匹配应用名的缓存目录")
            }
        }

        // 2. ~/Library/HTTPStorages
        scanDirectory(at: libraryURL.appendingPathComponent("HTTPStorages", isDirectory: true)) { name, fullPath in
            if Self.matchesBundleID(name, bundleID: loweredBundleID, allowPlistSuffix: false) {
                appendCandidate(path: fullPath, category: .caches, reason: "网络请求与 HTTP 缓存")
            }
        }

        // 3. ~/Library/WebKit
        scanDirectory(at: libraryURL.appendingPathComponent("WebKit", isDirectory: true)) { name, fullPath in
            if Self.matchesBundleID(name, bundleID: loweredBundleID, allowPlistSuffix: false) {
                appendCandidate(path: fullPath, category: .caches, reason: "WebKit 网页渲染缓存")
            }
        }

        // 4. ~/Library/Saved Application State
        scanDirectory(at: libraryURL.appendingPathComponent("Saved Application State", isDirectory: true)) { name, fullPath in
            if name.lowercased() == loweredBundleID + ".savedstate" {
                appendCandidate(path: fullPath, category: .caches, reason: "窗口恢复状态缓存")
            }
        }

        // 5. ~/Library/Cookies
        scanDirectory(at: libraryURL.appendingPathComponent("Cookies", isDirectory: true)) { name, fullPath in
            let lowered = name.lowercased()
            if lowered == loweredBundleID + ".binarycookies" || lowered == loweredBundleID + ".cookies" {
                appendCandidate(path: fullPath, category: .caches, reason: "应用 Cookie 缓存文件")
            }
        }

        // 6. ~/Library/Logs 与 DiagnosticReports
        let logsURL = libraryURL.appendingPathComponent("Logs", isDirectory: true)
        scanDirectory(at: logsURL) { name, fullPath in
            if Self.matchesBundleID(name, bundleID: loweredBundleID, allowPlistSuffix: false) {
                appendCandidate(path: fullPath, category: .logs, reason: "匹配 Bundle ID 的应用日志")
            } else if Self.matchesSafeName(name, tokens: nameTokens) {
                appendCandidate(path: fullPath, category: .logs, reason: "匹配应用名的运行日志")
            }
        }
        scanDirectory(at: logsURL.appendingPathComponent("DiagnosticReports", isDirectory: true)) { name, fullPath in
            let lowered = name.lowercased()
            if nameTokens.contains(where: { lowered.hasPrefix($0 + "-") || lowered.hasPrefix($0 + "_") || lowered.hasPrefix($0 + ".") }) {
                appendCandidate(path: fullPath, category: .logs, reason: "应用崩溃与诊断报告")
            }
        }

        // 7. ~/Library/Preferences 与 ByHost
        let prefsURL = libraryURL.appendingPathComponent("Preferences", isDirectory: true)
        scanDirectory(at: prefsURL) { name, fullPath in
            if Self.matchesBundleID(name, bundleID: loweredBundleID, allowPlistSuffix: true) {
                appendCandidate(path: fullPath, category: .preferences, reason: "应用偏好设置文件")
            }
        }
        scanDirectory(at: prefsURL.appendingPathComponent("ByHost", isDirectory: true)) { name, fullPath in
            if Self.matchesBundleID(name, bundleID: loweredBundleID, allowPlistSuffix: true) {
                appendCandidate(path: fullPath, category: .preferences, reason: "本机专属偏好设置文件 (ByHost)")
            }
        }

        // 8. ~/Library/Application Support
        scanDirectory(at: libraryURL.appendingPathComponent("Application Support", isDirectory: true)) { name, fullPath in
            if Self.matchesBundleID(name, bundleID: loweredBundleID, allowPlistSuffix: false) {
                appendCandidate(path: fullPath, category: .applicationSupport, reason: "匹配 Bundle ID 的应用支持数据")
            } else if Self.matchesSafeName(name, tokens: nameTokens) {
                appendCandidate(path: fullPath, category: .applicationSupport, reason: "匹配应用名的应用支持数据")
            }
        }

        // 9. ~/Library/Containers（名称精确匹配或 MCMMetadataIdentifier 精确匹配）
        scanDirectory(at: libraryURL.appendingPathComponent("Containers", isDirectory: true)) { name, fullPath in
            if name.lowercased() == loweredBundleID {
                appendCandidate(
                    path: fullPath,
                    category: .containers,
                    reason: "应用沙盒容器",
                    allowProtectedContainerCacheFallback: true
                )
            } else if let metaID = Self.readContainerMetadataIdentifier(containerPath: fullPath),
                      metaID.lowercased() == loweredBundleID {
                appendCandidate(
                    path: fullPath,
                    category: .containers,
                    reason: "容器元数据 (MCMMetadataIdentifier) 精确归属",
                    allowProtectedContainerCacheFallback: true
                )
            }
        }

        // 10. ~/Library/Application Scripts
        scanDirectory(at: libraryURL.appendingPathComponent("Application Scripts", isDirectory: true)) { name, fullPath in
            if Self.matchesBundleID(name, bundleID: loweredBundleID, allowPlistSuffix: false) {
                appendCandidate(path: fullPath, category: .containers, reason: "应用沙盒脚本目录")
            }
        }

        // 11. ~/Library/LaunchAgents
        scanDirectory(at: libraryURL.appendingPathComponent("LaunchAgents", isDirectory: true)) { name, fullPath in
            if Self.matchesBundleID(name, bundleID: loweredBundleID, allowPlistSuffix: true) {
                appendCandidate(path: fullPath, category: .launchAgents, reason: "用户级后台启动项配置")
            }
        }

        // 12. ~/Library/Group Containers（结合离线签名 entitlements + 反向共享冲突检查）
        let loweredGroups = Set(targetGroups.map { $0.lowercased() })
        scanDirectory(at: libraryURL.appendingPathComponent("Group Containers", isDirectory: true)) { name, fullPath in
            let lowered = name.lowercased()
            let matchedExactGroup = loweredGroups.contains(lowered)
            let matchedBundleSuffix = lowered.hasSuffix("." + loweredBundleID) || lowered == loweredBundleID
            guard matchedExactGroup || matchedBundleSuffix else { return }

            let sharedOwners = otherGroupOwners.first { $0.key.lowercased() == lowered }?.value ?? []
            let conflictReason: String?
            if !sharedOwners.isEmpty {
                conflictReason = "与其他已安装应用共享组容器（\(sharedOwners.joined(separator: ", "))），已自动保留"
            } else if !matchedExactGroup {
                // 未从签名 entitlements 明确读到该 Group ID，但名称包含 bundleID：仍按保守共享冲突阻断
                conflictReason = "未取得签名组归属确认，按共享容器保守保留"
            } else {
                conflictReason = nil
            }
            appendCandidate(
                path: fullPath,
                category: .groupContainers,
                reason: "应用签名声明的组容器 (\(name))",
                sharedReason: conflictReason,
                allowProtectedContainerCacheFallback: true
            )
        }

        // 按分类顺序与占用大小降序排列，方便用户一眼看到最大缓存
        let categoryOrder = Dictionary(uniqueKeysWithValues: AppUninstallArtifactCategory.allCases.enumerated().map { ($1, $0) })
        collected.sort { lhs, rhs in
            if lhs.isSelectable != rhs.isSelectable {
                return lhs.isSelectable
            }
            let leftOrder = categoryOrder[lhs.category] ?? 99
            let rightOrder = categoryOrder[rhs.category] ?? 99
            if leftOrder != rightOrder {
                return leftOrder < rightOrder
            }
            let leftSize = lhs.allocatedBytes ?? -1
            let rightSize = rhs.allocatedBytes ?? -1
            if leftSize != rightSize {
                return leftSize > rightSize
            }
            return lhs.path.utf8.lexicographicallyPrecedes(rhs.path.utf8)
        }

        return AppUninstallScanResult(
            appPath: appPath,
            appIdentity: appIdentity,
            appBundleID: normalizedBundleID,
            appName: appName,
            appAllocatedBytes: appBytes,
            artifacts: collected,
            hasDuplicateAppCopy: duplicateExists
        )
    }

    // MARK: - 私有辅助方法

    private func scanDirectory(at directoryURL: URL, visitor: (_ name: String, _ fullPath: String) -> Void) {
        let dirPath = directoryURL.path
        _ = try? DatalessPolicyGuard.withMaterializationDisabled {
            let fd = Darwin.open(dirPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { return }
            defer { _ = Darwin.close(fd) }
            let dupFD = Darwin.dup(fd)
            guard dupFD >= 0 else { return }
            guard let stream = Darwin.fdopendir(dupFD) else {
                _ = Darwin.close(dupFD)
                return
            }
            defer { _ = Darwin.closedir(stream) }

            var visited = 0
            while !Task.isCancelled && visited < 8192 {
                errno = 0
                guard let entry = Darwin.readdir(stream) else { break }
                let name = withUnsafeBytes(of: entry.pointee.d_name) {
                    String(decoding: $0.prefix(Int(entry.pointee.d_namlen)), as: UTF8.self)
                }
                if name == "." || name == ".." || name.hasPrefix(".") { continue }
                visited += 1
                visitor(name, dirPath + "/" + name)
            }
        }
    }

    private static func matchesBundleID(_ entryName: String, bundleID: String, allowPlistSuffix: Bool) -> Bool {
        let lowered = entryName.lowercased()
        if lowered == bundleID { return true }
        if lowered.hasPrefix(bundleID + ".") {
            if allowPlistSuffix {
                return lowered.hasSuffix(".plist")
            }
            return true
        }
        return false
    }

    private static func matchesSafeName(_ entryName: String, tokens: Set<String>) -> Bool {
        guard !tokens.isEmpty else { return false }
        let lowered = entryName.lowercased()
        return tokens.contains(lowered)
    }

    private static func safeNameTokens(appName: String, executableName: String?, appPath: String) -> Set<String> {
        var rawCandidates: [String] = [appName]
        if let executableName {
            rawCandidates.append(executableName)
        }
        let bundleBase = URL(fileURLWithPath: appPath).deletingPathExtension().lastPathComponent
        rawCandidates.append(bundleBase)

        var tokens = Set<String>()
        for candidate in rawCandidates {
            let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
            let lowered = trimmed.lowercased()
            guard lowered.count >= 3,
                  !genericNameBlocklist.contains(lowered),
                  !lowered.contains("/"),
                  !lowered.hasPrefix(".") else {
                continue
            }
            tokens.insert(lowered)
        }
        return tokens
    }

    private static func readContainerMetadataIdentifier(containerPath: String) -> String? {
        let plistPath = containerPath + "/.com.apple.containermanagerd.metadata.plist"
        var info = stat()
        guard Darwin.lstat(plistPath, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              (info.st_flags & UInt32(SF_DATALESS)) == 0,
              info.st_size > 0,
              info.st_size <= 262_144 else {
            return nil
        }
        let fd = Darwin.open(plistPath, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { _ = Darwin.close(fd) }
        var data = Data(count: Int(info.st_size))
        let readBytes = data.withUnsafeMutableBytes { ptr -> ssize_t in
            guard let base = ptr.baseAddress else { return -1 }
            return Darwin.read(fd, base, Int(info.st_size))
        }
        guard readBytes == Int(info.st_size) else { return nil }
        guard let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let id = plist["MCMMetadataIdentifier"] as? String,
              !id.isEmpty else {
            return nil
        }
        return id
    }

    /// 离线读取应用代码签名中的 `com.apple.security.application-groups`（不联网、不触发吊销检查）。
    private nonisolated static func readOfflineApplicationGroups(atAppPath appPath: String) -> Set<String> {
        let url = URL(fileURLWithPath: appPath, isDirectory: true)
        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, SecCSFlags(), &staticCode) == errSecSuccess,
              let code = staticCode else {
            return []
        }
        var infoCF: CFDictionary?
        let status = SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &infoCF)
        guard status == errSecSuccess,
              let dict = infoCF as? [String: Any],
              let entitlements = dict[kSecCodeInfoEntitlementsDict as String] as? [String: Any],
              let groups = entitlements["com.apple.security.application-groups"] as? [String] else {
            return []
        }
        return Set(groups.filter { !$0.isEmpty && !$0.contains("/") })
    }
}
