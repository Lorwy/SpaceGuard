import SpaceGuardCore

/// 纯分类器。只把调用方已有的观察与受限声明相交，不访问文件系统，也不生成删除授权。
public struct RuleEngine: Sendable {
    private struct PreparedRule: Sendable {
        let evidence: RuleMatchEvidence
        let root: RulePath
    }

    private let denylist: HardcodedDenylist
    private let orderedRules: [PreparedRule]
    private let cacheRoots: [RulePath]

    public init(packs: [DeclarativeRulePack], homeDirectory: String) throws {
        guard RulePath(homeDirectory) != nil else {
            throw SpaceGuardError.invalidRulePack(reason: "无有效的主目录规则上下文")
        }
        let protection = HardcodedDenylist(homeDirectory: homeDirectory)
        guard protection.hasValidHomeDirectory, Set(packs.map(\.source.rawValue)).count == packs.count else {
            throw SpaceGuardError.invalidRulePack(reason: "规则来源存在重复的活动规则包")
        }
        // 仅在明确的本机标准缓存根下允许考虑默认勾选，根本身与其他同名目录不在此列。
        cacheRoots = ["Library/Caches", "Library/Developer/Xcode/DerivedData"].compactMap {
            RulePath(homeDirectory + "/" + $0)
        }
        denylist = protection
        var prepared: [PreparedRule] = []
        for pack in packs {
            for rule in pack.rules {
                let path = RulePath.absoluteSelector(rule.match.path, home: homeDirectory)
                guard let root = RulePath(path) else {
                    throw SpaceGuardError.invalidRulePack(reason: "无法建立明确的规则匹配根")
                }
                let couldIncludeDirectory = rule.match.scope != .exact || rule.match.entryType != .regularFile
                // 正向候选规则不可包含保护范围。只读/R4 规则可以更保守，绝不会扩大候选集。
                if rule.risk.isDeletable,
                   protection.isBlocked(path: path, isDirectory: couldIncludeDirectory) {
                    throw SpaceGuardError.invalidRulePack(reason: "规则范围与硬编码保护冲突")
                }
                prepared.append(PreparedRule(evidence: RuleMatchEvidence(source: pack.source, rule: rule), root: root))
            }
        }
        // 来源决定展示顺序；同来源按稳定 ID 排序，任何命中都不能降低最终风险。
        orderedRules = prepared.sorted { left, right in
            let lhs = left.evidence
            let rhs = right.evidence
            if lhs.source != rhs.source { return lhs.source.priority > rhs.source.priority }
            return lhs.rule.id < rhs.rule.id
        }
    }

    public func classify(_ observation: RuleObservation) -> RuleClassification {
        let couldBeDirectory = observation.fileType != .regularFile
        if denylist.isBlocked(path: observation.path, resolvedPath: observation.verifiedPath, isDirectory: couldBeDirectory) {
            let hit = denylist.match(path: observation.path, resolvedPath: observation.verifiedPath, isDirectory: couldBeDirectory)
            return protected(hit == nil ? .invalidPath : .denylist, hit: hit)
        }
        let resolved = observation.verifiedPath.flatMap(RulePath.init)
        guard let path = RulePath(observation.path), observation.verifiedPath == nil || resolved != nil else {
            return protected(.invalidPath)
        }
        if observation.minimumRisk == .r4 { return protected(.protectedRisk) }
        if observation.permission == .sipProtected { return protected(.protectedPermission) }
        if observation.residency == .dataless { return protected(.cloudPlaceholder) }
        if observation.ownership == .shared { return protected(.sharedOwnership) }

        let matches = orderedRules.compactMap { prepared -> RuleMatchEvidence? in
            let rule = prepared.evidence.rule
            guard rule.match.entryType.includes(observation.fileType), let distance = path.distance(from: prepared.root),
                  rule.match.scope.includes(distance: distance) else {
                return nil
            }
            return prepared.evidence
        }
        let maximumRisk = ([observation.minimumRisk].compactMap { $0 } + matches.map(\.rule.risk)).max()
        if maximumRisk == .r4 { return protected(.protectedRisk, matches: matches) }
        if observation.minimumRisk == .r0 || matches.contains(where: { $0.rule.risk == .r0 }) {
            return RuleClassification(
                disposition: .readOnly, effectiveRisk: .r0, highestEvidenceRisk: maximumRisk, defaultSelected: false,
                matches: matches, reasons: [.readOnlyRule], protection: nil
            )
        }
        guard let first = matches.first, var risk = maximumRisk else {
            return RuleClassification(
                disposition: .unmatched, effectiveRisk: maximumRisk, highestEvidenceRisk: maximumRisk, defaultSelected: false,
                matches: [], reasons: [], protection: nil
            )
        }

        var reasons: [RuleDecisionReason] = []
        if observation.coverage != .complete { reasons.append(.incompleteCoverage) }
        if observation.permission != .accessible { reasons.append(.permissionUnconfirmed) }
        if observation.residency != .local { reasons.append(.residencyUnknown) }
        if resolved?.distance(from: path) != 0 { reasons.append(.pathUnconfirmed) }
        if observation.fileType != .directory && observation.fileType != .regularFile {
            reasons.append(.fileTypeUnconfirmed)
        }
        if observation.ownership != .confirmedExclusive { reasons.append(.ownershipUnconfirmed) }

        if risk == .r1 {
            if observation.regeneration != .confirmedRegenerable { reasons.append(.regenerationUnconfirmed) }
            if !cacheRoots.contains(where: { (path.distance(from: $0) ?? 0) > 0 }) {
                reasons.append(.outsideKnownCacheLocation)
            }
        }
        if matches.dropFirst().contains(where: { other in
            other.rule.category != first.rule.category || other.rule.risk != first.rule.risk
                || other.rule.defaultSelected != first.rule.defaultSelected
        }) {
            reasons.append(.ruleDisagreement)
        }
        if !reasons.isEmpty { risk = risk.elevated(to: .r2) }
        return RuleClassification(
            disposition: reasons.isEmpty ? .candidate : .needsEvidence, effectiveRisk: risk, highestEvidenceRisk: maximumRisk,
            defaultSelected: reasons.isEmpty && risk.allowsDefaultSelection && first.rule.defaultSelected,
            matches: matches, reasons: reasons, protection: nil
        )
    }

    private func protected(
        _ reason: RuleDecisionReason, hit: DenylistMatch? = nil, matches: [RuleMatchEvidence] = []
    ) -> RuleClassification {
        RuleClassification(
            disposition: .protected, effectiveRisk: .r4, highestEvidenceRisk: .r4, defaultSelected: false,
            matches: matches, reasons: [reason], protection: hit
        )
    }
}
