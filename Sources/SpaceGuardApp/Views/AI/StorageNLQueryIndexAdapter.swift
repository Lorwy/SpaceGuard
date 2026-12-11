import Foundation
import SpaceGuardAI
import SpaceGuardCore
import SpaceGuardStorage

/// 将 `StorageActor` 只读扫描索引安全桥接为 `NLQueryReadOnlyIndexProviding`：
/// - 仅调用 `StorageActor` 只读分页接口（`scan(id:)` 与 `fileNodes(scanID:parentID:afterID:limit:)`），绝不执行写操作或自由 SQL；
/// - 严格遵守 `maxRecords` 单次读取预算，达到 `maxRecords + 1` 即刻截断并交由执行器触发 `.indexBudgetExceeded`；
/// - 严格映射扫描终态、权限缺口、负字节与目录环（绝不伪造 `modifiedAt`、不截断负字节、不将未完成扫描伪装为空存储）；
/// - 将所有存储路径脱敏为 `AIPathCategory` 与末段标签，扫描根目录名固定替换为 `<scan-root>`。
struct StorageNLQueryIndexAdapter: NLQueryReadOnlyIndexProviding, Sendable {
    private static let storagePageLimit = 1_000

    private let storage: StorageActor
    private let scanID: Int64?

    init(storage: StorageActor, scanID: Int64?) {
        self.storage = storage
        self.scanID = scanID
    }

    func loadReadOnlySnapshot(maxRecords: Int) async throws -> NLQueryIndexSnapshot {
        try Task.checkCancellation()
        guard let scanID else {
            // 显式无扫描记录的空白数据库：明确报告覆盖完整且无已存数据。
            return NLQueryIndexSnapshot(coverage: .complete, records: [])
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

        guard let scan else {
            return NLQueryIndexSnapshot(coverage: .unknown, records: [])
        }
        // 运行中、已取消或失败的扫描不可视为完整可用索引，绝不伪装为空数据。
        guard scan.status == .completed else {
            return NLQueryIndexSnapshot(coverage: .unknown, records: [])
        }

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
                    records.append(try Self.makeRecord(from: indexed, scanRootPath: scan.rootPath))
                    if records.count >= budgetCutoff {
                        let coverage: NLQueryIndexCoverage = hasPermissionGap ? .partialPermissionGap : .complete
                        return NLQueryIndexSnapshot(coverage: coverage, records: records)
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

        let coverage: NLQueryIndexCoverage = hasPermissionGap ? .partialPermissionGap : .complete
        return NLQueryIndexSnapshot(coverage: coverage, records: records)
    }

    private static func makeRecord(
        from indexed: IndexedFileNode,
        scanRootPath: String
    ) throws -> NLQueryIndexRecord {
        let node = indexed.node
        guard node.size.allocatedBytes >= 0 else {
            throw NLQueryExecutionError.corruptedIndex
        }
        let category = classifyCategory(for: node.path)
        let leafLabel: String
        if node.path == scanRootPath {
            leafLabel = "<scan-root>"
        } else {
            leafLabel = sanitizedLeafName(node.name, fallbackID: indexed.id)
        }
        let displayLabel = "\(category.rawValue)/\(leafLabel)"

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

    private static func sanitizedLeafName(_ rawName: String, fallbackID: Int64) -> String {
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.contains("/"),
              !trimmed.contains("\0"),
              trimmed != ".",
              trimmed != ".."
        else {
            return "entry-\(fallbackID)"
        }
        return trimmed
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
