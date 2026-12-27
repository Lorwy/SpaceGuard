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

    /// 对应 `Localizable.xcstrings` 的分类标题键。
    public var titleKey: String { "dev.category.\(rawValue)" }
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
    public let nameMessage: LocalizedMessage
    public let version: String?
    public let category: DevEnvironmentCategory
    public let sourceBadge: String
    public let sourceBadgeMessage: LocalizedMessage
    public let path: String
    public let resolvedPath: String?
    public let identity: FileIdentity?
    public let isDirectory: Bool
    public let allocatedBytes: Int64?
    public let description: String
    public let descriptionMessage: LocalizedMessage
    public let removalKind: RemovalKind
    public let readOnlyMessage: LocalizedMessage?

    public init(
        id: String,
        name: String,
        nameMessage: LocalizedMessage? = nil,
        version: String?,
        category: DevEnvironmentCategory,
        sourceBadge: String,
        sourceBadgeMessage: LocalizedMessage? = nil,
        path: String,
        resolvedPath: String?,
        identity: FileIdentity? = nil,
        isDirectory: Bool,
        allocatedBytes: Int64?,
        description: String,
        descriptionMessage: LocalizedMessage? = nil,
        removalKind: RemovalKind,
        readOnlyMessage: LocalizedMessage? = nil
    ) {
        self.id = id
        self.name = name
        self.nameMessage = nameMessage ?? .literal(name)
        self.version = version
        self.category = category
        self.sourceBadge = sourceBadge
        self.sourceBadgeMessage = sourceBadgeMessage ?? .literal(sourceBadge)
        self.path = path
        self.resolvedPath = resolvedPath
        self.identity = identity
        self.isDirectory = isDirectory
        self.allocatedBytes = allocatedBytes
        self.description = description
        self.descriptionMessage = descriptionMessage ?? .literal(description)
        self.removalKind = removalKind
        self.readOnlyMessage = readOnlyMessage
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
                nameMessage: item.nameMessage,
                version: item.version,
                category: item.category,
                sourceBadge: item.sourceBadge,
                sourceBadgeMessage: item.sourceBadgeMessage,
                path: item.path,
                resolvedPath: item.resolvedPath,
                identity: item.identity,
                isDirectory: item.isDirectory,
                allocatedBytes: resolved,
                description: item.description,
                descriptionMessage: item.descriptionMessage,
                removalKind: item.removalKind,
                readOnlyMessage: item.readOnlyMessage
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
                        descriptionMessage: LocalizedMessage(key: "dev.desc.homebrew_formula", fallback: "通过 Homebrew 安装的命令行软件包"),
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
                        descriptionMessage: LocalizedMessage(key: "dev.desc.homebrew_cask", fallback: "通过 Homebrew Cask 安装的软件包"),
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

                let itemIdentity = FileIdentity(
                    volumeID: UInt64(UInt32(bitPattern: st.st_dev)),
                    fileID: UInt64(st.st_ino)
                )
                items.append(
                    DevEnvironmentItem(
                        id: id,
                        name: name,
                        version: nil,
                        category: .standaloneCLI,
                        sourceBadge: classified.badge,
                        sourceBadgeMessage: classified.badgeMessage,
                        path: fullPath,
                        resolvedPath: resolvedTarget,
                        identity: itemIdentity,
                        isDirectory: false,
                        allocatedBytes: size,
                        description: classified.description,
                        descriptionMessage: classified.descriptionMessage,
                        removalKind: classified.removal,
                        readOnlyMessage: classified.readOnlyMessage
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
            let readOnlyMessage: LocalizedMessage?
            if let reason = loc.readOnlyReason {
                removal = .readOnlyNotice(reason: reason)
                readOnlyMessage = .literal(reason)
            } else if let denied = denylist.match(path: loc.path, isDirectory: isDir) {
                removal = .readOnlyNotice(reason: denied.reason)
                readOnlyMessage = denied.message
            } else {
                removal = .moveToTrash
                readOnlyMessage = nil
            }

            let runtimeID = Self.runtimeID(forPath: loc.path)
            let nameMsg: LocalizedMessage = runtimeID.map {
                LocalizedMessage(key: "dev.runtime.\($0).name", fallback: loc.name)
            } ?? .literal(loc.name)
            let descMsg: LocalizedMessage = runtimeID.map {
                LocalizedMessage(key: "dev.runtime.\($0).desc", fallback: loc.description)
            } ?? .literal(loc.description)
            let runtimeIdentity = FileIdentity(
                volumeID: UInt64(UInt32(bitPattern: st.st_dev)),
                fileID: UInt64(st.st_ino)
            )
            items.append(
                DevEnvironmentItem(
                    id: id,
                    name: loc.name,
                    nameMessage: nameMsg,
                    version: nil,
                    category: .runtimeEnvironment,
                    sourceBadge: loc.source,
                    path: loc.path,
                    resolvedPath: nil,
                    identity: runtimeIdentity,
                    isDirectory: isDir,
                    allocatedBytes: size,
                    description: loc.description,
                    descriptionMessage: descMsg,
                    removalKind: removal,
                    readOnlyMessage: readOnlyMessage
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
                var jdkStat = stat()
                let jdkIdentity: FileIdentity? = Darwin.lstat(fullPath, &jdkStat) == 0
                    ? FileIdentity(
                        volumeID: UInt64(UInt32(bitPattern: jdkStat.st_dev)),
                        fileID: UInt64(jdkStat.st_ino)
                    )
                    : nil
                let jdkReadOnly = "系统级 JDK 目录，建议按需在访达中管理员删除"
                items.append(
                    DevEnvironmentItem(
                        id: id,
                        name: name,
                        version: nil,
                        category: .runtimeEnvironment,
                        sourceBadge: "Java JDK",
                        path: fullPath,
                        resolvedPath: nil,
                        identity: jdkIdentity,
                        isDirectory: true,
                        allocatedBytes: size,
                        description: "Java 开发工具包 (JDK)",
                        descriptionMessage: LocalizedMessage(key: "dev.desc.jdk", fallback: "Java 开发工具包 (JDK)"),
                        removalKind: isUserOwned ? .moveToTrash : .readOnlyNotice(reason: jdkReadOnly),
                        readOnlyMessage: isUserOwned ? nil : LocalizedMessage(key: "dev.readonly.system_jdk", fallback: jdkReadOnly)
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
            ("Gradle 依赖缓存 (~/.gradle/caches)", "\(h)/.gradle/caches", "Gradle", "仅清理 Gradle 下载依赖缓存，保留 gradle.properties 与 init.d 配置", nil),
            ("Maven 本地仓库 (~/.m2/repository)", "\(h)/.m2/repository", "Maven", "仅清理 Maven 本地依赖仓库，保留 settings.xml；若含本地发布且无法重下的私有构件请谨慎清理", nil),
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

    private static let runtimeSuffixIDs: [(suffix: String, id: String)] = [
        ("/.rustup", "rustup"),
        ("/.cargo/registry", "cargo_registry"),
        ("/.nvm/versions", "nvm"),
        ("/.local/share/fnm", "fnm"),
        ("/.volta", "volta"),
        ("/.npm", "npm"),
        ("/.pnpm-store", "pnpm"),
        ("/.yarn", "yarn"),
        ("/.bun", "bun"),
        ("/.deno", "deno"),
        ("/.pyenv/versions", "pyenv"),
        ("/miniconda3", "miniconda"),
        ("/anaconda3", "anaconda"),
        ("/.cache/pip", "pip"),
        ("/.local/share/uv", "uv"),
        ("/.cache/uv", "uv_cache"),
        ("/.local/pipx/venvs", "pipx"),
        ("/go/pkg/mod", "go_mod"),
        ("/.gradle/caches", "gradle"),
        ("/.m2/repository", "maven"),
        ("/.cocoapods", "cocoapods"),
        ("/.pub-cache", "flutter_pub"),
        ("/.rbenv/versions", "rbenv"),
        ("/.android", "android_home"),
        ("/Library/Android/sdk", "android_sdk"),
        ("/.cache/ms-playwright", "playwright"),
        ("/.cache/puppeteer", "puppeteer"),
        ("/.ollama/models", "ollama"),
        ("/.lmstudio", "lmstudio"),
        ("/.cache/huggingface", "huggingface"),
        ("/Library/Developer/Xcode/DerivedData", "xcode_derived_data"),
        ("/Library/Developer/CoreSimulator", "xcode_simulators")
    ]

    /// 供单元测试核验本扫描器使用的全部 i18n Key 均已在 `Localizable.xcstrings` 中定义。
    public static var allLocalizationKeys: [String] {
        var keys = DevEnvironmentCategory.allCases.map(\.titleKey) + [
            "dev.desc.homebrew_formula",
            "dev.desc.homebrew_cask",
            "dev.desc.jdk",
            "dev.readonly.system_jdk",
            "dev.badge.app_cli",
            "dev.desc.app_cli",
            "dev.badge.cargo_bin",
            "dev.desc.cargo_bin",
            "dev.badge.go_bin",
            "dev.desc.go_bin",
            "dev.desc.macports",
            "dev.readonly.macports",
            "dev.badge.symlink",
            "dev.desc.symlink",
            "dev.badge.standalone",
            "dev.desc.standalone"
        ]
        for entry in runtimeSuffixIDs {
            keys.append("dev.runtime.\(entry.id).name")
            keys.append("dev.runtime.\(entry.id).desc")
        }
        return keys
    }

    private static func runtimeID(forPath path: String) -> String? {
        runtimeSuffixIDs.first(where: { path.hasSuffix($0.suffix) })?.id
    }

    private struct StandaloneClassification {
        let badge: String
        let badgeMessage: LocalizedMessage
        let description: String
        let descriptionMessage: LocalizedMessage
        let removal: DevEnvironmentItem.RemovalKind
        let readOnlyMessage: LocalizedMessage?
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
            let badge = "App 命令行 (\(appName))"
            let desc = "指向已安装应用 \(appName) 内部的命令行入口"
            return StandaloneClassification(
                badge: badge,
                badgeMessage: LocalizedMessage(key: "dev.badge.app_cli", arguments: [appName], fallback: badge),
                description: desc,
                descriptionMessage: LocalizedMessage(key: "dev.desc.app_cli", arguments: [appName], fallback: desc),
                removal: .managedByApp(appPath: appPath),
                readOnlyMessage: nil
            )
        }
        if binDir.hasPrefix(homePath + "/.cargo/bin") {
            let badge = "Cargo 二进制"
            let desc = "通过 cargo install 或 rustup 安装的可执行文件"
            return StandaloneClassification(
                badge: badge,
                badgeMessage: LocalizedMessage(key: "dev.badge.cargo_bin", fallback: badge),
                description: desc,
                descriptionMessage: LocalizedMessage(key: "dev.desc.cargo_bin", fallback: desc),
                removal: .moveToTrash,
                readOnlyMessage: nil
            )
        }
        if binDir.hasPrefix(homePath + "/go/bin") {
            let badge = "Go 二进制"
            let desc = "通过 go install 编译安装的可执行文件"
            return StandaloneClassification(
                badge: badge,
                badgeMessage: LocalizedMessage(key: "dev.badge.go_bin", fallback: badge),
                description: desc,
                descriptionMessage: LocalizedMessage(key: "dev.desc.go_bin", fallback: desc),
                removal: .moveToTrash,
                readOnlyMessage: nil
            )
        }
        if binDir.hasPrefix("/opt/local/") {
            let desc = "通过 MacPorts 安装的命令行工具"
            let ro = "建议使用 sudo port uninstall \(name) 卸载"
            return StandaloneClassification(
                badge: "MacPorts",
                badgeMessage: .literal("MacPorts"),
                description: desc,
                descriptionMessage: LocalizedMessage(key: "dev.desc.macports", fallback: desc),
                removal: .readOnlyNotice(reason: ro),
                readOnlyMessage: LocalizedMessage(key: "dev.readonly.macports", arguments: [name], fallback: ro)
            )
        }
        if isSymlink, let target = resolvedPath {
            let folder = URL(fileURLWithPath: binDir).lastPathComponent
            let badge = "独立链接 (\(folder))"
            let desc = "指向 \(target) 的命令行入口"
            return StandaloneClassification(
                badge: badge,
                badgeMessage: LocalizedMessage(key: "dev.badge.symlink", arguments: [folder], fallback: badge),
                description: desc,
                descriptionMessage: LocalizedMessage(key: "dev.desc.symlink", arguments: [target], fallback: desc),
                removal: .moveToTrash,
                readOnlyMessage: nil
            )
        }
        let badge = "独立安装 (非 Brew)"
        let desc = "直接放置在 \(binDir) 的独立可执行文件（如手动下载编译的 \(name)）"
        return StandaloneClassification(
            badge: badge,
            badgeMessage: LocalizedMessage(key: "dev.badge.standalone", fallback: badge),
            description: desc,
            descriptionMessage: LocalizedMessage(key: "dev.desc.standalone", arguments: [binDir, name], fallback: desc),
            removal: .moveToTrash,
            readOnlyMessage: nil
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
