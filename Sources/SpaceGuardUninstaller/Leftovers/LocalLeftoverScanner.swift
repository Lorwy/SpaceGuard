import Darwin
import Foundation
import SpaceGuardCore
import SpaceGuardScanner

/// 孤儿残留条目的置信分级（明确回答“这是什么、为什么出现、是否推荐清理”）。
public enum LocalLeftoverConfidence: String, CaseIterable, Sendable, Hashable {
    /// 极高置信：在 `~/.Trash` 发现了同 Bundle ID 已删应用，或明确反向域名且本机无对应安装
    case high
    /// 疑似残留：按名称在已装应用与工具链白名单中均未匹配，默认不勾选，供用户核对或加入忽略名单
    case reviewNeeded

    /// 对应 `Localizable.xcstrings` 的置信标签键。
    public var labelKey: String { "leftovers.confidence.\(rawValue)" }
}

/// 单条孤儿残留文件或目录。
public struct LocalLeftoverItem: Identifiable, Sendable, Equatable, Hashable {
    public let id: String
    public let path: String
    public let displayName: String
    public let locationLabel: String
    public let locationMessage: LocalizedMessage
    public let groupKey: String
    public let groupDisplayName: String
    public let isDirectory: Bool
    public let identity: FileIdentity
    public let allocatedBytes: Int64?
    public let modifiedAt: Date?
    public let confidence: LocalLeftoverConfidence
    public let reason: String
    public let reasonMessage: LocalizedMessage
    public let foundMatchingAppInTrash: Bool
    /// 是否允许默认预勾选（安装目录覆盖不完整或非纯缓存的用户数据一律默认不选）。
    public let defaultSelected: Bool

    public init(
        path: String,
        displayName: String,
        locationLabel: String,
        locationMessage: LocalizedMessage? = nil,
        groupKey: String,
        groupDisplayName: String,
        isDirectory: Bool,
        identity: FileIdentity,
        allocatedBytes: Int64?,
        modifiedAt: Date?,
        confidence: LocalLeftoverConfidence,
        reason: String,
        reasonMessage: LocalizedMessage? = nil,
        foundMatchingAppInTrash: Bool,
        defaultSelected: Bool? = nil
    ) {
        self.id = path
        self.path = path
        self.displayName = displayName
        self.locationLabel = locationLabel
        self.locationMessage = locationMessage ?? .literal(locationLabel)
        self.groupKey = groupKey
        self.groupDisplayName = groupDisplayName
        self.isDirectory = isDirectory
        self.identity = identity
        self.allocatedBytes = allocatedBytes
        self.modifiedAt = modifiedAt
        self.confidence = confidence
        self.reason = reason
        self.reasonMessage = reasonMessage ?? .literal(reason)
        self.foundMatchingAppInTrash = foundMatchingAppInTrash
        self.defaultSelected = defaultSelected ?? (confidence == .high)
    }
}

/// 按疑似已卸载软件归组后的残留分组（方便用户整组判断是否清理或忽略）。
public struct LocalLeftoverGroup: Identifiable, Sendable, Equatable {
    public let id: String
    public let displayName: String
    public let confidence: LocalLeftoverConfidence
    public let foundMatchingAppInTrash: Bool
    public let items: [LocalLeftoverItem]

    public var totalKnownBytes: Int64 {
        items.reduce(0) { partial, item in
            guard let bytes = item.allocatedBytes, bytes > 0 else { return partial }
            let (next, overflow) = partial.addingReportingOverflow(bytes)
            return overflow ? Int64.max : next
        }
    }

    public init(
        id: String,
        displayName: String,
        confidence: LocalLeftoverConfidence,
        foundMatchingAppInTrash: Bool,
        items: [LocalLeftoverItem]
    ) {
        self.id = id
        self.displayName = displayName
        self.confidence = confidence
        self.foundMatchingAppInTrash = foundMatchingAppInTrash
        self.items = items
    }
}

/// 一次本机孤儿残留扫描汇总结果。
public struct LocalLeftoverScanResult: Sendable, Equatable {
    public let groups: [LocalLeftoverGroup]
    public let installedAppCount: Int
    public let trashedAppBundleIDs: Set<String>
    /// 已安装应用根目录扫描是否发生读取失败、截断或零有效根（此时严禁默认勾选任何残留）。
    public let hasIncompleteAppCoverage: Bool
    /// 缺失或读取失败的安装根目录技术摘要（兼容日志与测试断言）。
    public let coverageIssues: [String]
    /// 供界面展示的结构化多语言覆盖提示消息列表。
    public let coverageIssueMessages: [LocalizedMessage]
    /// 扫描阶段已观测并向用户告知的未核验 `.app` 物理身份与状态证据集合，供清理阶段比对是否新增或发生覆盖更新。
    public let unverifiedAppEvidence: Set<UnverifiedAppEvidence>
    /// 扫描阶段已观测的未核验 `.app` 路径集合（由 `unverifiedAppEvidence` 派生）。
    public var unverifiedAppPaths: Set<String> { Set(unverifiedAppEvidence.map(\.path)) }
    public let scannedAt: Date

