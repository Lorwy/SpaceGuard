import Foundation
import SpaceGuardCore

/// 本地磁盘观察批次。深度是明细保留层数，不是物理遍历层数。
package struct DiskDepthSnapshot: Sendable {
    package enum Kind: Int64, Sendable { case directory, file }

    /// 普通文件只在一个硬链接路径计入占用；目录包含后代，不再与子项累加。
    package struct Row: Sendable {
        package let relativePath: String
        package let identity: FileIdentity
        package let kind: Kind
        package let allocatedBytes: Int64?

        package init(relativePath: String, identity: FileIdentity, kind: Kind, allocatedBytes: Int64?) {
            self.relativePath = relativePath
            self.identity = identity
            self.kind = kind
            self.allocatedBytes = allocatedBytes
        }

        fileprivate var key: Data { Data(relativePath.utf8) }
    }

    package struct Change: Sendable {
        package enum Evidence: Sendable, Equatable {
            /// 增减仅对同一路径且对象身份连续的两次观测成立。
            case net(Int64)
            /// 仅代表在一端看到的占用，不证明具体操作时间或释放量。
            case appeared(Int64)
            case disappeared(Int64)
            case replaced
            case unknown
        }

        package let entry: Row
        package let evidence: Evidence
    }

    package struct Difference: Sendable {
        package let rootNetBytes: Int64?
        /// 路径顺序固定；不包含未变化项，不能将本表求和计算根净差。
        package let changes: [Change]
    }

    package static let maximumRows = 200_000
    package static let maximumPathBytes = 16 * 1_024 * 1_024
    package let volumeUUID: UUID
    package let rootIdentity: FileIdentity
    package let rootPath: String
    package let depth: Int
    package let exclusionRevision: Int
    package let startedAt: Date
    package let finishedAt: Date
    package let rows: [Row]
    private let index: [Data: Int]

    /// 调用方只提交已结束的真实观察；中止、截断或卷标识未知的批次不进入历史。
    package init(
        volumeUUID: UUID, rootIdentity: FileIdentity, rootPath: String,
        depth: Int = 5, exclusionRevision: Int = 1,
        startedAt: Date, finishedAt: Date, rows: [Row]
    ) throws {
        guard (1...8).contains(depth), exclusionRevision > 0,
              rootPath.utf8.first == 47, rootPath.utf8.count < 1_024, !rootPath.utf8.contains(0),
              rootPath == "/" || Self.validComponents(rootPath.utf8.dropFirst(), maximum: 512),
              startedAt.timeIntervalSince1970.isFinite, finishedAt.timeIntervalSince1970.isFinite,
              startedAt <= finishedAt, (1...Self.maximumRows).contains(rows.count) else {
            throw invalid("invalid disk observation scope")
        }
        var paths = [Data: Int]()
        var pathBytes = 0
        var directories = Set<FileIdentity>()
        var counted = Set<FileIdentity>()
        var files = Set<FileIdentity>()
        for (offset, row) in rows.enumerated() {
            if offset.isMultiple(of: 1_024) { try Task.checkCancellation() }
            let path = row.relativePath
            guard path.utf8.count < 1_024, !path.utf8.contains(0),
                  path.isEmpty || Self.validComponents(path.utf8[...], maximum: depth),
                  row.identity.volumeID == rootIdentity.volumeID,
                  row.allocatedBytes.map({ $0 >= 0 }) ?? true,
                  paths.updateValue(offset, forKey: row.key) == nil else {
                throw invalid("invalid disk observation row")
            }
            pathBytes += path.utf8.count
            guard pathBytes <= Self.maximumPathBytes else { throw invalid("disk observation paths exceed limit") }
            if row.kind == .directory {
                guard directories.insert(row.identity).inserted else { throw invalid("duplicate disk directory") }
            } else {
                files.insert(row.identity)
                if let bytes = row.allocatedBytes, bytes > 0, !counted.insert(row.identity).inserted {
                    throw invalid("disk hard link accounted twice")
                }
            }
        }
        guard let root = paths[Data()], rows[root].identity == rootIdentity, rows[root].kind == .directory,
              files.isDisjoint(with: directories) else { throw invalid("invalid disk observation root or identity") }

        // 逐层复核显示层内的汇总。未知子项使祖先不可比较，但不影响完整兄弟项。
        var totals = [Int: Int64]()
        for row in rows where !row.relativePath.isEmpty {
            guard let parent = paths[Self.parent(row.key)], rows[parent].kind == .directory else {
                throw invalid("orphan disk observation row")
            }
            if rows[parent].allocatedBytes != nil {
                guard let amount = row.allocatedBytes else { throw invalid("missing disk observation gap") }
                let (sum, overflow) = totals[parent, default: 0].addingReportingOverflow(amount)
                guard !overflow else { throw invalid("disk observation overflow") }
                totals[parent] = sum
            }
        }
        for (offset, row) in rows.enumerated() where row.kind == .directory {
            if let bytes = row.allocatedBytes, row.relativePath.utf8.split(separator: 47).count < depth,
               totals[offset, default: 0] != bytes {
                throw invalid("inconsistent disk observation subtree")
            }
        }
        self.volumeUUID = volumeUUID
        self.rootIdentity = rootIdentity
        self.rootPath = rootPath
        self.depth = depth
        self.exclusionRevision = exclusionRevision
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.rows = rows
        self.index = paths
    }

    private static func validComponents(_ path: Substring.UTF8View, maximum: Int) -> Bool {
        let components = path.split(separator: 47, omittingEmptySubsequences: false)
        return !components.isEmpty && components.count <= maximum && components.allSatisfy {
            !$0.isEmpty && !$0.elementsEqual(".".utf8) && !$0.elementsEqual("..".utf8)
        }
    }

    private static func parent(_ key: Data) -> Data {
        guard let slash = key.lastIndex(of: 47) else { return Data() }
        return key.prefix(upTo: slash)
    }

    private func lookup(_ key: Data) -> Row? { index[key].map { rows[$0] } }

    /// 同一治理范围内比较，排除规则或层级变化时必须重建基线。
    package func difference(from before: Self) throws -> Difference {
        guard volumeUUID == before.volumeUUID, rootIdentity == before.rootIdentity,
              rootPath.utf8.elementsEqual(before.rootPath.utf8), depth == before.depth,
              exclusionRevision == before.exclusionRevision,
              startedAt >= before.finishedAt, finishedAt > before.finishedAt else {
            throw invalid("incompatible disk observation scope or time")
        }
        let root = Data()
        var net: Int64?
        if let lhs = before.lookup(root)?.allocatedBytes, let rhs = lookup(root)?.allocatedBytes {
            net = rhs - lhs
        }
        var changes = [Change]()
        for key in Set(index.keys).union(before.index.keys) where !key.isEmpty {
            try Task.checkCancellation()
            let old = before.lookup(key)
            let current = lookup(key)
            guard let entry = current ?? old else { continue }
            let evidence: Change.Evidence
            if let old, let current {
                if !sameAncestors(as: before, key: key) { evidence = .unknown }
                else if old.identity != current.identity || old.kind != current.kind { evidence = .replaced }
                else if let left = old.allocatedBytes, let right = current.allocatedBytes {
                    if left == right { continue }
                    evidence = .net(right - left)
                } else { evidence = .unknown }
            } else if let amount = entry.allocatedBytes,
                      let parent = closestCommonParent(with: before, key: key),
                      lookup(parent)?.allocatedBytes != nil, before.lookup(parent)?.allocatedBytes != nil {
                evidence = current == nil ? .disappeared(amount) : .appeared(amount)
            } else {
                evidence = .unknown
            }
            changes.append(Change(entry: entry, evidence: evidence))
        }
        changes.sort { $0.entry.relativePath.utf8.lexicographicallyPrecedes($1.entry.relativePath.utf8) }
        return Difference(rootNetBytes: net, changes: changes)
    }

    private func sameAncestors(as other: Self, key: Data) -> Bool {
        var path = Self.parent(key)
        while !path.isEmpty {
            guard let directory = lookup(path), let prior = other.lookup(path),
                  directory.identity == prior.identity, directory.kind == .directory,
                  prior.kind == .directory else { return false }
            path = Self.parent(path)
        }
        return true
    }

    /// 一端缺少整棵子树时，必须能在相同的已完整父范围证明其缺席。
    private func closestCommonParent(with other: Self, key: Data) -> Data? {
        var path = Self.parent(key)
        while !path.isEmpty {
            if let directory = lookup(path), let prior = other.lookup(path) {
                guard directory.kind == .directory, prior.kind == .directory,
                      directory.identity == prior.identity, sameAncestors(as: other, key: path) else { return nil }
                break
            }
            path = Self.parent(path)
        }
        return path
    }
}
