import Foundation
import SpaceGuardStorage

/// 一级目录独立排名；子路径只用于解释该分支内的变化，不能与父目录相加。
struct MonitorGrowthBranches {
    typealias Ranking = SelectedDirectoryGrowthRanking

    struct Branch: Identifiable {
        let id: Data
        let name: String
        let net: Int64?
        let descendants: [Ranking.Row]
        let descendantCount: Int
    }

    let growing: [Branch]
    let other: [Branch]
    let otherCount: Int
    let excluded: Int

    init?(_ comparison: ScanSnapshotHistoryRead?) {
        guard case let .comparison(current, baseline, _) = comparison,
              Ranking.verifiedRoot(current), Ranking.verifiedRoot(baseline),
              case let .measured(rows, _, unknown) = Ranking.from(comparison, mode: .recent)
        else { return nil }

        let root = current.scan.rootPath
        let prefix = Data((root == "/" ? root : root + "/").utf8)
        var direct: [Ranking.Row] = []
        var nested: [Data: [Ranking.Row]] = [:]
        // 以原始字节的斜杠为边界；Swift 字符串等价的不同文件名不能合并。
        for row in rows {
            let path = row.id
            guard path.starts(with: prefix) else { return nil }
            let relative = path.dropFirst(prefix.count)
            let parts = relative.split(separator: 47, omittingEmptySubsequences: false)
            guard parts.allSatisfy({ !$0.isEmpty && $0 != Data(".".utf8) && $0 != Data("..".utf8) }),
                  let first = parts.first else { return nil }
            if parts.count == 1 {
                direct.append(row)
            } else {
                let key = prefix + first
                nested[key, default: []].append(.init(
                    path: String(decoding: relative, as: UTF8.self), deltaBytes: row.deltaBytes
                ))
            }
        }

        func branch(_ key: Data, _ net: Int64?) -> Branch {
            let details = nested[key] ?? []
            return Branch(id: key, name: String(decoding: key.dropFirst(prefix.count), as: UTF8.self),
                          net: net, descendants: Array(details.prefix(10)), descendantCount: details.count)
        }

        // 先排除所有正增长一级目录（包括榜外），再找有局部增长的其他分支。
        growing = direct.prefix(5).map { branch($0.id, $0.deltaBytes) }
        let remaining = Set(nested.keys).subtracting(direct.map(\.id))
        otherCount = remaining.count
        excluded = unknown
        guard !remaining.isEmpty else { other = []; return }

        // 原下降榜只有五条，未上榜不能视作零；分别核实完整端点的度量和身份。
        let before = Self.endpoints(baseline, keys: remaining)
        let after = Self.endpoints(current, keys: remaining)
        other = remaining.sorted { lhs, rhs in
            let left = nested[lhs]?.first?.deltaBytes ?? 0
            let right = nested[rhs]?.first?.deltaBytes ?? 0
            return left == right ? lhs.lexicographicallyPrecedes(rhs) : left > right
        }.prefix(5).map { key in
            guard let a = before[key], let b = after[key], a.identity == b.identity else {
                return branch(key, nil)
            }
            return branch(key, b.allocatedBytes - a.allocatedBytes)
        }
    }

    private static func endpoints(_ batch: ScanSnapshotBatch, keys: Set<Data>) -> [Data: DirectorySnapshot] {
        let verified = Ranking.verifiedAllocations(batch)
        var result: [Data: DirectorySnapshot] = [:]
        for snapshot in batch.snapshots {
            let key = Data(snapshot.path.utf8)
            if keys.contains(key), verified[key] != nil { result[key] = snapshot }
        }
        return result
    }
}
