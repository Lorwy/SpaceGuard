import Darwin
import Foundation
import SpaceGuardCore
import SpaceGuardScanner

/// 开发软件与命令行环境分类。
public enum DevEnvironmentCategory: String, CaseIterable, Identifiable, Sendable, Hashable {
    /// Homebrew Formulae 与 Casks
    case homebrew
    /// 独立安装或通过其他方式放入 PATH 的命令行工具（如手动安装的 ffmpeg、yt-dlp 等）
    case standaloneCLI
    /// 语言运行时与版本管理器环境（Rust/Cargo、Node/NVM、Python/Conda/uv、JDK、Go、Ruby、Android SDK 等）
    case runtimeEnvironment

    public var id: String { rawValue }

    public func title(isEnglish: Bool) -> String {
        switch self {
        case .homebrew:
            return isEnglish ? "Homebrew" : "Homebrew 软件包"
        case .standaloneCLI:
            return isEnglish ? "Standalone CLI Tools" : "独立命令行工具（非 Brew）"
        case .runtimeEnvironment:
            return isEnglish ? "Dev Runtimes & SDKs" : "开发运行时与环境"
        }
    }
}

/// 单个已发现的开发软件 / 命令行工具 / 运行时环境条目。
public struct DevEnvironmentItem: Identifiable, Sendable, Equatable, Hashable {
    public enum RemovalKind: Sendable, Equatable, Hashable {
        /// 通过 Homebrew 官方命令卸载（如 `brew uninstall ffmpeg` / `brew uninstall --cask ...`）
        case homebrewCommand(brewExecutable: String, arguments: [String], displayCommand: String)
        /// 独立二进制文件或用户目录环境，可直接安全移入系统废纸篓
        case moveToTrash
        /// 指向某个 `.app` 包内部的 CLI 链接或受保护环境（只读展示，建议通过对应 App 或官方工具管理）
        case managedByApp(appPath: String)
        case readOnlyNotice(reason: String)
    }

    public let id: String
    public let name: String
    public let englishName: String?
    public let version: String?
    public let category: DevEnvironmentCategory
    public let sourceBadge: String
    public let englishSourceBadge: String?
    public let path: String
    public let resolvedPath: String?
    public let isDirectory: Bool
    public let allocatedBytes: Int64?
    public let description: String
    public let englishDescription: String?
    public let removalKind: RemovalKind
    public let englishReadOnlyReason: String?

    public func localizedName(isEnglish: Bool) -> String {
        isEnglish ? (englishName ?? name) : name
    }

    public func localizedSourceBadge(isEnglish: Bool) -> String {
        isEnglish ? (englishSourceBadge ?? sourceBadge) : sourceBadge
    }

    public func localizedDescription(isEnglish: Bool) -> String {
        isEnglish ? (englishDescription ?? description) : description
    }

    public init(
        id: String,
        name: String,
        englishName: String? = nil,
        version: String?,
        category: DevEnvironmentCategory,
        sourceBadge: String,
        englishSourceBadge: String? = nil,
        path: String,
        resolvedPath: String?,
        isDirectory: Bool,
        allocatedBytes: Int64?,
        description: String,
        englishDescription: String? = nil,
        removalKind: RemovalKind,
        englishReadOnlyReason: String? = nil
    ) {
        self.id = id
        self.name = name
        self.englishName = englishName
        self.version = version
        self.category = category
        self.sourceBadge = sourceBadge
        self.englishSourceBadge = englishSourceBadge
        self.path = path
        self.resolvedPath = resolvedPath
        self.isDirectory = isDirectory
        self.allocatedBytes = allocatedBytes
        self.description = description
        self.englishDescription = englishDescription
        self.removalKind = removalKind
        self.englishReadOnlyReason = englishReadOnlyReason
    }
}

/// 开发环境扫描汇总结果。
public struct DevEnvironmentScanResult: Sendable, Equatable {
    public let items: [DevEnvironmentItem]
    public let scannedAt: Date

    public init(items: [DevEnvironmentItem], scannedAt: Date) {
        self.items = items
        self.scannedAt = scannedAt
    }

