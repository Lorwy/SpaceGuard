import Darwin
import Foundation
import SpaceGuardCore

/// 存量空间释放的分类枚举。
public enum ReclaimCategory: String, CaseIterable, Sendable, Hashable, Identifiable {
    /// Xcode 派生数据、模拟器缓存、包管理器与开发构建缓存
    case buildAndDevCache
    /// 第三方应用缓存与系统临时目录
    case appAndTempCache
    /// 应用日志与系统崩溃诊断报告
    case logsAndDiagnostics
    /// 下载目录中残留的安装包与磁盘镜像（.dmg / .pkg / .iso 等）
    case downloadsInstallers

    public var id: String { rawValue }
}

/// 存量清理项的安全分级。
public enum ReclaimSafetyLevel: String, Sendable, Hashable {
    /// 可放心清理（缓存、日志、可重建编译产物），默认勾选
    case safeRecommended
    /// 需用户自行核对（如 Xcode Archives、本地 AI 模型缓存、下载安装包），默认不勾选
    case reviewRequired
}

/// 单条分类可释放空间候选条目。
public struct ReclaimCandidateItem: Identifiable, Sendable, Equatable {
    public let id: String
    public let category: ReclaimCategory
    public let safety: ReclaimSafetyLevel
    public let displayName: String
    public let englishDisplayName: String?
    public let path: String
    public let reason: String
    public let englishReason: String?
    public let identity: FileIdentity
    public let isDirectory: Bool
    public let allocatedBytes: Int64
    public let modifiedAt: Date?

    public func localizedDisplayName(isEnglish: Bool) -> String {
        isEnglish ? (englishDisplayName ?? displayName) : displayName
    }

    public func localizedReason(isEnglish: Bool) -> String {
        isEnglish ? (englishReason ?? reason) : reason
    }

    public init(
        id: String,
        category: ReclaimCategory,
        safety: ReclaimSafetyLevel,
        displayName: String,
        englishDisplayName: String? = nil,
        path: String,
        reason: String,
        englishReason: String? = nil,
        identity: FileIdentity,
        isDirectory: Bool,
        allocatedBytes: Int64,
        modifiedAt: Date?
    ) {
        self.id = id
        self.category = category
        self.safety = safety
        self.displayName = displayName
        self.englishDisplayName = englishDisplayName
        self.path = path
        self.reason = reason
        self.englishReason = englishReason
        self.identity = identity
        self.isDirectory = isDirectory
        self.allocatedBytes = allocatedBytes
        self.modifiedAt = modifiedAt
    }
}

/// 单个超过阈值的大文件条目。
public struct LargeFileItem: Identifiable, Sendable, Equatable {
    public let id: String
    public let name: String
    public let path: String
    public let parentDirectory: String
    public let fileExtension: String
    public let identity: FileIdentity
    public let allocatedBytes: Int64
    public let modifiedAt: Date?

    public init(
        id: String,
        name: String,
        path: String,
        parentDirectory: String,
        fileExtension: String,
        identity: FileIdentity,
        allocatedBytes: Int64,
        modifiedAt: Date?
    ) {
        self.id = id
        self.name = name
        self.path = path
        self.parentDirectory = parentDirectory
        self.fileExtension = fileExtension
        self.identity = identity
        self.allocatedBytes = allocatedBytes
        self.modifiedAt = modifiedAt
    }
}

/// 直属非目录普通文件合计占比高的大目录条目：
/// 专门捕捉“单文件未必很大，但直属零散普通文件合起来占用巨大”的目录，避免把只装子目录的顶层壳目录排在前面。
public struct FileHeavyDirectoryItem: Identifiable, Sendable, Equatable {
    public let id: String
    public let name: String
    public let path: String
    public let identity: FileIdentity
    /// 该目录直接包含的非目录普通文件总物理大小（不含子目录）
    public let directFileBytes: Int64
    /// 该目录直接包含的非目录普通文件数量
    public let directFileCount: Int
    /// 该目录直接包含的子目录数量（`0` 表示纯叶目录）
    public let subdirectoryCount: Int
    /// 该目录含所有子目录的总物理大小
    public let totalSubtreeBytes: Int64
    /// 直属文件占该目录总物理大小的比例（`0.0 ... 1.0`）
    public let directFileRatio: Double
    public let modifiedAt: Date?

    public var isLeafDirectory: Bool {
        subdirectoryCount == 0
    }

    public init(
        id: String,
        name: String,
        path: String,
        identity: FileIdentity,
        directFileBytes: Int64,
        directFileCount: Int,
        subdirectoryCount: Int,
        totalSubtreeBytes: Int64,
        directFileRatio: Double,
        modifiedAt: Date?
    ) {
        self.id = id
        self.name = name
        self.path = path
        self.identity = identity
        self.directFileBytes = directFileBytes
        self.directFileCount = directFileCount
        self.subdirectoryCount = subdirectoryCount
        self.totalSubtreeBytes = totalSubtreeBytes
        self.directFileRatio = directFileRatio
        self.modifiedAt = modifiedAt
    }
}

