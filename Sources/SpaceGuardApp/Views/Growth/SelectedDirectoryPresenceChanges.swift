import Foundation
import SpaceGuardCore
import SpaceGuardStorage

/// 只比较两次已核验的目录存在观测，不推断新增、移除或移动的具体操作及发生时点。
enum SelectedDirectoryPresenceChanges: Equatable {
    struct Row: Equatable, Identifiable {
        let path: String
        var id: Data { Data(path.utf8) }

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.path.utf8.elementsEqual(rhs.path.utf8)
        }
    }

    struct Comparison: Equatable {
        let appeared: [Row]
        let disappeared: [Row]
        let appearedCount: Int
        let disappearedCount: Int
        let uncertainPathCount: Int
    }

    case insufficientEvidence
    case compared(Comparison)

    private static let maximumBatchMembers = 10_000
    private static let visibleLimitPerDirection = 50

    static func from(_ result: ScanSnapshotHistoryRead?, window: GrowthTimeWindow) -> Self? {
        from(result, mode: .fixed(window))
    }

    static func from(_ result: ScanSnapshotHistoryRead?, mode: GrowthHistoryMode) -> Self? {
        guard let result else { return nil }
        guard case let .comparison(current, baseline, span) = result,
              current.hasSameComparisonScope(as: baseline),
              let currentDate = current.scan.finishedAt,
              let baselineDate = baseline.scan.finishedAt,
              span.isFinite, span >= mode.minimumSpan,
              currentDate.timeIntervalSince(baselineDate) == span,
              let newer = index(current), let older = index(baseline) else { return .insufficientEvidence }

        var appeared: [Row] = []
        var disappeared: [Row] = []
        var uncertain = 0
        for pathKey in Set(newer.byPath.keys).union(older.byPath.keys) where pathKey != newer.root {
            switch (newer.byPath[pathKey], older.byPath[pathKey]) {
            case let (.some(now), .some(before)):
                // 同路径换身份不等同于发生一次可验证的净增或净删。
                if now.identity != before.identity { uncertain += 1 }
            case let (.some(now), nil):
                // 另一端仍见同一身份，可能是移动或目录别名变化，不给出净增。
                if older.identities.contains(now.identity) { uncertain += 1 }
                else { appeared.append(Row(path: now.path)) }
            case let (nil, .some(before)):
                if newer.identities.contains(before.identity) { uncertain += 1 }
                else { disappeared.append(Row(path: before.path)) }
            case (nil, nil):
                break
            }
        }
        let appearedCount = appeared.count
        let disappearedCount = disappeared.count
        appeared.sort { $0.path.utf8.lexicographicallyPrecedes($1.path.utf8) }
        disappeared.sort { $0.path.utf8.lexicographicallyPrecedes($1.path.utf8) }
        return .compared(Comparison(
            appeared: Array(appeared.prefix(visibleLimitPerDirection)),
            disappeared: Array(disappeared.prefix(visibleLimitPerDirection)),
            appearedCount: appearedCount, disappearedCount: disappearedCount, uncertainPathCount: uncertain
        ))
    }

    private struct Index {
        let root: Data
        let byPath: [Data: ScanSnapshotDirectory]
        let identities: Set<FileIdentity>
    }

    private static func index(_ batch: ScanSnapshotBatch) -> Index? {
        let rootPath = batch.scan.rootPath
        let root = Data(rootPath.utf8)
        let proof = batch.coverage
        guard batch.scan.status == .completed, batch.scan.inaccessibleCount == 0,
              batch.scan.volumeUUID == proof.volumeUUID, rootPath.hasPrefix("/"),
              proof.rootIdentity.volumeID != 0, proof.rootIdentity.fileID != 0,
              proof.minimumAllocatedBytes >= 0,
              (1...maximumBatchMembers).contains(batch.directories.count),
              proof.directoryCount == batch.directories.count else { return nil }

        let descendantPrefix = Array((rootPath == "/" ? rootPath : rootPath + "/").utf8)
        var paths: [Data: ScanSnapshotDirectory] = [:]
        var identities: Set<FileIdentity> = []
        // 只消费完整目录集合；体积阈值过滤后的 snapshots 不是存在性证据。
        for directory in batch.directories {
            let key = Data(directory.path.utf8)
            guard directory.identity.volumeID == proof.rootIdentity.volumeID, directory.identity.fileID != 0,
                  key == root || (directory.path.utf8.starts(with: descendantPrefix) && key.count > descendantPrefix.count),
                  paths.updateValue(directory, forKey: key) == nil else { return nil }
            identities.insert(directory.identity)
        }
        guard paths[root]?.identity == proof.rootIdentity else { return nil }
        return Index(root: root, byPath: paths, identities: identities)
    }
}
