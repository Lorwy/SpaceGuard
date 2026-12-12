import Foundation
import SpaceGuardCore
import SpaceGuardStorage

/// 从生产者已绑定的单次限定目录观测提取名称线索。上下文不是授权，也不能用 ScanResult 自行补齐。
struct LeftoverObservationCandidateExtractor {
    struct Scope: Sendable {
        let path: String
        let rootIdentity: FileIdentity
        let volumeUUID: UUID
        let generation: UUID
    }

    enum Eligibility: Sendable {
        /// 同轮来源已核对对象与本地性，且没有已知保护、共享或活动引用；仍然不是归属证据。
        case eligibleForObservation
        case excluded
        case unknown
    }

    struct Observation: Sendable {
        let node: FileNode
        let eligibility: Eligibility
    }

    struct Snapshot: Sendable {
        let scope: Scope
        let status: ScanStatus
        /// 仅指根的直接子项列表，不是全盘或任何子树的覆盖证明。
        let hasCompleteDirectListing: Bool
        let observations: [Observation]
    }

    struct PathClue: Equatable, Sendable {
        let path: String
    }

    enum Result: Equatable, Sendable {
        case unavailable
        case staleOrOutOfScope
        case cancelled
        case incomplete
        case conflict
        case observed([PathClue])
    }

    static let maximumObservations = 4_096

    /// 只支持本地用户缓存根下与已确认应用 ID 同名的直接目录；不推断关联或创建可执行候选。
    static func extract(
        confirmedBundleID: String,
        expectedScope: Scope?,
        snapshot: Snapshot?,
        denylist: HardcodedDenylist
    ) -> Result {
        guard !Task.isCancelled else { return .cancelled }
        guard let snapshot, let expectedScope, let home = denylist.homeDirectory,
              isBundleIDComponent(confirmedBundleID) else { return .unavailable }
        let root = home + "/Library/Caches"
        guard equalBytes(expectedScope.path, root),
              equalBytes(snapshot.scope.path, root),
              expectedScope.rootIdentity == snapshot.scope.rootIdentity,
              expectedScope.rootIdentity.volumeID != 0, expectedScope.rootIdentity.fileID != 0,
              expectedScope.volumeUUID == snapshot.scope.volumeUUID,
              expectedScope.generation == snapshot.scope.generation else { return .staleOrOutOfScope }
        if snapshot.status == .cancelled { return .cancelled }
        guard snapshot.status == .completed else { return .unavailable }
        guard snapshot.hasCompleteDirectListing,
              snapshot.observations.count <= maximumObservations else { return .incomplete }

        var exactMatch: Observation?
        var seenNames = Set<Data>()
        var observedDirectories = Set<FileIdentity>()
        var repeatedDirectories = Set<FileIdentity>()
        for observation in snapshot.observations {
            guard !Task.isCancelled else { return .cancelled }
            let node = observation.node
            guard node.identity.volumeID == expectedScope.rootIdentity.volumeID else {
                return .staleOrOutOfScope
            }
            guard isComponent(node.name), equalBytes(node.path, root + "/" + node.name) else {
                return .conflict
            }
            guard seenNames.insert(Data(node.name.utf8)).inserted else { return .conflict }
            if node.fileType == .directory, !observedDirectories.insert(node.identity).inserted {
                repeatedDirectories.insert(node.identity)
            }
            guard equalBytes(node.name, confirmedBundleID) else { continue }
            exactMatch = observation
        }
        guard !Task.isCancelled else { return .cancelled }
        guard let exactMatch else { return .observed([]) }
        let node = exactMatch.node
        guard node.fileType == .directory,
              !denylist.isBlocked(path: node.path, isDirectory: true) else { return .observed([]) }

        guard !repeatedDirectories.contains(node.identity) else { return .conflict }
        switch exactMatch.eligibility {
        case .excluded: return .observed([])
        case .unknown: return .incomplete
        case .eligibleForObservation:
            guard node.permissionState == .accessible, node.identity.fileID != 0,
                  node.identity != expectedScope.rootIdentity else { return .incomplete }
            return .observed([PathClue(path: node.path)])
        }
    }

    private static func equalBytes(_ a: String, _ b: String) -> Bool {
        a.utf8.elementsEqual(b.utf8)
    }

    private static func isComponent(_ value: String) -> Bool {
        (1...255).contains(value.utf8.count) && value != "." && value != ".."
            && !value.utf8.contains(0) && !value.utf8.contains(47)
    }

    private static func isBundleIDComponent(_ value: String) -> Bool {
        let parts = value.utf8.split(separator: 46, omittingEmptySubsequences: false)
        return (1...255).contains(value.utf8.count) && parts.count > 1 && parts.allSatisfy { part in
            !part.isEmpty && part.allSatisfy {
                (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45
            }
        }
    }
}
