import Darwin
import Foundation
import os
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

    /// 对应 `Localizable.xcstrings` 的分组标题键。
    public var titleKey: String { "uninstall.category.\(rawValue)" }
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
    public let reasonMessage: LocalizedMessage
    public let protection: AppUninstallArtifactProtection
    public let protectionMessage: LocalizedMessage?
    /// 是否默认预勾选（严格与 `isSelectable` 拆分：仅精确匹配的高置信可再生缓存/日志默认选中，偏好/容器/支持数据与模糊匹配均默认不选）。
    public let defaultSelected: Bool

    public var isSelectable: Bool {
        protection == .none
    }

    public init(
        path: String,
        displayName: String,
        category: AppUninstallArtifactCategory,
        isDirectory: Bool,
        identity: FileIdentity,
        allocatedBytes: Int64?,
        reason: String,
        reasonMessage: LocalizedMessage? = nil,
        protection: AppUninstallArtifactProtection,
        protectionMessage: LocalizedMessage? = nil,
        defaultSelected: Bool? = nil
    ) {
        self.id = path
        self.path = path
        self.displayName = displayName
        self.category = category
        self.isDirectory = isDirectory
        self.identity = identity
        self.allocatedBytes = allocatedBytes
        self.reason = reason
        self.reasonMessage = reasonMessage ?? .literal(reason)
        self.protection = protection
        self.protectionMessage = protectionMessage
        if let defaultSelected {
            self.defaultSelected = (protection == .none) && defaultSelected
        } else {
            self.defaultSelected = (protection == .none) && (category == .caches || category == .logs)
        }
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

    /// 返回替换了已算出的本体与关联项体积的新快照（用于两阶段异步渐进更新 UI）。
    public func updatingSizes(
        appAllocatedBytes: Int64?,
        artifactSizes: [String: Int64?]
    ) -> AppUninstallScanResult {
        let updatedArtifacts = artifacts.map { item -> AppUninstallArtifact in
            guard let resolved = artifactSizes[item.id] else { return item }
            return AppUninstallArtifact(
                path: item.path,
                displayName: item.displayName,
                category: item.category,
                isDirectory: item.isDirectory,
                identity: item.identity,
                allocatedBytes: resolved,
                reason: item.reason,
                reasonMessage: item.reasonMessage,
                protection: item.protection,
                protectionMessage: item.protectionMessage
            )
        }
        return AppUninstallScanResult(
            appPath: appPath,
            appIdentity: appIdentity,
            appBundleID: appBundleID,
            appName: appName,
            appAllocatedBytes: appAllocatedBytes ?? self.appAllocatedBytes,
            artifacts: updatedArtifacts,
            hasDuplicateAppCopy: hasDuplicateAppCopy
        )
    }
}

/// 只读计算单个本地路径的物理占用（基于 Darwin `getattrlistbulk`，硬链接按 inode 去重，不跟随符号链接，防云占位实体化）。
public enum LocalPhysicalSizeCalculator {
    /// 计算本地普通文件或目录的物理占用字节数；若路径不存在、为符号链接或为云占位文件则返回 `nil`。
    public static func allocatedBytes(
        atPath path: String,
        maxDepth: Int = 24,
        maxEntries: Int = 60_000
    ) -> Int64? {
        BurstVolumeScanner.fastAllocatedBytes(atPath: path, maxDepth: maxDepth, maxEntries: maxEntries)
    }
}

/// 按 `(path, FileIdentity)` 缓存离线代码签名中的 `application-groups`，避免每次点选应用重复校验上百个 `.app` 签名。
private final class AppGroupEntitlementCache: @unchecked Sendable {
    static let shared = AppGroupEntitlementCache()

    private struct Key: Hashable {
        let path: String
        let identity: FileIdentity
    }

    private let lock = OSAllocatedUnfairLock<[Key: Set<String>]>(initialState: [:])

    func groups(
        forPath path: String,
        identity: FileIdentity,
        loader: (String) -> Set<String>
    ) -> Set<String> {
        let key = Key(path: path, identity: identity)
        if let cached = lock.withLock({ $0[key] }) {
            return cached
        }
        let loaded = loader(path)
        lock.withLock { storage in
            if storage.count >= 512 {
                storage.removeAll(keepingCapacity: true)
            }
            storage[key] = loaded
        }
        return loaded
    }
}