/// 一次完整「空间释放」体检的汇总结果。
public struct SpaceReclaimScanResult: Sendable, Equatable {
    public let reclaimItems: [ReclaimCandidateItem]
    public let largeFiles: [LargeFileItem]
    public let heavyDirectories: [FileHeavyDirectoryItem]
    public let scannedRootPath: String
    public let thresholdBytes: Int64
    public let visitedEntries: Int
    public let scannedAt: Date

    public init(
        reclaimItems: [ReclaimCandidateItem],
        largeFiles: [LargeFileItem],
        heavyDirectories: [FileHeavyDirectoryItem],
        scannedRootPath: String,
        thresholdBytes: Int64,
        visitedEntries: Int,
        scannedAt: Date
    ) {
        self.reclaimItems = reclaimItems
        self.largeFiles = largeFiles
        self.heavyDirectories = heavyDirectories
        self.scannedRootPath = scannedRootPath
        self.thresholdBytes = thresholdBytes
        self.visitedEntries = visitedEntries
        self.scannedAt = scannedAt
    }

    /// 默认预勾选的可放心清理项 ID（仅包含 `.safeRecommended`）。
    public var defaultSelectedReclaimIDs: Set<String> {
        Set(reclaimItems.filter { $0.safety == .safeRecommended }.map(\.id))
    }

    public var totalReclaimableBytes: Int64 {
        Self.saturatingSum(reclaimItems.map(\.allocatedBytes))
    }

    public var recommendedReclaimableBytes: Int64 {
        Self.saturatingSum(reclaimItems.filter { $0.safety == .safeRecommended }.map(\.allocatedBytes))
    }

    public var totalLargeFilesBytes: Int64 {
        Self.saturatingSum(largeFiles.map(\.allocatedBytes))
    }

    public var totalHeavyDirectoriesBytes: Int64 {
        Self.saturatingSum(heavyDirectories.map(\.directFileBytes))
    }

    public func items(in category: ReclaimCategory) -> [ReclaimCandidateItem] {
        reclaimItems.filter { $0.category == category }
    }

    private static func saturatingSum(_ values: [Int64]) -> Int64 {
        values.reduce(0) { partial, value in
            guard value > 0 else { return partial }
            let (next, overflow) = partial.addingReportingOverflow(value)
            return overflow ? Int64.max : next
        }
    }
}

/// 存量空间释放高速只读扫描器：
/// 1) 按明确分类梳理 Xcode 构建缓存、包管理缓存、应用缓存、临时目录、日志与下载安装包；
/// 2) 使用单次 `getattrlistbulk` 遍历同时挖掘用户目录下的「单一大文件」与「直属文件密集大目录」；
/// 3) 严格遵守 Apple TN3150（`SF_DATALESS` 不触发云下载）、`O_NOFOLLOW`、`HardcodedDenylist` 与低内存/低 CPU 错峰策略。
public struct SpaceReclaimScanner: Sendable {
    public let homeDirectory: URL
    public let temporaryDirectory: URL
    public let denylist: HardcodedDenylist
    public let throttled: Bool

    private static let bulkBufferSize = 32 * 1024
    private static let maxHardlinkEntries = 16_384
    private static let maxTraversalDepth = 24
    private static let maxVisitedEntries = 450_000

    private static let installerExtensions: Set<String> = [
        "dmg", "pkg", "mpkg", "iso", "xip", "ipsw"
    ]

    /// 需要视为整体包而不钻入内部拆文件的 macOS 包后缀。
    private static let opaquePackageSuffixes: [String] = [
        ".app",
        ".photoslibrary",
        ".musiclibrary",
        ".tvlibrary",
        ".fcpbundle",
        ".logicx",
        ".xcodeproj",
        ".xcworkspace",
        ".xcarchive",
        ".framework",
        ".bundle",
        ".kext",
        ".vmwarevm",
        ".pvm",
        ".utm"
    ]

    /// 已被开发构建缓存规则显式涵盖的 `~/Library/Caches` 子目录名，避免在应用缓存里重复出现。
    private static let handledLibraryCacheNames: Set<String> = [
        "com.apple.dt.xcode",
        "cocoapods",
        "org.swift.swiftpm",
        "homebrew",
        "pip",
        "pnpm",
        "yarn",
        "go-build",
        "jetbrains"
    ]

    public init(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        temporaryDirectory: URL = URL(fileURLWithPath: "/private/tmp", isDirectory: true),
        denylist: HardcodedDenylist? = nil,
        throttled: Bool = true
    ) {
        let canonicalHome = Self.canonicalizeURL(homeDirectory)
        self.homeDirectory = canonicalHome
        self.temporaryDirectory = Self.canonicalizeURL(temporaryDirectory)
        self.denylist = denylist ?? HardcodedDenylist(homeDirectory: canonicalHome.path)
        self.throttled = throttled
    }

