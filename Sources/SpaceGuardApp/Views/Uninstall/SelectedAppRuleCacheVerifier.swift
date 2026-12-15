import Foundation
import SpaceGuardRules
import SpaceGuardUninstaller

/// 仅把已激活签名规则与真实目录相交。返回值供详情展示，不构成归属或清理授权。
enum SelectedAppRuleCacheVerifier {
    struct Row: Sendable, Equatable {
        let path: String
        let ruleID: String
        let source: RuleSource
        let packVersion: String
        let expiresAt: Date
    }

    static func read(
        selectedURL: URL, expected: AppInstallationKey, rules: OTAManagerActor,
        probe: SelectedAppCacheCandidateProbe = .init()
    ) async -> [Row] {
        let lookup: @Sendable () async -> [AppCacheDiscoveryPlan] = {
            await rules.appCacheDiscoveryPlan(for: expected.bundleID)
        }
        func stillMatches() -> Bool {
            guard let current = try? SelectedAppSpotlightReader().observe(selectedURL) else { return false }
            return current.installation == expected
                && current.installation.bundleID.utf8.elementsEqual(expected.bundleID.utf8)
                && current.info.bundleID.utf8.elementsEqual(expected.bundleID.utf8)
        }
        guard !Task.isCancelled, expected.isValid, stillMatches() else { return [] }
        let plans = await lookup()
        guard !Task.isCancelled, !plans.isEmpty, stillMatches() else { return [] }
        let scan = Task.detached(priority: .userInitiated) {
            collect(plans) { leaf in probe.observeRuleCandidate(installation: expected, leafName: leaf) }
        }
        let rows = await withTaskCancellationHandler {
            await scan.value
        } onCancel: { scan.cancel() }
        // 换包、过期、取消或安装替换时不展示本轮结果，下次由新的选择重新查询。
        guard !Task.isCancelled, !rows.isEmpty, await lookup() == plans, !Task.isCancelled, stillMatches(),
              rows.allSatisfy({ $0.expiresAt > Date() }) else { return [] }
        return rows
    }

    private static func collect(
        _ plans: [AppCacheDiscoveryPlan], now: Date = Date(),
        observe: (String) -> SelectedAppCacheCandidateProbe.Outcome
    ) -> [Row] {
        var seen = Set<Data>()
        return plans.compactMap { plan in
            guard !Task.isCancelled, plan.expiresAt > now,
                  case .unverified(let path) = observe(plan.leafName),
                  seen.insert(Data(path.utf8)).inserted else { return nil }
            return Row(path: path, ruleID: plan.ruleID, source: plan.source,
                       packVersion: plan.packVersion, expiresAt: plan.expiresAt)
        }
    }
}
