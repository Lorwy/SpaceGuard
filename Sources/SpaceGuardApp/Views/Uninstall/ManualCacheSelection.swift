import Foundation
import SpaceGuardCore
import SpaceGuardUninstaller

/// 仅保存用户在同一次预览里勾选的行，不授权任何文件操作。
struct ManualCacheSelection {
    struct Scope: Equatable {
        let generation: UUID
        let installation: AppInstallationKey
        let appPath: Data

        init(_ snapshot: SelectedLocalAppPreviewController.Snapshot) {
            generation = snapshot.generation
            installation = snapshot.installation
            appPath = Data(snapshot.path.utf8)
        }
    }

    struct Row: Hashable {
        let path: Data
        let identity: FileIdentity

        init(path: String, identity: FileIdentity) {
            self.path = Data(path.utf8)
            self.identity = identity
        }

        init(_ proof: ManualCacheEvidence) {
            self.init(path: proof.path, identity: proof.identity)
        }
    }

    private var scope: Scope?
    private var rows = Set<Row>()
    var generation: UUID? { rows.isEmpty ? nil : scope?.generation }

    func contains(_ row: Row, in current: Scope) -> Bool {
        scope == current && rows.contains(row)
    }

    mutating func set(_ row: Row, checked: Bool, in current: Scope) {
        if scope != current {
            self = Self()
            guard checked else { return }
            scope = current
        }
        if checked { rows.insert(row) }
        else { rows.remove(row) }
    }

    /// 任一勾选行失效则整份待确认清单失效；未勾选的行绝不会进入清单。
    func freeze(in current: Scope, eligible: [Row]) -> [Row]? {
        guard !rows.isEmpty else { return [] }
        guard scope == current else { return nil }
        let ordered = rows.sorted { $0.path.lexicographicallyPrecedes($1.path) }
        var seen = Set<FileIdentity>()
        let eligibleCounts = Dictionary(eligible.map { ($0, 1) }, uniquingKeysWith: +)
        for (index, row) in ordered.enumerated() {
            guard eligibleCounts[row] == 1, seen.insert(row.identity).inserted else { return nil }
            for other in ordered[..<index] {
                guard row.path != other.path, !row.path.starts(with: other.path + Data([0x2F])) else { return nil }
            }
        }
        return ordered
    }
}
