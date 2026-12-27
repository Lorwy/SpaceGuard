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
    public package(set) var frozenEntries: [DirectFileSnapshot]?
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
    public package(set) var directFiles: [DirectFileSnapshot]
    /// 枚举不完整时标记，未确认的对象永不加入清理计划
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
    /// 遍历是否取消，或调用方显式指定了会截断结果的数量限制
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

    /// 是否存在任一因读取失败而部分覆盖的大目录。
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
        var seen = Set<FileIdentity>()
        return Self.saturatingSum(largeFiles.compactMap { seen.insert($0.identity).inserted ? $0.allocatedBytes : nil })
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
    /// 提供后台任务的协作暂停点。
    public var checkpoint: @Sendable () -> Void = {}

    /// 分类完成即可向界面发出只读预览，后续遍历不会更改该清单。
    public var onCategories: @Sendable ([ReclaimCandidateItem]) -> Void = { _ in }
    public var onCategoryProgress: @Sendable (Int) -> Void = { _ in }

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
        maxLargeFiles: Int = .max,
        maxHeavyDirectories: Int = .max,
        progress: @escaping @Sendable (Int) -> Void = { _ in }
    ) -> SpaceReclaimScanResult {
        defer { MemoryFootprintRelief.releaseUnusedHeapPages() }
        return DiskIOPolicyGuard.withThrottledDiskIO(enabled: throttled) {
            let requested = largeScanRoot ?? homeDirectory
            let targetRoot = Self.canonicalizeURL(requested.path == "/" ? URL(fileURLWithPath: VolumeScanTarget.startupData) : requested)
            let reclaimItems = autoreleasepool {
                scanCategorizedReclaimables(minItemBytes: max(1, minCategoryItemBytes))
            }
            onCategories(reclaimItems)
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
        classified(minItemBytes: minItemBytes, rootsOnly: false)
    }

    /// 持久化队列只需分类入口，目录测量与清单冻结由分批扫描执行。
    package func classified(minItemBytes: Int64, rootsOnly: Bool) -> [ReclaimCandidateItem] {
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

            if isDir && rootsOnly {
                bytes = 0
                logicalBytes = nil
                modifiedStamp = nil
                frozenEntries = nil
                isComplete = true
                stopReason = nil
            } else if isDir {
                guard let snapshot = self.collectCategoryDirectorySnapshot(atPath: normalized) else { return }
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

            guard rootsOnly || bytes >= threshold else { return }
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
        maxLargeFiles: Int = .max,
        maxHeavyDirectories: Int = .max,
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
        maxLargeFiles: Int = .max,
        maxHeavyDirectories: Int = .max,
        progress: @escaping @Sendable (Int) -> Void = { _ in }
    ) -> (
        largeFiles: [LargeFileItem],
        heavyDirectories: [FileHeavyDirectoryItem],
        visitedEntries: Int,
        wasTruncated: Bool,
        skippedDirectoryCount: Int
    ) {
        let canonicalRoot = Self.canonicalizeURL(rootURL)
        let rootPath = canonicalRoot.path == "/" ? VolumeScanTarget.startupData : canonicalRoot.path
        var collectedLargeFiles: [LargeFileItem] = []
        var collectedHeavyDirs: [FileHeavyDirectoryItem] = []
        let threshold = max(1, thresholdBytes)

        let sortLargeFiles: (LargeFileItem, LargeFileItem) -> Bool = { lhs, rhs in
            if lhs.allocatedBytes != rhs.allocatedBytes { return lhs.allocatedBytes > rhs.allocatedBytes }
            return lhs.path.utf8.lexicographicallyPrecedes(rhs.path.utf8)
        }

        let sortHeavyDirs: (FileHeavyDirectoryItem, FileHeavyDirectoryItem) -> Bool = { lhs, rhs in
            if lhs.directFileBytes != rhs.directFileBytes { return lhs.directFileBytes > rhs.directFileBytes }
            return lhs.path.utf8.lexicographicallyPrecedes(rhs.path.utf8)
        }

        let stats = traverse(rootPath, category: false, progress: progress) { frame in
            let path = frame.path
            for file in frame.files where file.allocatedBytes >= threshold {
                collectedLargeFiles.append(LargeFileItem(
                    id: file.path, name: file.name, path: file.path, parentDirectory: path,
                    fileExtension: (file.name as NSString).pathExtension.lowercased(),
                    identity: file.identity, allocatedBytes: file.allocatedBytes,
                    logicalBytes: file.logicalBytes, modifiedAt: file.modifiedStamp.map {
                        Date(timeIntervalSince1970: Double($0.seconds) + Double($0.nanoseconds) / 1e9)
                    }, modifiedStamp: file.modifiedStamp
                ))
            }
            guard path != homeDirectory.path, path != "/", path != VolumeScanTarget.startupData, frame.files.count >= 2,
                  frame.direct >= threshold, !denylist.isBlocked(path: path) else { return }
            let ratio = Double(frame.direct) / Double(frame.total)
            guard ratio >= 0.40 || frame.direct / 3 >= threshold else { return }
            collectedHeavyDirs.append(FileHeavyDirectoryItem(
                id: path, name: (path as NSString).lastPathComponent, path: path,
                identity: frame.identity, directFileBytes: frame.direct, directFileCount: frame.files.count,
                subdirectoryCount: frame.subdirectories, totalSubtreeBytes: frame.total,
                directFileRatio: ratio, modifiedAt: frame.modified, directFiles: frame.files,
                directFilesTruncated: frame.incomplete
            ))
        }
        collectedLargeFiles.sort(by: sortLargeFiles)
        collectedHeavyDirs.sort(by: sortHeavyDirs)
        let files = max(0, maxLargeFiles), dirs = max(0, maxHeavyDirectories)
        let limited = collectedLargeFiles.count > files || collectedHeavyDirs.count > dirs
        return (Array(collectedLargeFiles.prefix(files)), Array(collectedHeavyDirs.prefix(dirs)),
                stats.count, limited || Task.isCancelled, stats.skipped)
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
    private func collectCategoryDirectorySnapshot(atPath path: String) -> CategoryDirectorySnapshot? {
        var entries: [DirectFileSnapshot] = []
        var bytes: Int64 = 0
        let stats = traverse(path, category: true, progress: onCategoryProgress) { frame in
            entries.append(contentsOf: frame.files)
            bytes = Self.saturatingAdd(bytes, frame.direct)
        }
        let reason: DirectoryMeasurementStopReason? = Task.isCancelled ? .cancelled :
            (stats.skipped > 0 ? .unreadableSubdirectory : nil)
        return CategoryDirectorySnapshot(allocatedBytes: bytes, frozenFiles: entries,
                                         isComplete: reason == nil, stopReason: reason)
    }

    /// 后序遍历只保留待处理目录和当前祖先，避免递归栈与打开句柄随深度耗尽。
    private final class Frame {
        let path: String
        let identity: FileIdentity
        var modified: Date?
        var files: [DirectFileSnapshot] = []
        var direct: Int64 = 0
        var total: Int64 = 0
        var subdirectories = 0
        var incomplete = false
        var entered = false

        init(_ path: String, _ identity: FileIdentity) {
            self.path = path
            self.identity = identity
        }
    }

    private func traverse(
        _ root: String, category: Bool, progress: (Int) -> Void, finish: (Frame) -> Void
    ) -> (count: Int, skipped: Int) {
        var visited = 0, skipped = 0
        var links = Set<UInt64>()
        do {
            try DatalessPolicyGuard.withMaterializationDisabled {
                var info = stat()
                guard Darwin.lstat(root, &info) == 0 else { skipped += 1; return }
                let anchor = VolumeScanTarget.identity(info)
                var stack = [Frame(root, anchor)]
                var parents: [Frame] = []
                while let frame = stack.popLast() {
                    checkpoint()
                    guard !Task.isCancelled else { break }
                    if frame.entered {
                        _ = parents.popLast()
                        finish(frame)
                        if let parent = parents.last {
                            parent.total = Self.saturatingAdd(parent.total, frame.total)
                        }
                        continue
                    }
                    var current = stat()
                    if Darwin.lstat(frame.path, &current) == 0 { frame.modified = Self.modifiedDate(from: current) }
                    frame.entered = true
                    stack.append(frame)
                    parents.append(frame)
                    do {
                        let result = try enumerateReclaimFolder(frame.path, identity: frame.identity, category: category,
                            folder: { path, key in
                                stack.append(Frame(path, key))
                            }, file: { file, linked in
                                if !linked || links.insert(file.identity.fileID).inserted {
                                    frame.direct = Self.saturatingAdd(frame.direct, file.allocatedBytes)
                                }
                                frame.files.append(file)
                            }, tick: { count in progress(visited + count) })
                        visited += result.count
                        frame.incomplete = result.incomplete
                        frame.subdirectories = result.subdirectories
                    } catch { frame.incomplete = true }
                    if frame.incomplete { skipped += 1 }
                    frame.total = frame.direct
                }
            }
        } catch { skipped += 1 }
        if !category || visited >= 4096 { progress(visited) }
        return (visited, skipped)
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

extension SpaceReclaimScanner {
    /// 大文件与大目录不进入系统、其他账户和应用数据区。分类白名单另行核验。
    package func excludesLargeScan(_ path: String) -> Bool {
        let data = VolumeScanTarget.startupData.lowercased()
        var value = path.lowercased()
        if value == data { return false }
        if value.hasPrefix(data + "/") { value.removeFirst(data.count) }
        if value.hasPrefix("/volumes/") {
            let parts = value.split(separator: "/")
            value = "/" + parts.dropFirst(2).joined(separator: "/")
        }
        let home = homeDirectory.path.lowercased()
        if value.hasPrefix("/users/"), value != home, !value.hasPrefix(home + "/") { return true }
        return [home + "/library", "/library", "/system", "/private/var/vm", "/var/vm",
                "/opt", "/usr", "/applications", "/private/var/db", "/private/var/root"].contains {
            value == $0 || value.hasPrefix($0 + "/")
        }
    }

    /// 单目录读取的工作集固定为一个 bulk 缓冲，访客同步写入工作队列或清单。
    package func enumerateReclaimFolder(
        _ path: String, identity: FileIdentity, category: Bool,
        folder: (String, FileIdentity) throws -> Void,
        file: (DirectFileSnapshot, Bool) throws -> Void,
        tick: (Int) -> Void
    ) throws -> (count: Int, incomplete: Bool, subdirectories: Int) {
        if !category && excludesLargeScan(path) { return (0, false, 0) }
        let fd = Darwin.open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else { throw VolumeScanTarget.failure("open", path, errno) }
        defer { _ = Darwin.close(fd) }
        var info = stat()
        guard Darwin.fstat(fd, &info) == 0, VolumeScanTarget.identity(info) == identity,
              info.st_flags & UInt32(SF_DATALESS) == 0 else {
            throw SpaceGuardError.toctouMismatch(path: path, reason: "Folder changed")
        }
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: Self.bulkBufferSize, alignment: 8)
        defer { buffer.deallocate() }
        var visited = 0, incomplete = false, subdirectories = 0
        let mount = path == VolumeScanTarget.startupData
        let prefix = mount || path == "/" ? "/" : path + "/"
        let state = homeDirectory.appendingPathComponent("Library/Application Support/SpaceGuard/State").path
        var failure: Error?
        try BurstVolumeScanner.enumerateBulk(
            fd: fd, buffer: buffer, includeModTime: true, includeLogicalSize: true,
            shouldStop: { failure != nil }, onError: { _ in incomplete = true }
        ) { entry in
            visited += 1
            if visited.isMultiple(of: 4096) {
                checkpoint()
                tick(visited)
                if throttled {
                    let delay = SystemLoadMonitor.shared.sample().recommendedPacingMicroseconds
                    if delay > 0 { usleep(delay) }
                }
            }
            guard entry.device == info.st_dev, entry.flags & UInt32(SF_DATALESS) == 0,
                  entry.objType == VDIR.rawValue || entry.objType == VREG.rawValue else { return }
            guard let name = entry.decodeName() else { incomplete = true; return }
            let full = prefix + name
            let key = FileIdentity(volumeID: identity.volumeID, fileID: entry.fileID)
            do {
                if entry.objType == VDIR.rawValue {
                    subdirectories += 1
                    let lower = name.lowercased()
                    if !category && ([".trash", ".trashes", ".git", ".svn", ".hg", ".spotlight-v100", ".fseventsd"].contains(lower)
                        || Self.opaquePackageSuffixes.contains(where: { lower.hasSuffix($0) })) { return }
                    guard full != state, category || !excludesLargeScan(full) else { return }
                    if denylist.match(path: full, isDirectory: false) != nil,
                       denylist.match(path: full + "/.spaceguard-traversal", isDirectory: false) != nil { return }
                    try folder(full, key)
                } else if !mount && !denylist.isBlocked(path: full, isDirectory: false) {
                    let stamp = FileModificationStamp(seconds: entry.modSec, nanoseconds: entry.modNsec)
                    try file(DirectFileSnapshot(name: name, path: full, identity: key,
                                                allocatedBytes: entry.allocSize, logicalBytes: entry.logicalSize,
                                                modifiedStamp: entry.modSec > 0 ? stamp : nil), entry.linkCount > 1)
                }
            } catch { failure = error }
        }
        if let failure { throw failure }
        return (visited, incomplete, subdirectories)
    }
}
