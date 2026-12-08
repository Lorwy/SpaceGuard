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
}

/// 阶段稿默认启用的显式停用还原适配器。
///
/// 在完成真实对象绑定与实机验证前，默认拒绝执行任何真实磁盘还原移动操作。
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
}

/// 基于 `FileManager.default.moveItem` 的真实文件系统不覆盖还原适配器。
///
/// 仅限在完成显式实机绑定与用户确认后显式注入使用；阶段稿默认不启用。
public struct SystemFileManagerUndoRestoreAdapter: UndoRestoreAdapting, Sendable {
    /// 创建默认不覆盖还原适配器。
    public init() {}

    public func restoreItem(from trashPath: String, to originalPath: String) throws {
        let sourceURL = URL(fileURLWithPath: trashPath)
        let destinationURL = URL(fileURLWithPath: originalPath)
        do {
            try FileManager.default.moveItem(at: sourceURL, to: destinationURL)
        } catch let error as SpaceGuardError {
            throw error
        } catch {
            throw mapFileManagerError(error, operation: "moveItem", path: originalPath)
        }
    }
}

/// 还原目的地安全性校验协议（支持 POSIX 实测实现与无副作用测试替身注入）。
public protocol UndoDestinationChecking: Sendable {
    /// 校验目标路径不存在任何冲突条目，且其父目录真实存在、为非符号链接目录并具备写权限。
    func validateDestinationSafeForRestore(originalPath: String, trashPath: String) throws
}

/// 基于 POSIX `lstat` 与 `access` 的严格目的地安全性校验器（严禁使用 `fileExists`）。
public struct PosixUndoDestinationChecker: UndoDestinationChecking, Sendable {
    /// 创建 POSIX 目的地校验器。
    public init() {}

    public func validateDestinationSafeForRestore(originalPath: String, trashPath: String) throws {
        // 1. 严禁使用 fileExists：仅当 lstat 明确返回 ENOENT 时确认无普通文件/目录/悬空符号链接冲突
        var destStat = stat()
        errno = 0
        if lstat(originalPath, &destStat) == 0 {
            throw SpaceGuardError.restoreConflict(originalPath: originalPath, trashPath: trashPath)
        }
        let destErrno = errno
        guard destErrno == ENOENT else {
            throw SpaceGuardError.restoreConflict(originalPath: originalPath, trashPath: trashPath)
        }

        // 2. 校验父目录真实存在、是实体目录（非符号链接）且当前进程可写可执行
        let parentPath = URL(fileURLWithPath: originalPath).deletingLastPathComponent().path
        var parentStat = stat()
        errno = 0
        guard lstat(parentPath, &parentStat) == 0 else {
            throw SpaceGuardError.restoreConflict(originalPath: originalPath, trashPath: trashPath)
        }
        guard (parentStat.st_mode & S_IFMT) == S_IFDIR else {
            throw SpaceGuardError.restoreConflict(originalPath: originalPath, trashPath: trashPath)
        }
        guard access(parentPath, W_OK | X_OK) == 0 else {
            throw SpaceGuardError.permissionDenied(path: parentPath, errnoCode: errno)
        }
    }
}

/// 冲突安全不覆盖撤销执行器。
///
/// 在还原前强制执行：
/// 1. 操作终态核验与未决对账记录拦截（未决时不重做）；
/// 2. 通过只读探针核对废纸篓对象当前 `(volumeID, fileID)`、`fileType`、`logicalBytes` 与原账本记录一致；
/// 3. `HardcodedDenylist` 对原路径、父目录与废纸篓真实路径的多重护栏校验；
/// 4. 目的地严格无冲突（`ENOENT`）与实体可写父目录校验；
/// 5. 移动还原成功后才更新账本为 `.restored`（保留 `trashPath` 审计证据）。
public actor UndoExecutorActor {
    private var ledger: FeatureLedger?
    private let restoreAdapter: any UndoRestoreAdapting
    private let probe: any ReadOnlyTargetProbing
    private let destinationChecker: any UndoDestinationChecking
    private let reconciliationJournal: ReconciliationJournal
    private let denylist: HardcodedDenylist

    /// 创建撤销执行器实例。
    /// - Parameters:
    ///   - databaseURL: `FeatureLedger` 持久化 SQLite 数据库文件路径。
    ///   - restoreAdapter: 不覆盖还原适配器（阶段稿默认使用 `DisabledUndoRestoreAdapter` 停用真实磁盘操作）。
    ///   - probe: 只读目标探针（用于核对废纸篓中对象的真实身份与大小）。
    ///   - destinationChecker: 目的地无冲突与父目录安全校验器。
    ///   - reconciliationJournal: 原子持久化对账日志。
    ///   - denylist: 硬编码 Denylist 护栏实例。
    public init(
        databaseURL: URL,
        restoreAdapter: any UndoRestoreAdapting = DisabledUndoRestoreAdapter(),
        probe: any ReadOnlyTargetProbing = PosixReadOnlyTargetProbe(),
        destinationChecker: any UndoDestinationChecking = PosixUndoDestinationChecker(),
        reconciliationJournal: ReconciliationJournal? = nil,
        denylist: HardcodedDenylist = HardcodedDenylist()
    ) throws {
        self.ledger = try FeatureLedger(databaseURL: databaseURL)
        self.restoreAdapter = restoreAdapter
        self.probe = probe
        self.destinationChecker = destinationChecker
        self.reconciliationJournal = reconciliationJournal
            ?? ReconciliationJournal(journalURL: ReconciliationJournal.defaultURL(forDatabaseURL: databaseURL))
        self.denylist = denylist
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

        guard operation.status != .pending else {
            throw SpaceGuardError.storageError(reason: "操作仍处于 pending 状态，不允许执行撤销还原")
        }

        guard let manifestItem = operation.manifest.items.first(where: { $0.id == itemID }),
              let outcome = operation.outcomes.first(where: { $0.itemID == itemID }) else {
            throw SpaceGuardError.storageError(reason: "操作记录中不存在目标条目: \(itemID.uuidString)")
        }

        guard outcome.status == .completed, let trashPath = outcome.trashPath else {
            throw SpaceGuardError.storageError(reason: "目标条目不是已移入废纸篓状态或缺少废纸篓路径，无法还原")
        }

        let originalPath = manifestItem.canonicalPath
        let isDirectory = (manifestItem.fileType == .directory)

        // 2. 校验原路径、父目录与废纸篓路径均不命中硬编码 Denylist
        let parentPath = URL(fileURLWithPath: originalPath).deletingLastPathComponent().path
        try denylist.validateDeletable(path: originalPath, isDirectory: isDirectory)
        try denylist.validateDeletable(path: parentPath, isDirectory: true)

        // 3. 核对废纸篓中当前对象的真实身份（volumeID/fileID/fileType/logicalBytes）与原记录一致
        try verifyTrashObjectIdentity(
            manifestItem: manifestItem,
            trashPath: trashPath,
            isDirectory: isDirectory
        )

        // 4. 校验目的地无冲突（ENOENT）且父目录为实体可写目录
        try destinationChecker.validateDestinationSafeForRestore(
            originalPath: originalPath,
            trashPath: trashPath
        )

        // 5. 执行不覆盖移动还原，成功后才更新账本审计状态（保留 trashPath）
        try restoreAdapter.restoreItem(from: trashPath, to: originalPath)
        try await activeLedger.recordRestoredOperationItem(operationID: operationID, itemID: itemID)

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
