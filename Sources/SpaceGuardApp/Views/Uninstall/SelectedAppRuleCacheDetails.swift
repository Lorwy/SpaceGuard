import Foundation
import SpaceGuardRules
import SpaceGuardUninstaller
import SwiftUI

/// 只展示核验过的线索。不会写入任何选择、确认或清理状态。
struct SelectedAppRuleCacheDetails: View {
    typealias Row = SelectedAppRuleCacheVerifier.Row
    typealias Reader = @Sendable (URL, AppInstallationKey) async -> [Row]

    let snapshot: SelectedLocalAppPreviewController.Snapshot
    let cache: SelectedAppCacheCandidateProbe.Outcome
    let reader: Reader
    let isEnglish: Bool
    @State private var rows: [Row] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !rows.isEmpty {
                Text(isEnglish ? "Other cache clues from signed rules" : "签名规则发现的其他缓存线索")
                    .font(.headline)
                Text(isEnglish ? "Folders exist, but ownership is unverified. These folders will be kept."
                     : "目录已确认存在，但归属未核实，卸载时会保留。")
                    .foregroundStyle(.secondary)
                    .font(.caption)
                ForEach(rows, id: \.path) { row in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: row.path)
                            .font(.callout.monospaced())
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                        Text(verbatim: Self.evidenceLabel(row, isEnglish: isEnglish))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .task {
            let verified = await reader(URL(fileURLWithPath: snapshot.path, isDirectory: true), snapshot.installation)
            guard !Task.isCancelled else { return }
            rows = Self.visibleRows(verified, cache: cache, now: Date())
            // 视图由安装快照的 generation 定身份；离开或换选会取消当前任务。
            // 到期移除现有提示，不触发联网、不重复探测。
            while let expiry = rows.map(\.expiresAt).min(), !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(max(0, expiry.timeIntervalSinceNow))) }
                catch { return }
                guard !Task.isCancelled else { return }
                rows = Self.visibleRows(rows, cache: cache, now: Date())
            }
        }
    }

    nonisolated static func visibleRows(_ candidates: [Row], cache: SelectedAppCacheCandidateProbe.Outcome, now: Date) -> [Row] {
        var paths = Set<String>()
        if case let .unverified(path) = cache { paths.insert(path) }
        return candidates.filter { $0.expiresAt > now && paths.insert($0.path).inserted }
    }

    nonisolated static func evidenceLabel(_ row: Row, isEnglish: Bool) -> String {
        isEnglish
            ? "Signed rule: \(row.ruleID) · Pack \(row.packVersion)"
            : "签名规则：\(row.ruleID) · 规则包 \(row.packVersion)"
    }
}
