import Foundation
@testable import SpaceGuardAI
import SpaceGuardCore
import Testing

private struct NLQueryExecutionWaitTimeoutError: Error, LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// 受锁单终态等待门：保证无论“信号 / 超时 / 取消”与“continuation 登记”谁先发生，
/// 均恰好以单一终态完成一次 `CheckedContinuation`。
private final class BoundedAIGate<Value: Sendable>: @unchecked Sendable {
    private enum State {
        case pending
        case waiting(CheckedContinuation<Value, Error>)
        case completed(Result<Value, Error>)
    }

    private let lock = NSLock()
    private var state: State = .pending

    func register(_ continuation: CheckedContinuation<Value, Error>) {
        let immediate: Result<Value, Error>? = lock.withLock {
            switch state {
            case .pending:
                state = .waiting(continuation)
                return nil
            case .waiting:
                return nil
            case .completed(let result):
                return result
            }
        }
        if let immediate {
            continuation.resume(with: immediate)
        }
    }

    func complete(with result: Result<Value, Error>) {
        let continuation: CheckedContinuation<Value, Error>? = lock.withLock {
            switch state {
            case .pending:
                state = .completed(result)
                return nil
            case .waiting(let cont):
                state = .completed(result)
                return cont
            case .completed:
                return nil
            }
        }
        continuation?.resume(with: result)
    }
}

private func awaitBoundedAIGate<Value: Sendable>(
    gate: BoundedAIGate<Value>,
    timeoutMessage: String,
    timeoutSeconds: TimeInterval,
    onTerminate: @escaping @Sendable () -> BoundedAIGate<Value>?
) async throws -> Value {
    try await withTaskCancellationHandler {
        try await withThrowingTaskGroup(of: Value.self) { group in
            group.addTask {
                try await withCheckedThrowingContinuation { cont in
                    gate.register(cont)
                }
            }
            group.addTask {
                try await Task.sleep(for: .seconds(timeoutSeconds))
                let error = NLQueryExecutionWaitTimeoutError(message: "\(timeoutMessage)（\(timeoutSeconds)s）")
                let target = onTerminate() ?? gate
                target.complete(with: .failure(error))
                throw error
            }
            guard let first = try await group.next() else {
                throw NLQueryExecutionWaitTimeoutError(message: timeoutMessage)
            }
            group.cancelAll()
            return first
        }
    } onCancel: {
        let target = onTerminate() ?? gate
        target.complete(with: .failure(CancellationError()))
    }
}

private actor CountingIndexProvider: NLQueryReadOnlyIndexProviding {
    private(set) var loadCount: Int = 0
    private(set) var lastRequestedMaxRecords: Int?
    private let snapshot: NLQueryIndexSnapshot

    init(snapshot: NLQueryIndexSnapshot) {
        self.snapshot = snapshot
    }

    func loadReadOnlySnapshot(maxRecords: Int) async throws -> NLQueryIndexSnapshot {
        loadCount += 1
        lastRequestedMaxRecords = maxRecords
        try Task.checkCancellation()
        return snapshot
    }
}

private final class SuspendableIndexProvider: NLQueryReadOnlyIndexProviding, @unchecked Sendable {
    private let lock = NSLock()
    private let snapshot: NLQueryIndexSnapshot
    private let loadTimeoutSeconds: TimeInterval
    private var resumedEarly = false
    private var rawIsSuspended = false
    private var loadGate: (id: UUID, gate: BoundedAIGate<NLQueryIndexSnapshot>)?
    private var suspendedWaiters: [(id: UUID, gate: BoundedAIGate<Void>)] = []

    init(snapshot: NLQueryIndexSnapshot, loadTimeoutSeconds: TimeInterval = 2.0) {
        self.snapshot = snapshot
        self.loadTimeoutSeconds = loadTimeoutSeconds
    }

    var isSuspended: Bool {
        lock.withLock { rawIsSuspended }
    }

