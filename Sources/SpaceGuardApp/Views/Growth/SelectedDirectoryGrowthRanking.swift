import Foundation
import SpaceGuardCore
import SpaceGuardStorage

/// 选定目录的已分配字节增长排行。排行内父子目录独立，不代表可释放空间，也不提供合计。
enum SelectedDirectoryGrowthRanking: Equatable {
    struct Row: Equatable, Identifiable {
        var id: Data { Data(path.utf8) }
        let path: String
        let deltaBytes: Int64
    }

    case insufficientEvidence
    case measured(rows: [Row], comparableCount: Int, unmeasuredCount: Int)

    /// 只接受历史读取器给出、且仍与界面所选窗口一致的两端比较，不自行猜测新增或移除。
    static func from(_ result: ScanSnapshotHistoryRead?, window: GrowthTimeWindow) -> Self? {
        from(result, mode: .fixed(window))
    }

    static func from(_ result: ScanSnapshotHistoryRead?, mode: GrowthHistoryMode) -> Self? {
        changes(result, mode: mode)?.growth
    }

    /// 两个方向共享同一次快照核验；总览仍只取原正增长结果。
    struct Changes: Equatable {
        let growth: SelectedDirectoryGrowthRanking
        let decreases: [Row]

        static let insufficient = Self(growth: .insufficientEvidence, decreases: [])
    }

    static func changes(_ result: ScanSnapshotHistoryRead?, mode: GrowthHistoryMode) -> Changes? {
        guard case let .comparison(current, baseline, span) = result else { return nil }
        guard current.hasSameComparisonScope(as: baseline),
              complete(current), complete(baseline),
              let currentDate = current.scan.finishedAt,
              let baselineDate = baseline.scan.finishedAt,
              span.isFinite, span >= mode.minimumSpan,
              currentDate.timeIntervalSince(baselineDate) == span else {
            return .insufficient
        }
        let first = measurements(baseline)
        let second = measurements(current)
        let keys = first.keys.union(second.keys)
        var rows: [Row] = []
        var decreases: [Row] = []
        var compared = 0
        for key in keys {
            guard let before = first.byPath[key], let after = second.byPath[key],
                  before.identity == after.identity else { continue }
            compared += 1
            let row = Row(path: after.path, deltaBytes: after.allocatedBytes - before.allocatedBytes)
            if row.deltaBytes > 0 { rows.append(row) }
            if row.deltaBytes < 0 { decreases.append(row) }
        }
        guard compared > 0 else { return .insufficient }
        rows.sort {
            $0.deltaBytes == $1.deltaBytes ? $0.path.utf8.lexicographicallyPrecedes($1.path.utf8) : $0.deltaBytes > $1.deltaBytes
        }
        decreases.sort {
            $0.deltaBytes == $1.deltaBytes ? $0.path.utf8.lexicographicallyPrecedes($1.path.utf8) : $0.deltaBytes < $1.deltaBytes
        }
        return Changes(
            growth: .measured(rows: rows, comparableCount: compared, unmeasuredCount: keys.count - compared),
            decreases: Array(decreases.prefix(5))
        )
    }

    private static func complete(_ batch: ScanSnapshotBatch) -> Bool {
        let proof = batch.coverage
        return batch.scan.status == .completed && batch.scan.inaccessibleCount == 0
            && batch.scan.volumeUUID == proof.volumeUUID
            && proof.rootIdentity.volumeID != 0 && proof.rootIdentity.fileID != 0
            && proof.minimumAllocatedBytes >= 0 && proof.rootAllocatedBytes >= 0
            && proof.directoryCount == batch.directories.count
            && batch.directories.contains {
                $0.path.utf8.elementsEqual(batch.scan.rootPath.utf8) && $0.identity == proof.rootIdentity
            }
    }

    static func verifiedRoot(_ batch: ScanSnapshotBatch) -> Bool {
        guard complete(batch), batch.directories.count <= 10_000, batch.snapshots.count <= 10_000,
              let date = batch.scan.finishedAt, date.timeIntervalSinceReferenceDate.isFinite else { return false }
        let path = batch.scan.rootPath.utf8
        guard batch.directories.lazy.filter({ $0.path.utf8.elementsEqual(path) }).count == 1 else { return false }
        let roots = batch.snapshots.filter { $0.path.utf8.elementsEqual(path) }
        let proof = batch.coverage
        if proof.rootAllocatedBytes < proof.minimumAllocatedBytes { return roots.isEmpty }
        guard roots.count == 1, let root = roots.first else { return false }
        return root.identity == proof.rootIdentity && root.capturedAt == date && root.allocatedBytes == proof.rootAllocatedBytes
    }

    /// 仅向同一批次的存在性列表投影已核实占用，不把缺记录补成零。
    static func verifiedAllocations(_ batch: ScanSnapshotBatch) -> [Data: Int64] {
        guard verifiedRoot(batch) else { return [:] }
        return measurements(batch).byPath.mapValues(\.allocatedBytes)
    }

    private struct Measurements {
        var keys: Set<Data> = []
        var byPath: [Data: DirectorySnapshot] = [:]
    }

    private static func measurements(_ batch: ScanSnapshotBatch) -> Measurements {
        // UTF-8 字节键不把外观相同但字节不同的路径合并；路径前缀按完整目录分隔判断。
        let root = batch.scan.rootPath
        let descendantPrefix = Array((root == "/" ? root : root + "/").utf8)
        var identities: [Data: FileIdentity] = [:]
        var ambiguous: Set<Data> = []
        var index = Measurements()
        for directory in batch.directories where directory.path.utf8.starts(with: descendantPrefix)
            && directory.path.utf8.count > descendantPrefix.count {
            let key = Data(directory.path.utf8)
            index.keys.insert(key)
            if identities.updateValue(directory.identity, forKey: key) != nil { ambiguous.insert(key) }
        }

        var seen: Set<Data> = []
        for snapshot in batch.snapshots {
            let key = Data(snapshot.path.utf8)
            guard index.keys.contains(key) else { continue }
            guard seen.insert(key).inserted else {
                index.byPath.removeValue(forKey: key)
                continue
            }
            guard !ambiguous.contains(key), let identity = identities[key], identity == snapshot.identity,
                  identity.volumeID == batch.coverage.rootIdentity.volumeID, identity.fileID != 0,
                  snapshot.capturedAt == batch.scan.finishedAt,
                  snapshot.allocatedBytes >= batch.coverage.minimumAllocatedBytes,
                  snapshot.allocatedBytes <= batch.coverage.rootAllocatedBytes else { continue }
            index.byPath[key] = snapshot
        }
        return index
    }
}