    public init(
        groups: [LocalLeftoverGroup],
        installedAppCount: Int,
        trashedAppBundleIDs: Set<String>,
        hasIncompleteAppCoverage: Bool = false,
        coverageIssues: [String] = [],
        coverageIssueMessages: [LocalizedMessage] = [],
        unverifiedAppEvidence: Set<UnverifiedAppEvidence> = [],
        scannedAt: Date
    ) {
        self.groups = groups
        self.installedAppCount = installedAppCount
        self.trashedAppBundleIDs = trashedAppBundleIDs
        self.hasIncompleteAppCoverage = hasIncompleteAppCoverage
        self.coverageIssues = coverageIssues
        self.coverageIssueMessages = coverageIssueMessages
        self.unverifiedAppEvidence = unverifiedAppEvidence
        self.scannedAt = scannedAt
    }

    public var allItems: [LocalLeftoverItem] {
        groups.flatMap(\.items)
    }

    public var defaultSelectedIDs: Set<String> {
        Set(allItems.filter(\.defaultSelected).map(\.id))
    }

    public func updatingSizes(_ sizeMap: [String: Int64?]) -> LocalLeftoverScanResult {
        let updatedGroups = groups.map { group -> LocalLeftoverGroup in
            let updatedItems = group.items.map { item -> LocalLeftoverItem in
                guard let resolved = sizeMap[item.id] else { return item }
                return LocalLeftoverItem(
                    path: item.path,
                    displayName: item.displayName,
                    locationLabel: item.locationLabel,
                    locationMessage: item.locationMessage,
                    groupKey: item.groupKey,
                    groupDisplayName: item.groupDisplayName,
                    isDirectory: item.isDirectory,
                    identity: item.identity,
                    allocatedBytes: resolved,
                    modifiedAt: item.modifiedAt,
                    confidence: item.confidence,
                    reason: item.reason,
                    reasonMessage: item.reasonMessage,
                    foundMatchingAppInTrash: item.foundMatchingAppInTrash,
                    defaultSelected: item.defaultSelected
                )
            }
            return LocalLeftoverGroup(
                id: group.id,
                displayName: group.displayName,
                confidence: group.confidence,
                foundMatchingAppInTrash: group.foundMatchingAppInTrash,
                items: updatedItems
            )
        }
        return LocalLeftoverScanResult(
            groups: updatedGroups,
            installedAppCount: installedAppCount,
            trashedAppBundleIDs: trashedAppBundleIDs,
            hasIncompleteAppCoverage: hasIncompleteAppCoverage,
            coverageIssues: coverageIssues,
            coverageIssueMessages: coverageIssueMessages,
            unverifiedAppEvidence: unverifiedAppEvidence,
            scannedAt: scannedAt
        )
    }
}

/// SpaceGuard 1.0 本机软件残留（孤儿文件）扫描器：
/// - 专门解决“从 /Applications 直接把软件拖进废纸篓后，~/Library 里残留不知该不该删”的痛点；
/// - 交叉核对本机全部已安装应用（含系统应用与 CoreServices）、运行中进程、废纸篓内 `.app`、CLI 工具链白名单与 `HardcodedDenylist`；
/// - 全程只读、不跟随符号链接、遵循 TN3150 防云占位实体化。
public struct LocalLeftoverScanner: Sendable {
    /// 供单元测试核验本扫描器使用的全部 i18n Key 均已在 `Localizable.xcstrings` 中定义。
    public static var allLocalizationKeys: [String] {
        LocalLeftoverConfidence.allCases.map(\.labelKey) + [
            "leftovers.location.home_hidden",
            "leftovers.coverage.root_issue",
            "leftovers.coverage.truncated",
            "leftovers.coverage.unverified_apps",
            "leftovers.coverage.no_roots",
            "leftovers.reason.incomplete_coverage",
            "leftovers.reason.trash_hidden",
            "leftovers.reason.trash_match",
            "leftovers.reason.bundle_id_missing",
            "leftovers.reason.reverse_dns_missing",
            "leftovers.reason.home_hidden",
            "leftovers.reason.xdg_hidden",
            "leftovers.reason.library_hidden",
            "leftovers.reason.unmatched_name"
        ]
    }
    public let homeDirectory: URL
    public let applicationRoots: [URL]
    public let denylist: HardcodedDenylist