    func loadReadOnlySnapshot(maxRecords: Int) async throws -> NLQueryIndexSnapshot {
        _ = maxRecords
        let gateID = UUID()
        let gate = BoundedAIGate<NLQueryIndexSnapshot>()
        let (shouldReturnImmediately, waiters) = lock.withLock { () -> (Bool, [BoundedAIGate<Void>]) in
            if resumedEarly {
                return (true, [])
            }
            rawIsSuspended = true
            loadGate = (id: gateID, gate: gate)
            let ready = suspendedWaiters.map(\.gate)
            suspendedWaiters.removeAll()
            return (false, ready)
        }
        waiters.forEach { $0.complete(with: .success(())) }
        if shouldReturnImmediately {
            return snapshot
        }

        return try await awaitBoundedAIGate(
            gate: gate,
            timeoutMessage: "等待 NLQuery 挂起加载恢复超时",
            timeoutSeconds: loadTimeoutSeconds,
            onTerminate: { [self] in
                lock.withLock {
                    rawIsSuspended = false
                    guard loadGate?.id == gateID else { return nil }
                    let current = loadGate?.gate
                    loadGate = nil
                    return current
                }
            }
        )
    }

    func waitUntilSuspended(timeoutSeconds: TimeInterval = 2.0) async throws {
        let waiterID = UUID()
        let gate = BoundedAIGate<Void>()
        let alreadySuspended = lock.withLock { () -> Bool in
            if rawIsSuspended { return true }
            suspendedWaiters.append((id: waiterID, gate: gate))
            return false
        }
        if alreadySuspended { return }

        try await awaitBoundedAIGate(
            gate: gate,
            timeoutMessage: "等待 SuspendableIndexProvider 进入挂起超时",
            timeoutSeconds: timeoutSeconds,
            onTerminate: { [self] in
                lock.withLock {
                    guard let idx = suspendedWaiters.firstIndex(where: { $0.id == waiterID }) else { return nil }
                    return suspendedWaiters.remove(at: idx).gate
                }
            }
        )
    }

    func resume() {
        let gate = lock.withLock { () -> BoundedAIGate<NLQueryIndexSnapshot>? in
            rawIsSuspended = false
            if let current = loadGate?.gate {
                loadGate = nil
                return current
            }
            resumedEarly = true
            return nil
        }
        gate?.complete(with: .success(snapshot))
    }
}

struct NLQueryExecutionTests {
    private let evaluatedAt = Date(timeIntervalSince1970: 1_765_000_000)

    private func record(
        suffix: Int,
        label: String,
        type: FileEntryType = .directory,
        category: AIPathCategory? = .userLibraryCache,
        bytes: UInt64,
        ageSeconds: TimeInterval?
    ) -> NLQueryIndexRecord {
        let hex = String(format: "%012d", suffix)
        let uuid = UUID(uuidString: "00000000-0000-0000-0000-\(hex)") ?? UUID()
        return NLQueryIndexRecord(
            id: uuid,
            displayLabel: label,
            entryType: type,
            category: category,
            allocatedBytes: bytes,
            modifiedAt: ageSeconds.map { evaluatedAt.addingTimeInterval(-$0) }
        )
    }

    @Test func disabledExecutorRefusesWithoutTouchingIndexProvider() async {
        let provider = CountingIndexProvider(
            snapshot: NLQueryIndexSnapshot(coverage: .complete, records: [])
        )
        let executor = NLQueryReadOnlyExecutor(indexProvider: provider)

        #expect(await executor.isFeatureEnabled() == false)
        let outcome = await executor.execute(query: "列出缓存", evaluatedAt: evaluatedAt)
        #expect(outcome == .failure(.featureDisabled))
        #expect(await provider.loadCount == 0)

        await executor.setEnabled(true)
        #expect(await executor.isFeatureEnabled() == true)
        await executor.setEnabled(false)
        let disabledAgain = await executor.execute(query: "list caches", evaluatedAt: evaluatedAt)
        #expect(disabledAgain == .failure(.featureDisabled))
        #expect(await provider.loadCount == 0)
    }

