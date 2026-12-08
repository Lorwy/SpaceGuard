import Foundation
import SpaceGuardCore
import SpaceGuardStorage

/// 事务式非提权删除执行引擎。
///
/// 负责串联不可变清单登记、幂等重试与断点恢复、每项独立授权与 TOCTOU 复核、
/// 非提权废纸篓移入、逐项实时落盘记账以及前后卷可用容量差值核算。
public actor DeletionExecutorActor {
    private var ledger: FeatureLedger?
    private let authority: AuthorizationAuthority
    private let preflightVerifier: PreflightVerifier
    private let probe: any ReadOnlyTargetProbing
    private let trashAdapter: any TrashAdapting
    private let capacityMeasurer: any VolumeCapacityMeasuring
    private let denylist: HardcodedDenylist
    private let clock: @Sendable () -> Date

    /// 创建删除执行引擎实例。
    /// - Parameters:
    ///   - databaseURL: `FeatureLedger` 持久化 SQLite 数据库文件路径。
    ///   - authority: 共享权威授权状态容器。
    ///   - preflightVerifier: 只读执行前校验器（默认使用同一 `clock` 构建）。
    ///   - probe: 只读实时目标探针（默认使用 `PosixReadOnlyTargetProbe`）。
    ///   - trashAdapter: 非提权废纸篓适配器（默认使用 `SystemFileManagerTrashAdapter`）。
    ///   - capacityMeasurer: 卷可用容量测量器（默认使用 `SystemVolumeCapacityMeasurer`）。
    ///   - denylist: 硬编码 Denylist 护栏实例。
    ///   - clock: 当前时钟提供函数（测试可注入可变时钟）。
    public init(
        databaseURL: URL,
        authority: AuthorizationAuthority,
        preflightVerifier: PreflightVerifier? = nil,
        probe: any ReadOnlyTargetProbing = PosixReadOnlyTargetProbe(),
        trashAdapter: any TrashAdapting = SystemFileManagerTrashAdapter(),
        capacityMeasurer: any VolumeCapacityMeasuring = SystemVolumeCapacityMeasurer(),
        denylist: HardcodedDenylist = HardcodedDenylist(),
        clock: @escaping @Sendable () -> Date = Date.init
    ) throws {
        self.ledger = try FeatureLedger(databaseURL: databaseURL)
        self.authority = authority
        self.preflightVerifier = preflightVerifier ?? PreflightVerifier(clock: clock)
        self.probe = probe
        self.trashAdapter = trashAdapter
        self.capacityMeasurer = capacityMeasurer
        self.denylist = denylist
        self.clock = clock
    }

    /// 关闭底层账本数据库连接。
    public func close() async throws {
        guard let activeLedger = ledger else { return }
        ledger = nil
        try await activeLedger.close()
    }

    /// 执行不可变删除事务清单（支持幂等重试、断点恢复、逐项独立复核与实时落盘记账）。
    /// - Parameters:
    ///   - manifest: 不可变删除事务清单。
    ///   - authorization: 已签发的删除授权令牌句柄。
    ///   - stepLimit: 可选单轮最多处理的 `.pending` 条目数（主要用于模拟中途崩溃/断点恢复；`nil` 表示执行全部并收束终态）。
    ///   - cancellationCheck: 可选外部取消检查闭包（与 `Task.isCancelled` 联合生效）。
    /// - Returns: 持久化后的最新 `StoredOperation` 快照。
    public func execute(
        manifest: OperationManifest,
        authorization: DeletionAuthorization,
        stepLimit: Int? = nil,
        cancellationCheck: (@Sendable () -> Bool)? = nil
    ) async throws -> StoredOperation {
        let activeLedger = try requireLedger()
        var storedOperation = try await loadOrInitializeOperation(manifest: manifest, ledger: activeLedger)

        // 已终态的操作绝不重复删除，直接返回已持久化结果
        guard storedOperation.status == .pending else {
            return storedOperation
        }

        let pendingItems = pendingItemsToExecute(in: manifest, outcomes: storedOperation.outcomes)
        let samplePath = pendingItems.first?.canonicalPath ?? manifest.items.first?.canonicalPath
        let beforeAvailableBytes = samplePath.flatMap { capacityMeasurer.availableCapacityBytes(forPath: $0) }

        var wasCancelled = false
        var processedInThisRun = 0

        for item in pendingItems {
            if let stepLimit, processedInThisRun >= stepLimit {
                return try await reloadOperation(id: manifest.id, ledger: activeLedger)
            }

            let isExternallyCancelled = Task.isCancelled || (cancellationCheck?() ?? false)
            let outcome: OperationItemOutcome
            if isExternallyCancelled || wasCancelled {
                wasCancelled = true
                outcome = OperationItemOutcome(
                    itemID: item.id,
                    status: .skipped,
                    trashPath: nil,
                    error: SpaceGuardError.cancelled.localizedDescription
                )
            } else {
                let stepResult = await executeSingleItem(
                    item,
                    manifest: manifest,
                    authorization: authorization
                )
                if stepResult.triggeredCancellation {
                    wasCancelled = true
                }
                outcome = stepResult.outcome
            }

            try await activeLedger.recordOperationProgress(id: manifest.id, outcomes: [outcome])
            processedInThisRun += 1

            if let stepLimit, processedInThisRun >= stepLimit {
                return try await reloadOperation(id: manifest.id, ledger: activeLedger)
            }
        }

        storedOperation = try await reloadOperation(id: manifest.id, ledger: activeLedger)
        let finalStatus = computeFinalStatus(
            outcomes: storedOperation.outcomes,
            wasCancelled: wasCancelled
        )

        let completedCount = storedOperation.outcomes.filter { $0.status == .completed }.count
        let measuredFreedBytes = computeMeasuredFreedBytes(
            completedCount: completedCount,
            beforeAvailableBytes: beforeAvailableBytes,
            samplePath: samplePath
        )

        try await activeLedger.recordOperationProgress(
            id: manifest.id,
            outcomes: [],
            finalStatus: finalStatus,
            measuredFreedBytes: measuredFreedBytes
        )
        return try await reloadOperation(id: manifest.id, ledger: activeLedger)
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
        try await ledger.storeOperationManifest(manifest)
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
        authorization: DeletionAuthorization
    ) async -> (outcome: OperationItemOutcome, triggeredCancellation: Bool) {
        // 1. 每项提交前独立向共享权威容器复检授权
        do {
            try await authority.validate(
                authorization: authorization,
                for: item.id,
                in: manifest,
                now: clock()
            )
        } catch let error as SpaceGuardError {
            let isRevoked = (error == .cancelled)
            return (
                OperationItemOutcome(
                    itemID: item.id,
                    status: .skipped,
                    trashPath: nil,
                    error: error.localizedDescription
                ),
                isRevoked
            )
        } catch {
            return (
                OperationItemOutcome(
                    itemID: item.id,
                    status: .skipped,
                    trashPath: nil,
                    error: error.localizedDescription
                ),
                false
            )
        }

        // 2. 每项提交前独立执行只读预检与 lstat TOCTOU 复核
        let evidence: PreflightVerificationEvidence
        do {
            evidence = try await preflightVerifier.verifyBeforeExecution(
                manifest: manifest,
                authority: authority,
                authorization: authorization,
                itemID: item.id,
                probe: probe,
                denylist: denylist
            )
        } catch let error as SpaceGuardError {
            return mapVerificationError(error, itemID: item.id)
        } catch {
            return (
                OperationItemOutcome(
                    itemID: item.id,
                    status: .toctouMismatch,
                    trashPath: nil,
                    error: error.localizedDescription
                ),
                false
            )
        }

        // 3. 符号链接仅移入链接本身（不跟随指向目标）；普通文件与目录使用真实解析路径
        let verifiedPath = (item.fileType == .symbolicLink) ? item.canonicalPath : evidence.resolvedPath
        do {
            let trashPath = try trashAdapter.moveToTrash(at: verifiedPath)
            return (
                OperationItemOutcome(
                    itemID: item.id,
                    status: .completed,
                    trashPath: trashPath,
                    error: nil
                ),
                false
            )
        } catch {
            return (
                OperationItemOutcome(
                    itemID: item.id,
                    status: .failed,
                    trashPath: nil,
                    error: error.localizedDescription
                ),
                false
            )
        }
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

    private func computeMeasuredFreedBytes(
        completedCount: Int,
        beforeAvailableBytes: Int64?,
        samplePath: String?
    ) -> Int64? {
        guard completedCount > 0,
              let beforeAvailableBytes,
              let samplePath,
              let afterAvailableBytes = capacityMeasurer.availableCapacityBytes(forPath: samplePath),
              afterAvailableBytes >= beforeAvailableBytes else {
            return nil
        }
        return afterAvailableBytes - beforeAvailableBytes
    }
}
