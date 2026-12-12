import Foundation
import SpaceGuardCore
import SpaceGuardStorage

/// 只比较两次已核验的目录存在观测，不推断新增、移除或移动的具体操作及发生时点。
enum SelectedDirectoryPresenceChanges: Equatable {
    enum Order: Hashable { case path, allocated }

    struct Row: Equatable, Identifiable {
        let path: String
        let allocatedBytes: Int64?
        var id: Data { Data(path.utf8) }

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.path.utf8.elementsEqual(rhs.path.utf8) && lhs.allocatedBytes == rhs.allocatedBytes
        }
    }

    struct Comparison: Equatable {
        let appeared: [Row]
        let disappeared: [Row]
        let appearedCount: Int
        let disappearedCount: Int
        let uncertainPathCount: Int
        private let largestAppeared: [Row]
        private let largestDisappeared: [Row]

        init(appeared: [Row], disappeared: [Row], uncertainPathCount: Int) {
            func page(_ rows: [Row], order: Order) -> [Row] {
                let sorted = rows.sorted {
                    if order == .allocated, $0.allocatedBytes != $1.allocatedBytes {
                        return ($0.allocatedBytes ?? -1) > ($1.allocatedBytes ?? -1)
                    }
                    return $0.path.utf8.lexicographicallyPrecedes($1.path.utf8)
                }
                return Array(sorted.prefix(visibleLimitPerDirection))
            }
            // 先按各自口径处理完整集合，不能从路径已截断的第一页生成大小榜。
            self.appeared = page(appeared, order: .path)
            self.disappeared = page(disappeared, order: .path)
            largestAppeared = page(appeared, order: .allocated)
            largestDisappeared = page(disappeared, order: .allocated)
            appearedCount = appeared.count
            disappearedCount = disappeared.count
            self.uncertainPathCount = uncertainPathCount
        }

        func appeared(in order: Order) -> [Row] { order == .path ? appeared : largestAppeared }
        func disappeared(in order: Order) -> [Row] { order == .path ? disappeared : largestDisappeared }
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

        let laterBytes = SelectedDirectoryGrowthRanking.verifiedAllocations(current)
        let earlierBytes = SelectedDirectoryGrowthRanking.verifiedAllocations(baseline)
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
                else { appeared.append(Row(path: now.path, allocatedBytes: laterBytes[pathKey])) }
            case let (nil, .some(before)):
                if newer.identities.contains(before.identity) { uncertain += 1 }
                else { disappeared.append(Row(path: before.path, allocatedBytes: earlierBytes[pathKey])) }
            case (nil, nil):
                break
            }
        }
        return .compared(Comparison(appeared: appeared, disappeared: disappeared, uncertainPathCount: uncertain))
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