    /// 系统核心服务与常见 CLI/开发工具链白名单（无 `.app` 本体但绝不是软件残留）。
    private static let protectedNameAllowlist: Set<String> = [
        // Apple / macOS 系统与框架服务
        "apple", "addressbook", "animoji", "appstore", "assistant", "biome", "bird",
        "bluetooth", "callhistorydb", "callhistorytransactions", "cloudkit", "clouddocs",
        "coreservices", "coredata", "crashreporter", "cups", "dock", "familycircle", "fileprovider",
        "finder", "fontconfig", "geoservices", "icloud", "icdd", "imessage", "itunes", "keychains",
        "knowledge", "launchpad", "localized", "mail", "mediaanalysis", "messages", "metadata",
        "mobiledevice", "mobilesync", "passkit", "photos", "podcasts", "preferences",
        "preview", "quicklook", "safari", "screensaver", "security", "siri", "spotlight",
        "syncservices", "system", "timemachine", "trash", "trial", "ubiquity", "webkit", "windowserver",
        // 常见 CLI / 开发工具链 / 凭据 / Shell / AI Agent（由「开发环境」统一管理或属于核心配置）
        "homebrew", "brew", "cargo", "rustup", "rust", "node", "nodejs", "npm", "pnpm", "pnpm-store", "yarn",
        "bun", "deno", "nvm", "fnm", "volta", "python", "pip", "pipx", "uv", "poetry", "conda",
        "miniconda", "anaconda", "pyenv", "virtualenvs", "jupyter", "ipython", "matplotlib",
        "go", "golang", "gvm", "ruby", "rbenv", "rvm", "gem", "cocoapods", "pub-cache", "dartserver", "flutter",
        "gradle", "maven", "m2", "sbt", "ivy2", "java", "jdk", "jenv", "sdkman", "asdf", "mise", "android",
        "git", "github", "gh", "ssh", "gnupg", "gpg", "aws", "gcloud", "azure", "kube", "kubectl",
        "helm", "terraform", "terraform.d", "docker", "orbstack", "colima", "lima", "podman", "vagrant", "vagrant.d",
        "ffmpeg", "imagemagick", "sqlite", "postgres", "postgresql", "mysql", "redis", "mongodb",
        "ollama", "lmstudio", "huggingface", "modelscope", "pytorch", "torch", "keras", "tensorflow", "whisper",
        "codex", "claude", "gemini", "openai", "anthropic", "antigravity", "spaceguard", "qoder", "trae",
        "xcode", "developer", "swift", "swiftpm", "clang", "clangd", "llvm", "cmake", "ccache", "ninja", "bazel",
        "jetbrains", "vscode", "vscode-insiders", "code", "cursor", "windsurf", "zed", "neovim", "nvim", "vim",
        "tmux", "zsh", "oh-my-zsh", "zsh_sessions", "bash_sessions", "starship", "iterm2", "ghostty", "alacritty", "kitty",
        "config", "cache", "local", "ds_store", "cfusertextencoding", "fseventsd", "spotlight-v100", "temporaryitems",
        "ms-playwright", "puppeteer", "playwright", "lldb", "xauthority", "iceauthority"
    ]

    /// 常见合法反向域名前缀（用于识别高度明确的 macOS App Bundle ID）。
    private static let reverseDNSPrefixes: [String] = [
        "com.", "org.", "net.", "io.", "app.", "dev.", "co.", "me.", "ai.", "cn.", "jp.", "uk.", "de.", "fr.", "ch.", "tv.", "cc.", "im."
    ]

    /// 受系统或主流开发套件保护的反向域名前缀，永不误判为残留。
    private static let protectedBundlePrefixes: [String] = [
        "com.apple.",
        "group.com.apple.",
        "local.spaceguard.",
        "com.lorwy.spaceguard"
    ]

    public init(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        applicationRoots: [URL]? = nil,
        denylist: HardcodedDenylist? = nil
    ) {
        let resolvedHome = Self.canonicalURL(homeDirectory)
        self.homeDirectory = resolvedHome
        let rawRoots = applicationRoots ?? ([
            URL(fileURLWithPath: "/Applications", isDirectory: true),
            resolvedHome.appendingPathComponent("Applications", isDirectory: true),
            URL(fileURLWithPath: "/System/Applications", isDirectory: true),
            URL(fileURLWithPath: "/System/Applications/Utilities", isDirectory: true),
            URL(fileURLWithPath: "/System/Library/CoreServices", isDirectory: true)
        ] + LocalInstalledAppCatalog.defaultExternalApplicationRoots(homeDirectory: resolvedHome))
        self.applicationRoots = rawRoots.map { Self.canonicalURL($0) }
        self.denylist = denylist ?? HardcodedDenylist(homeDirectory: resolvedHome.path)
    }

    private static func canonicalURL(_ url: URL) -> URL {
        if let ptr = Darwin.realpath(url.path, nil) {
            defer { free(ptr) }
            return URL(fileURLWithPath: String(cString: ptr), isDirectory: true)
        }
        return url.standardizedFileURL
    }

