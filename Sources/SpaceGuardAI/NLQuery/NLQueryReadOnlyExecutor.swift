import Foundation
import SpaceGuardCore

/// 只读索引快照的覆盖度说明（权限缺口绝不可伪装成空存储或完整索引）。
package enum NLQueryIndexCoverage: String, Sendable, Equatable {
    case complete
    case partialPermissionGap
    case unknown
}

/// 受限只读索引中的单条脱敏摘要记录（绝不包含自由 SQL、原始文件内容或删除授权）。
package struct NLQueryIndexRecord: Identifiable, Sendable, Equatable {
    package let id: UUID
    package let displayLabel: String
    package let entryType: FileEntryType
    package let category: AIPathCategory?
    package let allocatedBytes: UInt64
    package let modifiedAt: Date?

    package init(
        id: UUID,
        displayLabel: String,
        entryType: FileEntryType,
        category: AIPathCategory?,
        allocatedBytes: UInt64,
        modifiedAt: Date?
    ) {
        self.id = id
        self.displayLabel = displayLabel
        self.entryType = entryType
        self.category = category
        self.allocatedBytes = allocatedBytes
        self.modifiedAt = modifiedAt
    }
}

/// 注入或加载到的只读索引快照。
package struct NLQueryIndexSnapshot: Sendable, Equatable {
    package let coverage: NLQueryIndexCoverage
    package let records: [NLQueryIndexRecord]

    package init(coverage: NLQueryIndexCoverage, records: [NLQueryIndexRecord]) {
        self.coverage = coverage
        self.records = records
    }
}

/// 只读索引数据源协议（禁止写语句、禁止任意 SQL、禁止扫描未授权目录）。
package protocol NLQueryReadOnlyIndexProviding: Sendable {
    func loadReadOnlySnapshot() async throws -> NLQueryIndexSnapshot
}

/// 纯内存只读索引数据源，用于隔离单测与离线验证。
package struct InMemoryNLQueryIndexProvider: NLQueryReadOnlyIndexProviding, Sendable {
    private let loader: @Sendable () async throws -> NLQueryIndexSnapshot

    package init(snapshot: NLQueryIndexSnapshot) {
        self.loader = { snapshot }
    }

    package init(loader: @escaping @Sendable () async throws -> NLQueryIndexSnapshot) {
        self.loader = loader
    }

    package func loadReadOnlySnapshot() async throws -> NLQueryIndexSnapshot {
        try await loader()
    }
}

/// 有界分页请求（严格限定 offset 与 pageSize 范围）。
package struct NLQueryPageRequest: Sendable, Equatable {
    package static let maximumOffset = 10_000
    package static let maximumPageSize = 100

    package let offset: Int
    package let pageSize: Int?

    package init(offset: Int = 0, pageSize: Int? = nil) {
        self.offset = offset
        self.pageSize = pageSize
    }
}

/// 有界分页筛选结果。
package struct NLQueryPageResult: Sendable, Equatable {
    package let plan: NLQueryPlan
    package let items: [NLQueryIndexRecord]
    package let offset: Int
    package let effectiveLimit: Int
    package let totalMatchedInSnapshot: Int
    package let hasMoreWithinLimit: Bool
    package let coverage: NLQueryIndexCoverage
}

/// 受限只读筛选执行结果：严格区分无数据、权限缺口、无命中与有界命中页。
package enum NLQueryExecutionOutcome: Sendable, Equatable {
    /// 索引覆盖完整且无任何已存数据
    case emptyNoStoredData
    /// 索引无数据且存在权限缺口或覆盖未知（绝不伪装为空数据）
    case emptyWithCoverageGap(coverage: NLQueryIndexCoverage)
    /// 存在已存数据，但当前筛选条件未命中任何记录
    case noMatches(plan: NLQueryPlan, coverage: NLQueryIndexCoverage)
    /// 命中并经过确定性排序与有界分页的结果
    case matched(NLQueryPageResult)
}