    public func updatingSizes(_ sizeMap: [String: Int64?]) -> DevEnvironmentScanResult {
        let updated = items.map { item -> DevEnvironmentItem in
            guard let resolved = sizeMap[item.id] else { return item }
            return DevEnvironmentItem(
                id: item.id,
                name: item.name,
                englishName: item.englishName,
                version: item.version,
                category: item.category,
                sourceBadge: item.sourceBadge,
                englishSourceBadge: item.englishSourceBadge,
                path: item.path,
                resolvedPath: item.resolvedPath,
                isDirectory: item.isDirectory,
                allocatedBytes: resolved,
                description: item.description,
                englishDescription: item.englishDescription,
                removalKind: item.removalKind,
                englishReadOnlyReason: item.englishReadOnlyReason
            )
        }
        return DevEnvironmentScanResult(items: updated, scannedAt: scannedAt)
    }
}

/// SpaceGuard 1.0 开发环境与命令行工具扫描器：
/// - 支持发现 **Homebrew Formulae / Casks**（直接只读扫 Cellar/Caskroom，毫秒级，不拉起缓慢的 `brew list` 子进程）；
/// - 支持发现 **非 Homebrew 独立安装的 CLI 工具**（例如用户自行下载放入 `/usr/local/bin/ffmpeg`、`~/.local/bin/ffmpeg`、`~/bin`、`/opt/local/bin` 或 `PATH` 自定义目录的二进制）；
/// - 支持发现 **语言运行时与工具链环境**（Rustup/Cargo、NVM/Node/Bun/Deno、Conda/pyenv/uv/pipx、Java JDK、Go、Ruby、Android SDK、Ollama 模型目录等）；
/// - 严格跳过 `/System`、`/usr/bin`、`/bin`、`/sbin`、`/usr/sbin` 等系统保护区。
public struct DevEnvironmentScanner: Sendable {
    public let homeDirectory: URL
    public let homebrewRoots: [URL]
    public let standaloneBinDirectories: [URL]
    public let extraRuntimeLocations: [(name: String, path: String, source: String, description: String, readOnlyReason: String?)]
    public let denylist: HardcodedDenylist

    private static let sipSystemBinPrefixes = [
        "/system/", "/usr/bin", "/bin", "/sbin", "/usr/sbin"
    ]

    public init(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        homebrewRoots: [URL]? = nil,
        standaloneBinDirectories: [URL]? = nil,
        extraRuntimeLocations: [(name: String, path: String, source: String, description: String, readOnlyReason: String?)]? = nil,
        denylist: HardcodedDenylist? = nil
    ) {
        self.homeDirectory = homeDirectory
        self.homebrewRoots = homebrewRoots ?? [
            URL(fileURLWithPath: "/opt/homebrew", isDirectory: true),
            URL(fileURLWithPath: "/usr/local", isDirectory: true)
        ]
        self.standaloneBinDirectories = standaloneBinDirectories ?? Self.defaultStandaloneBinDirectories(homeDirectory: homeDirectory)
        self.extraRuntimeLocations = extraRuntimeLocations ?? Self.defaultRuntimeLocations(homeDirectory: homeDirectory)
        self.denylist = denylist ?? HardcodedDenylist(homeDirectory: homeDirectory.path)
    }

