import Darwin
import Foundation
import SpaceGuardCore
import SpaceGuardStorage

/// 废纸篓不覆盖还原适配器协议。
///
/// 实现者仅执行原子/安全移动还原，**严禁**覆盖目标路径已存在的任何文件、目录或符号链接。
public protocol UndoRestoreAdapting: Sendable {
    /// 将废纸篓中的条目移动还原到原路径（绝不覆盖目标）。
    /// - Parameters:
    ///   - trashPath: 废纸篓内的源路径。
    ///   - originalPath: 期望还原回的原绝对路径。
    func restoreItem(from trashPath: String, to originalPath: String) throws

    /// 基于不可变清单条目执行不覆盖还原（透传原清单对象元数据用于安全核对或拒绝）。
    ///
    /// 该入口仅透传原清单中的 `OperationManifestItem`；若底层实现无法证明待还原源对象身份的原子一致性，
    /// 必须保持安全拒绝，不得记为还原成功。
    /// - Parameters:
    ///   - verifiedItem: 原删除清单中的不可变条目（携带期望的 `FileIdentity`、类型与字节数）。
    ///   - trashPath: 废纸篓内的源路径。
    ///   - originalPath: 期望还原回的原绝对路径。
    func restoreItem(verifiedItem: OperationManifestItem, from trashPath: String, to originalPath: String) throws
}

public extension UndoRestoreAdapting {
    /// 默认向后兼容实现：未覆写清单条目透传入口的还原适配器仍委托至 `restoreItem(from:to:)`。
    func restoreItem(verifiedItem: OperationManifestItem, from trashPath: String, to originalPath: String) throws {
        try restoreItem(from: trashPath, to: originalPath)
    }
}

/// 阶段稿默认启用的显式停用还原适配器。
///
/// 在具备可验证的源身份原子保证或等价受控前提前，不可证明源身份的还原操作保持默认停用拒绝，绝不覆盖或篡改文件。
public struct DisabledUndoRestoreAdapter: UndoRestoreAdapting, Sendable {
    /// 创建默认停用的还原适配器。
    public init() {}

    public func restoreItem(from trashPath: String, to originalPath: String) throws {
        throw SpaceGuardError.systemCallFailed(
            operation: "restoreItem(disabled)",
            path: originalPath,
            errnoCode: ENOTSUP
        )
    }

    public func restoreItem(verifiedItem: OperationManifestItem, from trashPath: String, to originalPath: String) throws {
        try restoreItem(from: trashPath, to: originalPath)
    }
}

/// 还原目的地安全性校验协议（支持 POSIX 实测实现与无副作用测试替身注入）。
public protocol UndoDestinationChecking: Sendable {
    /// 校验目标路径不存在任何冲突条目，且其父目录真实存在、为非符号链接目录并具备写权限。
    func validateDestinationSafeForRestore(originalPath: String, trashPath: String) throws

    /// 只读观测目标路径占用状态及其原父容器身份、真实路径、卷与可写性（绝不创建目录）。
    func observeRestoreContainer(originalPath: String, trashPath: String) throws -> RestoreContainerObservation
}

public extension UndoDestinationChecking {
    /// 默认 Fail-Closed 实现：未覆写只读容器观测方法的实现者一律按未知父容器拒绝还原。
    func observeRestoreContainer(originalPath: String, trashPath: String) throws -> RestoreContainerObservation {
        RestoreContainerObservation.unknownParent()
    }
}

/// 基于 POSIX `lstat`、`realpath` 与 `access` 的严格目的地与恢复容器只读校验器（严禁使用 `fileExists`）。
public struct PosixUndoDestinationChecker: UndoDestinationChecking, Sendable {
    /// 创建 POSIX 目的地校验器。
    public init() {}

