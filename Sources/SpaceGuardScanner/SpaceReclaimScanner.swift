import Darwin
import Foundation
import SpaceGuardCore

/// 存量空间释放的分类枚举。
public enum ReclaimCategory: String, CaseIterable, Sendable, Hashable, Identifiable, Codable {
    /// Xcode 派生数据、模拟器缓存、包管理器与开发构建缓存
    case buildAndDevCache
    /// 第三方应用缓存（`~/Library/Caches`）
    case appCaches
    /// 用户级临时目录与暂存文件（`/private/tmp`）
    case systemTemp
    /// 应用运行日志（`~/Library/Logs`）
    case appLogs
    /// 系统与应用崩溃诊断报告（`DiagnosticReports`）
    case crashReports
    /// 下载目录中残留的安装包与磁盘镜像（.dmg / .pkg / .iso 等）
    case downloadsInstallers

    public var id: String { rawValue }

    /// 对应 `Localizable.xcstrings` 的分类标题键。
    public var titleKey: String { "reclaim.category.\(rawValue)" }
}

/// 存量清理项的安全分级。
public enum ReclaimSafetyLevel: String, Sendable, Hashable, Codable {
    /// 可放心清理（缓存、日志、可重建编译产物），默认勾选
    case safeRecommended
    /// 需用户自行核对（如 Xcode Archives、本地 AI 模型缓存、下载安装包），默认不勾选
    case reviewRequired
}

/// 单条分类可释放空间候选条目。
public struct ReclaimCandidateItem: Identifiable, Sendable, Equatable, Codable {
    public let id: String
    public let category: ReclaimCategory
    public let safety: ReclaimSafetyLevel
    public let displayName: String
    public let displayNameMessage: LocalizedMessage
    public let path: String
    public let reason: String
    public let reasonMessage: LocalizedMessage
    public let identity: FileIdentity
    public let isDirectory: Bool
    public let allocatedBytes: Int64
    /// 普通文件逻辑长度（用于清理前防原地覆盖/追加复核）。
    public let logicalBytes: Int64?
    public let modifiedAt: Date?
    /// 普通文件高精度修改时间戳（秒+纳秒，用于清理前精确复核）。
    public let modifiedStamp: FileModificationStamp?
    /// 可变分类目录在扫描确认时冻结的待清理文件清单（禁止整目录移动带走扫描后新增文件）。
    public let frozenEntries: [DirectFileSnapshot]?
    /// 目录体积测量与冻结清单是否完整；不完整时预览仅作下界且禁止整体自动勾选/整目录移动。
    public let isMeasurementComplete: Bool
    /// 若测量未完整完成，记录具体截断/跳过原因。
    public let measurementStopReason: DirectoryMeasurementStopReason?

    /// 冻结清单中已确认可安全移走的文件字节总计（对单文件直接返回自身体积）。
    public var frozenActionableBytes: Int64 {
        guard isDirectory, let frozenEntries else { return allocatedBytes }
        return frozenEntries.reduce(0) { partial, entry in
            guard entry.allocatedBytes > 0 else { return partial }
            let (next, overflow) = partial.addingReportingOverflow(entry.allocatedBytes)
            return overflow ? Int64.max : next
        }
    }

    public init(
        id: String,
        category: ReclaimCategory,
        safety: ReclaimSafetyLevel,
        displayName: String,
        displayNameMessage: LocalizedMessage? = nil,
        path: String,
        reason: String,
        reasonMessage: LocalizedMessage? = nil,
        identity: FileIdentity,
        isDirectory: Bool,
        allocatedBytes: Int64,
        logicalBytes: Int64? = nil,
        modifiedAt: Date?,
        modifiedStamp: FileModificationStamp? = nil,
        frozenEntries: [DirectFileSnapshot]? = nil,
        isMeasurementComplete: Bool = true,
        measurementStopReason: DirectoryMeasurementStopReason? = nil
    ) {
        self.id = id
        self.category = category
        self.safety = safety
        self.displayName = displayName
        self.displayNameMessage = displayNameMessage ?? .literal(displayName)
        self.path = path
        self.reason = reason
        self.reasonMessage = reasonMessage ?? .literal(reason)
        self.identity = identity
        self.isDirectory = isDirectory
        self.allocatedBytes = allocatedBytes
        self.logicalBytes = logicalBytes
        self.modifiedAt = modifiedAt
        self.modifiedStamp = modifiedStamp
        self.frozenEntries = frozenEntries
        self.isMeasurementComplete = isMeasurementComplete
        self.measurementStopReason = measurementStopReason
    }
}