    /// 执行完整存量空间体检：分类可释放项 + 指定根目录（默认主目录）下的大文件与直属文件密集大目录。
    public func scanAll(
        largeScanRoot: URL? = nil,
        thresholdBytes: Int64 = 100_000_000,
        minCategoryItemBytes: Int64 = 1_048_576,
        maxLargeFiles: Int = 200,
        maxHeavyDirectories: Int = 120,
        progress: @escaping @Sendable (Int) -> Void = { _ in }
    ) -> SpaceReclaimScanResult {
        defer { MemoryFootprintRelief.releaseUnusedHeapPages() }
        if throttled {
            _ = Darwin.setiopolicy_np(IOPOL_TYPE_DISK, IOPOL_SCOPE_THREAD, IOPOL_THROTTLE)
        }
        let targetRoot = Self.canonicalizeURL(largeScanRoot ?? homeDirectory)
        let reclaimItems = autoreleasepool {
            scanCategorizedReclaimables(minItemBytes: max(1, minCategoryItemBytes))
        }
        let (largeFiles, heavyDirs, visited) = autoreleasepool {
            scanLargeFilesAndHeavyDirectories(
                rootURL: targetRoot,
                thresholdBytes: max(1, thresholdBytes),
                maxLargeFiles: max(1, maxLargeFiles),
                maxHeavyDirectories: max(1, maxHeavyDirectories),
                progress: progress
            )
        }
        return SpaceReclaimScanResult(
            reclaimItems: reclaimItems,
            largeFiles: largeFiles,
            heavyDirectories: heavyDirs,
            scannedRootPath: targetRoot.path,
            thresholdBytes: max(1, thresholdBytes),
            visitedEntries: visited,
            scannedAt: Date()
        )
    }

    // MARK: - 板块 A：分类可释放空间扫描

    private struct KnownRule {
        let relativePath: String
        let displayName: String
        let englishDisplayName: String
        let category: ReclaimCategory
        let safety: ReclaimSafetyLevel
        let reason: String
        let englishReason: String
        let expandChildren: Bool
    }