    public func observeRestoreContainer(originalPath: String, trashPath: String) throws -> RestoreContainerObservation {
        try PosixReadOnlyTargetProbe.withMaterializationDisabled {
            // 1. 严禁使用 fileExists：仅当 lstat 明确返回 ENOENT 时确认无普通文件/目录/悬空符号链接冲突
            let availability: RestoreDestinationAvailability
            var destStat = stat()
            errno = 0
            if lstat(originalPath, &destStat) == 0 {
                availability = .occupied
            } else {
                let destErrno = errno
                if destErrno == ENOENT {
                    availability = .absent
                } else {
                    availability = .indeterminate(errnoCode: destErrno)
                }
            }

            // 2. 拆分原父目录，仅执行只读观测，绝不新建目录
            guard let split = RestoreContainerValidator.splitCanonicalPath(originalPath) else {
                return RestoreContainerObservation.unknownParent(destinationAvailability: availability)
            }
            let parentPath = split.parentPath

            var parentStat = stat()
            errno = 0
            guard lstat(parentPath, &parentStat) == 0 else {
                let err = errno
                return RestoreContainerObservation(
                    destinationAvailability: availability,
                    parentExists: false,
                    parentFileType: nil,
                    resolvedParentPath: nil,
                    parentIdentity: nil,
                    parentIsWritable: false,
                    parentAccessErrno: err
                )
            }

            let parentFileType = PosixReadOnlyTargetProbe.mapPosixFileType(parentStat.st_mode)
            let parentIdentity = PosixReadOnlyTargetProbe.fileIdentity(from: parentStat)
            let resolvedParentPath: String?
            if let cResolved = realpath(parentPath, nil) {
                defer { free(cResolved) }
                resolvedParentPath = String(cString: cResolved)
            } else {
                resolvedParentPath = nil
            }

            var accessErrno: Int32?
            let isWritable: Bool
            if parentFileType == .directory {
                errno = 0
                if access(parentPath, W_OK | X_OK) == 0 {
                    isWritable = true
                } else {
                    isWritable = false
                    accessErrno = errno
                }
            } else {
                isWritable = false
            }

            return RestoreContainerObservation(
                destinationAvailability: availability,
                parentExists: true,
                parentFileType: parentFileType,
                resolvedParentPath: resolvedParentPath,
                parentIdentity: parentIdentity,
                parentIsWritable: isWritable,
                parentAccessErrno: accessErrno
            )
        }
    }

    public func validateDestinationSafeForRestore(originalPath: String, trashPath: String) throws {
        let observation = try observeRestoreContainer(originalPath: originalPath, trashPath: trashPath)
        guard observation.destinationAvailability == .absent else {
            throw SpaceGuardError.restoreConflict(originalPath: originalPath, trashPath: trashPath)
        }
        guard observation.parentExists, observation.parentFileType == .directory else {
            throw SpaceGuardError.restoreConflict(originalPath: originalPath, trashPath: trashPath)
        }
        guard observation.parentIsWritable else {
            throw SpaceGuardError.permissionDenied(
                path: URL(fileURLWithPath: originalPath).deletingLastPathComponent().path,
                errnoCode: observation.parentAccessErrno ?? EACCES
            )
        }
    }
}

