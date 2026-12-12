import Foundation
import SpaceGuardAI
import SpaceGuardCore
import SpaceGuardStorage

/// 明确声明只读索引的数据来源：
/// 本阶段 `StorageActor` 尚未提供同一批次的普通文件级完整覆盖证明，因此所有基于扫描 ID 的读取
/// 仅能保留可展示的命中记录与已知权限缺口，绝不凭“已完成”或样本节点数推导 `.complete`。
enum StorageNLQueryIndexSource: Sendable, Equatable {
    /// 未选定任何扫描（coverage 为 `.unknown`，绝不伪装为已知空库）
    case unselected
    /// 经调用方显式证实的空白存储（coverage 为 `.complete` 且记录为空）
    case verifiedEmptyStore
    /// 从 `StorageActor` 指定扫描读取的有界节点视图（无存储覆盖证明时 coverage 最多为 `.partialPermissionGap` / `.unknown`）
    case scan(scanID: Int64)
}

/// 将 `StorageActor` 只读扫描索引安全桥接为 `NLQueryReadOnlyIndexProviding`：
/// - 仅调用 `StorageActor` 只读分页接口（`scan(id:)` 与 `fileNodes(scanID:parentID:afterID:limit:)`），绝不执行写操作或自由 SQL；
/// - 严格遵守 `maxRecords` 单次读取预算，达到 `maxRecords + 1` 即刻截断；
/// - 严格遵守最小保守覆盖语义：无存储级完整覆盖证明时不返回 `.complete`（保留可展示命中与已知 `.partialPermissionGap`，其余标 `.unknown`）；
/// - 彻底脱敏：只输出 `AIPathCategory` 与不含任何原始路径/文件名的合成标签（`[dir #id]` / `[file #id]`）。
struct StorageNLQueryIndexAdapter: NLQueryReadOnlyIndexProviding, Sendable {
    private static let storagePageLimit = 1_000

    private let storage: StorageActor
    private let source: StorageNLQueryIndexSource
    private let homeDirectory: String?

    init(
        storage: StorageActor,
        source: StorageNLQueryIndexSource,
        homeDirectory: String? = nil
    ) {
        self.storage = storage
        self.source = source
        self.homeDirectory = homeDirectory
    }

    func loadReadOnlySnapshot(maxRecords: Int) async throws -> NLQueryIndexSnapshot {
        try Task.checkCancellation()

        let scanID: Int64
        switch source {
        case .unselected:
            return NLQueryIndexSnapshot(coverage: .unknown, records: [])
        case .verifiedEmptyStore:
            return NLQueryIndexSnapshot(coverage: .complete, records: [])
        case let .scan(id):
            scanID = id
        }

        guard maxRecords > 0 else {
            return NLQueryIndexSnapshot(coverage: .unknown, records: [])
        }

        let scan: Scan?
        do {
            scan = try await storage.scan(id: scanID)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw NLQueryExecutionError.indexUnavailable
        }

        guard let scan, scan.status == .completed else {
            return NLQueryIndexSnapshot(coverage: .unknown, records: [])
        }
        let knownHomeDirectory = Self.resolveKnownHomeDirectory(
            explicitHome: homeDirectory,
            scanRootPath: scan.rootPath
        )

        var hasPermissionGap = scan.inaccessibleCount > 0
        var records: [NLQueryIndexRecord] = []
        var visitedDirectoryIDs: Set<Int64> = []
        var parentQueue: [Int64?] = [nil]
        var queueIndex = 0
        let (cutoff, overflow) = maxRecords.addingReportingOverflow(1)
        let budgetCutoff = overflow ? Int.max : cutoff

        while queueIndex < parentQueue.count {
            try Task.checkCancellation()
            let currentParentID = parentQueue[queueIndex]
            queueIndex += 1

            var afterID: Int64 = 0
            while true {
                try Task.checkCancellation()
                let remaining = budgetCutoff - records.count
                guard remaining > 0 else {
                    break
                }
                let fetchLimit = min(Self.storagePageLimit, remaining)
                let batch: [IndexedFileNode]
                do {
                    batch = try await storage.fileNodes(
                        scanID: scan.id,
                        parentID: currentParentID,
                        afterID: afterID,
                        limit: fetchLimit
                    )
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    throw NLQueryExecutionError.indexUnavailable
                }

                if batch.isEmpty {
                    break
                }

                for indexed in batch {
                    let node = indexed.node
                    if node.permissionState != .accessible {
                        hasPermissionGap = true
                    }
                    if node.fileType == .directory {
                        guard visitedDirectoryIDs.insert(indexed.id).inserted else {
                            throw NLQueryExecutionError.corruptedIndex
                        }
                        parentQueue.append(indexed.id)
                    }
                    records.append(try Self.makeRedactedRecord(from: indexed, knownHomeDirectory: knownHomeDirectory))
                    if records.count >= budgetCutoff {
                        let truncatedCoverage: NLQueryIndexCoverage = hasPermissionGap ? .partialPermissionGap : .unknown
                        return NLQueryIndexSnapshot(coverage: truncatedCoverage, records: records)
                    }
                }

                if batch.count < fetchLimit {
                    break
                }
                if let lastID = batch.last?.id {
                    afterID = lastID
                } else {
                    break
                }
            }
        }

        // 本阶段 StorageActor 无同一批次的普通文件级完整覆盖证明；
        // 有权限缺口时返回 .partialPermissionGap，其余保守返回 .unknown，绝不误报 .complete。
        let coverage: NLQueryIndexCoverage = hasPermissionGap ? .partialPermissionGap : .unknown
        return NLQueryIndexSnapshot(coverage: coverage, records: records)
    }