/// SpaceGuard 1.0 应用全关联缓存与支持文件深度扫描器。
/// - 全程只读、不跟随符号链接、启用 TN3150 防云占位实体化；
/// - 自动拦截 `HardcodedDenylist` 红线路径、同 Bundle ID 多副本共享冲突以及跨应用共享 Group Container。
public struct AppUninstallArtifactScanner: Sendable {
    /// 供单元测试核验本扫描器使用的全部 i18n Key 均已在 `Localizable.xcstrings` 中定义。
    public static var allLocalizationKeys: [String] {
        AppUninstallArtifactCategory.allCases.map(\.titleKey) + [
            "uninstall.artifact.protected_container_cache",
            "uninstall.artifact.protected_container_tmp",
            "uninstall.artifact.cache_bundle_id",
            "uninstall.artifact.cache_app_name",
            "uninstall.artifact.http_storage",
            "uninstall.artifact.webkit",
            "uninstall.artifact.saved_state",
            "uninstall.artifact.cookies",
            "uninstall.artifact.logs_bundle_id",
            "uninstall.artifact.logs_app_name",
            "uninstall.artifact.diagnostic_reports",
            "uninstall.artifact.preferences",
            "uninstall.artifact.preferences_byhost",
            "uninstall.artifact.app_support_bundle_id",
            "uninstall.artifact.app_support_app_name",
            "uninstall.artifact.container",
            "uninstall.artifact.container_metadata",
            "uninstall.artifact.app_scripts",
            "uninstall.artifact.launch_agent",
            "uninstall.artifact.group_container",
            "uninstall.conflict.duplicate_bundle_id",
            "uninstall.conflict.shared_group_container",
            "uninstall.conflict.unverified_group_container"
        ]
    }
    public let homeDirectory: URL
    public let denylist: HardcodedDenylist