/// 冲突安全不覆盖撤销执行器。
///
/// 在还原前强制执行：
/// 1. 操作终态核验与未决对账记录拦截（未决时不重做）；
/// 2. 对原目标本身执行完整 `HardcodedDenylist` 护栏校验、规范路径拆分与原卷身份确认（不将原父目录误当成待删除对象）；
/// 3. 通过只读探针核对废纸篓对象当前 `(volumeID, fileID)`、`fileType`、`logicalBytes` 与原账本记录一致；
/// 4. 通过独立「恢复容器验证」核对目标明确不存在（`ENOENT`），且原父目录真实存在、为非符号链接实体目录、路径解析可信、同卷一致并可写；
/// 5. 还原前先在 `ReconciliationJournal` 独占领取 `undoInFlight`，若还原异常或账本更新失败均保留未决暂停，
///    仅在账本更新 `.restored` 成功后才结清未决记录。
public actor UndoExecutorActor {
    private var ledger: FeatureLedger?
    private let restoreAdapter: any UndoRestoreAdapting
    private let probe: any ReadOnlyTargetProbing
    private let destinationChecker: any UndoDestinationChecking
    private let reconciliationJournal: ReconciliationJournal
    private let denylist: HardcodedDenylist
    private let clock: @Sendable () -> Date
    private var activeOperations: Set<UUID> = []
    private let beforeLedgerCommitHook: (@Sendable () throws -> Void)?
    private let afterClaimBeforeReloadHook: (@Sendable () async throws -> Void)?
    private let beforeRestoreAdapterHook: (@Sendable () -> Void)?

    /// 创建撤销执行器实例。
    public init(
        databaseURL: URL,
        restoreAdapter: any UndoRestoreAdapting = DisabledUndoRestoreAdapter(),
        probe: any ReadOnlyTargetProbing = PosixReadOnlyTargetProbe(),
        destinationChecker: any UndoDestinationChecking = PosixUndoDestinationChecker(),
        reconciliationJournal: ReconciliationJournal? = nil,
        denylist: HardcodedDenylist = HardcodedDenylist(),
        clock: @escaping @Sendable () -> Date = Date.init
    ) throws {
        self.ledger = try FeatureLedger(databaseURL: databaseURL)
        self.restoreAdapter = restoreAdapter
        self.probe = probe
        self.destinationChecker = destinationChecker
        self.reconciliationJournal = reconciliationJournal
            ?? ReconciliationJournal(journalURL: ReconciliationJournal.defaultURL(forDatabaseURL: databaseURL))
        self.denylist = denylist
        self.clock = clock
        self.beforeLedgerCommitHook = nil
        self.afterClaimBeforeReloadHook = nil
        self.beforeRestoreAdapterHook = nil
    }

    init(
        databaseURL: URL,
        restoreAdapter: any UndoRestoreAdapting,
        probe: any ReadOnlyTargetProbing,
        destinationChecker: any UndoDestinationChecking,
        reconciliationJournal: ReconciliationJournal,
        denylist: HardcodedDenylist,
        clock: @escaping @Sendable () -> Date,
        beforeLedgerCommitHook: (@Sendable () throws -> Void)? = nil,
        afterClaimBeforeReloadHook: (@Sendable () async throws -> Void)? = nil,
        beforeRestoreAdapterHook: (@Sendable () -> Void)? = nil
    ) throws {
        self.ledger = try FeatureLedger(databaseURL: databaseURL)
        self.restoreAdapter = restoreAdapter
        self.probe = probe
        self.destinationChecker = destinationChecker
        self.reconciliationJournal = reconciliationJournal
        self.denylist = denylist
        self.clock = clock
        self.beforeLedgerCommitHook = beforeLedgerCommitHook
        self.afterClaimBeforeReloadHook = afterClaimBeforeReloadHook
        self.beforeRestoreAdapterHook = beforeRestoreAdapterHook
    }

    /// 关闭底层账本数据库连接。
    public func close() async throws {
        guard let activeLedger = ledger else { return }
        ledger = nil
        try await activeLedger.close()
    }

    /// 从废纸篓安全还原指定事务中的单个已删除条目。
    public func restore(operationID: UUID, itemID: UUID) async throws -> OperationItemOutcome {
        let activeLedger = try requireLedger()

        guard activeOperations.insert(operationID).inserted else {
            throw SpaceGuardError.storageError(
                reason: "操作 \(operationID.uuidString) 正在执行撤销中，拒绝并发重入"
            )
        }
        defer { activeOperations.remove(operationID) }

        // 检查点 1：入口预取消绝不触碰对账日志或数据库
        try Task.checkCancellation()

        // 1. 存在未决对账记录时禁止重做或撤销
        let pendingReconciliations = try reconciliationJournal.records(forOperationID: operationID)
        guard pendingReconciliations.isEmpty else {
            throw SpaceGuardError.storageError(
                reason: "操作 \(operationID.uuidString) 存在未决对账记录，禁止执行撤销还原"
            )
        }

        guard let operation = try await activeLedger.operation(id: operationID) else {
            throw SpaceGuardError.storageError(reason: "未找到操作记录: \(operationID.uuidString)")
        }

        // 检查点 2：首次读账本挂起恢复后校验取消
        try Task.checkCancellation()

        guard operation.status != .pending else {
            throw SpaceGuardError.storageError(reason: "操作仍处于 pending 状态，不允许执行撤销还原")
        }

        guard let manifestItem = operation.manifest.items.first(where: { $0.id == itemID }),
              let outcome = operation.outcomes.first(where: { $0.itemID == itemID }) else {
            throw SpaceGuardError.storageError(reason: "操作记录中不存在目标条目: \(itemID.uuidString)")
        }

        if outcome.status == .restored {
            return outcome
        }

        guard outcome.status == .completed, let trashPath = outcome.trashPath else {
            throw SpaceGuardError.storageError(reason: "目标条目不是已移入废纸篓状态或缺少废纸篓路径，无法还原")
        }

        // 2. 对原目标执行完整 Denylist 禁删校验、路径规范拆分与原卷身份确认（不再误将原父目录当成待删除对象）
        let expectedDestination = try RestoreContainerValidator.parseAndValidateTarget(
            manifestItem: manifestItem,
            denylist: denylist
        )
        let originalPath = expectedDestination.originalPath
        let isDirectory = expectedDestination.isDirectory

        // 3. 核对废纸篓中当前对象的真实身份（volumeID/fileID/fileType/logicalBytes）与原记录一致
        try verifyTrashObjectIdentity(
            manifestItem: manifestItem,
            trashPath: trashPath,
            isDirectory: isDirectory
        )

        // 4. 独立「恢复容器验证」：仅接受已有且可信的原父、原名、原卷、可写且目标明确不存在
        let containerObservation = try destinationChecker.observeRestoreContainer(
            originalPath: expectedDestination.originalPath,
            trashPath: trashPath
        )
        _ = try RestoreContainerValidator.validate(
            manifestItem: manifestItem,
            trashPath: trashPath,
            observation: containerObservation,
            denylist: denylist
        )

        // 5. 还原前先独占领取 undoInFlight；任何还原异常或记账失败均保留未决暂停
        try reconciliationJournal.claimInFlight(
            operationID: operationID,
            itemID: itemID,
            originalPath: originalPath,
            trashPath: trashPath,
            initialState: .undoInFlight,
            at: clock()
        )

        // 5.1 取得独占领取后必须重新读取权威账本；若尚未调用适配器前发生任何异常或取消，必须安全结清领取，防止遗留幽灵 undoInFlight
        let reloadedOperation = try await {
            do {
                if let afterClaimBeforeReloadHook {
                    try await afterClaimBeforeReloadHook()
                }
                return try await activeLedger.operation(id: operationID)
            } catch {
                try reconciliationJournal.settle(operationID: operationID, itemID: itemID)
                throw error
            }
        }()

        guard let latestOperation = reloadedOperation,
              let latestOutcome = latestOperation.outcomes.first(where: { $0.itemID == itemID }) else {
            try reconciliationJournal.settle(operationID: operationID, itemID: itemID)
            throw SpaceGuardError.storageError(reason: "重读权威账本失败，操作或条目不存在: \(itemID.uuidString)")
        }
        if latestOutcome.status == .restored {
            try reconciliationJournal.settle(operationID: operationID, itemID: itemID)
            return latestOutcome
        }
        guard latestOperation.status != .pending,
              latestOutcome.status == .completed,
              latestOutcome.trashPath != nil else {
            try reconciliationJournal.settle(operationID: operationID, itemID: itemID)
            throw SpaceGuardError.storageError(reason: "条目当前已不再处于可还原的 completed 状态，拒绝执行还原")
        }

        // 检查点 4：调用还原适配器前最终取消复核，取消时先结清尚未执行的领取
        beforeRestoreAdapterHook?()
        if Task.isCancelled {
            try reconciliationJournal.settle(operationID: operationID, itemID: itemID)
            throw CancellationError()
        }

        do {
            try restoreAdapter.restoreItem(verifiedItem: manifestItem, from: trashPath, to: originalPath)
        } catch {
            try reconciliationJournal.markPendingReconciliation(
                operationID: operationID,
                itemID: itemID,
                originalPath: originalPath,
                state: .unresolvedUndo,
                trashPath: trashPath,
                errorReason: "还原适配器执行异常，结果可能不明: \(error.localizedDescription)",
                at: clock()
            )
            throw SpaceGuardError.storageError(
                reason: "条目 \(itemID.uuidString) 还原阶段异常（\(error.localizedDescription)），已保留未决对账暂停状态"
            )
        }

        do {
            if let beforeLedgerCommitHook {
                try beforeLedgerCommitHook()
            }
            try await activeLedger.recordRestoredOperationItem(operationID: operationID, itemID: itemID)
        } catch {
            try reconciliationJournal.markPendingReconciliation(
                operationID: operationID,
                itemID: itemID,
                originalPath: originalPath,
                state: .restoredPendingLedger,
                trashPath: trashPath,
                errorReason: "还原已执行但账本落盘失败: \(error.localizedDescription)",
                at: clock()
            )
            throw SpaceGuardError.storageError(
                reason: "条目 \(itemID.uuidString) 已调用还原但账本更新失败，已保留未决对账暂停状态"
            )
        }

        try reconciliationJournal.settle(operationID: operationID, itemID: itemID)

        return OperationItemOutcome(
            itemID: itemID,
            status: .restored,
            trashPath: trashPath,
            error: nil
        )
    }

    // MARK: - 私有安全检查辅助

    private func requireLedger() throws -> FeatureLedger {
        guard let activeLedger = ledger else {
            throw SpaceGuardError.storageError(reason: "UndoExecutorActor 数据库连接已关闭")
        }
        return activeLedger
    }

    private func verifyTrashObjectIdentity(
        manifestItem: OperationManifestItem,
        trashPath: String,
        isDirectory: Bool
    ) throws {
        let trashProbeItem = OperationManifestItem(
            id: manifestItem.id,
            identity: manifestItem.identity,
            canonicalPath: trashPath,
            fileType: manifestItem.fileType,
            logicalBytes: manifestItem.logicalBytes,
            modifiedAt: manifestItem.modifiedAt,
            riskLevel: manifestItem.riskLevel,
            ruleID: manifestItem.ruleID
        )

        guard let observation = try probe.probe(item: trashProbeItem),
              let resolvedTrashPath = observation.targetSnapshot.resolvedPath,
              let observedIdentity = observation.targetSnapshot.observedIdentity,
              let observedFileType = observation.targetSnapshot.observedFileType,
              let observedLogicalBytes = observation.observedLogicalBytes else {
            throw SpaceGuardError.toctouMismatch(
                path: trashPath,
                reason: "无法核验废纸篓对象实时身份或路径解析失败，拒绝还原"
            )
        }

        try denylist.validateDeletable(
            path: trashPath,
            resolvedPath: resolvedTrashPath,
            isDirectory: isDirectory
        )

        guard observedIdentity.isConfirmed,
              observedIdentity == manifestItem.identity,
              observedFileType == manifestItem.fileType,
              observedLogicalBytes == manifestItem.logicalBytes else {
            throw SpaceGuardError.toctouMismatch(
                path: trashPath,
                reason: "废纸篓对象身份、类型或字节大小与原删除记录不一致，拒绝还原"
            )
        }
    }
}