    /// 扫描本机 `~/Library` 中的孤儿应用残留。
    /// - Parameters:
    ///   - runningBundleIDs: 当前正在运行的进程 Bundle ID 集合（运行中的应用绝不判为残留）。
    ///   - ignoredKeys: 用户已加入忽略名单的 groupKey 或路径集合。
    ///   - includeSizes: 传 `false` 可毫秒级先返回清单，由上层并发补齐真实体积。
    public func scan(
        runningBundleIDs: Set<String> = [],
        ignoredKeys: Set<String> = [],
        includeSizes: Bool = true
    ) -> LocalLeftoverScanResult {
        // 1. 收集本机全部已安装应用的 Bundle ID 与名称集合，同时严格评估应用目录覆盖完整度
        let installedSnapshot = LocalInstalledAppCatalog(roots: applicationRoots).scan()
        var coverageIssues: [String] = []
        var coverageIssueMessages: [LocalizedMessage] = []
        for issue in installedSnapshot.rootIssues {
            coverageIssues.append("\(issue.rootPath) (\(issue.reason))")
            coverageIssueMessages.append(
                LocalizedMessage(
                    key: "leftovers.coverage.root_issue",
                    arguments: [issue.rootPath],
                    fallback: "目录 \(issue.rootPath) 无法完整读取"
                )
            )
        }
        if installedSnapshot.wasTruncated {
            coverageIssues.append("application-catalog-truncated")
            coverageIssueMessages.append(
                LocalizedMessage(
                    key: "leftovers.coverage.truncated",
                    fallback: "部分应用目录超过单目录扫描上限"
                )
            )
        }
        if installedSnapshot.hasUnverifiedSkips {
            let unverified = installedSnapshot.unverifiedSkippedCount
            coverageIssues.append("application-catalog-unverified-skips:\(unverified)")
            coverageIssueMessages.append(
                LocalizedMessage(
                    key: "leftovers.coverage.unverified_apps",
                    arguments: ["\(unverified)"],
                    fallback: "有 \(unverified) 个非标准或无法读取的应用包未能核验身份，已取消自动勾选"
                )
            )
        }
        if installedSnapshot.scannedRoots.isEmpty {
            coverageIssues.append("no-valid-application-root")
            coverageIssueMessages.append(
                LocalizedMessage(
                    key: "leftovers.coverage.no_roots",
                    fallback: "未检测到可读取的应用程序安装目录"
                )
            )
        }
        let hasIncompleteAppCoverage = !coverageIssues.isEmpty

        var installedBundleIDs = Set<String>()
        var installedNames = Set<String>()
        var installedCompactNames = Set<String>()
        for aliasName in installedSnapshot.skippedAliasNames {
            let lowered = aliasName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if lowered.count >= 2 {
                installedNames.insert(lowered)
                let compact = Self.compactAlphaNumeric(lowered)
                if compact.count >= 3 { installedCompactNames.insert(compact) }
            }
        }
        for unverifiedPath in installedSnapshot.unverifiedSkippedPaths {
            let lowered = URL(fileURLWithPath: unverifiedPath).deletingPathExtension().lastPathComponent
                .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if lowered.count >= 2 {
                installedNames.insert(lowered)
                let compact = Self.compactAlphaNumeric(lowered)
                if compact.count >= 3 { installedCompactNames.insert(compact) }
            }
        }
        for app in installedSnapshot.apps {
            let bid = app.info.bundleID.lowercased()
            if !bid.isEmpty {
                installedBundleIDs.insert(bid)
            }
            let name = app.info.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if name.count >= 2 {
                installedNames.insert(name)
                let compact = Self.compactAlphaNumeric(name)
                if compact.count >= 3 { installedCompactNames.insert(compact) }
            }
            let folderBase = URL(fileURLWithPath: app.path).deletingPathExtension().lastPathComponent.lowercased()
            if folderBase.count >= 2 {
                installedNames.insert(folderBase)
                let compact = Self.compactAlphaNumeric(folderBase)
                if compact.count >= 3 { installedCompactNames.insert(compact) }
            }
        }
        for bid in runningBundleIDs where !bid.isEmpty {
            installedBundleIDs.insert(bid.lowercased())
        }

        // 2. 只读探测 ~/.Trash 中当前躺着的 .app（用户刚拖入废纸篓的应用 -> 极高置信残留线索！）
        let trashURL = homeDirectory.appendingPathComponent(".Trash", isDirectory: true)
        let trashedApps = LocalInstalledAppCatalog(roots: [trashURL]).scan().apps
        var trashedBundleIDs = Set<String>()
        var trashedNames = Set<String>()
        var trashedCompactNames = Set<String>()
        for trashed in trashedApps {
            let bid = trashed.info.bundleID.lowercased()
            if !bid.isEmpty && !installedBundleIDs.contains(bid) {
                trashedBundleIDs.insert(bid)
            }
            let name = trashed.info.name.lowercased()
            if name.count >= 3 && !installedNames.contains(name) {
                trashedNames.insert(name)
                let compact = Self.compactAlphaNumeric(name)
                if compact.count >= 3 && !installedCompactNames.contains(compact) {
                    trashedCompactNames.insert(compact)
                }
            }
            let folderBase = URL(fileURLWithPath: trashed.path).deletingPathExtension().lastPathComponent.lowercased()
            if folderBase.count >= 3 && !installedNames.contains(folderBase) {
                trashedNames.insert(folderBase)
                let compact = Self.compactAlphaNumeric(folderBase)
                if compact.count >= 3 && !installedCompactNames.contains(compact) {
                    trashedCompactNames.insert(compact)
                }
            }
        }

        let normalizedIgnored = Set(ignoredKeys.map { $0.lowercased() })
        let libraryURL = homeDirectory.appendingPathComponent("Library", isDirectory: true)

        struct ScanLocation {
            let directoryURL: URL
            let label: String
            let locationKey: String?
            let onlyPlist: Bool
            let onlyHiddenDirectories: Bool
            let includeHidden: Bool
            let stripSuffix: String?
            let strongBundleLocation: Bool
            /// 仅纯可再生缓存目录在覆盖完整时允许按反向域名自动预选；用户配置/支持/容器目录绝不因反向域名自动预选。
            let isPureRegenerableCache: Bool
            let isGroupContainer: Bool

            var message: LocalizedMessage {
                if let locationKey {
                    return LocalizedMessage(key: locationKey, fallback: label)
                }
                return .literal(label)
            }
        }

        let locations: [ScanLocation] = [
            ScanLocation(directoryURL: libraryURL.appendingPathComponent("Caches", isDirectory: true), label: "Caches", locationKey: nil, onlyPlist: false, onlyHiddenDirectories: false, includeHidden: true, stripSuffix: nil, strongBundleLocation: true, isPureRegenerableCache: true, isGroupContainer: false),
            ScanLocation(directoryURL: libraryURL.appendingPathComponent("HTTPStorages", isDirectory: true), label: "HTTPStorages", locationKey: nil, onlyPlist: false, onlyHiddenDirectories: false, includeHidden: false, stripSuffix: nil, strongBundleLocation: true, isPureRegenerableCache: true, isGroupContainer: false),
            ScanLocation(directoryURL: libraryURL.appendingPathComponent("WebKit", isDirectory: true), label: "WebKit", locationKey: nil, onlyPlist: false, onlyHiddenDirectories: false, includeHidden: false, stripSuffix: nil, strongBundleLocation: true, isPureRegenerableCache: true, isGroupContainer: false),
            ScanLocation(directoryURL: libraryURL.appendingPathComponent("Saved Application State", isDirectory: true), label: "Saved State", locationKey: nil, onlyPlist: false, onlyHiddenDirectories: false, includeHidden: false, stripSuffix: ".savedstate", strongBundleLocation: true, isPureRegenerableCache: true, isGroupContainer: false),
            ScanLocation(directoryURL: libraryURL.appendingPathComponent("Containers", isDirectory: true), label: "Containers", locationKey: nil, onlyPlist: false, onlyHiddenDirectories: false, includeHidden: false, stripSuffix: nil, strongBundleLocation: true, isPureRegenerableCache: false, isGroupContainer: false),
            ScanLocation(directoryURL: libraryURL.appendingPathComponent("Group Containers", isDirectory: true), label: "Group Containers", locationKey: nil, onlyPlist: false, onlyHiddenDirectories: false, includeHidden: false, stripSuffix: nil, strongBundleLocation: true, isPureRegenerableCache: false, isGroupContainer: true),
            ScanLocation(directoryURL: libraryURL.appendingPathComponent("Application Scripts", isDirectory: true), label: "App Scripts", locationKey: nil, onlyPlist: false, onlyHiddenDirectories: false, includeHidden: false, stripSuffix: nil, strongBundleLocation: true, isPureRegenerableCache: false, isGroupContainer: false),
            ScanLocation(directoryURL: libraryURL.appendingPathComponent("Preferences", isDirectory: true), label: "Preferences", locationKey: nil, onlyPlist: true, onlyHiddenDirectories: false, includeHidden: false, stripSuffix: ".plist", strongBundleLocation: true, isPureRegenerableCache: false, isGroupContainer: false),
            ScanLocation(directoryURL: libraryURL.appendingPathComponent("Application Support", isDirectory: true), label: "Application Support", locationKey: nil, onlyPlist: false, onlyHiddenDirectories: false, includeHidden: true, stripSuffix: nil, strongBundleLocation: false, isPureRegenerableCache: false, isGroupContainer: false),
            ScanLocation(directoryURL: libraryURL.appendingPathComponent("Logs", isDirectory: true), label: "Logs", locationKey: nil, onlyPlist: false, onlyHiddenDirectories: false, includeHidden: false, stripSuffix: nil, strongBundleLocation: false, isPureRegenerableCache: false, isGroupContainer: false),
            ScanLocation(directoryURL: libraryURL.appendingPathComponent("LaunchAgents", isDirectory: true), label: "LaunchAgents", locationKey: nil, onlyPlist: true, onlyHiddenDirectories: false, includeHidden: false, stripSuffix: ".plist", strongBundleLocation: true, isPureRegenerableCache: false, isGroupContainer: false),
            // 家目录顶层 .xxx 隐藏目录（常见跨平台/旧软件残留）
            ScanLocation(directoryURL: homeDirectory, label: "~ 隐藏目录", locationKey: "leftovers.location.home_hidden", onlyPlist: false, onlyHiddenDirectories: true, includeHidden: true, stripSuffix: nil, strongBundleLocation: false, isPureRegenerableCache: false, isGroupContainer: false),
            // XDG 隐藏配置/缓存目录（~/.config, ~/.cache, ~/.local/share）
            ScanLocation(directoryURL: homeDirectory.appendingPathComponent(".config", isDirectory: true), label: "~/.config", locationKey: nil, onlyPlist: false, onlyHiddenDirectories: false, includeHidden: true, stripSuffix: nil, strongBundleLocation: false, isPureRegenerableCache: false, isGroupContainer: false),
            ScanLocation(directoryURL: homeDirectory.appendingPathComponent(".cache", isDirectory: true), label: "~/.cache", locationKey: nil, onlyPlist: false, onlyHiddenDirectories: false, includeHidden: true, stripSuffix: nil, strongBundleLocation: false, isPureRegenerableCache: false, isGroupContainer: false),
            ScanLocation(directoryURL: homeDirectory.appendingPathComponent(".local/share", isDirectory: true), label: "~/.local/share", locationKey: nil, onlyPlist: false, onlyHiddenDirectories: false, includeHidden: true, stripSuffix: nil, strongBundleLocation: false, isPureRegenerableCache: false, isGroupContainer: false)
        ]

        var itemsByGroup: [String: [LocalLeftoverItem]] = [:]
        var seenIdentities = Set<FileIdentity>()

        for loc in locations {
            if Task.isCancelled { break }
            LeftoverDirectoryEnumerator.enumerateShallow(at: loc.directoryURL, includeHidden: loc.includeHidden) { name, fullPath in
                if Task.isCancelled { return }
                let loweredName = name.lowercased()
                // 跳过 AppleDouble 元数据文件（._*）以及系统隐藏杂项
                if loweredName.hasPrefix("._") || loweredName == ".ds_store" || loweredName == ".localized" {
                    return
                }
                if loc.onlyHiddenDirectories && !name.hasPrefix(".") {
                    return
                }
                if loc.onlyPlist && !loweredName.hasSuffix(".plist") { return }

                // 去掉标准后缀与前导点/Group Container 前缀，得到用于比对的核心标识符
                var stem: String
                if let suffix = loc.stripSuffix, loweredName.hasSuffix(suffix) {
                    stem = String(name.dropLast(suffix.count))
                } else {
                    stem = name
                }
                let isHiddenEntry = name.hasPrefix(".")
                if isHiddenEntry {
                    stem = String(stem.drop(while: { $0 == "." }))
                }
                if loc.isGroupContainer {
                    stem = Self.stripGroupContainerPrefix(stem)
                }
                let loweredStem = stem.lowercased()
                guard loweredStem.count >= 2 else { return }
                // 非隐藏目录保留 3 字符下限避免短名噪声；家目录 .xxx 隐藏目录允许 2 字符以上（如 .qq / .wx）
                if !isHiddenEntry && loweredStem.count < 3 { return }

                // 排除忽略名单（同时支持原名与去点名）
                if normalizedIgnored.contains(loweredStem)
                    || normalizedIgnored.contains(loweredName)
                    || normalizedIgnored.contains(fullPath.lowercased()) {
                    return
                }

                // 排除系统/开发工具链白名单
                if Self.isProtectedOrSystem(loweredStem) { return }

                // 核验是否命中硬编码 Denylist 与文件类型
                var info = stat()
                guard Darwin.lstat(fullPath, &info) == 0 else { return }
                guard (info.st_flags & UInt32(SF_DATALESS)) == 0 else { return }
                let kind = info.st_mode & S_IFMT
                if loc.onlyHiddenDirectories {
                    // 家目录顶层只收隐藏目录（跳过 .zshrc / .gitconfig / .bash_history 等单文件 dotfiles）
                    guard kind == S_IFDIR else { return }
                } else {
                    guard kind == S_IFDIR || kind == S_IFREG else { return }
                }
                let isDir = (kind == S_IFDIR)
                guard denylist.match(path: fullPath, isDirectory: isDir) == nil else { return }

                // 对 Group Containers 仅接受含明确反向域名或废纸篓匹配的目录，避免误伤无法识别的纯 TeamID 容器
                let isReverseDNS = Self.looksLikeReverseDNS(loweredStem)
                if loc.isGroupContainer && !isReverseDNS {
                    return
                }

                // 判断是否已匹配到本机仍已安装的应用（含精确匹配、Bundle ID 子前缀或去符号归一化名）
                if Self.matchesInstalledApp(
                    loweredStem: loweredStem,
                    installedBundleIDs: installedBundleIDs,
                    installedNames: installedNames,
                    installedCompactNames: installedCompactNames
                ) {
                    return
                }

                let compactStem = Self.compactAlphaNumeric(loweredStem)
                let matchedTrashed = trashedBundleIDs.contains(where: {
                    loweredStem == $0 || loweredStem.hasPrefix($0 + ".")
                }) || trashedNames.contains(loweredStem)
                    || (compactStem.count >= 3 && trashedCompactNames.contains(compactStem))

                // 对 Preferences / LaunchAgents 仅接受明确反向域名，避免误伤通用 plist
                if loc.onlyPlist && !isReverseDNS && !matchedTrashed {
                    return
                }

                // 归组键：把 com.foo.bar.ShipIt / com.foo.bar.helper 合并到相近组或自身 stem
                let groupKey = Self.canonicalGroupKey(from: loweredStem, isReverseDNS: isReverseDNS)
                if normalizedIgnored.contains(groupKey) { return }

                let identity = FileIdentity(
                    volumeID: UInt64(UInt32(bitPattern: info.st_dev)),
                    fileID: UInt64(info.st_ino)
                )
                guard seenIdentities.insert(identity).inserted else { return }

                let confidence: LocalLeftoverConfidence
                let reason: String
                let reasonMessage: LocalizedMessage
                let shouldDefaultSelect: Bool
                if hasIncompleteAppCoverage {
                    // 应用安装目录存在读取失败、截断或零有效根：绝不能凭“未查到”推断为已卸载，一律降级为待核实且不预选
                    confidence = .reviewNeeded
                    shouldDefaultSelect = false
                    reason = "应用安装目录扫描覆盖不完整，已降级为待核实（未自动勾选）"
                    reasonMessage = LocalizedMessage(key: "leftovers.reason.incomplete_coverage", fallback: reason)
                } else if matchedTrashed {
                    confidence = .high
                    shouldDefaultSelect = true
                    if loc.onlyHiddenDirectories {
                        reason = "在废纸篓中发现了对应已删除应用，该家目录隐藏目录 (\(name)) 极可能为直接拖入废纸篓留下的残留"
                        reasonMessage = LocalizedMessage(key: "leftovers.reason.trash_hidden", arguments: [name], fallback: reason)
                    } else {
                        reason = "在废纸篓中发现了对应已删除应用，极可能为直接拖入废纸篓留下的残留"
                        reasonMessage = LocalizedMessage(key: "leftovers.reason.trash_match", fallback: reason)
                    }
                } else if isReverseDNS && loc.strongBundleLocation && loc.isPureRegenerableCache {
                    confidence = .high
                    shouldDefaultSelect = true
                    reason = "明确应用标识符 (\(stem)) 的可再生缓存，本机所有应用目录与运行进程均未找到对应软件"
                    reasonMessage = LocalizedMessage(key: "leftovers.reason.bundle_id_missing", arguments: [stem], fallback: reason)
                } else if isReverseDNS && loc.strongBundleLocation {
                    // 用户偏好/容器/启动项等非纯缓存：即使反向域名未命中安装目录，也仅归为待核实且默认不预选
                    confidence = .reviewNeeded
                    shouldDefaultSelect = false
                    reason = "匹配反向域名配置或容器 (\(stem))，未在当前扫描范围找到对应软件；请核对是否仍需保留"
                    reasonMessage = LocalizedMessage(key: "leftovers.reason.reverse_dns_missing", arguments: [stem], fallback: reason)
                } else if isReverseDNS {
                    confidence = .reviewNeeded
                    shouldDefaultSelect = false
                    reason = "匹配反向域名应用目录 (\(stem))，本机已无对应安装副本（用户数据默认不预选，请自行核对）"
                    reasonMessage = LocalizedMessage(key: "leftovers.reason.reverse_dns_missing", arguments: [stem], fallback: reason)
                } else if loc.onlyHiddenDirectories {
                    confidence = .reviewNeeded
                    shouldDefaultSelect = false
                    reason = "家目录隐藏目录 (\(name))，未匹配本机已安装应用与常见工具链；请核对是否为旧软件残留，仍在使用的可点「忽略」"
                    reasonMessage = LocalizedMessage(key: "leftovers.reason.home_hidden", arguments: [name], fallback: reason)
                } else if loc.label.hasPrefix("~/.") {
                    confidence = .reviewNeeded
                    shouldDefaultSelect = false
                    reason = "位于 \(loc.label) 下的隐藏配置/缓存目录，未匹配本机已安装应用；请核对是否属于已卸载软件或命令行工具"
                    reasonMessage = LocalizedMessage(key: "leftovers.reason.xdg_hidden", arguments: [loc.label], fallback: reason)
                } else if isHiddenEntry {
                    confidence = .reviewNeeded
                    shouldDefaultSelect = false
                    reason = "位于 \(loc.label) 下的隐藏目录 (\(name))，未匹配本机已安装应用；请核对是否为旧软件残留"
                    reasonMessage = LocalizedMessage(key: "leftovers.reason.library_hidden", arguments: [loc.label, name], fallback: reason)
                } else {
                    confidence = .reviewNeeded
                    shouldDefaultSelect = false
                    reason = "未在本机应用列表中找到同名软件；请确认是否为独立工具、插件或旧软件残留"
                    reasonMessage = LocalizedMessage(key: "leftovers.reason.unmatched_name", fallback: reason)
                }

                let allocatedBytes: Int64?
                if includeSizes {
                    allocatedBytes = BurstVolumeScanner.fastAllocatedBytes(atPath: fullPath)
                } else if !isDir {
                    let (bytes, overflow) = Int64(info.st_blocks).multipliedReportingOverflow(by: 512)
                    allocatedBytes = overflow || bytes < 0 ? nil : bytes
                } else {
                    allocatedBytes = nil
                }

                let modDate = Date(
                    timeIntervalSince1970: Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9
                )

                let prettyFallback = loc.onlyHiddenDirectories ? name : stem
                let item = LocalLeftoverItem(
                    path: fullPath,
                    displayName: name,
                    locationLabel: loc.label,
                    locationMessage: loc.message,
                    groupKey: groupKey,
                    groupDisplayName: Self.prettyGroupName(for: groupKey, fallback: prettyFallback),
                    isDirectory: isDir,
                    identity: identity,
                    allocatedBytes: allocatedBytes,
                    modifiedAt: modDate,
                    confidence: confidence,
                    reason: reason,
                    reasonMessage: reasonMessage,
                    foundMatchingAppInTrash: matchedTrashed,
                    defaultSelected: shouldDefaultSelect
                )
                itemsByGroup[groupKey, default: []].append(item)
            }
        }

        // 组装分组并排序：废纸篓命中优先 -> 高置信优先 -> 占用大优先 -> 条目多优先
        var groups: [LocalLeftoverGroup] = itemsByGroup.map { key, list in
            let sortedItems = list.sorted { lhs, rhs in
                let lSize = lhs.allocatedBytes ?? -1
                let rSize = rhs.allocatedBytes ?? -1
                if lSize != rSize { return lSize > rSize }
                return lhs.path.utf8.lexicographicallyPrecedes(rhs.path.utf8)
            }
            let hasHigh = sortedItems.contains { $0.confidence == .high }
            let hasTrashMatch = sortedItems.contains(where: \.foundMatchingAppInTrash)
            let display = sortedItems.first?.groupDisplayName ?? key
            return LocalLeftoverGroup(
                id: key,
                displayName: display,
                confidence: hasHigh ? .high : .reviewNeeded,
                foundMatchingAppInTrash: hasTrashMatch,
                items: sortedItems
            )
        }

        groups.sort { lhs, rhs in
            if lhs.foundMatchingAppInTrash != rhs.foundMatchingAppInTrash {
                return lhs.foundMatchingAppInTrash
            }
            if lhs.confidence != rhs.confidence {
                return lhs.confidence == .high
            }
            if lhs.totalKnownBytes != rhs.totalKnownBytes {
                return lhs.totalKnownBytes > rhs.totalKnownBytes
            }
            if lhs.items.count != rhs.items.count {
                return lhs.items.count > rhs.items.count
            }
            return lhs.displayName.localizedStandardCompare(rhs.displayName) == .orderedAscending
        }

        return LocalLeftoverScanResult(
            groups: groups,
            installedAppCount: installedSnapshot.apps.count,
            trashedAppBundleIDs: trashedBundleIDs,
            hasIncompleteAppCoverage: hasIncompleteAppCoverage,
            coverageIssues: coverageIssues,
            coverageIssueMessages: coverageIssueMessages,
            unverifiedAppEvidence: installedSnapshot.unverifiedSkippedEvidence,
            scannedAt: Date()
        )
    }

