import Foundation

/// 硬编码 Denylist 命中结果，记录触发拦截的规则与规范化路径。
public struct DenylistMatch: Sendable, Hashable {
    /// 命中的保护规则原始描述（例如 `"/System"`、`"~/.ssh"`）
    public let matchedRule: String

    /// 规范化后的待检路径
    public let normalizedPath: String

    /// 拦截原因说明（中文）
    public let reason: String

    /// 拦截原因说明（英文，默认为空时回退 `reason`）
    public let englishReason: String?

    /// 按当前语言返回本地化拦截原因。
    public func localizedReason(isEnglish: Bool) -> String {
        isEnglish ? (englishReason ?? reason) : reason
    }

    /// 创建 Denylist 命中记录。
    public init(
        matchedRule: String,
        normalizedPath: String,
        reason: String,
        englishReason: String? = nil
    ) {
        self.matchedRule = matchedRule
        self.normalizedPath = normalizedPath
        self.reason = reason
        self.englishReason = englishReason
    }
}

/// 编译期固化的不可删除路径与敏感模式护栏（Layer 0 最高优先级拦截）。
public struct HardcodedDenylist: Sendable, Hashable {
    /// 用于展开 `~` 的规范化用户主目录路径；若初始化传入了无效路径则为 `nil` 并触发 Fail-Closed 关闸
    public let homeDirectory: String?

    /// 当前 Denylist 实例是否拥有有效的主目录配置（无效配置将拒绝一切预检与删除）
    public var hasValidHomeDirectory: Bool {
        homeDirectory != nil
    }

    /// 仅保护精确路径本身、不阻断其合法非敏感子目录的规则列表
    private static let exactRuleTemplates: [(rule: String, reason: String, englishReason: String)] = [
        ("/", "系统根目录不可删除", "System root directory cannot be deleted"),
        ("~", "用户主目录不可删除", "User home directory cannot be deleted"),
        ("/Users", "系统用户根目录不可删除", "System Users directory cannot be deleted"),
        ("/Library", "系统级资源库根目录不可删除", "System Library root cannot be deleted"),
        ("~/Library", "用户资源库根目录不可删除", "User Library root cannot be deleted"),
        ("~/Library/Containers", "用户沙盒容器根目录可能包含敏感应用数据，不可整体删除", "User Containers root may hold sensitive app data and cannot be deleted as a whole"),
        ("~/Library/Group Containers", "用户共享容器根目录可能包含敏感应用数据，不可整体删除", "User Group Containers root may hold sensitive app data and cannot be deleted as a whole"),
        ("/Applications", "系统应用程序根目录不可删除", "System Applications directory cannot be deleted"),
        ("~/Applications", "用户应用程序根目录不可删除", "User Applications directory cannot be deleted"),
        ("~/.codex", "Codex 主目录不可整目录删除", "Codex home directory cannot be deleted as a whole"),
        ("~/.claude", "Claude 主目录不可整目录删除", "Claude home directory cannot be deleted as a whole"),
        ("~/.gemini", "Gemini 主目录不可整目录删除", "Gemini home directory cannot be deleted as a whole")
    ]