    @Test func validFiltersRespectInclusiveBytesExclusiveAgeAndDeterministicSorting() async throws {
        let exact30Days = Double(30) * 86_400
        let exact2GiB: UInt64 = 2_147_483_648

        let items = [
            // 刚好 2 GiB + 超过 30 天（30d + 1s）-> 应命中
            record(suffix: 1, label: "cache-older-exact-size", bytes: exact2GiB, ageSeconds: exact30Days + 1),
            // 大体积但刚好等于 30 天（不满足“严格超过 30 天”）-> 不命中
            record(suffix: 2, label: "cache-boundary-30d", bytes: exact2GiB * 2, ageSeconds: exact30Days),
            // 大体积但未知修改时间 -> 不命中
            record(suffix: 3, label: "cache-unknown-date", bytes: exact2GiB * 3, ageSeconds: nil),
            // 超过 30 天且更大体积（4 GiB，40 天）-> 应命中并按修改时间从新到旧排第二、按体积排第一
            record(suffix: 4, label: "cache-40d-4gib", bytes: exact2GiB * 2, ageSeconds: Double(40) * 86_400),
            // 日志类别 -> 目标不匹配缓存
            record(suffix: 5, label: "log-old", category: .userLibraryLogs, bytes: exact2GiB * 2, ageSeconds: exact30Days + 100)
        ]

        let executor = NLQueryReadOnlyExecutor(
            indexProvider: InMemoryNLQueryIndexProvider(
                snapshot: NLQueryIndexSnapshot(coverage: .complete, records: items)
            ),
            isEnabled: true
        )

        let byAge = await executor.execute(
            query: "查找缓存 且 至少占用2 GiB 且 最后修改超过30天 且 按修改时间从新到旧 且 最多10条",
            evaluatedAt: evaluatedAt
        )
        guard case let .success(.matched(ageResult)) = byAge else {
            Issue.record("合法中文筛选应返回命中结果：\(byAge)")
            return
        }
        #expect(ageResult.items.map(\.displayLabel) == ["cache-older-exact-size", "cache-40d-4gib"])
        #expect(ageResult.totalMatchedInSnapshot == 2)
        #expect(!ageResult.hasMoreWithinLimit)

        let bySize = await executor.execute(
            query: "show caches and using at least 2 GiB and modified more than 30 days ago and sort by allocated size descending and limit 10",
            evaluatedAt: evaluatedAt
        )
        guard case let .success(.matched(sizeResult)) = bySize else {
            Issue.record("合法英文筛选应返回命中结果：\(bySize)")
            return
        }
        #expect(sizeResult.items.map(\.displayLabel) == ["cache-40d-4gib", "cache-older-exact-size"])
    }