    /// 扫描全部 Homebrew 软件包、独立安装 CLI 工具与开发运行时环境。
    public func scan(includeSizes: Bool = true) -> DevEnvironmentScanResult {
        var items: [DevEnvironmentItem] = []
        var seenIDs = Set<String>()
        var homebrewCellarPrefixes: [String] = []

        // 1. 扫描 Homebrew Formulae 与 Casks（直接只读扫 Cellar / Caskroom，毫秒级）
        for root in homebrewRoots {
            if Task.isCancelled { break }
            let cellar = root.appendingPathComponent("Cellar", isDirectory: true)
            let caskroom = root.appendingPathComponent("Caskroom", isDirectory: true)
            let brewExe = root.appendingPathComponent("bin/brew").path
            let resolvedBrew = FileManager.default.isExecutableFile(atPath: brewExe)
                ? brewExe
                : "/opt/homebrew/bin/brew"

            if let canonicalCellar = Self.canonicalDirectoryPath(cellar.path) {
                homebrewCellarPrefixes.append(canonicalCellar + "/")
            } else {
                homebrewCellarPrefixes.append(cellar.path + "/")
            }

            LeftoverDirectoryEnumerator.enumerateShallow(at: cellar) { name, fullPath in
                if Task.isCancelled { return }
                var st = stat()
                guard Darwin.lstat(fullPath, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else { return }
                let id = "brew-formula:\(fullPath)"
                guard seenIDs.insert(id).inserted else { return }
                let version = Self.latestChildDirectoryName(in: fullPath)
                let size = includeSizes ? BurstVolumeScanner.fastAllocatedBytes(atPath: fullPath) : nil
                items.append(
                    DevEnvironmentItem(
                        id: id,
                        name: name,
                        version: version,
                        category: .homebrew,
                        sourceBadge: "Homebrew Formula",
                        path: fullPath,
                        resolvedPath: nil,
                        isDirectory: true,
                        allocatedBytes: size,
                        description: "通过 Homebrew 安装的命令行软件包",
                        englishDescription: "Command-line package installed via Homebrew",
                        removalKind: .homebrewCommand(
                            brewExecutable: resolvedBrew,
                            arguments: ["uninstall", name],
                            displayCommand: "brew uninstall \(name)"
                        )
                    )
                )
            }

            LeftoverDirectoryEnumerator.enumerateShallow(at: caskroom) { name, fullPath in
                if Task.isCancelled { return }
                var st = stat()
                guard Darwin.lstat(fullPath, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else { return }
                let id = "brew-cask:\(fullPath)"
                guard seenIDs.insert(id).inserted else { return }
                let version = Self.latestChildDirectoryName(in: fullPath)
                let size = includeSizes ? BurstVolumeScanner.fastAllocatedBytes(atPath: fullPath) : nil
                items.append(
                    DevEnvironmentItem(
                        id: id,
                        name: name,
                        version: version,
                        category: .homebrew,
                        sourceBadge: "Homebrew Cask",
                        path: fullPath,
                        resolvedPath: nil,
                        isDirectory: true,
                        allocatedBytes: size,
                        description: "通过 Homebrew Cask 安装的软件包",
                        englishDescription: "Package installed via Homebrew Cask",
                        removalKind: .homebrewCommand(
                            brewExecutable: resolvedBrew,
                            arguments: ["uninstall", "--cask", name],
                            displayCommand: "brew uninstall --cask \(name)"
                        )
                    )
                )
            }
        }

        // 2. 扫描独立安装 / 其他方式安装的命令行工具（如手动放置的 ffmpeg、~/.local/bin、/usr/local/bin、MacPorts 等）
        var seenBinPaths = Set<String>()
        for binDir in standaloneBinDirectories {
            if Task.isCancelled { break }
            guard !Self.isSystemProtectedBinDir(binDir.path) else { continue }
            LeftoverDirectoryEnumerator.enumerateShallow(at: binDir) { name, fullPath in
                if Task.isCancelled { return }
                guard !seenBinPaths.contains(fullPath) else { return }
                var st = stat()
                guard Darwin.lstat(fullPath, &st) == 0 else { return }
                guard (st.st_flags & UInt32(SF_DATALESS)) == 0 else { return }
                let kind = st.st_mode & S_IFMT
                guard kind == S_IFREG || kind == S_IFLNK else { return }

                // 跳过 brew 自身和指向 Homebrew Cellar 的链接（已归入 Homebrew 列表，避免重复刷屏）
                if name == "brew" { return }
                let resolvedTarget = Self.resolveRealPathIfNeeded(fullPath, isSymlink: kind == S_IFLNK)
                if let target = resolvedTarget {
                    if homebrewCellarPrefixes.contains(where: { target.hasPrefix($0) }) {
                        return
                    }
                    // 若链接指向 /opt/homebrew/Caskroom 也已归类，跳过重复项
                    if target.contains("/Caskroom/") {
                        return
                    }
                }

                // 确认可执行（避免把普通 README 或文本文件当命令行工具）
                guard Darwin.access(fullPath, X_OK) == 0 else { return }
                seenBinPaths.insert(fullPath)

                let id = "cli:\(fullPath)"
                guard seenIDs.insert(id).inserted else { return }

                let classified = Self.classifyStandaloneBinary(
                    name: name,
                    path: fullPath,
                    resolvedPath: resolvedTarget,
                    isSymlink: kind == S_IFLNK,
                    binDir: binDir.path,
                    homePath: homeDirectory.path
                )

                let size: Int64?
                if kind == S_IFREG {
                    let (bytes, overflow) = Int64(st.st_blocks).multipliedReportingOverflow(by: 512)
                    size = overflow || bytes < 0 ? nil : bytes
                } else if let target = resolvedTarget, includeSizes {
                    size = BurstVolumeScanner.fastAllocatedBytes(atPath: target, maxDepth: 2, maxEntries: 500)
                } else {
                    size = nil
                }

                items.append(
                    DevEnvironmentItem(
                        id: id,
                        name: name,
                        version: nil,
                        category: .standaloneCLI,
                        sourceBadge: classified.badge,
                        englishSourceBadge: classified.englishBadge,
                        path: fullPath,
                        resolvedPath: resolvedTarget,
                        isDirectory: false,
                        allocatedBytes: size,
                        description: classified.description,
                        englishDescription: classified.englishDescription,
                        removalKind: classified.removal,
                        englishReadOnlyReason: classified.englishReadOnlyReason
                    )
                )
            }
        }

        // 3. 扫描语言运行时、版本管理器与常见开发 SDK 环境
        for loc in extraRuntimeLocations {
            if Task.isCancelled { break }
            var st = stat()
            guard Darwin.lstat(loc.path, &st) == 0 else { continue }
            guard (st.st_flags & UInt32(SF_DATALESS)) == 0 else { continue }
            let kind = st.st_mode & S_IFMT
            guard kind == S_IFDIR || kind == S_IFREG else { continue }
            let isDir = (kind == S_IFDIR)
            let id = "runtime:\(loc.path)"
            guard seenIDs.insert(id).inserted else { continue }

            let size = includeSizes ? BurstVolumeScanner.fastAllocatedBytes(atPath: loc.path) : nil
            let removal: DevEnvironmentItem.RemovalKind
            let englishReadOnly: String?
            if let reason = loc.readOnlyReason {
                removal = .readOnlyNotice(reason: reason)
                englishReadOnly = reason
            } else if let denied = denylist.match(path: loc.path, isDirectory: isDir) {
                removal = .readOnlyNotice(reason: denied.reason)
                englishReadOnly = denied.localizedReason(isEnglish: true)
            } else {
                removal = .moveToTrash
                englishReadOnly = nil
            }

            let englishMeta = Self.englishRuntimeMetadata(forPath: loc.path)
            items.append(
                DevEnvironmentItem(
                    id: id,
                    name: loc.name,
                    englishName: englishMeta?.name ?? loc.name,
                    version: nil,
                    category: .runtimeEnvironment,
                    sourceBadge: loc.source,
                    path: loc.path,
                    resolvedPath: nil,
                    isDirectory: isDir,
                    allocatedBytes: size,
                    description: loc.description,
                    englishDescription: englishMeta?.description ?? loc.description,
                    removalKind: removal,
                    englishReadOnlyReason: englishReadOnly
                )
            )
        }

        // 扫描已安装的 JDK（/Library/Java/JavaVirtualMachines 与 ~/Library/Java/JavaVirtualMachines）
        let jdkRoots = [
            URL(fileURLWithPath: "/Library/Java/JavaVirtualMachines", isDirectory: true),
            homeDirectory.appendingPathComponent("Library/Java/JavaVirtualMachines", isDirectory: true)
        ]
        for jdkRoot in jdkRoots {
            LeftoverDirectoryEnumerator.enumerateShallow(at: jdkRoot) { name, fullPath in
                guard name.lowercased().hasSuffix(".jdk") else { return }
                let id = "jdk:\(fullPath)"
                guard seenIDs.insert(id).inserted else { return }
                let size = includeSizes ? BurstVolumeScanner.fastAllocatedBytes(atPath: fullPath) : nil
                let isUserOwned = fullPath.hasPrefix(homeDirectory.path)
                items.append(
                    DevEnvironmentItem(
                        id: id,
                        name: name,
                        version: nil,
                        category: .runtimeEnvironment,
                        sourceBadge: "Java JDK",
                        path: fullPath,
                        resolvedPath: nil,
                        isDirectory: true,
                        allocatedBytes: size,
                        description: "Java 开发工具包 (JDK)",
                        englishDescription: "Java Development Kit (JDK)",
                        removalKind: isUserOwned ? .moveToTrash : .readOnlyNotice(reason: "系统级 JDK 目录，建议按需在访达中管理员删除"),
                        englishReadOnlyReason: isUserOwned ? nil : "System-level JDK folder; remove via Finder with administrator privileges if needed"
                    )
                )
            }
        }

        // 排序：分类序 -> 体积大优先 -> 名称升序
        let order = Dictionary(uniqueKeysWithValues: DevEnvironmentCategory.allCases.enumerated().map { ($1, $0) })
        items.sort { lhs, rhs in
            let lOrd = order[lhs.category] ?? 99
            let rOrd = order[rhs.category] ?? 99
            if lOrd != rOrd { return lOrd < rOrd }
            let lBytes = lhs.allocatedBytes ?? -1
            let rBytes = rhs.allocatedBytes ?? -1
            if lBytes != rBytes { return lBytes > rBytes }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }

        return DevEnvironmentScanResult(items: items, scannedAt: Date())
    }

    // MARK: - 默认探测位置与来源分类

    private static func defaultStandaloneBinDirectories(homeDirectory: URL) -> [URL] {
        var paths: [String] = [
            "/usr/local/bin",
            "/opt/homebrew/bin",
            "/opt/local/bin",
            homeDirectory.appendingPathComponent(".local/bin", isDirectory: true).path,
            homeDirectory.appendingPathComponent("bin", isDirectory: true).path,
            homeDirectory.appendingPathComponent(".cargo/bin", isDirectory: true).path,
            homeDirectory.appendingPathComponent("go/bin", isDirectory: true).path
        ]

        // 合并当前环境 PATH 中存在的其他非系统自定义目录（例如用户自行配置的 ffmpeg 目录）
        if let envPath = ProcessInfo.processInfo.environment["PATH"] {
            for raw in envPath.split(separator: ":").map(String.init) {
                guard raw.hasPrefix("/"), !isSystemProtectedBinDir(raw) else { continue }
                if !paths.contains(raw) {
                    paths.append(raw)
                }
            }
        }
        return paths.map { URL(fileURLWithPath: $0, isDirectory: true) }
    }

    private static func defaultRuntimeLocations(
        homeDirectory: URL
    ) -> [(name: String, path: String, source: String, description: String, readOnlyReason: String?)] {
        let h = homeDirectory.path
        return [
            ("Rust Toolchains (rustup)", "\(h)/.rustup", "Rustup", "Rust 编译器工具链与目标平台", nil),
            ("Cargo 缓存与源码注册表", "\(h)/.cargo/registry", "Cargo", "Rust Crate 下载缓存（下次构建可重下）", nil),
            ("NVM Node.js 环境", "\(h)/.nvm/versions", "NVM", "通过 NVM 安装的各版本 Node.js 运行时", nil),
            ("FNM Node.js 环境", "\(h)/.local/share/fnm", "FNM", "Fast Node Manager 安装的 Node.js 版本", nil),
            ("Volta 工具链", "\(h)/.volta", "Volta", "Node / npm / Yarn 工具链管理目录", nil),
            ("npm 隐藏缓存 (~/.npm)", "\(h)/.npm", "npm", "npm 包下载缓存（下次安装可自动重建）", nil),
            ("pnpm 隐藏存储 (~/.pnpm-store)", "\(h)/.pnpm-store", "pnpm", "pnpm 全局内容寻址包缓存", nil),
            ("Yarn 隐藏缓存 (~/.yarn)", "\(h)/.yarn", "Yarn", "Yarn 缓存与全局包目录", nil),
            ("Bun 运行时", "\(h)/.bun", "Bun", "Bun JavaScript 运行时与全局缓存", nil),
            ("Deno 运行时", "\(h)/.deno", "Deno", "Deno 运行时与依赖缓存", nil),
            ("Pyenv Python 版本", "\(h)/.pyenv/versions", "pyenv", "通过 pyenv 安装的独立 Python 环境", nil),
            ("Miniconda 环境", "\(h)/miniconda3", "Conda", "Miniconda Python 发行版与虚拟环境", nil),
            ("Anaconda 环境", "\(h)/anaconda3", "Conda", "Anaconda Python 发行版与虚拟环境", nil),
            ("pip 隐藏缓存 (~/.cache/pip)", "\(h)/.cache/pip", "pip", "Python pip 轮子与源码下载缓存", nil),
            ("uv Python 与工具链", "\(h)/.local/share/uv", "uv", "Astral uv 管理的 Python 与缓存", nil),
            ("uv 下载缓存 (~/.cache/uv)", "\(h)/.cache/uv", "uv", "Astral uv 依赖包缓存（下次可重建）", nil),
            ("pipx 隔离命令行环境", "\(h)/.local/pipx/venvs", "pipx", "通过 pipx 安装的独立 Python CLI 工具", nil),
            ("Go 模块缓存", "\(h)/go/pkg/mod", "Go", "Go 依赖模块下载缓存（构建时可重下）", nil),
            ("Gradle 隐藏缓存 (~/.gradle)", "\(h)/.gradle", "Gradle", "Gradle 依赖缓存与构建守护目录（常占数 GB）", nil),
            ("Maven 本地仓库 (~/.m2)", "\(h)/.m2", "Maven", "Maven 依赖 JAR 缓存仓库", nil),
            ("CocoaPods 隐藏缓存 (~/.cocoapods)", "\(h)/.cocoapods", "CocoaPods", "iOS / macOS CocoaPods Specs 与缓存", nil),
            ("Dart / Flutter Pub 缓存 (~/.pub-cache)", "\(h)/.pub-cache", "Flutter", "Dart 与 Flutter 第三方包缓存", nil),
            ("Ruby (rbenv)", "\(h)/.rbenv/versions", "rbenv", "通过 rbenv 安装的 Ruby 版本", nil),
            ("Android 隐藏配置与模拟器 (~/.android)", "\(h)/.android", "Android", "Android AVD 镜像、ADB 缓存与工具配置", nil),
            ("Android SDK", "\(h)/Library/Android/sdk", "Android", "Android 平台工具、模拟器与 NDK", nil),
            ("Playwright 浏览器内核 (~/.cache/ms-playwright)", "\(h)/.cache/ms-playwright", "Playwright", "Playwright 下载的无头浏览器二进制（常占数 GB）", nil),
            ("Puppeteer 浏览器缓存 (~/.cache/puppeteer)", "\(h)/.cache/puppeteer", "Puppeteer", "Puppeteer 下载的 Chromium 浏览器缓存", nil),
            ("Ollama 本地模型权重", "\(h)/.ollama/models", "Ollama", "本地大模型权重（可重新 pull，体积通常较大）", nil),
            ("LM Studio 环境与模型 (~/.lmstudio)", "\(h)/.lmstudio", "LM Studio", "LM Studio 运行时与本地模型目录", nil),
            ("HuggingFace 模型缓存", "\(h)/.cache/huggingface", "HuggingFace", "本地下载的 HuggingFace 模型与数据集缓存", nil),
            ("Xcode DerivedData", "\(h)/Library/Developer/Xcode/DerivedData", "Xcode", "Xcode 编译中间产物（下次构建自动重建）", nil),
            ("Xcode iOS 模拟器镜像", "\(h)/Library/Developer/CoreSimulator", "Xcode", "CoreSimulator 运行时与模拟器设备数据", nil)
        ]
    }

    private static func englishRuntimeMetadata(forPath path: String) -> (name: String, description: String)? {
        let suffixes: [(suffix: String, name: String, description: String)] = [
            ("/.rustup", "Rust Toolchains (rustup)", "Rust compiler toolchains and targets"),
            ("/.cargo/registry", "Cargo Registry & Cache", "Rust crate download cache (re-downloaded on build)"),
            ("/.nvm/versions", "NVM Node.js Runtimes", "Node.js versions managed by NVM"),
            ("/.local/share/fnm", "FNM Node.js Runtimes", "Node.js versions managed by Fast Node Manager"),
            ("/.volta", "Volta Toolchain", "Volta Node / npm / Yarn toolchain manager"),
            ("/.npm", "npm Cache (~/.npm)", "npm package download cache (rebuilt automatically)"),
            ("/.pnpm-store", "pnpm Store (~/.pnpm-store)", "pnpm global content-addressable package store"),
            ("/.yarn", "Yarn Cache (~/.yarn)", "Yarn cache and global packages"),
            ("/.bun", "Bun Runtime", "Bun JavaScript runtime and global cache"),
            ("/.deno", "Deno Runtime", "Deno runtime and dependency cache"),
            ("/.pyenv/versions", "Pyenv Python Versions", "Standalone Python runtimes managed by pyenv"),
            ("/miniconda3", "Miniconda Environment", "Miniconda Python distribution and virtual environments"),
            ("/anaconda3", "Anaconda Environment", "Anaconda Python distribution and virtual environments"),
            ("/.cache/pip", "pip Cache (~/.cache/pip)", "Python pip wheel and source download cache"),
            ("/.local/share/uv", "uv Python & Toolchains", "Python versions and tools managed by Astral uv"),
            ("/.cache/uv", "uv Download Cache (~/.cache/uv)", "Astral uv package cache (rebuildable)"),
            ("/.local/pipx/venvs", "pipx CLI Environments", "Isolated Python CLI tools installed via pipx"),
            ("/go/pkg/mod", "Go Module Cache", "Go dependency module cache (re-downloaded on build)"),
            ("/.gradle", "Gradle Cache (~/.gradle)", "Gradle dependency cache and daemon data"),
            ("/.m2", "Maven Repository (~/.m2)", "Local Maven JAR dependency cache"),
            ("/.cocoapods", "CocoaPods Cache (~/.cocoapods)", "iOS / macOS CocoaPods specs and cache"),
            ("/.pub-cache", "Dart / Flutter Pub Cache (~/.pub-cache)", "Third-party Dart and Flutter package cache"),
            ("/.rbenv/versions", "Ruby (rbenv)", "Ruby versions installed via rbenv"),
            ("/.android", "Android Config & AVDs (~/.android)", "Android emulator AVD images, ADB cache, and config"),
            ("/Library/Android/sdk", "Android SDK", "Android platform tools, emulator, and NDK"),
            ("/.cache/ms-playwright", "Playwright Browsers (~/.cache/ms-playwright)", "Headless browser binaries downloaded by Playwright"),
            ("/.cache/puppeteer", "Puppeteer Browser Cache (~/.cache/puppeteer)", "Chromium browser cache downloaded by Puppeteer"),
            ("/.ollama/models", "Ollama Local Models", "Local LLM weights (re-pullable, typically large)"),
            ("/.lmstudio", "LM Studio Runtime & Models (~/.lmstudio)", "LM Studio runtime and local model files"),
            ("/.cache/huggingface", "HuggingFace Model Cache", "Locally cached HuggingFace models and datasets"),
            ("/Library/Developer/Xcode/DerivedData", "Xcode DerivedData", "Xcode build intermediates (rebuilt automatically)"),
            ("/Library/Developer/CoreSimulator", "Xcode iOS Simulators", "CoreSimulator runtimes and simulator devices")
        ]
        return suffixes.first(where: { path.hasSuffix($0.suffix) }).map { ($0.name, $0.description) }
    }

    private struct StandaloneClassification {
        let badge: String
        let englishBadge: String
        let description: String
        let englishDescription: String
        let removal: DevEnvironmentItem.RemovalKind
        let englishReadOnlyReason: String?
    }

    private static func classifyStandaloneBinary(
        name: String,
        path: String,
        resolvedPath: String?,
        isSymlink: Bool,
        binDir: String,
        homePath: String
    ) -> StandaloneClassification {
        if let target = resolvedPath, let appRange = target.range(of: ".app/") {
            let appPath = String(target[..<appRange.upperBound].dropLast())
            let appName = URL(fileURLWithPath: appPath).deletingPathExtension().lastPathComponent
            return StandaloneClassification(
                badge: "App 命令行 (\(appName))",
                englishBadge: "App CLI (\(appName))",
                description: "指向已安装应用 \(appName) 内部的命令行入口",
                englishDescription: "CLI entry point inside installed app \(appName)",
                removal: .managedByApp(appPath: appPath),
                englishReadOnlyReason: nil
            )
        }
        if binDir.hasPrefix(homePath + "/.cargo/bin") {
            return StandaloneClassification(
                badge: "Cargo 二进制",
                englishBadge: "Cargo Binary",
                description: "通过 cargo install 或 rustup 安装的可执行文件",
                englishDescription: "Executable installed via cargo install or rustup",
                removal: .moveToTrash,
                englishReadOnlyReason: nil
            )
        }
        if binDir.hasPrefix(homePath + "/go/bin") {
            return StandaloneClassification(
                badge: "Go 二进制",
                englishBadge: "Go Binary",
                description: "通过 go install 编译安装的可执行文件",
                englishDescription: "Executable installed via go install",
                removal: .moveToTrash,
                englishReadOnlyReason: nil
            )
        }
        if binDir.hasPrefix("/opt/local/") {
            return StandaloneClassification(
                badge: "MacPorts",
                englishBadge: "MacPorts",
                description: "通过 MacPorts 安装的命令行工具",
                englishDescription: "Command-line tool installed via MacPorts",
                removal: .readOnlyNotice(reason: "建议使用 sudo port uninstall \(name) 卸载"),
                englishReadOnlyReason: "Recommended to uninstall via: sudo port uninstall \(name)"
            )
        }
        if isSymlink, let target = resolvedPath {
            let folder = URL(fileURLWithPath: binDir).lastPathComponent
            return StandaloneClassification(
                badge: "独立链接 (\(folder))",
                englishBadge: "Symlink (\(folder))",
                description: "指向 \(target) 的命令行入口",
                englishDescription: "Command-line symlink pointing to \(target)",
                removal: .moveToTrash,
                englishReadOnlyReason: nil
            )
        }
        return StandaloneClassification(
            badge: "独立安装 (非 Brew)",
            englishBadge: "Standalone (Non-Brew)",
            description: "直接放置在 \(binDir) 的独立可执行文件（如手动下载编译的 \(name)）",
            englishDescription: "Standalone executable placed directly in \(binDir) (e.g. manually installed \(name))",
            removal: .moveToTrash,
            englishReadOnlyReason: nil
        )
    }

    private static func isSystemProtectedBinDir(_ path: String) -> Bool {
        let lowered = path.lowercased()
        return sipSystemBinPrefixes.contains { prefix in
            lowered == prefix || lowered.hasPrefix(prefix + "/") || (prefix.hasSuffix("/") && lowered.hasPrefix(prefix))
        }
    }

    private static func latestChildDirectoryName(in path: String) -> String? {
        guard let children = try? FileManager.default.contentsOfDirectory(atPath: path) else { return nil }
        return children
            .filter { !$0.hasPrefix(".") }
            .sorted { $0.localizedStandardCompare($1) == .orderedDescending }
            .first
    }

    private static func canonicalDirectoryPath(_ path: String) -> String? {
        guard let ptr = Darwin.realpath(path, nil) else { return nil }
        defer { free(ptr) }
        return String(cString: ptr)
    }

    private static func resolveRealPathIfNeeded(_ path: String, isSymlink: Bool) -> String? {
        guard isSymlink else { return nil }
        guard let ptr = Darwin.realpath(path, nil) else { return nil }
        defer { free(ptr) }
        return String(cString: ptr)
    }
}
