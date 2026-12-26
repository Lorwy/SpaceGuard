import Foundation
import SpaceGuardCore
import SpaceGuardStorage

/// 删除事务执行结果（将账本持久化记录、整卷观测差值与未决对账记录严格分离）。
public struct DeletionExecutionResult: Sendable, Equatable {
    /// 持久化后的操作事务记录（其中 `actualFreedBytes` 始终保持 `nil`，不以整卷差值冒充实测释放）
    public let operation: StoredOperation

    /// 整卷可用空间的观测参考差值（仅作参考，不可作为本操作实际释放字节数）
    public let observedVolumeDeltaBytes: Int64?

    /// 当前操作关联的未决/需对账记录列表（非空表示存在暂停待核实条目）
    public let pendingReconciliationRecords: [ReconciliationRecord]

    /// 创建删除事务执行结果。
    public init(
        operation: StoredOperation,
        observedVolumeDeltaBytes: Int64?,
        pendingReconciliationRecords: [ReconciliationRecord] = []
    ) {
        self.operation = operation
        self.observedVolumeDeltaBytes = observedVolumeDeltaBytes
        self.pendingReconciliationRecords = pendingReconciliationRecords
    }
}

/// 事务式非提权删除执行引擎。
///
/// 安全边界说明：
/// 1. 阶段稿默认使用 `DisabledTrashAdapter`，绝不默认触发真实磁盘废纸篓操作；
/// 2. 不将 `#7` 的只读预检证据作为执行许可，而是在执行点独立核验授权、取消状态与实时对象身份；
/// 3. 移动前通过 `ReconciliationJournal` 独占领取条目，移动后若去向不明或账本落盘失败则进入未决对账暂停状态；
/// 4. 整卷可用容量差值仅作 `observedVolumeDeltaBytes` 观测返回，账本 `actualFreedBytes` 严格保持 `nil`。
public actor DeletionExecutorActor {
    private var ledger: FeatureLedger?
    private let authority: AuthorizationAuthority
    private let preflightVerifier: PreflightVerifier
    private let probe: any ReadOnlyTargetProbing
    private let trashAdapter: any TrashAdapting
    private let capacityMeasurer: any VolumeCapacityMeasuring
    private let reconciliationJournal: ReconciliationJournal
    private let denylist: HardcodedDenylist
    private let clock: @Sendable () -> Date
    private var activeOperations: Set<UUID> = []
    private let beforeLedgerCommitHook: (@Sendable (OperationItemOutcome) throws -> Void)?
    private let afterClaimBeforeReloadHook: (@Sendable () async throws -> Void)?

    /// 创建删除执行引擎实例。
    /// - Parameters:
    ///   - databaseURL: `FeatureLedger` 持久化 SQLite 数据库文件路径。
    ///   - authority: 共享权威授权状态容器。
    ///   - preflightVerifier: 只读静态/预检校验器（默认使用同一 `clock` 构建）。
    ///   - probe: 只读实时目标探针（默认使用 `PosixReadOnlyTargetProbe`）。
    ///   - trashAdapter: 非提权废纸篓适配器（阶段稿默认使用 `DisabledTrashAdapter` 停用真实磁盘操作）。
    ///   - capacityMeasurer: 卷可用容量观测器（仅用于参考观测差值）。
    ///   - reconciliationJournal: 原子持久化对账日志（默认落盘在数据库同级 `.reconciliation.json`）。
    ///   - denylist: 硬编码 Denylist 护栏实例。
    ///   - clock: 当前时钟提供函数（测试可注入可变时钟）。
    public init(
        databaseURL: URL,
        authority: AuthorizationAuthority,
        preflightVerifier: PreflightVerifier? = nil,
        probe: any ReadOnlyTargetProbing = PosixReadOnlyTargetProbe(),
        trashAdapter: any TrashAdapting = DisabledTrashAdapter(),
        capacityMeasurer: any VolumeCapacityMeasuring = SystemVolumeCapacityMeasurer(),
        reconciliationJournal: ReconciliationJournal? = nil,
        denylist: HardcodedDenylist = HardcodedDenylist(),
        clock: @escaping @Sendable () -> Date = Date.init
    ) throws {
        self.ledger = try FeatureLedger(databaseURL: databaseURL)
        self.authority = authority
        self.preflightVerifier = preflightVerifier ?? PreflightVerifier(clock: clock)
        self.probe = probe
        self.trashAdapter = trashAdapter
        self.capacityMeasurer = capacityMeasurer
        self.reconciliationJournal = reconciliationJournal
            ?? ReconciliationJournal(journalURL: ReconciliationJournal.defaultURL(forDatabaseURL: databaseURL))
        self.denylist = denylist
        self.clock = clock
        self.beforeLedgerCommitHook = nil
        self.afterClaimBeforeReloadHook = nil
    }

    init(
        databaseURL: URL,
        authority: AuthorizationAuthority,
        probe: any ReadOnlyTargetProbing,
        trashAdapter: any TrashAdapting,
        capacityMeasurer: any VolumeCapacityMeasuring,
        reconciliationJournal: ReconciliationJournal,
        denylist: HardcodedDenylist,
        clock: @escaping @Sendable () -> Date,
        beforeLedgerCommitHook: (@Sendable (OperationItemOutcome) throws -> Void)? = nil,
        afterClaimBeforeReloadHook: (@Sendable () async throws -> Void)? = nil
    ) throws {
        self.ledger = try FeatureLedger(databaseURL: databaseURL)
        self.authority = authority
        self.preflightVerifier = PreflightVerifier(clock: clock)
        self.probe = probe
        self.trashAdapter = trashAdapter
        self.capacityMeasurer = capacityMeasurer
        self.reconciliationJournal = reconciliationJournal
        self.denylist = denylist
        self.clock = clock
        self.beforeLedgerCommitHook = beforeLedgerCommitHook
        self.afterClaimBeforeReloadHook = afterClaimBeforeReloadHook
    }

    /// 关闭底层账本数据库连接。
    public func close() async throws {
        guard let activeLedger = ledger else { return }
        ledger = nil
        try await activeLedger.close()
    }

    /// 执行不可变删除事务清单（支持独占领取、未决对账暂停、幂等重试与断点恢复）。
    public func execute(
        manifest: OperationManifest,
        authorization: DeletionAuthorization,
        stepLimit: Int? = nil,
        cancellationCheck: (@Sendable () -> Bool)? = nil
    ) async throws -> DeletionExecutionResult {
        let activeLedger = try requireLedger()

        guard activeOperations.insert(manifest.id).inserted else {
            throw SpaceGuardError.storageError(
                reason: "操作 \(manifest.id.uuidString) 正在执行中，拒绝并发重入"
            )
        }
        defer { activeOperations.remove(manifest.id) }

        // 若存在未决对账记录，暂停拒绝直接重做该操作，直到对账完成
        let unresolved = try reconciliationJournal.records(forOperationID: manifest.id)
        guard unresolved.isEmpty else {
            throw SpaceGuardError.storageError(
                reason: "操作 \(manifest.id.uuidString) 存在 \(unresolved.count) 条未决对账记录，已暂停重试"
            )
        }

        var storedOperation = try await loadOrInitializeOperation(manifest: manifest, ledger: activeLedger)
        guard storedOperation.status == .pending else {
            return DeletionExecutionResult(
                operation: storedOperation,
                observedVolumeDeltaBytes: nil,
                pendingReconciliationRecords: []
            )
        }

        let pendingItems = pendingItemsToExecute(in: manifest, outcomes: storedOperation.outcomes)
        let samplePath = pendingItems.first?.canonicalPath ?? manifest.items.first?.canonicalPath
        let beforeAvailableBytes = samplePath.flatMap { capacityMeasurer.availableCapacityBytes(forPath: $0) }

        var wasCancelled = false
        var processedInThisRun = 0

        for item in pendingItems {
            if let stepLimit, processedInThisRun >= stepLimit {
                let current = try await reloadOperation(id: manifest.id, ledger: activeLedger)
                return DeletionExecutionResult(operation: current, observedVolumeDeltaBytes: nil)
            }

            let isExternallyCancelled = Task.isCancelled || (cancellationCheck?() ?? false)
            if isExternallyCancelled || wasCancelled {
                wasCancelled = true
                let skippedOutcome = OperationItemOutcome(
                    itemID: item.id,
                    status: .skipped,
                    trashPath: nil,
                    error: SpaceGuardError.cancelled.localizedDescription
                )
                try await commitOutcome(skippedOutcome, operationID: manifest.id, ledger: activeLedger)
            } else {
                let outcome = try await executeSingleItem(
                    item,
                    manifest: manifest,
                    authorization: authorization,
                    ledger: activeLedger,
                    cancellationCheck: cancellationCheck
                )
                if outcome.triggeredCancellation {
                    wasCancelled = true
                }
            }

            processedInThisRun += 1
            if let stepLimit, processedInThisRun >= stepLimit {
                let current = try await reloadOperation(id: manifest.id, ledger: activeLedger)
                return DeletionExecutionResult(operation: current, observedVolumeDeltaBytes: nil)
            }
        }

        storedOperation = try await reloadOperation(id: manifest.id, ledger: activeLedger)
        guard storedOperation.status == .pending else {
            let remainingRecords = try reconciliationJournal.records(forOperationID: manifest.id)
            return DeletionExecutionResult(
                operation: storedOperation,
                observedVolumeDeltaBytes: nil,
                pendingReconciliationRecords: remainingRecords
            )
        }
        let finalStatus = computeFinalStatus(outcomes: storedOperation.outcomes, wasCancelled: wasCancelled)
        let observedDelta = computeObservedVolumeDelta(
            beforeAvailableBytes: beforeAvailableBytes,
            samplePath: samplePath
        )

        // 卷空闲容量差值仅作观测参考，写入账本的 measuredFreedBytes 严格传 nil
        try await activeLedger.recordOperationProgress(
            id: manifest.id,
            outcomes: [],
            finalStatus: finalStatus,
            measuredFreedBytes: nil
        )
        let finalOperation = try await reloadOperation(id: manifest.id, ledger: activeLedger)
        let remainingRecords = try reconciliationJournal.records(forOperationID: manifest.id)
        return DeletionExecutionResult(
            operation: finalOperation,
            observedVolumeDeltaBytes: observedDelta,
            pendingReconciliationRecords: remainingRecords
        )
    }

    // MARK: - 私有辅助

    private func requireLedger() throws -> FeatureLedger {
        guard let activeLedger = ledger else {
            throw SpaceGuardError.storageError(reason: "DeletionExecutorActor 数据库连接已关闭")
        }
        return activeLedger
    }

    private func loadOrInitializeOperation(
        manifest: OperationManifest,
        ledger: FeatureLedger
    ) async throws -> StoredOperation {
        if let existing = try await ledger.operation(id: manifest.id) {
            guard existing.manifest.fingerprint == manifest.fingerprint,
                  existing.manifest == manifest else {
                throw SpaceGuardError.toctouMismatch(
                    path: "<manifest:\(manifest.id.uuidString)>",
                    reason: "已持久化清单与当前传入清单内容或指纹不一致，拒绝复用操作 ID"
                )
            }
            return existing
        }

        guard !manifest.items.isEmpty else {
            throw SpaceGuardError.toctouMismatch(
                path: "<manifest:\(manifest.id.uuidString)>",
                reason: "空清单不允许执行删除"
            )
        }

        _ = try preflightVerifier.staticPreflight(manifest: manifest, denylist: denylist)
        do {
            try await ledger.storeOperationManifest(manifest)
        } catch {
            // 多实例并发初始化同一 manifest.id 时可能触发主键冲突；若已由对端登记相同清单，直接复用
            if let racedExisting = try? await ledger.operation(id: manifest.id) {
                guard racedExisting.manifest.fingerprint == manifest.fingerprint,
                      racedExisting.manifest == manifest else {
                    throw SpaceGuardError.toctouMismatch(
                        path: "<manifest:\(manifest.id.uuidString)>",
                        reason: "已持久化清单与当前传入清单内容或指纹不一致，拒绝复用操作 ID"
                    )
                }
                return racedExisting
            }
            throw error
        }
        return try await reloadOperation(id: manifest.id, ledger: ledger)
    }

    private func reloadOperation(id: UUID, ledger: FeatureLedger) async throws -> StoredOperation {
        guard let reloaded = try await ledger.operation(id: id) else {
            throw SpaceGuardError.storageError(reason: "无法读取已登记的操作记录: \(id.uuidString)")
        }
        return reloaded
    }

    private func pendingItemsToExecute(
        in manifest: OperationManifest,
        outcomes: [OperationItemOutcome]
    ) -> [OperationManifestItem] {
        let statusByID = Dictionary(uniqueKeysWithValues: outcomes.map { ($0.itemID, $0.status) })
        return manifest.items.filter { statusByID[$0.id] == .pending }
    }

    private func executeSingleItem(
        _ item: OperationManifestItem,
        manifest: OperationManifest,
        authorization: DeletionAuthorization,
        ledger: FeatureLedger,
        cancellationCheck: (@Sendable () -> Bool)?
    ) async throws -> (outcome: OperationItemOutcome, triggeredCancellation: Bool) {
        // 1. 独立执行点核验：向权威容器校验授权 -> 实时只读采样 -> 采样后复检授权与完整字段一致
        let verifiedPath: String
        do {
            verifiedPath = try await verifyItemAtExecutionPoint(
                item,
                manifest: manifest,
                authorization: authorization,
                cancellationCheck: cancellationCheck
            )
        } catch let error as SpaceGuardError {
            let mapped = mapVerificationError(error, itemID: item.id)
            try await commitOutcome(mapped.outcome, operationID: manifest.id, ledger: ledger)
            return mapped
        } catch {
            let outcome = OperationItemOutcome(
                itemID: item.id,
                status: .toctouMismatch,
                trashPath: nil,
                error: error.localizedDescription
            )
            try await commitOutcome(outcome, operationID: manifest.id, ledger: ledger)
            return (outcome, false)
        }

        // 2. 移动前独占领取条目，进入 inFlight 未决状态
        try reconciliationJournal.claimInFlight(
            operationID: manifest.id,
            itemID: item.id,
            originalPath: verifiedPath,
            at: clock()
        )

        // 2.1 取得独占领取后必须重新读取权威账本；若尚未调用适配器前发生任何异常或取消，必须安全结清领取，防止遗留幽灵 inFlight
        let authoritativeOp = try await {
            do {
                if let afterClaimBeforeReloadHook {
                    try await afterClaimBeforeReloadHook()
                }
                return try await reloadOperation(id: manifest.id, ledger: ledger)
            } catch {
                try reconciliationJournal.settle(operationID: manifest.id, itemID: item.id)
                throw error
            }
        }()
        let authoritativeOutcome = authoritativeOp.outcomes.first(where: { $0.itemID == item.id })
        if authoritativeOp.status != .pending || authoritativeOutcome?.status != .pending {
            try reconciliationJournal.settle(operationID: manifest.id, itemID: item.id)
            let resolvedOutcome = authoritativeOutcome ?? OperationItemOutcome(
                itemID: item.id,
                status: .skipped,
                trashPath: nil,
                error: "操作已由其他实例终态"
            )
            return (resolvedOutcome, resolvedOutcome.status == .skipped)
        }

        // 2.2 重读权威账本异步挂起返回后、调用适配器前，再次以当前时钟复核取消状态与授权有效性
        do {
            guard !Task.isCancelled, !(cancellationCheck?() ?? false) else {
                throw SpaceGuardError.cancelled
            }
            try await authority.validate(
                authorization: authorization,
                for: item.id,
                in: manifest,
                now: clock()
            )
        } catch {
            // 尚未调用适配器（未产生任何副作用），仅安全释放本条 inFlight 领取并记为 skipped
            try reconciliationJournal.settle(operationID: manifest.id, itemID: item.id)
            let isCancelledOrRevoked = (error as? SpaceGuardError) == .cancelled
            let skippedOutcome = OperationItemOutcome(
                itemID: item.id,
                status: .skipped,
                trashPath: nil,
                error: error.localizedDescription
            )
            try await commitOutcome(skippedOutcome, operationID: manifest.id, ledger: ledger)
            return (skippedOutcome, isCancelledOrRevoked)
        }

        // 3. 调用废纸篓适配器；无论抛出异常或去向不明，均保留未决对账暂停状态（禁止清除或重试）
        let trashPath: String
        do {
            trashPath = try trashAdapter.moveToTrash(verifiedItem: item, resolvedPath: verifiedPath)
        } catch {
            try reconciliationJournal.markPendingReconciliation(
                operationID: manifest.id,
                itemID: item.id,
                originalPath: verifiedPath,
                state: .unresolvedExecution,
                trashPath: nil,
                errorReason: "废纸篓适配器执行异常，结果可能不明: \(error.localizedDescription)",
                at: clock()
            )
            throw SpaceGuardError.storageError(
                reason: "条目 \(item.id.uuidString) 移动阶段异常（\(error.localizedDescription)），已保留未决对账暂停状态"
            )
        }

        guard !trashPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            try reconciliationJournal.markPendingReconciliation(
                operationID: manifest.id,
                itemID: item.id,
                originalPath: verifiedPath,
                state: .unresolvedDestination,
                trashPath: nil,
                errorReason: "废纸篓适配器未返回有效去向路径",
                at: clock()
            )
            throw SpaceGuardError.storageError(
                reason: "条目 \(item.id.uuidString) 移动结果不明（未返回去向路径），已暂停等待对账"
            )
        }

        let completedOutcome = OperationItemOutcome(
            itemID: item.id,
            status: .completed,
            trashPath: trashPath,
            error: nil
        )
        do {
            try await commitOutcome(completedOutcome, operationID: manifest.id, ledger: ledger)
        } catch {
            try reconciliationJournal.markPendingReconciliation(
                operationID: manifest.id,
                itemID: item.id,
                originalPath: verifiedPath,
                state: .movedPendingLedger,
                trashPath: trashPath,
                errorReason: "移动已返回路径但账本落盘失败: \(error.localizedDescription)",
                at: clock()
            )
            throw SpaceGuardError.storageError(
                reason: "条目 \(item.id.uuidString) 已移入 \(trashPath) 但账本记账失败，已暂停等待对账"
            )
        }

        try reconciliationJournal.settle(operationID: manifest.id, itemID: item.id)
        return (completedOutcome, false)
    }

    private func verifyItemAtExecutionPoint(
        _ item: OperationManifestItem,
        manifest: OperationManifest,
        authorization: DeletionAuthorization,
        cancellationCheck: (@Sendable () -> Bool)?
    ) async throws -> String {
        guard !Task.isCancelled, !(cancellationCheck?() ?? false) else {
            throw SpaceGuardError.cancelled
        }

        try await authority.validate(authorization: authorization, for: item.id, in: manifest, now: clock())

        let observation = try probe.probe(item: item)

        // 采样后再次核验取消状态与授权（防止并发撤销或采样期间过期）
        guard !Task.isCancelled, !(cancellationCheck?() ?? false) else {
            throw SpaceGuardError.cancelled
        }
        try await authority.validate(authorization: authorization, for: item.id, in: manifest, now: clock())

        try manifest.verifyExecutionPreconditions(
            forItemID: item.id,
            snapshot: observation?.targetSnapshot,
            denylist: denylist
        )

        guard let observation,
              let resolvedPath = observation.targetSnapshot.resolvedPath,
              let observedIdentity = observation.targetSnapshot.observedIdentity,
              let observedLogicalBytes = observation.observedLogicalBytes,
              let observedModifiedAt = observation.observedModifiedAt,
              let recordedModifiedAt = item.modifiedAt,
              item.identity.isConfirmed,
              observedIdentity.isConfirmed,
              observedLogicalBytes == item.logicalBytes,
              abs(observedModifiedAt.timeIntervalSince(recordedModifiedAt)) <= 0.001 else {
            throw SpaceGuardError.toctouMismatch(
                path: item.canonicalPath,
                reason: "执行前实时观测字段缺失或发生 TOCTOU 漂移，拒绝执行"
            )
        }

        // 符号链接仅传递自身路径，普通文件与目录使用真实解析路径
        return (item.fileType == .symbolicLink) ? item.canonicalPath : resolvedPath
    }

    private func commitOutcome(
        _ outcome: OperationItemOutcome,
        operationID: UUID,
        ledger: FeatureLedger
    ) async throws {
        if let beforeLedgerCommitHook {
            try beforeLedgerCommitHook(outcome)
        }
        try await ledger.recordOperationProgress(id: operationID, outcomes: [outcome])
    }

    private func mapVerificationError(
        _ error: SpaceGuardError,
        itemID: UUID
    ) -> (outcome: OperationItemOutcome, triggeredCancellation: Bool) {
        switch error {
        case .cancelled:
            return (
                OperationItemOutcome(
                    itemID: itemID,
                    status: .skipped,
                    trashPath: nil,
                    error: error.localizedDescription
                ),
                true
            )
        case .permissionDenied, .systemCallFailed:
            return (
                OperationItemOutcome(
                    itemID: itemID,
                    status: .failed,
                    trashPath: nil,
                    error: error.localizedDescription
                ),
                false
            )
        default:
            return (
                OperationItemOutcome(
                    itemID: itemID,
                    status: .toctouMismatch,
                    trashPath: nil,
                    error: error.localizedDescription
                ),
                false
            )
        }
    }

    private func computeFinalStatus(
        outcomes: [OperationItemOutcome],
        wasCancelled: Bool
    ) -> OperationStatus {
        let totalCount = outcomes.count
        let completedCount = outcomes.filter { $0.status == .completed }.count
        let hasSkippedCancellation = outcomes.contains { $0.status == .skipped }

        if completedCount == totalCount {
            return .completed
        }
        if completedCount > 0 {
            return .partiallyCompleted
        }
        if wasCancelled || hasSkippedCancellation {
            return .cancelled
        }
        return .failed
    }

    private func computeObservedVolumeDelta(
        beforeAvailableBytes: Int64?,
        samplePath: String?
    ) -> Int64? {
        guard let beforeAvailableBytes,
              let samplePath,
              let afterAvailableBytes = capacityMeasurer.availableCapacityBytes(forPath: samplePath) else {
            return nil
        }
        return afterAvailableBytes - beforeAvailableBytes
    }

    /// 同源只读加载最近已持久化的操作历史及其对应 `ReconciliationJournal` 未决对账记录。
    /// 在读取账本后仅执行一次跨进程文件锁内全量对账快照并按 `operationID` 内存分组，消除 `N+1` 次磁盘锁解析与跨条目撕裂视图；
    /// 若数据库已关闭或对账日志损坏/不可读，立即抛出错误（绝不静默返回空对账列表）；
    /// 若操作账本为空但对账日志仍存在未决记录，立即 fail-closed 抛出不泄露路径的 `SpaceGuardError.storageError`，
    /// 避免调用方误显示为已核验空。跨重启 `observedVolumeDeltaBytes` 保持 `nil`。
    public func recentOperationsWithReconciliation(limit: Int = 50) async throws -> [DeletionExecutionResult] {
        guard let ledger else {
            throw SpaceGuardError.storageError(reason: "执行器数据库已关闭，无法读取操作历史")
        }
        let operations = try await ledger.recentOperations(limit: limit)
        // 防止挂起期间执行器被关闭后继续返回或读取对账日志
        guard self.ledger != nil else {
            throw SpaceGuardError.storageError(reason: "执行器数据库已关闭，无法读取操作历史")
        }
        // 无论账本是否为空，均在单次文件锁内一次性权威读取并核验对账日志快照
        let allPendingRecords = try reconciliationJournal.allRecordsSnapshot()
        if operations.isEmpty, !allPendingRecords.isEmpty {
            throw SpaceGuardError.storageError(
                reason: "操作账本为空但对账日志仍存在未决记录，历史状态无法核验，已暂停展示与撤销"
            )
        }
        let pendingByOperationID = Dictionary(grouping: allPendingRecords, by: \.operationID)
        return operations.map { operation in
            DeletionExecutionResult(
                operation: operation,
                observedVolumeDeltaBytes: nil,
                pendingReconciliationRecords: pendingByOperationID[operation.manifest.id] ?? []
            )
        }
    }
}