/// 受限只读筛选执行错误域（全部采用固定脱敏本地文案，绝不回显用户输入或 SQL/路径）。
package enum NLQueryExecutionError: Error, Sendable, Equatable {
    case featureDisabled
    case parseFailure(NLQueryFailure)
    case invalidPagination
    case invalidEvaluationContext
    case corruptedIndex
    case indexUnavailable
    case cancelled

    package func message(locale: AILocale) -> String {
        switch (self, locale) {
        case (.featureDisabled, .zhHans):
            return "自然语言只读筛选默认处于关闭状态，请先显式启用。"
        case (.featureDisabled, .en):
            return "Natural-language read-only filtering is disabled by default. Enable it explicitly first."
        case let (.parseFailure(failure), _):
            return failure.message(locale: locale)
        case (.invalidPagination, .zhHans):
            return "分页参数超出安全范围（偏移 0..10000，每页 1..100）。"
        case (.invalidPagination, .en):
            return "Pagination parameters are out of allowed bounds (offset 0..10000, page size 1..100)."
        case (.invalidEvaluationContext, .zhHans):
            return "时间评估上下文无效，已拒绝执行只读筛选。"
        case (.invalidEvaluationContext, .en):
            return "The evaluation timestamp is invalid; read-only filtering was rejected."
        case (.corruptedIndex, .zhHans):
            return "只读索引快照存在重复或异常记录，已 fail-closed 拦截。"
        case (.corruptedIndex, .en):
            return "The read-only index snapshot contains duplicate or invalid records and was rejected fail-closed."
        case (.indexUnavailable, .zhHans):
            return "只读索引数据当前不可用，请稍后重试。"
        case (.indexUnavailable, .en):
            return "The read-only index snapshot is currently unavailable."
        case (.cancelled, .zhHans):
            return "只读筛选请求已取消。"
        case (.cancelled, .en):
            return "The read-only filter request was cancelled."
        }
    }
}

