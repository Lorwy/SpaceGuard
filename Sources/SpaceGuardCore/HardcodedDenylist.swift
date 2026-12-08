import Foundation

/// 硬编码 Denylist 命中结果，记录触发拦截的规则与规范化路径。
public struct DenylistMatch: Sendable, Hashable {
    /// 命中的保护规则原始描述（例如 `"/System"`、`"~/.ssh"`）
    public let matchedRule: String

    /// 规范化后的待检路径
    public let normalizedPath: String

    /// 拦截原因说明
    public let reason: String

    /// 创建 Denylist 命中记录。
    public init(matchedRule: String, normalizedPath: String, reason: String) {
        self.matchedRule = matchedRule
        self.normalizedPath = normalizedPath
        self.reason = reason
    }
}

/// 编译期固化的不可删除路径与敏感模式护栏（Layer 0 最高优先级拦截）。
public struct HardcodedDenylist: Sendable, Hashable {
    /// 用于展开 `~` 的用户主目录路径（支持在单元测试中注入确定性路径）
    public let homeDirectory: String

    /// 仅保护精确路径本身、不阻断其合法子目录的规则列表
    private static let exactRuleTemplates: [(rule: String, reason: String)] = [
        ("/", "系统根目录不可删除"),
        ("~", "用户主目录不可删除"),
        ("/Users", "系统用户根目录不可删除"),
        ("/Library", "系统级资源库根目录不可删除"),
        ("~/Library", "用户资源库根目录不可删除"),
        ("/Applications", "系统应用程序根目录不可删除"),
        ("~/Applications", "用户应用程序根目录不可删除"),
        ("~/.codex", "Codex 主目录不可整目录删除"),
        ("~/.claude", "Claude 主目录不可整目录删除"),
        ("~/.gemini", "Gemini 主目录不可整目录删除")
    ]

    /// 保护整棵子树（路径本身及其全部后代）的规则列表
    private static let subtreeRuleTemplates: [(rule: String, reason: String)] = [
        ("/System", "macOS 系统核心目录受保护"),
        ("/usr", "macOS 系统 Unix 资源目录受保护"),
        ("/bin", "macOS 系统核心二进制目录受保护"),
        ("/sbin", "macOS 系统管理二进制目录受保护"),
        ("/dev", "macOS 设备节点目录受保护"),
        ("/etc", "macOS 系统配置目录受保护"),
        ("/private/etc", "macOS 系统配置真实目录受保护"),
        ("/var/db", "macOS 系统核心数据库目录受保护"),
        ("/private/var/db", "macOS 系统核心数据库真实目录受保护"),
        ("~/.ssh", "SSH 密钥与配置目录受保护"),
        ("~/.gnupg", "GPG 密钥环目录受保护"),
        ("~/.aws", "AWS 凭证与配置目录受保护"),
        ("~/.kube", "Kubernetes 集群凭证目录受保护"),
        ("~/Library/Keychains", "用户钥匙串数据库受保护"),
        ("/Library/Keychains", "系统钥匙串数据库受保护"),
        ("~/.codex/config.toml", "Codex 核心配置文件受保护"),
        ("~/.codex/auth.json", "Codex 认证凭证文件受保护"),
        ("~/.claude/projects", "Claude 项目上下文历史受保护"),
        ("~/.claude/settings.json", "Claude 核心配置文件受保护"),
        ("~/.claude.json", "Claude 全局状态配置文件受保护")
    ]

    /// 微信聊天数据库子路径特征（保护 `Message` 段及其全部后代，放行独立 `Caches` / `Temp`）
    private static let weChatBundleSegment = "com.tencent.xinwechat"
    private static let weChatProtectedSubdirectory = "message"
    private static let weChatRuleLabel = "**/com.tencent.xinWeChat/**/Message/**"

    /// 初始化硬编码 Denylist。
    /// - Parameter homeDirectory: 用户主目录路径，默认读取当前进程用户主目录。
    public init(homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path) {
        self.homeDirectory = Self.normalizeAbsoluteLexicalPath(homeDirectory) ?? "/"
    }

    /// 对输入路径执行严格 Fail-Closed 词法规范化。
    ///
    /// 处理流程：
    /// 1. 拒绝空字符串、纯空白或包含 `\0` 字节的路径；
    /// 2. 统一 Unicode NFC；
    /// 3. 展开 `~` 与 `~/...`（拒绝歧义的 `~user` 形式及相对路径）；
    /// 4. 折叠重复斜杠 `//`、词法消解 `.` 与 `..`（不可越过根目录 `/`）、移除非根路径尾部斜杠。
    /// - Parameter rawPath: 待规范化的原始路径字符串。
    /// - Returns: 规范化后的绝对路径；若路径非法则返回 `nil`。
    public func normalizePath(_ rawPath: String) -> String? {
        guard !rawPath.isEmpty,
              !rawPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !rawPath.contains("\0") else {
            return nil
        }

        let nfc = rawPath.precomposedStringWithCanonicalMapping
        let expanded: String
        if nfc == "~" {
            expanded = homeDirectory
        } else if nfc.hasPrefix("~/") {
            expanded = homeDirectory + String(nfc.dropFirst(1))
        } else if nfc.hasPrefix("/") {
            expanded = nfc
        } else {
            // 拒绝相对路径以及 `~otheruser` 等非明确绝对路径，贯彻 Fail-Closed 原则
            return nil
        }

        return Self.normalizeAbsoluteLexicalPath(expanded)
    }