    /// 保护整棵子树（路径本身及其全部后代）的规则列表
    private static let subtreeRuleTemplates: [(rule: String, reason: String, englishReason: String)] = [
        ("/System", "macOS 系统核心目录受保护", "macOS core system directory is protected"),
        ("/usr", "macOS 系统 Unix 资源目录受保护", "macOS Unix system directory is protected"),
        ("/bin", "macOS 系统核心二进制目录受保护", "macOS core binary directory is protected"),
        ("/sbin", "macOS 系统管理二进制目录受保护", "macOS system admin binary directory is protected"),
        ("/dev", "macOS 设备节点目录受保护", "macOS device nodes directory is protected"),
        ("/etc", "macOS 系统配置目录受保护", "macOS system configuration directory is protected"),
        ("/private/etc", "macOS 系统配置真实目录受保护", "macOS system configuration directory is protected"),
        ("/var/db", "macOS 系统核心数据库目录受保护", "macOS core system database directory is protected"),
        ("/private/var/db", "macOS 系统核心数据库真实目录受保护", "macOS core system database directory is protected"),
        ("~/.ssh", "SSH 密钥与配置目录受保护", "SSH keys and configuration directory is protected"),
        ("~/.gnupg", "GPG 密钥环目录受保护", "GPG keyring directory is protected"),
        ("~/.aws", "AWS 凭证与配置目录受保护", "AWS credentials and configuration directory is protected"),
        ("~/.kube", "Kubernetes 集群凭证目录受保护", "Kubernetes cluster credentials directory is protected"),
        ("~/Library/Keychains", "用户钥匙串数据库受保护", "User Keychains database is protected"),
        ("/Library/Keychains", "系统钥匙串数据库受保护", "System Keychains database is protected"),
        ("~/.codex/config.toml", "Codex 核心配置文件受保护", "Codex core configuration file is protected"),
        ("~/.codex/auth.json", "Codex 认证凭证文件受保护", "Codex authentication file is protected"),
        ("~/.claude/projects", "Claude 项目上下文历史受保护", "Claude project history is protected"),
        ("~/.claude/settings.json", "Claude 核心配置文件受保护", "Claude core settings file is protected"),
        ("~/.claude.json", "Claude 全局状态配置文件受保护", "Claude global state file is protected")
    ]

    /// 微信聊天数据库子路径特征（保护 `Message` 及未明确进入安全缓存分支的容器目录，放行独立 `Caches` / `tmp`）
    private static let weChatBundleSegment = "com.tencent.xinwechat"
    private static let weChatProtectedSubdirectory = "message"
    private static let weChatSafeCacheSegments: Set<String> = ["caches", "temp", "tmp"]
    private static let weChatRuleLabel = "**/com.tencent.xinWeChat/**/Message/**"
    private static let invalidHomeRuleLabel = "<invalid-home-fail-closed>"

    /// 初始化硬编码 Denylist。
    /// - Parameter homeDirectory: 用户主目录路径，默认读取当前进程用户主目录。
    ///   若传入空字符串、纯空白、含 `\0` 字节或非绝对路径，将记录为无效配置（`homeDirectory == nil`）并在后续全部校验中 Fail-Closed 拒绝。
    public init(homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path) {
        self.homeDirectory = Self.normalizeHomeDirectory(homeDirectory)
    }

    /// 对输入路径执行严格 Fail-Closed 词法规范化。
    ///
    /// 处理流程：
    /// 1. 若当前实例主目录配置无效，直接返回 `nil`；
    /// 2. 拒绝空字符串、纯空白或包含 `\0` 字节的路径；
    /// 3. 统一 Unicode NFC；
    /// 4. 展开 `~` 与 `~/...`（拒绝歧义的 `~user` 形式及相对路径）；
    /// 5. 折叠重复斜杠 `//`、词法消解 `.` 与 `..`（不可越过根目录 `/`）、移除非根路径尾部斜杠。
    /// - Parameter rawPath: 待规范化的原始路径字符串。
    /// - Returns: 规范化后的绝对路径；若路径非法或主目录配置无效则返回 `nil`。
    public func normalizePath(_ rawPath: String) -> String? {
        guard let validHome = homeDirectory else {
            return nil
        }
        guard !rawPath.isEmpty,
              !rawPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !rawPath.contains("\0") else {
            return nil
        }

        let nfc = rawPath.precomposedStringWithCanonicalMapping
        let expanded: String
        if nfc == "~" {
            expanded = validHome
        } else if nfc.hasPrefix("~/") {
            expanded = validHome + String(nfc.dropFirst(1))
        } else if nfc.hasPrefix("/") {
            expanded = nfc
        } else {
            // 拒绝相对路径以及 `~otheruser` 等非明确绝对路径，贯彻 Fail-Closed 原则
            return nil
        }

        return Self.normalizeAbsoluteLexicalPath(expanded)
    }