    /// 扫描分类可释放目录与文件（Xcode 构建缓存、包管理缓存、应用缓存、临时文件、日志与下载安装包）。
    public func scanCategorizedReclaimables(minItemBytes: Int64 = 1_048_576) -> [ReclaimCandidateItem] {
        var items: [ReclaimCandidateItem] = []
        var seenIdentities = Set<FileIdentity>()
        var seenPaths = Set<String>()

        func appendIfEligible(
            path: String,
            displayName: String,
            englishDisplayName: String? = nil,
            category: ReclaimCategory,
            safety: ReclaimSafetyLevel,
            reason: String,
            englishReason: String? = nil,
            threshold: Int64
        ) {
            guard !Task.isCancelled else { return }
            guard let normalized = denylist.normalizePath(path),
                  seenPaths.contains(normalized) == false else { return }

            var st = stat()
            guard Darwin.lstat(normalized, &st) == 0 else { return }
            let kind = st.st_mode & S_IFMT
            guard kind == S_IFDIR || kind == S_IFREG else { return }
            guard (st.st_flags & UInt32(SF_DATALESS)) == 0 else { return }

            let isDir = (kind == S_IFDIR)
            guard denylist.match(path: normalized, isDirectory: isDir) == nil else { return }

            let identity = FileIdentity(
                volumeID: UInt64(UInt32(bitPattern: st.st_dev)),
                fileID: UInt64(st.st_ino)
            )
            guard seenIdentities.contains(identity) == false else { return }

            let bytes: Int64
            if isDir {
                guard let measured = BurstVolumeScanner.fastAllocatedBytes(
                    atPath: normalized,
                    maxDepth: 20,
                    maxEntries: 80_000,
                    throttled: throttled
                ) else { return }
                bytes = measured
            } else {
                let (allocated, overflow) = Int64(st.st_blocks).multipliedReportingOverflow(by: 512)
                guard !overflow, allocated > 0 else { return }
                bytes = allocated
            }

            guard bytes >= threshold else { return }
            seenPaths.insert(normalized)
            seenIdentities.insert(identity)
            items.append(
                ReclaimCandidateItem(
                    id: normalized,
                    category: category,
                    safety: safety,
                    displayName: displayName,
                    englishDisplayName: englishDisplayName,
                    path: normalized,
                    reason: reason,
                    englishReason: englishReason,
                    identity: identity,
                    isDirectory: isDir,
                    allocatedBytes: bytes,
                    modifiedAt: Self.modifiedDate(from: st)
                )
            )
        }

        let devRules: [KnownRule] = [
            KnownRule(
                relativePath: "Library/Developer/Xcode/DerivedData",
                displayName: "Xcode DerivedData",
                englishDisplayName: "Xcode DerivedData",
                category: .buildAndDevCache,
                safety: .safeRecommended,
                reason: "Xcode 编译中间产物与索引，清理后下次编译会自动重建",
                englishReason: "Xcode build intermediates and indexes; automatically rebuilt on next build",
                expandChildren: true
            ),
            KnownRule(
                relativePath: "Library/Developer/Xcode/iOS DeviceSupport",
                displayName: "Xcode iOS 调试符号",
                englishDisplayName: "Xcode iOS DeviceSupport",
                category: .buildAndDevCache,
                safety: .safeRecommended,
                reason: "历史真机调试符号文件，插上对应设备时会自动重新拉取",
                englishReason: "Historical iOS device debug symbols; re-fetched when device is connected",
                expandChildren: true
            ),
            KnownRule(
                relativePath: "Library/Developer/Xcode/watchOS DeviceSupport",
                displayName: "Xcode watchOS 调试符号",
                englishDisplayName: "Xcode watchOS DeviceSupport",
                category: .buildAndDevCache,
                safety: .safeRecommended,
                reason: "历史手表真机调试符号，可安全清理并按需重建",
                englishReason: "Historical watchOS debug symbols; safe to clear and rebuild on demand",
                expandChildren: true
            ),
            KnownRule(
                relativePath: "Library/Developer/Xcode/Archives",
                displayName: "Xcode 历史归档",
                englishDisplayName: "Xcode Archives",
                category: .buildAndDevCache,
                safety: .reviewRequired,
                reason: "App 打包归档与 dSYM 符号，若不再用于线上崩溃还原可清理",
                englishReason: "App build archives and dSYM symbols; safe to remove if no longer needed for crash symbolication",
                expandChildren: true
            ),
            KnownRule(
                relativePath: "Library/Developer/CoreSimulator/Caches",
                displayName: "iOS 模拟器缓存",
                englishDisplayName: "CoreSimulator Caches",
                category: .buildAndDevCache,
                safety: .safeRecommended,
                reason: "CoreSimulator 运行时缓存，清理后按需自动重新生成",
                englishReason: "CoreSimulator runtime caches; automatically regenerated when needed",
                expandChildren: false
            ),
            KnownRule(
                relativePath: "Library/Caches/com.apple.dt.Xcode",
                displayName: "Xcode 应用缓存",
                englishDisplayName: "Xcode App Cache",
                category: .buildAndDevCache,
                safety: .safeRecommended,
                reason: "Xcode 预览与下载临时缓存",
                englishReason: "Temporary Xcode preview and download caches",
                expandChildren: false
            ),
            KnownRule(
                relativePath: "Library/Caches/CocoaPods",
                displayName: "CocoaPods 依赖缓存",
                englishDisplayName: "CocoaPods Cache",
                category: .buildAndDevCache,
                safety: .safeRecommended,
                reason: "CocoaPods 本地包缓存，pod install 时可重新下载",
                englishReason: "Local CocoaPods package cache; re-downloaded on pod install",
                expandChildren: false
            ),
            KnownRule(
                relativePath: "Library/Caches/org.swift.swiftpm",
                displayName: "SwiftPM 包缓存",
                englishDisplayName: "SwiftPM Cache",
                category: .buildAndDevCache,
                safety: .safeRecommended,
                reason: "Swift Package Manager 下载与构建缓存",
                englishReason: "Swift Package Manager download and build cache",
                expandChildren: false
            ),
            KnownRule(
                relativePath: "Library/Caches/Homebrew",
                displayName: "Homebrew 下载缓存",
                englishDisplayName: "Homebrew Download Cache",
                category: .buildAndDevCache,
                safety: .safeRecommended,
                reason: "Homebrew 已安装软件的压缩包缓存（不影响已安装工具）",
                englishReason: "Downloaded Homebrew archive cache (does not affect installed formulae/casks)",
                expandChildren: false
            ),
            KnownRule(
                relativePath: "Library/Caches/pip",
                displayName: "Python pip 缓存",
                englishDisplayName: "Python pip Cache",
                category: .buildAndDevCache,
                safety: .safeRecommended,
                reason: "Python pip wheel 与源码下载缓存",
                englishReason: "Python pip wheel and source download cache",
                expandChildren: false
            ),
            KnownRule(
                relativePath: "Library/Caches/pnpm",
                displayName: "pnpm 缓存",
                englishDisplayName: "pnpm Cache",
                category: .buildAndDevCache,
                safety: .safeRecommended,
                reason: "pnpm 元数据与包缓存",
                englishReason: "pnpm metadata and package cache",
                expandChildren: false
            ),
            KnownRule(
                relativePath: "Library/Caches/Yarn",
                displayName: "Yarn 依赖缓存",
                englishDisplayName: "Yarn Cache",
                category: .buildAndDevCache,
                safety: .safeRecommended,
                reason: "Yarn 全局依赖包缓存",
                englishReason: "Yarn global dependency cache",
                expandChildren: false
            ),
            KnownRule(
                relativePath: "Library/Caches/go-build",
                displayName: "Go 编译缓存",
                englishDisplayName: "Go Build Cache",
                category: .buildAndDevCache,
                safety: .safeRecommended,
                reason: "Go 构建对象缓存，清理后自动重建",
                englishReason: "Go compiler object cache; rebuilt automatically",
                expandChildren: false
            ),
            KnownRule(
                relativePath: "Library/Caches/JetBrains",
                displayName: "JetBrains IDE 缓存",
                englishDisplayName: "JetBrains IDE Cache",
                category: .buildAndDevCache,
                safety: .safeRecommended,
                reason: "IDEA / WebStorm / PyCharm 等索引与临时缓存",
                englishReason: "JetBrains IDE indexes and temporary caches",
                expandChildren: true
            ),
            KnownRule(
                relativePath: ".npm/_cacache",
                displayName: "npm 包下载缓存",
                englishDisplayName: "npm Package Cache",
                category: .buildAndDevCache,
                safety: .safeRecommended,
                reason: "npm 本地下载缓存，清理后不影响已有项目",
                englishReason: "Local npm download cache; does not affect existing projects",
                expandChildren: false
            ),
            KnownRule(
                relativePath: ".gradle/caches",
                displayName: "Gradle 构建缓存",
                englishDisplayName: "Gradle Build Cache",
                category: .buildAndDevCache,
                safety: .safeRecommended,
                reason: "Android / Java Gradle 依赖与构建缓存",
                englishReason: "Gradle dependency and build cache for Android/Java",
                expandChildren: false
            ),
            KnownRule(
                relativePath: ".cargo/registry/cache",
                displayName: "Rust Cargo 包缓存",
                englishDisplayName: "Rust Cargo Cache",
                category: .buildAndDevCache,
                safety: .safeRecommended,
                reason: "Cargo crate 压缩包缓存，编译时可按需重新下载",
                englishReason: "Cargo crate archive cache; re-downloaded on demand",
                expandChildren: false
            ),
            KnownRule(
                relativePath: ".cache/huggingface",
                displayName: "Hugging Face 模型缓存",
                englishDisplayName: "Hugging Face Model Cache",
                category: .buildAndDevCache,
                safety: .reviewRequired,
                reason: "本地 AI 模型权重缓存，体积通常较大，删后需重新下载",
                englishReason: "Local AI model weights cache; requires re-downloading if removed",
                expandChildren: false
            ),
            KnownRule(
                relativePath: ".ollama/models",
                displayName: "Ollama 本地模型库",
                englishDisplayName: "Ollama Local Models",
                category: .buildAndDevCache,
                safety: .reviewRequired,
                reason: "Ollama 本地大模型文件，确认不再使用对应模型后再清理",
                englishReason: "Local Ollama LLM weights; review before removing",
                expandChildren: false
            )
        ]

        _ = try? DatalessPolicyGuard.withMaterializationDisabled {
            // 1. 开发构建与包管理缓存
            for rule in devRules {
                if Task.isCancelled { break }
                autoreleasepool {
                    let targetPath = homeDirectory.appendingPathComponent(rule.relativePath).path
                    if rule.expandChildren {
                        let children = Self.listDirectEntries(atPath: targetPath, skipHidden: true)
                        for childName in children {
                            if Task.isCancelled { break }
                            let childPath = targetPath + "/" + childName
                            appendIfEligible(
                                path: childPath,
                                displayName: "\(rule.displayName) · \(childName)",
                                englishDisplayName: "\(rule.englishDisplayName) · \(childName)",
                                category: rule.category,
                                safety: rule.safety,
                                reason: rule.reason,
                                englishReason: rule.englishReason,
                                threshold: minItemBytes
                            )
                        }
                    } else {
                        appendIfEligible(
                            path: targetPath,
                            displayName: rule.displayName,
                            englishDisplayName: rule.englishDisplayName,
                            category: rule.category,
                            safety: rule.safety,
                            reason: rule.reason,
                            englishReason: rule.englishReason,
                            threshold: minItemBytes
                        )
                    }
                }
            }

            // 2. ~/Library/Caches 第三方应用缓存（跳过系统 com.apple.* 与已由开发规则收录的目录）
            let cachesRoot = homeDirectory.appendingPathComponent("Library/Caches", isDirectory: true).path
            for childName in Self.listDirectEntries(atPath: cachesRoot, skipHidden: true) {
                if Task.isCancelled { break }
                let lowered = childName.lowercased()
                if lowered.hasPrefix("com.apple.")
                    || lowered.contains("spaceguard")
                    || Self.handledLibraryCacheNames.contains(lowered) {
                    continue
                }
                autoreleasepool {
                    let childPath = cachesRoot + "/" + childName
                    appendIfEligible(
                        path: childPath,
                        displayName: childName,
                        englishDisplayName: childName,
                        category: .appAndTempCache,
                        safety: .safeRecommended,
                        reason: "应用运行缓存目录，清理后应用会按需重新生成",
                        englishReason: "App runtime cache folder; regenerated automatically by the app when needed",
                        threshold: minItemBytes
                    )
                }
            }

            // 3. 临时目录（仅扫描当前用户拥有的直属非隐藏项，绝不碰系统/其他用户临时文件）
            let myUID = geteuid()
            let tempRoot = temporaryDirectory.path
            for childName in Self.listDirectEntries(atPath: tempRoot, skipHidden: true) {
                if Task.isCancelled { break }
                let lowered = childName.lowercased()
                if lowered.hasPrefix("com.apple.") || lowered.hasPrefix("powerlog") {
                    continue
                }
                autoreleasepool {
                    let childPath = tempRoot + "/" + childName
                    var st = stat()
                    guard Darwin.lstat(childPath, &st) == 0, st.st_uid == myUID else { return }
                    appendIfEligible(
                        path: childPath,
                        displayName: childName,
                        englishDisplayName: childName,
                        category: .appAndTempCache,
                        safety: .safeRecommended,
                        reason: "当前用户的临时目录/文件（\(tempRoot)），确认无程序正在使用即可清理",
                        englishReason: "User-owned temporary item in \(tempRoot); safe to remove when not in use",
                        threshold: minItemBytes
                    )
                }
            }

            // 4. 日志与崩溃诊断报告
            let logsRoot = homeDirectory.appendingPathComponent("Library/Logs", isDirectory: true).path
            for childName in Self.listDirectEntries(atPath: logsRoot, skipHidden: true) {
                if Task.isCancelled { break }
                autoreleasepool {
                    let childPath = logsRoot + "/" + childName
                    let isDiag = childName == "DiagnosticReports"
                    appendIfEligible(
                        path: childPath,
                        displayName: isDiag ? "崩溃诊断报告 (DiagnosticReports)" : childName,
                        englishDisplayName: isDiag ? "Crash & Diagnostic Reports" : childName,
                        category: .logsAndDiagnostics,
                        safety: .safeRecommended,
                        reason: isDiag
                            ? "macOS 与应用历史崩溃报告，可安全清理"
                            : "应用历史运行日志，清理后不影响应用正常使用",
                        englishReason: isDiag
                            ? "Historical macOS and app crash reports; safe to clear"
                            : "Historical app log files; safe to clear",
                        threshold: minItemBytes
                    )
                }
            }

            // 5. 下载目录中残留的安装包与磁盘镜像（.dmg / .pkg / .iso / .xip / .ipsw）
            let downloadsRoot = homeDirectory.appendingPathComponent("Downloads", isDirectory: true).path
            for childName in Self.listDirectEntries(atPath: downloadsRoot, skipHidden: true) {
                if Task.isCancelled { break }
                let ext = (childName as NSString).pathExtension.lowercased()
                guard Self.installerExtensions.contains(ext) else { continue }
                autoreleasepool {
                    let childPath = downloadsRoot + "/" + childName
                    var st = stat()
                    guard Darwin.lstat(childPath, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return }
                    appendIfEligible(
                        path: childPath,
                        displayName: childName,
                        englishDisplayName: childName,
                        category: .downloadsInstallers,
                        safety: .reviewRequired,
                        reason: "下载目录中的 .\(ext) 安装包/镜像，软件安装完成后通常可放心清理",
                        englishReason: ".\(ext) installer or disk image in Downloads; usually safe to remove after installation",
                        threshold: minItemBytes
                    )
                }
            }
        }

        items.sort { lhs, rhs in
            if lhs.allocatedBytes != rhs.allocatedBytes { return lhs.allocatedBytes > rhs.allocatedBytes }
            return lhs.path.utf8.lexicographicallyPrecedes(rhs.path.utf8)
        }
        return items
    }

