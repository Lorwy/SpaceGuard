import Foundation

/// 来自已激活签名包的单条待核实线索，不证明目录存在、归属、可再生性或清理权限。
package struct AppCacheDiscoveryPlan: Sendable, Equatable {
    package enum Status: Sendable { case unverified }

    package let leafName: String
    package let ruleID: String
    package let source: RuleSource
    package let packVersion: String
    package let expiresAt: Date
    package let status = Status.unverified

    /// 仅该文件内的管理器投影能创建，外部不能把普通 JSON 或来源标签当成验签。
    fileprivate init(leafName: String, ruleID: String, version: String, expiresAt: Date) {
        self.leafName = leafName
        self.ruleID = ruleID
        self.source = .ota
        self.packVersion = version
        self.expiresAt = expiresAt
    }
}

extension OTAManagerActor {
    /// 只投影调用时有效的签名规则。按叶名字节序最多返回 16 项，重复叶取最小规则 ID。
    /// 不探测实际目录；消费方需在换包、过期或换选后重新查询，不能将结果用于授权。
    package func appCacheDiscoveryPlan(for bundleID: String) -> [AppCacheDiscoveryPlan] {
        guard bundleID.utf8.count <= 128, bundleID.contains("."),
              bundleID.split(separator: ".", omittingEmptySubsequences: false).allSatisfy(Self.safeSegment),
              let snapshot = activeDiscoverySnapshot(),
              let root = RulePath(snapshot.home + "/Library/Caches") else { return [] }

        var byLeaf: [String: String] = [:]
        // 只有 app-cache-discovery. 命名空间下的规则可用于发现，不将普通分类规则升级为线索。
        let prefix = "app-cache-discovery."
        for rule in snapshot.pack.rules {
            guard rule.id.hasPrefix(prefix), rule.id.count > prefix.count,
                  rule.owner == bundleID, rule.category == .cache,
                  rule.match.scope == .exact, rule.match.entryType == .directory else { continue }
            let path = RulePath.absoluteSelector(rule.match.path, home: snapshot.home)
            guard let parsed = RulePath(path), parsed.distance(from: root) == 1,
                  let leaf = parsed.components.last, leaf.utf8.count <= 255, leaf.utf8.allSatisfy({ $0 < 128 }),
                  leaf.utf8.elementsEqual(bundleID.utf8)
                    || (leaf.utf8.starts(with: (bundleID + ".").utf8)
                        && Self.safeSegment(leaf.dropFirst(bundleID.count + 1))) else { continue }

            // 仅用规则的目标类型做静态冲突检查，不伪造权限、覆盖、所有权或路径核验。
            let decision = snapshot.engine.classify(RuleObservation(path: path, fileType: .directory))
            guard decision.disposition == .needsEvidence, !decision.reasons.contains(.ruleDisagreement),
                  decision.matches.allSatisfy({ $0.rule.owner == nil || $0.rule.owner == bundleID })
            else { continue }
            let name = String(leaf)
            byLeaf[name] = min(byLeaf[name] ?? rule.id, rule.id)
        }
        return byLeaf.sorted { $0.key < $1.key }.prefix(16).map { leaf, ruleID in
            AppCacheDiscoveryPlan(leafName: leaf, ruleID: ruleID,
                                  version: snapshot.pack.packVersion, expiresAt: snapshot.expiry)
        }
    }

    private static func safeSegment(_ value: Substring) -> Bool {
        !value.isEmpty && value.utf8.allSatisfy {
            switch $0 {
            case 45, 48...57, 65...90, 97...122: true
            default: false
            }
        }
    }
}
