import Foundation
import SpaceGuardAI
import SpaceGuardCore
import SpaceGuardStorage

/// 明确声明只读索引的数据来源与覆盖契约（禁止将“未选定扫描”或“仅目录扫描”推导为完整空库）。
enum StorageNLQueryIndexSource: Sendable, Equatable {
    /// 未选定任何扫描（coverage 为 `.unknown`，绝不伪装为已知空库）
    case unselected
    /// 经调用方显式证实的空白存储（coverage 为 `.complete` 且记录为空）
    case verifiedEmptyStore
    /// 仅包含目录级节点的历史扫描（缺少普通文件级索引，coverage 绝不标为 `.complete`）
    case directoryOnlyScan(scanID: Int64)
    /// 声明包含普通文件级节点的完整扫描（仍须核验完成态、权限缺口、预算截断与实际文件节点存在性）
    case fullFileNodeScan(scanID: Int64)
}

/// 将 `StorageActor` 只读扫描索引安全桥接为 `NLQueryReadOnlyIndexProviding`：
/// - 仅调用 `StorageActor` 只读分页接口（`scan(id:)` 与 `fileNodes(scanID:parentID:afterID:limit:)`），绝不执行写操作或自由 SQL；
/// - 严格遵守 `maxRecords` 单次读取预算，达到 `maxRecords + 1` 即刻截断，且未遍历尾部绝不标为 `.complete`；
/// - 严格区分已知空库、未选定扫描、仅目录扫描、权限缺口与未知覆盖（绝不凭 `.completed` 推导 `.complete`）；
/// - 彻底脱敏：只输出 `AIPathCategory` 与不含任何原始路径/文件名的合成标签（`[dir #id]` / `[file #id]`）。
struct StorageNLQueryIndexAdapter: NLQueryReadOnlyIndexProviding, Sendable {
    private static let storagePageLimit = 1_000

    private let storage: StorageActor
    private let source: StorageNLQueryIndexSource

    init(storage: StorageActor, source: StorageNLQueryIndexSource) {
        self.storage = storage
        self.source = source
    }

    func loadReadOnlySnapshot(maxRecords: Int) async throws -> NLQueryIndexSnapshot {
        try Task.checkCancellation()

        let scanID: Int64
        let allowsCompleteFileCoverage: Bool
        switch source {
        case .unselected:
            return NLQueryIndexSnapshot(coverage: .unknown, records: [])
        case .verifiedEmptyStore:
            return NLQueryIndexSnapshot(coverage: .complete, records: [])
        case let .directoryOnlyScan(id):
            scanID = id
            allowsCompleteFileCoverage = false
        case let .fullFileNodeScan(id):
            scanID = id
            allowsCompleteFileCoverage = true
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

        var hasPermissionGap = scan.inaccessibleCount > 0
        var sawRegularFile = false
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
                    } else if node.fileType == .regularFile {
                        sawRegularFile = true
                    }
                    records.append(try Self.makeRedactedRecord(from: indexed))
                    if records.count >= budgetCutoff {
                        // 超过预算时仍有未遍历尾部，绝不可标为 `.complete`；已知权限缺口保留。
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

        // 仅当来源声明为全量文件扫描、非空、实际观测到普通文件节点且无权限缺口时，才可标为 `.complete`。
        let coverage: NLQueryIndexCoverage
        if hasPermissionGap {
            coverage = .partialPermissionGap
        } else if allowsCompleteFileCoverage, !records.isEmpty, sawRegularFile {
            coverage = .complete
        } else {
            coverage = .unknown
        }
        return NLQueryIndexSnapshot(coverage: coverage, records: records)
    }

    private static func makeRedactedRecord(from indexed: IndexedFileNode) throws -> NLQueryIndexRecord {
        let node = indexed.node
        guard node.size.allocatedBytes >= 0 else {
            throw NLQueryExecutionError.corruptedIndex
        }
        let category = classifyCategory(for: node.path)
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

    private static func classifyCategory(for path: String) -> AIPathCategory {
        let segments = path
            .split(separator: "/", omittingEmptySubsequences: true)
            .map { $0.lowercased() }

        if containsAdjacentSegments(segments, first: "library", second: "caches") {
            return .userLibraryCache
        }
        if containsAdjacentSegments(segments, first: "library", second: "logs") {
            return .userLibraryLogs
        }
        if containsAdjacentSegments(segments, first: "library", second: "containers") {
            return .userLibraryContainer
        }
        if segments.contains(where: { $0 == ".agent" || $0 == ".codex" || $0 == ".gemini" }) {
            return .userAgentWorkspace
        }
        if segments.contains(where: {
            $0 == "deriveddata" || $0 == ".build" || $0 == "target" || $0 == "node_modules"
        }) {
            return .userDevBuildArtifact
        }
        if let first = segments.first,
           first == "system" || first == "library" || first == "usr" || first == "var"
        {
            return .systemOrRootLocation
        }
        return .userSubdirectory
    }

    private static func containsAdjacentSegments(
        _ segments: [String],
        first: String,
        second: String
    ) -> Bool {
        guard segments.count >= 2 else { return false }
        for index in 0..<(segments.count - 1) where segments[index] == first && segments[index + 1] == second {
            return true
        }
        return false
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