    /// 校验单个路径是否命中硬编码 Denylist（含目录级祖先相交与容器边界保护）。
    /// - Parameters:
    ///   - path: 待检测路径。
    ///   - isDirectory: 目标是否为目录（或尚未证明非目录时保守传 `true`）。当为 `true` 时，若目标目录是任意受保护项的祖先目录或未识别的敏感容器边界，同样触发阻断。
    /// - Returns: 命中的规则信息；若主目录无效则返回 Fail-Closed 命中记录，若路径未命中且非畸形路径则返回 `nil`。
    public func match(path: String, isDirectory: Bool = true) -> DenylistMatch? {
        guard hasValidHomeDirectory else {
            return DenylistMatch(
                matchedRule: Self.invalidHomeRuleLabel,
                normalizedPath: path,
                reason: "Denylist 主目录配置无效，已触发 Fail-Closed 关闸",
                englishReason: "Invalid home directory configuration; blocked (Fail-Closed)"
            )
        }
        guard let normalized = normalizePath(path) else {
            return nil
        }
        let lowered = normalized.lowercased()

        // 1. 检查精确路径保护规则；若目标为目录，还需检查其是否为精确规则的祖先目录
        for entry in Self.exactRuleTemplates {
            guard let target = resolveRulePath(entry.rule)?.lowercased() else {
                continue
            }
            if lowered == target || (isDirectory && Self.isStrictAncestor(lowered, of: target)) {
                return DenylistMatch(
                    matchedRule: entry.rule,
                    normalizedPath: normalized,
                    reason: entry.reason,
                    englishReason: entry.englishReason
                )
            }
        }

        // 2. 检查整棵子树保护规则（本身、后代，以及目录场景下的祖先相交，如 `/private` 包含 `/private/etc`）
        for entry in Self.subtreeRuleTemplates {
            guard let target = resolveRulePath(entry.rule)?.lowercased() else {
                continue
            }
            if Self.matchesSubtree(path: lowered, prefix: target)
                || (isDirectory && Self.isStrictAncestor(lowered, of: target)) {
                return DenylistMatch(
                    matchedRule: entry.rule,
                    normalizedPath: normalized,
                    reason: entry.reason,
                    englishReason: entry.englishReason
                )
            }
        }

        // 3. 检查微信容器敏感数据目录及无法证明不含 `Message` 的容器祖先目录
        if Self.matchesWeChatSensitiveBoundary(loweredPath: lowered, isDirectory: isDirectory) {
            return DenylistMatch(
                matchedRule: Self.weChatRuleLabel,
                normalizedPath: normalized,
                reason: "微信聊天数据目录或包含该数据的容器目录受保护",
                englishReason: "WeChat chat database or container directory is protected"
            )
        }

        return nil
    }

    /// 同时校验符号链接原路径与解析后的目标路径（双路径防逃逸）。
    /// - Parameters:
    ///   - path: 原始观测路径。
    ///   - resolvedPath: 可选的符号链接解析后目标路径。
    ///   - isDirectory: 目标是否为目录（默认按保守的 `true` 处理）。
    /// - Returns: 任一路径命中时返回对应 `DenylistMatch`。
    public func match(path: String, resolvedPath: String?, isDirectory: Bool = true) -> DenylistMatch? {
        if let directHit = match(path: path, isDirectory: isDirectory) {
            return directHit
        }
        if let resolvedPath, let resolvedHit = match(path: resolvedPath, isDirectory: isDirectory) {
            return resolvedHit
        }
        return nil
    }

    /// 判断路径（及可选解析路径）是否应被阻断（Fail-Closed：主目录无效或畸形/非法路径同样返回 `true`）。
    /// - Parameters:
    ///   - path: 待检测路径。
    ///   - resolvedPath: 可选的解析后目标路径。
    ///   - isDirectory: 目标是否为目录（默认按保守的 `true` 处理）。
    /// - Returns: 命中保护规则、主目录无效或路径非法时返回 `true`。
    public func isBlocked(path: String, resolvedPath: String? = nil, isDirectory: Bool = true) -> Bool {
        guard hasValidHomeDirectory else {
            return true
        }
        guard normalizePath(path) != nil else {
            return true
        }
        if let resolvedPath, normalizePath(resolvedPath) == nil {
            return true
        }
        return match(path: path, resolvedPath: resolvedPath, isDirectory: isDirectory) != nil
    }