    /// 用于测试注入自定义应用签名 Group ID 读取逻辑；默认使用 macOS 离线 `Security` API。
    private let groupIDsReader: @Sendable (String) -> Set<String>
    private let useCachedDefaultGroupReader: Bool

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
        self.useCachedDefaultGroupReader = (groupIDsReader == nil)
        self.groupIDsReader = groupIDsReader ?? Self.readOfflineApplicationGroups(atAppPath:)
    }

    /// 扫描指定已安装应用本体的全部关联缓存、日志、偏好设置、支持数据、容器与启动项。
    /// - Parameter includeSizes: 传 `false` 可跳过同步递归体积统计以实现 <20ms 即时展示列表，再由上层并发渐进补齐体积。
    public func scan(
        appPath: String,
        appIdentity: FileIdentity,
        bundleID: String,
        appName: String,
        executableName: String? = nil,
        otherInstalledApps: [(path: String, bundleID: String, identity: FileIdentity)] = [],
        includeSizes: Bool = true
    ) -> AppUninstallScanResult {
        let appBytes = includeSizes ? LocalPhysicalSizeCalculator.allocatedBytes(atPath: appPath) : nil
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
        let otherApps = otherInstalledApps.filter { $0.identity != appIdentity }
        let duplicateExists = otherApps.contains { other in
            other.bundleID.lowercased() == loweredBundleID
        }
        let otherDistinctBundleIDs = Set(
            otherApps
                .map { $0.bundleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { !$0.isEmpty && $0 != loweredBundleID }
        )
        let otherDistinctAppNames = Set(
            otherApps.compactMap { other -> String? in
                let base = URL(fileURLWithPath: other.path).deletingPathExtension().lastPathComponent
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased()
                return base.count >= 3 ? base : nil
            }
        )

        let libraryURL = homeDirectory.appendingPathComponent("Library", isDirectory: true)
        let usesDefaultGroupReader = useCachedDefaultGroupReader
        let readGroups: (String, FileIdentity) -> Set<String> = { path, id in
            if usesDefaultGroupReader {
                return AppGroupEntitlementCache.shared.groups(forPath: path, identity: id, loader: self.groupIDsReader)
            }
            return self.groupIDsReader(path)
        }

        let targetGroups = readGroups(appPath, appIdentity)
        let loweredGroups = Set(targetGroups.map { $0.lowercased() })

        // 短路优化：先检查 ~/Library/Group Containers 下是否实际存在匹配目录；无匹配时完全跳过对其他上百个 App 的签名读取！
        var matchedGroupContainerEntries: [(name: String, fullPath: String, exactGroup: Bool)] = []
        scanDirectory(at: libraryURL.appendingPathComponent("Group Containers", isDirectory: true)) { name, fullPath in
            let lowered = name.lowercased()
            let exact = loweredGroups.contains(lowered)
            let bySuffix = lowered.hasSuffix("." + loweredBundleID) || lowered == loweredBundleID
            if exact || bySuffix {
                matchedGroupContainerEntries.append((name, fullPath, exact))
            }
        }

        var otherGroupOwners: [String: [String]] = [:]
        if !matchedGroupContainerEntries.isEmpty, !loweredGroups.isEmpty {
            let neededGroups = Set(matchedGroupContainerEntries.filter(\.exactGroup).map { $0.name.lowercased() })
            if !neededGroups.isEmpty {
                for other in otherInstalledApps where other.identity != appIdentity {
                    if Task.isCancelled { break }
                    let otherGroups = readGroups(other.path, other.identity)
                    for group in otherGroups where neededGroups.contains(group.lowercased()) {
                        otherGroupOwners[group.lowercased(), default: []].append(other.bundleID)
                    }
                }
            }
        }

        let nameTokens = Self.safeNameTokens(appName: appName, executableName: executableName, appPath: appPath)

        var collected: [AppUninstallArtifact] = []
        var seenIdentities = Set<FileIdentity>()
        var seenPaths = Set<String>()

        func appendCandidate(
            path: String,
            category: AppUninstallArtifactCategory,
            matchPrecision: ArtifactMatchPrecision,
            reason: String,
            reasonKey: String,
            reasonArgs: [String] = [],
            sharedReason: String? = nil,
            sharedMessage: LocalizedMessage? = nil,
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
            let size: Int64?
            if includeSizes {
                size = LocalPhysicalSizeCalculator.allocatedBytes(atPath: normalizedPath)
            } else if !isDir {
                let (bytes, overflow) = Int64(info.st_blocks).multipliedReportingOverflow(by: 512)
                size = overflow || bytes < 0 ? nil : bytes
            } else {
                size = nil
            }

            let protection: AppUninstallArtifactProtection
            let protectionMessage: LocalizedMessage?
            if let denied = denylist.match(path: normalizedPath, isDirectory: isDir) {
                protection = .denylistProtected(reason: denied.reason)
                protectionMessage = denied.message
                if allowProtectedContainerCacheFallback, isDir {
                    // 若整容器命中硬编码保护（如微信聊天库），额外检查其独立安全缓存分支，确保仍能安全清理缓存。
                    let containerCaches = normalizedPath + "/Data/Library/Caches"
                    appendCandidate(
                        path: containerCaches,
                        category: .caches,
                        matchPrecision: .exactBundleID,
                        reason: "受保护容器内的独立可重建缓存目录",
                        reasonKey: "uninstall.artifact.protected_container_cache",
                        sharedReason: sharedReason,
                        sharedMessage: sharedMessage,
                        allowProtectedContainerCacheFallback: false
                    )
                    let containerTmp = normalizedPath + "/Data/tmp"
                    appendCandidate(
                        path: containerTmp,
                        category: .caches,
                        matchPrecision: .exactBundleID,
                        reason: "受保护容器内的独立临时目录",
                        reasonKey: "uninstall.artifact.protected_container_tmp",
                        sharedReason: sharedReason,
                        sharedMessage: sharedMessage,
                        allowProtectedContainerCacheFallback: false
                    )
                }
            } else if duplicateExists {
                let dupReason = "检测到同 Bundle ID 的其他已安装副本，自动保留共享数据"
                protection = .sharedConflict(reason: dupReason)
                protectionMessage = LocalizedMessage(key: "uninstall.conflict.duplicate_bundle_id", fallback: dupReason)
            } else if let sharedReason {
                protection = .sharedConflict(reason: sharedReason)
                protectionMessage = sharedMessage ?? .literal(sharedReason)
            } else {
                protection = .none
                protectionMessage = nil
            }

            // 仅高置信精确 Bundle ID 命中的可再生缓存/日志允许默认预选；
            // 偏好设置、容器、组容器、Application Support、启动项以及仅靠前缀/名称推测的条目一律默认不选。
            let shouldDefaultSelect = (protection == .none)
                && matchPrecision == .exactBundleID
                && (category == .caches || category == .logs)

            collected.append(
                AppUninstallArtifact(
                    path: normalizedPath,
                    displayName: displayName,
                    category: category,
                    isDirectory: isDir,
                    identity: identity,
                    allocatedBytes: size,
                    reason: reason,
                    reasonMessage: LocalizedMessage(key: reasonKey, arguments: reasonArgs, fallback: reason),
                    protection: protection,
                    protectionMessage: protectionMessage,
                    defaultSelected: shouldDefaultSelect
                )
            )
        }

        // 1. ~/Library/Caches（精确 Bundle ID、非兄弟应用专属的 Bundle ID 前缀、安全应用名）
        scanDirectory(at: libraryURL.appendingPathComponent("Caches", isDirectory: true)) { name, fullPath in
            if let precision = Self.bundleMatchPrecision(
                name,
                bundleID: loweredBundleID,
                allowPlistSuffix: false,
                otherBundleIDs: otherDistinctBundleIDs
            ) {
                appendCandidate(path: fullPath, category: .caches, matchPrecision: precision, reason: "匹配 Bundle ID 的缓存目录", reasonKey: "uninstall.artifact.cache_bundle_id")
            } else if Self.matchesSafeName(name, tokens: nameTokens, excludingOtherNames: otherDistinctAppNames) {
                appendCandidate(path: fullPath, category: .caches, matchPrecision: .appName, reason: "匹配应用名的缓存目录", reasonKey: "uninstall.artifact.cache_app_name")
            }
        }

        // 2. ~/Library/HTTPStorages
        scanDirectory(at: libraryURL.appendingPathComponent("HTTPStorages", isDirectory: true)) { name, fullPath in
            if let precision = Self.bundleMatchPrecision(
                name,
                bundleID: loweredBundleID,
                allowPlistSuffix: false,
                otherBundleIDs: otherDistinctBundleIDs
            ) {
                appendCandidate(path: fullPath, category: .caches, matchPrecision: precision, reason: "网络请求与 HTTP 缓存", reasonKey: "uninstall.artifact.http_storage")
            }
        }

        // 3. ~/Library/WebKit
        scanDirectory(at: libraryURL.appendingPathComponent("WebKit", isDirectory: true)) { name, fullPath in
            if let precision = Self.bundleMatchPrecision(
                name,
                bundleID: loweredBundleID,
                allowPlistSuffix: false,
                otherBundleIDs: otherDistinctBundleIDs
            ) {
                appendCandidate(path: fullPath, category: .caches, matchPrecision: precision, reason: "WebKit 网页渲染缓存", reasonKey: "uninstall.artifact.webkit")
            }
        }

        // 4. ~/Library/Saved Application State
        scanDirectory(at: libraryURL.appendingPathComponent("Saved Application State", isDirectory: true)) { name, fullPath in
            if name.lowercased() == loweredBundleID + ".savedstate" {
                appendCandidate(path: fullPath, category: .caches, matchPrecision: .exactBundleID, reason: "窗口恢复状态缓存", reasonKey: "uninstall.artifact.saved_state")
            }
        }

        // 5. ~/Library/Cookies
        scanDirectory(at: libraryURL.appendingPathComponent("Cookies", isDirectory: true)) { name, fullPath in
            let lowered = name.lowercased()
            if lowered == loweredBundleID + ".binarycookies" || lowered == loweredBundleID + ".cookies" {
                appendCandidate(path: fullPath, category: .caches, matchPrecision: .exactBundleID, reason: "应用 Cookie 缓存文件", reasonKey: "uninstall.artifact.cookies")
            }
        }

        // 6. ~/Library/Logs 与 DiagnosticReports
        let logsURL = libraryURL.appendingPathComponent("Logs", isDirectory: true)
        scanDirectory(at: logsURL) { name, fullPath in
            if let precision = Self.bundleMatchPrecision(
                name,
                bundleID: loweredBundleID,
                allowPlistSuffix: false,
                otherBundleIDs: otherDistinctBundleIDs
            ) {
                appendCandidate(path: fullPath, category: .logs, matchPrecision: precision, reason: "匹配 Bundle ID 的应用日志", reasonKey: "uninstall.artifact.logs_bundle_id")
            } else if Self.matchesSafeName(name, tokens: nameTokens, excludingOtherNames: otherDistinctAppNames) {
                appendCandidate(path: fullPath, category: .logs, matchPrecision: .appName, reason: "匹配应用名的运行日志", reasonKey: "uninstall.artifact.logs_app_name")
            }
        }
        scanDirectory(at: logsURL.appendingPathComponent("DiagnosticReports", isDirectory: true)) { name, fullPath in
            let lowered = name.lowercased()
            if nameTokens.contains(where: { !otherDistinctAppNames.contains($0) && (lowered.hasPrefix($0 + "-") || lowered.hasPrefix($0 + "_") || lowered.hasPrefix($0 + ".")) }) {
                appendCandidate(path: fullPath, category: .logs, matchPrecision: .appName, reason: "应用崩溃与诊断报告", reasonKey: "uninstall.artifact.diagnostic_reports")
            }
        }

        // 7. ~/Library/Preferences 与 ByHost
        let prefsURL = libraryURL.appendingPathComponent("Preferences", isDirectory: true)
        scanDirectory(at: prefsURL) { name, fullPath in
            if let precision = Self.bundleMatchPrecision(
                name,
                bundleID: loweredBundleID,
                allowPlistSuffix: true,
                otherBundleIDs: otherDistinctBundleIDs
            ) {
                appendCandidate(path: fullPath, category: .preferences, matchPrecision: precision, reason: "应用偏好设置文件", reasonKey: "uninstall.artifact.preferences")
            }
        }
        scanDirectory(at: prefsURL.appendingPathComponent("ByHost", isDirectory: true)) { name, fullPath in
            if let precision = Self.bundleMatchPrecision(
                name,
                bundleID: loweredBundleID,
                allowPlistSuffix: true,
                otherBundleIDs: otherDistinctBundleIDs
            ) {
                appendCandidate(path: fullPath, category: .preferences, matchPrecision: precision, reason: "本机专属偏好设置文件 (ByHost)", reasonKey: "uninstall.artifact.preferences_byhost")
            }
        }

        // 8. ~/Library/Application Support
        scanDirectory(at: libraryURL.appendingPathComponent("Application Support", isDirectory: true)) { name, fullPath in
            if let precision = Self.bundleMatchPrecision(
                name,
                bundleID: loweredBundleID,
                allowPlistSuffix: false,
                otherBundleIDs: otherDistinctBundleIDs
            ) {
                appendCandidate(path: fullPath, category: .applicationSupport, matchPrecision: precision, reason: "匹配 Bundle ID 的应用支持数据", reasonKey: "uninstall.artifact.app_support_bundle_id")
            } else if Self.matchesSafeName(name, tokens: nameTokens, excludingOtherNames: otherDistinctAppNames) {
                appendCandidate(path: fullPath, category: .applicationSupport, matchPrecision: .appName, reason: "匹配应用名的应用支持数据", reasonKey: "uninstall.artifact.app_support_app_name")
            }
        }

        // 9. ~/Library/Containers（名称精确匹配；仅对 UUID/非 BundleID 命名的容器回退读取 MCMMetadataIdentifier，避免每次点击解析数百个 plist）
        scanDirectory(at: libraryURL.appendingPathComponent("Containers", isDirectory: true)) { name, fullPath in
            if name.lowercased() == loweredBundleID {
                appendCandidate(
                    path: fullPath,
                    category: .containers,
                    matchPrecision: .exactBundleID,
                    reason: "应用沙盒容器",
                    reasonKey: "uninstall.artifact.container",
                    allowProtectedContainerCacheFallback: true
                )
            } else if !name.contains("."),
                      let metaID = Self.readContainerMetadataIdentifier(containerPath: fullPath),
                      metaID.lowercased() == loweredBundleID {
                appendCandidate(
                    path: fullPath,
                    category: .containers,
                    matchPrecision: .exactBundleID,
                    reason: "容器元数据 (MCMMetadataIdentifier) 精确归属",
                    reasonKey: "uninstall.artifact.container_metadata",
                    allowProtectedContainerCacheFallback: true
                )
            }
        }

        // 10. ~/Library/Application Scripts
        scanDirectory(at: libraryURL.appendingPathComponent("Application Scripts", isDirectory: true)) { name, fullPath in
            if let precision = Self.bundleMatchPrecision(
                name,
                bundleID: loweredBundleID,
                allowPlistSuffix: false,
                otherBundleIDs: otherDistinctBundleIDs
            ) {
                appendCandidate(path: fullPath, category: .containers, matchPrecision: precision, reason: "应用沙盒脚本目录", reasonKey: "uninstall.artifact.app_scripts")
            }
        }

        // 11. ~/Library/LaunchAgents
        scanDirectory(at: libraryURL.appendingPathComponent("LaunchAgents", isDirectory: true)) { name, fullPath in
            if let precision = Self.bundleMatchPrecision(
                name,
                bundleID: loweredBundleID,
                allowPlistSuffix: true,
                otherBundleIDs: otherDistinctBundleIDs
            ) {
                appendCandidate(path: fullPath, category: .launchAgents, matchPrecision: precision, reason: "用户级后台启动项配置", reasonKey: "uninstall.artifact.launch_agent")
            }
        }

        // 12. ~/Library/Group Containers（复用前面短路预扫到的匹配项 + 反向共享冲突检查）
        for entry in matchedGroupContainerEntries {
            let lowered = entry.name.lowercased()
            let sharedOwners = otherGroupOwners[lowered] ?? []
            let conflictReason: String?
            let conflictMessage: LocalizedMessage?
            if !sharedOwners.isEmpty {
                let joined = sharedOwners.joined(separator: ", ")
                let text = "与其他已安装应用共享组容器（\(joined)），已自动保留"
                conflictReason = text
                conflictMessage = LocalizedMessage(
                    key: "uninstall.conflict.shared_group_container",
                    arguments: [joined],
                    fallback: text
                )
            } else if !entry.exactGroup {
                // 未从签名 entitlements 明确读到该 Group ID，但名称包含 bundleID：仍按保守共享冲突阻断
                let text = "未取得签名组归属确认，按共享容器保守保留"
                conflictReason = text
                conflictMessage = LocalizedMessage(
                    key: "uninstall.conflict.unverified_group_container",
                    fallback: text
                )
            } else {
                conflictReason = nil
                conflictMessage = nil
            }
            appendCandidate(
                path: entry.fullPath,
                category: .groupContainers,
                matchPrecision: entry.exactGroup ? .exactBundleID : .prefixBundleID,
                reason: "应用签名声明的组容器 (\(entry.name))",
                reasonKey: "uninstall.artifact.group_container",
                reasonArgs: [entry.name],
                sharedReason: conflictReason,
                sharedMessage: conflictMessage,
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

    private enum ArtifactMatchPrecision {
        case exactBundleID
        case prefixBundleID
        case appName
    }

    /// 检查条目的 Bundle ID 归属精度，并优先避让归属其他已安装兄弟应用的精确目录/更长前缀（如 `com.example.editor.pro`）。
    private static func bundleMatchPrecision(
        _ entryName: String,
        bundleID: String,
        allowPlistSuffix: Bool,
        otherBundleIDs: Set<String>
    ) -> ArtifactMatchPrecision? {
        let lowered = entryName.lowercased()
        let stem: String
        if allowPlistSuffix {
            guard lowered.hasSuffix(".plist") else { return nil }
            stem = String(lowered.dropLast(".plist".count))
        } else {
            stem = lowered
        }

        // 优先核查是否精确或以更长前缀归属于另一款已安装应用（防止卸载主应用时误吞兄弟/Pro 版数据）
        for otherID in otherBundleIDs where otherID.count > bundleID.count {
            if stem == otherID || stem.hasPrefix(otherID + ".") {
                return nil
            }
        }
        if otherBundleIDs.contains(stem) {
            return nil
        }

        if stem == bundleID {
            return .exactBundleID
        }
        if stem.hasPrefix(bundleID + ".") {
            return .prefixBundleID
        }
        return nil
    }

    private static func matchesSafeName(
        _ entryName: String,
        tokens: Set<String>,
        excludingOtherNames: Set<String>
    ) -> Bool {
        guard !tokens.isEmpty else { return false }
        let lowered = entryName.lowercased()
        guard tokens.contains(lowered) else { return false }
        return !excludingOtherNames.contains(lowered)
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