/// 单个超过阈值的大文件条目。
public struct LargeFileItem: Identifiable, Sendable, Equatable, Codable {
    public let id: String
    public let name: String
    public let path: String
    public let parentDirectory: String
    public let fileExtension: String
    public let identity: FileIdentity
    public let allocatedBytes: Int64
    public let logicalBytes: Int64?
    public let modifiedAt: Date?
    public let modifiedStamp: FileModificationStamp?

    public init(
        id: String,
        name: String,
        path: String,
        parentDirectory: String,
        fileExtension: String,
        identity: FileIdentity,
        allocatedBytes: Int64,
        logicalBytes: Int64? = nil,
        modifiedAt: Date?,
        modifiedStamp: FileModificationStamp? = nil
    ) {
        self.id = id
        self.name = name
        self.path = path
        self.parentDirectory = parentDirectory
        self.fileExtension = fileExtension
        self.identity = identity
        self.allocatedBytes = allocatedBytes
        self.logicalBytes = logicalBytes
        self.modifiedAt = modifiedAt
        self.modifiedStamp = modifiedStamp
    }
}

/// 大目录扫描阶段冻结的单条普通文件快照（确保清理严格限定在用户确认时的物理对象，绝不误删扫描后新增或原地修改的文件）。
public struct DirectFileSnapshot: Identifiable, Sendable, Equatable, Codable {
    public let id: String
    public let name: String
    public let path: String
    public let identity: FileIdentity
    public let allocatedBytes: Int64
    public let logicalBytes: Int64?
    public let modifiedStamp: FileModificationStamp?

    public init(
        name: String,
        path: String,
        identity: FileIdentity,
        allocatedBytes: Int64,
        logicalBytes: Int64? = nil,
        modifiedStamp: FileModificationStamp? = nil
    ) {
        self.id = path
        self.name = name
        self.path = path
        self.identity = identity
        self.allocatedBytes = allocatedBytes
        self.logicalBytes = logicalBytes
        self.modifiedStamp = modifiedStamp
    }
}

/// 直属非目录普通文件合计占比高的大目录条目：
/// 专门捕捉“单文件未必很大，但直属零散普通文件合起来占用巨大”的目录，避免把只装子目录的顶层壳目录排在前面。
public struct FileHeavyDirectoryItem: Identifiable, Sendable, Equatable, Codable {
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
    /// 扫描确认时冻结的直属普通文件清单（含精确路径、卷号与 inode，清理时只允许操作此清单内的对象）
    public let directFiles: [DirectFileSnapshot]
    /// 若单目录直属普通文件超过快照记录上限则标记为 `true`，清理时仅移除清单中已冻结的前 4096 项
    public let directFilesTruncated: Bool

    /// 冻结清单中实际允许移入废纸篓的直属文件总字节数（截断时与目录总直属大小区分显示）。
    public var frozenDirectFileBytes: Int64 {
        guard !directFiles.isEmpty else { return 0 }
        return directFiles.reduce(0) { partial, item in
            guard item.allocatedBytes > 0 else { return partial }
            let (next, overflow) = partial.addingReportingOverflow(item.allocatedBytes)
            return overflow ? Int64.max : next
        }
    }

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
        modifiedAt: Date?,
        directFiles: [DirectFileSnapshot] = [],
        directFilesTruncated: Bool = false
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
        self.directFiles = directFiles
        self.directFilesTruncated = directFilesTruncated
    }
}

/// 一次完整「空间释放」体检的汇总结果。
public struct SpaceReclaimScanResult: Sendable, Equatable, Codable {
    public let reclaimItems: [ReclaimCandidateItem]
    public let largeFiles: [LargeFileItem]
    public let heavyDirectories: [FileHeavyDirectoryItem]
    public let scannedRootPath: String
    public let thresholdBytes: Int64
    public let visitedEntries: Int
    /// 遍历是否命中条目上限（450,000）或目录深度上限（24），用于向用户诚实提示覆盖边界
    public let wasTruncated: Bool
    /// 遍历过程中因权限不足或无法打开而跳过的目录数量
    public let skippedDirectoryCount: Int
    public let scannedAt: Date

    public init(
        reclaimItems: [ReclaimCandidateItem],
        largeFiles: [LargeFileItem],
        heavyDirectories: [FileHeavyDirectoryItem],
        scannedRootPath: String,
        thresholdBytes: Int64,
        visitedEntries: Int,
        wasTruncated: Bool = false,
        skippedDirectoryCount: Int = 0,
        scannedAt: Date
    ) {
        self.reclaimItems = reclaimItems
        self.largeFiles = largeFiles
        self.heavyDirectories = heavyDirectories
        self.scannedRootPath = scannedRootPath
        self.thresholdBytes = thresholdBytes
        self.visitedEntries = visitedEntries
        self.wasTruncated = wasTruncated
        self.skippedDirectoryCount = skippedDirectoryCount
        self.scannedAt = scannedAt
    }