    /// 删除门禁校验：若主目录无效、路径非法或命中 Denylist 则抛出对应 `SpaceGuardError`。
    /// - Parameters:
    ///   - path: 待删除路径。
    ///   - resolvedPath: 可选的符号链接解析目标路径。
    ///   - isDirectory: 目标是否为目录（默认按保守的 `true` 处理）。
    public func validateDeletable(path: String, resolvedPath: String? = nil, isDirectory: Bool = true) throws {
        guard hasValidHomeDirectory else {
            throw SpaceGuardError.invalidPath(
                path: path,
                reason: "Denylist 主目录配置无效，已触发 Fail-Closed 关闸"
            )
        }
        guard normalizePath(path) != nil else {
            throw SpaceGuardError.invalidPath(
                path: path,
                reason: "路径为空、包含非法空字节或非绝对路径"
            )
        }
        if let resolvedPath, normalizePath(resolvedPath) == nil {
            throw SpaceGuardError.invalidPath(
                path: resolvedPath,
                reason: "解析后的目标路径为空、包含非法空字节或非绝对路径"
            )
        }
        if let hit = match(path: path, resolvedPath: resolvedPath, isDirectory: isDirectory) {
            throw SpaceGuardError.denylistBlocked(
                path: hit.normalizedPath,
                matchedRule: hit.matchedRule
            )
        }
    }

    // MARK: - 内部路径处理辅助

    private static func normalizeHomeDirectory(_ rawHome: String) -> String? {
        guard !rawHome.isEmpty,
              !rawHome.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !rawHome.contains("\0"),
              rawHome.hasPrefix("/") else {
            return nil
        }
        guard let normalized = normalizeAbsoluteLexicalPath(rawHome), normalized != "/" else {
            return nil
        }
        return normalized
    }

    private func resolveRulePath(_ template: String) -> String? {
        guard let validHome = homeDirectory else {
            return nil
        }
        if template == "~" {
            return validHome
        }
        if template.hasPrefix("~/") {
            return Self.normalizeAbsoluteLexicalPath(validHome + String(template.dropFirst(1)))
        }
        return Self.normalizeAbsoluteLexicalPath(template)
    }

    private static func normalizeAbsoluteLexicalPath(_ path: String) -> String? {
        guard path.hasPrefix("/"), !path.contains("\0") else {
            return nil
        }
        let nfc = path.precomposedStringWithCanonicalMapping
        var stack: [String] = []
        for component in nfc.split(separator: "/", omittingEmptySubsequences: true) {
            if component == "." {
                continue
            }
            if component == ".." {
                if !stack.isEmpty {
                    stack.removeLast()
                }
                continue
            }
            stack.append(String(component))
        }
        if stack.isEmpty {
            return "/"
        }
        return "/" + stack.joined(separator: "/")
    }

    private static func matchesSubtree(path: String, prefix: String) -> Bool {
        if path == prefix {
            return true
        }
        if prefix == "/" {
            return path.hasPrefix("/")
        }
        return path.hasPrefix(prefix + "/")
    }

    private static func isStrictAncestor(_ candidate: String, of target: String) -> Bool {
        if candidate == target {
            return false
        }
        if candidate == "/" {
            return target.hasPrefix("/")
        }
        return target.hasPrefix(candidate + "/")
    }

    private static func matchesWeChatSensitiveBoundary(loweredPath: String, isDirectory: Bool) -> Bool {
        let segments = loweredPath.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard let weChatIndex = segments.lastIndex(of: weChatBundleSegment) else {
            return false
        }
        let trailingSegments = Array(segments.dropFirst(weChatIndex + 1))

        // 任意情况下，只要路径包含 `Message` 段，直接阻断
        if trailingSegments.contains(weChatProtectedSubdirectory) {
            return true
        }

        // 若目标为目录且位于微信容器下，除非已明确进入独立的 `Caches` / `Temp` / `tmp` 分支，
        // 否则该目录可能包含 `Message/` 聊天数据库，按 Fail-Closed 原则拒绝整体操作
        if isDirectory {
            let entersSafeCacheBranch = trailingSegments.contains { weChatSafeCacheSegments.contains($0) }
            if !entersSafeCacheBranch {
                return true
            }
        }

        return false
    }
}