    @Test func boundedPaginationSlicesWithinPlanLimitAndRejectsInvalidBounds() async {
        let items = (1...5).map { idx in
            record(
                suffix: idx,
                label: "item-\(idx)",
                bytes: UInt64(idx) * 1_000_000,
                ageSeconds: Double(idx) * 1_000
            )
        }
        let executor = NLQueryReadOnlyExecutor(
            indexProvider: InMemoryNLQueryIndexProvider(
                snapshot: NLQueryIndexSnapshot(coverage: .complete, records: items)
            ),
            isEnabled: true
        )

        // plan.limit == 4，每页 2 条，第 1 页应有 hasMoreWithinLimit == true
        let page1 = await executor.execute(
            query: "list caches and limit 4",
            page: NLQueryPageRequest(offset: 0, pageSize: 2),
            evaluatedAt: evaluatedAt
        )
        guard case let .success(.matched(result1)) = page1 else {
            Issue.record("第 1 页应成功：\(page1)")
            return
        }
        #expect(result1.items.map(\.displayLabel) == ["item-5", "item-4"])
        #expect(result1.totalMatchedInSnapshot == 5)
        #expect(result1.effectiveLimit == 4)
        #expect(result1.hasMoreWithinLimit)

        // 第 2 页（offset 2, pageSize 2）到达 limit 4 边界，hasMoreWithinLimit == false
        let page2 = await executor.execute(
            query: "list caches and limit 4",
            page: NLQueryPageRequest(offset: 2, pageSize: 2),
            evaluatedAt: evaluatedAt
        )
        guard case let .success(.matched(result2)) = page2 else {
            Issue.record("第 2 页应成功：\(page2)")
            return
        }
        #expect(result2.items.map(\.displayLabel) == ["item-3", "item-2"])
        #expect(!result2.hasMoreWithinLimit)

        // offset 超出 capped limit 4 时应安全返回空切片
        let page3 = await executor.execute(
            query: "list caches and limit 4",
            page: NLQueryPageRequest(offset: 4, pageSize: 2),
            evaluatedAt: evaluatedAt
        )
        guard case let .success(.matched(result3)) = page3 else {
            Issue.record("越过上限的 offset 应安全返回空页：\(page3)")
            return
        }
        #expect(result3.items.isEmpty)
        #expect(!result3.hasMoreWithinLimit)

        // 非法分页参数拒绝
        #expect(
            await executor.execute(
                query: "list caches",
                page: NLQueryPageRequest(offset: -1, pageSize: 10),
                evaluatedAt: evaluatedAt
            ) == .failure(.invalidPagination)
        )
        #expect(
            await executor.execute(
                query: "list caches",
                page: NLQueryPageRequest(offset: 0, pageSize: 101),
                evaluatedAt: evaluatedAt
            ) == .failure(.invalidPagination)
        )
    }

    @Test func distinguishesEmptyStoreCoverageGapAndNoMatches() async {
        let emptyComplete = NLQueryReadOnlyExecutor(
            indexProvider: InMemoryNLQueryIndexProvider(
                snapshot: NLQueryIndexSnapshot(coverage: .complete, records: [])
            ),
            isEnabled: true
        )
        #expect(await emptyComplete.execute(query: "列出缓存", evaluatedAt: evaluatedAt) == .success(.emptyNoStoredData))

        let emptyWithGap = NLQueryReadOnlyExecutor(
            indexProvider: InMemoryNLQueryIndexProvider(
                snapshot: NLQueryIndexSnapshot(coverage: .partialPermissionGap, records: [])
            ),
            isEnabled: true
        )
        #expect(
            await emptyWithGap.execute(query: "列出缓存", evaluatedAt: evaluatedAt)
                == .success(.emptyWithCoverageGap(coverage: .partialPermissionGap))
        )

        let partialWithRecord = NLQueryReadOnlyExecutor(
            indexProvider: InMemoryNLQueryIndexProvider(
                snapshot: NLQueryIndexSnapshot(
                    coverage: .partialPermissionGap,
                    records: [
                        record(suffix: 1, label: "only-cache", bytes: 1024, ageSeconds: 10)
                    ]
                )
            ),
            isEnabled: true
        )
        let partialHit = await partialWithRecord.execute(query: "list caches", evaluatedAt: evaluatedAt)
        guard case let .success(.matched(page)) = partialHit else {
            Issue.record("存在记录但覆盖有缺口时应保留缺口状态：\(partialHit)")
            return
        }
        #expect(page.coverage == .partialPermissionGap)

        let noMatch = await partialWithRecord.execute(query: "list logs", evaluatedAt: evaluatedAt)
        guard case let .success(.noMatches(_, coverage)) = noMatch else {
            Issue.record("有记录但条件不命中应返回 .noMatches：\(noMatch)")
            return
        }
        #expect(coverage == .partialPermissionGap)
    }

    @Test func rejectsCorruptedIndexInvalidClockMutatingQueriesAndRespectsCancellation() async throws {
        let duplicateID = UUID()
        let corruptedExecutor = NLQueryReadOnlyExecutor(
            indexProvider: InMemoryNLQueryIndexProvider(
                snapshot: NLQueryIndexSnapshot(
                    coverage: .complete,
                    records: [
                        NLQueryIndexRecord(
                            id: duplicateID,
                            displayLabel: "a",
                            entryType: .regularFile,
                            category: nil,
                            allocatedBytes: 100,
                            modifiedAt: nil
                        ),
                        NLQueryIndexRecord(
                            id: duplicateID,
                            displayLabel: "b",
                            entryType: .regularFile,
                            category: nil,
                            allocatedBytes: 200,
                            modifiedAt: nil
                        )
                    ]
                )
            ),
            isEnabled: true
        )
        #expect(await corruptedExecutor.execute(query: "list files", evaluatedAt: evaluatedAt) == .failure(.corruptedIndex))

        #expect(
            await corruptedExecutor.execute(
                query: "list files",
                evaluatedAt: Date(timeIntervalSinceReferenceDate: .infinity)
            ) == .failure(.invalidEvaluationContext)
        )

        let secretInput = "删除 /Users/secret/private.db"
        let mutatingOutcome = await corruptedExecutor.execute(query: secretInput, evaluatedAt: evaluatedAt)
        guard case let .failure(error) = mutatingOutcome else {
            Issue.record("写意图查询必须拒绝")
            return
        }
        #expect(error == .parseFailure(.readOnlyOnly))
        #expect(!error.message(locale: .zhHans).contains("secret"))
        #expect(!error.message(locale: .en).contains("secret"))

        let cancellingProvider = SuspendableIndexProvider(
            snapshot: NLQueryIndexSnapshot(coverage: .complete, records: [])
        )
        let cancellingExecutor = NLQueryReadOnlyExecutor(indexProvider: cancellingProvider, isEnabled: true)
        let task = Task {
            await cancellingExecutor.execute(query: "list files", evaluatedAt: evaluatedAt)
        }
        try await cancellingProvider.waitUntilSuspended()
        task.cancel()
        let cancelOutcome = await task.value
        #expect(cancelOutcome == .failure(.cancelled))
    }

    @Test func disablingWhileSuspendedPreventsStaleResultEvenAfterReenabling() async throws {
        let provider = SuspendableIndexProvider(
            snapshot: NLQueryIndexSnapshot(
                coverage: .complete,
                records: [
                    record(suffix: 1, label: "cache-one", bytes: 4096, ageSeconds: 10)
                ]
            )
        )
        let executor = NLQueryReadOnlyExecutor(indexProvider: provider, isEnabled: true)

        let queryTask = Task {
            await executor.execute(query: "list caches", evaluatedAt: evaluatedAt)
        }
        try await provider.waitUntilSuspended()
        #expect(provider.isSuspended)

        // 挂起期间先关闭再重新开启：上一代挂起请求绝不能复活返回数据
        await executor.setEnabled(false)
        await executor.setEnabled(true)
        provider.resume()

        let outcome = await queryTask.value
        #expect(outcome == .failure(.featureDisabled))
    }

    @Test func enforcesBoundedSnapshotBudgetBeforeProcessingAndPreservesCoverage() async {
        let budget = 64
        let withinBudgetRecords = (1...budget).map { idx in
            record(suffix: idx, label: "cache-\(idx)", bytes: UInt64(idx) * 1024, ageSeconds: 60)
        }
        let overBudgetRecords = (1...(budget + 1)).map { idx in
            record(suffix: idx, label: "cache-\(idx)", bytes: UInt64(idx) * 1024, ageSeconds: 60)
        }

        let withinProvider = CountingIndexProvider(
            snapshot: NLQueryIndexSnapshot(coverage: .complete, records: withinBudgetRecords)
        )
        let withinExecutor = NLQueryReadOnlyExecutor(
            indexProvider: withinProvider,
            isEnabled: true,
            maxSnapshotRecords: budget
        )
        let withinResult = await withinExecutor.execute(query: "list caches and limit 10", evaluatedAt: evaluatedAt)
        guard case let .success(.matched(page)) = withinResult else {
            Issue.record("等于预算上限的正常集合应顺利返回：\(withinResult)")
            return
        }
        #expect(page.items.count == 10)
        #expect(page.totalMatchedInSnapshot == budget)
        #expect(await withinProvider.lastRequestedMaxRecords == budget)

        // 超出预算（包含权限缺口状态）：必须返回 .indexBudgetExceeded(coverage:) 而不伪装成空库或无命中
        let overProvider = CountingIndexProvider(
            snapshot: NLQueryIndexSnapshot(coverage: .partialPermissionGap, records: overBudgetRecords)
        )
        let overExecutor = NLQueryReadOnlyExecutor(
            indexProvider: overProvider,
            isEnabled: true,
            maxSnapshotRecords: budget
        )
        let overResult = await overExecutor.execute(query: "list caches", evaluatedAt: evaluatedAt)
        #expect(overResult == .failure(.indexBudgetExceeded(coverage: .partialPermissionGap)))
        #expect(await overProvider.lastRequestedMaxRecords == budget)
    }

    @Test func boundedProviderGateCleansUpOnTimeoutCancelAndPreCompletedRegistration() async throws {
        let sample = NLQueryIndexSnapshot(coverage: .complete, records: [])
        let timedOutProvider = SuspendableIndexProvider(snapshot: sample, loadTimeoutSeconds: 0.05)
        do {
            _ = try await timedOutProvider.loadReadOnlySnapshot(maxRecords: 10)
            Issue.record("未获 resume 时挂起加载必须在有限超时后抛出错误")
        } catch is NLQueryExecutionWaitTimeoutError {
            // 期望快速超时退出
        }
        timedOutProvider.resume()

        let preCancelledGate = BoundedAIGate<Void>()
        preCancelledGate.complete(with: .failure(CancellationError()))
        do {
            try await withCheckedThrowingContinuation { cont in
                preCancelledGate.register(cont)
            }
            Issue.record("取消先于登记时晚到 register 必须立即抛出 CancellationError")
        } catch is CancellationError {
            // 期望立即返回终态
        }
        preCancelledGate.complete(with: .success(()))
    }
}