    // MARK: - 辅助识别逻辑

    private static func isProtectedOrSystem(_ loweredStem: String) -> Bool {
        if protectedNameAllowlist.contains(loweredStem) { return true }
        if protectedBundlePrefixes.contains(where: { loweredStem.hasPrefix($0) }) { return true }
        // 忽略明显的系统辅助目录与缓存
        if loweredStem.hasPrefix("apple.") || loweredStem.hasPrefix("com.apple") { return true }
        // 忽略单段中包含明确 CLI/工具链关键词的目录（如 python3.12、node-gyp 等）
        let cliPrefixes = ["python", "homebrew", "rustup", "cargo", "conda", "anaconda", "miniconda", "node", "npm", "pnpm", "yarn", "pip", "uv-", "docker", "orbstack", "jetbrains", "claude", "codex", "gemini", "ollama", "huggingface", "ffmpeg"]
        if cliPrefixes.contains(where: { loweredStem == $0 || loweredStem.hasPrefix($0 + "-") || loweredStem.hasPrefix($0 + "_") || loweredStem.hasPrefix($0 + ".") }) {
            return true
        }
        return false
    }

    private static func matchesInstalledApp(
        loweredStem: String,
        installedBundleIDs: Set<String>,
        installedNames: Set<String>,
        installedCompactNames: Set<String>
    ) -> Bool {
        if installedBundleIDs.contains(loweredStem) || installedNames.contains(loweredStem) {
            return true
        }
        let compact = compactAlphaNumeric(loweredStem)
        if compact.count >= 3 && installedCompactNames.contains(compact) {
            return true
        }
        // 检查是否为已安装应用的子组件/辅助进程（如 com.foo.app.ShipIt / com.foo.app.helper）
        for bid in installedBundleIDs {
            if loweredStem.hasPrefix(bid + ".") || bid.hasPrefix(loweredStem + ".") {
                return true
            }
        }
        // 对于反向域名，如果最后一段与某个已装应用名称完全一致，保守视为仍在使用，避免误杀
        if looksLikeReverseDNS(loweredStem),
           let lastSegment = loweredStem.split(separator: ".").last.map(String.init),
           lastSegment.count >= 4,
           installedNames.contains(lastSegment) {
            return true
        }
        return false
    }