    /// 校验单个路径是否命中硬编码 Denylist。
    /// - Parameter path: 待检测路径。
    /// - Returns: 命中的规则信息；未命中或路径无法规范化时返回 `nil`。
    public func match(path: String) -> DenylistMatch? {
        guard let normalized = normalizePath(path) else {
            return nil
        }
        let lowered = normalized.lowercased()

        // 1. 检查仅精确路径保护规则
        for entry in Self.exactRuleTemplates {
            guard let target = resolveRulePath(entry.rule)?.lowercased() else {
                continue
            }
            if lowered == target {
                return DenylistMatch(
                    matchedRule: entry.rule,
                    normalizedPath: normalized,
                    reason: entry.reason
                )
            }
        }

        // 2. 检查整棵子树保护规则（强制路径段边界，避免 `/usr` 误伤 `/Users`）
        for entry in Self.subtreeRuleTemplates {
            guard let target = resolveRulePath(entry.rule)?.lowercased() else {
                continue
            }
            if Self.matchesSubtree(path: lowered, prefix: target) {
                return DenylistMatch(
                    matchedRule: entry.rule,
                    normalizedPath: normalized,
                    reason: entry.reason
                )
            }
        }

        // 3. 检查微信容器内 `Message` 聊天数据库目录段及其全部后代
        if Self.matchesWeChatMessageSubtree(loweredPath: lowered) {
            return DenylistMatch(
                matchedRule: Self.weChatRuleLabel,
                normalizedPath: normalized,
                reason: "微信聊天数据目录受保护"
            )
        }

        return nil
    }

    /// 同时校验符号链接原路径与解析后的目标路径（双路径防逃逸）。
    /// - Parameters:
    ///   - path: 原始观测路径。
    ///   - resolvedPath: 可选的符号链接解析后目标路径。
    /// - Returns: 任一路径命中时返回对应 `DenylistMatch`。
    public func match(path: String, resolvedPath: String?) -> DenylistMatch? {
        if let directHit = match(path: path) {
            return directHit
        }
        if let resolvedPath, let resolvedHit = match(path: resolvedPath) {
            return resolvedHit
        }
        return nil
    }

    /// 判断路径（及可选解析路径）是否应被阻断（Fail-Closed：畸形/非法路径同样返回 `true`）。
    /// - Parameters:
    ///   - path: 待检测路径。
    ///   - resolvedPath: 可选的解析后目标路径。
    /// - Returns: 命中保护规则或路径非法时返回 `true`。
    public func isBlocked(path: String, resolvedPath: String? = nil) -> Bool {
        guard normalizePath(path) != nil else {
            return true
        }
        if let resolvedPath, normalizePath(resolvedPath) == nil {
            return true
        }
        return match(path: path, resolvedPath: resolvedPath) != nil
    }

    /// 删除门禁校验：若路径非法或命中 Denylist 则抛出对应 `SpaceGuardError`。
    /// - Parameters:
    ///   - path: 待删除路径。
    ///   - resolvedPath: 可选的符号链接解析目标路径。
    public func validateDeletable(path: String, resolvedPath: String? = nil) throws {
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
        if let hit = match(path: path, resolvedPath: resolvedPath) {
            throw SpaceGuardError.denylistBlocked(
                path: hit.normalizedPath,
                matchedRule: hit.matchedRule
            )
        }
    }

    // MARK: - 内部路径处理辅助

    private func resolveRulePath(_ template: String) -> String? {
        if template == "~" {
            return homeDirectory
        }
        if template.hasPrefix("~/") {
            return Self.normalizeAbsoluteLexicalPath(homeDirectory + String(template.dropFirst(1)))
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

    private static func matchesWeChatMessageSubtree(loweredPath: String) -> Bool {
        let segments = loweredPath.split(separator: "/", omittingEmptySubsequences: true)
        guard let weChatIndex = segments.firstIndex(of: Substring(weChatBundleSegment)) else {
            return false
        }
        let afterWeChat = segments.index(after: weChatIndex)
        guard afterWeChat < segments.endIndex else {
            return false
        }
        return segments[afterWeChat...].contains(Substring(weChatProtectedSubdirectory))
    }
}