    /// 是否存在任一因超 4096 冻结上限而部分覆盖的大目录。
    public var hasTruncatedHeavyDirectories: Bool {
        heavyDirectories.contains(where: \.directFilesTruncated)
    }

    /// 是否存在测量未完整或冻结清单被截断的分类目录条目。
    public var hasIncompleteCategoryMeasurements: Bool {
        reclaimItems.contains { !$0.isMeasurementComplete }
    }

    /// 是否有任何截断或受限跳过需要向用户诚实提示。
    public var hasCoverageNotice: Bool {
        wasTruncated || skippedDirectoryCount > 0 || hasTruncatedHeavyDirectories || hasIncompleteCategoryMeasurements
    }

    /// 默认预勾选的可放心清理项 ID（仅包含完整测量且可安全重建的 `.safeRecommended` 项）。
    public var defaultSelectedReclaimIDs: Set<String> {
        Set(reclaimItems.filter { $0.safety == .safeRecommended && $0.isMeasurementComplete }.map(\.id))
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
    private static let maxDirectFileSnapshotsPerDir = 4_096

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
        return DiskIOPolicyGuard.withThrottledDiskIO(enabled: throttled) {
            let targetRoot = Self.canonicalizeURL(largeScanRoot ?? homeDirectory)
            let reclaimItems = autoreleasepool {
                scanCategorizedReclaimables(minItemBytes: max(1, minCategoryItemBytes))
            }
            let (largeFiles, heavyDirs, visited, wasTruncated, skippedDirs) = autoreleasepool {
                scanLargeFilesAndHeavyDirectoriesDetailed(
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
                wasTruncated: wasTruncated,
                skippedDirectoryCount: skippedDirs,
                scannedAt: Date()
            )
        }
    }

    // MARK: - 板块 A：分类可释放空间扫描

    private struct KnownRule {
        let id: String
        let relativePath: String
        let displayName: String
        let category: ReclaimCategory
        let safety: ReclaimSafetyLevel
        let reason: String
        let expandChildren: Bool

        var titleKey: String { "reclaim.rule.\(id).title" }
        var childTitleKey: String { "reclaim.rule.\(id).child_title" }
        var reasonKey: String { "reclaim.rule.\(id).reason" }
    }

    private static let devRules: [KnownRule] = [
        KnownRule(
            id: "xcode_derived_data",
            relativePath: "Library/Developer/Xcode/DerivedData",
            displayName: "Xcode DerivedData",
            category: .buildAndDevCache,
            safety: .safeRecommended,
            reason: "Xcode 编译中间产物与索引，清理后下次编译会自动重建",
            expandChildren: true
        ),
        KnownRule(
            id: "xcode_ios_device_support",
            relativePath: "Library/Developer/Xcode/iOS DeviceSupport",
            displayName: "Xcode iOS 调试符号",
            category: .buildAndDevCache,
            safety: .safeRecommended,
            reason: "历史真机调试符号文件，插上对应设备时会自动重新拉取",
            expandChildren: true
        ),
        KnownRule(
            id: "xcode_watchos_device_support",
            relativePath: "Library/Developer/Xcode/watchOS DeviceSupport",
            displayName: "Xcode watchOS 调试符号",
            category: .buildAndDevCache,
            safety: .safeRecommended,
            reason: "历史手表真机调试符号，可安全清理并按需重建",
            expandChildren: true
        ),
        KnownRule(
            id: "xcode_archives",
            relativePath: "Library/Developer/Xcode/Archives",
            displayName: "Xcode 历史归档",
            category: .buildAndDevCache,
            safety: .reviewRequired,
            reason: "App 打包归档与 dSYM 符号，若不再用于线上崩溃还原可清理",
            expandChildren: true
        ),
        KnownRule(
            id: "core_simulator_caches",
            relativePath: "Library/Developer/CoreSimulator/Caches",
            displayName: "iOS 模拟器缓存",
            category: .buildAndDevCache,
            safety: .safeRecommended,
            reason: "CoreSimulator 运行时缓存，清理后按需自动重新生成",
            expandChildren: false
        ),
        KnownRule(
            id: "xcode_app_cache",
            relativePath: "Library/Caches/com.apple.dt.Xcode",
            displayName: "Xcode 应用缓存",
            category: .buildAndDevCache,
            safety: .safeRecommended,
            reason: "Xcode 预览与下载临时缓存",
            expandChildren: false
        ),
        KnownRule(
            id: "cocoapods",
            relativePath: "Library/Caches/CocoaPods",
            displayName: "CocoaPods 依赖缓存",
            category: .buildAndDevCache,
            safety: .safeRecommended,
            reason: "CocoaPods 本地包缓存，pod install 时可重新下载",
            expandChildren: false
        ),
        KnownRule(
            id: "swiftpm",
            relativePath: "Library/Caches/org.swift.swiftpm",
            displayName: "SwiftPM 包缓存",
            category: .buildAndDevCache,
            safety: .safeRecommended,
            reason: "Swift Package Manager 下载与构建缓存",
            expandChildren: false
        ),
        KnownRule(
            id: "homebrew",
            relativePath: "Library/Caches/Homebrew",
            displayName: "Homebrew 下载缓存",
            category: .buildAndDevCache,
            safety: .safeRecommended,
            reason: "Homebrew 已安装软件的压缩包缓存（不影响已安装工具）",
            expandChildren: false
        ),
        KnownRule(
            id: "pip",
            relativePath: "Library/Caches/pip",
            displayName: "Python pip 缓存",
            category: .buildAndDevCache,
            safety: .safeRecommended,
            reason: "Python pip wheel 与源码下载缓存",
            expandChildren: false
        ),
        KnownRule(
            id: "pnpm",
            relativePath: "Library/Caches/pnpm",
            displayName: "pnpm 缓存",
            category: .buildAndDevCache,
            safety: .safeRecommended,
            reason: "pnpm 元数据与包缓存",
            expandChildren: false
        ),
        KnownRule(
            id: "yarn",
            relativePath: "Library/Caches/Yarn",
            displayName: "Yarn 依赖缓存",
            category: .buildAndDevCache,
            safety: .safeRecommended,
            reason: "Yarn 全局依赖包缓存",
            expandChildren: false
        ),
        KnownRule(
            id: "go_build",
            relativePath: "Library/Caches/go-build",
            displayName: "Go 编译缓存",
            category: .buildAndDevCache,
            safety: .safeRecommended,
            reason: "Go 构建对象缓存，清理后自动重建",
            expandChildren: false
        ),
        KnownRule(
            id: "jetbrains",
            relativePath: "Library/Caches/JetBrains",
            displayName: "JetBrains IDE 缓存",
            category: .buildAndDevCache,
            safety: .safeRecommended,
            reason: "IDEA / WebStorm / PyCharm 等索引与临时缓存",
            expandChildren: true
        ),
        KnownRule(
            id: "npm",
            relativePath: ".npm/_cacache",
            displayName: "npm 包下载缓存",
            category: .buildAndDevCache,
            safety: .safeRecommended,
            reason: "npm 本地下载缓存，清理后不影响已有项目",
            expandChildren: false
        ),
        KnownRule(
            id: "gradle",
            relativePath: ".gradle/caches",
            displayName: "Gradle 构建缓存",
            category: .buildAndDevCache,
            safety: .safeRecommended,
            reason: "Android / Java Gradle 依赖与构建缓存",
            expandChildren: false
        ),
        KnownRule(
            id: "cargo",
            relativePath: ".cargo/registry/cache",
            displayName: "Rust Cargo 包缓存",
            category: .buildAndDevCache,
            safety: .safeRecommended,
            reason: "Cargo crate 压缩包缓存，编译时可按需重新下载",
            expandChildren: false
        ),
        KnownRule(
            id: "huggingface",
            relativePath: ".cache/huggingface",
            displayName: "Hugging Face 模型缓存",
            category: .buildAndDevCache,
            safety: .reviewRequired,
            reason: "本地 AI 模型权重缓存，体积通常较大，删后需重新下载",
            expandChildren: false
        ),
        KnownRule(
            id: "ollama",
            relativePath: ".ollama/models",
            displayName: "Ollama 本地模型库",
            category: .buildAndDevCache,
            safety: .reviewRequired,
            reason: "Ollama 本地大模型文件，确认不再使用对应模型后再清理",
            expandChildren: false
        )
    ]

    /// 供单元测试核验本扫描器使用的全部 i18n Key 均已在 `Localizable.xcstrings` 中定义。
    public static var allLocalizationKeys: [String] {
        var keys = ReclaimCategory.allCases.map(\.titleKey)
        for rule in devRules {
            keys.append(rule.expandChildren ? rule.childTitleKey : rule.titleKey)
            keys.append(rule.reasonKey)
        }
        keys.append(contentsOf: [
            "reclaim.reason.app_cache",
            "reclaim.reason.temp_item",
            "reclaim.title.diagnostic_reports",
            "reclaim.reason.diagnostic_reports",
            "reclaim.reason.app_logs",
            "reclaim.reason.downloads_installer"
        ])
        return keys
    }

    /// 扫描分类可释放目录与文件（Xcode 构建缓存、包管理缓存、应用缓存、临时文件、日志与下载安装包）。
    public func scanCategorizedReclaimables(minItemBytes: Int64 = 1_048_576) -> [ReclaimCandidateItem] {
        var items: [ReclaimCandidateItem] = []
        var seenIdentities = Set<FileIdentity>()
        var seenPaths = Set<String>()

        func appendIfEligible(
            path: String,
            displayName: String,
            displayNameMessage: LocalizedMessage,
            category: ReclaimCategory,
            safety: ReclaimSafetyLevel,
            reason: String,
            reasonMessage: LocalizedMessage,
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
            let logicalBytes: Int64?
            let modifiedStamp: FileModificationStamp?
            let frozenEntries: [DirectFileSnapshot]?
            let isComplete: Bool
            let stopReason: DirectoryMeasurementStopReason?

            if isDir {
                guard let snapshot = self.collectCategoryDirectorySnapshot(
                    atPath: normalized,
                    maxDepth: 20,
                    maxEntries: 80_000,
                    maxFrozenFiles: Self.maxDirectFileSnapshotsPerDir
                ) else { return }
                bytes = snapshot.allocatedBytes
                logicalBytes = nil
                modifiedStamp = nil
                frozenEntries = snapshot.frozenFiles
                isComplete = snapshot.isComplete
                stopReason = snapshot.stopReason
            } else {
                let (allocated, overflow) = Int64(st.st_blocks).multipliedReportingOverflow(by: 512)
                guard !overflow, allocated > 0 else { return }
                bytes = allocated
                logicalBytes = max(0, Int64(st.st_size))
                modifiedStamp = FileModificationStamp(
                    seconds: st.st_mtimespec.tv_sec,
                    nanoseconds: st.st_mtimespec.tv_nsec
                )
                frozenEntries = nil
                isComplete = true
                stopReason = nil
            }

            guard bytes >= threshold else { return }
            seenPaths.insert(normalized)
            seenIdentities.insert(identity)
            // 若目录测量或冻结清单不完整，强制降级为需核对，绝不自动预选
            let effectiveSafety: ReclaimSafetyLevel = isComplete ? safety : .reviewRequired
            items.append(
                ReclaimCandidateItem(
                    id: normalized,
                    category: category,
                    safety: effectiveSafety,
                    displayName: displayName,
                    displayNameMessage: displayNameMessage,
                    path: normalized,
                    reason: reason,
                    reasonMessage: reasonMessage,
                    identity: identity,
                    isDirectory: isDir,
                    allocatedBytes: bytes,
                    logicalBytes: logicalBytes,
                    modifiedAt: Self.modifiedDate(from: st),
                    modifiedStamp: modifiedStamp,
                    frozenEntries: frozenEntries,
                    isMeasurementComplete: isComplete,
                    measurementStopReason: stopReason
                )
            )
        }

        _ = try? DatalessPolicyGuard.withMaterializationDisabled {
            // 1. 开发构建与包管理缓存
            for rule in Self.devRules {
                if Task.isCancelled { break }
                autoreleasepool {
                    let targetPath = homeDirectory.appendingPathComponent(rule.relativePath).path
                    if rule.expandChildren {
                        let children = Self.listDirectEntries(atPath: targetPath, skipHidden: true)
                        for childName in children {
                            if Task.isCancelled { break }
                            let childPath = targetPath + "/" + childName
                            let fallbackTitle = "\(rule.displayName) · \(childName)"
                            appendIfEligible(
                                path: childPath,
                                displayName: fallbackTitle,
                                displayNameMessage: LocalizedMessage(
                                    key: rule.childTitleKey,
                                    arguments: [childName],
                                    fallback: fallbackTitle
                                ),
                                category: rule.category,
                                safety: rule.safety,
                                reason: rule.reason,
                                reasonMessage: LocalizedMessage(key: rule.reasonKey, fallback: rule.reason),
                                threshold: minItemBytes
                            )
                        }
                    } else {
                        appendIfEligible(
                            path: targetPath,
                            displayName: rule.displayName,
                            displayNameMessage: LocalizedMessage(key: rule.titleKey, fallback: rule.displayName),
                            category: rule.category,
                            safety: rule.safety,
                            reason: rule.reason,
                            reasonMessage: LocalizedMessage(key: rule.reasonKey, fallback: rule.reason),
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
                    let fallbackReason = "应用运行缓存目录，清理后应用会按需重新生成"
                    appendIfEligible(
                        path: childPath,
                        displayName: childName,
                        displayNameMessage: .literal(childName),
                        category: .appCaches,
                        safety: .safeRecommended,
                        reason: fallbackReason,
                        reasonMessage: LocalizedMessage(key: "reclaim.reason.app_cache", fallback: fallbackReason),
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
                    let fallbackReason = "当前用户的临时目录/文件（\(tempRoot)），确认无程序正在使用即可清理"
                    appendIfEligible(
                        path: childPath,
                        displayName: childName,
                        displayNameMessage: .literal(childName),
                        category: .systemTemp,
                        safety: .reviewRequired,
                        reason: fallbackReason,
                        reasonMessage: LocalizedMessage(
                            key: "reclaim.reason.temp_item",
                            arguments: [tempRoot],
                            fallback: fallbackReason
                        ),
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
                    let fallbackTitle = isDiag ? "崩溃诊断报告 (DiagnosticReports)" : childName
                    let titleMessage: LocalizedMessage = isDiag
                        ? LocalizedMessage(key: "reclaim.title.diagnostic_reports", fallback: fallbackTitle)
                        : .literal(childName)
                    let fallbackReason = isDiag
                        ? "macOS 与应用历史崩溃报告，可安全清理"
                        : "应用历史运行日志，清理后不影响应用正常使用"
                    let reasonKey = isDiag ? "reclaim.reason.diagnostic_reports" : "reclaim.reason.app_logs"
                    appendIfEligible(
                        path: childPath,
                        displayName: fallbackTitle,
                        displayNameMessage: titleMessage,
                        category: isDiag ? .crashReports : .appLogs,
                        safety: .safeRecommended,
                        reason: fallbackReason,
                        reasonMessage: LocalizedMessage(key: reasonKey, fallback: fallbackReason),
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
                    let fallbackReason = "下载目录中的 .\(ext) 安装包/镜像，软件安装完成后通常可放心清理"
                    appendIfEligible(
                        path: childPath,
                        displayName: childName,
                        displayNameMessage: .literal(childName),
                        category: .downloadsInstallers,
                        safety: .reviewRequired,
                        reason: fallbackReason,
                        reasonMessage: LocalizedMessage(
                            key: "reclaim.reason.downloads_installer",
                            arguments: [ext],
                            fallback: fallbackReason
                        ),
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
        let detailed = scanLargeFilesAndHeavyDirectoriesDetailed(
            rootURL: rootURL,
            thresholdBytes: thresholdBytes,
            maxLargeFiles: maxLargeFiles,
            maxHeavyDirectories: maxHeavyDirectories,
            progress: progress
        )
        return (detailed.largeFiles, detailed.heavyDirectories, detailed.visitedEntries)
    }

    /// 单次遍历返回大文件、直属文件密集大目录及覆盖度观测统计（截断与受限跳过目录数）。
    public func scanLargeFilesAndHeavyDirectoriesDetailed(
        rootURL: URL,
        thresholdBytes: Int64 = 100_000_000,
        maxLargeFiles: Int = 200,
        maxHeavyDirectories: Int = 120,
        progress: @escaping @Sendable (Int) -> Void = { _ in }
    ) -> (
        largeFiles: [LargeFileItem],
        heavyDirectories: [FileHeavyDirectoryItem],
        visitedEntries: Int,
        wasTruncated: Bool,
        skippedDirectoryCount: Int
    ) {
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
        var wasTruncated = false
        var skippedDirectoryCount = 0

        _ = try? DatalessPolicyGuard.withMaterializationDisabled {
            let rootFD = Darwin.open(rootPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard rootFD >= 0 else {
                if errno == EACCES || errno == EPERM {
                    skippedDirectoryCount += 1
                }
                return
            }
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
                guard !Task.isCancelled else { return 0 }
                if depth > Self.maxTraversalDepth || visitedEntries >= Self.maxVisitedEntries {
                    wasTruncated = true
                    return 0
                }

                var directFileBytes: Int64 = 0
                var directFileCount = 0
                var directFileSnapshots: [DirectFileSnapshot] = []
                var directFilesTruncated = false
                var childDirs: [PendingChildDir] = []
                var skippedSubdirCount = 0

                do {
                    try BurstVolumeScanner.enumerateBulk(
                        fd: fd,
                        buffer: buffer,
                        includeModTime: true,
                        includeLogicalSize: true
                    ) { entry in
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

                        if let name = entry.decodeName() {
                            let fullPath = dirPath == "/" ? "/" + name : dirPath + "/" + name
                            let fileIdentity = FileIdentity(volumeID: rootVolumeID, fileID: entry.fileID)
                            let isAllowed = denylist.match(path: fullPath, isDirectory: false) == nil
                            let modStamp: FileModificationStamp? = entry.modSec > 0
                                ? FileModificationStamp(seconds: entry.modSec, nanoseconds: entry.modNsec)
                                : nil

                            if dirPath != homeDirectory.path && dirPath != "/" && isAllowed {
                                if directFileSnapshots.count < Self.maxDirectFileSnapshotsPerDir {
                                    directFileSnapshots.append(
                                        DirectFileSnapshot(
                                            name: name,
                                            path: fullPath,
                                            identity: fileIdentity,
                                            allocatedBytes: fileBytes,
                                            logicalBytes: entry.logicalSize,
                                            modifiedStamp: modStamp
                                        )
                                    )
                                } else {
                                    directFilesTruncated = true
                                }
                            }

                            if fileBytes >= minKeptLargeFileBytes && isAllowed {
                                let ext = (name as NSString).pathExtension.lowercased()
                                let modDate = entry.modSec > 0
                                    ? Date(timeIntervalSince1970: Double(entry.modSec) + Double(entry.modNsec) / 1e9)
                                    : nil
                                collectedLargeFiles.append(
                                    LargeFileItem(
                                        id: fullPath,
                                        name: name,
                                        path: fullPath,
                                        parentDirectory: dirPath,
                                        fileExtension: ext,
                                        identity: fileIdentity,
                                        allocatedBytes: fileBytes,
                                        logicalBytes: entry.logicalSize,
                                        modifiedAt: modDate,
                                        modifiedStamp: modStamp
                                    )
                                )
                                if collectedLargeFiles.count >= maxLargeFiles * 2 {
                                    collectedLargeFiles.sort(by: sortLargeFiles)
                                    collectedLargeFiles.removeSubrange(maxLargeFiles...)
                                    minKeptLargeFileBytes = max(effectiveThreshold, collectedLargeFiles.last?.allocatedBytes ?? effectiveThreshold)
                                }
                            }
                        } else {
                            directFilesTruncated = true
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
                            wasTruncated = true
                            skippedSubdirCount += 1
                        }
                    }
                }
                } catch {
                    skippedDirectoryCount += 1
                }

                var childrenTotalBytes: Int64 = 0
                for child in childDirs {
                    guard !Task.isCancelled else { break }
                    if visitedEntries >= Self.maxVisitedEntries {
                        wasTruncated = true
                        break
                    }
                    let childFD = Darwin.openat(fd, child.name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                    guard childFD >= 0 else {
                        if errno == EACCES || errno == EPERM {
                            skippedDirectoryCount += 1
                        }
                        continue
                    }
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
                                modifiedAt: modDate,
                                directFiles: directFileSnapshots,
                                directFilesTruncated: directFilesTruncated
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

        return (collectedLargeFiles, collectedHeavyDirs, visitedEntries, wasTruncated, skippedDirectoryCount)
    }

    // MARK: - 分类目录体积测量与冻结清单采集

    private struct CategoryDirectorySnapshot {
        let allocatedBytes: Int64
        let frozenFiles: [DirectFileSnapshot]
        let isComplete: Bool
        let stopReason: DirectoryMeasurementStopReason?
    }

    /// 遍历单个分类目录：同步测量物理体积、记录完整度与停止原因，并冻结目录内普通文件的物理身份/逻辑长度/纳秒修改时间清单，
    /// 使清理执行器严格只移除扫描确认时存在的普通文件，彻底杜绝整目录移动带走扫描后新增内容。
    private func collectCategoryDirectorySnapshot(
        atPath path: String,
        maxDepth: Int,
        maxEntries: Int,
        maxFrozenFiles: Int
    ) -> CategoryDirectorySnapshot? {
        var rootStat = stat()
        guard Darwin.lstat(path, &rootStat) == 0,
              (rootStat.st_flags & UInt32(SF_DATALESS)) == 0,
              (rootStat.st_mode & S_IFMT) == S_IFDIR else {
            return nil
        }

        let rootFD = Darwin.open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard rootFD >= 0 else { return nil }
        defer { _ = Darwin.close(rootFD) }

        let buffer = UnsafeMutableRawBufferPointer.allocate(
            byteCount: 32 * 1024,
            alignment: MemoryLayout<UInt64>.alignment
        )
        defer { buffer.deallocate() }

        let device = rootStat.st_dev
        let volumeID = UInt64(UInt32(bitPattern: device))
        var seenHardlinks = Set<UInt64>()
        var frozenFiles: [DirectFileSnapshot] = []
        var totalBytes: Int64 = 0
        var visited = 0
        var stopReason: DirectoryMeasurementStopReason?

        func recordStop(_ reason: DirectoryMeasurementStopReason) {
            if stopReason == nil {
                stopReason = reason
            }
        }

        func walk(fd: Int32, dirPath: String, depth: Int) {
            if Task.isCancelled {
                recordStop(.cancelled)
                return
            }
            if visited >= maxEntries {
                recordStop(.entryLimitReached)
                return
            }

            var childDirs: [(name: String, expectedInode: UInt64)] = []
            do {
                try BurstVolumeScanner.enumerateBulk(
                    fd: fd,
                    buffer: buffer,
                    includeModTime: true,
                    includeLogicalSize: true,
                    shouldStop: {
                        if Task.isCancelled {
                            recordStop(.cancelled)
                            return true
                        }
                        if visited >= maxEntries {
                            recordStop(.entryLimitReached)
                            return true
                        }
                        return false
                    },
                    onError: { _ in
                        recordStop(.enumerationError)
                    }
                ) { entry in
                    guard visited < maxEntries else {
                        recordStop(.entryLimitReached)
                        return
                    }
                    visited += 1
                    guard entry.device == device,
                          (entry.flags & UInt32(SF_DATALESS)) == 0 else { return }

                    if entry.objType == VREG.rawValue {
                        if entry.linkCount > 1, seenHardlinks.count < Self.maxHardlinkEntries {
                            guard seenHardlinks.insert(entry.fileID).inserted else { return }
                        }
                        totalBytes = Self.saturatingAdd(totalBytes, entry.allocSize)
                        guard let name = entry.decodeName() else {
                            recordStop(.enumerationError)
                            return
                        }
                        let fullPath = dirPath == "/" ? "/" + name : dirPath + "/" + name
                        if denylist.match(path: fullPath, isDirectory: false) != nil {
                            return
                        }
                        if frozenFiles.count < maxFrozenFiles {
                            let modStamp: FileModificationStamp? = entry.modSec > 0
                                ? FileModificationStamp(seconds: entry.modSec, nanoseconds: entry.modNsec)
                                : nil
                            frozenFiles.append(
                                DirectFileSnapshot(
                                    name: name,
                                    path: fullPath,
                                    identity: FileIdentity(volumeID: volumeID, fileID: entry.fileID),
                                    allocatedBytes: entry.allocSize,
                                    logicalBytes: entry.logicalSize,
                                    modifiedStamp: modStamp
                                )
                            )
                        } else {
                            recordStop(.entryLimitReached)
                        }
                    } else if entry.objType == VDIR.rawValue,
                              let name = entry.decodeName() {
                        if depth >= maxDepth {
                            recordStop(.depthLimitReached)
                        } else if visited >= maxEntries {
                            recordStop(.entryLimitReached)
                        } else {
                            childDirs.append((name, entry.fileID))
                        }
                    }
                }
            } catch SpaceGuardError.cancelled {
                recordStop(.cancelled)
                return
            } catch {
                recordStop(.enumerationError)
                return
            }

            for child in childDirs {
                if Task.isCancelled {
                    recordStop(.cancelled)
                    break
                }
                if visited >= maxEntries {
                    recordStop(.entryLimitReached)
                    break
                }
                let childFD = Darwin.openat(fd, child.name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard childFD >= 0 else {
                    recordStop(.unreadableSubdirectory)
                    continue
                }
                defer { _ = Darwin.close(childFD) }
                var st = stat()
                guard Darwin.fstat(childFD, &st) == 0 else {
                    recordStop(.unreadableSubdirectory)
                    continue
                }
                guard st.st_dev == device,
                      UInt64(st.st_ino) == child.expectedInode,
                      (st.st_flags & UInt32(SF_DATALESS)) == 0 else {
                    continue
                }
                let childPath = dirPath == "/" ? "/" + child.name : dirPath + "/" + child.name
                if denylist.match(path: childPath, isDirectory: true) != nil {
                    continue
                }
                walk(fd: childFD, dirPath: childPath, depth: depth + 1)
            }
        }

        walk(fd: rootFD, dirPath: path, depth: 0)
        return CategoryDirectorySnapshot(
            allocatedBytes: totalBytes,
            frozenFiles: frozenFiles,
            isComplete: stopReason == nil,
            stopReason: stopReason
        )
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