    private static func makeRedactedRecord(
        from indexed: IndexedFileNode,
        knownHomeDirectory: String?
    ) throws -> NLQueryIndexRecord {
        let node = indexed.node
        guard node.size.allocatedBytes >= 0 else {
            throw NLQueryExecutionError.corruptedIndex
        }
        let category = classifyCategory(for: node.path, knownHomeDirectory: knownHomeDirectory)
        let typeTag: String
        switch node.fileType {
        case .directory:
            typeTag = "dir"
        case .regularFile:
            typeTag = "file"
        default:
            typeTag = node.fileType.rawValue
        }
        // 仅使用脱敏路径类别与合成序号，绝不保留或拼接任何原始文件名或路径片段。
        let displayLabel = "\(category.rawValue) [\(typeTag) #\(indexed.id)]"

        return NLQueryIndexRecord(
            id: deterministicUUID(scanID: indexed.scanID, rowID: indexed.id),
            displayLabel: displayLabel,
            entryType: node.fileType,
            category: category,
            allocatedBytes: UInt64(node.size.allocatedBytes),
            modifiedAt: node.timestamps.modifiedAt
        )
    }

    /// 解析本次只读快照可信的用户根目录（纯字符串规范化，零磁盘 I/O）：
    /// - 显式传入时仅接受规范化后非 `"/"` 的目录；非法时保守返回 `nil`，绝不回退猜测；
    /// - 未显式传入时仅从 `/Users/<name>(/...)` 或 `/Synthetic/Users/<name>(/...)` 提取用户根，其余一律视为未知（`nil`）。
    internal static func resolveKnownHomeDirectory(
        explicitHome: String?,
        scanRootPath: String
    ) -> String? {
        if let explicitHome {
            guard let normalized = HardcodedDenylist(homeDirectory: explicitHome).homeDirectory,
                  normalized != "/" else {
                return nil
            }
            return normalized
        }

        guard scanRootPath.hasPrefix("/"),
              !scanRootPath.contains("\0") else {
            return nil
        }
        var normalizedSegments: [String] = []
        for component in scanRootPath.split(separator: "/", omittingEmptySubsequences: true) {
            if component == "." {
                continue
            } else if component == ".." {
                if !normalizedSegments.isEmpty {
                    normalizedSegments.removeLast()
                }
            } else {
                normalizedSegments.append(String(component))
            }
        }
        if normalizedSegments.count >= 2 && normalizedSegments[0].lowercased() == "users" {
            return "/\(normalizedSegments[0])/\(normalizedSegments[1])"
        }
        if normalizedSegments.count >= 3 && normalizedSegments[0].lowercased() == "synthetic" && normalizedSegments[1].lowercased() == "users" {
            return "/\(normalizedSegments[0])/\(normalizedSegments[1])/\(normalizedSegments[2])"
        }
        return nil
    }

    /// 统一委托给 `ProtocolV1Codec.classifyAndMaskPath` 按已知用户根与精确路径组件归类；
    /// 范围未知或规范化失败时保守归类为 `.systemOrRootLocation`。
    internal static func classifyCategory(
        for path: String,
        knownHomeDirectory: String?
    ) -> AIPathCategory {
        guard let knownHomeDirectory,
              let category = try? ProtocolV1Codec.classifyAndMaskPath(path, homeDirectory: knownHomeDirectory) else {
            return .systemOrRootLocation
        }
        return category
    }

    private static func deterministicUUID(scanID: Int64, rowID: Int64) -> UUID {
        let hi = UInt64(bitPattern: scanID)
        let lo = UInt64(bitPattern: rowID)
        let bytes: uuid_t = (
            UInt8((hi >> 56) & 0xFF),
            UInt8((hi >> 48) & 0xFF),
            UInt8((hi >> 40) & 0xFF),
            UInt8((hi >> 32) & 0xFF),
            UInt8((hi >> 24) & 0xFF),
            UInt8((hi >> 16) & 0xFF),
            UInt8((hi >> 8) & 0xFF),
            UInt8(hi & 0xFF),
            UInt8((lo >> 56) & 0xFF),
            UInt8((lo >> 48) & 0xFF),
            UInt8((lo >> 40) & 0xFF),
            UInt8((lo >> 32) & 0xFF),
            UInt8((lo >> 24) & 0xFF),
            UInt8((lo >> 16) & 0xFF),
            UInt8((lo >> 8) & 0xFF),
            UInt8(lo & 0xFF)
        )
        return UUID(uuid: bytes)
    }
}
