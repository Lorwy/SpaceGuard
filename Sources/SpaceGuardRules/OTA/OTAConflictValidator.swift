import Foundation
import SpaceGuardCore

/// OTA 规则包静态冲突扫描器与四层优先级合成器。
///
/// 职责：
/// 1. 校验用户主目录上下文有效；
/// 2. 对 OTA 候选规则包执行全量 `HardcodedDenylist` 冲突与不规范路径扫描；
/// 3. 按 `HardcodedDenylist (R4)` > `local` > `ota` > `builtin` 优先级构建不可变 `RuleEngine`。
public struct OTAConflictValidator: Sendable {
    /// 规范化规则路径所用的用户主目录
    public let homeDirectory: String

    /// 创建 OTA 冲突扫描器。
    public init(homeDirectory: String) {
        self.homeDirectory = homeDirectory
    }

    /// 校验候选 OTA 规则包并构建四层合并 `RuleEngine`。
    /// - Parameters:
    ///   - builtinPack: 内置基础规则包（`source == .builtIn`）。
    ///   - localPack: 可选的本机覆盖规则包（`source == .local`）。
    ///   - otaPack: 可选的已验签 OTA 规则包（`source == .ota`）。
    /// - Returns: 已通过 Denylist 冲突检查的四层合并 `RuleEngine`。
    public func validateAndBuildEngine(
        builtinPack: DeclarativeRulePack,
        localPack: DeclarativeRulePack?,
        otaPack: DeclarativeRulePack?
    ) throws -> RuleEngine {
        guard builtinPack.source == .builtIn else {
            throw SpaceGuardError.invalidRulePack(reason: "内置规则包来源必须为 builtIn")
        }
        if let localPack, localPack.source != .local {
            throw SpaceGuardError.invalidRulePack(reason: "本地规则包来源必须为 local")
        }

        let denylist = HardcodedDenylist(homeDirectory: homeDirectory)
        guard denylist.hasValidHomeDirectory else {
            throw SpaceGuardError.invalidRulePack(reason: "主目录配置无效，触发 Fail-Closed 关闸")
        }

        if let otaPack {
            try validateOTAPack(otaPack, against: denylist)
        }

        // 四层优先级：HardcodedDenylist (R4) > local > ota > builtin
        var packs: [DeclarativeRulePack] = []
        if let localPack {
            packs.append(localPack)
        }
        if let otaPack {
            packs.append(otaPack)
        }
        packs.append(builtinPack)

        return try RuleEngine(packs: packs, homeDirectory: homeDirectory)
    }

    /// 对 OTA 规则包执行整包强安全检查（任一规则违例即整包拒收）。
    private func validateOTAPack(
        _ pack: DeclarativeRulePack,
        against denylist: HardcodedDenylist
    ) throws {
        guard pack.source == .ota else {
            throw SpaceGuardError.invalidRulePack(reason: "OTA 规则包来源必须为 ota")
        }
        guard pack.schemaVersion == 1 else {
            throw SpaceGuardError.invalidRulePack(reason: "OTA 规则包 Schema 版本必须为 1")
        }

        for rule in pack.rules {
            guard !rule.defaultSelected else {
                throw SpaceGuardError.invalidRulePack(reason: "OTA 规则禁止开启 defaultSelected")
            }
            guard RulePath.isValidSelector(rule.match.path) else {
                throw SpaceGuardError.invalidRulePack(reason: "OTA 规则包含不规范或不确定路径: \(rule.match.path)")
            }

            let resolvedSelector = RulePath.absoluteSelector(rule.match.path, home: homeDirectory)
            guard RulePath(resolvedSelector) != nil else {
                throw SpaceGuardError.invalidRulePack(reason: "OTA 规则无法解析为明确绝对路径: \(rule.match.path)")
            }

            let couldIncludeDirectory = rule.match.scope != .exact || rule.match.entryType != .regularFile
            if denylist.isBlocked(path: resolvedSelector, isDirectory: couldIncludeDirectory) {
                if let hit = denylist.match(path: resolvedSelector, isDirectory: couldIncludeDirectory) {
                    throw SpaceGuardError.denylistBlocked(path: hit.normalizedPath, matchedRule: hit.matchedRule)
                }
                throw SpaceGuardError.invalidPath(path: resolvedSelector, reason: "OTA 规则路径触发硬编码保护")
            }
        }
    }
}