/// 受限只读自然语言索引筛选执行器：
/// - 默认关闭（`isEnabled == false`），未启用时零访问索引提供方；
/// - 仅接受 `NLQueryParser.parse(_:)` 产出的受限 `NLQueryPlan`，绝不执行模型文本或自由 SQL；
/// - 零网络、零真实文件读写、零写语句，支持有界分页、协同取消与 fail-closed 索引校验。
package actor NLQueryReadOnlyExecutor {
    private let indexProvider: any NLQueryReadOnlyIndexProviding
    private var isEnabled: Bool

    package init(
        indexProvider: any NLQueryReadOnlyIndexProviding,
        isEnabled: Bool = false
    ) {
        self.indexProvider = indexProvider
        self.isEnabled = isEnabled
    }

    package func setEnabled(_ enabled: Bool) {
        isEnabled = enabled
    }

    package func isFeatureEnabled() -> Bool {
        isEnabled
    }

    package func execute(
        query: String,
        page: NLQueryPageRequest = NLQueryPageRequest(),
        evaluatedAt: Date
    ) async -> Result<NLQueryExecutionOutcome, NLQueryExecutionError> {
        guard isEnabled else {
            return .failure(.featureDisabled)
        }
        guard !Task.isCancelled else {
            return .failure(.cancelled)
        }
        guard evaluatedAt.timeIntervalSinceReferenceDate.isFinite else {
            return .failure(.invalidEvaluationContext)
        }
        guard (0...NLQueryPageRequest.maximumOffset).contains(page.offset) else {
            return .failure(.invalidPagination)
        }
        if let pageSize = page.pageSize, !(1...NLQueryPageRequest.maximumPageSize).contains(pageSize) {
            return .failure(.invalidPagination)
        }

        let plan: NLQueryPlan
        switch NLQueryParser.parse(query) {
        case let .success(parsedPlan):
            plan = parsedPlan
        case let .failure(failure):
            return .failure(.parseFailure(failure))
        }

        let snapshot: NLQueryIndexSnapshot
        do {
            snapshot = try await indexProvider.loadReadOnlySnapshot()
        } catch is CancellationError {
            return .failure(.cancelled)
        } catch {
            return .failure(.indexUnavailable)
        }

        guard !Task.isCancelled else {
            return .failure(.cancelled)
        }
        guard Self.validateSnapshotFailClosed(snapshot) else {
            return .failure(.corruptedIndex)
        }

        if snapshot.records.isEmpty {
            if snapshot.coverage == .complete {
                return .success(.emptyNoStoredData)
            }
            return .success(.emptyWithCoverageGap(coverage: snapshot.coverage))
        }

        var matched: [NLQueryIndexRecord] = []
        for (index, record) in snapshot.records.enumerated() {
            if index & 63 == 63, Task.isCancelled {
                return .failure(.cancelled)
            }
            if Self.matches(record: record, plan: plan, evaluatedAt: evaluatedAt) {
                matched.append(record)
            }
        }

        guard !Task.isCancelled else {
            return .failure(.cancelled)
        }

        guard !matched.isEmpty else {
            return .success(.noMatches(plan: plan, coverage: snapshot.coverage))
        }

        let sorted = Self.sortRecords(matched, by: plan.sort)
        let capped = Array(sorted.prefix(plan.limit))
        let effectivePageSize = min(page.pageSize ?? plan.limit, plan.limit)

        let items: [NLQueryIndexRecord]
        if page.offset >= capped.count {
            items = []
        } else {
            let upperBound = min(capped.count, page.offset + effectivePageSize)
            items = Array(capped[page.offset..<upperBound])
        }

        let hasMoreWithinLimit = (page.offset + items.count) < capped.count
        return .success(
            .matched(
                NLQueryPageResult(
                    plan: plan,
                    items: items,
                    offset: page.offset,
                    effectiveLimit: plan.limit,
                    totalMatchedInSnapshot: matched.count,
                    hasMoreWithinLimit: hasMoreWithinLimit,
                    coverage: snapshot.coverage
                )
            )
        )
    }

    private static func validateSnapshotFailClosed(_ snapshot: NLQueryIndexSnapshot) -> Bool {
        var seenIDs = Set<UUID>()
        seenIDs.reserveCapacity(snapshot.records.count)
        for record in snapshot.records {
            guard seenIDs.insert(record.id).inserted else {
                return false
            }
            if let modifiedAt = record.modifiedAt, !modifiedAt.timeIntervalSinceReferenceDate.isFinite {
                return false
            }
        }
        return true
    }

    private static func matches(
        record: NLQueryIndexRecord,
        plan: NLQueryPlan,
        evaluatedAt: Date
    ) -> Bool {
        switch plan.target {
        case let .node(expectedType):
            guard record.entryType == expectedType else { return false }
        case let .category(expectedCategory):
            guard record.category == expectedCategory else { return false }
        }

        if let minimumAllocatedBytes = plan.minimumAllocatedBytes,
           record.allocatedBytes < minimumAllocatedBytes {
            return false
        }

        if let modifiedMoreThanDays = plan.modifiedMoreThanDays {
            guard let modifiedAt = record.modifiedAt else {
                return false
            }
            let thresholdSeconds = Double(modifiedMoreThanDays) * 86_400
            guard evaluatedAt.timeIntervalSince(modifiedAt) > thresholdSeconds else {
                return false
            }
        }

        return true
    }

    private static func sortRecords(
        _ records: [NLQueryIndexRecord],
        by sort: NLQuerySort
    ) -> [NLQueryIndexRecord] {
        records.sorted { lhs, rhs in
            switch sort {
            case .allocatedBytesDescending:
                if lhs.allocatedBytes != rhs.allocatedBytes {
                    return lhs.allocatedBytes > rhs.allocatedBytes
                }
            case .modifiedNewestFirst:
                switch (lhs.modifiedAt, rhs.modifiedAt) {
                case let (leftDate?, rightDate?) where leftDate != rightDate:
                    return leftDate > rightDate
                case (_?, nil):
                    return true
                case (nil, _?):
                    return false
                default:
                    break
                }
            }
            return lhs.id.uuidString < rhs.id.uuidString
        }
    }
}