    // MARK: - 板块 B：单次 getattrlistbulk 并发挖掘大文件与直属文件密集大目录

    /// 单次低内存 `getattrlistbulk` 遍历，同时产出超过阈值的「单一大文件」与「直属文件密集大目录」。
    public func scanLargeFilesAndHeavyDirectories(
        rootURL: URL,
        thresholdBytes: Int64 = 100_000_000,
        maxLargeFiles: Int = 200,
        maxHeavyDirectories: Int = 120,
        progress: @escaping @Sendable (Int) -> Void = { _ in }
    ) -> (largeFiles: [LargeFileItem], heavyDirectories: [FileHeavyDirectoryItem], visitedEntries: Int) {
        let canonicalRoot = Self.canonicalizeURL(rootURL)
        let rootPath = canonicalRoot.path
        let skipLibraryAtRoot = (rootPath == homeDirectory.path)
        let effectiveThreshold = max(1, thresholdBytes)

        var collectedLargeFiles: [LargeFileItem] = []
        collectedLargeFiles.reserveCapacity(min(maxLargeFiles * 2 + 1, 512))
        var minKeptLargeFileBytes: Int64 = effectiveThreshold

        var collectedHeavyDirs: [FileHeavyDirectoryItem] = []
        collectedHeavyDirs.reserveCapacity(min(maxHeavyDirectories * 2 + 1, 256))
        var minKeptHeavyDirBytes: Int64 = effectiveThreshold

        let sortLargeFiles: (LargeFileItem, LargeFileItem) -> Bool = { lhs, rhs in
            if lhs.allocatedBytes != rhs.allocatedBytes { return lhs.allocatedBytes > rhs.allocatedBytes }
            return lhs.path.utf8.lexicographicallyPrecedes(rhs.path.utf8)
        }

        let sortHeavyDirs: (FileHeavyDirectoryItem, FileHeavyDirectoryItem) -> Bool = { lhs, rhs in
            if lhs.directFileBytes != rhs.directFileBytes { return lhs.directFileBytes > rhs.directFileBytes }
            return lhs.path.utf8.lexicographicallyPrecedes(rhs.path.utf8)
        }

        var visitedEntries = 0

        _ = try? DatalessPolicyGuard.withMaterializationDisabled {
            let rootFD = Darwin.open(rootPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard rootFD >= 0 else { return }
            defer { _ = Darwin.close(rootFD) }

            var rootStat = stat()
            guard Darwin.fstat(rootFD, &rootStat) == 0,
                  (rootStat.st_flags & UInt32(SF_DATALESS)) == 0 else { return }

            let rootDevice = rootStat.st_dev
            let rootVolumeID = UInt64(UInt32(bitPattern: rootDevice))
            let buffer = UnsafeMutableRawBufferPointer.allocate(
                byteCount: Self.bulkBufferSize,
                alignment: MemoryLayout<UInt64>.alignment
            )
            defer { buffer.deallocate() }

            var seenHardlinks = Set<UInt64>()
            var nextProgressAt = 4096
            var nextYieldAt = 4096

            struct PendingChildDir {
                let name: String
                let expectedInode: UInt64
                let modSec: Int
            }

            func walk(fd: Int32, dirPath: String, dirIdentity: FileIdentity, dirModSec: Int, depth: Int) -> Int64 {
                guard !Task.isCancelled, depth <= Self.maxTraversalDepth, visitedEntries < Self.maxVisitedEntries else {
                    return 0
                }

                var directFileBytes: Int64 = 0
                var directFileCount = 0
                var childDirs: [PendingChildDir] = []
                var skippedSubdirCount = 0

                try? BurstVolumeScanner.enumerateBulk(fd: fd, buffer: buffer, includeModTime: true) { entry in
                    visitedEntries += 1
                    if visitedEntries >= nextProgressAt {
                        nextProgressAt = visitedEntries + 4096
                        progress(visitedEntries)
                    }
                    if throttled && visitedEntries >= nextYieldAt {
                        nextYieldAt = visitedEntries + 4096
                        let usec = SystemLoadMonitor.shared.sample().recommendedPacingMicroseconds
                        if usec > 0 { Darwin.usleep(usec) }
                    }
                    guard entry.device == rootDevice,
                          (entry.flags & UInt32(SF_DATALESS)) == 0 else { return }

                    if entry.objType == VREG.rawValue {
                        if entry.linkCount > 1 {
                            if seenHardlinks.count < Self.maxHardlinkEntries {
                                guard seenHardlinks.insert(entry.fileID).inserted else { return }
                            }
                        }
                        let fileBytes = entry.allocSize
                        directFileCount += 1
                        directFileBytes = Self.saturatingAdd(directFileBytes, fileBytes)

                        if fileBytes >= minKeptLargeFileBytes, let name = entry.decodeName() {
                            let fullPath = dirPath == "/" ? "/" + name : dirPath + "/" + name
                            if denylist.match(path: fullPath, isDirectory: false) == nil {
                                let ext = (name as NSString).pathExtension.lowercased()
                                let modDate = entry.modSec > 0 ? Date(timeIntervalSince1970: TimeInterval(entry.modSec)) : nil
                                collectedLargeFiles.append(
                                    LargeFileItem(
                                        id: fullPath,
                                        name: name,
                                        path: fullPath,
                                        parentDirectory: dirPath,
                                        fileExtension: ext,
                                        identity: FileIdentity(volumeID: rootVolumeID, fileID: entry.fileID),
                                        allocatedBytes: fileBytes,
                                        modifiedAt: modDate
                                    )
                                )
                                if collectedLargeFiles.count >= maxLargeFiles * 2 {
                                    collectedLargeFiles.sort(by: sortLargeFiles)
                                    collectedLargeFiles.removeSubrange(maxLargeFiles...)
                                    minKeptLargeFileBytes = max(effectiveThreshold, collectedLargeFiles.last?.allocatedBytes ?? effectiveThreshold)
                                }
                            }
                        }
                    } else if entry.objType == VDIR.rawValue, let name = entry.decodeName() {
                        if depth == 0 && skipLibraryAtRoot && name == "Library" {
                            skippedSubdirCount += 1
                            return
                        }
                        if name == ".Trash" || name == ".git" || name == ".svn" || name == ".hg" {
                            skippedSubdirCount += 1
                            return
                        }
                        let lowered = name.lowercased()
                        if Self.opaquePackageSuffixes.contains(where: { lowered.hasSuffix($0) }) {
                            skippedSubdirCount += 1
                            return
                        }
                        let childPath = dirPath == "/" ? "/" + name : dirPath + "/" + name
                        if denylist.match(path: childPath, isDirectory: true) != nil {
                            skippedSubdirCount += 1
                            return
                        }
                        if depth < Self.maxTraversalDepth && visitedEntries < Self.maxVisitedEntries {
                            childDirs.append(PendingChildDir(name: name, expectedInode: entry.fileID, modSec: entry.modSec))
                        } else {
                            skippedSubdirCount += 1
                        }
                    }
                }

                var childrenTotalBytes: Int64 = 0
                for child in childDirs {
                    guard !Task.isCancelled, visitedEntries < Self.maxVisitedEntries else { break }
                    let childFD = Darwin.openat(fd, child.name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                    guard childFD >= 0 else { continue }
                    defer { _ = Darwin.close(childFD) }
                    var st = stat()
                    guard Darwin.fstat(childFD, &st) == 0,
                          st.st_dev == rootDevice,
                          UInt64(st.st_ino) == child.expectedInode,
                          (st.st_flags & UInt32(SF_DATALESS)) == 0 else {
                        continue
                    }
                    let childPath = dirPath == "/" ? "/" + child.name : dirPath + "/" + child.name
                    let childIdentity = FileIdentity(volumeID: rootVolumeID, fileID: child.expectedInode)
                    let subBytes = walk(
                        fd: childFD,
                        dirPath: childPath,
                        dirIdentity: childIdentity,
                        dirModSec: Int(st.st_mtimespec.tv_sec),
                        depth: depth + 1
                    )
                    childrenTotalBytes = Self.saturatingAdd(childrenTotalBytes, subBytes)
                }

                let totalSubtreeBytes = Self.saturatingAdd(directFileBytes, childrenTotalBytes)
                let totalSubdirs = childDirs.count + skippedSubdirCount

                // 判定「直属文件密集大目录」：
                // - 绝不把用户主目录 ~ 或根目录 / 本身作为清理项；
                // - 直属非目录普通文件合计达到阈值且直属文件数 >= 2；
                // - 直属文件占该目录总大小 >= 40%（或直属文件体积已达 3 倍阈值，确保超大文件堆积目录不被大子目录掩盖）。
                if dirPath != homeDirectory.path,
                   dirPath != "/",
                   directFileCount >= 2,
                   directFileBytes >= minKeptHeavyDirBytes,
                   denylist.match(path: dirPath, isDirectory: true) == nil {
                    let ratio = totalSubtreeBytes > 0
                        ? min(1.0, max(0.0, Double(directFileBytes) / Double(totalSubtreeBytes)))
                        : 1.0
                    let isTripleThreshold = effectiveThreshold <= (Int64.max / 3)
                        && directFileBytes >= effectiveThreshold * 3
                    if ratio >= 0.40 || isTripleThreshold {
                        let folderName = (dirPath as NSString).lastPathComponent
                        let modDate = dirModSec > 0 ? Date(timeIntervalSince1970: TimeInterval(dirModSec)) : nil
                        collectedHeavyDirs.append(
                            FileHeavyDirectoryItem(
                                id: dirPath,
                                name: folderName,
                                path: dirPath,
                                identity: dirIdentity,
                                directFileBytes: directFileBytes,
                                directFileCount: directFileCount,
                                subdirectoryCount: totalSubdirs,
                                totalSubtreeBytes: totalSubtreeBytes,
                                directFileRatio: ratio,
                                modifiedAt: modDate
                            )
                        )
                        if collectedHeavyDirs.count >= maxHeavyDirectories * 2 {
                            collectedHeavyDirs.sort(by: sortHeavyDirs)
                            collectedHeavyDirs.removeSubrange(maxHeavyDirectories...)
                            minKeptHeavyDirBytes = max(effectiveThreshold, collectedHeavyDirs.last?.directFileBytes ?? effectiveThreshold)
                        }
                    }
                }

                return totalSubtreeBytes
            }

            let rootIdentity = FileIdentity(volumeID: rootVolumeID, fileID: UInt64(rootStat.st_ino))
            _ = walk(
                fd: rootFD,
                dirPath: rootPath,
                dirIdentity: rootIdentity,
                dirModSec: Int(rootStat.st_mtimespec.tv_sec),
                depth: 0
            )
        }

        progress(visitedEntries)

        collectedLargeFiles.sort(by: sortLargeFiles)
        if collectedLargeFiles.count > maxLargeFiles {
            collectedLargeFiles.removeSubrange(maxLargeFiles...)
        }

        collectedHeavyDirs.sort(by: sortHeavyDirs)
        if collectedHeavyDirs.count > maxHeavyDirectories {
            collectedHeavyDirs.removeSubrange(maxHeavyDirectories...)
        }

        return (collectedLargeFiles, collectedHeavyDirs, visitedEntries)
    }

    // MARK: - 底层 POSIX 辅助

    private static func canonicalizeURL(_ url: URL) -> URL {
        if let ptr = Darwin.realpath(url.path, nil) {
            defer { free(ptr) }
            return URL(fileURLWithPath: String(cString: ptr), isDirectory: true)
        }
        return url.standardizedFileURL
    }

    private static func modifiedDate(from st: stat) -> Date? {
        let sec = st.st_mtimespec.tv_sec
        return sec > 0 ? Date(timeIntervalSince1970: TimeInterval(sec)) : nil
    }

    private static func listDirectEntries(atPath path: String, skipHidden: Bool) -> [String] {
        let fd = Darwin.open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return [] }
        defer { _ = Darwin.close(fd) }
        let dupFD = Darwin.dup(fd)
        guard dupFD >= 0 else { return [] }
        guard let stream = Darwin.fdopendir(dupFD) else {
            _ = Darwin.close(dupFD)
            return []
        }
        defer { _ = Darwin.closedir(stream) }

        var names: [String] = []
        while !Task.isCancelled {
            errno = 0
            guard let entry = Darwin.readdir(stream) else { break }
            let name = withUnsafePointer(to: &entry.pointee.d_name) { ptr -> String in
                ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) {
                    String(cString: $0)
                }
            }
            if name == "." || name == ".." { continue }
            if skipHidden && name.hasPrefix(".") { continue }
            names.append(name)
        }
        return names
    }

    private static func saturatingAdd(_ lhs: Int64, _ rhs: Int64) -> Int64 {
        guard rhs > 0 else { return lhs }
        let (sum, overflow) = lhs.addingReportingOverflow(rhs)
        return overflow ? Int64.max : sum
    }
}