    private static func compactAlphaNumeric(_ raw: String) -> String {
        String(raw.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
    }

    private static func stripGroupContainerPrefix(_ raw: String) -> String {
        if raw.lowercased().hasPrefix("group.") {
            return String(raw.dropFirst(6))
        }
        // 典型 macOS App Group 目录形如 `ABCD1234EF.com.vendor.app`（10 位 TeamID + 点）
        if let dotIdx = raw.firstIndex(of: ".") {
            let prefix = raw[..<dotIdx]
            if prefix.count == 10 && prefix.allSatisfy({ $0.isASCII && ($0.isUppercase || $0.isNumber) }) {
                return String(raw[raw.index(after: dotIdx)...])
            }
        }
        return raw
    }

    private static func looksLikeReverseDNS(_ lowered: String) -> Bool {
        guard reverseDNSPrefixes.contains(where: { lowered.hasPrefix($0) }) else { return false }
        let parts = lowered.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count >= 3 && parts.allSatisfy { !$0.isEmpty }
    }

    private static func canonicalGroupKey(from loweredStem: String, isReverseDNS: Bool) -> String {
        guard isReverseDNS else { return loweredStem }
        let parts = loweredStem.split(separator: ".").map(String.init)
        // 把类似 com.vendor.app.ShipIt / com.vendor.app.helper 归到前三段 com.vendor.app
        if parts.count >= 4 {
            let tail = parts[3]
            let helperSuffixes: Set<String> = ["helper", "shipit", "updater", "agent", "daemon", "launcher", "renderer", "gpu", "plugin", "service", "mac", "macos", "desktop"]
            if helperSuffixes.contains(tail) {
                return parts.prefix(3).joined(separator: ".")
            }
        }
        return loweredStem
    }

    private static func prettyGroupName(for groupKey: String, fallback: String) -> String {
        if looksLikeReverseDNS(groupKey) {
            return groupKey
        }
        return fallback
    }
}

/// 供本模块只读浅层目录枚举复用的安全工具（O_NOFOLLOW + TN3150 防云占位实体化）。
enum LeftoverDirectoryEnumerator {
    static func enumerateShallow(
        at directoryURL: URL,
        includeHidden: Bool = false,
        visitor: (_ name: String, _ fullPath: String) -> Void
    ) {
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

            var count = 0
            while !Task.isCancelled && count < 8192 {
                errno = 0
                guard let entry = Darwin.readdir(stream) else { break }
                let name = withUnsafeBytes(of: entry.pointee.d_name) {
                    String(decoding: $0.prefix(Int(entry.pointee.d_namlen)), as: UTF8.self)
                }
                if name == "." || name == ".." { continue }
                if !includeHidden && name.hasPrefix(".") { continue }
                count += 1
                visitor(name, dirPath + "/" + name)
            }
        }
    }
}
