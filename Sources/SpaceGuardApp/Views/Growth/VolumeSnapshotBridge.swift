import Foundation
import SpaceGuardScanner
import SpaceGuardStorage

/// 只有磁盘身份明确、明细未因预算截断的实采，才能持久化为可比较的基线。
enum VolumeSnapshotBridge {
    static func snapshot(_ report: VolumeScanReport) throws -> DiskDepthSnapshot {
        guard let uuid = report.volumeUUID, report.boundaries[.budget] == nil else {
            throw Failure.incomplete
        }
        return try DiskDepthSnapshot(
            volumeUUID: uuid, rootIdentity: report.rootIdentity, rootPath: report.rootPath,
            depth: report.depth, exclusionRevision: report.exclusionRevision,
            startedAt: report.startedAt, finishedAt: report.finishedAt, rows: try report.rows.map { item in
                try Task.checkCancellation()
                return .init(relativePath: item.relativePath, identity: item.identity,
                             kind: item.kind == .directory ? .directory : .file,
                             allocatedBytes: item.allocatedBytes)
            }
        )
    }

    enum Failure: Error { case incomplete }

    struct Entry: Sendable {
        let path: String
        let bytes: Int64
        let directory: Bool
        let index: Int
        let appeared: Bool
    }

    struct Summary: Sendable {
        let baseline: Date
        let latest: Date
        let net: Int64?
        let changes: [Entry]
        let uncertain: Int
        let compared: Bool

        /// 仅按同范围两端的真实证据排名；出现时点占用与已知净增长分开，不累加祖先。
        init(_ now: DiskDepthSnapshot, prior: DiskDepthSnapshot?) throws {
            baseline = prior?.finishedAt ?? now.finishedAt
            latest = now.finishedAt
            let diff = try prior.map { try now.difference(from: $0) }
            net = diff?.rootNetBytes
            compared = diff != nil
            var unknown = 0
            var entries = [Entry]()
            var byPath = [Data: Int]()
            if diff != nil {
                for (index, row) in now.rows.enumerated() {
                    byPath[Data(row.relativePath.utf8)] = index
                }
            }
            for change in diff?.changes ?? [] {
                let row = change.entry
                let amount: Int64
                let appeared: Bool
                switch change.evidence {
                case .appeared(let bytes): amount = bytes; appeared = true
                case .net(let bytes) where bytes > 0: amount = bytes; appeared = false
                case .replaced, .unknown: unknown += 1; continue
                default: continue
                }
                guard let index = byPath[Data(row.relativePath.utf8)] else { continue }
                entries.append(Entry(path: row.relativePath, bytes: amount,
                                     directory: row.kind == .directory, index: index, appeared: appeared))
            }
            uncertain = unknown
            changes = entries.sorted {
                if $0.appeared != $1.appeared { return !$0.appeared }
                if $0.bytes != $1.bytes { return $0.bytes > $1.bytes }
                return $0.path.utf8.lexicographicallyPrecedes($1.path.utf8)
            }
        }
    }
}
